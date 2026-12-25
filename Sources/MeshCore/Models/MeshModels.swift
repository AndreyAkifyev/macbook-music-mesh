import Foundation
import IOKit

// MARK: - AudioConstants

/// Global audio format, wire protocol, and DSP constants shared across MeshAudio modules.
public enum AudioConstants {
    /// Fixed processing & transport sample rate in Hz.
    public static let sampleRate: Double = 48_000
    /// Stereo channel count.
    public static let channels: Int = 2
    /// Sample width in bytes (signed 16-bit PCM).
    public static let bytesPerSample: Int = 2
    /// Interleaved stereo frame size in bytes (2 channels * 2 bytes).
    public static let bytesPerFrame: Int = 4
    /// Audio chunk duration in frames (480 frames @ 48 kHz = 10 ms).
    public static let chunkFrames: Int = 480
    /// Audio chunk payload size in bytes (480 frames * 4 bytes/frame = 1920 bytes).
    public static let chunkBytes: Int = 1920
    /// Wire protocol version negotiated during handshake.
    public static let protocolVersion: UInt16 = 1
    /// Bonjour service type advertised by the master node.
    public static let bonjourServiceType: String = "_meshaudio._tcp"
    /// Default Linkwitz-Riley crossover frequency in Hz.
    public static let defaultCrossoverHz: Double = 140.0
    /// Minimum allowed crossover frequency in Hz.
    public static let minCrossoverHz: Double = 80.0
    /// Maximum allowed crossover frequency in Hz.
    public static let maxCrossoverHz: Double = 220.0
    /// Minimum per-speaker gain trim in dB.
    public static let minGainDb: Double = -24.0
    /// Maximum per-speaker gain trim in dB.
    public static let maxGainDb: Double = 6.0
    /// Minimum per-speaker manual delay offset in milliseconds.
    public static let minDelayOffsetMs: Double = -100.0
    /// Maximum per-speaker manual delay offset in milliseconds.
    public static let maxDelayOffsetMs: Double = 100.0
}

// MARK: - DeviceClass

/// Acoustic hardware class used for automatic speaker role assignment.
public enum DeviceClass: String, Codable, Sendable, Equatable {
    case macBookPro
    case macBookAir
    case other

    /// Human-readable device class label.
    public var displayName: String {
        switch self {
        case .macBookPro:
            return "MacBook Pro"
        case .macBookAir:
            return "MacBook Air"
        case .other:
            return "Mac"
        }
    }

    private static let knownMacBookProModels: Set<String> = [
        // M2 / M2 Pro / M2 Max MacBook Pro
        "Mac14,5", "Mac14,6", "Mac14,7", "Mac14,9", "Mac14,10",
        // M3 / M3 Pro / M3 Max MacBook Pro
        "Mac15,3", "Mac15,6", "Mac15,7", "Mac15,8", "Mac15,9", "Mac15,10", "Mac15,11",
        // M4 / M4 Pro / M4 Max MacBook Pro
        "Mac16,1", "Mac16,5", "Mac16,6", "Mac16,7", "Mac16,8"
    ]

    private static let knownMacBookAirModels: Set<String> = [
        // M2 MacBook Air
        "Mac14,2", "Mac14,15",
        // M3 MacBook Air
        "Mac15,12", "Mac15,13",
        // M4 MacBook Air
        "Mac16,12", "Mac16,13"
    ]

    /// Detects the hardware class from a marketing product name (e.g., IORegistry `product-name`).
    public static func detect(fromProductName productName: String) -> DeviceClass {
        let normalized = productName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.contains("macbook pro") {
            return .macBookPro
        }
        if normalized.contains("macbook air") {
            return .macBookAir
        }
        return .other
    }

    /// Detects the hardware class from a `hw.model` identifier and optional IORegistry `product-name`.
    ///
    /// When `productName` is provided and identifies a MacBook Pro or MacBook Air, it takes
    /// precedence so future Apple Silicon generations (M5+) are recognized automatically.
    public static func detect(
        fromModelIdentifier modelIdentifier: String,
        productName: String? = nil
    ) -> DeviceClass {
        if let productName, !productName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let fromProduct = detect(fromProductName: productName)
            if fromProduct != .other {
                return fromProduct
            }
        }

        let trimmed = modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()

        if lowered.contains("macbookpro") || lowered.contains("macbook pro") {
            return .macBookPro
        }
        if lowered.contains("macbookair") || lowered.contains("macbook air") {
            return .macBookAir
        }
        if knownMacBookProModels.contains(trimmed) {
            return .macBookPro
        }
        if knownMacBookAirModels.contains(trimmed) {
            return .macBookAir
        }

