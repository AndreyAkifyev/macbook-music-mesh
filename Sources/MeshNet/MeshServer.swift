import Darwin
import Foundation
import MeshCore
import Network

// MARK: - MeshServerError

/// Errors thrown by `MeshServer` during startup or message transmission.
public enum MeshServerError: Error, LocalizedError, Sendable {
    case alreadyRunning
    case invalidPort(UInt16)
    case listenerFailed(String)
    case startupTimedOut
    case notRunning
    case protocolViolation(String)

    public var errorDescription: String? {
        switch self {
        case .alreadyRunning:
            return "MeshServer is already running."
        case .invalidPort(let port):
            return "Invalid network port: \(port)."
        case .listenerFailed(let message):
            return "Network listener failed: \(message)."
        case .startupTimedOut:
            return "Timed out waiting for network listeners to become ready."
        case .notRunning:
            return "MeshServer is not running."
        case .protocolViolation(let reason):
            return "Client protocol violation: \(reason)."
        }
    }
}

// MARK: - MeshServerState

/// Lifecycle state of `MeshServer`.
public enum MeshServerState: Equatable, Sendable {
    case stopped
    case starting
    case running(tcpPort: UInt16, udpPort: UInt16)
    case failed(String)
}

// MARK: - ConnectedPeer

/// Metadata and latest runtime telemetry for a connected client speaker.
public struct ConnectedPeer: Equatable, Sendable, Identifiable {
    public var id: UUID { peer.id }
    public let peer: PeerIdentity
    public var telemetry: ClientTelemetry?
    public let connectedAt: Date

    public init(
        peer: PeerIdentity,
        telemetry: ClientTelemetry? = nil,
        connectedAt: Date = Date()
    ) {
        self.peer = peer
        self.telemetry = telemetry
        self.connectedAt = connectedAt
    }
}

// MARK: - MeshServer

/// Master-side networking server handling:
/// - TCP audio streaming & control messages via `NWListener` (with optional Bonjour + AWDL peer-to-peer).
/// - Ultra-low-latency UDP SNTP clock echo via a dedicated high-priority `NWListener`.
/// - Per-client isolated serial send queues with bounded in-flight audio frames so a slow
///   Wi-Fi speaker never stalls playback on other speakers.
///
/// Threading & Callbacks:
/// - All public methods and callback properties are thread-safe.
/// - `onPeerConnected`, `onPeerDisconnected`, `onTelemetryReceived`, `onServerStateChanged`,
///   and `onError` are always dispatched serially on an internal `.userInitiated` callback queue
///   (never on real-time audio or UDP clock queues). Consumers updating UI should hop to `@MainActor`.
public final class MeshServer: @unchecked Sendable {

    // MARK: Constants

    /// Maximum number of in-flight TCP audio chunks allowed per client before dropping new audio
    /// chunks for that slow client only (control frames are never dropped).
    /// 10 chunks ≈ 400 ms tolerance at 40–42.7 ms batching.
    public static let defaultMaxPendingAudioChunks: Int = 10

    /// Interval between server-to-client keepalive heartbeats.
    public static let heartbeatIntervalSeconds: Double = 2.0

    /// Idle timeout after which a silent TCP peer is considered disconnected.
    public static let clientIdleTimeoutNs: UInt64 = 12_000_000_000 // 12 s

    /// Maximum time a newly accepted TCP socket has to complete the `HelloMessage` handshake.
    public static let handshakeTimeoutSeconds: Double = 5.0

    /// Idle timeout for cleaning up inactive UDP clock sync flows.
    private static let udpIdleTimeoutNs: UInt64 = 30_000_000_000 // 30 s
    private static let maxTrackedUDPConnections: Int = 128

    // MARK: Callback Storage

    private struct Callbacks {
        var onPeerConnected: ((ConnectedPeer) -> Void)?
        var onPeerDisconnected: ((PeerIdentity) -> Void)?
        var onTelemetryReceived: ((UUID, ClientTelemetry) -> Void)?
        var onServerStateChanged: ((MeshServerState) -> Void)?
        var onError: ((Error) -> Void)?
    }

    private let callbacksLock = UnfairLock()
    private var callbacks = Callbacks()

    /// Invoked on the internal serial callback queue when a client completes the handshake.
    public var onPeerConnected: ((ConnectedPeer) -> Void)? {
        get { callbacksLock.withLock { callbacks.onPeerConnected } }
        set { callbacksLock.withLock { callbacks.onPeerConnected = newValue } }
    }

    /// Invoked on the internal serial callback queue when an authenticated client disconnects.
    public var onPeerDisconnected: ((PeerIdentity) -> Void)? {
        get { callbacksLock.withLock { callbacks.onPeerDisconnected } }
        set { callbacksLock.withLock { callbacks.onPeerDisconnected = newValue } }
    }

    /// Invoked on the internal serial callback queue when a client reports `ClientTelemetry`.
    public var onTelemetryReceived: ((UUID, ClientTelemetry) -> Void)? {
        get { callbacksLock.withLock { callbacks.onTelemetryReceived } }
        set { callbacksLock.withLock { callbacks.onTelemetryReceived = newValue } }
    }

    /// Invoked on the internal serial callback queue whenever server lifecycle state changes.
    public var onServerStateChanged: ((MeshServerState) -> Void)? {
        get { callbacksLock.withLock { callbacks.onServerStateChanged } }
        set { callbacksLock.withLock { callbacks.onServerStateChanged = newValue } }
    }

    /// Invoked on the internal serial callback queue on non-fatal or listener errors.
    public var onError: ((Error) -> Void)? {
        get { callbacksLock.withLock { callbacks.onError } }
        set { callbacksLock.withLock { callbacks.onError = newValue } }
    }

    // MARK: Queues

    private let listenerQueue = DispatchQueue(label: "com.meshaudio.server.listener", qos: .userInteractive)
    private let udpClockQueue = DispatchQueue(label: "com.meshaudio.udpclock", qos: .userInteractive)
    private let callbackQueue = DispatchQueue(label: "com.meshaudio.server.callbacks", qos: .userInitiated)

    // MARK: Synchronized Server State

    private let stateLock = UnfairLock()
    private var serverState: MeshServerState = .stopped
    private var serverGeneration: UInt64 = 0
    private var masterIdentity: PeerIdentity?
    private var tcpListener: NWListener?
    private var udpListener: NWListener?
    private var _actualTCPPort: UInt16?
    private var _actualUDPPort: UInt16?
    private var heartbeatTimer: DispatchSourceTimer?
    private var startupCanceller: (() -> Void)?

    /// Pending (unauthenticated) sessions keyed by internal session ID.
    private var pendingSessions: [UUID: ClientConnectionSession] = [:]
    /// Authenticated sessions keyed by client `PeerIdentity.id`.
    private var authenticatedSessions: [UUID: ClientConnectionSession] = [:]
    /// Connected peer snapshots keyed by client `PeerIdentity.id`.
    private var connectedPeerMap: [UUID: ConnectedPeer] = [:]

