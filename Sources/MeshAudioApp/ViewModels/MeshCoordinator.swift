import Foundation
import MeshAudioIO
import MeshCore
import MeshNet
import Network
import os
import SystemConfiguration

// MARK: - AppMode

/// Top-level operating mode for this MeshAudio node.
public enum AppMode: Equatable, Sendable {
    case selecting
    case master
    case client
}

// MARK: - ClientHotPathState

/// Micro-locked state shared between `@MainActor` UI actions and `MeshClient`'s
/// real-time / network callbacks so audio playback config updates and 500 ms telemetry
/// collection never hop through `@MainActor`.
///
/// Crucially, `CoreAudioPlayer.updateConfig(...)` is invoked *inside* `os_unfair_lock`
/// (it only writes POD structs under brief unfair locks with zero I/O or blocking) so
/// concurrent `onConfigUpdate` (network callback queue) and `setClientLocalMuted`
/// (`@MainActor`) calls are strictly serialized and can never overwrite each other with
/// stale mute or speaker configuration values.
internal final class ClientHotPathState: @unchecked Sendable {
    private let lock: os_unfair_lock_t
    private var _localMuted: Bool = false
    private var _speakerConfig: SpeakerConfig = SpeakerConfig()
    private var _masterGainDb: Double = 0.0
    private var _masterMuted: Bool = false
    private var _calibrationBypassActive: Bool = false
    private var _lastLocatePingID: UUID? = nil

    init(initialLocalMuted: Bool = false) {
        self.lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.lock.initialize(to: os_unfair_lock())
        self._localMuted = initialLocalMuted
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    var localMuted: Bool {
        os_unfair_lock_lock(lock)
        let value = _localMuted
        os_unfair_lock_unlock(lock)
        return value
    }

    func applyLocalMuted(_ muted: Bool, to player: CoreAudioPlayer?) {
        os_unfair_lock_lock(lock)
        _localMuted = muted
        player?.updateConfig(
            _speakerConfig,
            masterGainDb: _masterGainDb,
            masterMuted: _masterMuted,
            localMuted: _localMuted,
            calibrationBypassActive: _calibrationBypassActive
        )
        os_unfair_lock_unlock(lock)
    }

    func applyRemoteConfig(_ msg: ConfigUpdateMessage, to player: CoreAudioPlayer?) {
        os_unfair_lock_lock(lock)
        _speakerConfig = msg.speakerConfig
        _masterGainDb = msg.masterGainDb
        _masterMuted = msg.masterMuted
        _calibrationBypassActive = msg.calibrationBypassActive ?? false
        player?.updateConfig(
            _speakerConfig,
            masterGainDb: _masterGainDb,
            masterMuted: _masterMuted,
            localMuted: _localMuted,
            calibrationBypassActive: _calibrationBypassActive
        )
        os_unfair_lock_unlock(lock)
    }

    /// Atomically deduplicates incoming locate pings on the network callback queue so the
    /// audio chime schedules immediately without waiting for `@MainActor` and never replays.
    /// Suppresses locate chimes while `calibrationBypassActive` is true.
    func shouldTriggerLocatePing(_ ping: LocatePingCommand) -> Bool {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        if _lastLocatePingID == ping.id {
            return false
        }
        _lastLocatePingID = ping.id
        return !_calibrationBypassActive
    }

    /// Clears locate-ping deduplication state across client reconnects.
    func resetLocatePingDeduplication() {
        os_unfair_lock_lock(lock)
        _lastLocatePingID = nil
        os_unfair_lock_unlock(lock)
    }
}

// MARK: - CaptureFilterShadowState

/// Micro-locked shadow of Master's audio capture filter (`captureAllSystem` / `selectedAppPIDs`)
/// so `NowPlayingDetector` can query permitted PIDs from its `.utility` queue without touching `@MainActor`.
private final class CaptureFilterShadowState: @unchecked Sendable {
    private let lock: os_unfair_lock_t
    private var captureAllSystem: Bool
    private var selectedAppPIDs: Set<pid_t>

    init(captureAllSystem: Bool = true, selectedAppPIDs: Set<pid_t> = []) {
        self.lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.lock.initialize(to: os_unfair_lock())
        self.captureAllSystem = captureAllSystem
        self.selectedAppPIDs = selectedAppPIDs
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    func update(captureAllSystem: Bool, selectedAppPIDs: Set<pid_t>) {
        os_unfair_lock_lock(lock)
        self.captureAllSystem = captureAllSystem
        self.selectedAppPIDs = selectedAppPIDs
        os_unfair_lock_unlock(lock)
    }

    func allowedPIDs() -> Set<pid_t>? {
        os_unfair_lock_lock(lock)
        let result: Set<pid_t>? = captureAllSystem ? nil : selectedAppPIDs
        os_unfair_lock_unlock(lock)
        return result
    }
}

// MARK: - ClientCodecStreamTracker

/// Micro-locked tracker ensuring `AACDecoder` is cleanly reset when a Master switches
/// live from `AAC 256` to `PCM` (so returning to `AAC 256` later never mixes stale MDCT
/// overlap-add filterbank state from the prior AAC segment).
private final class ClientCodecStreamTracker: @unchecked Sendable {
    private let lock: os_unfair_lock_t
    private var receivedEncodedSinceReset: Bool = false

    init() {
        self.lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.lock.initialize(to: os_unfair_lock())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    func noteEncodedPacket() {
        os_unfair_lock_lock(lock)
        receivedEncodedSinceReset = true
        os_unfair_lock_unlock(lock)
    }

    func resetDecoderIfSwitchingFromEncoded(_ decoder: AACDecoder?) {
        os_unfair_lock_lock(lock)
        let shouldReset = receivedEncodedSinceReset
        receivedEncodedSinceReset = false
        os_unfair_lock_unlock(lock)
        if shouldReset {
            decoder?.reset()
        }
    }

    func noteReset() {
        os_unfair_lock_lock(lock)
        receivedEncodedSinceReset = false
        os_unfair_lock_unlock(lock)
    }
}

// MARK: - PeerTelemetryInbox

/// Micro-locked inbox updated directly on `MeshServer`'s callback queue so incoming
/// client telemetry packets never wake `@MainActor` individually. `MeshCoordinator`'s
/// 1 Hz timer snapshots this inbox into `TelemetryStore`.
private final class PeerTelemetryInbox: @unchecked Sendable {
    private let lock: os_unfair_lock_t
    private var storage: [UUID: ClientTelemetry] = [:]

    init() {
        self.lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.lock.initialize(to: os_unfair_lock())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    func update(peerId: UUID, telemetry: ClientTelemetry) {
        os_unfair_lock_lock(lock)
        storage[peerId] = telemetry
        os_unfair_lock_unlock(lock)
    }

    func remove(peerId: UUID) {
        os_unfair_lock_lock(lock)
        storage.removeValue(forKey: peerId)
        os_unfair_lock_unlock(lock)
    }

    func removeAll() {
        os_unfair_lock_lock(lock)
        storage.removeAll(keepingCapacity: false)
        os_unfair_lock_unlock(lock)
    }

    func telemetry(for peerId: UUID) -> ClientTelemetry? {
        os_unfair_lock_lock(lock)
        let value = storage[peerId]
        os_unfair_lock_unlock(lock)
        return value
    }

    func snapshot() -> [UUID: ClientTelemetry] {
        os_unfair_lock_lock(lock)
        let copy = storage
        os_unfair_lock_unlock(lock)
        return copy
    }
}

// MARK: - MasterAudioBroadcastPipeline

/// Thread-safe audio encoding/batching pipeline executing directly on `ProcessTapCapture`'s
/// `.userInteractive` delivery queue with ZERO `@MainActor` hops.
///
/// Always feeds raw 10 ms PCM chunks to the Master's local `CoreAudioPlayer`, while encoding
/// (`AAC 256` default) or batching (`PCM Lossless`) wire packets for `MeshServer` and
/// tracking live TX wire bitrate and packet rate.
internal final class MasterAudioBroadcastPipeline: @unchecked Sendable {
    private let lock = NSLock()
    private var codecMode: AudioCodecMode
    private var latencyMode: LatencyMode
    private var aacEncoder: AACEncoder?
    private let pcmBatcher: PCMBatcher
    private var bytesSentSinceLastTick: UInt64 = 0
    private var packetsSentSinceLastTick: UInt64 = 0

    init(codecMode: AudioCodecMode, latencyMode: LatencyMode) {
        self.codecMode = codecMode
        self.latencyMode = latencyMode
        let aacBatchCount = latencyMode == .video ? 1 : 2
        let pcmBatchFrames = latencyMode == .video ? 960 : 1920
        self.pcmBatcher = PCMBatcher(framesPerBatch: pcmBatchFrames)

        do {
            self.aacEncoder = try AACEncoder(bitrate: 256_000, packetsPerBatch: aacBatchCount)
        } catch {
            self.aacEncoder = nil
            MeshLogger.shared.error(
                category: .audio,
                "Failed to initialize AACEncoder (\(error)); falling back to PCM batching"
            )
        }
    }

    func update(codecMode newCodec: AudioCodecMode, latencyMode newLatency: LatencyMode) {
        let aacBatchCount = newLatency == .video ? 1 : 2
        let pcmBatchFrames = newLatency == .video ? 960 : 1920

        lock.lock()
        let codecChanged = newCodec != codecMode
        codecMode = newCodec
        latencyMode = newLatency

        if newCodec == .aac256 && aacEncoder == nil {
            do {
                aacEncoder = try AACEncoder(bitrate: 256_000, packetsPerBatch: aacBatchCount)
            } catch {
                MeshLogger.shared.error(
                    category: .audio,
                    "Failed to lazily initialize AACEncoder (\(error)); staying on PCM batching"
                )
            }
        }

        aacEncoder?.setPacketsPerBatch(aacBatchCount)
        pcmBatcher.setFramesPerBatch(pcmBatchFrames)

        if codecChanged {
            aacEncoder?.reset()
            pcmBatcher.reset()
        }
        lock.unlock()
    }

    func reset() {
        lock.lock()
        aacEncoder?.reset()
        pcmBatcher.reset()
        bytesSentSinceLastTick = 0
        packetsSentSinceLastTick = 0
        lock.unlock()
    }

    func consumeWireStats() -> (bytes: UInt64, packets: UInt64) {
        lock.lock()
        let bytes = bytesSentSinceLastTick
        let packets = packetsSentSinceLastTick
        bytesSentSinceLastTick = 0
        packetsSentSinceLastTick = 0
        lock.unlock()
        return (bytes, packets)
    }

    func processCapturedChunk(
        _ chunk: AudioChunkPacket,
        localPlayer: CoreAudioPlayer?,
        server: MeshServer?
    ) {
        // 1. Always deliver raw 10 ms PCM directly to Master's local player for minimal latency.
        localPlayer?.enqueue(chunk: chunk)

        // 2. Encode or batch for network transmission under lock, then broadcast outside lock.
        var encodedBatches: [EncodedAudioChunkPacket] = []
        var pcmBatches: [AudioChunkPacket] = []

        lock.lock()
        if codecMode == .aac256, let encoder = aacEncoder {
            do {
                encodedBatches = try encoder.encode(chunk: chunk)
                for batch in encodedBatches {
                    let wireBytes = WireFrame.headerSize
                        + EncodedAudioChunkPacket.fixedHeaderSize
                        + (batch.packetSizes.count * 2)
                        + batch.payloadData.count
                    bytesSentSinceLastTick &+= UInt64(wireBytes)
                    packetsSentSinceLastTick &+= 1
                }
            } catch {
                MeshLogger.shared.logRateLimited(
                    key: "master.aac.encode.error",
                    minIntervalSeconds: 5.0,
                    level: .error,
                    category: .audio,
                    "AACEncoder failed (\(error)); falling back to raw PCM chunk"
                )
                pcmBatches = [chunk]
                let wireBytes = WireFrame.headerSize + AudioChunkPacket.headerSize + chunk.pcmData.count
                bytesSentSinceLastTick &+= UInt64(wireBytes)
                packetsSentSinceLastTick &+= 1
            }
        } else {
            pcmBatches = pcmBatcher.append(chunk: chunk)
            for batched in pcmBatches {
                let wireBytes = WireFrame.headerSize + AudioChunkPacket.headerSize + batched.pcmData.count
                bytesSentSinceLastTick &+= UInt64(wireBytes)
                packetsSentSinceLastTick &+= 1
            }
        }
        lock.unlock()

        guard let server else { return }
        for batch in encodedBatches {
            server.broadcastEncodedAudio(batch)
        }
        for batched in pcmBatches {
            server.broadcastAudio(batched)
        }
    }
}

// MARK: - PeerStabilityState

private struct PeerStabilityState {
    var lastUnderrunCount: UInt64
    var lastDroppedChunks: UInt64
    var recentEvents: [(timestampNs: UInt64, underruns: UInt64, drops: UInt64)] = []
    var consecutiveHighJitterSeconds: Int = 0
}

// MARK: - MeshCoordinator

/// Central application coordinator owning the Master & Client lifecycles,
/// layout planning, DSP configuration syncing, and SwiftUI published state.
///
/// Threading guarantee:
/// - All UI-facing state mutations execute on `@MainActor`.
/// - High-frequency runtime telemetry publishes exclusively through `telemetryStore`
///   at 1 Hz so `MeshCoordinator` never triggers full-window or `MenuBarExtra` re-layouts.
/// - Real-time audio hot paths (`ProcessTapCapture.onAudioChunk`, `MeshClient.onAudioChunk`,
///   `MeshClient.onEncodedAudioChunk`, `MeshClient.onWillReconnect`, `MeshClient.onConfigUpdate`
///   player update, and `MeshClient.telemetryProvider`) execute directly on high-priority
///   audio/network queues with ZERO `@MainActor` hops.
@MainActor
final class MeshCoordinator: ObservableObject {

    // MARK: Isolated Telemetry Store (NOT @Published!)

    public let telemetryStore = TelemetryStore()

    // MARK: Published Shared State

    @Published var mode: AppMode = .selecting
    @Published var localIdentity: PeerIdentity
    @Published var errorMessage: String?
    @Published var statusBanner: String?

    // MARK: Published Master State

    @Published var isMasterStarting: Bool = false
    @Published var isMasterRunning: Bool = false
    @Published var captureNeedsRetry: Bool = false
    @Published var serverTCPPort: UInt16?
    @Published var serverUDPPort: UInt16?
    @Published var localIPs: [String] = []
    @Published var latencyMode: LatencyMode = .music
    @Published var audioCodecMode: AudioCodecMode = .aac256
    @Published private(set) var autoWeakWiFiBanner: String? = nil
    @Published var layoutPreset: LayoutPreset = .auto
    @Published var crossoverHz: Double = AudioConstants.defaultCrossoverHz
    @Published var masterGainDb: Double = 0.0
    @Published var masterMuted: Bool = false
    @Published var masterBroadcastOnly: Bool = false
    @Published var captureAllSystem: Bool = true
    @Published var selectedAppPIDs: Set<pid_t> = []
    @Published var availableAudioApps: [AudioAppInfo] = []
    @Published var connectedPeers: [PeerIdentity] = []
    @Published var speakerConfigs: [UUID: SpeakerConfig] = [:]
    @Published var lastClickSentAt: Date?

    // Master Volume Sync & Lock State
    @Published var volumeSyncLockEnabled: Bool = true
    @Published var syncedSystemVolume: Float = 0.5
    @Published var syncedSystemMuted: Bool = false

    // Master Acoustic Calibration State
    @Published private(set) var isCalibrating: Bool = false
    @Published private(set) var calibrationProgressText: String = ""
    @Published private(set) var calibrationProgressFraction: Double = 0.0
    @Published private(set) var calibrationNoiseReport: NoiseFloorReport? = nil
    @Published private(set) var calibrationResults: [SpeakerCalibrationResult] = []
    @Published private(set) var calibrationAppliedDelays: [UUID: Double] = [:]
    @Published private(set) var preCalibrationDelays: [UUID: Double]? = nil
    @Published private(set) var calibrationError: String? = nil
    @Published private(set) var calibrationWarning: String? = nil

    // Master Interactive 2D Sound Stage State (v1.1.0)
    @Published public private(set) var stagePositions: [UUID: StageLayoutEngine.StagePoint] = [:]
    @Published public private(set) var stageLayoutSnapshot: StageLayoutSnapshot = StageLayoutSnapshot(
        nodes: [],
        calibrated: false
    )
    @Published public private(set) var highlightedStageNodeId: UUID? = nil
    @Published public private(set) var stageHighlightToken: UInt64 = 0

