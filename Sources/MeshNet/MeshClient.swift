import Foundation
import MeshCore
import Network

// MARK: - MeshClientError

/// Errors emitted by `MeshClient`.
public enum MeshClientError: Error, LocalizedError, Sendable {
    case invalidPort(UInt16)
    case handshakeTimedOut
    case protocolVersionMismatch(expected: UInt16, actual: UInt16)
    case unexpectedHandshakeFrame
    case connectionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPort(let port):
            return "Invalid port: \(port)."
        case .handshakeTimedOut:
            return "Timed out waiting for Master handshake."
        case .protocolVersionMismatch(let expected, let actual):
            return "Protocol version mismatch: server uses v\(actual), expected v\(expected)."
        case .unexpectedHandshakeFrame:
            return "Received unexpected frame before Master Hello."
        case .connectionFailed(let message):
            return "Connection failed: \(message)."
        }
    }
}

// MARK: - MeshClientState

/// Connection lifecycle state of `MeshClient`.
public enum MeshClientState: Equatable, Sendable {
    case disconnected
    case connecting(String)
    case connected(PeerIdentity)
    case reconnecting(attempt: Int, reason: String)
}

// MARK: - MeshClient

/// Client-side networking engine handling:
/// - TCP audio stream & control channel to a Master (`MeshTarget`: Bonjour/AWDL or manual `host:port`).
/// - Continuous UDP SNTP-style clock sync feeding `ClockSynchronizer` (200 ms fast lock -> 500 ms steady state).
/// - Periodic `ClientTelemetry` reporting back to Master every 1.0 s.
/// - Automatic exponential-backoff reconnect (`0.5s`, `1.0s`, `2.0s` cap) on unexpected drops.
///
/// Threading & Callbacks:
/// - `onAudioChunk` and `onEncodedAudioChunk` are invoked directly on the high-priority
///   `.userInteractive` TCP network queue so audio packets can be decoded / enqueued immediately
///   into `JitterRingBuffer` without bouncing through `@MainActor`.
/// - `onStateChanged`, `onConfigUpdate`, `onClockUpdate`, `onWillReconnect`, and `onError` are
///   dispatched serially on an internal `.userInitiated` callback queue.
/// - `clockSynchronizer` is thread-safe and can be queried directly from CoreAudio render callbacks.
public final class MeshClient: @unchecked Sendable {

    // MARK: Timing Constants

    /// Fast-lock UDP clock probe interval until `fastLockTargetSamples` are collected.
    public static let udpFastLockIntervalSeconds: Double = 0.2
    /// Steady-state UDP clock probe interval once locked.
    public static let udpSteadyIntervalSeconds: Double = 0.5
    /// Number of samples collected at fast-lock cadence before slowing to steady-state cadence.
    public static let fastLockTargetSamples: Int = 6
    /// Periodic client telemetry reporting interval (1 Hz).
    public static let telemetryIntervalSeconds: Double = 1.0
    /// Initial telemetry send delay after handshake completes.
    private static let initialTelemetryDelaySeconds: Double = 0.1
    /// TCP connection + handshake timeout per attempt.
    public static let handshakeTimeoutSeconds: Double = 5.0
    /// Tighter TCP connection + handshake timeout when attempting direct AWDL before auto-falling back to Wi-Fi.
    public static let awdlHandshakeTimeoutSeconds: Double = 4.0
    /// Fast fallback delay when a direct AWDL attempt fails before handshake completion.
    internal static let awdlFallbackDelaySeconds: Double = 0.25
    /// Exponential backoff ceiling for automatic reconnects.
    public static let maxReconnectBackoffSeconds: Double = 2.0
    /// Maximum number of outstanding UDP sync sequence numbers tracked at once.
    private static let maxPendingUDPProbes: Int = 32
    /// Delay before recreating a failed UDP clock socket while TCP stays connected.
    private static let udpRetryDelaySeconds: Double = 1.0

    // MARK: Public Synchronizer

    /// Lock-free / micro-locked clock synchronizer shared with the audio playback engine.
    public let clockSynchronizer: ClockSynchronizer

    /// Local client identity sent to the Master during handshake.
    public let localIdentity: PeerIdentity

    // MARK: Callback Storage

    private struct Callbacks {
        var onStateChanged: ((MeshClientState) -> Void)?
        var onAudioChunk: ((AudioChunkPacket) -> Void)?
        var onEncodedAudioChunk: ((EncodedAudioChunkPacket) -> Void)?
        var onConfigUpdate: ((ConfigUpdateMessage) -> Void)?
        var onClockUpdate: ((ClockSnapshot) -> Void)?
        var onWillReconnect: ((Int, String) -> Void)?
        var onError: ((Error) -> Void)?
        var telemetryProvider: (() -> ClientTelemetry)?
    }

    private let callbacksLock = UnfairLock()
    private var callbacks = Callbacks()

    /// Invoked on the serial callback queue whenever `state` changes.
    public var onStateChanged: ((MeshClientState) -> Void)? {
        get { callbacksLock.withLock { callbacks.onStateChanged } }
        set { callbacksLock.withLock { callbacks.onStateChanged = newValue } }
    }

    /// Invoked directly on the `.userInteractive` TCP network queue for zero-hop jitter buffer insertion.
    public var onAudioChunk: ((AudioChunkPacket) -> Void)? {
        get { callbacksLock.withLock { callbacks.onAudioChunk } }
        set { callbacksLock.withLock { callbacks.onAudioChunk = newValue } }
    }

    /// Invoked directly on the `.userInteractive` TCP network queue when a compressed/batched
    /// `EncodedAudioChunkPacket` (e.g. AAC-LC 256 kbps) arrives from the Master.
    public var onEncodedAudioChunk: ((EncodedAudioChunkPacket) -> Void)? {
        get { callbacksLock.withLock { callbacks.onEncodedAudioChunk } }
        set { callbacksLock.withLock { callbacks.onEncodedAudioChunk = newValue } }
    }

    /// Invoked on the serial callback queue when Master pushes a `ConfigUpdateMessage`.
    public var onConfigUpdate: ((ConfigUpdateMessage) -> Void)? {
        get { callbacksLock.withLock { callbacks.onConfigUpdate } }
        set { callbacksLock.withLock { callbacks.onConfigUpdate = newValue } }
    }