    /// UDP clock connections protected by `udpFlowsLock` so both `udpClockQueue` and `stop()`/`deinit`
    /// can safely manage and synchronously cancel all active UDP flows.
    private final class UDPPeerFlow: @unchecked Sendable {
        let id: UUID
        let connection: NWConnection
        var lastActivityNs: UInt64
        var isClosed: Bool = false

        init(id: UUID, connection: NWConnection, nowNs: UInt64) {
            self.id = id
            self.connection = connection
            self.lastActivityNs = nowNs
        }
    }
    private let udpFlowsLock = UnfairLock()
    private var activeUDPGeneration: UInt64 = 0
    private var udpFlows: [UUID: UDPPeerFlow] = [:]

    public let maxPendingAudioChunks: Int

    // MARK: Public State Accessors

    /// Current lifecycle state of the server.
    public var state: MeshServerState {
        stateLock.withLock { serverState }
    }

    /// Bound TCP port once the server is running.
    public var actualTCPPort: UInt16? {
        stateLock.withLock { _actualTCPPort }
    }

    /// Bound UDP clock sync port once the server is running.
    public var actualUDPPort: UInt16? {
        stateLock.withLock { _actualUDPPort }
    }

    // MARK: Lifecycle

    public init(maxPendingAudioChunks: Int = MeshServer.defaultMaxPendingAudioChunks) {
        self.maxPendingAudioChunks = max(1, maxPendingAudioChunks)
    }

    deinit {
        stop(emitCallbacks: false)
    }

    /// Starts both the UDP clock-sync listener and TCP audio/control listener, awaiting `.ready`.
    ///
    /// - Parameters:
    ///   - masterIdentity: Master node identity sent to clients during TCP handshake.
    ///   - tcpPort: TCP listening port (`0` selects an OS-assigned ephemeral port).
    ///   - udpPort: UDP clock sync listening port (`0` selects an OS-assigned ephemeral port).
    ///   - advertiseBonjour: Advertises `_meshaudio._tcp` via Bonjour/AWDL when `true`.
    /// - Returns: The actual bound `(tcpPort, udpPort)` pair.
    @discardableResult
    public func start(
        masterIdentity: PeerIdentity,
        tcpPort: UInt16 = 0,
        udpPort: UInt16 = 0,
        advertiseBonjour: Bool = true
    ) async throws -> (tcpPort: UInt16, udpPort: UInt16) {
        let generation: UInt64 = try stateLock.withLock {
            switch serverState {
            case .starting, .running:
                throw MeshServerError.alreadyRunning
            case .stopped, .failed:
                serverGeneration &+= 1
                serverState = .starting
                self.masterIdentity = masterIdentity
                _actualTCPPort = nil
                _actualUDPPort = nil
                enqueueStateLocked(.starting)
                return serverGeneration
            }
        }

        var createdUDPListener: NWListener?
        var createdTCPListener: NWListener?

        do {
            // 1. Start UDP clock listener first so we know its bound port for the Bonjour TXT record.
            let udpParams = NWParameters.udp
            udpParams.includePeerToPeer = true
            udpParams.allowLocalEndpointReuse = true
            udpParams.serviceClass = .interactiveVoice

            let newUDPListener: NWListener
            if udpPort == 0 {
                newUDPListener = try NWListener(using: udpParams)
            } else {
                guard let nwPort = NWEndpoint.Port(rawValue: udpPort) else {
                    throw MeshServerError.invalidPort(udpPort)
                }
                newUDPListener = try NWListener(using: udpParams, on: nwPort)
            }
            createdUDPListener = newUDPListener

            let udpRegistered = stateLock.withLock { () -> Bool in
                guard serverGeneration == generation else { return false }
                self.udpListener = newUDPListener
                return true
            }
            guard udpRegistered else {
                throw MeshServerError.notRunning
            }

            udpFlowsLock.withLock {
                activeUDPGeneration = generation
            }

            newUDPListener.newConnectionHandler = { [weak self] connection in
                self?.handleIncomingUDPConnection(connection, generation: generation)
            }

            let boundUDPPort = try await startAndAwaitReady(
                listener: newUDPListener,
                queue: udpClockQueue,
                generation: generation,
                label: "UDP"
            )

            // Commit bound UDP port immediately so fast incoming TCP clients never see `_actualUDPPort == nil`.
            let udpPortCommitted = stateLock.withLock { () -> Bool in
                guard serverGeneration == generation else { return false }
                self._actualUDPPort = boundUDPPort
                return true
            }
            guard udpPortCommitted else {
                throw MeshServerError.notRunning
            }

            // 2. Start TCP audio/control listener with optional Bonjour advertisement.
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            tcpOptions.enableKeepalive = true
            tcpOptions.keepaliveIdle = 5
            tcpOptions.keepaliveInterval = 2
            tcpOptions.keepaliveCount = 3

            let tcpParams = NWParameters(tls: nil, tcp: tcpOptions)
            tcpParams.includePeerToPeer = true
            tcpParams.allowLocalEndpointReuse = true
            tcpParams.serviceClass = .interactiveVideo

            let newTCPListener: NWListener
            if tcpPort == 0 {
                newTCPListener = try NWListener(using: tcpParams)
            } else {
                guard let nwPort = NWEndpoint.Port(rawValue: tcpPort) else {
                    throw MeshServerError.invalidPort(tcpPort)
                }
                newTCPListener = try NWListener(using: tcpParams, on: nwPort)
            }
            createdTCPListener = newTCPListener

            let tcpRegistered = stateLock.withLock { () -> Bool in
                guard serverGeneration == generation else { return false }
                self.tcpListener = newTCPListener
                return true
            }
            guard tcpRegistered else {
                throw MeshServerError.notRunning
            }

            if advertiseBonjour {
                var txtRecord = NWTXTRecord()
                txtRecord["udpPort"] = String(boundUDPPort)
                txtRecord["masterId"] = masterIdentity.id.uuidString
                txtRecord["proto"] = String(AudioConstants.protocolVersion)
                newTCPListener.service = NWListener.Service(
                    name: masterIdentity.name,
                    type: AudioConstants.bonjourServiceType,
                    domain: nil,
                    txtRecord: txtRecord
                )
            }

            newTCPListener.newConnectionHandler = { [weak self] connection in
                self?.handleIncomingTCPConnection(connection, generation: generation)
            }

            let boundTCPPort = try await startAndAwaitReady(
                listener: newTCPListener,
                queue: listenerQueue,
                generation: generation,
                label: "TCP"
            )

            // Commit running state (unless stop() was invoked while starting).
            let committed = stateLock.withLock { () -> Bool in
                guard serverGeneration == generation else { return false }
                self.udpListener = newUDPListener
                self.tcpListener = newTCPListener
                self._actualUDPPort = boundUDPPort
                self._actualTCPPort = boundTCPPort
                self.serverState = .running(tcpPort: boundTCPPort, udpPort: boundUDPPort)
                enqueueStateLocked(.running(tcpPort: boundTCPPort, udpPort: boundUDPPort))
                return true
            }

            guard committed else {
                throw MeshServerError.notRunning
            }

            installPostReadyHandlers(
                tcpListener: newTCPListener,
                udpListener: newUDPListener,
                generation: generation
            )
            startHeartbeatTimer(generation: generation)

            let localIPs = Self.localIPAddresses()
            let ipsDescription = localIPs.isEmpty ? "none" : localIPs.joined(separator: ", ")
            MeshLogger.shared.info(
                category: .network,
                "MeshServer started: tcp=\(boundTCPPort), udp=\(boundUDPPort), bonjour=\(advertiseBonjour), ips=[\(ipsDescription)]"
            )

            return (tcpPort: boundTCPPort, udpPort: boundUDPPort)
        } catch {
            MeshLogger.shared.error(
                category: .network,
                "MeshServer start failed: \(error.localizedDescription)"
            )
            createdTCPListener?.stateUpdateHandler = nil
            createdTCPListener?.newConnectionHandler = nil
            createdTCPListener?.cancel()
            createdUDPListener?.stateUpdateHandler = nil
            createdUDPListener?.newConnectionHandler = nil
            createdUDPListener?.cancel()

            let sessionsToClose: [ClientConnectionSession] = stateLock.withLock {
                guard serverGeneration == generation else { return [] }
                serverGeneration &+= 1
                startupCanceller = nil
                tcpListener = nil
                udpListener = nil
                heartbeatTimer = nil
                _actualTCPPort = nil
                _actualUDPPort = nil
                self.masterIdentity = nil
                serverState = .failed(error.localizedDescription)

                var allSessions = Array(pendingSessions.values)
                allSessions.append(contentsOf: authenticatedSessions.values)
                pendingSessions.removeAll()
                authenticatedSessions.removeAll()
                connectedPeerMap.removeAll()

                enqueueStateLocked(.failed(error.localizedDescription))
                enqueueErrorLocked(error)
                return allSessions
            }

            for session in sessionsToClose {
                session.closeSilently()
            }

            let staleUDPFlows = udpFlowsLock.withLock { () -> [UDPPeerFlow] in
                guard activeUDPGeneration == generation else { return [] }
                activeUDPGeneration = 0
                let list = Array(udpFlows.values)
                udpFlows.removeAll()
                for flow in list {
                    flow.isClosed = true
                }
                return list
            }
            for flow in staleUDPFlows {
                flow.connection.stateUpdateHandler = nil
                flow.connection.cancel()
            }

            throw error
        }
    }