    // Master Now Playing Sync State (v1.1.0)
    @Published public var nowPlayingSyncEnabled: Bool = true
    @Published public private(set) var masterNowPlaying: NowPlayingInfo? = nil
    @Published public private(set) var masterNowPlayingArtwork: Data? = nil
    @Published public private(set) var nowPlayingHint: String? = nil

    var canHostMaster: Bool {
        if #available(macOS 14.2, *) {
            return true
        } else {
            return false
        }
    }

    /// Speakers eligible to participate in acoustic microphone delay calibration.
    var activeCalibrationSpeakers: [PeerIdentity] {
        var active: [PeerIdentity] = []
        if !masterBroadcastOnly {
            active.append(localIdentity)
        }
        for peer in connectedPeers {
            let isLocalMuted = peerTelemetryInbox.telemetry(for: peer.id)?.localMuted
                ?? latestPeerTelemetry[peer.id]?.localMuted
                ?? false
            if !isLocalMuted {
                active.append(peer)
            }
        }
        return active
    }

    /// `true` when Master is running, not already calibrating, and at least 2 active speakers exist.
    var canRunAcousticCalibration: Bool {
        isMasterRunning && !isCalibrating && activeCalibrationSpeakers.count >= 2
    }

    // MARK: Published Client State

    @Published var discoveredMasters: [DiscoveredMaster] = []
    @Published public var preferAWDL: Bool = true {
        didSet {
            client?.preferAWDL = preferAWDL
        }
    }
    @Published var clientState: MeshClientState = .disconnected
    @Published var clientLocalMuted: Bool = false
    @Published var activeClientConfig: SpeakerConfig?
    @Published var activeClientMasterMuted: Bool = false
    @Published var activeClientLatencyMs: Int = LatencyMode.music.targetLatencyMs
    @Published private(set) var activeClientCodec: AudioCodecMode = .aac256
    @Published var manualHost: String = ""
    @Published var manualPortText: String = ""
    @Published private(set) var clientVolumeLocked: Bool = false
    @Published private(set) var clientSyncedVolume: Float? = nil
    @Published private(set) var clientSyncedMuted: Bool = false
    @Published private(set) var clientVolumeRevertNotice: Bool = false
    @Published private(set) var activeClientCalibrationBypass: Bool = false

    // Client Now Playing, Sound Stage & Locate Flash State (v1.1.0)
    @Published public private(set) var clientNowPlaying: NowPlayingInfo? = nil
    @Published public private(set) var clientNowPlayingArtwork: Data? = nil
    @Published public private(set) var clientStageLayout: StageLayoutSnapshot? = nil
    @Published public private(set) var clientLocateFlashActive: Bool = false
    @Published public private(set) var clientLocateFlashToken: UInt64 = 0

    // MARK: Computed UI Helpers

    /// `true` while either Master or Client 1 Hz telemetry timer is running and driving
    /// `TelemetryStore` diagnostics updates. Non-`@Published` to avoid UI invalidation.
    var isTelemetryTimerActive: Bool {
        masterTelemetryTimerTask != nil || clientTelemetryTimerTask != nil
    }

    /// `true` when either Master is running or Client is actively connecting/connected/reconnecting.
    var isSessionActive: Bool {
        switch mode {
        case .selecting:
            return false
        case .master:
            return isMasterRunning
        case .client:
            return clientState != .disconnected
        }
    }

    /// `true` when Master startup or capture failed and the user can retry directly from the banner.
    var canRetryMaster: Bool {
        guard mode == .master else { return false }
        return (!isMasterRunning && !isMasterStarting) || captureNeedsRetry
    }

    /// Primary `IP:port` string for manual client fallback display.
    var primaryManualAddress: String? {
        guard let port = serverTCPPort, let ip = localIPs.first else {
            return nil
        }
        if ip.contains(":") {
            return "[\(ip)]:\(port)"
        }
        return "\(ip):\(port)"
    }

    /// Human-readable Russian status line for the MenuBarExtra and headers.
    var conciseStatusText: String {
        switch mode {
        case .selecting:
            return "Ожидание выбора режима"
        case .master:
            if isMasterStarting {
                return "Мастер: запуск…"
            }
            if !isMasterRunning {
                return "Мастер: ошибка запуска"
            }
            let count = connectedPeers.count
            if count == 0 {
                return masterBroadcastOnly ? "Мастер (молчит) · нет колонок" : "Мастер активен · 0 колонок"
            }
            return "Мастер · подключено: \(count)"
        case .client:
            switch clientState {
            case .disconnected:
                return "Колонка · поиск мастера"
            case .connecting(let target):
                return "Подключение к \(target)…"
            case .connected(let master):
                if let roleName = activeClientConfig?.role.shortName {
                    return "Подключено к \(master.name) (\(roleName))"
                }
                return "Подключено к \(master.name)"
            case .reconnecting(let attempt, _):
                return "Переподключение (попытка \(attempt))…"
            }
        }
    }

    /// Short human-readable Russian summary of the current layout arrangement.
    var autoLayoutSummary: String {
        let hz = Int(crossoverHz.rounded())
        let allPeers = orderedMasterPeers()
        let activePeers = masterBroadcastOnly ? allPeers.filter { !$0.isMaster } : allPeers
        let pros = activePeers.filter { $0.deviceClass == .macBookPro }
        let nonPros = activePeers.filter { $0.deviceClass != .macBookPro }

        switch layoutPreset {
        case .auto:
            if activePeers.isEmpty {
                return "Мастер молчит · подключите MacBook Air для начала воспроизведения"
            }
            if !pros.isEmpty {
                switch nonPros.count {
                case 0:
                    if pros.count == 1 {
                        return "Авто: MacBook Pro играет полный диапазон (L+R)"
                    } else {
                        return "Авто стерео: MacBook Pro распределены на L / R"
                    }
                case 1:
                    return "Авто стерео + бас: Pro = L + моно-бас, Air = R с HPF \(hz) Гц"
                default:
                    return "Авто 2.1: Pro = саб + центр, Air = L / R с HPF \(hz) Гц"
                }
            } else {
                if nonPros.count == 1 {
                    let prefix = masterBroadcastOnly ? "Трансляция (мастер молчит): " : "Авто: "
                    return "\(prefix)1 колонка играет полный диапазон (L+R)"
                } else {
                    let prefix = masterBroadcastOnly ? "Трансляция (мастер молчит): " : "Авто стерео: "
                    return "\(prefix)колонки распределены на L / R"
                }
            }
        case .system21:
            return "Пресет 2.1: ведущий MacBook = сабвуфер, остальные = сателлиты с HPF \(hz) Гц"
        case .stereoWithBass:
            return "Пресет «Стерео + Бас»: ведущий MacBook = L + моно-бас, остальные = R с HPF \(hz) Гц"
        case .allFull:
            return "Пресет «Все полные»: каждый Mac воспроизводит полный диапазон (L+R)"
        case .manual:
            return "Ручная настройка ролей и кроссовера (\(hz) Гц)"
        }
    }

    // MARK: Private Engine References

    private let sleepPreventer = SleepPreventer()

    // Master objects
    private var server: MeshServer?
    private var masterPlayer: CoreAudioPlayer?
    private var masterVolumeController: SystemVolumeController?
    private var masterBroadcastPipeline: MasterAudioBroadcastPipeline?
    private var nowPlayingDetector: NowPlayingDetector?
    private let captureFilterShadow = CaptureFilterShadowState()
    private var stageHighlightClearTask: Task<Void, Never>?
    /// Optional test observer capturing every outgoing `ConfigUpdateMessage` dispatched by Master.
    internal var onMasterConfigDispatchForTesting: ((UUID, ConfigUpdateMessage) -> Void)?
    /// Plain non-published peer telemetry mirror flushed into `telemetryStore` at 1 Hz.
    private var latestPeerTelemetry: [UUID: ClientTelemetry] = [:]
    private let peerTelemetryInbox = PeerTelemetryInbox()
    private var masterTelemetryTimerTask: Task<Void, Never>?
    private var lastMasterStatsTickNs: UInt64 = 0
    private var lastPerfLogTimeNs: UInt64 = 0
    private var peerStabilityStates: [UUID: PeerStabilityState] = [:]
    private var manualMusicCooldownUntilNs: UInt64 = 0
    /// Stored type-erased because `ProcessTapCapture` is `@available(macOS 14.2, *)` while
    /// `MeshCoordinator` targets macOS 13.0+.
    private var captureStorage: AnyObject?
    private var masterStartupTask: Task<Void, Never>?
    private var masterSessionGeneration: UInt64 = 0
    private var previousBroadcastOnly: Bool = false
    private var isCalibrationBypassActive: Bool = false
    private var calibrationGeneration: UInt64 = 0
    private var calibrationTask: Task<Void, Never>?
    private var activeMicRecorder: MicrophoneRecorder?
    /// Remembers per-peer trims/delays across brief disconnects.
    private var savedSpeakerConfigs: [UUID: SpeakerConfig] = [:]
    /// Leading+trailing throttle state for continuous slider drags (35 ms window) so dragging
    /// gain/delay/crossover never floods TCP while discrete toggles & test clicks send immediately.
    private static let sliderNetworkThrottleNs: UInt64 = 35_000_000
    private static let weakWiFiRollingWindowNs: UInt64 = 10_000_000_000 // 10 s
    private static let manualMusicCooldownDurationNs: UInt64 = 60_000_000_000 // 60 s
    private static let perfLogIntervalNs: UInt64 = 60_000_000_000 // 60 s
    private var lastNetworkConfigPushTimeNs: UInt64 = 0
    private var pendingNetworkConfigPushTask: Task<Void, Never>?
    private var pendingBroadcastAll: Bool = false
    private var pendingDirtyPeerIDs: Set<UUID> = []

    // Client objects
    private var browser: MeshBrowser?
    private var client: MeshClient?
    private var clientPlayer: CoreAudioPlayer?
    private var clientAACDecoder: AACDecoder?
    private var clientVolumeController: SystemVolumeController?
    private var clientVolumeRevertNoticeTask: Task<Void, Never>?
    /// Per-connection hot-path state so in-flight callbacks from an older `MeshClient`
    /// can never contaminate a newly opened connection.
    private var clientHotState: ClientHotPathState?
    private var clientTelemetryTimerTask: Task<Void, Never>?
    private var clientSessionGeneration: UInt64 = 0
    private var clientConnectionGeneration: UInt64 = 0
    private var clientCachedArtworkID: String? = nil
    private var lastHandledLocatePingID: UUID? = nil
    private var clientLocateFlashTask: Task<Void, Never>?

    @available(macOS 14.2, *)
    private var processTapCapture: ProcessTapCapture? {
        get { captureStorage as? ProcessTapCapture }
        set { captureStorage = newValue }
    }

    // MARK: Initialization

    init() {
        self.localIdentity = PeerIdentity(
            id: UUID(),
            name: Self.resolveLocalComputerName(),
            deviceClass: DeviceClass.current(),
            modelIdentifier: DeviceClass.currentModelIdentifier(),
            isMaster: false
        )
    }

    deinit {
        masterStartupTask?.cancel()
        masterTelemetryTimerTask?.cancel()
        clientTelemetryTimerTask?.cancel()
        stageHighlightClearTask?.cancel()
        clientLocateFlashTask?.cancel()
        pendingNetworkConfigPushTask?.cancel()
        clientVolumeRevertNoticeTask?.cancel()
        calibrationTask?.cancel()
        if let detector = nowPlayingDetector {
            detector.onUpdate = nil
            detector.stop()
        }
    }

    // MARK: Mode Navigation & Shutdown

    /// Enters Master mode, starts local `CoreAudioPlayer` FIRST (for HAL self-exclusion),
    /// binds `MeshServer` (TCP + UDP + Bonjour/AWDL), and starts `ProcessTapCapture`.
    func enterMasterMode() {
        guard canHostMaster else {
            errorMessage = "Режим «Мастер» требует macOS 14.2 или новее для захвата системного звука."
            return
        }

        stopAll()
        mode = .master
        localIdentity.isMaster = true
        errorMessage = nil
        statusBanner = "Запуск мастера…"
        isMasterStarting = true
        isMasterRunning = false
        captureNeedsRetry = false
        serverTCPPort = nil
        serverUDPPort = nil
        connectedPeers = []
        latestPeerTelemetry = [:]
        peerTelemetryInbox.removeAll()
        peerStabilityStates.removeAll()
        autoWeakWiFiBanner = nil
        manualMusicCooldownUntilNs = 0
        telemetryStore.reset()
        lastClickSentAt = nil
        previousBroadcastOnly = masterBroadcastOnly
        resetCalibrationUIState()

        refreshAudioApps()
        localIPs = MeshServer.localIPAddresses()

        // Seed initial speaker layout containing Master itself.
        replanConfigsLocally(wasBroadcastOnly: previousBroadcastOnly)

        masterSessionGeneration &+= 1
        let generation = masterSessionGeneration

        masterStartupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.startMasterPipeline(generation: generation)
        }
    }

    /// Retries starting Master mode after a startup error, or retries audio capture after a
    /// capture source error while Master is already running.
    func retryMaster() {
        guard mode == .master else { return }
        if !isMasterRunning {
            enterMasterMode()
        } else if captureNeedsRetry {
            applyCaptureSourceChange()
        }
    }

    /// Enters Client (Speaker) mode and starts Bonjour/AWDL discovery for Masters.
    func enterClientMode() {
        stopAll()
        mode = .client
        localIdentity.isMaster = false
        errorMessage = nil
        statusBanner = nil
        discoveredMasters = []
        clientState = .disconnected
        clientLocalMuted = false
        activeClientConfig = nil
        activeClientMasterMuted = false
        activeClientLatencyMs = LatencyMode.music.targetLatencyMs
        activeClientCodec = .aac256
        resetClientV11State()
        telemetryStore.reset()
        clientHotState = nil

        clientSessionGeneration &+= 1
        let sessionGen = clientSessionGeneration

        let newBrowser = MeshBrowser()
        newBrowser.onMastersChanged = { [weak self] masters in
            Task { @MainActor [weak self] in
                guard let self, self.clientSessionGeneration == sessionGen else { return }
                self.discoveredMasters = masters
            }
        }
        newBrowser.onError = { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.clientSessionGeneration == sessionGen else { return }
                self.errorMessage = "Ошибка поиска по сети: \(error.localizedDescription)"
            }
        }
        browser = newBrowser
        newBrowser.startBrowsing()
    }

    /// Stops any active Master or Client session and returns to the Mode Selector screen.
    func returnToModeSelector() {
        stopAll()
        mode = .selecting
        localIdentity.isMaster = false
        errorMessage = nil
        statusBanner = nil
    }

    /// Synchronously stops all audio capture/playback, network sockets, Bonjour browsers,
    /// timers, and power assertions. Safe to invoke multiple times or on termination.
    func stopAll() {
        masterSessionGeneration &+= 1
        clientSessionGeneration &+= 1
        clientConnectionGeneration &+= 1

        tearDownMasterResources()
        tearDownActiveClientConnection()

        if let br = browser {
            br.onMastersChanged = nil
            br.onError = nil
            br.stopBrowsing()
            browser = nil
        }

        sleepPreventer.end()

        isMasterStarting = false
        isMasterRunning = false
        captureNeedsRetry = false
        serverTCPPort = nil
        serverUDPPort = nil
        connectedPeers = []
        latestPeerTelemetry = [:]
        peerTelemetryInbox.removeAll()
        peerStabilityStates.removeAll()
        autoWeakWiFiBanner = nil
        manualMusicCooldownUntilNs = 0
        discoveredMasters = []
        clientState = .disconnected
        clientLocalMuted = false
        activeClientConfig = nil
        activeClientMasterMuted = false
        activeClientCodec = .aac256
        telemetryStore.reset()
        statusBanner = nil
        resetCalibrationUIState()
        resetMasterV11State()
        resetClientV11State()
    }

    private func resetMasterV11State() {
        stageHighlightClearTask?.cancel()
        stageHighlightClearTask = nil
        if highlightedStageNodeId != nil {
            highlightedStageNodeId = nil
        }
        if !stagePositions.isEmpty {
            stagePositions = [:]
        }
        let emptyStage = StageLayoutSnapshot(nodes: [], calibrated: false)
        if stageLayoutSnapshot != emptyStage {
            stageLayoutSnapshot = emptyStage
        }
        if masterNowPlaying != nil {
            masterNowPlaying = nil
        }
        if masterNowPlayingArtwork != nil {
            masterNowPlayingArtwork = nil
        }
        if nowPlayingHint != nil {
            nowPlayingHint = nil
        }
    }