    /// Invoked on the serial callback queue after each valid UDP clock sync sample.
    public var onClockUpdate: ((ClockSnapshot) -> Void)? {
        get { callbacksLock.withLock { callbacks.onClockUpdate } }
        set { callbacksLock.withLock { callbacks.onClockUpdate = newValue } }
    }

    /// Invoked on the serial callback queue right before scheduling a reconnect attempt
    /// so the audio coordinator can reset `JitterRingBuffer` for a smooth fade-in.
    public var onWillReconnect: ((Int, String) -> Void)? {
        get { callbacksLock.withLock { callbacks.onWillReconnect } }
        set { callbacksLock.withLock { callbacks.onWillReconnect = newValue } }
    }

    /// Invoked on the serial callback queue on connection or protocol errors.
    public var onError: ((Error) -> Void)? {
        get { callbacksLock.withLock { callbacks.onError } }
        set { callbacksLock.withLock { callbacks.onError = newValue } }
    }

    /// Supplies current `ClientTelemetry` every 1.0 s (invoked on the network queue; must be thread-safe).
    public var telemetryProvider: (() -> ClientTelemetry)? {
        get { callbacksLock.withLock { callbacks.telemetryProvider } }
        set { callbacksLock.withLock { callbacks.telemetryProvider = newValue } }
    }

    // MARK: Queues & Locks

    private let networkQueue = DispatchQueue(label: "com.meshaudio.client.network", qos: .userInteractive)
    private let udpClockQueue = DispatchQueue(label: "com.meshaudio.client.udpclock", qos: .userInteractive)
    private let callbackQueue = DispatchQueue(label: "com.meshaudio.client.callbacks", qos: .userInitiated)

    private let stateLock = UnfairLock()
    private var _state: MeshClientState = .disconnected
    private var _autoReconnect: Bool = true
    private var _preferAWDL: Bool = true
    private var _interfaceLabel: String = "Other"
    private var activeTCPGeneration: UInt64 = 0

    /// Current connection state.
    public var state: MeshClientState {
        stateLock.withLock { _state }
    }

    /// Returns the human-readable interface label for the active TCP connection
    /// (`"AWDL"`, `"Wi-Fi"`, `"Ethernet"`, `"Local"`, or `"Other"`).
    public func currentInterfaceLabel() -> String {
        stateLock.withLock { _interfaceLabel }
    }

    /// Whether unexpected disconnects automatically trigger exponential-backoff reconnection.
    public var autoReconnect: Bool {
        get { stateLock.withLock { _autoReconnect } }
        set { stateLock.withLock { _autoReconnect = newValue } }
    }

    /// Whether Bonjour connections should attempt direct Apple AWDL (`awdl0`) first when available,
    /// automatically falling back to Auto (AWDL + Wi-Fi) if AWDL fails.
    public var preferAWDL: Bool {
        get { stateLock.withLock { _preferAWDL } }
        set { stateLock.withLock { _preferAWDL = newValue } }
    }

    // MARK: Network-Queue Confined TCP State

    private var tcpConnection: NWConnection?
    private var parser = TCPFrameParser()
    private var currentTarget: MeshTarget?
    private var preferredInterface: NWInterface?
    private var usePreferredInterfaceOnAttempt: Bool = false
    private var currentAttemptUsedPreferredInterface: Bool = false
    private var connectedMaster: PeerIdentity?
    private var userDisconnected: Bool = true
    private var reconnectAttempt: Int = 0
    private var hasStartedTCPExchange: Bool = false
    private var pendingUDPClockPort: UInt16?
    private var udpClockSyncStarted: Bool = false
    private var handshakeTimeoutItem: DispatchWorkItem?
    private var reconnectWorkItem: DispatchWorkItem?
    private var telemetryTimer: DispatchSourceTimer?

    // MARK: UDP-Queue Confined Clock Sync State

    private let udpGenLock = UnfairLock()
    private var activeUDPGeneration: UInt64 = 0
    private var udpConnection: NWConnection?
    private var udpProbeWorkItem: DispatchWorkItem?
    private var udpRetryWorkItem: DispatchWorkItem?
    private var hasStartedUDPLoop: Bool = false
    private var hasLoggedInitialClockLock: Bool = false
    private var lastLoggedOffsetNs: Int64? = nil
    private var nextUDPSeq: UInt32 = 1
    private var pendingUDPProbes: [UInt32: UInt64] = [:]
    private var pendingUDPSeqOrder: [UInt32] = []

    // MARK: Initialization

    public init(
        localIdentity: PeerIdentity,
        clockSynchronizer: ClockSynchronizer = ClockSynchronizer()
    ) {
        self.localIdentity = localIdentity
        self.clockSynchronizer = clockSynchronizer
    }

    deinit {
        handshakeTimeoutItem?.cancel()
        reconnectWorkItem?.cancel()
        telemetryTimer?.cancel()
        tcpConnection?.stateUpdateHandler = nil
        tcpConnection?.pathUpdateHandler = nil
        tcpConnection?.cancel()
        udpProbeWorkItem?.cancel()
        udpRetryWorkItem?.cancel()
        udpConnection?.stateUpdateHandler = nil
        udpConnection?.cancel()
    }

    // MARK: Public Connection API

    /// Connects to a Master specified by a `MeshTarget` (Bonjour or manual `host:port`).
    /// When `preferredInterface` is provided (e.g. `awdl0` from `DiscoveredMaster`) and `preferAWDL`
    /// is enabled, `MeshClient` attempts a direct AWDL connection first and automatically falls back
    /// to Auto (AWDL + Wi-Fi) if the direct AWDL attempt fails.
    public func connect(to target: MeshTarget, preferredInterface: NWInterface? = nil) {
        let generation = advanceTCPGeneration(resetInterfaceLabel: true)
        networkQueue.async { [weak self] in
            guard let self, self.isCurrentTCPGeneration(generation) else { return }
            self.userDisconnected = false
            self.reconnectAttempt = 0
            self.currentTarget = target
            self.preferredInterface = preferredInterface
            self.usePreferredInterfaceOnAttempt = (preferredInterface != nil && self.preferAWDL)
            self.currentAttemptUsedPreferredInterface = false
            self.openTCPConnectionLocked(to: target, isReconnect: false, generation: generation)
        }
    }