    /// Stops all listeners, cancels active TCP & UDP client connections, and releases timers.
    public func stop() {
        stop(emitCallbacks: true)
    }

    private func stop(emitCallbacks: Bool) {
        let (wasActive, oldTCP, oldUDP, oldTimer, oldStartupCanceller, sessionsToClose) = stateLock.withLock {
            () -> (
                Bool,
                NWListener?,
                NWListener?,
                DispatchSourceTimer?,
                (() -> Void)?,
                [ClientConnectionSession]
            ) in
            let alreadyStopped: Bool
            if case .stopped = serverState {
                alreadyStopped = true
            } else {
                alreadyStopped = false
            }

            serverGeneration &+= 1
            let tcp = tcpListener
            let udp = udpListener
            let timer = heartbeatTimer
            let canceller = startupCanceller
            tcpListener = nil
            udpListener = nil
            heartbeatTimer = nil
            startupCanceller = nil
            _actualTCPPort = nil
            _actualUDPPort = nil
            masterIdentity = nil
            serverState = .stopped

            var allSessions = Array(pendingSessions.values)
            allSessions.append(contentsOf: authenticatedSessions.values)
            let peers = connectedPeerMap.values.map(\.peer)

            pendingSessions.removeAll()
            authenticatedSessions.removeAll()
            connectedPeerMap.removeAll()

            if emitCallbacks {
                for peer in peers {
                    enqueuePeerDisconnectedLocked(peer)
                }
                if !alreadyStopped {
                    enqueueStateLocked(.stopped)
                }
            }

            return (!alreadyStopped, tcp, udp, timer, canceller, allSessions)
        }

        if wasActive {
            MeshLogger.shared.info(category: .network, "MeshServer stopped")
        }

        oldStartupCanceller?()
        oldTimer?.cancel()
        oldTCP?.stateUpdateHandler = nil
        oldTCP?.newConnectionHandler = nil
        oldTCP?.cancel()

        oldUDP?.stateUpdateHandler = nil
        oldUDP?.newConnectionHandler = nil
        oldUDP?.cancel()

        for session in sessionsToClose {
            session.closeSilently()
        }

        let activeUDPFlows = udpFlowsLock.withLock { () -> [UDPPeerFlow] in
            activeUDPGeneration = 0
            let list = Array(udpFlows.values)
            udpFlows.removeAll()
            for flow in list {
                flow.isClosed = true
            }
            return list
        }
        for flow in activeUDPFlows {
            flow.connection.stateUpdateHandler = nil
            flow.connection.cancel()
        }
    }

    // MARK: Broadcasting & Sending

    /// Encodes `chunk` once into a wire TCP frame and enqueues that immutable `Data`
    /// onto every authenticated client's isolated send queue.
    public func broadcastAudio(_ chunk: AudioChunkPacket) {
        let frameData: Data
        do {
            frameData = try WireCodec.encodeAudioChunk(chunk)
        } catch {
            emitError(error)
            return
        }

        let sessions = stateLock.withLock { Array(authenticatedSessions.values) }
        guard !sessions.isEmpty else { return }

        for session in sessions {
            session.enqueueAudioFrame(frameData)
        }
    }

    /// Encodes a compressed/batched `EncodedAudioChunkPacket` once into an immutable TCP wire frame
    /// and enqueues it onto every authenticated client's isolated send queue.
    public func broadcastEncodedAudio(_ packet: EncodedAudioChunkPacket) {
        let frameData: Data
        do {
            frameData = try WireCodec.encodeEncodedAudioChunk(packet)
        } catch {
            emitError(error)
            return
        }

        let sessions = stateLock.withLock { Array(authenticatedSessions.values) }
        guard !sessions.isEmpty else { return }

        for session in sessions {
            session.enqueueAudioFrame(frameData)
        }
    }