    private func resetClientV11State() {
        clientLocateFlashTask?.cancel()
        clientLocateFlashTask = nil
        if clientNowPlaying != nil {
            clientNowPlaying = nil
        }
        if clientNowPlayingArtwork != nil {
            clientNowPlayingArtwork = nil
        }
        clientCachedArtworkID = nil
        if clientStageLayout != nil {
            clientStageLayout = nil
        }
        if clientLocateFlashActive {
            clientLocateFlashActive = false
        }
        lastHandledLocatePingID = nil
    }

    private func resetCalibrationUIState() {
        isCalibrating = false
        calibrationProgressText = ""
        calibrationProgressFraction = 0.0
        calibrationNoiseReport = nil
        calibrationResults = []
        calibrationAppliedDelays = [:]
        preCalibrationDelays = nil
        calibrationError = nil
        calibrationWarning = nil
    }

    private func tearDownMasterResources() {
        masterStartupTask?.cancel()
        masterStartupTask = nil

        masterTelemetryTimerTask?.cancel()
        masterTelemetryTimerTask = nil
        lastMasterStatsTickNs = 0
        lastPerfLogTimeNs = 0
        peerStabilityStates.removeAll()
        peerTelemetryInbox.removeAll()
        latestPeerTelemetry = [:]

        calibrationGeneration &+= 1
        calibrationTask?.cancel()
        calibrationTask = nil
        if let recorder = activeMicRecorder {
            recorder.stop()
            activeMicRecorder = nil
        }
        isCalibrationBypassActive = false
        isCalibrating = false
        calibrationProgressText = ""
        calibrationProgressFraction = 0.0

        if let volController = masterVolumeController {
            volController.onMasterVolumeChanged = nil
            volController.stop()
            masterVolumeController = nil
        }

        stageHighlightClearTask?.cancel()
        stageHighlightClearTask = nil
        if highlightedStageNodeId != nil {
            highlightedStageNodeId = nil
        }

        if let detector = nowPlayingDetector {
            detector.onUpdate = nil
            detector.stop()
            nowPlayingDetector = nil
        }
        if masterNowPlaying != nil {
            masterNowPlaying = nil
        }
        if masterNowPlayingArtwork != nil {
            masterNowPlayingArtwork = nil
        }
        if nowPlayingHint != nil {
            nowPlayingHint = nil
        }

        pendingNetworkConfigPushTask?.cancel()
        pendingNetworkConfigPushTask = nil
        pendingBroadcastAll = false
        pendingDirtyPeerIDs.removeAll()
        lastNetworkConfigPushTimeNs = 0

        if #available(macOS 14.2, *) {
            if let capture = processTapCapture {
                capture.onAudioChunk = nil
                capture.stop()
                processTapCapture = nil
            }
        } else {
            captureStorage = nil
        }

        masterBroadcastPipeline?.reset()
        masterBroadcastPipeline = nil

        if let player = masterPlayer {
            player.stop()
            masterPlayer = nil
        }

        if let srv = server {
            srv.onPeerConnected = nil
            srv.onPeerDisconnected = nil
            srv.onTelemetryReceived = nil
            srv.onServerStateChanged = nil
            srv.onError = nil
            srv.stop()
            server = nil
        }
    }

    private func failMasterSession(errorMessage message: String) {
        masterSessionGeneration &+= 1
        tearDownMasterResources()
        sleepPreventer.end()
        isMasterStarting = false
        isMasterRunning = false
        captureNeedsRetry = false
        serverTCPPort = nil
        serverUDPPort = nil
        connectedPeers = []
        latestPeerTelemetry = [:]
        peerTelemetryInbox.removeAll()
        peerStabilityStates.removeAll()
        autoWeakWiFiBanner = nil
        telemetryStore.reset()
        resetMasterV11State()
        statusBanner = nil
        errorMessage = message
    }

    // MARK: Master Pipeline Startup

    private func startMasterPipeline(generation: UInt64) async {
        // Bail out immediately if cancelled/superseded before even spinning up CoreAudio.
        guard masterSessionGeneration == generation, !Task.isCancelled else {
            return
        }

        guard #available(macOS 14.2, *) else {
            failMasterSession(errorMessage: "Режим «Мастер» требует macOS 14.2 или новее.")
            return
        }

        // 1. Create and start CoreAudioPlayer FIRST so CoreAudio HAL registers our process
        //    for self-exclusion before ProcessTapCapture creates its global tap.
        let localPlayer = CoreAudioPlayer(clockSynchronizer: nil)
        let masterConfig = speakerConfigs[localIdentity.id] ?? SpeakerConfig(crossoverHz: crossoverHz)
        localPlayer.updateConfig(
            masterConfig,
            masterGainDb: masterGainDb,
            masterMuted: masterMuted,
            localMuted: masterBroadcastOnly
        )

        do {
            try localPlayer.start()
        } catch {
            localPlayer.stop()
            guard masterSessionGeneration == generation else { return }
            failMasterSession(
                errorMessage: "Не удалось запустить локальный вывод звука: \(error.localizedDescription)"
            )
            return
        }

        guard masterSessionGeneration == generation, !Task.isCancelled else {
            localPlayer.stop()
            return
        }
        self.masterPlayer = localPlayer