    /// Convenience wrapper to connect to a `DiscoveredMaster`.
    public func connect(to master: DiscoveredMaster) {
        connect(to: master.target, preferredInterface: preferAWDL ? master.awdlInterface : nil)
    }

    /// Convenience wrapper to connect directly to a `host:port`.
    public func connect(host: String, port: UInt16) {
        connect(to: .hostPort(host: host, port: port))
    }

    /// Explicitly disconnects from the Master, cancels all timers/sockets, and disables auto-reconnect
    /// until `connect(...)` is called again.
    public func disconnect() {
        // Advance TCP generation and reset interface label synchronously so any queued TCP
        // receive completion on `networkQueue` immediately drops without delivering stale
        // `onAudioChunk` / `onEncodedAudioChunk` callbacks after `disconnect()` returns.
        let disconnectGeneration = advanceTCPGeneration(resetInterfaceLabel: true)
        networkQueue.async {
            guard self.isCurrentTCPGeneration(disconnectGeneration) else { return }
            let hadSession = self.tcpConnection != nil || self.connectedMaster != nil || self.currentTarget != nil
            self.userDisconnected = true
            self.reconnectAttempt = 0
            self.currentTarget = nil
            self.preferredInterface = nil
            self.usePreferredInterfaceOnAttempt = false
            self.currentAttemptUsedPreferredInterface = false
            self.tearDownCurrentSessionLocked(resetClock: true)
            self.transitionState(.disconnected)
            if hadSession {
                MeshLogger.shared.info(category: .network, "MeshClient disconnected")
            }
        }
    }

    /// Immediately transmits a `ClientTelemetry` snapshot if currently connected.
    public func sendTelemetryNow(_ telemetry: ClientTelemetry) {
        networkQueue.async { [weak self] in
            guard let self, self.connectedMaster != nil, let connection = self.tcpConnection else {
                return
            }
            let generation = self.currentTCPGeneration()
            self.sendTelemetryFrameLocked(telemetry, over: connection, generation: generation)
        }
    }

    // MARK: TCP Session Lifecycle (networkQueue)

    private func currentTCPGeneration() -> UInt64 {
        stateLock.withLock { activeTCPGeneration }
    }

    private func isCurrentTCPGeneration(_ generation: UInt64) -> Bool {
        stateLock.withLock { activeTCPGeneration == generation }
    }

    @discardableResult
    private func advanceTCPGeneration(resetInterfaceLabel: Bool = false) -> UInt64 {
        stateLock.withLock {
            activeTCPGeneration &+= 1
            if resetInterfaceLabel {
                _interfaceLabel = "Other"
            }
            return activeTCPGeneration
        }
    }

    private func advanceTCPGenerationIfMatching(
        _ expected: UInt64,
        resetInterfaceLabel: Bool = false
    ) -> UInt64? {
        stateLock.withLock {
            guard activeTCPGeneration == expected else { return nil }
            activeTCPGeneration &+= 1
            if resetInterfaceLabel {
                _interfaceLabel = "Other"
            }
            return activeTCPGeneration
        }
    }