        // Case-insensitive lookup for known MacXX,Y identifiers
        if knownMacBookProModels.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return .macBookPro
        }
        if knownMacBookAirModels.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return .macBookAir
        }

        return .other
    }

    /// Reads `hw.model` via `sysctlbyname`.
    public static func currentModelIdentifier() -> String {
        var size: Int = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else {
            return "Unknown"
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0, size > 0 else {
            return "Unknown"
        }
        let validCount = min(size, buffer.count)
        let bytes = buffer.prefix(validCount).prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        guard !bytes.isEmpty else {
            return "Unknown"
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Reads the IORegistry `product-name` property on Apple Silicon / Intel Macs when available.
    public static func currentProductName() -> String? {
        if let matching = IOServiceNameMatching("product") {
            let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
            if service != IO_OBJECT_NULL {
                defer { IOObjectRelease(service) }
                if let value = readProductNameProperty(from: service) {
                    return value
                }
            }
        }

        // Fallback: inspect IOPlatformExpertDevice directly
        if let platformMatching = IOServiceMatching("IOPlatformExpertDevice") {
            let platformService = IOServiceGetMatchingService(kIOMainPortDefault, platformMatching)
            if platformService != IO_OBJECT_NULL {
                defer { IOObjectRelease(platformService) }
                if let value = readProductNameProperty(from: platformService) {
                    return value
                }
            }
        }

        return nil
    }

    private static func readProductNameProperty(from entry: io_registry_entry_t) -> String? {
        guard let unmanaged = IORegistryEntryCreateCFProperty(
            entry,
            "product-name" as CFString,
            kCFAllocatorDefault,
            0
        ) else {
            return nil
        }
        let raw = unmanaged.takeRetainedValue()
        if let string = raw as? String {
            let trimmed = string.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
            return trimmed.isEmpty ? nil : trimmed
        }
        if let data = raw as? Data {
            let trimmedBytes = data.prefix(while: { $0 != 0 })
            let string = String(decoding: trimmedBytes, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return string.isEmpty ? nil : string
        }
        return nil
    }

    /// Detects the hardware class of the current Mac using IORegistry `product-name` and `hw.model`.
    public static func current() -> DeviceClass {
        detect(
            fromModelIdentifier: currentModelIdentifier(),
            productName: currentProductName()
        )
    }
}

// MARK: - SpeakerRole

/// Acoustic channel and bass-management role assigned to a speaker node.
public enum SpeakerRole: String, Codable, CaseIterable, Sendable, Equatable {
    case full
    case left
    case right
    case leftWithMonoBass
    case sub
    case subCenter

    /// Human-readable Russian role name.
    public var displayName: String {
        switch self {
        case .full:
            return "Полный (L+R)"
        case .left:
            return "Левый канал"
        case .right:
            return "Правый канал"
        case .leftWithMonoBass:
            return "Левый + моно-бас"
        case .sub:
            return "Сабвуфер"
        case .subCenter:
            return "Сабвуфер + центр"
        }
    }

    /// Compact Russian label for badges and tight controls.
    public var shortName: String {
        switch self {
        case .full:
            return "Полный"
        case .left:
            return "Левый"
        case .right:
            return "Правый"
        case .leftWithMonoBass:
            return "L + Бас"
        case .sub:
            return "Саб"
        case .subCenter:
            return "Саб + Центр"
        }
    }
}

// MARK: - AudioCodecMode

/// Wire transport audio codec balancing Wi-Fi bandwidth efficiency against uncompressed PCM.
public enum AudioCodecMode: String, Codable, CaseIterable, Sendable, Equatable {
    case aac256
    case pcm16

    /// Human-readable label shown in codec pickers.
    public var displayName: String {
        switch self {
        case .aac256:
            return "AAC 256 (Wi-Fi)"
        case .pcm16:
            return "PCM (Lossless)"
        }
    }

    /// Compact label for status pills and narrow controls.
    public var shortName: String {
        switch self {
        case .aac256:
            return "AAC 256"
        case .pcm16:
            return "PCM"
        }
    }

    /// Nominal stream bitrate in kilobits per second.
    public var nominalBitrateKbps: Int {
        switch self {
        case .aac256:
            return 256
        case .pcm16:
            return 1536
        }
    }

    /// Compact 1-byte wire protocol codec discriminator.
    public var wireID: UInt8 {
        switch self {
        case .pcm16:
            return 0
        case .aac256:
            return 1
        }
    }

    /// Decodes a wire protocol codec discriminator byte.
    public init?(wireID: UInt8) {
        switch wireID {
        case 0:
            self = .pcm16
        case 1:
            self = .aac256
        default:
            return nil
        }
    }
}

// MARK: - LatencyMode

/// Playback buffer latency profile balancing lip-sync responsiveness against Wi-Fi resilience.
public enum LatencyMode: String, Codable, CaseIterable, Sendable, Equatable {
    case video
    case music
    case weakWiFi

    /// Target end-to-end playback buffer latency in milliseconds.
    public var targetLatencyMs: Int {
        switch self {
        case .video:
            return 100
        case .music:
            return 350
        case .weakWiFi:
            return 500
        }
    }

    /// Human-readable Russian mode label.
    public var displayName: String {
        switch self {
        case .video:
            return "Видео (100 мс)"
        case .music:
            return "Музыка (350 мс)"
        case .weakWiFi:
            return "Слабый Wi-Fi (500 мс)"
        }
    }
}

// MARK: - LayoutPreset

/// Speaker layout planning preset.
public enum LayoutPreset: String, Codable, CaseIterable, Sendable, Equatable {
    case auto
    case system21
    case stereoWithBass
    case allFull
    case manual

    /// Human-readable Russian preset label.
    public var displayName: String {
        switch self {
        case .auto:
            return "Авто"
        case .system21:
            return "Система 2.1"
        case .stereoWithBass:
            return "Стерео + Бас"
        case .allFull:
            return "Все полные"
        case .manual:
            return "Вручную"
        }
    }
}

// MARK: - SpeakerConfig

/// Per-speaker DSP, routing, trim, and timing configuration.
public struct SpeakerConfig: Codable, Equatable, Sendable {
    public var role: SpeakerRole
    public var hpfEnabled: Bool

    public var crossoverHz: Double {
        didSet { crossoverHz = Self.clampCrossover(crossoverHz) }
    }

    public var gainDb: Double {
        didSet { gainDb = Self.clampGain(gainDb) }
    }

    public var delayOffsetMs: Double {
        didSet { delayOffsetMs = Self.clampDelay(delayOffsetMs) }
    }

    public var muted: Bool

    public init(
        role: SpeakerRole = .full,
        hpfEnabled: Bool = false,
        crossoverHz: Double = AudioConstants.defaultCrossoverHz,
        gainDb: Double = 0.0,
        delayOffsetMs: Double = 0.0,
        muted: Bool = false
    ) {
        self.role = role
        self.hpfEnabled = hpfEnabled
        self.crossoverHz = Self.clampCrossover(crossoverHz)
        self.gainDb = Self.clampGain(gainDb)
        self.delayOffsetMs = Self.clampDelay(delayOffsetMs)
        self.muted = muted
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.role = try container.decode(SpeakerRole.self, forKey: .role)
        self.hpfEnabled = try container.decode(Bool.self, forKey: .hpfEnabled)
        let rawCrossover = try container.decode(Double.self, forKey: .crossoverHz)
        let rawGain = try container.decode(Double.self, forKey: .gainDb)
        let rawDelay = try container.decode(Double.self, forKey: .delayOffsetMs)
        self.crossoverHz = Self.clampCrossover(rawCrossover)
        self.gainDb = Self.clampGain(rawGain)
        self.delayOffsetMs = Self.clampDelay(rawDelay)
        self.muted = try container.decode(Bool.self, forKey: .muted)
    }

    public static func clampCrossover(_ value: Double) -> Double {
        guard value.isFinite else { return AudioConstants.defaultCrossoverHz }
        return min(max(value, AudioConstants.minCrossoverHz), AudioConstants.maxCrossoverHz)
    }

    public static func clampGain(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return min(max(value, AudioConstants.minGainDb), AudioConstants.maxGainDb)
    }

    public static func clampDelay(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return min(max(value, AudioConstants.minDelayOffsetMs), AudioConstants.maxDelayOffsetMs)
    }
}

// MARK: - PeerIdentity

/// Identity and hardware capabilities of a node participating in the audio mesh.
public struct PeerIdentity: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public var name: String
    public var deviceClass: DeviceClass
    public var modelIdentifier: String
    public var isMaster: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        deviceClass: DeviceClass,
        modelIdentifier: String,
        isMaster: Bool
    ) {
        self.id = id
        self.name = name
        self.deviceClass = deviceClass
        self.modelIdentifier = modelIdentifier
        self.isMaster = isMaster
    }
}

// MARK: - PeerNetworkDiagnostics

/// Per-peer transport queue, throughput, and active network interface diagnostics.
public struct PeerNetworkDiagnostics: Equatable, Sendable {
    public let peerId: UUID
    public let inFlightChunks: Int
    public let droppedChunks: UInt64
    public let bytesSent: UInt64
    /// Human-readable interface label: `"AWDL"`, `"Wi-Fi"`, `"Ethernet"`, `"Local"`, or `"Other"`.
    public let interfaceLabel: String
    /// Formatted remote endpoint address (e.g. `"192.168.1.42:54321"`).
    public let remoteEndpoint: String

    public init(
        peerId: UUID,
        inFlightChunks: Int = 0,
        droppedChunks: UInt64 = 0,
        bytesSent: UInt64 = 0,
        interfaceLabel: String = "Other",
        remoteEndpoint: String = ""
    ) {
        self.peerId = peerId
        self.inFlightChunks = inFlightChunks
        self.droppedChunks = droppedChunks
        self.bytesSent = bytesSent
        self.interfaceLabel = interfaceLabel
        self.remoteEndpoint = remoteEndpoint
    }
}

// MARK: - ClientTelemetry

/// Periodic runtime telemetry sent from a client speaker back to the master.
public struct ClientTelemetry: Codable, Equatable, Sendable {
    public var localMuted: Bool
    public var bufferFillMs: Double
    public var driftPpm: Double
    public var rttMs: Double
    public var jitterMs: Double
    public var clockSynced: Bool
    public var underrunCount: UInt64

    public init(
        localMuted: Bool = false,
        bufferFillMs: Double = 0.0,
        driftPpm: Double = 0.0,
        rttMs: Double = 0.0,
        jitterMs: Double = 0.0,
        clockSynced: Bool = false,
        underrunCount: UInt64 = 0
    ) {
        self.localMuted = localMuted
        self.bufferFillMs = bufferFillMs
        self.driftPpm = driftPpm
        self.rttMs = rttMs
        self.jitterMs = jitterMs
        self.clockSynced = clockSynced
        self.underrunCount = underrunCount
    }
}

// MARK: - HelloMessage

/// Handshake payload exchanged over TCP upon connection.
public struct HelloMessage: Codable, Equatable, Sendable {
    public var peer: PeerIdentity
    public var protocolVersion: UInt16
    /// UDP port opened by the master for SNTP clock synchronization (populated in master's Hello reply).
    public var udpClockPort: UInt16?

    public init(
        peer: PeerIdentity,
        protocolVersion: UInt16 = AudioConstants.protocolVersion,
        udpClockPort: UInt16? = nil
    ) {
        self.peer = peer
        self.protocolVersion = protocolVersion
        self.udpClockPort = udpClockPort
    }
}

// MARK: - CalibrationSweepCommand

/// Synchronized acoustic calibration logarithmic sine-sweep command pushed to a speaker node.
public struct CalibrationSweepCommand: Codable, Equatable, Sendable {
    public static let defaultDurationMs: Int = 350
    public static let minDurationMs: Int = 100
    public static let maxDurationMs: Int = 1000

    public static let defaultStartHz: Double = 400.0
    public static let minStartHz: Double = 100.0
    public static let maxStartHz: Double = 2000.0

    public static let defaultEndHz: Double = 4000.0
    public static let minEndHz: Double = 500.0
    public static let maxEndHz: Double = 10_000.0

    public static let defaultGainLinear: Float = 0.35
    public static let minGainLinear: Float = 0.05
    public static let maxGainLinear: Float = 0.90

    public let id: UUID
    public let startServerTimeNs: UInt64
    public let durationMs: Int
    public let startHz: Double
    public let endHz: Double
    public let gainLinear: Float

    public init(
        id: UUID = UUID(),
        startServerTimeNs: UInt64,
        durationMs: Int = CalibrationSweepCommand.defaultDurationMs,
        startHz: Double = CalibrationSweepCommand.defaultStartHz,
        endHz: Double = CalibrationSweepCommand.defaultEndHz,
        gainLinear: Float = CalibrationSweepCommand.defaultGainLinear
    ) {
        self.id = id
        self.startServerTimeNs = startServerTimeNs
        self.durationMs = Self.clampDurationMs(durationMs)
        let clampedStart = Self.clampStartHz(startHz)
        let clampedEnd = Self.clampEndHz(endHz, minAbove: clampedStart)
        self.startHz = clampedStart
        self.endHz = clampedEnd
        self.gainLinear = Self.clampGainLinear(gainLinear)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let startServerTimeNs = try container.decode(UInt64.self, forKey: .startServerTimeNs)
        let rawDuration = try container.decodeIfPresent(Int.self, forKey: .durationMs) ?? Self.defaultDurationMs
        let rawStartHz = try container.decodeIfPresent(Double.self, forKey: .startHz) ?? Self.defaultStartHz
        let rawEndHz = try container.decodeIfPresent(Double.self, forKey: .endHz) ?? Self.defaultEndHz
        let rawGain = try container.decodeIfPresent(Float.self, forKey: .gainLinear) ?? Self.defaultGainLinear
        self.init(
            id: id,
            startServerTimeNs: startServerTimeNs,
            durationMs: rawDuration,
            startHz: rawStartHz,
            endHz: rawEndHz,
            gainLinear: rawGain
        )
    }

    public static func clampDurationMs(_ value: Int) -> Int {
        min(max(value, minDurationMs), maxDurationMs)
    }

    public static func clampStartHz(_ value: Double) -> Double {
        guard value.isFinite else { return defaultStartHz }
        return min(max(value, minStartHz), maxStartHz)
    }

    public static func clampEndHz(_ value: Double, minAbove startHz: Double = minStartHz) -> Double {
        let base: Double
        if value.isFinite {
            base = min(max(value, minEndHz), maxEndHz)
        } else {
            base = defaultEndHz
        }
        let safeStart = startHz.isFinite ? min(max(startHz, minStartHz), maxStartHz) : minStartHz
        let minAllowed = min(max(minEndHz, safeStart + 100.0), maxEndHz)
        return max(base, minAllowed)
    }

    public static func clampGainLinear(_ value: Float) -> Float {
        guard value.isFinite else { return defaultGainLinear }
        return min(max(value, minGainLinear), maxGainLinear)
    }
}

// MARK: - NowPlayingInfo

/// Track metadata and album-art accent palette broadcast from Master to client speakers.
public struct NowPlayingInfo: Codable, Equatable, Sendable {
    public var title: String
    public var artist: String?
    public var album: String?
    public var sourceApp: String
    public var isPlaying: Bool
    /// Stable hash/key identifying the album artwork payload for client-side caching.
    public var artworkID: String?

    /// Primary accent color as 3 RGB bytes (`[R, G, B]`), or `nil` when unavailable.
    public var accentPrimaryRGB: [UInt8]? {
        didSet { accentPrimaryRGB = Self.sanitizeRGB(accentPrimaryRGB) }
    }

    /// Secondary accent color as 3 RGB bytes (`[R, G, B]`), or `nil` when unavailable.
    public var accentSecondaryRGB: [UInt8]? {
        didSet { accentSecondaryRGB = Self.sanitizeRGB(accentSecondaryRGB) }
    }

    public init(
        title: String,
        artist: String? = nil,
        album: String? = nil,
        sourceApp: String,
        isPlaying: Bool = true,
        artworkID: String? = nil,
        accentPrimaryRGB: [UInt8]? = nil,
        accentSecondaryRGB: [UInt8]? = nil
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.sourceApp = sourceApp
        self.isPlaying = isPlaying
        self.artworkID = artworkID
        self.accentPrimaryRGB = Self.sanitizeRGB(accentPrimaryRGB)
        self.accentSecondaryRGB = Self.sanitizeRGB(accentSecondaryRGB)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.title = try container.decode(String.self, forKey: .title)
        self.artist = try container.decodeIfPresent(String.self, forKey: .artist)
        self.album = try container.decodeIfPresent(String.self, forKey: .album)
        self.sourceApp = try container.decode(String.self, forKey: .sourceApp)
        self.isPlaying = try container.decode(Bool.self, forKey: .isPlaying)
        self.artworkID = try container.decodeIfPresent(String.self, forKey: .artworkID)
        let rawPrimary = try container.decodeIfPresent([UInt8].self, forKey: .accentPrimaryRGB)
        let rawSecondary = try container.decodeIfPresent([UInt8].self, forKey: .accentSecondaryRGB)
        self.accentPrimaryRGB = Self.sanitizeRGB(rawPrimary)
        self.accentSecondaryRGB = Self.sanitizeRGB(rawSecondary)
    }

    public static func sanitizeRGB(_ value: [UInt8]?) -> [UInt8]? {
        guard let value, value.count == 3 else { return nil }
        return value
    }
}

// MARK: - StageNodeSnapshot

/// Spatial and acoustic snapshot of a single speaker node on the 2D Sound Stage.
public struct StageNodeSnapshot: Codable, Equatable, Sendable, Identifiable {
    public static let minCalibratedDelayMs: Double = -200.0
    public static let maxCalibratedDelayMs: Double = 200.0

    public let id: UUID
    public var name: String
    public var deviceClass: DeviceClass
    public var role: SpeakerRole
    public var isMaster: Bool

    /// Normalized horizontal stage coordinate in `0.0...1.0` (0 = left, 1 = right).
    public var x: Double {
        didSet { x = Self.clampCoordinate(x) }
    }

    /// Normalized vertical stage coordinate in `0.0...1.0` (0 = front/top, 1 = back/bottom).
    public var y: Double {
        didSet { y = Self.clampCoordinate(y) }
    }

    public var isMuted: Bool
    public var isBroadcastOnly: Bool

    /// Measured acoustic calibration delay offset in milliseconds (`-200...200`), or `nil` if uncalibrated.
    public var calibratedDelayMs: Double? {
        didSet { calibratedDelayMs = Self.sanitizeCalibratedDelayMs(calibratedDelayMs) }
    }

    public init(
        id: UUID,
        name: String,
        deviceClass: DeviceClass,
        role: SpeakerRole,
        isMaster: Bool,
        x: Double,
        y: Double,
        isMuted: Bool = false,
        isBroadcastOnly: Bool = false,
        calibratedDelayMs: Double? = nil
    ) {
        self.id = id
        self.name = name
        self.deviceClass = deviceClass
        self.role = role
        self.isMaster = isMaster
        self.x = Self.clampCoordinate(x)
        self.y = Self.clampCoordinate(y)
        self.isMuted = isMuted
        self.isBroadcastOnly = isBroadcastOnly
        self.calibratedDelayMs = Self.sanitizeCalibratedDelayMs(calibratedDelayMs)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.deviceClass = try container.decode(DeviceClass.self, forKey: .deviceClass)
        self.role = try container.decode(SpeakerRole.self, forKey: .role)
        self.isMaster = try container.decode(Bool.self, forKey: .isMaster)
        let rawX = try container.decode(Double.self, forKey: .x)
        let rawY = try container.decode(Double.self, forKey: .y)
        self.x = Self.clampCoordinate(rawX)
        self.y = Self.clampCoordinate(rawY)
        self.isMuted = try container.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        self.isBroadcastOnly = try container.decodeIfPresent(Bool.self, forKey: .isBroadcastOnly) ?? false
        let rawDelay = try container.decodeIfPresent(Double.self, forKey: .calibratedDelayMs)
        self.calibratedDelayMs = Self.sanitizeCalibratedDelayMs(rawDelay)
    }

    public static func clampCoordinate(_ value: Double) -> Double {
        guard value.isFinite else { return 0.5 }
        return min(max(value, 0.0), 1.0)
    }

    public static func sanitizeCalibratedDelayMs(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return min(max(value, minCalibratedDelayMs), maxCalibratedDelayMs)
    }
}

// MARK: - StageLayoutSnapshot

/// Ordered 2D Sound Stage layout snapshot synchronized from Master to all client speakers.
public struct StageLayoutSnapshot: Codable, Equatable, Sendable {
    /// Upper bound on serialized stage nodes to guard UI layout and wire framing against oversized payloads.
    public static let maxNodeCount: Int = 64

    public var nodes: [StageNodeSnapshot] {
        didSet { nodes = Self.sanitizeNodes(nodes) }
    }
    public var calibrated: Bool

    public init(
        nodes: [StageNodeSnapshot] = [],
        calibrated: Bool = false
    ) {
        self.nodes = Self.sanitizeNodes(nodes)
        self.calibrated = calibrated
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawNodes = try container.decodeIfPresent([StageNodeSnapshot].self, forKey: .nodes) ?? []
        self.nodes = Self.sanitizeNodes(rawNodes)
        self.calibrated = try container.decodeIfPresent(Bool.self, forKey: .calibrated) ?? false
    }

    public static func sanitizeNodes(_ value: [StageNodeSnapshot]) -> [StageNodeSnapshot] {
        value.count > maxNodeCount ? Array(value.prefix(maxNodeCount)) : value
    }
}

// MARK: - LocatePingCommand

/// Synchronized speaker-locate chime command triggered from Master's 2D Sound Stage.
public struct LocatePingCommand: Codable, Equatable, Sendable {
    public let id: UUID
    public let serverTimeNs: UInt64

    public init(
        id: UUID = UUID(),
        serverTimeNs: UInt64
    ) {
        self.id = id
        self.serverTimeNs = serverTimeNs
    }
}

// MARK: - AudioLevelSnapshot

/// Real-time smoothed stereo output level and low-frequency energy snapshot (`0.0...1.0`).
public struct AudioLevelSnapshot: Equatable, Sendable {
    public let rmsLeft: Float
    public let rmsRight: Float
    public let bassEnergy: Float
    public let peak: Float

    public static let silent = AudioLevelSnapshot(rmsLeft: 0, rmsRight: 0, bassEnergy: 0, peak: 0)

    public init(
        rmsLeft: Float,
        rmsRight: Float,
        bassEnergy: Float,
        peak: Float
    ) {
        self.rmsLeft = Self.clampUnit(rmsLeft)
        self.rmsRight = Self.clampUnit(rmsRight)
        self.bassEnergy = Self.clampUnit(bassEnergy)
        self.peak = Self.clampUnit(peak)
    }

    @inline(__always)
    private static func clampUnit(_ value: Float) -> Float {
        guard value.isFinite else { return 0.0 }
        return min(max(value, 0.0), 1.0)
    }
}

// MARK: - ConfigUpdateMessage

/// Speaker DSP & master volume update pushed from master to a client speaker.
public struct ConfigUpdateMessage: Codable, Equatable, Sendable {
    /// Upper bound on raw JPEG album artwork size (512 KiB; ~683 KiB base64, safely under 1 MiB TCP frame cap).
    public static let maxArtworkJPEGBytes: Int = 512 * 1024

    public var speakerConfig: SpeakerConfig
    public var masterGainDb: Double {
        didSet { masterGainDb = SpeakerConfig.clampGain(masterGainDb) }
    }
    public var masterMuted: Bool
    public var targetLatencyMs: Int
    /// Optional server monotonic timestamp (ns) at which the client should play a calibration click.
    public var testClickServerTimeNs: UInt64?
    /// Optional synchronized macOS hardware system volume in `0.0...1.0`.
    public let systemVolume: Float?
    /// Optional synchronized macOS hardware system mute state.
    public let systemMuted: Bool?
    /// Optional volume-lock toggle propagated from Master.
    public let volumeLockEnabled: Bool?
    /// When `true`, mutes music playback while keeping the audio graph alive for calibration sweeps.
    public let calibrationBypassActive: Bool?
    /// Optional scheduled acoustic calibration sweep command for this speaker.
    public let calibrationSweep: CalibrationSweepCommand?
    /// Optional audio transport codec selection propagated from Master (backward-compatible).
    public let audioCodec: AudioCodecMode?
    /// Optional currently playing track metadata propagated from Master (v1.1.0, backward-compatible).
    public let nowPlaying: NowPlayingInfo?
    /// Optional JPEG-encoded album artwork accompanying `nowPlaying` (v1.1.0, backward-compatible).
    public let nowPlayingArtworkJPEG: Data?
    /// Optional 2D Sound Stage spatial layout snapshot propagated from Master (v1.1.0, backward-compatible).
    public let stageLayout: StageLayoutSnapshot?
    /// Optional speaker-locate chime ping command targeted at this speaker (v1.1.0, backward-compatible).
    public let locatePing: LocatePingCommand?

    public init(
        speakerConfig: SpeakerConfig,
        masterGainDb: Double = 0.0,
        masterMuted: Bool = false,
        targetLatencyMs: Int = LatencyMode.music.targetLatencyMs,
        testClickServerTimeNs: UInt64? = nil,
        systemVolume: Float? = nil,
        systemMuted: Bool? = nil,
        volumeLockEnabled: Bool? = nil,
        calibrationBypassActive: Bool? = nil,
        calibrationSweep: CalibrationSweepCommand? = nil,
        audioCodec: AudioCodecMode? = nil,
        nowPlaying: NowPlayingInfo? = nil,
        nowPlayingArtworkJPEG: Data? = nil,
        stageLayout: StageLayoutSnapshot? = nil,
        locatePing: LocatePingCommand? = nil
    ) {
        self.speakerConfig = speakerConfig
        self.masterGainDb = SpeakerConfig.clampGain(masterGainDb)
        self.masterMuted = masterMuted
        self.targetLatencyMs = targetLatencyMs
        self.testClickServerTimeNs = testClickServerTimeNs
        self.systemVolume = Self.sanitizeSystemVolume(systemVolume)
        self.systemMuted = systemMuted
        self.volumeLockEnabled = volumeLockEnabled
        self.calibrationBypassActive = calibrationBypassActive
        self.calibrationSweep = calibrationSweep
        self.audioCodec = audioCodec
        self.nowPlaying = nowPlaying
        self.nowPlayingArtworkJPEG = Self.sanitizeArtworkJPEG(nowPlayingArtworkJPEG)
        self.stageLayout = stageLayout
        self.locatePing = locatePing
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.speakerConfig = try container.decode(SpeakerConfig.self, forKey: .speakerConfig)
        let rawMasterGain = try container.decode(Double.self, forKey: .masterGainDb)
        self.masterGainDb = SpeakerConfig.clampGain(rawMasterGain)
        self.masterMuted = try container.decode(Bool.self, forKey: .masterMuted)
        self.targetLatencyMs = try container.decode(Int.self, forKey: .targetLatencyMs)
        self.testClickServerTimeNs = try container.decodeIfPresent(UInt64.self, forKey: .testClickServerTimeNs)
        let rawSystemVolume = try container.decodeIfPresent(Float.self, forKey: .systemVolume)
        self.systemVolume = Self.sanitizeSystemVolume(rawSystemVolume)
        self.systemMuted = try container.decodeIfPresent(Bool.self, forKey: .systemMuted)
        self.volumeLockEnabled = try container.decodeIfPresent(Bool.self, forKey: .volumeLockEnabled)
        self.calibrationBypassActive = try container.decodeIfPresent(Bool.self, forKey: .calibrationBypassActive)
        self.calibrationSweep = try container.decodeIfPresent(CalibrationSweepCommand.self, forKey: .calibrationSweep)
        self.audioCodec = try container.decodeIfPresent(AudioCodecMode.self, forKey: .audioCodec)
        self.nowPlaying = try container.decodeIfPresent(NowPlayingInfo.self, forKey: .nowPlaying)
        let rawArtwork = try container.decodeIfPresent(Data.self, forKey: .nowPlayingArtworkJPEG)
        self.nowPlayingArtworkJPEG = Self.sanitizeArtworkJPEG(rawArtwork)
        self.stageLayout = try container.decodeIfPresent(StageLayoutSnapshot.self, forKey: .stageLayout)
        self.locatePing = try container.decodeIfPresent(LocatePingCommand.self, forKey: .locatePing)
    }

    private static func sanitizeSystemVolume(_ value: Float?) -> Float? {
        guard let value, value.isFinite else { return nil }
        return min(max(value, 0.0), 1.0)
    }

    public static func sanitizeArtworkJPEG(_ value: Data?) -> Data? {
        guard let value, !value.isEmpty, value.count <= maxArtworkJPEGBytes else { return nil }
        return value
    }
}

// MARK: - ManualEndpointParser

/// Validation error returned when parsing a user-entered manual Master endpoint.
public enum ManualEndpointError: Error, Equatable, Sendable {
    case emptyHost
    case invalidHostFormat
    case invalidPort
}

/// Normalized host and TCP port parsed from manual client input.
public struct ManualEndpoint: Equatable, Sendable {
    public let host: String
    public let port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }
}

