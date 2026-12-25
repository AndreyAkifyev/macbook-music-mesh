import AppKit
import Foundation
import MeshCore

// MARK: - NowPlayingUpdate

/// Combined track metadata, optional resized JPEG artwork, and optional user hint emitted by `NowPlayingDetector`.
public struct NowPlayingUpdate: Equatable, Sendable {
    public let info: NowPlayingInfo?
    public let artworkJPEG: Data?
    public let hint: String?

    public init(info: NowPlayingInfo?, artworkJPEG: Data?, hint: String? = nil) {
        self.info = info
        self.artworkJPEG = artworkJPEG
        self.hint = hint
    }
}

// MARK: - NowPlayingDetector

/// Background detector that discovers the currently playing track on the Master Mac
/// across Spotify, Apple Music, Chromium-family browsers, Safari, and generic audio apps.
///
/// All polling, AppleScript IPC, and artwork processing execute strictly off `@MainActor`
/// on a dedicated `.utility` serial queue. If macOS Automation (TCC `-1743`) is denied for
/// a bundle identifier, that bundle is remembered for the remainder of the session so
/// TCC dialogs and errors are never repeated.
public final class NowPlayingDetector: @unchecked Sendable {

    // MARK: - Internal Testable Seams

    struct CandidateApp: Equatable, Sendable {
        let pid: pid_t
        let name: String
        let bundleIdentifier: String?
        let isPlayingAudio: Bool
    }

    enum AppleScriptResult: Equatable, Sendable {
        case success(String)
        case automationDenied
        case failed(Int, String)
    }

    typealias AudioAppsProvider = @Sendable (Set<pid_t>?) -> [CandidateApp]
    typealias AppleScriptRunner = @Sendable (_ source: String, _ bundleID: String) -> AppleScriptResult
    typealias ArtworkFetcher = @Sendable (_ urlString: String) async -> ProcessedArtwork?
    typealias AppRunningChecker = @Sendable (_ bundleID: String) -> Bool
    typealias PIDBundleResolver = @Sendable (_ pid: pid_t) -> String?
    typealias MonotonicNowProvider = @Sendable () -> UInt64

    // MARK: - Known Bundle Identifiers

    static let spotifyBundleID = "com.spotify.client"
    static let appleMusicBundleID = "com.apple.Music"
    static let safariBundleID = "com.apple.Safari"

    static let spotifyPlaybackNotificationName = Notification.Name("com.spotify.client.PlaybackStateChanged")
    static let appleMusicPlaybackNotificationName = Notification.Name("com.apple.Music.playerInfo")

    static let chromiumBundleIDs: Set<String> = [
        "com.google.Chrome",
        "ru.yandex.desktop.yandex-browser",
        "company.thebrowser.Browser",
        "com.brave.Browser",
        "com.microsoft.edgemac"
    ]

    private static let allKnownScriptableBundleIDs: Set<String> = {
        var set = chromiumBundleIDs
        set.insert(spotifyBundleID)
        set.insert(appleMusicBundleID)
        set.insert(safariBundleID)
        return set
    }()

    private static let fieldSeparator = "\u{001F}"
    private static let recordSeparator = "\u{001E}"
    private static let maxArtworkCacheEntries = 12
    private static let maxMetadataFieldLength = 200
    private static let defaultPollIntervalSeconds: TimeInterval = 2.0
    private static let maxMediaSessionTabQueries = 2
    /// Short retry cooldown after a browser reports "Allow JavaScript from Apple Events" is disabled.
    /// Kept intentionally short (not session-permanent) so enabling the browser setting activates
    /// track metadata and artwork automatically within ~6 seconds without restarting MeshAudio.
    static let jsDisabledRetryCooldownNs: UInt64 = 6_000_000_000
    /// Pure single-quoted ES5 JavaScript snippet safe to embed inside AppleScript double quotes.
    static let mediaSessionJavaScript: String = "(function(){try{var ms=navigator.mediaSession;if(!ms||!ms.metadata||!ms.metadata.title)return '';if(ms.playbackState==='paused')return '__PAUSED__';var m=ms.metadata;var img='';var best=-1;if(m.artwork&&m.artwork.length){for(var i=0;i<m.artwork.length;i++){var a=m.artwork[i];var s=(a&&typeof a.src==='string')?a.src.trim():'';if(!s)continue;if(s.indexOf('https://')!==0&&s.indexOf('http://')!==0&&s.indexOf('//')!==0)continue;var sc=i;if(a&&typeof a.sizes==='string'){var p=a.sizes.toLowerCase().split('x');var w=parseInt(p[0],10);if(!isNaN(w)&&w>0)sc=w*1000+i;}if(sc>=best){best=sc;img=s;}}}return JSON.stringify({t:String(m.title||''),a:String(m.artist||''),al:String(m.album||''),img:img});}catch(e){return '';}})()"
    /// Grace window bridging the brief lag between a DistributedNotification "Playing" event
    /// and CoreAudio flipping `isPlayingAudio` to `true` on track start/skip.
    static let distributedCoreAudioLagGraceNs: UInt64 = 3_000_000_000
    private static let pollQueueKey = DispatchSpecificKey<UInt8>()

    // MARK: - Synchronized Public Callback

    private let stateLock = NSLock()
    private var _onUpdate: ((NowPlayingUpdate) -> Void)?