    private func openTCPConnectionLocked(to target: MeshTarget, isReconnect: Bool, generation: UInt64) {
        guard isCurrentTCPGeneration(generation) else { return }

        tearDownCurrentSessionLocked(resetClock: true)

        let endpoint: NWEndpoint
        do {
            endpoint = try target.makeNWEndpoint()
        } catch {
            MeshLogger.shared.error(
                category: .network,
                "MeshClient invalid target \(target.displayName): \(error.localizedDescription)"
            )
            currentTarget = nil
            preferredInterface = nil
            usePreferredInterfaceOnAttempt = false
            currentAttemptUsedPreferredInterface = false
            emitError(error)
            transitionState(.disconnected)
            return
        }

        let shouldPinAWDL = Self.shouldPinPreferredInterface(
            target: target,
            preferAWDL: preferAWDL,
            usePreferredInterfaceOnAttempt: usePreferredInterfaceOnAttempt,
            hasPreferredInterface: preferredInterface != nil
        )
        let awdlToPin: NWInterface? = shouldPinAWDL ? preferredInterface : nil
        currentAttemptUsedPreferredInterface = shouldPinAWDL

        MeshLogger.shared.info(
            category: .network,
            "MeshClient connecting to \(target.displayName)\(isReconnect ? " (reconnect #\(reconnectAttempt))" : "")"
        )

        if !isReconnect {
            transitionState(.connecting(target.displayName))
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 5
        tcpOptions.keepaliveInterval = 2
        tcpOptions.keepaliveCount = 3

        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.includePeerToPeer = true
        params.serviceClass = .interactiveVideo
        if let awdl = awdlToPin {
            params.requiredInterface = awdl
            MeshLogger.shared.info(
                category: .network,
                "Attempting direct AWDL connection via \(awdl.name) to \(target.displayName)"
            )
        }

        let connection = NWConnection(to: endpoint, using: params)
        tcpConnection = connection
        parser.reset()
        connectedMaster = nil
        hasStartedTCPExchange = false
        pendingUDPClockPort = nil
        udpClockSyncStarted = false

        // Enforce connection + handshake deadline so hung endpoints trigger reconnect cleanly.
        let timeoutItem = DispatchWorkItem { [weak self] in
            guard let self, self.isCurrentTCPGeneration(generation), self.connectedMaster == nil else {
                return
            }
            self.handleUnexpectedDisconnectLocked(
                reason: MeshClientError.handshakeTimedOut.localizedDescription,
                error: MeshClientError.handshakeTimedOut,
                generation: generation
            )
        }
        handshakeTimeoutItem = timeoutItem
        let timeoutSeconds = shouldPinAWDL ? Self.awdlHandshakeTimeoutSeconds : Self.handshakeTimeoutSeconds
        networkQueue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutItem)

        connection.pathUpdateHandler = { [weak self] newPath in
            guard let self, self.isCurrentTCPGeneration(generation) else { return }
            self.updateInterfaceLabel(from: newPath, fallbackEndpoint: connection.endpoint, generation: generation)
            self.tryStartUDPClockSyncLocked(connection: connection, path: newPath)
        }

        connection.stateUpdateHandler = { [weak self] newState in
            guard let self, self.isCurrentTCPGeneration(generation) else { return }
            self.handleTCPStateChangeLocked(newState, on: connection, generation: generation)
        }

        connection.start(queue: networkQueue)
    }

    private func handleTCPStateChangeLocked(
        _ newState: NWConnection.State,
        on connection: NWConnection,
        generation: UInt64
    ) {
        switch newState {
        case .ready:
            updateInterfaceLabel(from: connection.currentPath, fallbackEndpoint: connection.endpoint, generation: generation)
            guard !hasStartedTCPExchange else { return }
            hasStartedTCPExchange = true
            sendClientHelloLocked(over: connection, generation: generation)
            receiveNextTCPChunkLocked(from: connection, generation: generation)

        case .waiting(let nwError):
            // Fast-fail deterministic transient refusal errors (e.g. server restarting on localhost)
            // so controlled exponential-backoff reconnection proceeds promptly.
            if case .posix(let code) = nwError,
               code == .ECONNREFUSED || code == .ECONNRESET || code == .EHOSTDOWN || code == .EHOSTUNREACH {
                handleUnexpectedDisconnectLocked(
                    reason: nwError.localizedDescription,
                    error: nwError,
                    generation: generation
                )
            }

        case .failed(let nwError):
            handleUnexpectedDisconnectLocked(
                reason: nwError.localizedDescription,
                error: nwError,
                generation: generation
            )

        case .cancelled:
            // Only handle unexpected cancellation; explicit teardown increments generation first.
            handleUnexpectedDisconnectLocked(
                reason: "Connection cancelled",
                error: nil,
                generation: generation
            )

        case .setup, .preparing:
            break

        @unknown default:
            break
        }
    }

    private func sendClientHelloLocked(over connection: NWConnection, generation: UInt64) {
        let hello = HelloMessage(
            peer: localIdentity,
            protocolVersion: AudioConstants.protocolVersion,
            udpClockPort: nil
        )
        let frameData: Data
        do {
            frameData = try WireCodec.encodeHello(hello)
        } catch {
            handleUnexpectedDisconnectLocked(
                reason: error.localizedDescription,
                error: error,
                generation: generation
            )
            return
        }

        connection.send(
            content: frameData,
            completion: .contentProcessed { [weak self] error in
                guard let self, self.isCurrentTCPGeneration(generation) else { return }
                if let error {
                    self.handleUnexpectedDisconnectLocked(
                        reason: error.localizedDescription,
                        error: error,
                        generation: generation
                    )
                }
            }
        )
    }

    private func receiveNextTCPChunkLocked(from connection: NWConnection, generation: UInt64) {
        guard isCurrentTCPGeneration(generation) else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, self.isCurrentTCPGeneration(generation) else { return }

            if let data, !data.isEmpty {
                self.processIncomingTCPBytesLocked(data, connection: connection, generation: generation)
            }

            guard self.isCurrentTCPGeneration(generation) else { return }

            if let error {
                self.handleUnexpectedDisconnectLocked(
                    reason: error.localizedDescription,
                    error: error,
                    generation: generation
                )
                return
            }

            if isComplete {
                self.handleUnexpectedDisconnectLocked(
                    reason: "Server closed connection",
                    error: nil,
                    generation: generation
                )
                return
            }

            self.receiveNextTCPChunkLocked(from: connection, generation: generation)
        }
    }

    private func processIncomingTCPBytesLocked(
        _ data: Data,
        connection: NWConnection,
        generation: UInt64
    ) {
        let frames: [WireFrame]
        do {
            frames = try parser.append(data)
        } catch {
            handleUnexpectedDisconnectLocked(
                reason: error.localizedDescription,
                error: error,
                generation: generation
            )
            return
        }

        for frame in frames {
            guard isCurrentTCPGeneration(generation) else { return }

            // Fast-path audio chunks directly to the callback without allocating extra enums if needed.
            if frame.type == .audioChunk {
                guard connectedMaster != nil else {
                    handleUnexpectedDisconnectLocked(
                        reason: MeshClientError.unexpectedHandshakeFrame.localizedDescription,
                        error: MeshClientError.unexpectedHandshakeFrame,
                        generation: generation
                    )
                    return
                }
                do {
                    let packet = try WireCodec.decodeAudioChunk(frame.payload)
                    guard isCurrentTCPGeneration(generation) else { return }
                    // Delivered directly on `networkQueue` for minimal audio latency.
                    if let handler = onAudioChunk {
                        handler(packet)
                    }
                } catch {
                    handleUnexpectedDisconnectLocked(
                        reason: error.localizedDescription,
                        error: error,
                        generation: generation
                    )
                    return
                }
                continue
            }

            if frame.type == .encodedAudioChunk {
                guard connectedMaster != nil else {
                    handleUnexpectedDisconnectLocked(
                        reason: MeshClientError.unexpectedHandshakeFrame.localizedDescription,
                        error: MeshClientError.unexpectedHandshakeFrame,
                        generation: generation
                    )
                    return
                }
                do {
                    let packet = try WireCodec.decodeEncodedAudioChunk(frame.payload)
                    guard isCurrentTCPGeneration(generation) else { return }
                    // Delivered directly on `networkQueue` for minimal AAC decode/enqueue latency.
                    if let handler = onEncodedAudioChunk {
                        handler(packet)
                    }
                } catch {
                    handleUnexpectedDisconnectLocked(
                        reason: error.localizedDescription,
                        error: error,
                        generation: generation
                    )
                    return
                }
                continue
            }

            let message: WireMessage
            do {
                message = try WireCodec.decodeFrame(frame)
            } catch {
                handleUnexpectedDisconnectLocked(
                    reason: error.localizedDescription,
                    error: error,
                    generation: generation
                )
                return
            }

            handleControlMessageLocked(message, connection: connection, generation: generation)
        }
    }