    /// Sends a speaker configuration update to a specific authenticated client peer.
    public func sendConfig(_ config: ConfigUpdateMessage, to peerId: UUID) {
        let session = stateLock.withLock { authenticatedSessions[peerId] }
        guard let session else { return }

        do {
            let frameData = try WireCodec.encodeConfigUpdate(config)
            session.sendControlFrame(frameData)
        } catch {
            emitError(error)
        }
    }

    /// Sends per-peer speaker configuration updates to each matching authenticated client.
    public func broadcastConfigs(_ configs: [UUID: ConfigUpdateMessage]) {
        guard !configs.isEmpty else { return }
        let targets: [(ClientConnectionSession, ConfigUpdateMessage)] = stateLock.withLock {
            configs.compactMap { peerId, config in
                guard let session = authenticatedSessions[peerId] else { return nil }
                return (session, config)
            }
        }
        for (session, config) in targets {
            do {
                let frameData = try WireCodec.encodeConfigUpdate(config)
                session.sendControlFrame(frameData)
            } catch {
                emitError(error)
            }
        }
    }

    /// Returns a snapshot of all currently authenticated client identities.
    public func connectedPeers() -> [PeerIdentity] {
        stateLock.withLock {
            connectedPeerMap.values
                .sorted { $0.connectedAt < $1.connectedAt }
                .map(\.peer)
        }
    }

    /// Returns full `ConnectedPeer` snapshots (identity + latest telemetry + join time).
    public func connectedPeerSnapshots() -> [ConnectedPeer] {
        stateLock.withLock {
            connectedPeerMap.values.sorted { $0.connectedAt < $1.connectedAt }
        }
    }

    /// Returns the number of audio chunks dropped due to slow-client backpressure for `peerId`.
    public func droppedAudioChunkCount(for peerId: UUID) -> UInt64 {
        let session = stateLock.withLock { authenticatedSessions[peerId] }
        return session?.droppedAudioChunkCount ?? 0
    }

    /// Returns per-peer transport diagnostics (in-flight chunks, drops, bytes sent, interface, endpoint)
    /// for all currently authenticated clients.
    public func peerNetworkDiagnostics() -> [UUID: PeerNetworkDiagnostics] {
        let entries = stateLock.withLock { Array(authenticatedSessions) }
        var result: [UUID: PeerNetworkDiagnostics] = [:]
        result.reserveCapacity(entries.count)
        for (peerId, session) in entries {
            result[peerId] = session.diagnosticsSnapshot(peerId: peerId)
        }
        return result
    }

    /// Returns transport diagnostics for a single authenticated client peer, or `nil` if not connected.
    public func networkDiagnostics(for peerId: UUID) -> PeerNetworkDiagnostics? {
        let session = stateLock.withLock { authenticatedSessions[peerId] }
        return session?.diagnosticsSnapshot(peerId: peerId)
    }