        // 2. Configure and start MeshServer (TCP + UDP + Bonjour/AWDL).
        let newServer = MeshServer()
        newServer.onPeerConnected = { [weak self] connectedPeer in
            Task { @MainActor [weak self] in
                guard let self, self.masterSessionGeneration == generation else { return }
                self.handlePeerConnected(connectedPeer)
            }
        }
        newServer.onPeerDisconnected = { [weak self] peer in
            Task { @MainActor [weak self] in
                guard let self, self.masterSessionGeneration == generation else { return }
                self.handlePeerDisconnected(peer)
            }
        }
        let inbox = self.peerTelemetryInbox
        newServer.onTelemetryReceived = { peerId, telemetry in
            inbox.update(peerId: peerId, telemetry: telemetry)
        }
        newServer.onServerStateChanged = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.masterSessionGeneration == generation else { return }
                if case .failed(let message) = state {
                    self.failMasterSession(errorMessage: "Сетевой сервер остановлен: \(message)")
                }
            }
        }
        newServer.onError = { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.masterSessionGeneration == generation else { return }
                self.errorMessage = "Сетевая ошибка: \(error.localizedDescription)"
            }
        }

        self.server = newServer

        let ports: (tcpPort: UInt16, udpPort: UInt16)
        do {
            ports = try await newServer.start(
                masterIdentity: localIdentity,
                tcpPort: 0,
                udpPort: 0,
                advertiseBonjour: true
            )
        } catch {
            guard masterSessionGeneration == generation else {
                newServer.onPeerConnected = nil
                newServer.onPeerDisconnected = nil
                newServer.onTelemetryReceived = nil
                newServer.onServerStateChanged = nil
                newServer.onError = nil
                newServer.stop()
                localPlayer.stop()
                return
            }
            failMasterSession(errorMessage: "Не удалось запустить сервер: \(error.localizedDescription)")
            return
        }

        // Check cancellation/mode-exit that may have occurred while awaiting server startup.
        guard masterSessionGeneration == generation, !Task.isCancelled else {
            newServer.onPeerConnected = nil
            newServer.onPeerDisconnected = nil
            newServer.onTelemetryReceived = nil
            newServer.onServerStateChanged = nil
            newServer.onError = nil
            newServer.stop()
            localPlayer.stop()
            return
        }

        // 3. Create ProcessTapCapture + MasterAudioBroadcastPipeline with ZERO @MainActor hops.
        let pipeline = MasterAudioBroadcastPipeline(
            codecMode: audioCodecMode,
            latencyMode: latencyMode
        )
        self.masterBroadcastPipeline = pipeline

        let capture = ProcessTapCapture(targetLatencyMs: latencyMode.targetLatencyMs)
        capture.onAudioChunk = { [weak localPlayer, weak newServer, weak pipeline] chunk in
            pipeline?.processCapturedChunk(chunk, localPlayer: localPlayer, server: newServer)
        }
        self.processTapCapture = capture

        let sourceMode: CaptureSourceMode?
        if captureAllSystem {
            sourceMode = .allSystem
        } else if !selectedAppPIDs.isEmpty {
            sourceMode = .selectedApps(selectedAppPIDs)
        } else {
            sourceMode = nil
        }

        if let sourceMode {
            do {
                try capture.start(source: sourceMode)
            } catch {
                guard masterSessionGeneration == generation else {
                    capture.onAudioChunk = nil
                    capture.stop()
                    newServer.onPeerConnected = nil
                    newServer.onPeerDisconnected = nil
                    newServer.onTelemetryReceived = nil
                    newServer.onServerStateChanged = nil
                    newServer.onError = nil
                    newServer.stop()
                    localPlayer.stop()
                    return
                }
                failMasterSession(errorMessage: Self.localizedCaptureError(error))
                return
            }
        } else {
            statusBanner = "Выберите хотя бы одно приложение для трансляции звука."
        }

        sleepPreventer.begin(reason: "MeshAudio Master streaming")

        // 4. Initialize Master hardware system volume sync controller (F11/F12/Mute).
        let volController = SystemVolumeController()
        let initialVolSnapshot = volController.currentSnapshot()
        if initialVolSnapshot.isAvailable {
            syncedSystemVolume = initialVolSnapshot.volume
            syncedSystemMuted = initialVolSnapshot.muted
        } else {
            syncedSystemVolume = 0.5
            syncedSystemMuted = false
        }
        volController.onMasterVolumeChanged = { [weak self] volume, muted in
            Task { @MainActor [weak self] in
                guard let self,
                      self.masterSessionGeneration == generation,
                      self.volumeSyncLockEnabled,
                      !self.masterBroadcastOnly else {
                    return
                }
                self.syncedSystemVolume = volume
                self.syncedSystemMuted = muted
                self.scheduleThrottledNetworkConfigPush(for: nil)
            }
        }
        self.masterVolumeController = volController

        serverTCPPort = ports.tcpPort
        serverUDPPort = ports.udpPort
        localIPs = newServer.localIPAddresses()
        isMasterStarting = false
        isMasterRunning = true
        captureNeedsRetry = false
        if sourceMode != nil {
            statusBanner = nil
        }
        errorMessage = nil

        syncMasterVolumeControllerMode()

        // 5. Start background Now Playing metadata & album art detector (off @MainActor).
        syncCaptureFilterShadow()
        let detector = NowPlayingDetector()
        detector.setEnabled(nowPlayingSyncEnabled)
        detector.onUpdate = { [weak self] update in
            Task { @MainActor [weak self] in
                guard let self,
                      self.masterSessionGeneration == generation,
                      self.isMasterRunning,
                      self.nowPlayingSyncEnabled else {
                    return
                }
                self.applyNowPlayingUpdate(update)
            }
        }
        let filterShadow = self.captureFilterShadow
        detector.start(allowedPIDsProvider: {
            filterShadow.allowedPIDs()
        })
        self.nowPlayingDetector = detector

        // Sync local player config & Sound Stage cleanly once everything is up.
        rebuildStageLayout(broadcastToPeers: false)
        applyMasterLocalPlayerConfig()
        startMasterTelemetryTimer(generation: generation)

        MeshLogger.shared.info(
            category: .audio,
            "Master pipeline started: codec=\(audioCodecMode.shortName), latency=\(latencyMode.targetLatencyMs)ms, tcp=\(ports.tcpPort), udp=\(ports.udpPort)"
        )
    }

    // MARK: Master Peer Events

    private func handlePeerConnected(_ connectedPeer: ConnectedPeer) {
        let peer = connectedPeer.peer
        if let idx = connectedPeers.firstIndex(where: { $0.id == peer.id }) {
            connectedPeers[idx] = peer
        } else {
            connectedPeers.append(peer)
        }

        if let telemetry = connectedPeer.telemetry {
            peerTelemetryInbox.update(peerId: peer.id, telemetry: telemetry)
            latestPeerTelemetry[peer.id] = telemetry
        }
        // Always reset stability baseline on (re)connect so counters from a previous
        // session with the same peer ID never leak into Weak-Wi-Fi escalation deltas.
        peerStabilityStates.removeValue(forKey: peer.id)

        if localIPs.isEmpty {
            localIPs = server?.localIPAddresses() ?? []
        }

        replanAndSyncConfigs(wasBroadcastOnly: previousBroadcastOnly, artworkRecipientPeerID: peer.id)
    }

    private func handlePeerDisconnected(_ peer: PeerIdentity) {
        connectedPeers.removeAll { $0.id == peer.id }
        peerTelemetryInbox.remove(peerId: peer.id)
        latestPeerTelemetry.removeValue(forKey: peer.id)
        peerStabilityStates.removeValue(forKey: peer.id)
        telemetryStore.removePeer(peer.id)
        speakerConfigs.removeValue(forKey: peer.id)

        replanAndSyncConfigs(wasBroadcastOnly: previousBroadcastOnly)
    }

    // MARK: Master Controls API

    func setMasterBroadcastOnly(_ enabled: Bool) {
        guard enabled != masterBroadcastOnly else { return }
        if isCalibrating {
            cancelAcousticCalibration()
        }
        let wasBroadcast = previousBroadcastOnly
        masterBroadcastOnly = enabled
        syncMasterVolumeControllerMode()
        replanAndSyncConfigs(wasBroadcastOnly: wasBroadcast)
        previousBroadcastOnly = enabled
    }

    func setVolumeSyncLockEnabled(_ enabled: Bool) {
        guard enabled != volumeSyncLockEnabled else { return }
        volumeSyncLockEnabled = enabled
        syncMasterVolumeControllerMode()
        pushCurrentConfigs(testClickServerTimeNs: nil)
    }

    func setSyncedSystemVolume(_ volume: Float) {
        let clamped = SystemVolumeController.clampVolume(volume)
        guard abs(clamped - syncedSystemVolume) > 0.001 else { return }
        syncedSystemVolume = clamped
        if volumeSyncLockEnabled {
            scheduleThrottledNetworkConfigPush(for: nil)
        }
    }

    func setSyncedSystemMuted(_ muted: Bool) {
        guard muted != syncedSystemMuted else { return }
        syncedSystemMuted = muted
        if volumeSyncLockEnabled {
            pushCurrentConfigs(testClickServerTimeNs: nil)
        }
    }

    private func syncMasterVolumeControllerMode() {
        guard let controller = masterVolumeController else { return }
        if isMasterRunning && volumeSyncLockEnabled && !masterBroadcastOnly {
            controller.setMode(.masterSync)
            let snap = controller.currentSnapshot()
            if snap.isAvailable {
                syncedSystemVolume = snap.volume
                syncedSystemMuted = snap.muted
            }
        } else {
            controller.setMode(.detached)
        }
    }

    func setLayoutPreset(_ preset: LayoutPreset) {
        guard preset != layoutPreset else { return }
        layoutPreset = preset
        replanAndSyncConfigs(
            wasBroadcastOnly: previousBroadcastOnly,
            resetAllStagePositions: preset != .manual
        )
    }

    func setCrossoverHz(_ hz: Double) {
        let clamped = SpeakerConfig.clampCrossover(hz)
        guard abs(clamped - crossoverHz) > 0.01 else { return }
        crossoverHz = clamped
        replanConfigsLocally(wasBroadcastOnly: previousBroadcastOnly)
        applyMasterLocalPlayerConfig()
        scheduleThrottledNetworkConfigPush(for: nil)
    }

    func setMasterGainDb(_ db: Double) {
        let clamped = SpeakerConfig.clampGain(db)
        guard abs(clamped - masterGainDb) > 0.001 else { return }
        masterGainDb = clamped
        applyMasterLocalPlayerConfig()
        scheduleThrottledNetworkConfigPush(for: nil)
    }

    func setMasterMuted(_ muted: Bool) {
        guard muted != masterMuted else { return }
        masterMuted = muted
        rebuildStageLayout(broadcastToPeers: false)
        pushCurrentConfigs(testClickServerTimeNs: nil)
    }

    func setLatencyMode(_ newMode: LatencyMode, isAutomatic: Bool = false) {
        guard newMode != latencyMode else { return }
        let previousMode = latencyMode
        if !isAutomatic {
            if previousMode == .weakWiFi && newMode == .music {
                manualMusicCooldownUntilNs = MonotonicClock.nowNs() + Self.manualMusicCooldownDurationNs
            }
            autoWeakWiFiBanner = nil
        }
        latencyMode = newMode
        if #available(macOS 14.2, *) {
            processTapCapture?.setTargetLatencyMs(newMode.targetLatencyMs)
        }
        masterBroadcastPipeline?.update(codecMode: audioCodecMode, latencyMode: newMode)
        pushCurrentConfigs(testClickServerTimeNs: nil)
        MeshLogger.shared.info(
            category: .network,
            "Latency mode switched: \(previousMode.rawValue) -> \(newMode.rawValue) (\(newMode.targetLatencyMs) ms, \(isAutomatic ? "auto" : "manual"))"
        )
    }

    func setAudioCodecMode(_ mode: AudioCodecMode) {
        guard mode != audioCodecMode else { return }
        audioCodecMode = mode
        masterBroadcastPipeline?.update(codecMode: mode, latencyMode: latencyMode)
        pushCurrentConfigs(testClickServerTimeNs: nil)
        MeshLogger.shared.info(
            category: .audio,
            "Audio codec switched to \(mode.displayName)"
        )
    }

    func dismissAutoWeakWiFiBanner() {
        autoWeakWiFiBanner = nil
    }

    /// Updates an individual speaker's configuration.
    ///
    /// Changing `role` or `hpfEnabled` switches `layoutPreset` to `.manual`.
    /// Changing only `gainDb`, `delayOffsetMs`, or `muted` preserves the active preset (including `.auto`).
    func updateSpeakerConfig(for peerId: UUID, transform: (inout SpeakerConfig) -> Void) {
        var config = speakerConfigs[peerId] ?? SpeakerConfig(crossoverHz: crossoverHz)
        let oldRole = config.role
        let oldHpf = config.hpfEnabled
        let oldMuted = config.muted

        transform(&config)
        config.crossoverHz = SpeakerConfig.clampCrossover(crossoverHz)

        speakerConfigs[peerId] = config
        savedSpeakerConfigs[peerId] = config

        let isDiscreteChange = config.role != oldRole || config.hpfEnabled != oldHpf || config.muted != oldMuted
        if config.role != oldRole || config.hpfEnabled != oldHpf {
            layoutPreset = .manual
        }
        let stageChanged = rebuildStageLayout(
            broadcastToPeers: false,
            resettingPeerIDs: config.role != oldRole ? [peerId] : []
        )

        if stageChanged || (isDiscreteChange && peerId == localIdentity.id) {
            pushCurrentConfigs(testClickServerTimeNs: nil)
        } else if peerId == localIdentity.id {
            applyMasterLocalPlayerConfig()
        } else if isDiscreteChange {
            sendSinglePeerConfigImmediately(peerId)
        } else {
            scheduleThrottledNetworkConfigPush(for: peerId)
        }
    }

    // MARK: Master Interactive 2D Sound Stage, Locate Ping & Now Playing (v1.1.0)

    /// Recomputes `stagePositions` (preserving user-dragged coordinates for active nodes and
    /// pruning disconnected peers) and rebuilds `stageLayoutSnapshot`.
    ///
    /// - Returns: `true` if `stageLayoutSnapshot` changed.
    @discardableResult
    private func rebuildStageLayout(
        broadcastToPeers: Bool,
        resetAllPositions: Bool = false,
        resettingPeerIDs: Set<UUID> = []
    ) -> Bool {
        let masterConfig = speakerConfigs[localIdentity.id] ?? SpeakerConfig(crossoverHz: crossoverHz)
        let defaults = StageLayoutEngine.defaultPositions(
            master: localIdentity,
            masterConfig: masterConfig,
            masterBroadcastOnly: masterBroadcastOnly,
            peers: connectedPeers,
            peerConfigs: speakerConfigs
        )

        var updatedPositions: [UUID: StageLayoutEngine.StagePoint] = [:]
        updatedPositions.reserveCapacity(connectedPeers.count + 1)

        if !resetAllPositions && !resettingPeerIDs.contains(localIdentity.id),
           let existingMasterPos = stagePositions[localIdentity.id] {
            updatedPositions[localIdentity.id] = existingMasterPos.clampedToStageBounds
        } else if let defaultMasterPos = defaults[localIdentity.id] {
            updatedPositions[localIdentity.id] = defaultMasterPos
        }

        var activeNodeIDs = Set<UUID>(minimumCapacity: connectedPeers.count + 1)
        activeNodeIDs.insert(localIdentity.id)
        for peer in connectedPeers {
            activeNodeIDs.insert(peer.id)
            if !resetAllPositions && !resettingPeerIDs.contains(peer.id),
               let existingPos = stagePositions[peer.id] {
                updatedPositions[peer.id] = existingPos.clampedToStageBounds
            } else if let defaultPos = defaults[peer.id] {
                updatedPositions[peer.id] = defaultPos
            }
        }

        if stagePositions != updatedPositions {
            stagePositions = updatedPositions
        }

        let activeCalibratedDelays = calibrationAppliedDelays.filter { activeNodeIDs.contains($0.key) }
        let isCalibrated = !activeCalibratedDelays.isEmpty
        let calibratedDelays: [UUID: Double]? = isCalibrated ? activeCalibratedDelays : nil

        let snapshot = StageLayoutEngine.buildSnapshot(
            master: localIdentity,
            masterConfig: masterConfig,
            masterMuted: masterMuted,
            masterBroadcastOnly: masterBroadcastOnly,
            peers: connectedPeers,
            peerConfigs: speakerConfigs,
            positions: updatedPositions,
            calibratedDelaysMs: calibratedDelays,
            isCalibrated: isCalibrated
        )

        let changed = stageLayoutSnapshot != snapshot
        if changed {
            stageLayoutSnapshot = snapshot
        }

        if broadcastToPeers && isMasterRunning {
            pushCurrentConfigs(testClickServerTimeNs: nil, includeArtwork: false)
        }

        return changed
    }

    /// Moves a speaker node on the 2D Sound Stage.
    ///
    /// While `isFinished == false` (active 60 fps drag), only local `stagePositions` and
    /// `stageLayoutSnapshot` update with zero network traffic. When `isFinished == true`,
    /// client speakers dropped into a new horizontal zone automatically switch their channel
    /// role (`.left` / `.full` / `.right`) while preserving HPF, crossover, gain, delay, and mute,
    /// and the updated stage layout is broadcast once to peers without re-sending album artwork.
    public func moveStageNode(
        peerId: UUID,
        to point: StageLayoutEngine.StagePoint,
        isFinished: Bool
    ) {
        let isMasterNode = peerId == localIdentity.id
        guard isMasterNode || connectedPeers.contains(where: { $0.id == peerId }) else {
            return
        }

        let clamped = point.clampedToStageBounds
        if stagePositions[peerId] != clamped {
            stagePositions[peerId] = clamped
        }

        if !isFinished {
            rebuildStageLayout(broadcastToPeers: false)
            return
        }

        if !isMasterNode, var config = speakerConfigs[peerId] {
            let suggested = StageLayoutEngine.suggestedRole(
                forX: clamped.x,
                currentRole: config.role,
                isMaster: false
            )
            if suggested != config.role {
                config.role = suggested
                if layoutPreset != .manual {
                    layoutPreset = .manual
                }
                speakerConfigs[peerId] = config
                savedSpeakerConfigs[peerId] = config
            }
        }

        rebuildStageLayout(broadcastToPeers: true)
    }

    /// Resets all Sound Stage nodes to their deterministic default positions and broadcasts
    /// the updated layout to connected peers if anything changed.
    public func resetStagePositions() {
        let changed = rebuildStageLayout(broadcastToPeers: false, resetAllPositions: true)
        if changed && isMasterRunning {
            pushCurrentConfigs(testClickServerTimeNs: nil, includeArtwork: false)
        }
    }

    /// Triggers a targeted harmonic locate chime and 2.2-second visual highlight on either
    /// Master itself or a specific connected client speaker.
    public func pingSpeaker(peerId: UUID) {
        guard isMasterRunning && !isCalibrating else { return }
        let isMasterNode = peerId == localIdentity.id
        guard isMasterNode || connectedPeers.contains(where: { $0.id == peerId }) else {
            return
        }

        highlightedStageNodeId = peerId
        stageHighlightToken &+= 1
        let expectedToken = stageHighlightToken
        let expectedGen = masterSessionGeneration

        stageHighlightClearTask?.cancel()
        stageHighlightClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard let self,
                  !Task.isCancelled,
                  self.masterSessionGeneration == expectedGen,
                  self.stageHighlightToken == expectedToken else {
                return
            }
            self.highlightedStageNodeId = nil
            self.stageHighlightClearTask = nil
        }

        if isMasterNode {
            let targetTimeNs = MonotonicClock.nowNs() &+ 50_000_000
            masterPlayer?.scheduleLocateChime(atServerTimeNs: targetTimeNs)
        } else {
            let targetTimeNs = MonotonicClock.nowNs() &+ 120_000_000
            let ping = LocatePingCommand(id: UUID(), serverTimeNs: targetTimeNs)
            let msg = makeConfigMessage(
                for: peerId,
                testClickServerTimeNs: nil,
                calibrationSweep: nil,
                includeArtwork: false,
                locatePing: ping
            )
            dispatchSingleConfig(msg, to: peerId)
        }
    }

    /// Enables or disables broadcasting currently playing track metadata and album art to peers.
    public func setNowPlayingSyncEnabled(_ enabled: Bool) {
        guard enabled != nowPlayingSyncEnabled else { return }
        nowPlayingSyncEnabled = enabled
        nowPlayingDetector?.setEnabled(enabled)
        if !enabled {
            let hadNowPlaying = masterNowPlaying != nil || masterNowPlayingArtwork != nil
            if masterNowPlaying != nil {
                masterNowPlaying = nil
            }
            if masterNowPlayingArtwork != nil {
                masterNowPlayingArtwork = nil
            }
            if nowPlayingHint != nil {
                nowPlayingHint = nil
            }
            if hadNowPlaying && isMasterRunning {
                pushCurrentConfigs(testClickServerTimeNs: nil, includeArtwork: false)
            }
        }
    }

    private func applyNowPlayingUpdate(_ update: NowPlayingUpdate) {
        guard nowPlayingSyncEnabled else { return }

        if nowPlayingHint != update.hint {
            nowPlayingHint = update.hint
        }

        let prevInfo = masterNowPlaying
        let prevArtwork = masterNowPlayingArtwork

        guard let newInfo = update.info else {
            let hadState = prevInfo != nil || prevArtwork != nil
            if masterNowPlaying != nil {
                masterNowPlaying = nil
            }
            if masterNowPlayingArtwork != nil {
                masterNowPlayingArtwork = nil
            }
            if hadState && isMasterRunning {
                pushCurrentConfigs(testClickServerTimeNs: nil, includeArtwork: false)
            }
            return
        }

        let sanitizedArtwork = ConfigUpdateMessage.sanitizeArtworkJPEG(update.artworkJPEG)
        let infoChanged = prevInfo != newInfo
        let artworkChanged = prevArtwork != sanitizedArtwork
        let shouldSendArtwork = sanitizedArtwork != nil
            && (artworkChanged || prevInfo?.artworkID != newInfo.artworkID)

        if infoChanged {
            masterNowPlaying = newInfo
        }
        if artworkChanged {
            masterNowPlayingArtwork = sanitizedArtwork
        }

        if (infoChanged || artworkChanged) && isMasterRunning {
            pushCurrentConfigs(testClickServerTimeNs: nil, includeArtwork: shouldSendArtwork)
        }
    }

    private func syncCaptureFilterShadow() {
        captureFilterShadow.update(
            captureAllSystem: captureAllSystem,
            selectedAppPIDs: selectedAppPIDs
        )
    }

    /// Samples smoothed stereo output RMS, bass energy, and peak levels directly from the
    /// active `CoreAudioPlayer` without mutating any `@Published` property.
    ///
    /// Safe to invoke at ~18 fps from a SwiftUI `Canvas` / `TimelineView`.
    public func sampleCurrentAudioLevels() -> AudioLevelSnapshot {
        switch mode {
        case .master:
            guard isMasterRunning else { return .silent }
            return masterPlayer?.audioLevels() ?? .silent
        case .client:
            return clientPlayer?.audioLevels() ?? .silent
        case .selecting:
            return .silent
        }
    }

    /// Schedules a synchronous 10 ms 1000 Hz calibration click on BOTH the Master's local player
    /// and all connected clients at the exact same future server monotonic timestamp.
    func triggerTestClick() {
        guard isMasterRunning && !isCalibrating else { return }
        let clickLeadMs = UInt64(latencyMode.targetLatencyMs + 250)
        let clickTimeNs = MonotonicClock.nowNs() + clickLeadMs * 1_000_000

        masterPlayer?.scheduleTestClick(atServerTimeNs: clickTimeNs)
        pushCurrentConfigs(testClickServerTimeNs: clickTimeNs)
        lastClickSentAt = Date()
    }

    // MARK: Master Acoustic Calibration

    /// Minimum hardware volume level required to avoid recording silent calibration sweeps.
    private static let minimumCalibrationVolume: Float = 0.15

    /// Runs automated acoustic delay calibration using the Master Mac's built-in microphone,
    /// ambient noise-floor adaptation, and Band-Limited GCC-PHAT logarithmic sine sweeps.
    func runAcousticCalibration() {
        guard isMasterRunning && !isCalibrating else { return }

        calibrationError = nil
        calibrationWarning = nil
        calibrationNoiseReport = nil
        calibrationResults = []
        let hadAppliedDelays = !calibrationAppliedDelays.isEmpty
        calibrationAppliedDelays = [:]
        calibrationProgressText = ""
        calibrationProgressFraction = 0.0
        if hadAppliedDelays {
            rebuildStageLayout(broadcastToPeers: true)
        }

        let activeSpeakers = activeCalibrationSpeakers
        guard activeSpeakers.count >= 2 else {
            calibrationError = "Для автокалибровки нужно минимум 2 активные колонки (Мастер + хотя бы один подключённый MacBook Air)."
            return
        }

        // Pre-flight hardware mute / near-zero volume guard so sweeps are actually audible.
        if volumeSyncLockEnabled {
            if !masterBroadcastOnly, let snap = masterVolumeController?.currentSnapshot(), snap.isAvailable {
                syncedSystemVolume = snap.volume
                syncedSystemMuted = snap.muted
            }
            if syncedSystemMuted || syncedSystemVolume < Self.minimumCalibrationVolume {
                calibrationError = masterBroadcastOnly
                    ? "Снимите Mute и прибавьте громкость колонок хотя бы до 20% перед калибровкой."
                    : "Снимите системный Mute (F10) и прибавьте громкость хотя бы до 20% перед калибровкой."
                return
            }
        } else if !masterBroadcastOnly,
                  let snap = masterVolumeController?.currentSnapshot(),
                  snap.isAvailable,
                  snap.muted || snap.volume < Self.minimumCalibrationVolume {
            calibrationError = "Снимите системный Mute (F10) и прибавьте громкость хотя бы до 20% перед калибровкой."
            return
        }

        let expectedGen = masterSessionGeneration
        calibrationGeneration &+= 1
        let expectedCalGen = calibrationGeneration
        isCalibrating = true
        calibrationProgressText = "Запрос доступа к микрофону…"
        calibrationProgressFraction = 0.02

        calibrationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.executeAcousticCalibration(
                activeSpeakers: activeSpeakers,
                expectedGen: expectedGen,
                expectedCalibrationGen: expectedCalGen
            )
        }
    }

    /// Cancels an in-progress acoustic calibration immediately and restores normal playback.
    func cancelAcousticCalibration() {
        calibrationTask?.cancel()
        activeMicRecorder?.stop()
    }

    /// Restores per-speaker delay offsets to the snapshot captured right before the last calibration.
    func revertCalibrationDelays() {
        guard !isCalibrating, let previous = preCalibrationDelays else { return }
        var restoredEntries: [String] = []
        restoredEntries.reserveCapacity(previous.count)
        for (peerId, oldDelay) in previous {
            let speakerName: String
            if peerId == localIdentity.id {
                speakerName = localIdentity.name
            } else {
                speakerName = connectedPeers.first(where: { $0.id == peerId })?.name ?? peerId.uuidString
            }
            let currentDelay = speakerConfigs[peerId]?.delayOffsetMs
                ?? savedSpeakerConfigs[peerId]?.delayOffsetMs
                ?? 0.0
            if var cfg = speakerConfigs[peerId] {
                cfg.delayOffsetMs = oldDelay
                speakerConfigs[peerId] = cfg
                savedSpeakerConfigs[peerId] = cfg
            } else if var saved = savedSpeakerConfigs[peerId] {
                saved.delayOffsetMs = oldDelay
                savedSpeakerConfigs[peerId] = saved
            }
            restoredEntries.append(String(format: "%@: %.1fms -> %.1fms", speakerName, currentDelay, oldDelay))
        }
        MeshLogger.shared.info(
            category: .audio,
            "Calibration delays reverted: [\(restoredEntries.sorted().joined(separator: ", "))]"
        )
        calibrationAppliedDelays = [:]
        preCalibrationDelays = nil
        calibrationWarning = nil
        rebuildStageLayout(broadcastToPeers: false)
        pushCurrentConfigs(testClickServerTimeNs: nil)
    }

    /// Hides the calibration results/diagnostics card without altering applied speaker delays.
    func dismissCalibrationResults() {
        guard !isCalibrating else { return }
        calibrationNoiseReport = nil
        calibrationResults = []
        calibrationAppliedDelays = [:]
        preCalibrationDelays = nil
        calibrationError = nil
        calibrationWarning = nil
        calibrationProgressText = ""
        calibrationProgressFraction = 0.0
        rebuildStageLayout(broadcastToPeers: isMasterRunning)
    }

    private func executeAcousticCalibration(
        activeSpeakers: [PeerIdentity],
        expectedGen: UInt64,
        expectedCalibrationGen: UInt64
    ) async {
        func isStillCurrent() -> Bool {
            masterSessionGeneration == expectedGen && calibrationGeneration == expectedCalibrationGen
        }

        defer {
            if calibrationGeneration == expectedCalibrationGen {
                if let recorder = activeMicRecorder {
                    recorder.stop()
                    activeMicRecorder = nil
                }
                let wasBypassActive = isCalibrationBypassActive
                isCalibrationBypassActive = false
                isCalibrating = false
                calibrationTask = nil
                if wasBypassActive && masterSessionGeneration == expectedGen && isMasterRunning {
                    pushCurrentConfigs(testClickServerTimeNs: nil)
                }
            }
        }

        // Log calibration session parameters and pre-calibration state for every active speaker.
        let masterHwLatencyMs = masterPlayer?.currentOutputLatencyMs ?? 0.0
        MeshLogger.shared.info(
            category: .audio,
            String(
                format: "Calibration start: speakersCount=%d, latencyMode=%@ (%dms), codec=%@, masterHwLatencyMs=%.2f, volumeSyncLock=%@, syncedVolume=%.2f, broadcastOnly=%@",
                activeSpeakers.count,
                latencyMode.rawValue,
                latencyMode.targetLatencyMs,
                audioCodecMode.shortName,
                masterHwLatencyMs,
                volumeSyncLockEnabled ? "yes" : "no",
                syncedSystemVolume,
                masterBroadcastOnly ? "yes" : "no"
            )
        )
        let preCalNetDiags = server?.peerNetworkDiagnostics() ?? telemetryStore.peerNetworkDiagnostics
        for speaker in activeSpeakers {
            let cfg = speakerConfigs[speaker.id] ?? SpeakerConfig(crossoverHz: crossoverHz)
            if speaker.id == localIdentity.id {
                MeshLogger.shared.info(
                    category: .audio,
                    String(
                        format: "Calibration pre-state [Master]: name=%@, role=%@, currentDelayMs=%.1f, muted=%@",
                        speaker.name,
                        cfg.role.rawValue,
                        cfg.delayOffsetMs,
                        cfg.muted ? "yes" : "no"
                    )
                )
            } else {
                let tel = peerTelemetryInbox.telemetry(for: speaker.id) ?? latestPeerTelemetry[speaker.id]
                let diag = preCalNetDiags[speaker.id]
                MeshLogger.shared.info(
                    category: .audio,
                    String(
                        format: "Calibration pre-state [Peer]: name=%@, role=%@, currentDelayMs=%.1f, muted=%@, iface=%@, synced=%@, rttMs=%.1f, jitterMs=%.1f, bufMs=%.0f, driftPpm=%+.1f, underruns=%llu, drops=%llu",
                        speaker.name,
                        cfg.role.rawValue,
                        cfg.delayOffsetMs,
                        cfg.muted ? "yes" : "no",
                        diag?.interfaceLabel ?? "Other",
                        (tel?.clockSynced == true) ? "yes" : "no",
                        tel?.rttMs ?? 0.0,
                        tel?.jitterMs ?? 0.0,
                        tel?.bufferFillMs ?? 0.0,
                        tel?.driftPpm ?? 0.0,
                        tel?.underrunCount ?? 0,
                        diag?.droppedChunks ?? 0
                    )
                )
            }
        }

        let granted = await MicrophoneRecorder.requestPermission()
        guard !Task.isCancelled, isStillCurrent() else {
            if Task.isCancelled {
                MeshLogger.shared.info(category: .audio, "Calibration cancelled")
            }
            if isStillCurrent() {
                resetCalibrationUIState()
            }
            return
        }
        guard granted else {
            MeshLogger.shared.error(category: .audio, "Calibration failed: microphone permission denied")
            calibrationProgressText = ""
            calibrationProgressFraction = 0.0
            calibrationError = "Нет доступа к микрофону. Разрешите доступ в «Системные настройки → Конфиденциальность и безопасность → Микрофон» и повторите."
            return
        }

        // Snapshot current delays so the user can revert with one click once new delays apply.
        var delaySnapshot: [UUID: Double] = [:]
        for (id, cfg) in speakerConfigs {
            delaySnapshot[id] = cfg.delayOffsetMs
        }
        for speaker in activeSpeakers where delaySnapshot[speaker.id] == nil {
            delaySnapshot[speaker.id] = 0.0
        }

        // Enter calibration bypass across Master + all connected clients (smooth fade-out to 0 dB).
        isCalibrationBypassActive = true
        calibrationProgressText = "Подготовка колонок к замеру…"
        calibrationProgressFraction = 0.05
        pushCurrentConfigs(testClickServerTimeNs: nil)

        do {
            try await Task.sleep(nanoseconds: 250_000_000) // 250 ms for fade-out & TCP delivery
            try Task.checkCancellation()
            guard isStillCurrent() else { return }

            let recorder = MicrophoneRecorder(maxSegmentDurationSeconds: 3.0)
            defer {
                recorder.stop()
                if activeMicRecorder === recorder {
                    activeMicRecorder = nil
                }
            }
            activeMicRecorder = recorder
            try recorder.start()

            // 1. Ambient Noise Floor (500 ms)
            calibrationProgressText = "Замер фонового шума комнаты…"
            let noiseSeg = try await recorder.recordSegment(durationMs: 500)
            try Task.checkCancellation()
            guard isStillCurrent() else { return }

            let noiseReport = await Task.detached(priority: .userInitiated) {
                AcousticCalibrator.measureNoiseFloor(
                    micSamples: noiseSeg.samples,
                    sampleRate: noiseSeg.sampleRate
                )
            }.value
            try Task.checkCancellation()
            guard isStillCurrent() else { return }

            calibrationNoiseReport = noiseReport
            calibrationProgressFraction = 0.15
            MeshLogger.shared.info(
                category: .audio,
                String(
                    format: "Calibration noise floor: rmsDbFS=%.1f dB, recommendedGain=%.2f, env=%@",
                    noiseReport.rmsDbFS,
                    noiseReport.recommendedSweepGain,
                    noiseReport.environmentLabel
                )
            )

            // 2. Sequential Per-Speaker Log Sweeps (3 trials each)
            let trialsPerSpeaker = 3
            let totalSteps = activeSpeakers.count * trialsPerSpeaker
            var completedSteps = 0
            var results: [SpeakerCalibrationResult] = []
            results.reserveCapacity(activeSpeakers.count)

            for (speakerIdx, speaker) in activeSpeakers.enumerated() {
                try Task.checkCancellation()
                guard isStillCurrent() else { return }

                let isSpeakerConnected = speaker.id == localIdentity.id
                    || connectedPeers.contains(where: { $0.id == speaker.id })

                // Skip gracefully if a remote speaker disconnected mid-calibration.
                if !isSpeakerConnected {
                    let skipped = SpeakerCalibrationResult(
                        peerId: speaker.id,
                        peerName: speaker.name,
                        measuredArrivalMs: nil,
                        confidenceSnrDb: 0.0,
                        acceptedTrials: 0,
                        totalTrials: trialsPerSpeaker,
                        status: .skipped
                    )
                    MeshLogger.shared.warning(
                        category: .audio,
                        String(
                            format: "Calibration speaker summary: name=%@, status=%@, measuredArrival=nil, snr=0.0dB, accepted=0/%d, rawTrials=[]",
                            skipped.peerName,
                            skipped.status.rawValue,
                            skipped.totalTrials
                        )
                    )
                    results.append(skipped)
                    calibrationResults = results
                    completedSteps += trialsPerSpeaker
                    calibrationProgressFraction = 0.15 + 0.80 * (Double(completedSteps) / Double(totalSteps))
                    continue
                }

                calibrationProgressText = "Калибрую \(speaker.name) (\(speakerIdx + 1)/\(activeSpeakers.count))…"
                var trials: [SweepTrialMeasurement] = []
                trials.reserveCapacity(trialsPerSpeaker)
                var disconnectedMidSpeaker = false

                for trialIdx in 0..<trialsPerSpeaker {
                    try Task.checkCancellation()
                    guard isStillCurrent() else { return }

                    if speaker.id != localIdentity.id
                        && !connectedPeers.contains(where: { $0.id == speaker.id }) {
                        disconnectedMidSpeaker = true
                        completedSteps += (trialsPerSpeaker - trialIdx)
                        calibrationProgressFraction = 0.15 + 0.80 * (Double(completedSteps) / Double(totalSteps))
                        break
                    }

                    let leadMs = max(latencyMode.targetLatencyMs, 200) + 220
                    let sweepDurationMs = 350
                    let recordDurationMs = leadMs + sweepDurationMs + 280

                    async let segTask = recorder.recordSegment(durationMs: recordDurationMs)
                    try await Task.sleep(nanoseconds: 25_000_000) // 25 ms ensures micStartServerTimeNs < sweepStartNs
                    try Task.checkCancellation()
                    guard isStillCurrent() else { return }

                    let sweepStartNs = MonotonicClock.nowNs() + UInt64(leadMs - 25) * 1_000_000
                    let sweepCmd = CalibrationSweepCommand(
                        id: UUID(),
                        startServerTimeNs: sweepStartNs,
                        durationMs: sweepDurationMs,
                        startHz: 400.0,
                        endHz: 4000.0,
                        gainLinear: noiseReport.recommendedSweepGain
                    )

                    if speaker.id == localIdentity.id {
                        masterPlayer?.scheduleCalibrationSweep(sweepCmd)
                    } else {
                        let msg = makeConfigMessage(
                            for: speaker.id,
                            testClickServerTimeNs: nil,
                            calibrationSweep: sweepCmd
                        )
                        server?.sendConfig(msg, to: speaker.id)
                    }

                    let seg = try await segTask
                    try Task.checkCancellation()
                    guard isStillCurrent() else { return }

                    let measurement = await Task.detached(priority: .userInitiated) {
                        AcousticCalibrator.estimateTrialArrival(
                            micSamples: seg.samples,
                            micStartServerTimeNs: seg.startServerTimeNs,
                            command: sweepCmd,
                            sampleRate: seg.sampleRate
                        )
                    }.value
                    try Task.checkCancellation()
                    guard isStillCurrent() else { return }

                    trials.append(measurement)
                    MeshLogger.shared.info(
                        category: .audio,
                        String(
                            format: "Calibration trial %@ [trial %d/%d]: arrival=%.2fms, psr=%.1f, snr=%.1fdB, rms=%.1fdB, valid=%@, globalMax=%.2fms (psr=%.1f, lookback=%@), leadMs=%d, micSR=%.0fHz, samples=%d",
                            speaker.name,
                            trialIdx + 1,
                            trialsPerSpeaker,
                            measurement.arrivalDelayMs,
                            measurement.psrScore,
                            measurement.snrDb,
                            measurement.trialRmsDbFS,
                            measurement.isValid ? "true" : "false",
                            measurement.globalMaxDelayMs,
                            measurement.globalMaxPSR,
                            measurement.usedFirstArrivalLookback ? "yes" : "no",
                            leadMs,
                            seg.sampleRate,
                            seg.samples.count
                        )
                    )
                    completedSteps += 1
                    calibrationProgressFraction = 0.15 + 0.80 * (Double(completedSteps) / Double(totalSteps))

                    if trialIdx < trialsPerSpeaker - 1 {
                        try await Task.sleep(nanoseconds: 120_000_000) // 120 ms reverb decay pause
                    }
                }

                let speakerResult: SpeakerCalibrationResult
                if disconnectedMidSpeaker {
                    speakerResult = SpeakerCalibrationResult(
                        peerId: speaker.id,
                        peerName: speaker.name,
                        measuredArrivalMs: nil,
                        confidenceSnrDb: 0.0,
                        acceptedTrials: 0,
                        totalTrials: trialsPerSpeaker,
                        status: .skipped
                    )
                } else {
                    speakerResult = AcousticCalibrator.combineTrials(
                        peerId: speaker.id,
                        peerName: speaker.name,
                        trials: trials
                    )
                }
                let arrivalStr = speakerResult.measuredArrivalMs.map { String(format: "%.2fms", $0) } ?? "nil"
                let rawTrialsStr = trials.map {
                    String(format: "%.2fms(psr=%.1f,%@)", $0.arrivalDelayMs, $0.psrScore, $0.isValid ? "ok" : "inv")
                }.joined(separator: ", ")
                let summaryMsg = String(
                    format: "Calibration speaker summary: name=%@, status=%@, measuredArrival=%@, snr=%.1fdB, accepted=%d/%d, rawTrials=[%@]",
                    speakerResult.peerName,
                    speakerResult.status.rawValue,
                    arrivalStr,
                    speakerResult.confidenceSnrDb,
                    speakerResult.acceptedTrials,
                    speakerResult.totalTrials,
                    rawTrialsStr
                )
                if speakerResult.status == .ok {
                    MeshLogger.shared.info(category: .audio, summaryMsg)
                } else {
                    MeshLogger.shared.warning(category: .audio, summaryMsg)
                }
                results.append(speakerResult)
                calibrationResults = results
            }

            // 3. Compute & Apply Aligned Delays
            let aligned = AcousticCalibrator.computeAlignedDelays(results: results)
            calibrationProgressFraction = 1.0

            if aligned.count >= 2 {
                var roundedApplied: [UUID: Double] = [:]
                roundedApplied.reserveCapacity(aligned.count)
                for (peerId, delay) in aligned {
                    let roundedDelay = (delay * 10.0).rounded() / 10.0
                    roundedApplied[peerId] = roundedDelay
                    var cfg = speakerConfigs[peerId]
                        ?? savedSpeakerConfigs[peerId]
                        ?? SpeakerConfig(crossoverHz: crossoverHz)
                    cfg.delayOffsetMs = roundedDelay
                    savedSpeakerConfigs[peerId] = cfg
                    if peerId == localIdentity.id || connectedPeers.contains(where: { $0.id == peerId }) {
                        speakerConfigs[peerId] = cfg
                    }
                }
                for speaker in activeSpeakers {
                    let oldDelay = delaySnapshot[speaker.id] ?? 0.0
                    if let newDelay = roundedApplied[speaker.id] {
                        MeshLogger.shared.info(
                            category: .audio,
                            String(
                                format: "Calibration delay: %@: %.1fms -> %.1fms (applied=yes)",
                                speaker.name,
                                oldDelay,
                                newDelay
                            )
                        )
                    } else {
                        MeshLogger.shared.info(
                            category: .audio,
                            String(
                                format: "Calibration delay: %@: %.1fms -> %.1fms (applied=no)",
                                speaker.name,
                                oldDelay,
                                oldDelay
                            )
                        )
                        MeshLogger.shared.warning(
                            category: .audio,
                            String(
                                format: "Calibration partial: speaker '%@' kept old delay %.1fms while other speakers were adjusted!",
                                speaker.name,
                                oldDelay
                            )
                        )
                    }
                }
                preCalibrationDelays = delaySnapshot
                calibrationAppliedDelays = roundedApplied
                rebuildStageLayout(broadcastToPeers: false)

                let noisyNames = results.filter { $0.status == .tooNoisy }.map(\.peerName)
                let skippedNames = results.filter { $0.status == .skipped }.map(\.peerName)
                var warningParts: [String] = []
                if !noisyNames.isEmpty {
                    warningParts.append("Не удалось замерить из-за шума: \(noisyNames.joined(separator: ", ")).")
                }
                if !skippedNames.isEmpty {
                    warningParts.append("Отключились во время калибровки: \(skippedNames.joined(separator: ", ")).")
                }
                if !warningParts.isEmpty {
                    warningParts.append("Остальные колонки откалиброваны.")
                    calibrationWarning = warningParts.joined(separator: " ")
                }
                calibrationProgressText = "Калибровка завершена"
            } else {
                MeshLogger.shared.warning(
                    category: .audio,
                    String(
                        format: "Calibration failed: only %d/%d speakers measured reliably (minimum 2 required)",
                        aligned.count,
                        activeSpeakers.count
                    )
                )
                preCalibrationDelays = nil
                calibrationProgressText = ""
                calibrationError = "Слишком шумно или слабый сигнал — не удалось надёжно измерить задержки. Поставьте главный Mac ближе к центру и повторите."
            }
        } catch is CancellationError {
            MeshLogger.shared.info(category: .audio, "Calibration cancelled")
            if isStillCurrent() {
                resetCalibrationUIState()
            }
        } catch let micError as MicrophoneRecorderError where micError == .captureCancelled {
            MeshLogger.shared.info(category: .audio, "Calibration cancelled")
            if isStillCurrent() {
                resetCalibrationUIState()
            }
        } catch let micError as MicrophoneRecorderError {
            MeshLogger.shared.error(
                category: .audio,
                "Calibration microphone error: \(micError.localizedDescription)"
            )
            guard isStillCurrent() else { return }
            preCalibrationDelays = nil
            calibrationProgressText = ""
            calibrationProgressFraction = 0.0
            switch micError {
            case .permissionDenied:
                calibrationError = "Нет доступа к микрофону. Разрешите доступ в «Системные настройки → Конфиденциальность и безопасность → Микрофон» и повторите."
            case .noInputDevice:
                calibrationError = "На этом Mac не найден активный микрофон. Проверьте «Системные настройки → Звук → Вход»."
            default:
                calibrationError = "Не удалось запустить микрофон для калибровки: \(micError.localizedDescription)"
            }
        } catch {
            MeshLogger.shared.error(
                category: .audio,
                "Calibration error: \(error.localizedDescription)"
            )
            guard isStillCurrent() else { return }
            preCalibrationDelays = nil
            calibrationProgressText = ""
            calibrationProgressFraction = 0.0
            calibrationError = "Ошибка калибровки: \(error.localizedDescription)"
        }
    }

    /// Refreshes the list of macOS audio processes (macOS 14.2+) and prunes any exited PIDs
    /// from `selectedAppPIDs`.
    func refreshAudioApps() {
        if #available(macOS 14.2, *) {
            availableAudioApps = AudioProcessList.listAudioApps(excludingSelf: true)
        } else {
            availableAudioApps = []
        }

        let activePIDs = Set(availableAudioApps.map(\.id))
        let pruned = selectedAppPIDs.intersection(activePIDs)
        if pruned != selectedAppPIDs {
            selectedAppPIDs = pruned
            syncCaptureFilterShadow()
            if !captureAllSystem && isMasterRunning {
                applyCaptureSourceChange()
            }
        }
    }

    /// Switches between capturing all system audio and capturing only selected apps.
    func setCaptureAllSystem(_ allSystem: Bool) {
        guard allSystem != captureAllSystem else { return }
        captureAllSystem = allSystem
        syncCaptureFilterShadow()
        if !allSystem {
            refreshAudioApps()
        }
        applyCaptureSourceChange()
    }

    /// Toggles a specific application PID in the selected apps capture set.
    func toggleSelectedApp(_ pid: pid_t) {
        if selectedAppPIDs.contains(pid) {
            selectedAppPIDs.remove(pid)
        } else {
            selectedAppPIDs.insert(pid)
        }
        syncCaptureFilterShadow()
        if !captureAllSystem {
            applyCaptureSourceChange()
        }
    }

    private func applyCaptureSourceChange() {
        guard isMasterRunning else { return }
        guard #available(macOS 14.2, *), let capture = processTapCapture else { return }

        if captureAllSystem {
            errorMessage = nil
            statusBanner = nil
            captureNeedsRetry = false
            do {
                masterBroadcastPipeline?.reset()
                try capture.restart(source: .allSystem)
            } catch {
                capture.stop()
                masterBroadcastPipeline?.reset()
                captureNeedsRetry = true
                errorMessage = Self.localizedCaptureError(error)
            }
            return
        }

        guard !selectedAppPIDs.isEmpty else {
            capture.stop()
            masterBroadcastPipeline?.reset()
            errorMessage = nil
            captureNeedsRetry = false
            statusBanner = "Выберите хотя бы одно приложение для трансляции звука."
            return
        }

        do {
            masterBroadcastPipeline?.reset()
            try capture.restart(source: .selectedApps(selectedAppPIDs))
            errorMessage = nil
            statusBanner = nil
            captureNeedsRetry = false
        } catch let tapError as ProcessTapError where tapError == .noSelectedProcesses {
            capture.stop()
            masterBroadcastPipeline?.reset()
            refreshAudioApps()
            captureNeedsRetry = false
            statusBanner = "Выберите хотя бы одно приложение для трансляции звука."
            errorMessage = "Выбранное приложение сейчас не воспроизводит звук или закрыто. Обновите список."
        } catch {
            capture.stop()
            masterBroadcastPipeline?.reset()
            captureNeedsRetry = true
            errorMessage = Self.localizedCaptureError(error)
        }
    }

    // MARK: Master Layout & Config Sync Helpers

    private func orderedMasterPeers() -> [PeerIdentity] {
        [localIdentity] + connectedPeers
    }

    private func replanConfigsLocally(
        wasBroadcastOnly: Bool,
        resetAllStagePositions: Bool = false
    ) {
        let peers = orderedMasterPeers()
        let previousRoles = speakerConfigs.mapValues(\.role)

        // Merge live configs with saved trims so temporarily reconnecting speakers retain gain/delay.
        var existing = savedSpeakerConfigs
        for (id, cfg) in speakerConfigs {
            existing[id] = cfg
        }

        let planned = AutoLayoutPlanner.plan(
            peers: peers,
            masterBroadcastOnly: masterBroadcastOnly,
            crossoverHz: crossoverHz,
            preset: layoutPreset,
            existingConfigs: existing,
            wasMasterBroadcastOnly: wasBroadcastOnly
        )

        speakerConfigs = planned
        var resetIDs: Set<UUID> = []
        for (id, cfg) in planned {
            savedSpeakerConfigs[id] = cfg
            if let oldRole = previousRoles[id], oldRole != cfg.role {
                resetIDs.insert(id)
            }
        }
        if wasBroadcastOnly != masterBroadcastOnly {
            resetIDs.insert(localIdentity.id)
        }

        rebuildStageLayout(
            broadcastToPeers: false,
            resetAllPositions: resetAllStagePositions,
            resettingPeerIDs: resetIDs
        )
    }

    private func replanAndSyncConfigs(
        wasBroadcastOnly: Bool,
        artworkRecipientPeerID: UUID? = nil,
        resetAllStagePositions: Bool = false
    ) {
        replanConfigsLocally(
            wasBroadcastOnly: wasBroadcastOnly,
            resetAllStagePositions: resetAllStagePositions
        )
        pushCurrentConfigs(
            testClickServerTimeNs: nil,
            includeArtwork: false,
            artworkRecipientPeerID: artworkRecipientPeerID
        )
    }

    private func applyMasterLocalPlayerConfig() {
        let masterConfig = speakerConfigs[localIdentity.id] ?? SpeakerConfig(crossoverHz: crossoverHz)
        masterPlayer?.updateConfig(
            masterConfig,
            masterGainDb: masterGainDb,
            masterMuted: masterMuted,
            localMuted: masterBroadcastOnly,
            calibrationBypassActive: isCalibrationBypassActive
        )
    }

    private func makeConfigMessage(
        for peerId: UUID,
        testClickServerTimeNs: UInt64?,
        calibrationSweep: CalibrationSweepCommand? = nil,
        includeArtwork: Bool = false,
        locatePing: LocatePingCommand? = nil
    ) -> ConfigUpdateMessage {
        let cfg = speakerConfigs[peerId] ?? SpeakerConfig(crossoverHz: crossoverHz)
        let activeNowPlaying = nowPlayingSyncEnabled ? masterNowPlaying : nil
        let activeArtwork: Data? = (nowPlayingSyncEnabled && includeArtwork && activeNowPlaying != nil)
            ? masterNowPlayingArtwork
            : nil
        let activeStageLayout: StageLayoutSnapshot? = stageLayoutSnapshot.nodes.isEmpty
            ? nil
            : stageLayoutSnapshot
        return ConfigUpdateMessage(
            speakerConfig: cfg,
            masterGainDb: masterGainDb,
            masterMuted: masterMuted,
            targetLatencyMs: latencyMode.targetLatencyMs,
            testClickServerTimeNs: testClickServerTimeNs,
            systemVolume: volumeSyncLockEnabled ? syncedSystemVolume : nil,
            systemMuted: volumeSyncLockEnabled ? syncedSystemMuted : nil,
            volumeLockEnabled: volumeSyncLockEnabled,
            calibrationBypassActive: isCalibrationBypassActive,
            calibrationSweep: calibrationSweep,
            audioCodec: audioCodecMode,
            nowPlaying: activeNowPlaying,
            nowPlayingArtworkJPEG: activeArtwork,
            stageLayout: activeStageLayout,
            locatePing: locatePing
        )
    }

    private func dispatchSingleConfig(_ msg: ConfigUpdateMessage, to peerId: UUID) {
        server?.sendConfig(msg, to: peerId)
        onMasterConfigDispatchForTesting?(peerId, msg)
    }

    private func dispatchBroadcastConfigs(_ updates: [UUID: ConfigUpdateMessage]) {
        server?.broadcastConfigs(updates)
        if let observer = onMasterConfigDispatchForTesting {
            for peer in connectedPeers {
                if let msg = updates[peer.id] {
                    observer(peer.id, msg)
                }
            }
        }
    }

    private func sendSinglePeerConfigImmediately(_ peerId: UUID) {
        pendingDirtyPeerIDs.remove(peerId)
        guard server != nil || onMasterConfigDispatchForTesting != nil else { return }
        dispatchSingleConfig(
            makeConfigMessage(for: peerId, testClickServerTimeNs: nil, includeArtwork: false),
            to: peerId
        )
    }

    /// Coalesces rapid continuous slider updates (`masterGainDb`, `crossoverHz`, per-speaker
    /// `gainDb`/`delayOffsetMs`) using a 35 ms leading+trailing throttle so drags stay smooth
    /// without flooding TCP, while ensuring the final resting value always transmits.
    private func scheduleThrottledNetworkConfigPush(for peerId: UUID?) {
        if let peerId {
            pendingDirtyPeerIDs.insert(peerId)
        } else {
            pendingBroadcastAll = true
        }

        guard (server != nil || onMasterConfigDispatchForTesting != nil), !connectedPeers.isEmpty else {
            pendingBroadcastAll = false
            pendingDirtyPeerIDs.removeAll()
            return
        }

        let nowNs = MonotonicClock.nowNs()
        let elapsedNs = nowNs >= lastNetworkConfigPushTimeNs ? (nowNs - lastNetworkConfigPushTimeNs) : Self.sliderNetworkThrottleNs

        if elapsedNs >= Self.sliderNetworkThrottleNs && pendingNetworkConfigPushTask == nil {
            flushThrottledNetworkConfigPush()
            return
        }

        guard pendingNetworkConfigPushTask == nil else { return }

        let delayNs = elapsedNs < Self.sliderNetworkThrottleNs
            ? (Self.sliderNetworkThrottleNs - elapsedNs)
            : Self.sliderNetworkThrottleNs
        let generation = masterSessionGeneration

        pendingNetworkConfigPushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard let self,
                  !Task.isCancelled,
                  self.masterSessionGeneration == generation else {
                return
            }
            self.pendingNetworkConfigPushTask = nil
            self.flushThrottledNetworkConfigPush()
        }
    }

    private func flushThrottledNetworkConfigPush() {
        let shouldBroadcastAll = pendingBroadcastAll
        let dirtyIDs = pendingDirtyPeerIDs
        pendingBroadcastAll = false
        pendingDirtyPeerIDs.removeAll()

        guard (server != nil || onMasterConfigDispatchForTesting != nil), !connectedPeers.isEmpty else { return }

        if shouldBroadcastAll {
            var updates: [UUID: ConfigUpdateMessage] = [:]
            updates.reserveCapacity(connectedPeers.count)
            for peer in connectedPeers {
                updates[peer.id] = makeConfigMessage(
                    for: peer.id,
                    testClickServerTimeNs: nil,
                    includeArtwork: false
                )
            }
            dispatchBroadcastConfigs(updates)
        } else if !dirtyIDs.isEmpty {
            let connectedIDSet = Set(connectedPeers.map(\.id))
            for peerId in dirtyIDs where connectedIDSet.contains(peerId) {
                dispatchSingleConfig(
                    makeConfigMessage(for: peerId, testClickServerTimeNs: nil, includeArtwork: false),
                    to: peerId
                )
            }
        }
        lastNetworkConfigPushTimeNs = MonotonicClock.nowNs()
    }

    private func pushCurrentConfigs(
        testClickServerTimeNs: UInt64?,
        includeArtwork: Bool = false,
        artworkRecipientPeerID: UUID? = nil
    ) {
        applyMasterLocalPlayerConfig()

        // Cancel any pending throttled slider push because we are broadcasting the complete,
        // up-to-date snapshot right now (and never want a stale delayed push racing with a test click).
        pendingNetworkConfigPushTask?.cancel()
        pendingNetworkConfigPushTask = nil
        pendingBroadcastAll = false
        pendingDirtyPeerIDs.removeAll()

        guard server != nil || onMasterConfigDispatchForTesting != nil else { return }
        var updates: [UUID: ConfigUpdateMessage] = [:]
        updates.reserveCapacity(connectedPeers.count)

        for peer in connectedPeers {
            let shouldIncludeArtwork = includeArtwork || (artworkRecipientPeerID == peer.id)
            updates[peer.id] = makeConfigMessage(
                for: peer.id,
                testClickServerTimeNs: testClickServerTimeNs,
                includeArtwork: shouldIncludeArtwork
            )
        }

        dispatchBroadcastConfigs(updates)
        lastNetworkConfigPushTimeNs = MonotonicClock.nowNs()
    }

    // MARK: Client Controls API

    /// Connects to a Bonjour/AWDL-discovered Master node.
    func connectToMaster(_ master: DiscoveredMaster) {
        connectClient(
            to: master.target,
            preferredInterface: preferAWDL ? master.awdlInterface : nil
        )
    }

    /// Connects directly to the user-entered `manualHost` and `manualPortText`
    /// (supports IPv4, hostnames, `host:port`, and bracketed/bare IPv6 `[::1]:port`).
    func connectManually() {
        switch ManualEndpointParser.parse(hostInput: manualHost, portInput: manualPortText) {
        case .success(let endpoint):
            manualHost = endpoint.host
            manualPortText = "\(endpoint.port)"
            connectClient(to: .hostPort(host: endpoint.host, port: endpoint.port))
        case .failure(.emptyHost):
            errorMessage = "Введите IP-адрес или имя хоста мастера."
        case .failure(.invalidHostFormat):
            errorMessage = "Некорректный формат адреса. Для IPv6 используйте [::1]:порт или введите адрес и порт в разных полях."
        case .failure(.invalidPort):
            errorMessage = "Укажите корректный TCP-порт (от 1 до 65535)."
        }
    }

    /// Disconnects from the current Master while keeping Bonjour discovery active.
    func disconnectClient() {
        clientConnectionGeneration &+= 1
        tearDownActiveClientConnection()
        clientState = .disconnected
        activeClientConfig = nil
        activeClientMasterMuted = false
        activeClientCodec = .aac256
        telemetryStore.reset()
        errorMessage = nil
        statusBanner = nil
    }

    /// Toggles local mute on this Client speaker without waiting for Master round-trip.
    func setClientLocalMuted(_ muted: Bool) {
        guard muted != clientLocalMuted else { return }
        clientLocalMuted = muted

        clientHotState?.applyLocalMuted(muted, to: clientPlayer)

        let updatedTelemetry = refreshClientTelemetryUI()
        if let activeClient = client {
            activeClient.sendTelemetryNow(updatedTelemetry)
        }
    }

    private func connectClient(to target: MeshTarget, preferredInterface: NWInterface? = nil) {
        guard mode == .client else { return }

        errorMessage = nil
        statusBanner = nil
        clientConnectionGeneration &+= 1
        let connGen = clientConnectionGeneration

        tearDownActiveClientConnection()
        clientState = .disconnected
        activeClientConfig = nil
        activeClientMasterMuted = false
        activeClientCodec = .aac256
        telemetryStore.updateClientTelemetry(
            ClientTelemetry(localMuted: clientLocalMuted),
            interfaceLabel: "Other"
        )

        let newClient = MeshClient(localIdentity: localIdentity)
        newClient.preferAWDL = preferAWDL
        let newPlayer = CoreAudioPlayer(clockSynchronizer: newClient.clockSynchronizer)
        let newVolumeController = SystemVolumeController()
        let hotState = ClientHotPathState(initialLocalMuted: clientLocalMuted)
        let codecTracker = ClientCodecStreamTracker()

        var newAACDecoder: AACDecoder?
        do {
            newAACDecoder = try AACDecoder()
        } catch {
            MeshLogger.shared.error(
                category: .audio,
                "Failed to initialize client AACDecoder (\(error)); only PCM streams can be decoded"
            )
        }

        hotState.applyLocalMuted(clientLocalMuted, to: newPlayer)

        newVolumeController.onVolumeLockReverted = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.clientConnectionGeneration == connGen,
                      self.clientVolumeLocked else {
                    return
                }
                self.showClientVolumeRevertNotice(connectionGeneration: connGen)
            }
        }

        // Wire ZERO-HOP audio & telemetry hot paths BEFORE starting playback or network!
        newClient.onAudioChunk = { [weak newPlayer, weak newAACDecoder] chunk in
            codecTracker.resetDecoderIfSwitchingFromEncoded(newAACDecoder)
            newPlayer?.enqueue(chunk: chunk)
        }

        newClient.onEncodedAudioChunk = { [weak newPlayer, weak newAACDecoder] packet in
            guard let decoder = newAACDecoder else {
                MeshLogger.shared.logRateLimited(
                    key: "client.aac.unavailable",
                    minIntervalSeconds: 5.0,
                    level: .error,
                    category: .audio,
                    "Received \(packet.codec.shortName) audio packet but AACDecoder is unavailable"
                )
                return
            }
            codecTracker.noteEncodedPacket()
            do {
                let decodedChunks = try decoder.decode(packet: packet)
                for chunk in decodedChunks {
                    newPlayer?.enqueue(chunk: chunk)
                }
            } catch {
                MeshLogger.shared.logRateLimited(
                    key: "client.aac.decode.error",
                    minIntervalSeconds: 5.0,
                    level: .error,
                    category: .audio,
                    "Client AAC decode failed: \(error)"
                )
            }
        }

        newClient.onWillReconnect = { [weak newPlayer, weak newAACDecoder] _, _ in
            hotState.resetLocatePingDeduplication()
            codecTracker.noteReset()
            newAACDecoder?.reset()
            newPlayer?.resetBuffer()
        }

        let synchronizer = newClient.clockSynchronizer
        newClient.onConfigUpdate = { [weak newPlayer, weak newVolumeController, weak synchronizer, weak self] msg in
            hotState.applyRemoteConfig(msg, to: newPlayer)
            if let clickNs = msg.testClickServerTimeNs {
                newPlayer?.scheduleTestClick(atServerTimeNs: clickNs)
            }
            if let sweep = msg.calibrationSweep {
                newPlayer?.scheduleCalibrationSweep(sweep)
                let clk = synchronizer?.snapshot() ?? ClockSnapshot()
                let nowServerNs = synchronizer?.localToServerTimeNs(MonotonicClock.nowNs()) ?? MonotonicClock.nowNs()
                let leadMs = Double(MonotonicClock.signedDiff(sweep.startServerTimeNs, nowServerNs)) / 1_000_000.0
                let hwLatencyMs = newPlayer?.currentOutputLatencyMs ?? 0.0
                let sweepLog = String(
                    format: "Client scheduled calibration sweep: id=%@, leadMs=%.1fms, dur=%dms, gain=%.2f, clockSynced=%@, rtt=%.1fms, jitter=%.1fms, hwOutLatency=%.1fms, currentDelay=%.1fms",
                    sweep.id.uuidString,
                    leadMs,
                    sweep.durationMs,
                    sweep.gainLinear,
                    clk.isSynced ? "yes" : "no",
                    clk.estimatedRttMs,
                    clk.jitterMs,
                    hwLatencyMs,
                    msg.speakerConfig.delayOffsetMs
                )
                if leadMs < 20.0 || !clk.isSynced {
                    MeshLogger.shared.warning(category: .audio, sweepLog)
                } else {
                    MeshLogger.shared.info(category: .audio, sweepLog)
                }
            }
            if let locatePing = msg.locatePing, hotState.shouldTriggerLocatePing(locatePing) {
                newPlayer?.scheduleLocateChime(atServerTimeNs: locatePing.serverTimeNs)
            }

            if msg.volumeLockEnabled == true {
                newVolumeController?.setMode(.slaveLock)
                if let vol = msg.systemVolume {
                    newVolumeController?.applyRemoteTarget(
                        volume: vol,
                        muted: msg.systemMuted ?? false
                    )
                }
            } else if msg.volumeLockEnabled == false {
                newVolumeController?.setMode(.detached)
            }

            Task { @MainActor [weak self] in
                guard let self, self.clientConnectionGeneration == connGen else { return }
                self.handleClientConfigUpdate(msg, connectionGeneration: connGen)
            }
        }

        newClient.telemetryProvider = { [weak newPlayer, weak synchronizer] in
            let buf = newPlayer?.telemetry() ?? JitterBufferTelemetry()
            let clk = synchronizer?.snapshot() ?? ClockSnapshot()
            return ClientTelemetry(
                localMuted: hotState.localMuted,
                bufferFillMs: buf.bufferFillMs,
                driftPpm: buf.driftPpm,
                rttMs: clk.estimatedRttMs,
                jitterMs: clk.jitterMs,
                clockSynced: clk.isSynced,
                underrunCount: buf.underrunCount
            )
        }

        newClient.onStateChanged = { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self, self.clientConnectionGeneration == connGen else { return }
                self.clientState = newState
                switch newState {
                case .connected:
                    self.errorMessage = nil
                    self.sleepPreventer.begin(reason: "MeshAudio Client playback")
                case .connecting:
                    self.sleepPreventer.begin(reason: "MeshAudio Client playback")
                case .reconnecting:
                    self.lastHandledLocatePingID = nil
                    self.sleepPreventer.begin(reason: "MeshAudio Client playback")
                case .disconnected:
                    self.clientVolumeController?.stop()
                    self.clientVolumeLocked = false
                    self.clientSyncedVolume = nil
                    self.clientSyncedMuted = false
                    self.clientVolumeRevertNoticeTask?.cancel()
                    self.clientVolumeRevertNoticeTask = nil
                    self.clientVolumeRevertNotice = false
                    self.activeClientCalibrationBypass = false
                    self.resetClientV11State()
                    self.sleepPreventer.end()
                }
            }
        }

        newClient.onError = { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.clientConnectionGeneration == connGen else { return }
                if case .connected = self.clientState {
                    return
                }
                self.errorMessage = "Ошибка подключения: \(error.localizedDescription)"
            }
        }

        do {
            try newPlayer.start()
        } catch {
            newVolumeController.onVolumeLockReverted = nil
            newVolumeController.stop()
            newPlayer.stop()
            clientState = .disconnected
            errorMessage = "Не удалось запустить воспроизведение: \(error.localizedDescription)"
            return
        }

        self.client = newClient
        self.clientPlayer = newPlayer
        self.clientAACDecoder = newAACDecoder
        self.clientVolumeController = newVolumeController
        self.clientHotState = hotState
        self.clientState = .connecting(target.displayName)
        sleepPreventer.begin(reason: "MeshAudio Client playback")
        startClientTelemetryTimer(connectionGeneration: connGen)

        newClient.connect(to: target, preferredInterface: preferredInterface)
    }

    private func handleClientConfigUpdate(_ msg: ConfigUpdateMessage, connectionGeneration: UInt64) {
        let previousDelayMs = activeClientConfig?.delayOffsetMs ?? 0.0
        let newDelayMs = msg.speakerConfig.delayOffsetMs
        if abs(newDelayMs - previousDelayMs) >= 0.05 {
            let hwOutLatencyMs = clientPlayer?.currentOutputLatencyMs ?? 0.0
            MeshLogger.shared.info(
                category: .audio,
                String(
                    format: "Client delayOffsetMs changed: %.1f -> %.1f ms (latencyTarget=%dms, hwOutLatency=%.1fms)",
                    previousDelayMs,
                    newDelayMs,
                    msg.targetLatencyMs,
                    hwOutLatencyMs
                )
            )
        }
        activeClientConfig = msg.speakerConfig
        activeClientMasterMuted = msg.masterMuted
        activeClientLatencyMs = msg.targetLatencyMs
        if let codec = msg.audioCodec {
            activeClientCodec = codec
        }
        activeClientCalibrationBypass = msg.calibrationBypassActive ?? false
        if let lockEnabled = msg.volumeLockEnabled {
            clientVolumeLocked = lockEnabled
            if lockEnabled {
                if let vol = msg.systemVolume {
                    clientSyncedVolume = vol
                }
                if let muted = msg.systemMuted {
                    clientSyncedMuted = muted
                }
            } else {
                clientSyncedVolume = nil
                clientSyncedMuted = false
                clientVolumeRevertNoticeTask?.cancel()
                clientVolumeRevertNoticeTask = nil
                clientVolumeRevertNotice = false
            }
        }

        // Now Playing track metadata (equality-guarded).
        let previousNowPlaying = clientNowPlaying
        if clientNowPlaying != msg.nowPlaying {
            clientNowPlaying = msg.nowPlaying
        }

        // Artwork cache: persist across subsequent volume/DSP updates sharing the same artworkID.
        if let nowPlaying = msg.nowPlaying {
            if let jpeg = msg.nowPlayingArtworkJPEG, !jpeg.isEmpty {
                if clientNowPlayingArtwork != jpeg {
                    clientNowPlayingArtwork = jpeg
                }
                clientCachedArtworkID = nowPlaying.artworkID
            } else if nowPlaying.artworkID != clientCachedArtworkID
                || (nowPlaying.artworkID == nil && previousNowPlaying != nowPlaying) {
                if clientNowPlayingArtwork != nil {
                    clientNowPlayingArtwork = nil
                }
                clientCachedArtworkID = nowPlaying.artworkID
            }
        } else {
            if clientNowPlayingArtwork != nil {
                clientNowPlayingArtwork = nil
            }
            clientCachedArtworkID = nil
        }

        // 2D Sound Stage snapshot (update only when payload carries a stage snapshot).
        if let layout = msg.stageLayout, clientStageLayout != layout {
            clientStageLayout = layout
        }

        // Targeted locate ping flash (deduplicated by ping.id; suppressed during acoustic calibration).
        if let locatePing = msg.locatePing, locatePing.id != lastHandledLocatePingID {
            lastHandledLocatePingID = locatePing.id
            if !activeClientCalibrationBypass {
                triggerClientLocateFlash(connectionGeneration: connectionGeneration)
            }
        }
    }

    private func triggerClientLocateFlash(connectionGeneration: UInt64) {
        clientLocateFlashTask?.cancel()
        clientLocateFlashActive = true
        clientLocateFlashToken &+= 1
        let expectedToken = clientLocateFlashToken
        clientLocateFlashTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard let self,
                  !Task.isCancelled,
                  self.clientConnectionGeneration == connectionGeneration,
                  self.clientLocateFlashToken == expectedToken else {
                return
            }
            self.clientLocateFlashActive = false
            self.clientLocateFlashTask = nil
        }
    }

    private func showClientVolumeRevertNotice(connectionGeneration: UInt64) {
        clientVolumeRevertNoticeTask?.cancel()
        clientVolumeRevertNotice = true
        clientVolumeRevertNoticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self,
                  !Task.isCancelled,
                  self.clientConnectionGeneration == connectionGeneration else {
                return
            }
            self.clientVolumeRevertNotice = false
            self.clientVolumeRevertNoticeTask = nil
        }
    }

    private func tearDownActiveClientConnection() {
        clientTelemetryTimerTask?.cancel()
        clientTelemetryTimerTask = nil
        lastPerfLogTimeNs = 0

        clientVolumeRevertNoticeTask?.cancel()
        clientVolumeRevertNoticeTask = nil
        clientVolumeRevertNotice = false

        if let cli = client {
            cli.onAudioChunk = nil
            cli.onEncodedAudioChunk = nil
            cli.onStateChanged = nil
            cli.onConfigUpdate = nil
            cli.onClockUpdate = nil
            cli.onWillReconnect = nil
            cli.onError = nil
            cli.telemetryProvider = nil
            cli.disconnect()
            client = nil
        }

        clientAACDecoder = nil

        if let volController = clientVolumeController {
            volController.onVolumeLockReverted = nil
            volController.stop()
            clientVolumeController = nil
        }
        clientVolumeLocked = false
        clientSyncedVolume = nil
        clientSyncedMuted = false
        activeClientCalibrationBypass = false
        resetClientV11State()

        if let player = clientPlayer {
            player.stop()
            clientPlayer = nil
        }

        clientHotState = nil
        sleepPreventer.end()
    }

    // MARK: 1 Hz Telemetry Timers, Weak-Wi-Fi Escalation & Diagnostics

    private func startMasterTelemetryTimer(generation: UInt64) {
        masterTelemetryTimerTask?.cancel()
        let nowNs = MonotonicClock.nowNs()
        lastMasterStatsTickNs = nowNs
        lastPerfLogTimeNs = nowNs

        masterTelemetryTimerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self,
                      !Task.isCancelled,
                      self.masterSessionGeneration == generation,
                      self.isMasterRunning else {
                    return
                }
                self.tickMasterTelemetry()
            }
        }
    }

    private func tickMasterTelemetry() {
        let nowNs = MonotonicClock.nowNs()

        // 1. Flush buffered peer telemetry & per-peer network diagnostics to TelemetryStore.
        let connectedIDs = Set(connectedPeers.map(\.id))
        let rawTelemetry = peerTelemetryInbox.snapshot()
        var filteredTelemetry: [UUID: ClientTelemetry] = [:]
        filteredTelemetry.reserveCapacity(connectedIDs.count)
        for peerId in connectedIDs {
            if let entry = rawTelemetry[peerId] {
                filteredTelemetry[peerId] = entry
            }
        }
        latestPeerTelemetry = filteredTelemetry
        telemetryStore.updatePeerTelemetry(filteredTelemetry)

        let netDiags = server?.peerNetworkDiagnostics() ?? [:]
        telemetryStore.updatePeerNetworkDiagnostics(netDiags)

        // 2. Compute live TX stream bitrate & packet rate.
        let (bytes, packets) = masterBroadcastPipeline?.consumeWireStats() ?? (0, 0)
        let rawElapsed = (lastMasterStatsTickNs > 0 && nowNs > lastMasterStatsTickNs)
            ? Double(nowNs - lastMasterStatsTickNs) / 1_000_000_000.0
            : 1.0
        let elapsedSec = min(max(rawElapsed, 0.2), 5.0)
        lastMasterStatsTickNs = nowNs

        let bitrateKbps = (Double(bytes) * 8.0) / (elapsedSec * 1000.0)
        let packetRateHz = Double(packets) / elapsedSec
        telemetryStore.updateStreamRates(bitrateKbps: bitrateKbps, packetRateHz: packetRateHz)

        // 3. Refresh Diagnostics sheet metrics ONLY when open, plus 60-second .perf logging.
        var capturedHealth: ProcessHealthSnapshot? = nil
        if telemetryStore.isDiagnosticsSheetOpen {
            let health = ProcessDiagnostics.capture()
            capturedHealth = health
            telemetryStore.refreshDiagnosticsNow(health: health)
        }

        if nowNs >= lastPerfLogTimeNs && (nowNs - lastPerfLogTimeNs) >= Self.perfLogIntervalNs {
            lastPerfLogTimeNs = nowNs
            let health = capturedHealth ?? ProcessDiagnostics.capture()
            let totalDrops = netDiags.values.reduce(UInt64(0)) { $0 &+ $1.droppedChunks }
            MeshLogger.shared.info(
                category: .perf,
                String(
                    format: "Master perf: cpu=%.1f%% ram=%.1fMB threads=%d thermal=%@ codec=%@ latency=%dms tx=%.0fkbps/%.1fpps peers=%d drops=%llu",
                    health.cpuUsagePercent,
                    health.memoryResidentMB,
                    health.threadCount,
                    health.thermalState,
                    audioCodecMode.shortName,
                    latencyMode.targetLatencyMs,
                    bitrateKbps,
                    packetRateHz,
                    connectedPeers.count,
                    totalDrops
                )
            )
            for peer in connectedPeers {
                let cfg = speakerConfigs[peer.id]
                let tel = filteredTelemetry[peer.id]
                let diag = netDiags[peer.id]
                MeshLogger.shared.info(
                    category: .perf,
                    String(
                        format: "Master peer perf: name=%@, iface=%@, synced=%@, rtt=%.1fms, jitter=%.1fms, buf=%.0fms, drift=%+.1fppm, delay=%.1fms, underruns=%llu, drops=%llu, inFlight=%d",
                        peer.name,
                        diag?.interfaceLabel ?? "Other",
                        (tel?.clockSynced == true) ? "yes" : "no",
                        tel?.rttMs ?? 0.0,
                        tel?.jitterMs ?? 0.0,
                        tel?.bufferFillMs ?? 0.0,
                        tel?.driftPpm ?? 0.0,
                        cfg?.delayOffsetMs ?? 0.0,
                        tel?.underrunCount ?? 0,
                        diag?.droppedChunks ?? 0,
                        diag?.inFlightChunks ?? 0
                    )
                )
            }
        }

        // 4. Evaluate automatic Weak-Wi-Fi escalation (350 ms -> 500 ms).
        evaluateWeakWiFiAutoEscalation(
            nowNs: nowNs,
            peerTelemetry: filteredTelemetry,
            netDiags: netDiags
        )
    }

    private func evaluateWeakWiFiAutoEscalation(
        nowNs: UInt64,
        peerTelemetry: [UUID: ClientTelemetry],
        netDiags: [UUID: PeerNetworkDiagnostics]
    ) {
        if connectedPeers.isEmpty {
            if !peerStabilityStates.isEmpty {
                peerStabilityStates.removeAll()
            }
            return
        }

        let activePeerIDs = Set(connectedPeers.map(\.id))
        if peerStabilityStates.count > activePeerIDs.count {
            peerStabilityStates = peerStabilityStates.filter { activePeerIDs.contains($0.key) }
        }

        // Never auto-escalate out of Video (100 ms), already Weak-Wi-Fi (500 ms), or during calibration.
        guard latencyMode == .music && !isCalibrating else {
            // Keep baseline counters fresh ONLY for clock-synced peers so returning to `.music`
            // starts clean without false deltas from peers whose first telemetry arrives later.
            for peer in connectedPeers {
                if let tel = peerTelemetry[peer.id], tel.clockSynced {
                    let drops = netDiags[peer.id]?.droppedChunks ?? 0
                    peerStabilityStates[peer.id] = PeerStabilityState(
                        lastUnderrunCount: tel.underrunCount,
                        lastDroppedChunks: drops,
                        recentEvents: [],
                        consecutiveHighJitterSeconds: 0
                    )
                } else {
                    peerStabilityStates.removeValue(forKey: peer.id)
                }
            }
            return
        }

        let inCooldown = nowNs < manualMusicCooldownUntilNs

        for peer in connectedPeers {
            guard let telemetry = peerTelemetry[peer.id], telemetry.clockSynced else {
                // Drop stale stability history while unsynced so re-acquiring clock lock
                // establishes a fresh baseline without stale high-jitter streaks.
                peerStabilityStates.removeValue(forKey: peer.id)
                continue
            }

            let currentUnderruns = telemetry.underrunCount
            let currentDrops = netDiags[peer.id]?.droppedChunks ?? 0
            let isHighJitterOrRTT = (telemetry.jitterMs.isFinite && telemetry.jitterMs > 18.0)
                || (telemetry.rttMs.isFinite && telemetry.rttMs > 45.0)

            guard var state = peerStabilityStates[peer.id] else {
                peerStabilityStates[peer.id] = PeerStabilityState(
                    lastUnderrunCount: currentUnderruns,
                    lastDroppedChunks: currentDrops,
                    recentEvents: [],
                    consecutiveHighJitterSeconds: isHighJitterOrRTT ? 1 : 0
                )
                continue
            }

            let deltaUnderruns = currentUnderruns >= state.lastUnderrunCount
                ? (currentUnderruns - state.lastUnderrunCount)
                : 0
            let deltaDrops = currentDrops >= state.lastDroppedChunks
                ? (currentDrops - state.lastDroppedChunks)
                : 0
            state.lastUnderrunCount = currentUnderruns
            state.lastDroppedChunks = currentDrops

            if deltaUnderruns > 0 || deltaDrops > 0 {
                state.recentEvents.append((timestampNs: nowNs, underruns: deltaUnderruns, drops: deltaDrops))
            }

            let cutoffNs = nowNs > Self.weakWiFiRollingWindowNs ? (nowNs - Self.weakWiFiRollingWindowNs) : 0
            state.recentEvents.removeAll { $0.timestampNs < cutoffNs }

            let rollingUnderruns = state.recentEvents.reduce(UInt64(0)) { $0 &+ $1.underruns }
            let rollingDrops = state.recentEvents.reduce(UInt64(0)) { $0 &+ $1.drops }

            if isHighJitterOrRTT {
                state.consecutiveHighJitterSeconds += 1
            } else {
                state.consecutiveHighJitterSeconds = 0
            }

            peerStabilityStates[peer.id] = state

            if !inCooldown && (
                rollingUnderruns >= 2
                    || rollingDrops >= 2
                    || state.consecutiveHighJitterSeconds >= 3
            ) {
                MeshLogger.shared.warning(
                    category: .network,
                    String(
                        format: "Auto Weak-Wi-Fi escalation (350ms -> 500ms): peer=%@, deltaDrops=%llu, deltaUnderruns=%llu, rttMs=%.1f, jitterMs=%.1f, highJitterSec=%d",
                        peer.name,
                        rollingDrops,
                        rollingUnderruns,
                        telemetry.rttMs,
                        telemetry.jitterMs,
                        state.consecutiveHighJitterSeconds
                    )
                )
                setLatencyMode(.weakWiFi, isAutomatic: true)
                autoWeakWiFiBanner = "Обнаружен слабый Wi-Fi — буфер автоматически увеличен до 500 мс"
                peerStabilityStates.removeAll()
                break
            }
        }
    }

    private func startClientTelemetryTimer(connectionGeneration: UInt64) {
        clientTelemetryTimerTask?.cancel()
        lastPerfLogTimeNs = MonotonicClock.nowNs()

        clientTelemetryTimerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self,
                      !Task.isCancelled,
                      self.clientConnectionGeneration == connectionGeneration else {
                    return
                }
                self.tickClientTelemetry()
            }
        }
    }

    private func tickClientTelemetry() {
        let telemetry = refreshClientTelemetryUI()
        let iface = telemetryStore.clientInterfaceLabel
        let nowNs = MonotonicClock.nowNs()

        var capturedHealth: ProcessHealthSnapshot? = nil
        if telemetryStore.isDiagnosticsSheetOpen {
            let health = ProcessDiagnostics.capture()
            capturedHealth = health
            telemetryStore.refreshDiagnosticsNow(health: health)
        }

        if nowNs >= lastPerfLogTimeNs && (nowNs - lastPerfLogTimeNs) >= Self.perfLogIntervalNs {
            lastPerfLogTimeNs = nowNs
            let health = capturedHealth ?? ProcessDiagnostics.capture()
            MeshLogger.shared.info(
                category: .perf,
                String(
                    format: "Client perf: cpu=%.1f%% ram=%.1fMB threads=%d thermal=%@ iface=%@ codec=%@ synced=%@ rtt=%.1fms jitter=%.1fms buf=%.0fms drift=%+.1fppm underruns=%llu",
                    health.cpuUsagePercent,
                    health.memoryResidentMB,
                    health.threadCount,
                    health.thermalState,
                    iface,
                    activeClientCodec.shortName,
                    telemetry.clockSynced ? "yes" : "no",
                    telemetry.rttMs,
                    telemetry.jitterMs,
                    telemetry.bufferFillMs,
                    telemetry.driftPpm,
                    telemetry.underrunCount
                )
            )
        }
    }

    @discardableResult
    private func refreshClientTelemetryUI() -> ClientTelemetry {
        guard let player = clientPlayer, let cli = client else {
            return telemetryStore.clientTelemetry
        }
        let buf = player.telemetry()
        let clk = cli.clockSynchronizer.snapshot()
        let snapshot = ClientTelemetry(
            localMuted: clientLocalMuted,
            bufferFillMs: buf.bufferFillMs,
            driftPpm: buf.driftPpm,
            rttMs: clk.estimatedRttMs,
            jitterMs: clk.jitterMs,
            clockSynced: clk.isSynced,
            underrunCount: buf.underrunCount
        )
        telemetryStore.updateClientTelemetry(snapshot, interfaceLabel: cli.currentInterfaceLabel())
        return snapshot
    }

    /// Exports a full diagnostic text bundle (hardware/process health, runtime stream & peer
    /// stats, and last 200 structured logs) for troubleshooting and sharing.
    func buildDiagnosticReport() -> String {
        var lines: [String] = []
        let modeName: String
        switch mode {
        case .selecting: modeName = "Selecting"
        case .master: modeName = "Master"
        case .client: modeName = "Client"
        }

        lines.append("Mode: \(modeName)")
        lines.append("Node: \(localIdentity.name) (\(localIdentity.deviceClass.displayName), \(localIdentity.modelIdentifier))")

        switch mode {
        case .selecting:
            lines.append("Status: Idle (no active session)")

        case .master:
            let ips = localIPs.isEmpty ? "none" : localIPs.joined(separator: ", ")
            lines.append("Master Running: \(isMasterRunning) | TCP: \(serverTCPPort.map(String.init) ?? "-") | UDP: \(serverUDPPort.map(String.init) ?? "-") | IPs: [\(ips)]")
            lines.append(
                String(
                    format: "Stream: Codec=%@ | Latency=%dms (%@) | TX=%.1f kbps (%.1f pkt/s)",
                    audioCodecMode.displayName,
                    latencyMode.targetLatencyMs,
                    latencyMode.rawValue,
                    telemetryStore.currentStreamBitrateKbps,
                    telemetryStore.currentStreamPacketRateHz
                )
            )
            lines.append(
                String(
                    format: "Audio: Layout=%@ | Crossover=%.0f Hz | MasterGain=%+.1f dB | MasterMuted=%@ | BroadcastOnly=%@ | VolumeLock=%@",
                    layoutPreset.rawValue,
                    crossoverHz,
                    masterGainDb,
                    masterMuted ? "yes" : "no",
                    masterBroadcastOnly ? "yes" : "no",
                    volumeSyncLockEnabled ? "yes" : "no"
                )
            )
            lines.append("Active Speakers (\(1 + connectedPeers.count) total):")
            let masterCfg = speakerConfigs[localIdentity.id] ?? SpeakerConfig(crossoverHz: crossoverHz)
            lines.append(
                String(
                    format: "  - [Master] %@: role=%@ hpf=%@ gain=%+.1fdB delay=%+.1fms muted=%@",
                    localIdentity.name,
                    masterCfg.role.rawValue,
                    masterCfg.hpfEnabled ? "on" : "off",
                    masterCfg.gainDb,
                    masterCfg.delayOffsetMs,
                    (masterCfg.muted || masterBroadcastOnly) ? "yes" : "no"
                )
            )
            let currentNetDiags = server?.peerNetworkDiagnostics() ?? telemetryStore.peerNetworkDiagnostics
            for peer in connectedPeers {
                let cfg = speakerConfigs[peer.id] ?? SpeakerConfig(crossoverHz: crossoverHz)
                let tel = peerTelemetryInbox.telemetry(for: peer.id) ?? latestPeerTelemetry[peer.id]
                let diag = currentNetDiags[peer.id]
                let sentMB = Double(diag?.bytesSent ?? 0) / (1024.0 * 1024.0)
                lines.append(
                    String(
                        format: "  - [Peer] %@ (%@): role=%@ hpf=%@ gain=%+.1fdB delay=%+.1fms iface=%@ ep=%@ synced=%@ rtt=%.1fms jitter=%.1fms buf=%.0fms drift=%+.1fppm inFlight=%d drops=%llu underruns=%llu sent=%.2fMB",
                        peer.name,
                        peer.deviceClass.displayName,
                        cfg.role.rawValue,
                        cfg.hpfEnabled ? "on" : "off",
                        cfg.gainDb,
                        cfg.delayOffsetMs,
                        diag?.interfaceLabel ?? "Other",
                        diag.flatMap { $0.remoteEndpoint.isEmpty ? nil : $0.remoteEndpoint } ?? "-",
                        (tel?.clockSynced == true) ? "yes" : "no",
                        tel?.rttMs ?? 0.0,
                        tel?.jitterMs ?? 0.0,
                        tel?.bufferFillMs ?? 0.0,
                        tel?.driftPpm ?? 0.0,
                        diag?.inFlightChunks ?? 0,
                        diag?.droppedChunks ?? 0,
                        tel?.underrunCount ?? 0,
                        sentMB
                    )
                )
            }

        case .client:
            let tel = refreshClientTelemetryUI()
            lines.append("Status: \(conciseStatusText)")
            lines.append("Interface: \(telemetryStore.clientInterfaceLabel) | Codec: \(activeClientCodec.displayName) | TargetLatency: \(activeClientLatencyMs) ms")
            lines.append(
                String(
                    format: "Role: %@ | HPF: %@ | LocalMuted: %@ | MasterMuted: %@ | VolumeLock: %@",
                    activeClientConfig?.role.rawValue ?? "none",
                    (activeClientConfig?.hpfEnabled == true) ? "on" : "off",
                    clientLocalMuted ? "yes" : "no",
                    activeClientMasterMuted ? "yes" : "no",
                    clientVolumeLocked ? "yes" : "no"
                )
            )
            lines.append(
                String(
                    format: "Link: synced=%@ rtt=%.1fms jitter=%.1fms buf=%.0fms drift=%+.1fppm underruns=%llu",
                    tel.clockSynced ? "yes" : "no",
                    tel.rttMs,
                    tel.jitterMs,
                    tel.bufferFillMs,
                    tel.driftPpm,
                    tel.underrunCount
                )
            )
        }

        return MeshLogger.shared.exportDiagnosticReport(extraSummary: lines.joined(separator: "\n"))
    }

    // MARK: System & Error Helpers

    private static func resolveLocalComputerName() -> String {
        if let cfName = SCDynamicStoreCopyComputerName(nil, nil) as String? {
            let trimmed = cfName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        if let localized = Host.current().localizedName {
            let trimmed = localized.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        let fallback = ProcessInfo.processInfo.hostName
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? "Mac" : fallback
    }

    private static func localizedCaptureError(_ error: Error) -> String {
        let permissionHint = "Откройте Системные настройки → Конфиденциальность и безопасность → Запись системного аудио, разрешите доступ для MeshAudio и нажмите «Повторить»."
        if let tapError = error as? ProcessTapError {
            switch tapError {
            case .unsupportedOS:
                return "Захват системного звука требует macOS 14.2 или новее."
            case .noSelectedProcesses:
                return "Выберите хотя бы одно активное приложение для захвата звука."
            case .tapCreationFailed(let status):
                return "Не удалось создать захват системного звука (OSStatus \(status)). \(permissionHint)"
            case .aggregateCreationFailed(let status):
                return "Не удалось создать виртуальный агрегат CoreAudio (OSStatus \(status)). \(permissionHint)"
            case .ioProcCreationFailed(let status):
                return "Не удалось подключить обработчик аудиопотока (OSStatus \(status))."
            case .startFailed(let status):
                return "Не удалось запустить захват звука (OSStatus \(status)). \(permissionHint)"
            case .formatReadFailed(let status):
                return "Не удалось прочитать формат аудиопотока (OSStatus \(status))."
            case .converterCreationFailed(let status):
                return "Не удалось настроить ресемплер аудиопотока (OSStatus \(status))."
            }
        }
        return "Ошибка захвата звука: \(error.localizedDescription)"
    }

    // MARK: Internal Testing Seams

    internal func configureMasterForTesting(
        masterIdentity: PeerIdentity? = nil,
        peers: [PeerIdentity] = [],
        isRunning: Bool = true
    ) {
        stopAll()
        if let masterIdentity {
            localIdentity = masterIdentity
        }
        localIdentity.isMaster = true
        mode = .master
        isMasterRunning = isRunning
        connectedPeers = peers
        previousBroadcastOnly = masterBroadcastOnly
        syncCaptureFilterShadow()
        replanConfigsLocally(wasBroadcastOnly: previousBroadcastOnly)
    }

    internal func simulatePeerConnectedForTesting(_ peer: PeerIdentity) {
        handlePeerConnected(ConnectedPeer(peer: peer, telemetry: nil))
    }

    internal func simulatePeerDisconnectedForTesting(_ peer: PeerIdentity) {
        handlePeerDisconnected(peer)
    }

    internal func applyNowPlayingUpdateForTesting(_ update: NowPlayingUpdate) {
        applyNowPlayingUpdate(update)
    }

    internal func applyClientConfigUpdateForTesting(_ msg: ConfigUpdateMessage) {
        handleClientConfigUpdate(msg, connectionGeneration: clientConnectionGeneration)
    }

    internal func setCalibrationAppliedDelaysForTesting(_ delays: [UUID: Double]) {
        calibrationAppliedDelays = delays
        rebuildStageLayout(broadcastToPeers: isMasterRunning)
    }

    internal func allowedCapturePIDsForTesting() -> Set<pid_t>? {
        captureFilterShadow.allowedPIDs()
    }
}