    private func handleControlMessageLocked(
        _ message: WireMessage,
        connection: NWConnection,
        generation: UInt64
    ) {
        if connectedMaster == nil {
            guard case .hello(let hello) = message else {
                handleUnexpectedDisconnectLocked(
                    reason: MeshClientError.unexpectedHandshakeFrame.localizedDescription,
                    error: MeshClientError.unexpectedHandshakeFrame,
                    generation: generation
                )
                return
            }

            guard hello.protocolVersion == AudioConstants.protocolVersion else {
                let err = MeshClientError.protocolVersionMismatch(
                    expected: AudioConstants.protocolVersion,
                    actual: hello.protocolVersion
                )
                MeshLogger.shared.error(category: .network, err.localizedDescription)
                // Protocol mismatch is fatal; do not loop reconnecting.
                userDisconnected = true
                currentTarget = nil
                preferredInterface = nil
                usePreferredInterfaceOnAttempt = false
                currentAttemptUsedPreferredInterface = false
                advanceTCPGeneration(resetInterfaceLabel: true)
                tearDownCurrentSessionLocked(resetClock: true)
                emitError(err)
                transitionState(.disconnected)
                return
            }

            handshakeTimeoutItem?.cancel()
            handshakeTimeoutItem = nil
            reconnectAttempt = 0
            connectedMaster = hello.peer
            updateInterfaceLabel(from: connection.currentPath, fallbackEndpoint: connection.endpoint, generation: generation)

            transitionState(.connected(hello.peer))
            startTelemetryTimerLocked(connection: connection, generation: generation)

            var resolvedUDPLabel = "none"
            if let udpPort = hello.udpClockPort, udpPort > 0 {
                pendingUDPClockPort = udpPort
                if let resolved = tryStartUDPClockSyncLocked(connection: connection, path: connection.currentPath) {
                    resolvedUDPLabel = NetworkPathInfo.formatEndpoint(resolved)
                } else {
                    resolvedUDPLabel = "pending(port=\(udpPort))"
                }
            }
            MeshLogger.shared.info(
                category: .network,
                "Handshake complete: master=\(hello.peer.name), interface=\(currentInterfaceLabel()), udp=\(resolvedUDPLabel)"
            )
            return
        }

        switch message {
        case .configUpdate(let config):
            emitConfigUpdate(config)
        case .heartbeat:
            // Keepalive from Master; no response required since telemetry runs every 1.0 s.
            break
        case .audioChunk:
            break // Handled on fast path above.
        case .encodedAudioChunk(let packet):
            guard isCurrentTCPGeneration(generation) else { return }
            if let handler = onEncodedAudioChunk {
                handler(packet)
            }
        case .hello, .clientStatus:
            break
        }
    }

    @discardableResult
    private func tryStartUDPClockSyncLocked(connection: NWConnection, path: NWPath?) -> NWEndpoint? {
        guard connectedMaster != nil,
              !udpClockSyncStarted,
              let udpPort = pendingUDPClockPort,
              udpPort > 0 else {
            return nil
        }
        guard let udpEndpoint = resolveUDPEndpoint(from: connection, path: path, udpPort: udpPort) else {
            return nil
        }
        udpClockSyncStarted = true
        let requiredInterface: NWInterface? = currentAttemptUsedPreferredInterface ? preferredInterface : nil
        startUDPClockSync(to: udpEndpoint, requiredInterface: requiredInterface)
        return udpEndpoint
    }

    /// Resolves the Master's UDP endpoint using the active TCP connection's resolved remote host
    /// so both Wi-Fi IPv4/IPv6 AND Apple AWDL IPv6 link-local addresses (`fe80::...%awdl0`)
    /// preserve their exact interface scope.
    private func resolveUDPEndpoint(
        from tcpConnection: NWConnection,
        path: NWPath?,
        udpPort: UInt16
    ) -> NWEndpoint? {
        guard udpPort > 0, let nwPort = NWEndpoint.Port(rawValue: udpPort) else {
            return nil
        }

        let activePath = path ?? tcpConnection.currentPath
        if let remoteEndpoint = activePath?.remoteEndpoint,
           case .hostPort(let resolvedHost, _) = remoteEndpoint {
            // Reusing `resolvedHost` directly preserves `IPv6Address.interface` scope (e.g. awdl0).
            // If a link-local IPv6 address ever lacks an explicit interface, prefer the bound local
            // IPv6 interface on this path (exact AWDL/Wi-Fi match), then active path interfaces.
            if case .ipv6(let v6) = resolvedHost,
               v6.isLinkLocal,
               v6.interface == nil {
                var boundInterface: NWInterface?
                if let localEndpoint = activePath?.localEndpoint,
                   case .hostPort(.ipv6(let localV6), _) = localEndpoint {
                    boundInterface = localV6.interface
                }
                let pinnedInterface: NWInterface? = currentAttemptUsedPreferredInterface ? preferredInterface : nil
                let fallbackInterface = activePath?.availableInterfaces.first(where: {
                    activePath?.usesInterfaceType($0.type) == true
                }) ?? activePath?.availableInterfaces.first
                if let iface = boundInterface ?? pinnedInterface ?? fallbackInterface,
                   let scoped = IPv6Address(v6.rawValue, iface) {
                    return .hostPort(host: .ipv6(scoped), port: nwPort)
                }
            }
            return .hostPort(host: resolvedHost, port: nwPort)
        }

        // Fallback for direct host:port targets if path metadata was momentarily unavailable.
        if case .hostPort(let hostString, _) = currentTarget {
            let trimmed = hostString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return .hostPort(host: NWEndpoint.Host(trimmed), port: nwPort)
            }
        }