    /// Returns non-loopback, non-link-local IPv4 addresses on this Mac (preferring `en*` interfaces)
    /// for manual fallback connection display in the Master UI.
    public static func localIPAddresses() -> [String] {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let firstAddr = ifaddrPointer else {
            return []
        }
        defer { freeifaddrs(ifaddrPointer) }

        var preferred: [String] = []
        var others: [String] = []
        var seen = Set<String>()

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }

            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            guard isUp && isRunning && !isLoopback else { continue }

            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }

            let ip = String(cString: hostBuffer)
            guard !ip.isEmpty,
                  !ip.hasPrefix("127."),
                  !ip.hasPrefix("169.254."),
                  !seen.contains(ip) else {
                continue
            }
            seen.insert(ip)

            let ifName = current.pointee.ifa_name.map { String(cString: $0) } ?? ""
            if ifName == "en0" {
                preferred.insert(ip, at: 0)
            } else if ifName.hasPrefix("en") {
                preferred.append(ip)
            } else {
                others.append(ip)
            }
        }

        return preferred + others
    }

    /// Instance convenience forwarding to `MeshServer.localIPAddresses()`.
    public func localIPAddresses() -> [String] {
        Self.localIPAddresses()
    }

    // MARK: Listener Startup Helpers

    private func startAndAwaitReady(
        listener: NWListener,
        queue: DispatchQueue,
        generation: UInt64,
        label: String,
        timeoutSeconds: Double = 5.0
    ) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            let resumedFlag = LockedValue(false)

            let finish: @Sendable (Result<UInt16, Error>) -> Void = { [weak self] result in
                let shouldResume = resumedFlag.withLock { hasResumed -> Bool in
                    guard !hasResumed else { return false }
                    hasResumed = true
                    return true
                }
                guard shouldResume else { return }
                self?.stateLock.withLock {
                    if self?.serverGeneration == generation {
                        self?.startupCanceller = nil
                    }
                }
                continuation.resume(with: result)
            }

            let timeoutItem = DispatchWorkItem {
                listener.stateUpdateHandler = nil
                listener.cancel()
                finish(.failure(MeshServerError.startupTimedOut))
            }

            let canceller: @Sendable () -> Void = {
                timeoutItem.cancel()
                listener.stateUpdateHandler = nil
                listener.newConnectionHandler = nil
                listener.cancel()
                finish(.failure(MeshServerError.notRunning))
            }

            let canStart = stateLock.withLock { () -> Bool in
                guard serverGeneration == generation else { return false }
                startupCanceller = canceller
                return true
            }

            guard canStart else {
                listener.stateUpdateHandler = nil
                listener.newConnectionHandler = nil
                listener.cancel()
                finish(.failure(MeshServerError.notRunning))
                return
            }

            queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutItem)

            listener.stateUpdateHandler = { [weak self] newState in
                guard let self else {
                    timeoutItem.cancel()
                    finish(.failure(MeshServerError.notRunning))
                    return
                }
                let isCurrent = self.stateLock.withLock { self.serverGeneration == generation }
                guard isCurrent else {
                    timeoutItem.cancel()
                    finish(.failure(MeshServerError.notRunning))
                    return
                }

                switch newState {
                case .ready:
                    timeoutItem.cancel()
                    if let port = listener.port?.rawValue, port > 0 {
                        finish(.success(port))
                    } else {
                        finish(.failure(MeshServerError.listenerFailed("\(label) listener became ready without a bound port.")))
                    }
                case .failed(let nwError):
                    timeoutItem.cancel()
                    finish(.failure(MeshServerError.listenerFailed("\(label): \(nwError.localizedDescription)")))
                case .cancelled:
                    timeoutItem.cancel()
                    finish(.failure(MeshServerError.listenerFailed("\(label) listener was cancelled during startup.")))
                case .setup, .waiting:
                    break
                @unknown default:
                    break
                }
            }

            listener.start(queue: queue)
        }
    }

    private func installPostReadyHandlers(
        tcpListener: NWListener,
        udpListener: NWListener,
        generation: UInt64
    ) {
        tcpListener.stateUpdateHandler = { [weak self] newState in
            guard let self else { return }
            if case .failed(let nwError) = newState {
                let err = MeshServerError.listenerFailed("TCP listener failed: \(nwError.localizedDescription)")
                MeshLogger.shared.error(category: .network, err.localizedDescription)
                self.handleFatalListenerFailure(err, generation: generation)
            }
        }

        udpListener.stateUpdateHandler = { [weak self] newState in
            guard let self else { return }
            if case .failed(let nwError) = newState {
                let err = MeshServerError.listenerFailed("UDP listener failed: \(nwError.localizedDescription)")
                MeshLogger.shared.error(category: .network, err.localizedDescription)
                self.stateLock.withLock {
                    guard self.serverGeneration == generation else { return }
                    self.enqueueErrorLocked(err)
                }
            }
        }
    }

    private func handleFatalListenerFailure(_ error: Error, generation: UInt64) {
        let resources = stateLock.withLock {
            () -> (NWListener?, NWListener?, DispatchSourceTimer?, [ClientConnectionSession])? in
            guard serverGeneration == generation else { return nil }
            serverGeneration &+= 1
            let tcp = tcpListener
            let udp = udpListener
            let timer = heartbeatTimer
            tcpListener = nil
            udpListener = nil
            heartbeatTimer = nil
            startupCanceller = nil
            _actualTCPPort = nil
            _actualUDPPort = nil
            masterIdentity = nil
            serverState = .failed(error.localizedDescription)

            var allSessions = Array(pendingSessions.values)
            allSessions.append(contentsOf: authenticatedSessions.values)
            let peers = connectedPeerMap.values.map(\.peer)

            pendingSessions.removeAll()
            authenticatedSessions.removeAll()
            connectedPeerMap.removeAll()

            for peer in peers {
                enqueuePeerDisconnectedLocked(peer)
            }
            enqueueStateLocked(.failed(error.localizedDescription))
            enqueueErrorLocked(error)

            return (tcp, udp, timer, allSessions)
        }

        guard let (oldTCP, oldUDP, oldTimer, sessionsToClose) = resources else { return }

        oldTimer?.cancel()
        oldTCP?.stateUpdateHandler = nil
        oldTCP?.newConnectionHandler = nil
        oldTCP?.cancel()

        oldUDP?.stateUpdateHandler = nil
        oldUDP?.newConnectionHandler = nil
        oldUDP?.cancel()

        for session in sessionsToClose {
            session.closeSilently()
        }

        let activeUDPFlows = udpFlowsLock.withLock { () -> [UDPPeerFlow] in
            if activeUDPGeneration == generation {
                activeUDPGeneration = 0
            }
            let list = Array(udpFlows.values)
            udpFlows.removeAll()
            for flow in list {
                flow.isClosed = true
            }
            return list
        }
        for flow in activeUDPFlows {
            flow.connection.stateUpdateHandler = nil
            flow.connection.cancel()
        }
    }

    // MARK: Heartbeat & Idle Maintenance

    private func startHeartbeatTimer(generation: UInt64) {
        let timer = DispatchSource.makeTimerSource(queue: listenerQueue)
        timer.schedule(
            deadline: .now() + Self.heartbeatIntervalSeconds,
            repeating: Self.heartbeatIntervalSeconds,
            leeway: .milliseconds(200)
        )
        timer.setEventHandler { [weak self] in
            self?.performMaintenanceTick(generation: generation)
        }
        let installed = stateLock.withLock { () -> Bool in
            guard serverGeneration == generation else { return false }
            heartbeatTimer?.cancel()
            heartbeatTimer = timer
            return true
        }
        if installed {
            timer.resume()
        } else {
            timer.cancel()
        }
    }

    private func performMaintenanceTick(generation: UInt64) {
        let (isCurrent, sessions) = stateLock.withLock { () -> (Bool, [ClientConnectionSession]) in
            guard serverGeneration == generation else { return (false, []) }
            return (true, Array(authenticatedSessions.values))
        }
        guard isCurrent else { return }

        let heartbeatFrame = WireCodec.encodeHeartbeat()
        let nowNs = MonotonicClock.nowNs()

        for session in sessions {
            session.sendHeartbeatAndCheckIdle(
                heartbeatFrame: heartbeatFrame,
                nowNs: nowNs,
                idleTimeoutNs: Self.clientIdleTimeoutNs
            )
        }

        // Clean up idle UDP clock flows.
        let staleUDPFlows = udpFlowsLock.withLock { () -> [UDPPeerFlow] in
            let now = MonotonicClock.nowNs()
            var removed: [UDPPeerFlow] = []
            for (id, flow) in udpFlows {
                if now >= flow.lastActivityNs && (now - flow.lastActivityNs) > Self.udpIdleTimeoutNs {
                    flow.isClosed = true
                    removed.append(flow)
                    udpFlows.removeValue(forKey: id)
                }
            }
            return removed
        }
        for flow in staleUDPFlows {
            flow.connection.stateUpdateHandler = nil
            flow.connection.cancel()
        }
    }

    // MARK: UDP Clock Echo Handling

    private func handleIncomingUDPConnection(_ connection: NWConnection, generation: UInt64) {
        // Already running on `udpClockQueue` because udpListener runs on `udpClockQueue`.
        let flow = UDPPeerFlow(id: UUID(), connection: connection, nowNs: MonotonicClock.nowNs())
        let (accepted, evictedFlow) = udpFlowsLock.withLock { () -> (Bool, UDPPeerFlow?) in
            guard activeUDPGeneration == generation else {
                flow.isClosed = true
                return (false, nil)
            }
            var evicted: UDPPeerFlow?
            if udpFlows.count >= Self.maxTrackedUDPConnections {
                if let oldest = udpFlows.values.min(by: { $0.lastActivityNs < $1.lastActivityNs }) {
                    oldest.isClosed = true
                    udpFlows.removeValue(forKey: oldest.id)
                    evicted = oldest
                }
            }
            udpFlows[flow.id] = flow
            return (true, evicted)
        }

        guard accepted else {
            connection.cancel()
            return
        }

        if let evictedFlow {
            evictedFlow.connection.stateUpdateHandler = nil
            evictedFlow.connection.cancel()
        }

        connection.stateUpdateHandler = { [weak self, weak flow] newState in
            guard let self, let flow else { return }
            switch newState {
            case .failed, .cancelled:
                self.closeUDPFlow(flow)
            default:
                break
            }
        }

        connection.start(queue: udpClockQueue)
        receiveNextUDPDatagram(on: flow, generation: generation)
    }

    private func receiveNextUDPDatagram(on flow: UDPPeerFlow, generation: UInt64) {
        let shouldContinue = udpFlowsLock.withLock { !flow.isClosed && activeUDPGeneration == generation }
        guard shouldContinue else { return }
        flow.connection.receiveMessage { [weak self, weak flow] content, _, _, error in
            // Stamp t2 IMMEDIATELY upon packet arrival before any other work.
            let t2 = MonotonicClock.nowNs()
            guard let self, let flow else { return }

            let active = self.udpFlowsLock.withLock { () -> Bool in
                guard !flow.isClosed, self.activeUDPGeneration == generation else { return false }
                if content != nil {
                    flow.lastActivityNs = t2
                }
                return true
            }
            guard active else {
                self.closeUDPFlow(flow)
                return
            }

            if let data = content, let request = UDPClockPacket.decode(data) {
                let t3 = MonotonicClock.nowNs()
                let reply = UDPClockPacket(
                    seq: request.seq,
                    t1ClientSendNs: request.t1ClientSendNs,
                    t2ServerRecvNs: t2,
                    t3ServerSendNs: t3
                )
                flow.connection.send(content: reply.encode(), completion: .idempotent)
            }

            if error != nil {
                self.closeUDPFlow(flow)
                return
            }

            self.receiveNextUDPDatagram(on: flow, generation: generation)
        }
    }

    private func closeUDPFlow(_ flow: UDPPeerFlow) {
        let shouldCancel = udpFlowsLock.withLock { () -> Bool in
            guard !flow.isClosed else { return false }
            flow.isClosed = true
            udpFlows.removeValue(forKey: flow.id)
            return true
        }
        guard shouldCancel else { return }
        flow.connection.stateUpdateHandler = nil
        flow.connection.cancel()
    }

    // MARK: TCP Client Session Management

    private func handleIncomingTCPConnection(_ connection: NWConnection, generation: UInt64) {
        let context: (master: PeerIdentity, udpPort: UInt16)? = stateLock.withLock {
            guard serverGeneration == generation,
                  let master = masterIdentity,
                  let udpPort = _actualUDPPort else {
                return nil
            }
            return (master, udpPort)
        }

        guard let context else {
            connection.cancel()
            return
        }

        let session = ClientConnectionSession(
            connection: connection,
            masterIdentity: context.master,
            udpClockPort: context.udpPort,
            maxPendingAudioChunks: maxPendingAudioChunks,
            handshakeTimeoutSeconds: Self.handshakeTimeoutSeconds,
            onAuthenticated: { [weak self] session, peer in
                self?.handleSessionAuthenticated(session, peer: peer, generation: generation)
            },
            onTelemetry: { [weak self] session, peerId, telemetry in
                self?.handleSessionTelemetry(session, peerId: peerId, telemetry: telemetry, generation: generation)
            },
            onClosed: { [weak self] session, peer, error in
                self?.handleSessionClosed(session, peer: peer, error: error, generation: generation)
            }
        )

        let stored = stateLock.withLock { () -> Bool in
            guard serverGeneration == generation else { return false }
            pendingSessions[session.sessionId] = session
            return true
        }

        if stored {
            session.start()
        } else {
            session.closeSilently()
        }
    }

    private func handleSessionAuthenticated(
        _ session: ClientConnectionSession,
        peer: PeerIdentity,
        generation: UInt64
    ) {
        let (accepted, replacedSession) = stateLock.withLock { () -> (Bool, ClientConnectionSession?) in
            guard serverGeneration == generation,
                  pendingSessions.removeValue(forKey: session.sessionId) != nil else {
                return (false, nil)
            }

            let replaced = authenticatedSessions[peer.id]
            let replacedPeer = connectedPeerMap[peer.id]?.peer

            let connected = ConnectedPeer(peer: peer, telemetry: nil, connectedAt: Date())
            authenticatedSessions[peer.id] = session
            connectedPeerMap[peer.id] = connected

            // Enqueue callbacks atomically under `stateLock` so `callbackQueue` strictly preserves
            // state-transition order (a replaced session can never emit disconnect AFTER connect).
            if let replaced, replaced !== session, let replacedPeer {
                enqueuePeerDisconnectedLocked(replacedPeer)
            }
            enqueuePeerConnectedLocked(connected)
            return (true, replaced !== session ? replaced : nil)
        }

        guard accepted else {
            session.closeSilently()
            return
        }

        let diag = session.diagnosticsSnapshot(peerId: peer.id)
        MeshLogger.shared.info(
            category: .network,
            "Peer connected: \(peer.name) (\(peer.deviceClass.displayName)) via \(diag.interfaceLabel) [\(diag.remoteEndpoint)]"
        )

        replacedSession?.closeSilently()
    }

    private func handleSessionTelemetry(
        _ session: ClientConnectionSession,
        peerId: UUID,
        telemetry: ClientTelemetry,
        generation: UInt64
    ) {
        stateLock.withLock {
            guard serverGeneration == generation,
                  authenticatedSessions[peerId] === session,
                  var peer = connectedPeerMap[peerId] else {
                return
            }
            peer.telemetry = telemetry
            connectedPeerMap[peerId] = peer
            enqueueTelemetryReceivedLocked(peerId, telemetry)
        }
    }

    private func handleSessionClosed(
        _ session: ClientConnectionSession,
        peer: PeerIdentity?,
        error: Error?,
        generation: UInt64
    ) {
        let outcome: (wasPending: Bool, disconnectedPeer: PeerIdentity?)? = stateLock.withLock {
            guard serverGeneration == generation else { return nil }
            let wasPending = pendingSessions.removeValue(forKey: session.sessionId) != nil

            let disconnectedPeer: PeerIdentity?
            if let peer, authenticatedSessions[peer.id] === session {
                authenticatedSessions.removeValue(forKey: peer.id)
                disconnectedPeer = connectedPeerMap.removeValue(forKey: peer.id)?.peer ?? peer
            } else {
                disconnectedPeer = nil
            }

            if let error, (wasPending || disconnectedPeer != nil) {
                enqueueErrorLocked(error)
            }
            if let disconnectedPeer {
                enqueuePeerDisconnectedLocked(disconnectedPeer)
            }
            return (wasPending, disconnectedPeer)
        }

        guard let outcome else { return }

        if let disconnectedPeer = outcome.disconnectedPeer {
            let drops = session.droppedAudioChunkCount
            if let error {
                MeshLogger.shared.warning(
                    category: .network,
                    "Peer disconnected: \(disconnectedPeer.name) (reason=\(error.localizedDescription), dropped=\(drops))"
                )
            } else {
                MeshLogger.shared.info(
                    category: .network,
                    "Peer disconnected: \(disconnectedPeer.name) (clean close, dropped=\(drops))"
                )
            }
        } else if outcome.wasPending, let error {
            MeshLogger.shared.warning(
                category: .network,
                "Pending client rejected/closed [\(session.currentRemoteEndpoint)]: \(error.localizedDescription)"
            )
        }
    }

    // MARK: Callback Dispatch

    /// Must be called while holding `stateLock` (strict lock order: `stateLock -> callbacksLock`).
    /// Only enqueues onto serial `callbackQueue`; never invokes user callbacks inline.
    private func enqueuePeerConnectedLocked(_ peer: ConnectedPeer) {
        guard let handler = callbacksLock.withLock({ callbacks.onPeerConnected }) else { return }
        callbackQueue.async { handler(peer) }
    }

    private func enqueuePeerDisconnectedLocked(_ peer: PeerIdentity) {
        guard let handler = callbacksLock.withLock({ callbacks.onPeerDisconnected }) else { return }
        callbackQueue.async { handler(peer) }
    }

    private func enqueueTelemetryReceivedLocked(_ peerId: UUID, _ telemetry: ClientTelemetry) {
        guard let handler = callbacksLock.withLock({ callbacks.onTelemetryReceived }) else { return }
        callbackQueue.async { handler(peerId, telemetry) }
    }

    private func enqueueStateLocked(_ newState: MeshServerState) {
        guard let handler = callbacksLock.withLock({ callbacks.onServerStateChanged }) else { return }
        callbackQueue.async { handler(newState) }
    }

    private func enqueueErrorLocked(_ error: Error) {
        guard let handler = callbacksLock.withLock({ callbacks.onError }) else { return }
        callbackQueue.async { handler(error) }
    }

    private func emitError(_ error: Error) {
        guard let handler = onError else { return }
        callbackQueue.async { handler(error) }
    }
}