/// Parses manual IPv4, hostname, and IPv6 (bracketed or bare) `host` + `port` inputs.
public enum ManualEndpointParser {
    /// Returns `true` when the fields contain a non-empty host and either a non-empty port field
    /// or an embedded `:port` suffix (including bracketed IPv6 `[::1]:port`).
    public static func hasSubmittableInput(hostInput: String, portInput: String) -> Bool {
        let trimmedHost = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPort = portInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return false }
        if !trimmedPort.isEmpty {
            return true
        }
        return extractEmbeddedPort(from: trimmedHost) != nil
    }

    /// Parses user-entered `hostInput` and `portInput` into a normalized `ManualEndpoint`.
    public static func parse(
        hostInput: String,
        portInput: String
    ) -> Result<ManualEndpoint, ManualEndpointError> {
        let trimmedHost = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPort = portInput.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedHost.isEmpty else {
            return .failure(.emptyHost)
        }

        let resolvedHost: String
        let resolvedPortString: String

        if trimmedHost.hasPrefix("[") {
            guard let closeIdx = trimmedHost.firstIndex(of: "]") else {
                return .failure(.invalidHostFormat)
            }
            let innerHost = String(trimmedHost[trimmedHost.index(after: trimmedHost.startIndex)..<closeIdx])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !innerHost.isEmpty, !innerHost.contains("["), !innerHost.contains("]") else {
                return .failure(.invalidHostFormat)
            }
            let remainder = String(trimmedHost[trimmedHost.index(after: closeIdx)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if remainder.isEmpty {
                resolvedHost = innerHost
                resolvedPortString = trimmedPort
            } else if remainder.hasPrefix(":") {
                let embeddedPort = String(remainder.dropFirst())
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                resolvedHost = innerHost
                resolvedPortString = trimmedPort.isEmpty ? embeddedPort : trimmedPort
            } else {
                return .failure(.invalidHostFormat)
            }
        } else if trimmedHost.contains("[") || trimmedHost.contains("]") {
            return .failure(.invalidHostFormat)
        } else if let firstColon = trimmedHost.firstIndex(of: ":"),
                  let lastColon = trimmedHost.lastIndex(of: ":"),
                  firstColon == lastColon {
            let hostPart = String(trimmedHost[..<firstColon])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let portPart = String(trimmedHost[trimmedHost.index(after: firstColon)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hostPart.isEmpty else {
                return .failure(.emptyHost)
            }
            resolvedHost = hostPart
            resolvedPortString = trimmedPort.isEmpty ? portPart : trimmedPort
        } else {
            resolvedHost = trimmedHost
            resolvedPortString = trimmedPort
        }

        guard !resolvedHost.isEmpty else {
            return .failure(.emptyHost)
        }
        guard let port = UInt16(resolvedPortString), port > 0 else {
            return .failure(.invalidPort)
        }

        return .success(ManualEndpoint(host: resolvedHost, port: port))
    }

    private static func extractEmbeddedPort(from trimmedHost: String) -> (host: String, port: String)? {
        if trimmedHost.hasPrefix("[") {
            guard let closeIdx = trimmedHost.firstIndex(of: "]") else { return nil }
            let innerHost = String(trimmedHost[trimmedHost.index(after: trimmedHost.startIndex)..<closeIdx])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let remainder = String(trimmedHost[trimmedHost.index(after: closeIdx)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !innerHost.isEmpty, remainder.hasPrefix(":") else { return nil }
            let portStr = String(remainder.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !portStr.isEmpty else { return nil }
            return (innerHost, portStr)
        }
        guard let firstColon = trimmedHost.firstIndex(of: ":"),
              let lastColon = trimmedHost.lastIndex(of: ":"),
              firstColon == lastColon else {
            return nil
        }
        let hostPart = String(trimmedHost[..<firstColon]).trimmingCharacters(in: .whitespacesAndNewlines)
        let portPart = String(trimmedHost[trimmedHost.index(after: firstColon)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hostPart.isEmpty, !portPart.isEmpty else { return nil }
        return (hostPart, portPart)
    }
}