        return nil
    }

    // MARK: Periodic Telemetry (networkQueue)

    private func startTelemetryTimerLocked(connection: NWConnection, generation: UInt64) {
        telemetryTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: networkQueue)
        timer.schedule(
            deadline: .now() + Self.initialTelemetryDelaySeconds,
            repeating: Self.telemetryIntervalSeconds,
            leeway: .milliseconds(50)
        )
        timer.setEventHandler { [weak self] in
            guard let self, self.isCurrentTCPGeneration(generation), self.connectedMaster != nil else {
                return
            }
            let telemetry: ClientTelemetry
            if let provider = self.telemetryProvider {
                telemetry = provider()
            } else {
                let snap = self.clockSynchronizer.snapshot()
                telemetry = ClientTelemetry(
                    rttMs: snap.estimatedRttMs,
                    jitterMs: snap.jitterMs,
                    clockSynced: snap.isSynced
                )
            }
            self.sendTelemetryFrameLocked(telemetry, over: connection, generation: generation)
        }
        telemetryTimer = timer
        timer.resume()
    }

    private func sendTelemetryFrameLocked(
        _ telemetry: ClientTelemetry,
        over connection: NWConnection,
        generation: UInt64
    ) {
        let frameData: Data
        do {
            frameData = try WireCodec.encodeClientStatus(telemetry)
        } catch {
            emitError(error)
            return
        }

        connection.send(
            content: frameData,
            completion: .contentProcessed { [weak self] error in
                guard let self, self.isCurrentTCPGeneration(generation) else { return }
                if let error {
                    self.handleUnexpectedDisconnectLocked(
                        reason: error.localizedDescription,
                        error: error,
                        generation: generation
                    )
                }
            }
        )
    }

    // MARK: Reconnect Handling (networkQueue)

    private func handleUnexpectedDisconnectLocked(
        reason: String,
        error: Error?,
        generation: UInt64
    ) {
        guard let reconnectGeneration = advanceTCPGenerationIfMatching(generation, resetInterfaceLabel: true) else {
            return
        }

        let wasConnected = (connectedMaster != nil)
        let usedPreferredInterface = currentAttemptUsedPreferredInterface

        // Stops UDP clock sync and resets `clockSynchronizer` atomically on `udpClockQueue`
        // so no in-flight UDP echo from the old session can pollute the synchronizer.
        tearDownCurrentSessionLocked(resetClock: true)

        let willAutoReconnect = !userDisconnected && autoReconnect && currentTarget != nil
        let decision = Self.resolvePreferredInterfaceDisconnect(
            usedPreferredInterface: usedPreferredInterface,
            wasConnected: wasConnected,
            nextAttempt: reconnectAttempt + 1,
            preferAWDL: preferAWDL,
            hasPreferredInterface: preferredInterface != nil,
            currentUsePreferredInterface: usePreferredInterfaceOnAttempt
        )

        // Avoid flashing a transient UI error banner during a planned automatic AWDL -> Auto fallback.
        let isPlannedAWDLFallback = willAutoReconnect && decision.fastFallbackToAuto
        if let error, !isPlannedAWDLFallback {
            emitError(error)
        }

        MeshLogger.shared.logRateLimited(
            key: "client.tcp.error",
            minIntervalSeconds: 3.0,
            level: .warning,
            category: .network,
            "TCP session interrupted: \(reason)"
        )

        guard !userDisconnected, autoReconnect, let target = currentTarget else {
            currentTarget = nil
            preferredInterface = nil
            usePreferredInterfaceOnAttempt = false
            currentAttemptUsedPreferredInterface = false
            transitionState(.disconnected)
            return
        }

        reconnectAttempt += 1
        let attempt = reconnectAttempt

        usePreferredInterfaceOnAttempt = decision.nextUsePreferredInterface
        if decision.fastFallbackToAuto {
            MeshLogger.shared.warning(
                category: .network,
                "Direct AWDL connection to \(target.displayName) failed (\(reason)); falling back to Auto (AWDL + Wi-Fi)"
            )
        }

        let reconnectReason = decision.fastFallbackToAuto
            ? "AWDL unavailable (\(reason)); switching to Wi-Fi"
            : reason
        transitionState(.reconnecting(attempt: attempt, reason: reconnectReason))
        emitWillReconnect(attempt: attempt, reason: reconnectReason)

        let backoffSeconds = decision.backoffSeconds
        MeshLogger.shared.warning(
            category: .network,
            String(format: "Scheduling reconnect #%d in %.2fs (reason: %@)", attempt, backoffSeconds, reconnectReason)
        )
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  !self.userDisconnected,
                  let nextGeneration = self.advanceTCPGenerationIfMatching(
                    reconnectGeneration,
                    resetInterfaceLabel: true
                  ) else {
                return
            }
            self.openTCPConnectionLocked(to: target, isReconnect: true, generation: nextGeneration)
        }
        reconnectWorkItem = workItem
        networkQueue.asyncAfter(deadline: .now() + backoffSeconds, execute: workItem)
    }

    internal struct PreferredInterfaceDisconnectDecision: Equatable, Sendable {
        let nextUsePreferredInterface: Bool
        let fastFallbackToAuto: Bool
        let backoffSeconds: Double
    }

    internal static func shouldPinPreferredInterface(
        target: MeshTarget,
        preferAWDL: Bool,
        usePreferredInterfaceOnAttempt: Bool,
        hasPreferredInterface: Bool
    ) -> Bool {
        guard case .bonjour = target else { return false }
        return preferAWDL && usePreferredInterfaceOnAttempt && hasPreferredInterface
    }

    internal static func resolvePreferredInterfaceDisconnect(
        usedPreferredInterface: Bool,
        wasConnected: Bool,
        nextAttempt: Int,
        preferAWDL: Bool,
        hasPreferredInterface: Bool,
        currentUsePreferredInterface: Bool
    ) -> PreferredInterfaceDisconnectDecision {
        var nextUse = currentUsePreferredInterface
        var fastFallback = false
        if usedPreferredInterface {
            if !wasConnected {
                // Direct AWDL attempt failed before completing handshake: fall back immediately to Auto (AWDL + Wi-Fi).
                nextUse = false
                fastFallback = true
            } else {
                // Direct AWDL succeeded earlier and later dropped: try restoring AWDL once on attempt 1.
                nextUse = (nextAttempt == 1 && preferAWDL && hasPreferredInterface)
            }
        }
        let delay = fastFallback ? awdlFallbackDelaySeconds : backoffDelay(forAttempt: nextAttempt)
        return PreferredInterfaceDisconnectDecision(
            nextUsePreferredInterface: nextUse,
            fastFallbackToAuto: fastFallback,
            backoffSeconds: delay
        )
    }

    internal static func backoffDelay(forAttempt attempt: Int) -> Double {
        let clampedAttempt = max(1, attempt)
        let delay = 0.5 * pow(2.0, Double(clampedAttempt - 1))
        return min(delay, maxReconnectBackoffSeconds)
    }

    private func tearDownCurrentSessionLocked(resetClock: Bool) {
        handshakeTimeoutItem?.cancel()
        handshakeTimeoutItem = nil

        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil

        telemetryTimer?.cancel()
        telemetryTimer = nil

        if let connection = tcpConnection {
            tcpConnection = nil
            connection.stateUpdateHandler = nil
            connection.pathUpdateHandler = nil
            connection.cancel()
        }

        connectedMaster = nil
        currentAttemptUsedPreferredInterface = false
        hasStartedTCPExchange = false
        pendingUDPClockPort = nil
        udpClockSyncStarted = false
        stateLock.withLock { _interfaceLabel = "Other" }
        parser.reset()
        stopUDPClockSync(resetClock: resetClock)
    }

    private func updateInterfaceLabel(
        from path: NWPath?,
        fallbackEndpoint: NWEndpoint?,
        generation: UInt64
    ) {
        let label = NetworkPathInfo.interfaceLabel(from: path, fallbackEndpoint: fallbackEndpoint)
        stateLock.withLock {
            guard activeTCPGeneration == generation else { return }
            _interfaceLabel = label
        }
    }

    // MARK: UDP Clock Sync Engine (udpClockQueue)

    private func currentUDPGeneration() -> UInt64 {
        udpGenLock.withLock { activeUDPGeneration }
    }

    private func startUDPClockSync(to endpoint: NWEndpoint, requiredInterface: NWInterface? = nil) {
        let generation: UInt64 = udpGenLock.withLock {
            activeUDPGeneration &+= 1
            return activeUDPGeneration
        }
        udpClockQueue.async { [weak self] in
            guard let self, self.currentUDPGeneration() == generation else { return }
            self.openUDPConnectionLocked(
                to: endpoint,
                requiredInterface: requiredInterface,
                generation: generation
            )
        }
    }

    private func stopUDPClockSync(resetClock: Bool) {
        // Increment generation synchronously BEFORE dispatching teardown so any in-flight
        // UDP callback on `udpClockQueue` immediately sees it is stale, and run
        // `clockSynchronizer.reset()` on serial `udpClockQueue` so no executing callback
        // can ever call `recordSample` after `reset()`.
        udpGenLock.withLock {
            activeUDPGeneration &+= 1
        }
        udpClockQueue.async { [weak self] in
            guard let self else { return }
            self.tearDownUDPConnectionLocked()
            if resetClock {
                self.clockSynchronizer.reset()
            }
        }
    }

    private func openUDPConnectionLocked(
        to endpoint: NWEndpoint,
        requiredInterface: NWInterface?,
        generation: UInt64
    ) {
        guard currentUDPGeneration() == generation else { return }
        tearDownUDPConnectionLocked()

        let udpParams = NWParameters.udp
        udpParams.includePeerToPeer = true
        udpParams.serviceClass = .interactiveVoice
        if let requiredInterface {
            udpParams.requiredInterface = requiredInterface
        }

        let connection = NWConnection(to: endpoint, using: udpParams)
        udpConnection = connection
        hasStartedUDPLoop = false
        hasLoggedInitialClockLock = false
        lastLoggedOffsetNs = nil

        connection.stateUpdateHandler = { [weak self] newState in
            guard let self, self.currentUDPGeneration() == generation else { return }
            switch newState {
            case .ready:
                guard !self.hasStartedUDPLoop else { return }
                self.hasStartedUDPLoop = true
                self.receiveNextUDPEchoLocked(
                    from: connection,
                    endpoint: endpoint,
                    requiredInterface: requiredInterface,
                    generation: generation
                )
                self.sendUDPProbeAndScheduleNextLocked(over: connection, generation: generation)
            case .failed:
                self.scheduleUDPRetryLocked(
                    endpoint: endpoint,
                    requiredInterface: requiredInterface,
                    generation: generation
                )
            case .cancelled:
                break
            default:
                break
            }
        }

        connection.start(queue: udpClockQueue)
    }

    private func scheduleUDPRetryLocked(
        endpoint: NWEndpoint,
        requiredInterface: NWInterface?,
        generation: UInt64
    ) {
        guard currentUDPGeneration() == generation else { return }
        MeshLogger.shared.logRateLimited(
            key: "client.udp.error",
            minIntervalSeconds: 5.0,
            level: .warning,
            category: .clock,
            "UDP clock sync error on \(NetworkPathInfo.formatEndpoint(endpoint)); retrying in \(Self.udpRetryDelaySeconds)s"
        )
        tearDownUDPConnectionLocked()

        let retryWork = DispatchWorkItem { [weak self] in
            guard let self, self.currentUDPGeneration() == generation else { return }
            self.openUDPConnectionLocked(
                to: endpoint,
                requiredInterface: requiredInterface,
                generation: generation
            )
        }
        udpRetryWorkItem = retryWork
        udpClockQueue.asyncAfter(deadline: .now() + Self.udpRetryDelaySeconds, execute: retryWork)
    }

    private func tearDownUDPConnectionLocked() {
        udpProbeWorkItem?.cancel()
        udpProbeWorkItem = nil
        udpRetryWorkItem?.cancel()
        udpRetryWorkItem = nil
        hasStartedUDPLoop = false
        hasLoggedInitialClockLock = false
        lastLoggedOffsetNs = nil

        if let connection = udpConnection {
            udpConnection = nil
            connection.stateUpdateHandler = nil
            connection.cancel()
        }

        pendingUDPProbes.removeAll(keepingCapacity: true)
        pendingUDPSeqOrder.removeAll(keepingCapacity: true)
    }

    private func sendUDPProbeAndScheduleNextLocked(over connection: NWConnection, generation: UInt64) {
        guard currentUDPGeneration() == generation, udpConnection === connection else { return }

        let seq = nextUDPSeq
        nextUDPSeq &+= 1
        if nextUDPSeq == 0 { nextUDPSeq = 1 }

        let t1 = MonotonicClock.nowNs()
        recordPendingUDPProbeLocked(seq: seq, t1Ns: t1)

        let probe = UDPClockPacket(seq: seq, t1ClientSendNs: t1)
        connection.send(content: probe.encode(), completion: .idempotent)

        let sampleCount = clockSynchronizer.snapshot().sampleCount
        let interval = sampleCount < Self.fastLockTargetSamples
            ? Self.udpFastLockIntervalSeconds
            : Self.udpSteadyIntervalSeconds

        let nextWork = DispatchWorkItem { [weak self] in
            guard let self, self.currentUDPGeneration() == generation else { return }
            self.sendUDPProbeAndScheduleNextLocked(over: connection, generation: generation)
        }
        udpProbeWorkItem = nextWork
        udpClockQueue.asyncAfter(deadline: .now() + interval, execute: nextWork)
    }

    private func receiveNextUDPEchoLocked(
        from connection: NWConnection,
        endpoint: NWEndpoint,
        requiredInterface: NWInterface?,
        generation: UInt64
    ) {
        guard currentUDPGeneration() == generation, udpConnection === connection else { return }
        connection.receiveMessage { [weak self] content, _, _, error in
            // Stamp t4 IMMEDIATELY upon datagram arrival before decoding or locking.
            let t4 = MonotonicClock.nowNs()
            guard let self,
                  self.currentUDPGeneration() == generation,
                  self.udpConnection === connection else {
                return
            }

            if let data = content, let reply = UDPClockPacket.decode(data) {
                if let expectedT1 = self.pendingUDPProbes.removeValue(forKey: reply.seq),
                   expectedT1 == reply.t1ClientSendNs {
                    let snapshot = self.clockSynchronizer.recordSample(
                        t1ClientSendNs: expectedT1,
                        t2ServerRecvNs: reply.t2ServerRecvNs,
                        t3ServerSendNs: reply.t3ServerSendNs,
                        t4ClientRecvNs: t4
                    )
                    if snapshot.isSynced {
                        if !self.hasLoggedInitialClockLock {
                            self.hasLoggedInitialClockLock = true
                            let offsetMs = Double(snapshot.offsetNs) / 1_000_000.0
                            MeshLogger.shared.info(
                                category: .clock,
                                String(
                                    format: "Initial clock lock: offset=%.2f ms, rtt=%.2f ms, jitter=%.2f ms (samples=%d)",
                                    offsetMs,
                                    snapshot.estimatedRttMs,
                                    snapshot.jitterMs,
                                    snapshot.sampleCount
                                )
                            )
                        }
                        if let prev = self.lastLoggedOffsetNs {
                            let (rawDelta, overflow) = snapshot.offsetNs.subtractingReportingOverflow(prev)
                            let clampedDeltaNs: Int64 = overflow
                                ? (snapshot.offsetNs >= prev ? Int64.max : Int64.min)
                                : rawDelta
                            let deltaMs = Double(clampedDeltaNs) / 1_000_000.0
                            if abs(deltaMs) >= 3.0 {
                                MeshLogger.shared.logRateLimited(
                                    key: "client.clock.shift",
                                    minIntervalSeconds: 2.0,
                                    level: .warning,
                                    category: .clock,
                                    String(
                                        format: "Clock offset shifted by %+.2f ms (rtt=%.2f ms, jitter=%.2f ms, samples=%d)",
                                        deltaMs,
                                        snapshot.estimatedRttMs,
                                        snapshot.jitterMs,
                                        snapshot.sampleCount
                                    )
                                )
                            }
                        }
                        self.lastLoggedOffsetNs = snapshot.offsetNs
                    } else {
                        if self.lastLoggedOffsetNs != nil {
                            let newOffsetMs = Double(snapshot.offsetNs) / 1_000_000.0
                            MeshLogger.shared.warning(
                                category: .clock,
                                String(
                                    format: "Clock jump reset detected (>50 ms step): rtt=%.2f ms, newOffset=%.2f ms",
                                    snapshot.estimatedRttMs,
                                    newOffsetMs
                                )
                            )
                        }
                        self.lastLoggedOffsetNs = nil
                    }
                    self.emitClockUpdate(snapshot)
                }
            }

            if error != nil {
                self.scheduleUDPRetryLocked(
                    endpoint: endpoint,
                    requiredInterface: requiredInterface,
                    generation: generation
                )
                return
            }

            self.receiveNextUDPEchoLocked(
                from: connection,
                endpoint: endpoint,
                requiredInterface: requiredInterface,
                generation: generation
            )
        }
    }

    private func recordPendingUDPProbeLocked(seq: UInt32, t1Ns: UInt64) {
        pendingUDPProbes[seq] = t1Ns
        pendingUDPSeqOrder.append(seq)
        if pendingUDPSeqOrder.count > Self.maxPendingUDPProbes {
            let evicted = pendingUDPSeqOrder.removeFirst()
            pendingUDPProbes.removeValue(forKey: evicted)
        }
    }

    // MARK: State & Callback Dispatch

    private func transitionState(_ newState: MeshClientState) {
        let changed = stateLock.withLock { () -> Bool in
            guard _state != newState else { return false }
            _state = newState
            return true
        }
        if changed, let handler = onStateChanged {
            callbackQueue.async { handler(newState) }
        }
    }

    private func emitConfigUpdate(_ config: ConfigUpdateMessage) {
        guard let handler = onConfigUpdate else { return }
        callbackQueue.async { handler(config) }
    }

    private func emitClockUpdate(_ snapshot: ClockSnapshot) {
        guard let handler = onClockUpdate else { return }
        callbackQueue.async { handler(snapshot) }
    }

    private func emitWillReconnect(attempt: Int, reason: String) {
        guard let handler = onWillReconnect else { return }
        callbackQueue.async { handler(attempt, reason) }
    }

    private func emitError(_ error: Error) {
        guard let handler = onError else { return }
        callbackQueue.async { handler(error) }
    }
}