// MARK: - ClientConnectionSession

/// Per-client TCP session with its own isolated serial dispatch queue and bounded in-flight
/// audio queue so slow Wi-Fi clients never block broadcasts to healthy clients.
private final class ClientConnectionSession: @unchecked Sendable {
    let sessionId = UUID()

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let masterIdentity: PeerIdentity
    private let udpClockPort: UInt16
    private let maxPendingAudioChunks: Int
    private let handshakeTimeoutSeconds: Double

    private let onAuthenticated: (ClientConnectionSession, PeerIdentity) -> Void
    private let onTelemetry: (ClientConnectionSession, UUID, ClientTelemetry) -> Void
    private let onClosed: (ClientConnectionSession, PeerIdentity?, Error?) -> Void

    private struct DiagnosticsState {
        var inFlightChunks: Int = 0
        var droppedChunks: UInt64 = 0
        var bytesSent: UInt64 = 0
        var interfaceLabel: String = "Other"
        var remoteEndpoint: String = ""
    }

    // All mutable state below is accessed strictly on `queue` (except `diagnosticsBox`).
    private var parser = TCPFrameParser()
    private var authenticatedPeer: PeerIdentity?
    private var inFlightAudioChunks: Int = 0
    private let diagnosticsBox: LockedValue<DiagnosticsState>
    private var lastReceivedNs: UInt64 = MonotonicClock.nowNs()
    private var handshakeTimeoutItem: DispatchWorkItem?
    private var hasStartedReceive: Bool = false
    private var isClosed: Bool = false