    /// Invoked on a background `.utility` queue whenever detected track metadata or artwork changes.
    public var onUpdate: ((NowPlayingUpdate) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onUpdate
        }
        set {
            stateLock.lock()
            _onUpdate = newValue
            stateLock.unlock()
        }
    }

    // MARK: - Queue & Lifecycle State (pollQueue-confined unless protected by stateLock)

    private let pollQueue = DispatchQueue(label: "com.meshaudio.nowplaying.poll", qos: .utility)
    private let pollIntervalSeconds: TimeInterval
    private let audioAppsProvider: AudioAppsProvider
    private let appleScriptRunner: AppleScriptRunner
    private let artworkFetcher: ArtworkFetcher
    private let isAppRunning: AppRunningChecker
    private let pidBundleResolver: PIDBundleResolver
    private let nowUptimeNs: MonotonicNowProvider
    private let observeDistributedNotifications: Bool

    private var timer: DispatchSourceTimer?
    private var isRunning: Bool = false
    private var isEnabled: Bool = true
    private var allowedPIDsProvider: (() -> Set<pid_t>?)?
    private var distributedObservers: [NSObjectProtocol] = [] // Protected by stateLock for pollQueue + deinit safety
    private var distributedState: [String: DistributedPlayerState] = [:]
    private var distributedEventSequence: UInt64 = 0

    private var generation: UInt64 = 0
    private var lastEmittedUpdate = NowPlayingUpdate(info: nil, artworkJPEG: nil, hint: nil)
    private var activeTrackInfo: NowPlayingInfo?
    private var activeHint: String?
    private var activeArtworkID: String?
    private var inFlightArtworkID: String?
    private var lastFailedArtworkID: String?
    private var artworkFetchTask: Task<Void, Never>?

    private var deniedAutomationBundleIDs: Set<String> = []
    private var jsDisabledCooldownUntilNs: [String: UInt64] = [:]
    private var artworkCache: [String: ProcessedArtwork] = [:]
    private var artworkCacheOrder: [String] = []

    // MARK: - Initialization

    public convenience init() {
        self.init(
            pollIntervalSeconds: Self.defaultPollIntervalSeconds,
            audioAppsProvider: { allowedPIDs in
                Self.liveCandidateApps(allowedPIDs: allowedPIDs)
            },
            appleScriptRunner: { source, bundleID in
                Self.runLiveAppleScript(source: source, bundleID: bundleID)
            },
            artworkFetcher: { urlString in
                if ArtworkProcessor.spotifyTrackWebURL(fromTrackURI: urlString) != nil {
                    return await ArtworkProcessor.fetchAndProcessSpotifyURI(urlString)
                }
                return await ArtworkProcessor.fetchAndProcess(urlString: urlString)
            },
            isAppRunning: { bundleID in
                Self.isBundleRunning(bundleID)
            },
            pidBundleResolver: { pid in
                NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
            },
            nowUptimeNs: {
                DispatchTime.now().uptimeNanoseconds
            },
            observeDistributedNotifications: true
        )
    }

    init(
        pollIntervalSeconds: TimeInterval = NowPlayingDetector.defaultPollIntervalSeconds,
        audioAppsProvider: @escaping AudioAppsProvider,
        appleScriptRunner: @escaping AppleScriptRunner,
        artworkFetcher: @escaping ArtworkFetcher,
        isAppRunning: @escaping AppRunningChecker = { _ in true },
        pidBundleResolver: @escaping PIDBundleResolver = { _ in nil },
        nowUptimeNs: @escaping MonotonicNowProvider = { DispatchTime.now().uptimeNanoseconds },
        observeDistributedNotifications: Bool = false
    ) {
        self.pollIntervalSeconds = max(0.05, pollIntervalSeconds)
        self.audioAppsProvider = audioAppsProvider
        self.appleScriptRunner = appleScriptRunner
        self.artworkFetcher = artworkFetcher
        self.isAppRunning = isAppRunning
        self.pidBundleResolver = pidBundleResolver
        self.nowUptimeNs = nowUptimeNs
        self.observeDistributedNotifications = observeDistributedNotifications
        self.pollQueue.setSpecific(key: Self.pollQueueKey, value: 1)
    }

    deinit {
        unregisterDistributedObservers()
        timer?.setEventHandler {}
        timer?.cancel()
        timer = nil
        artworkFetchTask?.cancel()
        artworkFetchTask = nil
    }

    // MARK: - Public Control API

    /// Starts periodic polling every 2.0 seconds using `allowedPIDsProvider`.
    ///
    /// - Parameter allowedPIDsProvider: Returns `nil` when capturing all system audio, or a
    ///   set of permitted PIDs when capturing specific applications.
    public func start(allowedPIDsProvider: @escaping () -> Set<pid_t>?) {
        pollQueue.async { [weak self] in
            guard let self else { return }
            self.generation &+= 1
            self.cancelTimerLockedOnQueue()
            self.cancelArtworkTaskLockedOnQueue()

            self.allowedPIDsProvider = allowedPIDsProvider
            self.isRunning = true
            self.registerDistributedObserversLockedOnQueue()

            let newTimer = DispatchSource.makeTimerSource(queue: self.pollQueue)
            let intervalMs = max(50, Int((self.pollIntervalSeconds * 1000.0).rounded()))
            // Schedule first tick shortly after start so rapid start/stop cycles stay lightweight
            newTimer.schedule(
                deadline: .now() + .milliseconds(150),
                repeating: .milliseconds(intervalMs),
                leeway: .milliseconds(250)
            )
            newTimer.setEventHandler { [weak self] in
                self?.performPollTickOnQueue()
            }
            self.timer = newTimer
            newTimer.resume()
        }
    }

    /// Stops polling, cancels any in-flight artwork download, and resets detection state.
    public func stop() {
        onPollQueueSync {
            generation &+= 1
            unregisterDistributedObservers()
            distributedState.removeAll()
            cancelTimerLockedOnQueue()
            cancelArtworkTaskLockedOnQueue()
            isRunning = false
            allowedPIDsProvider = nil
            activeTrackInfo = nil
            activeHint = nil
            activeArtworkID = nil
            inFlightArtworkID = nil
            lastFailedArtworkID = nil
            jsDisabledCooldownUntilNs.removeAll()
            lastEmittedUpdate = NowPlayingUpdate(info: nil, artworkJPEG: nil, hint: nil)
        }
    }

    /// Enables or disables metadata detection without tearing down the polling timer.
    public func setEnabled(_ enabled: Bool) {
        pollQueue.async { [weak self] in
            guard let self else { return }
            let changed = self.isEnabled != enabled
            self.isEnabled = enabled
            guard changed else { return }

            if !enabled {
                self.generation &+= 1
                self.cancelArtworkTaskLockedOnQueue()
                self.activeTrackInfo = nil
                self.activeHint = nil
                self.activeArtworkID = nil
                self.inFlightArtworkID = nil
                self.lastFailedArtworkID = nil
                self.emitIfChangedOnQueue(NowPlayingUpdate(info: nil, artworkJPEG: nil, hint: nil))
            } else if self.isRunning {
                self.performPollTickOnQueue()
            }
        }
    }

    /// Executes a single poll cycle synchronously on the detector's queue (for deterministic testing).
    func pollOnceForTesting() {
        onPollQueueSync {
            performPollTickOnQueue()
        }
    }

    /// Waits for all queued background mutations on `pollQueue` to drain (for deterministic testing).
    func drainQueueForTesting() {
        onPollQueueSync {}
    }

    private func onPollQueueSync<T>(_ block: () -> T) -> T {
        if DispatchQueue.getSpecific(key: Self.pollQueueKey) != nil {
            return block()
        }
        return pollQueue.sync(execute: block)
    }

    // MARK: - Distributed Notifications (Permission-Free Spotify & Apple Music)

    private struct DistributedPlayingRecord {
        let track: DetectedTrack
        let sequence: UInt64
        let receivedUptimeNs: UInt64
        var seenInCoreAudio: Bool
    }

    private enum DistributedPlayerState {
        case playing(DistributedPlayingRecord)
        case paused
    }

    private struct DistributedNotificationPayload: Sendable {
        let bundleID: String
        let sourceApp: String
        let playerState: String
        let name: String?
        let artist: String?
        let album: String?
        let trackID: String?
    }

    /// Parses a `DistributedNotificationCenter` playback notification from Spotify or Apple Music
    /// and immediately updates cached state and triggers a poll cycle on `pollQueue`.
    ///
    /// Kept `internal` so unit tests can exercise notification parsing and immediate propagation
    /// deterministically without posting global system notifications.
    func handleDistributedNotification(name: String, userInfo: [AnyHashable: Any]?) {
        let target: (bundleID: String, sourceApp: String)
        switch name {
        case Self.spotifyPlaybackNotificationName.rawValue:
            target = (Self.spotifyBundleID, "Spotify")
        case Self.appleMusicPlaybackNotificationName.rawValue:
            target = (Self.appleMusicBundleID, "Apple Music")
        default:
            return
        }

        guard let rawPlayerState = userInfo?["Player State"] as? String else {
            return
        }
        let normalizedState = rawPlayerState
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalizedState.isEmpty else { return }

        let payload = DistributedNotificationPayload(
            bundleID: target.bundleID,
            sourceApp: target.sourceApp,
            playerState: normalizedState,
            name: userInfo?["Name"] as? String,
            artist: userInfo?["Artist"] as? String,
            album: userInfo?["Album"] as? String,
            trackID: userInfo?["Track ID"] as? String
        )

        pollQueue.async { [weak self] in
            self?.applyDistributedNotificationOnQueue(payload)
        }
    }

    private func registerDistributedObserversLockedOnQueue() {
        guard observeDistributedNotifications else { return }
        unregisterDistributedObservers()

        let center = DistributedNotificationCenter.default()
        let names = [
            Self.spotifyPlaybackNotificationName,
            Self.appleMusicPlaybackNotificationName
        ]
        var newTokens: [NSObjectProtocol] = []
        newTokens.reserveCapacity(names.count)
        for notificationName in names {
            let token = center.addObserver(
                forName: notificationName,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                self?.handleDistributedNotification(
                    name: notification.name.rawValue,
                    userInfo: notification.userInfo
                )
            }
            newTokens.append(token)
        }

        stateLock.lock()
        let previousTokens = distributedObservers
        distributedObservers = newTokens
        stateLock.unlock()

        for observer in previousTokens {
            center.removeObserver(observer)
        }
    }

    private func unregisterDistributedObservers() {
        stateLock.lock()
        let observers = distributedObservers
        distributedObservers.removeAll()
        stateLock.unlock()

        guard !observers.isEmpty else { return }
        let center = DistributedNotificationCenter.default()
        for observer in observers {
            center.removeObserver(observer)
        }
    }

    private func applyDistributedNotificationOnQueue(_ payload: DistributedNotificationPayload) {
        // Ignore late in-flight notifications that raced with stop().
        guard isRunning else { return }

        switch payload.playerState {
        case "playing":
            guard let title = sanitizeMetadataField(payload.name) else {
                distributedState.removeValue(forKey: payload.bundleID)
                break
            }
            let artist = sanitizeMetadataField(payload.artist)
            let album = sanitizeMetadataField(payload.album)
            let artworkLocation: String?
            if payload.bundleID == Self.spotifyBundleID,
               let trackURI = sanitizeMetadataField(payload.trackID),
               ArtworkProcessor.spotifyOEmbedURL(forTrackURI: trackURI) != nil {
                artworkLocation = trackURI
            } else {
                artworkLocation = nil
            }
            let track = DetectedTrack(
                title: title,
                artist: artist,
                album: album,
                sourceApp: payload.sourceApp,
                artworkURL: artworkLocation
            )
            distributedEventSequence &+= 1
            distributedState[payload.bundleID] = .playing(
                DistributedPlayingRecord(
                    track: track,
                    sequence: distributedEventSequence,
                    receivedUptimeNs: nowUptimeNs(),
                    seenInCoreAudio: false
                )
            )

        case "paused", "stopped":
            distributedState[payload.bundleID] = .paused

        default:
            return
        }

        if isEnabled {
            performPollTickOnQueue()
        }
    }

    // MARK: - Poll Cycle

    private struct DetectedTrack: Equatable {
        let title: String
        let artist: String?
        let album: String?
        let sourceApp: String
        let artworkURL: String?
    }

    private struct ResolvedTrackResult {
        let track: DetectedTrack
        let hint: String?
    }

    private func performPollTickOnQueue() {
        guard isRunning, isEnabled else {
            return
        }

        // Clear cached distributed notification state for apps that have quit.
        for bundleID in Array(distributedState.keys) where !isAppRunning(bundleID) {
            distributedState.removeValue(forKey: bundleID)
        }
        for bundleID in Array(jsDisabledCooldownUntilNs.keys) where !isAppRunning(bundleID) {
            jsDisabledCooldownUntilNs.removeValue(forKey: bundleID)
        }

        let allowedPIDs = allowedPIDsProvider?()
        if let allowedPIDs, allowedPIDs.isEmpty {
            handleNoActiveTrackOnQueue()
            return
        }

        var candidates = audioAppsProvider(allowedPIDs)
        appendActiveDistributedCandidatesOnQueue(to: &candidates, allowedPIDs: allowedPIDs)

        guard !candidates.isEmpty else {
            handleNoActiveTrackOnQueue()
            return
        }

        if let resolved = resolveTrackOnQueue(from: candidates) {
            applyDetectedTrackOnQueue(resolved.track, hint: resolved.hint)
        } else {
            handleNoActiveTrackOnQueue()
        }
    }

    /// Bridges the brief CoreAudio `isPlayingAudio` lag right after Spotify / Apple Music posts
    /// a `DistributedNotificationCenter` `.playing` event (up to `distributedCoreAudioLagGraceNs`),
    /// while strictly honoring `allowedPIDs`. Once an app has been observed in CoreAudio and later
    /// stops outputting audio—or if CoreAudio never confirms output within the grace window—it is
    /// not resurrected as a phantom candidate.
    private func appendActiveDistributedCandidatesOnQueue(
        to candidates: inout [CandidateApp],
        allowedPIDs: Set<pid_t>?
    ) {
        guard !distributedState.isEmpty else { return }

        let existingBundles = Set(candidates.compactMap { normalizedScriptableBundleID(for: $0) })

        // Mark any `.playing` distributed record that CoreAudio currently confirms as outputting audio.
        for candidate in candidates where candidate.isPlayingAudio {
            if let bundleID = normalizedScriptableBundleID(for: candidate),
               case .playing(var record) = distributedState[bundleID],
               !record.seenInCoreAudio {
                record.seenInCoreAudio = true
                distributedState[bundleID] = .playing(record)
            }
        }

        let permittedBundles: Set<String>?
        if let allowedPIDs {
            var bundles = existingBundles
            for pid in allowedPIDs {
                if let normalized = Self.normalizedScriptableBundleID(forBundleID: pidBundleResolver(pid)) {
                    bundles.insert(normalized)
                }
            }
            permittedBundles = bundles
        } else {
            permittedBundles = nil
        }

        let now = nowUptimeNs()
        for (bundleID, state) in distributedState {
            guard case .playing(let record) = state else { continue }
            guard !existingBundles.contains(bundleID) else { continue }
            guard isAppRunning(bundleID) else { continue }
            guard !record.seenInCoreAudio else { continue }
            let elapsed = now >= record.receivedUptimeNs ? (now - record.receivedUptimeNs) : 0
            guard elapsed <= Self.distributedCoreAudioLagGraceNs else { continue }
            if let permittedBundles, !permittedBundles.contains(bundleID) {
                continue
            }
            candidates.append(
                CandidateApp(
                    pid: 0,
                    name: record.track.sourceApp,
                    bundleIdentifier: bundleID,
                    isPlayingAudio: false
                )
            )
        }
    }

    private enum PlayerQueryOutcome {
        case playing(DetectedTrack)
        case notPlaying
        case unavailable
    }

    private enum BrowserQueryOutcome {
        case playing(DetectedTrack, hint: String?)
        case paused
        case none(hint: String?)
    }

    private func handleNoActiveTrackOnQueue() {
        generation &+= 1
        cancelArtworkTaskLockedOnQueue()
        activeTrackInfo = nil
        activeHint = nil
        activeArtworkID = nil
        inFlightArtworkID = nil
        lastFailedArtworkID = nil
        emitIfChangedOnQueue(NowPlayingUpdate(info: nil, artworkJPEG: nil, hint: nil))
    }

    private func resolveTrackOnQueue(from candidates: [CandidateApp]) -> ResolvedTrackResult? {
        // Prioritize dedicated scriptable music apps first, then browsers, then other playing apps.
        // Within the same tier, prefer apps actively producing CoreAudio output, then most recent notification.
        let ordered = candidates.sorted { lhs, rhs in
            let lhsRank = candidatePriorityRank(lhs)
            let rhsRank = candidatePriorityRank(rhs)
            if lhsRank != rhsRank {
                return lhsRank > rhsRank
            }
            let lhsSeq = distributedPlayingSequenceOnQueue(for: lhs)
            let rhsSeq = distributedPlayingSequenceOnQueue(for: rhs)
            if lhsSeq != rhsSeq {
                return lhsSeq > rhsSeq
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        var queriedBundleIDs = Set<String>()
        var confirmedPausedBundleIDs = Set<String>()
        var pendingHint: String? = nil

        for app in ordered {
            guard let scriptBundleID = normalizedScriptableBundleID(for: app) else {
                continue
            }
            guard queriedBundleIDs.insert(scriptBundleID).inserted else {
                continue
            }
            // Check in Swift BEFORE reading cached notifications or compiling/executing
            // NSAppleScript so closed/uninstalled apps are never woken or queried.
            guard isAppRunning(scriptBundleID) else {
                distributedState.removeValue(forKey: scriptBundleID)
                jsDisabledCooldownUntilNs.removeValue(forKey: scriptBundleID)
                continue
            }

            // Priority 1 for Spotify & Apple Music: permission-free DistributedNotificationCenter state.
            // Checked BEFORE `deniedAutomationBundleIDs` so notifications continue to work even if
            // AppleEvents Automation was denied.
            if scriptBundleID == Self.spotifyBundleID || scriptBundleID == Self.appleMusicBundleID,
               let cachedState = distributedState[scriptBundleID] {
                switch cachedState {
                case .playing(let record):
                    return ResolvedTrackResult(track: record.track, hint: nil)
                case .paused:
                    confirmedPausedBundleIDs.insert(scriptBundleID)
                    continue
                }
            }

            if deniedAutomationBundleIDs.contains(scriptBundleID) {
                continue
            }

            if scriptBundleID == Self.spotifyBundleID {
                switch querySpotifyOnQueue() {
                case .playing(let track):
                    return ResolvedTrackResult(track: track, hint: nil)
                case .notPlaying:
                    confirmedPausedBundleIDs.insert(scriptBundleID)
                case .unavailable:
                    break
                }
            } else if scriptBundleID == Self.appleMusicBundleID {
                switch queryAppleMusicOnQueue() {
                case .playing(let track):
                    return ResolvedTrackResult(track: track, hint: nil)
                case .notPlaying:
                    confirmedPausedBundleIDs.insert(scriptBundleID)
                case .unavailable:
                    break
                }
            } else if Self.chromiumBundleIDs.contains(scriptBundleID) {
                let fallbackName = Self.friendlyBrowserName(bundleID: scriptBundleID, rawName: app.name)
                switch queryChromiumBrowserOnQueue(
                    bundleID: scriptBundleID,
                    fallbackAppName: fallbackName,
                    isPlayingAudio: app.isPlayingAudio
                ) {
                case .playing(let track, let hint):
                    return ResolvedTrackResult(track: track, hint: hint)
                case .paused:
                    confirmedPausedBundleIDs.insert(scriptBundleID)
                case .none(let hint):
                    if pendingHint == nil {
                        pendingHint = hint
                    }
                }
            } else if scriptBundleID == Self.safariBundleID {
                switch querySafariOnQueue(
                    fallbackAppName: "Safari",
                    isPlayingAudio: app.isPlayingAudio
                ) {
                case .playing(let track, let hint):
                    return ResolvedTrackResult(track: track, hint: hint)
                case .paused:
                    confirmedPausedBundleIDs.insert(scriptBundleID)
                case .none(let hint):
                    if pendingHint == nil {
                        pendingHint = hint
                    }
                }
            }
        }

        // Graceful fallback for actively playing audio apps (Electron Yandex Music, VLC, QuickTime,
        // or a scriptable app whose Automation permission was denied). Skip dedicated players that
        // explicitly reported a paused/stopped state while their CoreAudio output stream lingers.
        if let activeApp = ordered.first(where: { app in
            guard app.isPlayingAudio else { return false }
            if let scriptBundleID = normalizedScriptableBundleID(for: app),
               confirmedPausedBundleIDs.contains(scriptBundleID) {
                return false
            }
            return true
        }) {
            let displayName = friendlyFallbackAppName(for: activeApp)
            return ResolvedTrackResult(
                track: DetectedTrack(
                    title: displayName,
                    artist: nil,
                    album: nil,
                    sourceApp: displayName,
                    artworkURL: nil
                ),
                hint: pendingHint
            )
        }

        return nil
    }

    private func applyDetectedTrackOnQueue(_ track: DetectedTrack, hint: String?) {
        let fallbackPalette = ArtworkProcessor.fallbackPalette(forSourceApp: track.sourceApp)
        activeHint = hint

        if let artworkURL = validatedArtworkLocation(track.artworkURL) {
            let artworkID = ArtworkProcessor.stableArtworkID(for: artworkURL)
            if activeArtworkID != artworkID {
                lastFailedArtworkID = nil
            }
            activeArtworkID = artworkID

            if let cached = cachedArtworkOnQueue(forID: artworkID) {
                cancelArtworkTaskLockedOnQueue()
                let info = NowPlayingInfo(
                    title: track.title,
                    artist: track.artist,
                    album: track.album,
                    sourceApp: track.sourceApp,
                    isPlaying: true,
                    artworkID: cached.artworkID,
                    accentPrimaryRGB: cached.primaryRGB,
                    accentSecondaryRGB: cached.secondaryRGB
                )
                activeTrackInfo = info
                emitIfChangedOnQueue(NowPlayingUpdate(info: info, artworkJPEG: cached.jpegData, hint: hint))
                return
            }

            // Emit immediately with fallback palette so track title appears without waiting for network
            let immediateInfo = NowPlayingInfo(
                title: track.title,
                artist: track.artist,
                album: track.album,
                sourceApp: track.sourceApp,
                isPlaying: true,
                artworkID: artworkID,
                accentPrimaryRGB: fallbackPalette.primary,
                accentSecondaryRGB: fallbackPalette.secondary
            )
            activeTrackInfo = immediateInfo
            emitIfChangedOnQueue(NowPlayingUpdate(info: immediateInfo, artworkJPEG: nil, hint: hint))

            if inFlightArtworkID != artworkID && lastFailedArtworkID != artworkID {
                startArtworkFetchOnQueue(urlString: artworkURL, artworkID: artworkID)
            }
            return
        }

        // Track without remote artwork URL
        if activeArtworkID != nil || inFlightArtworkID != nil {
            generation &+= 1
        }
        cancelArtworkTaskLockedOnQueue()
        activeArtworkID = nil
        inFlightArtworkID = nil
        lastFailedArtworkID = nil

        let info = NowPlayingInfo(
            title: track.title,
            artist: track.artist,
            album: track.album,
            sourceApp: track.sourceApp,
            isPlaying: true,
            artworkID: nil,
            accentPrimaryRGB: fallbackPalette.primary,
            accentSecondaryRGB: fallbackPalette.secondary
        )
        activeTrackInfo = info
        emitIfChangedOnQueue(NowPlayingUpdate(info: info, artworkJPEG: nil, hint: hint))
    }

    // MARK: - Artwork Fetch & Bounded LRU Cache

    private func startArtworkFetchOnQueue(urlString: String, artworkID: String) {
        generation &+= 1
        let fetchGeneration = generation
        cancelArtworkTaskLockedOnQueue()
        inFlightArtworkID = artworkID
        let fetcher = artworkFetcher

        artworkFetchTask = Task(priority: .utility) { [weak self] in
            let processed = await fetcher(urlString)
            guard !Task.isCancelled else { return }

            self?.pollQueue.async { [weak self] in
                guard let self else { return }
                guard self.generation == fetchGeneration else { return }

                if self.inFlightArtworkID == artworkID {
                    self.inFlightArtworkID = nil
                    self.artworkFetchTask = nil
                }
                guard self.isRunning,
                      self.isEnabled,
                      self.activeArtworkID == artworkID,
                      var currentInfo = self.activeTrackInfo else {
                    return
                }
                guard let processed else {
                    // Avoid spamming the same broken artwork URL every 2 seconds while track stays active
                    self.lastFailedArtworkID = artworkID
                    return
                }

                let stored = ProcessedArtwork(
                    artworkID: artworkID,
                    jpegData: processed.jpegData,
                    primaryRGB: processed.primaryRGB,
                    secondaryRGB: processed.secondaryRGB
                )
                self.storeArtworkInCacheOnQueue(stored)

                currentInfo.artworkID = stored.artworkID
                currentInfo.accentPrimaryRGB = stored.primaryRGB
                currentInfo.accentSecondaryRGB = stored.secondaryRGB
                self.activeTrackInfo = currentInfo

                self.emitIfChangedOnQueue(
                    NowPlayingUpdate(info: currentInfo, artworkJPEG: stored.jpegData, hint: self.activeHint)
                )
            }
        }
    }

    private func cachedArtworkOnQueue(forID artworkID: String) -> ProcessedArtwork? {
        guard let cached = artworkCache[artworkID] else { return nil }
        if let existingIdx = artworkCacheOrder.firstIndex(of: artworkID) {
            artworkCacheOrder.remove(at: existingIdx)
        }
        artworkCacheOrder.append(artworkID)
        return cached
    }

    private func storeArtworkInCacheOnQueue(_ artwork: ProcessedArtwork) {
        let key = artwork.artworkID
        artworkCache[key] = artwork
        if let existingIdx = artworkCacheOrder.firstIndex(of: key) {
            artworkCacheOrder.remove(at: existingIdx)
        }
        artworkCacheOrder.append(key)

        while artworkCacheOrder.count > Self.maxArtworkCacheEntries {
            let evicted = artworkCacheOrder.removeFirst()
            artworkCache.removeValue(forKey: evicted)
        }
    }

    private func cancelTimerLockedOnQueue() {
        timer?.setEventHandler {}
        timer?.cancel()
        timer = nil
    }

    private func cancelArtworkTaskLockedOnQueue() {
        artworkFetchTask?.cancel()
        artworkFetchTask = nil
        inFlightArtworkID = nil
    }

    private func emitIfChangedOnQueue(_ update: NowPlayingUpdate) {
        guard update != lastEmittedUpdate else { return }
        lastEmittedUpdate = update

        let callback = onUpdate
        callback?(update)
    }

    // MARK: - AppleScript Queries

    private func querySpotifyOnQueue() -> PlayerQueryOutcome {
        let script = """
        if application id "\(Self.spotifyBundleID)" is running then
            tell application id "\(Self.spotifyBundleID)"
                set st to ""
                try
                    set st to player state as string
                on error errMsg number errNum
                    if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                end try
                if st is "playing" then
                    set sep to character id 31
                    set tName to ""
                    set tArtist to ""
                    set tAlbum to ""
                    set tArt to ""
                    try
                        set tName to name of current track
                    on error errMsg number errNum
                        if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                    end try
                    try
                        set tArtist to artist of current track
                    on error errMsg number errNum
                        if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                    end try
                    try
                        set tAlbum to album of current track
                    on error errMsg number errNum
                        if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                    end try
                    try
                        set tArt to artwork url of current track
                    on error errMsg number errNum
                        if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                    end try
                    if tName is missing value then set tName to ""
                    if tArtist is missing value then set tArtist to ""
                    if tAlbum is missing value then set tAlbum to ""
                    if tArt is missing value then set tArt to ""
                    return "PLAYING" & sep & tName & sep & tArtist & sep & tAlbum & sep & tArt
                else if st is not "" then
                    return "NOT_PLAYING"
                end if
            end tell
        end if
        return ""
        """

        guard let output = executeScriptResultOnQueue(script, bundleID: Self.spotifyBundleID) else {
            return .unavailable
        }
        let trimmedOutput = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOutput.isEmpty else {
            return .notPlaying
        }
        if trimmedOutput == "NOT_PLAYING" {
            return .notPlaying
        }

        let fields = output.components(separatedBy: Self.fieldSeparator)
        guard fields.count >= 2, fields[0] == "PLAYING" else {
            return .notPlaying
        }
        guard let title = sanitizeMetadataField(fields[1]) else {
            return .notPlaying
        }

        let artist = fields.count > 2 ? sanitizeMetadataField(fields[2]) : nil
        let album = fields.count > 3 ? sanitizeMetadataField(fields[3]) : nil
        let artworkURL = fields.count > 4 ? validatedHTTPArtworkURL(fields[4]) : nil
        return .playing(
            DetectedTrack(
                title: title,
                artist: artist,
                album: album,
                sourceApp: "Spotify",
                artworkURL: artworkURL
            )
        )
    }

    private func queryAppleMusicOnQueue() -> PlayerQueryOutcome {
        let script = """
        if application id "\(Self.appleMusicBundleID)" is running then
            tell application id "\(Self.appleMusicBundleID)"
                set st to ""
                try
                    set st to player state as string
                on error errMsg number errNum
                    if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                end try
                if st is "playing" then
                    set sep to character id 31
                    set tName to ""
                    set tArtist to ""
                    set tAlbum to ""
                    try
                        set tName to name of current track
                    on error errMsg number errNum
                        if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                    end try
                    try
                        set tArtist to artist of current track
                    on error errMsg number errNum
                        if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                    end try
                    try
                        set tAlbum to album of current track
                    on error errMsg number errNum
                        if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                    end try
                    if tName is missing value then set tName to ""
                    if tArtist is missing value then set tArtist to ""
                    if tAlbum is missing value then set tAlbum to ""
                    return "PLAYING" & sep & tName & sep & tArtist & sep & tAlbum
                else if st is not "" then
                    return "NOT_PLAYING"
                end if
            end tell
        end if
        return ""
        """

        guard let output = executeScriptResultOnQueue(script, bundleID: Self.appleMusicBundleID) else {
            return .unavailable
        }
        let trimmedOutput = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOutput.isEmpty else {
            return .notPlaying
        }
        if trimmedOutput == "NOT_PLAYING" {
            return .notPlaying
        }

        let fields = output.components(separatedBy: Self.fieldSeparator)
        guard fields.count >= 2, fields[0] == "PLAYING" else {
            return .notPlaying
        }
        guard let title = sanitizeMetadataField(fields[1]) else {
            return .notPlaying
        }

        let artist = fields.count > 2 ? sanitizeMetadataField(fields[2]) : nil
        let album = fields.count > 3 ? sanitizeMetadataField(fields[3]) : nil
        return .playing(
            DetectedTrack(
                title: title,
                artist: artist,
                album: album,
                sourceApp: "Apple Music",
                artworkURL: nil
            )
        )
    }

    private struct BrowserTabRecord {
        let isActiveFrontTab: Bool
        let windowIndex: Int?
        let tabIndex: Int?
        let title: String
        let url: String
    }

    private struct MediaSessionPayload: Decodable {
        let t: String?
        let a: String?
        let al: String?
        let img: String?
    }

    enum MediaSessionParseResult: Equatable {
        case track(title: String, artist: String?, album: String?, sourceApp: String, artworkURL: String?)
        case paused
        case jsError(code: Int, message: String)
        case empty
    }

    private func queryChromiumBrowserOnQueue(
        bundleID: String,
        fallbackAppName: String,
        isPlayingAudio: Bool
    ) -> BrowserQueryOutcome {
        guard Self.chromiumBundleIDs.contains(bundleID) else { return .none(hint: nil) }

        // Uses `active tab of w` (not `active tab index`) so the exact same AppleScript
        // compiles cleanly across Chrome, Yandex Browser, Brave, Edge, AND Arc, while emitting
        // real `(wIdx, tIdx)` indices on every record without duplicating the active tab.
        // If window 1 has > 30 tabs and the active tab lies past index 30, it is appended with
        // `tIdx = 0` so `buildMediaSessionAppleScript` targets `active tab of window 1`.
        let script = """
        if application id "\(bundleID)" is running then
            tell application id "\(bundleID)"
                set sep to character id 31
                set recSep to character id 30
                set outStr to ""
                set winCount to 0
                try
                    set winCount to count of windows
                on error errMsg number errNum
                    if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                end try
                if winCount > 5 then set winCount to 5
                set scanned to 0
                repeat with wIdx from 1 to winCount
                    try
                        set w to window wIdx
                        set hasAct to false
                        set actTitle to ""
                        set actURL to ""
                        if wIdx is 1 then
                            try
                                set actTab to active tab of w
                                try
                                    set actTitle to title of actTab
                                on error errMsg number errNum
                                    if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                                end try
                                try
                                    set actURL to URL of actTab
                                on error errMsg number errNum
                                    if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                                end try
                                if actTitle is missing value then set actTitle to ""
                                if actURL is missing value then set actURL to ""
                                set hasAct to true
                            on error errMsg number errNum
                                if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                            end try
                        end if
                        set tabCount to 0
                        try
                            set tabCount to count of tabs of w
                        on error errMsg number errNum
                            if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                        end try
                        repeat with tIdx from 1 to tabCount
                            if scanned >= 30 then exit repeat
                            set scanned to scanned + 1
                            try
                                set t to tab tIdx of w
                                set tTitle to ""
                                set tURL to ""
                                try
                                    set tTitle to title of t
                                on error errMsg number errNum
                                    if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                                end try
                                try
                                    set tURL to URL of t
                                on error errMsg number errNum
                                    if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                                end try
                                if tTitle is missing value then set tTitle to ""
                                if tURL is missing value then set tURL to ""
                                set isAct to "0"
                                if hasAct and wIdx is 1 and tURL is actURL and tTitle is actTitle then
                                    set isAct to "1"
                                    set hasAct to false
                                end if
                                if outStr is not "" then set outStr to outStr & recSep
                                set outStr to outStr & isAct & sep & (wIdx as string) & sep & (tIdx as string) & sep & tTitle & sep & tURL
                            on error errMsg number errNum
                                if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                            end try
                        end repeat
                        if hasAct and wIdx is 1 then
                            if outStr is not "" then set outStr to outStr & recSep
                            set outStr to outStr & "1" & sep & "1" & sep & "0" & sep & actTitle & sep & actURL
                        end if
                    on error errMsg number errNum
                        if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                    end try
                    if scanned >= 30 then exit repeat
                end repeat
                return outStr
            end tell
        end if
        return ""
        """

        guard let output = executeScriptOnQueue(script, bundleID: bundleID) else {
            return .none(hint: nil)
        }
        return resolveBrowserOutputOnQueue(
            output,
            bundleID: bundleID,
            isSafari: false,
            fallbackAppName: fallbackAppName,
            isPlayingAudio: isPlayingAudio
        )
    }

    private func querySafariOnQueue(
        fallbackAppName: String,
        isPlayingAudio: Bool
    ) -> BrowserQueryOutcome {
        let script = """
        if application id "\(Self.safariBundleID)" is running then
            tell application id "\(Self.safariBundleID)"
                set sep to character id 31
                set recSep to character id 30
                set outStr to ""
                set winCount to 0
                try
                    set winCount to count of windows
                on error errMsg number errNum
                    if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                end try
                if winCount > 5 then set winCount to 5
                set scanned to 0
                repeat with wIdx from 1 to winCount
                    try
                        set w to window wIdx
                        set curTabIndex to 0
                        set sawAct to false
                        try
                            set curTabIndex to index of current tab of w
                        on error errMsg number errNum
                            if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                        end try
                        set tabCount to 0
                        try
                            set tabCount to count of tabs of w
                        on error errMsg number errNum
                            if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                        end try
                        repeat with tIdx from 1 to tabCount
                            if scanned >= 30 then exit repeat
                            set scanned to scanned + 1
                            try
                                set t to tab tIdx of w
                                set tTitle to ""
                                set tURL to ""
                                try
                                    set tTitle to name of t
                                on error errMsg number errNum
                                    if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                                end try
                                try
                                    set tURL to URL of t
                                on error errMsg number errNum
                                    if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                                end try
                                if tTitle is missing value then set tTitle to ""
                                if tURL is missing value then set tURL to ""
                                set isAct to "0"
                                if wIdx is 1 and tIdx is curTabIndex then
                                    set isAct to "1"
                                    set sawAct to true
                                end if
                                if outStr is not "" then set outStr to outStr & recSep
                                set outStr to outStr & isAct & sep & (wIdx as string) & sep & (tIdx as string) & sep & tTitle & sep & tURL
                            on error errMsg number errNum
                                if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                            end try
                        end repeat
                        if wIdx is 1 and (not sawAct) and curTabIndex > 0 and curTabIndex <= tabCount then
                            try
                                set curT to tab curTabIndex of w
                                set curTitle to ""
                                set curURL to ""
                                try
                                    set curTitle to name of curT
                                on error errMsg number errNum
                                    if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                                end try
                                try
                                    set curURL to URL of curT
                                on error errMsg number errNum
                                    if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                                end try
                                if curTitle is missing value then set curTitle to ""
                                if curURL is missing value then set curURL to ""
                                if outStr is not "" then set outStr to outStr & recSep
                                set outStr to outStr & "1" & sep & "1" & sep & (curTabIndex as string) & sep & curTitle & sep & curURL
                            on error errMsg number errNum
                                if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                            end try
                        end if
                    on error errMsg number errNum
                        if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                    end try
                    if scanned >= 30 then exit repeat
                end repeat
                return outStr
            end tell
        end if
        return ""
        """

        guard let output = executeScriptOnQueue(script, bundleID: Self.safariBundleID) else {
            return .none(hint: nil)
        }
        return resolveBrowserOutputOnQueue(
            output,
            bundleID: Self.safariBundleID,
            isSafari: true,
            fallbackAppName: fallbackAppName,
            isPlayingAudio: isPlayingAudio
        )
    }

    private func resolveBrowserOutputOnQueue(
        _ output: String,
        bundleID: String,
        isSafari: Bool,
        fallbackAppName: String,
        isPlayingAudio: Bool
    ) -> BrowserQueryOutcome {
        let tabs = parseBrowserTabRecords(fromScriptOutput: output)
        guard !tabs.isEmpty else { return .none(hint: nil) }

        let musicTabs = tabs
            .filter { BrowserTrackTitleParser.isMusicURL($0.url) }
            .sorted { lhs, rhs in
                let lhsScore = BrowserTrackTitleParser.musicURLPriority(lhs.url) + (lhs.isActiveFrontTab ? 10 : 0)
                let rhsScore = BrowserTrackTitleParser.musicURLPriority(rhs.url) + (rhs.isActiveFrontTab ? 10 : 0)
                if lhsScore != rhsScore {
                    return lhsScore > rhsScore
                }
                if lhs.isActiveFrontTab != rhs.isActiveFrontTab {
                    return lhs.isActiveFrontTab
                }
                return (lhs.windowIndex ?? Int.max, lhs.tabIndex ?? Int.max)
                    < (rhs.windowIndex ?? Int.max, rhs.tabIndex ?? Int.max)
            }

        let jsCandidates = Array(musicTabs.prefix(Self.maxMediaSessionTabQueries)).filter {
            $0.windowIndex != nil && $0.tabIndex != nil
        }

        var browserHint: String? = nil
        var pausedTabKeys = Set<String>()
        var allQueriedTabsPaused = false

        if !jsCandidates.isEmpty {
            let now = nowUptimeNs()
            if let cooldownUntil = jsDisabledCooldownUntilNs[bundleID], now < cooldownUntil {
                browserHint = Self.browserJavaScriptHint(bundleID: bundleID)
            } else {
                var attemptedCount = 0
                var pausedCount = 0

                for tab in jsCandidates {
                    guard !deniedAutomationBundleIDs.contains(bundleID),
                          let wIdx = tab.windowIndex,
                          let tIdx = tab.tabIndex else {
                        break
                    }

                    attemptedCount += 1
                    let jsScript = buildMediaSessionAppleScript(
                        bundleID: bundleID,
                        isSafari: isSafari,
                        windowIndex: wIdx,
                        tabIndex: tIdx
                    )

                    guard let jsOutput = executeScriptResultOnQueue(jsScript, bundleID: bundleID) else {
                        if deniedAutomationBundleIDs.contains(bundleID) {
                            break
                        }
                        continue
                    }

                    switch parseMediaSessionResult(jsOutput, tabURL: tab.url, fallbackAppName: fallbackAppName) {
                    case .track(let title, let artist, let album, let sourceApp, let artworkURL):
                        jsDisabledCooldownUntilNs.removeValue(forKey: bundleID)
                        return .playing(
                            DetectedTrack(
                                title: title,
                                artist: artist,
                                album: album,
                                sourceApp: sourceApp,
                                artworkURL: artworkURL
                            ),
                            hint: nil
                        )

                    case .paused:
                        jsDisabledCooldownUntilNs.removeValue(forKey: bundleID)
                        pausedCount += 1
                        pausedTabKeys.insert("\(wIdx):\(tIdx)")

                    case .jsError(let code, let message):
                        if Self.isJavaScriptAppleEventsDisabledError(code: code, message: message) {
                            jsDisabledCooldownUntilNs[bundleID] = nowUptimeNs() &+ Self.jsDisabledRetryCooldownNs
                            let detail = message.isEmpty ? "JavaScript from Apple Events disabled" : message
                            MeshLogger.shared.logRateLimited(
                                key: "nowplaying.js.disabled.\(bundleID)",
                                minIntervalSeconds: 60.0,
                                level: .info,
                                category: .system,
                                "NowPlaying: JavaScript from Apple Events disabled in \(bundleID) (err=\(code)): \(detail)"
                            )
                            browserHint = Self.browserJavaScriptHint(bundleID: bundleID)
                            break
                        } else {
                            let detail = message.isEmpty ? "unknown JS error" : message
                            MeshLogger.shared.logRateLimited(
                                key: "nowplaying.js.error.\(bundleID).\(code)",
                                minIntervalSeconds: 60.0,
                                level: .warning,
                                category: .system,
                                "NowPlaying: MediaSession JS error in \(bundleID) (err=\(code)): \(detail)"
                            )
                        }

                    case .empty:
                        jsDisabledCooldownUntilNs.removeValue(forKey: bundleID)
                    }

                    if browserHint != nil {
                        break
                    }
                }

                if attemptedCount > 0 && pausedCount == attemptedCount {
                    allQueriedTabsPaused = true
                    if attemptedCount == musicTabs.count {
                        return .paused
                    }
                }
            }
        }

        // Fallback 1: Parse track metadata from non-paused browser tab titles (works when JS is
        // disabled, on sites that expose track info in document.title, or on a 3rd+ music tab).
        let eligibleTabs = pausedTabKeys.isEmpty ? tabs : tabs.filter { tab in
            guard let wIdx = tab.windowIndex, let tIdx = tab.tabIndex else { return true }
            return !pausedTabKeys.contains("\(wIdx):\(tIdx)")
        }
        if let parsedTrack = selectBestBrowserTrack(fromTabs: eligibleTabs, fallbackAppName: fallbackAppName) {
            return .playing(parsedTrack, hint: browserHint)
        }

        // Fallback 2: If the browser is actively outputting audio and a known music streaming tab
        // is open (e.g. music.yandex.ru with catalog/SEO title while JS is disabled), show the
        // streaming service name and palette instead of generic browser name, together with the
        // JavaScript enable hint.
        let eligibleMusicTabs = pausedTabKeys.isEmpty ? musicTabs : musicTabs.filter { tab in
            guard let wIdx = tab.windowIndex, let tIdx = tab.tabIndex else { return true }
            return !pausedTabKeys.contains("\(wIdx):\(tIdx)")
        }
        if isPlayingAudio,
           !allQueriedTabsPaused,
           let topMusicTab = eligibleMusicTabs.first,
           let musicSourceName = BrowserTrackTitleParser.sourceAppName(forURL: topMusicTab.url) {
            return .playing(
                DetectedTrack(
                    title: musicSourceName,
                    artist: nil,
                    album: nil,
                    sourceApp: musicSourceName,
                    artworkURL: nil
                ),
                hint: browserHint
            )
        }

        if !pausedTabKeys.isEmpty {
            return .paused
        }

        return .none(hint: browserHint)
    }

    private func buildMediaSessionAppleScript(
        bundleID: String,
        isSafari: Bool,
        windowIndex: Int,
        tabIndex: Int
    ) -> String {
        if isSafari {
            let tabTarget = (tabIndex == 0)
                ? "current tab of window \(windowIndex)"
                : "tab \(tabIndex) of window \(windowIndex)"
            return """
            if application id "\(Self.safariBundleID)" is running then
                tell application id "\(Self.safariBundleID)"
                    try
                        set res to do JavaScript "\(Self.mediaSessionJavaScript)" in \(tabTarget)
                        if res is missing value then return ""
                        return res as string
                    on error errMsg number errNum
                        if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                        return "__JS_ERR__:" & (errNum as string) & ":" & errMsg
                    end try
                end tell
            end if
            return ""
            """
        }

        let tabTarget = (tabIndex == 0)
            ? "active tab of window \(windowIndex)"
            : "tab \(tabIndex) of window \(windowIndex)"
        return """
        if application id "\(bundleID)" is running then
            tell application id "\(bundleID)"
                try
                    set res to execute \(tabTarget) javascript "\(Self.mediaSessionJavaScript)"
                    if res is missing value then return ""
                    return res as string
                on error errMsg number errNum
                    if errNum is -1743 or errNum is -1744 then error errMsg number errNum
                    return "__JS_ERR__:" & (errNum as string) & ":" & errMsg
                end try
            end tell
        end if
        return ""
        """
    }

    func parseMediaSessionResult(
        _ rawOutput: String,
        tabURL: String,
        fallbackAppName: String
    ) -> MediaSessionParseResult {
        let trimmed = rawOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .empty
        }
        if trimmed == "__PAUSED__" {
            return .paused
        }
        if trimmed.hasPrefix("__JS_ERR__:") {
            let remainder = String(trimmed.dropFirst("__JS_ERR__:".count))
            if let colonIdx = remainder.firstIndex(of: ":") {
                let codeStr = String(remainder[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                let message = String(remainder[remainder.index(after: colonIdx)...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return .jsError(code: Int(codeStr) ?? -1, message: message)
            }
            return .jsError(code: Int(remainder) ?? -1, message: remainder)
        }

        guard let data = trimmed.data(using: .utf8),
              let payload = try? JSONDecoder().decode(MediaSessionPayload.self, from: data),
              let title = sanitizeMetadataField(payload.t) else {
            return .empty
        }

        let artist = sanitizeMetadataField(payload.a)
        let album = sanitizeMetadataField(payload.al)
        let normalizedArtwork = Self.normalizeMediaSessionArtworkURL(payload.img)
        let artworkURL = validatedArtworkLocation(normalizedArtwork)
        let sourceApp = BrowserTrackTitleParser.sourceAppName(forURL: tabURL) ?? fallbackAppName

        return .track(
            title: title,
            artist: artist,
            album: album,
            sourceApp: sourceApp,
            artworkURL: artworkURL
        )
    }

    static func normalizeMediaSessionArtworkURL(_ raw: String?) -> String? {
        guard let trimmed = nonEmptyTrimmed(raw) else { return nil }
        if trimmed.hasPrefix("//") {
            return "https:" + trimmed
        }
        return trimmed
    }

    static func isJavaScriptAppleEventsDisabledError(code: Int, message: String) -> Bool {
        if code == 12 || code == -1708 {
            return true
        }
        let lowered = message.lowercased()
        return lowered.contains("javascript")
            || lowered.contains("apple events")
            || lowered.contains("разрешить javascript")
    }

    static func browserJavaScriptHint(bundleID: String) -> String {
        if bundleID == safariBundleID {
            return "Для трека и обложки в Safari включите: Разработка → Разрешить JavaScript из Apple Events"
        }
        let browserName = friendlyBrowserName(bundleID: bundleID, rawName: "браузере")
        return "Для трека и обложки в \(browserName): Вид → Разработчикам → Разрешить JavaScript из Apple Events"
    }

    private func parseBrowserTabRecords(fromScriptOutput output: String) -> [BrowserTabRecord] {
        guard !output.isEmpty else { return [] }

        let records = output.components(separatedBy: Self.recordSeparator)
        var parsed: [BrowserTabRecord] = []
        parsed.reserveCapacity(records.count)

        for record in records {
            let fields = record.components(separatedBy: Self.fieldSeparator)
            if fields.count >= 5,
               let wIdx = Int(fields[1]), wIdx > 0,
               let tIdx = Int(fields[2]), tIdx >= 0 {
                let isActiveFrontTab = (fields[0] == "1")
                let tabURL = fields[fields.count - 1]
                let tabTitle = fields[3..<(fields.count - 1)].joined(separator: " ")
                parsed.append(
                    BrowserTabRecord(
                        isActiveFrontTab: isActiveFrontTab,
                        windowIndex: wIdx,
                        tabIndex: tIdx,
                        title: tabTitle,
                        url: tabURL
                    )
                )
            } else if fields.count >= 3 {
                // Backward-compatible 3-field format (<isActive>\u{1F}<title>\u{1F}<url>)
                parsed.append(
                    BrowserTabRecord(
                        isActiveFrontTab: fields[0] == "1",
                        windowIndex: nil,
                        tabIndex: nil,
                        title: fields[1],
                        url: fields[2]
                    )
                )
            }
        }
        return parsed
    }

    private func selectBestBrowserTrack(
        fromTabs tabs: [BrowserTabRecord],
        fallbackAppName: String
    ) -> DetectedTrack? {
        var bestScore = Int.min
        var bestTrack: ParsedBrowserTrack?

        for tab in tabs {
            guard let parsed = BrowserTrackTitleParser.parse(
                tabTitle: tab.title,
                urlString: tab.url.isEmpty ? nil : tab.url,
                fallbackAppName: fallbackAppName
            ) else {
                continue
            }

            let urlPriority = BrowserTrackTitleParser.musicURLPriority(tab.url)
            // Prefer dedicated music tabs over YouTube, breaking ties in favor of the active front tab
            let activeBonus = tab.isActiveFrontTab ? 10 : 0
            let artistBonus = (parsed.artist != nil) ? 1 : 0
            let score = urlPriority + activeBonus + artistBonus

            if score > bestScore {
                bestScore = score
                bestTrack = parsed
            }
        }

        guard let bestTrack else { return nil }
        return DetectedTrack(
            title: bestTrack.title,
            artist: bestTrack.artist,
            album: nil,
            sourceApp: bestTrack.sourceApp,
            artworkURL: nil
        )
    }

    private func executeScriptOnQueue(_ source: String, bundleID: String) -> String? {
        guard let output = executeScriptResultOnQueue(source, bundleID: bundleID) else {
            return nil
        }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : output
    }

    /// Executes AppleScript and distinguishes `.success` (even if output is empty) from `.automationDenied` / `.failed`.
    private func executeScriptResultOnQueue(_ source: String, bundleID: String) -> String? {
        switch appleScriptRunner(source, bundleID) {
        case .success(let output):
            return output
        case .automationDenied:
            if deniedAutomationBundleIDs.insert(bundleID).inserted {
                MeshLogger.shared.info(
                    category: .system,
                    "NowPlaying: Automation (AppleEvents) access denied for \(bundleID) (-1743/-1744); falling back to notifications/app name."
                )
            }
            return nil
        case .failed(let code, let message):
            let detail = message.isEmpty ? "unknown error" : message
            MeshLogger.shared.logRateLimited(
                key: "nowplaying.applescript.fail.\(bundleID).\(code)",
                minIntervalSeconds: 60.0,
                level: .warning,
                category: .system,
                "NowPlaying: AppleScript failed for \(bundleID) (err=\(code)): \(detail)"
            )
            return nil
        }
    }

    // MARK: - Candidate Classification & Normalization

    private func candidatePriorityRank(_ app: CandidateApp) -> Int {
        guard let scriptID = normalizedScriptableBundleID(for: app) else {
            return app.isPlayingAudio ? 10 : 0
        }
        if scriptID == Self.spotifyBundleID || scriptID == Self.appleMusicBundleID {
            return app.isPlayingAudio ? 105 : 100
        }
        if Self.chromiumBundleIDs.contains(scriptID) || scriptID == Self.safariBundleID {
            return app.isPlayingAudio ? 85 : 80
        }
        return 10
    }

    private func distributedPlayingSequenceOnQueue(for app: CandidateApp) -> UInt64 {
        guard let scriptID = normalizedScriptableBundleID(for: app),
              case .playing(let record) = distributedState[scriptID] else {
            return 0
        }
        return record.sequence
    }

    private func normalizedScriptableBundleID(for app: CandidateApp) -> String? {
        Self.normalizedScriptableBundleID(forBundleID: app.bundleIdentifier)
    }

    static func normalizedScriptableBundleID(forBundleID bundleIdentifier: String?) -> String? {
        guard let rawBundleID = nonEmptyTrimmed(bundleIdentifier) else {
            return nil
        }

        if allKnownScriptableBundleIDs.contains(rawBundleID) {
            return rawBundleID
        }

        let lowered = rawBundleID.lowercased()

        // CoreAudio Process Tap often reports browser/player audio under helper sub-bundles
        // (e.g. com.google.Chrome.helper, com.google.Chrome.helper.renderer,
        // ru.yandex.desktop.yandex-browser.helper, company.thebrowser.Browser.helper).
        for knownID in allKnownScriptableBundleIDs {
            let knownLower = knownID.lowercased()
            if lowered == knownLower || lowered.hasPrefix(knownLower + ".") {
                return knownID
            }
        }

        // Safari renders audio inside com.apple.WebKit.WebContent / GPU helper processes
        if lowered.hasPrefix("com.apple.webkit.") {
            return safariBundleID
        }

        return nil
    }

    static func friendlyBrowserName(bundleID: String, rawName: String) -> String {
        switch bundleID {
        case "com.google.Chrome": return "Google Chrome"
        case "ru.yandex.desktop.yandex-browser": return "Яндекс Браузер"
        case "company.thebrowser.Browser": return "Arc"
        case "com.brave.Browser": return "Brave"
        case "com.microsoft.edgemac": return "Microsoft Edge"
        case "com.apple.Safari": return "Safari"
        default: return rawName
        }
    }

    private func friendlyFallbackAppName(for app: CandidateApp) -> String {
        if let bundleID = app.bundleIdentifier {
            let lowered = bundleID.lowercased()
            if lowered == Self.spotifyBundleID.lowercased()
                || lowered.hasPrefix(Self.spotifyBundleID.lowercased() + ".") {
                return "Spotify"
            }
            if lowered == Self.appleMusicBundleID.lowercased()
                || lowered.hasPrefix(Self.appleMusicBundleID.lowercased() + ".") {
                return "Apple Music"
            }
            if lowered.hasPrefix("ru.yandex.desktop.music") || lowered.hasPrefix("ru.yandex.music") {
                return "Яндекс Музыка"
            }
            if let scriptID = normalizedScriptableBundleID(for: app) {
                // Only label generic WebKit helpers as Safari when Safari is actually running
                if scriptID == Self.safariBundleID,
                   lowered.hasPrefix("com.apple.webkit."),
                   !isAppRunning(Self.safariBundleID) {
                    return sanitizeMetadataField(app.name) ?? app.name
                }
                return Self.friendlyBrowserName(bundleID: scriptID, rawName: app.name)
            }
        }
        return sanitizeMetadataField(app.name) ?? app.name
    }

    private func sanitizeMetadataField(_ value: String?) -> String? {
        guard let raw = Self.nonEmptyTrimmed(value) else { return nil }
        if raw.lowercased() == "missing value" {
            return nil
        }

        let maxScalars = Self.maxMetadataFieldLength * 4
        var scalars: [Unicode.Scalar] = []
        scalars.reserveCapacity(min(raw.unicodeScalars.count, Self.maxMetadataFieldLength * 2))
        var lastWasSpace = true

        for scalar in raw.unicodeScalars {
            if scalars.count >= maxScalars {
                break
            }
            let v = scalar.value
            if v == 0x0009 || v == 0x000A || v == 0x000D || v == 0x00A0
                || CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !lastWasSpace {
                    scalars.append(" ")
                    lastWasSpace = true
                }
                continue
            }
            if v < 0x0020 || (v >= 0x007F && v <= 0x009F)
                || (v >= 0x202A && v <= 0x202E)
                || (v >= 0x2066 && v <= 0x2069) {
                continue
            }
            scalars.append(scalar)
            lastWasSpace = false
        }

        if lastWasSpace && !scalars.isEmpty {
            scalars.removeLast()
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
        guard !cleaned.isEmpty else { return nil }
        if cleaned.count <= Self.maxMetadataFieldLength {
            return cleaned
        }
        return String(cleaned.prefix(Self.maxMetadataFieldLength))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func validatedArtworkLocation(_ value: String?) -> String? {
        if let httpURL = validatedHTTPArtworkURL(value) {
            return httpURL
        }
        guard let trimmed = Self.nonEmptyTrimmed(value),
              ArtworkProcessor.spotifyOEmbedURL(forTrackURI: trimmed) != nil else {
            return nil
        }
        return trimmed
    }

    private func validatedHTTPArtworkURL(_ value: String?) -> String? {
        guard let trimmed = Self.nonEmptyTrimmed(value),
              trimmed.lowercased() != "missing value",
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    // MARK: - Live macOS Implementations

    private static func isBundleRunning(_ bundleID: String) -> Bool {
        NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID)
            .contains { !$0.isTerminated }
    }

    private static func allowedNormalizedBundles(
        for allowedPIDs: Set<pid_t>,
        audioApps: [(pid: pid_t, bundleID: String?)]
    ) -> Set<String> {
        var allowedBundles = Set<String>()
        for entry in audioApps where allowedPIDs.contains(entry.pid) {
            if let normalized = normalizedScriptableBundleID(forBundleID: entry.bundleID) {
                allowedBundles.insert(normalized)
            }
        }
        for pid in allowedPIDs {
            if let runningApp = NSRunningApplication(processIdentifier: pid),
               let normalized = normalizedScriptableBundleID(forBundleID: runningApp.bundleIdentifier) {
                allowedBundles.insert(normalized)
            }
        }
        return allowedBundles
    }

    private static func liveCandidateApps(allowedPIDs: Set<pid_t>?) -> [CandidateApp] {
        if #available(macOS 14.2, *) {
            let apps = AudioProcessList.listAudioApps(excludingSelf: true)
            let allowedBundles: Set<String>
            if let allowedPIDs {
                allowedBundles = allowedNormalizedBundles(
                    for: allowedPIDs,
                    audioApps: apps.map { ($0.id, $0.bundleIdentifier) }
                )
            } else {
                allowedBundles = []
            }

            return apps.compactMap { app in
                guard app.isPlayingAudio else { return nil }
                if let allowedPIDs {
                    let pidMatched = allowedPIDs.contains(app.id)
                    let bundleMatched = normalizedScriptableBundleID(forBundleID: app.bundleIdentifier)
                        .map { allowedBundles.contains($0) } ?? false
                    guard pidMatched || bundleMatched else {
                        return nil
                    }
                }
                return CandidateApp(
                    pid: app.id,
                    name: app.name,
                    bundleIdentifier: app.bundleIdentifier,
                    isPlayingAudio: true
                )
            }
        } else {
            let selfPID = ProcessInfo.processInfo.processIdentifier
            let running = NSWorkspace.shared.runningApplications
            let allowedBundles: Set<String>
            if let allowedPIDs {
                allowedBundles = allowedNormalizedBundles(
                    for: allowedPIDs,
                    audioApps: running.map { ($0.processIdentifier, $0.bundleIdentifier) }
                )
            } else {
                allowedBundles = []
            }

            return running.compactMap { app in
                let pid = app.processIdentifier
                guard !app.isTerminated, pid > 0, pid != selfPID else { return nil }
                guard let bundleID = app.bundleIdentifier,
                      allKnownScriptableBundleIDs.contains(bundleID) else {
                    return nil
                }
                if let allowedPIDs {
                    let pidMatched = allowedPIDs.contains(pid)
                    let bundleMatched = allowedBundles.contains(bundleID)
                    guard pidMatched || bundleMatched else {
                        return nil
                    }
                }
                return CandidateApp(
                    pid: pid,
                    name: app.localizedName ?? bundleID,
                    bundleIdentifier: bundleID,
                    isPlayingAudio: false
                )
            }
        }
    }

    static func classifyAppleScriptError(errorNumber: Int, message: String) -> AppleScriptResult {
        if errorNumber == -1743 || errorNumber == -1744 {
            return .automationDenied
        }
        return .failed(errorNumber, message)
    }

    private static func runLiveAppleScript(source: String, bundleID: String) -> AppleScriptResult {
        // Double-check in Swift before compiling NSAppleScript so we never trigger app launch
        // or terminology resolution errors for a closed/uninstalled app.
        guard isBundleRunning(bundleID) else {
            return .failed(-600, "Application is not running")
        }
        guard let appleScript = NSAppleScript(source: source) else {
            return .failed(-1, "Failed to initialize NSAppleScript")
        }
        var errorDict: NSDictionary?
        let descriptor = appleScript.executeAndReturnError(&errorDict)
        if let errorDict {
            let errorNumber = (errorDict[NSAppleScript.errorNumber] as? Int)
                ?? (errorDict[NSAppleScript.errorNumber] as? NSNumber)?.intValue
                ?? -1
            let errorMessage = (errorDict[NSAppleScript.errorMessage] as? String)
                ?? (errorDict[NSAppleScript.errorBriefMessage] as? String)
                ?? ""
            return classifyAppleScriptError(errorNumber: errorNumber, message: errorMessage)
        }
        return .success(descriptor.stringValue ?? "")
    }
}