    var droppedAudioChunkCount: UInt64 {
        diagnosticsBox.withLock { $0.droppedChunks }
    }

    var currentRemoteEndpoint: String {
        diagnosticsBox.withLock { $0.remoteEndpoint }
    }

    func diagnosticsSnapshot(peerId: UUID) -> PeerNetworkDiagnostics {
        diagnosticsBox.withLock { state in
            PeerNetworkDiagnostics(
                peerId: peerId,
                inFlightChunks: state.inFlightChunks,
                droppedChunks: state.droppedChunks,
                bytesSent: state.bytesSent,
                interfaceLabel: state.interfaceLabel,
                remoteEndpoint: state.remoteEndpoint
            )
        }
    }

    init(
        connection: NWConnection,
        masterIdentity: PeerIdentity,
        udpClockPort: UInt16,
        maxPendingAudioChunks: Int,
        handshakeTimeoutSeconds: Double,
        onAuthenticated: @escaping (ClientConnectionSession, PeerIdentity) -> Void,
        onTelemetry: @escaping (ClientConnectionSession, UUID, ClientTelemetry) -> Void,
        onClosed: @escaping (ClientConnectionSession, PeerIdentity?, Error?) -> Void
    ) {
        self.connection = connection
        self.queue = DispatchQueue(
            label: "com.meshaudio.server.client.\(sessionId.uuidString.prefix(8))",
            qos: .userInteractive
        )
        self.masterIdentity = masterIdentity
        self.udpClockPort = udpClockPort
        self.maxPendingAudioChunks = maxPendingAudioChunks
        self.handshakeTimeoutSeconds = handshakeTimeoutSeconds
        self.onAuthenticated = onAuthenticated
        self.onTelemetry = onTelemetry
        self.onClosed = onClosed
        self.diagnosticsBox = LockedValue(
            DiagnosticsState(
                interfaceLabel: NetworkPathInfo.interfaceLabel(
                    from: connection.currentPath,
                    fallbackEndpoint: connection.endpoint
                ),
                remoteEndpoint: NetworkPathInfo.formatEndpoint(
                    connection.currentPath?.remoteEndpoint ?? connection.endpoint
                )
            )
        )
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }

            let timeout = DispatchWorkItem { [weak self] in
                guard let self, !self.isClosed, self.authenticatedPeer == nil else { return }
                let endpoint = self.currentRemoteEndpoint
                MeshLogger.shared.warning(
                    category: .network,
                    "Client handshake timed out [\(endpoint)]"
                )
                self.close(with: MeshServerError.protocolViolation("Client handshake timed out."))
            }
            self.handshakeTimeoutItem = timeout
            self.queue.asyncAfter(deadline: .now() + self.handshakeTimeoutSeconds, execute: timeout)

            self.connection.pathUpdateHandler = { [weak self] newPath in
                guard let self, !self.isClosed else { return }
                self.updatePathDiagnostics(from: newPath)
            }

            self.connection.stateUpdateHandler = { [weak self] state in
                guard let self, !self.isClosed else { return }
                switch state {
                case .ready:
                    self.updatePathDiagnostics(from: self.connection.currentPath)
                    guard !self.hasStartedReceive else { return }
                    self.hasStartedReceive = true
                    self.receiveNextChunk()
                case .failed(let nwError):
                    self.close(with: nwError)
                case .cancelled:
                    self.close(with: nil)
                default:
                    break
                }
            }

            self.connection.start(queue: self.queue)
        }
    }

    /// Enqueues a pre-encoded audio chunk frame. Drops only for this client if its TCP send
    /// pipeline already has `>= maxPendingAudioChunks` audio frames in flight.
    func enqueueAudioFrame(_ frameData: Data) {
        queue.async { [weak self] in
            guard let self, !self.isClosed, let peer = self.authenticatedPeer else { return }
            if self.inFlightAudioChunks >= self.maxPendingAudioChunks {
                let (totalDrops, iface) = self.diagnosticsBox.withLock { state -> (UInt64, String) in
                    state.droppedChunks &+= 1
                    return (state.droppedChunks, state.interfaceLabel)
                }
                MeshLogger.shared.logRateLimited(
                    key: "server.drop.\(peer.id.uuidString)",
                    minIntervalSeconds: 5.0,
                    level: .warning,
                    category: .network,
                    "Backpressure drop for \(peer.name) via \(iface): dropped=\(totalDrops), inFlight=\(self.inFlightAudioChunks)/\(self.maxPendingAudioChunks)"
                )
                return
            }

            self.inFlightAudioChunks += 1
            let currentInFlight = self.inFlightAudioChunks
            let byteCount = UInt64(frameData.count)
            self.diagnosticsBox.withLock { state in
                state.inFlightChunks = currentInFlight
            }

            self.connection.send(
                content: frameData,
                completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    self.inFlightAudioChunks = max(0, self.inFlightAudioChunks - 1)
                    let updatedInFlight = self.inFlightAudioChunks
                    self.diagnosticsBox.withLock { state in
                        state.inFlightChunks = updatedInFlight
                        if error == nil {
                            state.bytesSent &+= byteCount
                        }
                    }
                    if let error, !self.isClosed {
                        self.close(with: error)
                    }
                }
            )
        }
    }

    /// Sends a control frame (`Hello`, `ConfigUpdate`, `Heartbeat`) that is never dropped.
    func sendControlFrame(_ frameData: Data) {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            self.sendControlFrameLocked(frameData)
        }
    }

    func sendHeartbeatAndCheckIdle(heartbeatFrame: Data, nowNs: UInt64, idleTimeoutNs: UInt64) {
        queue.async { [weak self] in
            guard let self, !self.isClosed, self.authenticatedPeer != nil else { return }
            if nowNs >= self.lastReceivedNs && (nowNs - self.lastReceivedNs) > idleTimeoutNs {
                if let peer = self.authenticatedPeer {
                    MeshLogger.shared.warning(
                        category: .network,
                        "Closing idle client session: \(peer.name)"
                    )
                }
                self.close(with: nil)
                return
            }
            self.sendControlFrameLocked(heartbeatFrame)
        }
    }

    deinit {
        handshakeTimeoutItem?.cancel()
        connection.stateUpdateHandler = nil
        connection.pathUpdateHandler = nil
        connection.cancel()
    }

    /// Closes this session without invoking `onClosed` (used when server stops or replaces session).
    /// Captures `self` strongly for this one-shot teardown block so cancellation is guaranteed to run
    /// even if the server immediately drops its reference to this session.
    func closeSilently() {
        queue.async {
            guard !self.isClosed else { return }
            self.isClosed = true
            self.handshakeTimeoutItem?.cancel()
            self.handshakeTimeoutItem = nil
            self.connection.stateUpdateHandler = nil
            self.connection.pathUpdateHandler = nil
            self.connection.forceCancel()
        }
    }

    // MARK: Private Queue-Confined Helpers

    private func updatePathDiagnostics(from path: NWPath?) {
        let iface = NetworkPathInfo.interfaceLabel(from: path, fallbackEndpoint: connection.endpoint)
        let remote = NetworkPathInfo.formatEndpoint(path?.remoteEndpoint ?? connection.endpoint)
        diagnosticsBox.withLock { state in
            state.interfaceLabel = iface
            if !remote.isEmpty {
                state.remoteEndpoint = remote
            }
        }
    }

    private func sendControlFrameLocked(_ frameData: Data) {
        let byteCount = UInt64(frameData.count)
        connection.send(
            content: frameData,
            completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if let error {
                    if !self.isClosed {
                        self.close(with: error)
                    }
                } else {
                    self.diagnosticsBox.withLock { state in
                        state.bytesSent &+= byteCount
                    }
                }
            }
        )
    }

    private func receiveNextChunk() {
        guard !isClosed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }

            if let data, !data.isEmpty {
                self.lastReceivedNs = MonotonicClock.nowNs()
                self.processIncomingBytes(data)
            }

            if self.isClosed { return }

            if let error {
                self.close(with: error)
                return
            }

            if isComplete {
                self.close(with: nil)
                return
            }

            self.receiveNextChunk()
        }
    }

    private func processIncomingBytes(_ data: Data) {
        let frames: [WireFrame]
        do {
            frames = try parser.append(data)
        } catch {
            close(with: error)
            return
        }

        for frame in frames {
            guard !isClosed else { return }
            let message: WireMessage
            do {
                message = try WireCodec.decodeFrame(frame)
            } catch {
                close(with: error)
                return
            }

            handleMessage(message)
        }
    }

    private func handleMessage(_ message: WireMessage) {
        if authenticatedPeer == nil {
            guard case .hello(let hello) = message else {
                close(with: MeshServerError.protocolViolation("Expected HelloMessage as first TCP frame."))
                return
            }

            guard hello.protocolVersion == AudioConstants.protocolVersion else {
                close(
                    with: MeshServerError.protocolViolation(
                        "Unsupported protocol version \(hello.protocolVersion); expected \(AudioConstants.protocolVersion)."
                    )
                )
                return
            }

            handshakeTimeoutItem?.cancel()
            handshakeTimeoutItem = nil
            authenticatedPeer = hello.peer
            updatePathDiagnostics(from: connection.currentPath)

            // Send master Hello reply including the UDP clock sync port.
            let reply = HelloMessage(
                peer: masterIdentity,
                protocolVersion: AudioConstants.protocolVersion,
                udpClockPort: udpClockPort
            )
            do {
                let encoded = try WireCodec.encodeHello(reply)
                sendControlFrameLocked(encoded)
            } catch {
                close(with: error)
                return
            }

            onAuthenticated(self, hello.peer)
            return
        }

        switch message {
        case .clientStatus(let telemetry):
            if let peer = authenticatedPeer {
                onTelemetry(self, peer.id, telemetry)
            }
        case .heartbeat:
            // `lastReceivedNs` already refreshed on receive.
            break
        case .hello:
            // Ignore duplicate hello after handshake.
            break
        case .audioChunk, .encodedAudioChunk, .configUpdate:
            // Clients do not push audio/config to master; ignore safely.
            break
        }
    }

    private func close(with error: Error?) {
        guard !isClosed else { return }
        isClosed = true
        handshakeTimeoutItem?.cancel()
        handshakeTimeoutItem = nil
        connection.stateUpdateHandler = nil
        connection.pathUpdateHandler = nil
        connection.cancel()
        onClosed(self, authenticatedPeer, error)
    }
}
