import Foundation
import MeshCore
@testable import MeshNet
import Network
import os
import Testing

// MARK: - Thread-Safe Test Collector

private final class LockedBox<T>: @unchecked Sendable {
    private let lock: os_unfair_lock_t
    private var value: T

    init(_ initial: T) {
        self.lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.lock.initialize(to: os_unfair_lock())
        self.value = initial
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    func withLock<R>(_ body: (inout T) -> R) -> R {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return body(&value)
    }

    var current: T {
        withLock { $0 }
    }
}

private func waitUntil(
    timeoutSeconds: Double = 6.0,
    pollIntervalMs: UInt64 = 20,
    condition: @escaping () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
        if condition() {
            return true
        }
        try? await Task.sleep(nanoseconds: pollIntervalMs * 1_000_000)
    }
    return condition()
}

private func makeDeterministicPCM(chunkIndex: Int, frameCount: Int = AudioConstants.chunkFrames) -> Data {
    var data = Data(count: frameCount * AudioConstants.bytesPerFrame)
    data.withUnsafeMutableBytes { rawBuffer in
        let samples = rawBuffer.bindMemory(to: Int16.self)
        for i in 0..<samples.count {
            let value = Int16(truncatingIfNeeded: (chunkIndex &* 131 &+ i &* 17) &- 16_384)
            samples[i] = value
        }
    }
    return data
}

// MARK: - MeshNet Integration Tests

@Suite("MeshNet Integration", .serialized)
struct MeshNetIntegrationTests {

    @Test("1. Localhost handshake and UDP clock lock")
    func localhostHandshakeAndClockLock() async throws {
        let master = PeerIdentity(
            name: "Test Master Pro",
            deviceClass: .macBookPro,
            modelIdentifier: "Mac16,6",
            isMaster: true
        )
        let clientIdentity = PeerIdentity(
            name: "Test Client Air",
            deviceClass: .macBookAir,
            modelIdentifier: "Mac15,12",
            isMaster: false
        )

        let server = MeshServer()
        let client = MeshClient(localIdentity: clientIdentity)
        defer {
            client.disconnect()
            server.stop()
        }

        let serverConnectedPeers = LockedBox<[ConnectedPeer]>([])
        server.onPeerConnected = { connected in
            serverConnectedPeers.withLock { $0.append(connected) }
        }

        let clientStates = LockedBox<[MeshClientState]>([])
        client.onStateChanged = { state in
            clientStates.withLock { $0.append(state) }
        }

        let ports = try await server.start(
            masterIdentity: master,
            tcpPort: 0,
            udpPort: 0,
            advertiseBonjour: false
        )
        #expect(ports.tcpPort > 0)
        #expect(ports.udpPort > 0)
        #expect(server.actualTCPPort == ports.tcpPort)
        #expect(server.actualUDPPort == ports.udpPort)

        client.connect(host: "127.0.0.1", port: ports.tcpPort)

        let handshakeDone = await waitUntil(timeoutSeconds: 5.0) {
            client.state == .connected(master) &&
                serverConnectedPeers.current.contains(where: { $0.peer == clientIdentity })
        }
        #expect(handshakeDone)
        #expect(server.connectedPeers() == [clientIdentity])
        #expect(clientStates.current.contains(.connected(master)))

        // Wait for UDP SNTP fast-lock (4+ samples @ 200 ms -> ~0.8s).
        let clockLocked = await waitUntil(timeoutSeconds: 6.0) {
            client.clockSynchronizer.snapshot().isSynced
        }
        #expect(clockLocked)

        let snap = client.clockSynchronizer.snapshot()
        #expect(snap.isSynced)
        #expect(snap.sampleCount >= ClockSynchronizer.syncThresholdSamples)
        #expect(abs(snap.offsetNs) < 5_000_000) // < 5 ms on localhost
        #expect(snap.estimatedRttMs < 50.0)
    }

    @Test("2. Audio chunk broadcast, config delivery, and telemetry roundtrip")
    func audioChunkBroadcastConfigAndTelemetry() async throws {
        let master = PeerIdentity(
            name: "Master Studio",
            deviceClass: .macBookPro,
            modelIdentifier: "Mac16,6",
            isMaster: true
        )
        let clientIdentity = PeerIdentity(
            name: "Satellite Air",
            deviceClass: .macBookAir,
            modelIdentifier: "Mac15,12",
            isMaster: false
        )

        let server = MeshServer()
        let client = MeshClient(localIdentity: clientIdentity)
        defer {
            client.disconnect()
            server.stop()
        }

        let expectedTelemetry = ClientTelemetry(
            localMuted: true,
            bufferFillMs: 142.5,
            driftPpm: -3.75,
            rttMs: 1.2,
            jitterMs: 0.35,
            clockSynced: true,
            underrunCount: 2
        )
        client.telemetryProvider = { expectedTelemetry }

        let receivedChunks = LockedBox<[AudioChunkPacket]>([])
        client.onAudioChunk = { chunk in
            receivedChunks.withLock { $0.append(chunk) }
        }

        let receivedConfigs = LockedBox<[ConfigUpdateMessage]>([])
        client.onConfigUpdate = { config in
            receivedConfigs.withLock { $0.append(config) }
        }

        let receivedTelemetry = LockedBox<[(UUID, ClientTelemetry)]>([])
        server.onTelemetryReceived = { peerId, telemetry in
            receivedTelemetry.withLock { $0.append((peerId, telemetry)) }
        }

        let ports = try await server.start(
            masterIdentity: master,
            tcpPort: 0,
            udpPort: 0,
            advertiseBonjour: false
        )
        client.connect(host: "127.0.0.1", port: ports.tcpPort)

        let connected = await waitUntil(timeoutSeconds: 5.0) {
            client.state == .connected(master) && server.connectedPeers().count == 1
        }
        #expect(connected)

        // Broadcast 20 consecutive PCM audio chunks.
        let baseTimeNs = MonotonicClock.nowNs() + 350_000_000
        var sentChunks: [AudioChunkPacket] = []
        sentChunks.reserveCapacity(20)

        for index in 0..<20 {
            let pcm = makeDeterministicPCM(chunkIndex: index)
            let packet = try AudioChunkPacket(
                seq: UInt64(index + 1),
                serverPlayTimeNs: baseTimeNs + UInt64(index) * 10_000_000,
                pcmData: pcm
            )
            sentChunks.append(packet)
            server.broadcastAudio(packet)
            // Tiny pacing between bursts so we don't hit the 4-chunk slow-client drop guard on localhost.
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        let gotAllChunks = await waitUntil(timeoutSeconds: 5.0) {
            receivedChunks.current.count == 20
        }
        #expect(gotAllChunks)
        #expect(receivedChunks.current == sentChunks)

        // Push a ConfigUpdateMessage including testClickServerTimeNs.
        let clickTimeNs = MonotonicClock.nowNs() + 500_000_000
        let sentConfig = ConfigUpdateMessage(
            speakerConfig: SpeakerConfig(
                role: .right,
                hpfEnabled: true,
                crossoverHz: 155.0,
                gainDb: -2.5,
                delayOffsetMs: 3.5,
                muted: false
            ),
            masterGainDb: -4.0,
            masterMuted: false,
            targetLatencyMs: LatencyMode.video.targetLatencyMs,
            testClickServerTimeNs: clickTimeNs
        )
        server.sendConfig(sentConfig, to: clientIdentity.id)

        let gotConfig = await waitUntil(timeoutSeconds: 5.0) {
            receivedConfigs.current.count == 1
        }
        #expect(gotConfig)
        #expect(receivedConfigs.current.first == sentConfig)

        // Verify ClientTelemetry arrives back at the server.
        let gotTelemetry = await waitUntil(timeoutSeconds: 5.0) {
            receivedTelemetry.current.contains(where: { $0.0 == clientIdentity.id && $0.1 == expectedTelemetry })
        }
        #expect(gotTelemetry)
        let snapshot = server.connectedPeerSnapshots().first(where: { $0.id == clientIdentity.id })
        #expect(snapshot?.telemetry == expectedTelemetry)
    }

    @Test("3. Multi-client isolation for audio broadcast and per-peer configs")
    func multiClientIsolation() async throws {
        let master = PeerIdentity(
            name: "Master Hub",
            deviceClass: .macBookPro,
            modelIdentifier: "Mac16,6",
            isMaster: true
        )
        let clientLeftId = PeerIdentity(
            name: "Air Left",
            deviceClass: .macBookAir,
            modelIdentifier: "Mac15,12",
            isMaster: false
        )
        let clientRightId = PeerIdentity(
            name: "Air Right",
            deviceClass: .macBookAir,
            modelIdentifier: "Mac15,13",
            isMaster: false
        )

        let server = MeshServer()
        let clientLeft = MeshClient(localIdentity: clientLeftId)
        let clientRight = MeshClient(localIdentity: clientRightId)
        defer {
            clientLeft.disconnect()
            clientRight.disconnect()
            server.stop()
        }

        let leftChunks = LockedBox<[AudioChunkPacket]>([])
        let rightChunks = LockedBox<[AudioChunkPacket]>([])
        let leftConfigs = LockedBox<[ConfigUpdateMessage]>([])
        let rightConfigs = LockedBox<[ConfigUpdateMessage]>([])

        clientLeft.onAudioChunk = { chunk in leftChunks.withLock { $0.append(chunk) } }
        clientRight.onAudioChunk = { chunk in rightChunks.withLock { $0.append(chunk) } }
        clientLeft.onConfigUpdate = { cfg in leftConfigs.withLock { $0.append(cfg) } }
        clientRight.onConfigUpdate = { cfg in rightConfigs.withLock { $0.append(cfg) } }

        let ports = try await server.start(
            masterIdentity: master,
            tcpPort: 0,
            udpPort: 0,
            advertiseBonjour: false
        )

        clientLeft.connect(host: "127.0.0.1", port: ports.tcpPort)
        clientRight.connect(host: "127.0.0.1", port: ports.tcpPort)

        let bothConnected = await waitUntil(timeoutSeconds: 5.0) {
            clientLeft.state == .connected(master) &&
                clientRight.state == .connected(master) &&
                server.connectedPeers().count == 2
        }
        #expect(bothConnected)

        // Broadcast 15 audio chunks and verify both clients receive every chunk intact.
        let baseTimeNs = MonotonicClock.nowNs() + 350_000_000
        var sentChunks: [AudioChunkPacket] = []
        for idx in 0..<15 {
            let packet = try AudioChunkPacket(
                seq: UInt64(idx + 100),
                serverPlayTimeNs: baseTimeNs + UInt64(idx) * 10_000_000,
                pcmData: makeDeterministicPCM(chunkIndex: idx + 50)
            )
            sentChunks.append(packet)
            server.broadcastAudio(packet)
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        let bothReceivedAudio = await waitUntil(timeoutSeconds: 5.0) {
            leftChunks.current.count == 15 && rightChunks.current.count == 15
        }
        #expect(bothReceivedAudio)
        #expect(leftChunks.current == sentChunks)
        #expect(rightChunks.current == sentChunks)

        // Send distinct per-peer Left vs Right configs simultaneously.
        let leftConfig = ConfigUpdateMessage(
            speakerConfig: SpeakerConfig(role: .left, hpfEnabled: true, crossoverHz: 140, gainDb: 1.0, delayOffsetMs: -2.0),
            masterGainDb: -1.5,
            targetLatencyMs: LatencyMode.music.targetLatencyMs
        )
        let rightConfig = ConfigUpdateMessage(
            speakerConfig: SpeakerConfig(role: .right, hpfEnabled: true, crossoverHz: 140, gainDb: -1.0, delayOffsetMs: 2.0),
            masterGainDb: -1.5,
            targetLatencyMs: LatencyMode.music.targetLatencyMs
        )
        server.broadcastConfigs([
            clientLeftId.id: leftConfig,
            clientRightId.id: rightConfig
        ])

        let bothReceivedConfigs = await waitUntil(timeoutSeconds: 5.0) {
            leftConfigs.current.count == 1 && rightConfigs.current.count == 1
        }
        #expect(bothReceivedConfigs)
        #expect(leftConfigs.current.first == leftConfig)
        #expect(rightConfigs.current.first == rightConfig)
        #expect(leftConfigs.current.first?.speakerConfig.role == .left)
        #expect(rightConfigs.current.first?.speakerConfig.role == .right)
    }

    @Test("4. Auto-reconnect after server stop and restart on the same TCP port")
    func autoReconnectAfterServerRestart() async throws {
        let masterRun1 = PeerIdentity(
            name: "Master Run 1",
            deviceClass: .macBookPro,
            modelIdentifier: "Mac16,6",
            isMaster: true
        )
        let masterRun2 = PeerIdentity(
            name: "Master Run 2",
            deviceClass: .macBookPro,
            modelIdentifier: "Mac16,6",
            isMaster: true
        )
        let clientIdentity = PeerIdentity(
            name: "Resilient Air",
            deviceClass: .macBookAir,
            modelIdentifier: "Mac15,12",
            isMaster: false
        )

        let server = MeshServer()
        let client = MeshClient(localIdentity: clientIdentity)
        client.autoReconnect = true
        defer {
            client.disconnect()
            server.stop()
        }

        let sawReconnecting = LockedBox<Bool>(false)
        let willReconnectCount = LockedBox<Int>(0)
        let receivedChunks = LockedBox<[AudioChunkPacket]>([])

        client.onStateChanged = { state in
            if case .reconnecting = state {
                sawReconnecting.withLock { $0 = true }
            }
        }
        client.onWillReconnect = { _, _ in
            willReconnectCount.withLock { $0 += 1 }
        }
        client.onAudioChunk = { chunk in
            receivedChunks.withLock { $0.append(chunk) }
        }

        // Start initial server on an ephemeral port and record its bound TCP port.
        let initialPorts = try await server.start(
            masterIdentity: masterRun1,
            tcpPort: 0,
            udpPort: 0,
            advertiseBonjour: false
        )
        let sharedTCPPort = initialPorts.tcpPort

        client.connect(host: "127.0.0.1", port: sharedTCPPort)

        let initialConnect = await waitUntil(timeoutSeconds: 5.0) {
            client.state == .connected(masterRun1) && server.connectedPeers().count == 1
        }
        #expect(initialConnect)

        // Stop the server abruptly to simulate Master drop/restart.
        server.stop()

        let enteredReconnecting = await waitUntil(timeoutSeconds: 5.0) {
            sawReconnecting.current && willReconnectCount.current >= 1
        }
        #expect(enteredReconnecting)

        // Brief pause to let sockets release cleanly, then restart server on the SAME TCP port.
        try await Task.sleep(nanoseconds: 200_000_000)

        let restartedPorts = try await server.start(
            masterIdentity: masterRun2,
            tcpPort: sharedTCPPort,
            udpPort: 0,
            advertiseBonjour: false
        )
        #expect(restartedPorts.tcpPort == sharedTCPPort)

        // Wait for client to automatically reconnect and complete fresh handshake with masterRun2.
        let reconnected = await waitUntil(timeoutSeconds: 8.0) {
            client.state == .connected(masterRun2) && server.connectedPeers() == [clientIdentity]
        }
        #expect(reconnected)

        // Broadcast fresh audio chunks from the restarted server and verify delivery.
        let baseTimeNs = MonotonicClock.nowNs() + 350_000_000
        var expectedPostRestartChunks: [AudioChunkPacket] = []
        for idx in 0..<5 {
            let packet = try AudioChunkPacket(
                seq: UInt64(1000 + idx),
                serverPlayTimeNs: baseTimeNs + UInt64(idx) * 10_000_000,
                pcmData: makeDeterministicPCM(chunkIndex: 200 + idx)
            )
            expectedPostRestartChunks.append(packet)
            server.broadcastAudio(packet)
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        let gotPostRestartAudio = await waitUntil(timeoutSeconds: 5.0) {
            receivedChunks.current.count == 5
        }
        #expect(gotPostRestartAudio)
        #expect(receivedChunks.current == expectedPostRestartChunks)

        // Verify UDP clock sync also re-locks on the restarted server's new UDP port.
        let clockRelocked = await waitUntil(timeoutSeconds: 6.0) {
            client.clockSynchronizer.snapshot().isSynced
        }
        #expect(clockRelocked)
    }

    @Test("5. Clean disconnect suppresses reconnect and notifies server")
    func cleanDisconnectDoesNotReconnect() async throws {
        let master = PeerIdentity(
            name: "Master Clean",
            deviceClass: .macBookPro,
            modelIdentifier: "Mac16,6",
            isMaster: true
        )
        let clientIdentity = PeerIdentity(
            name: "Leaving Air",
            deviceClass: .macBookAir,
            modelIdentifier: "Mac15,12",
            isMaster: false
        )

        let server = MeshServer()
        let client = MeshClient(localIdentity: clientIdentity)
        client.autoReconnect = true
        defer {
            client.disconnect()
            server.stop()
        }

        let disconnectedPeers = LockedBox<[PeerIdentity]>([])
        server.onPeerDisconnected = { peer in
            disconnectedPeers.withLock { $0.append(peer) }
        }

        let willReconnectCount = LockedBox<Int>(0)
        client.onWillReconnect = { _, _ in
            willReconnectCount.withLock { $0 += 1 }
        }

        let ports = try await server.start(
            masterIdentity: master,
            tcpPort: 0,
            udpPort: 0,
            advertiseBonjour: false
        )

        client.connect(host: "127.0.0.1", port: ports.tcpPort)

        let connected = await waitUntil(timeoutSeconds: 5.0) {
            client.state == .connected(master) && server.connectedPeers() == [clientIdentity]
        }
        #expect(connected)

        // Explicit disconnect must cleanly notify server and NOT schedule reconnect.
        client.disconnect()

        let cleanlyDisconnected = await waitUntil(timeoutSeconds: 5.0) {
            client.state == .disconnected &&
                disconnectedPeers.current.contains(clientIdentity) &&
                server.connectedPeers().isEmpty
        }
        #expect(cleanlyDisconnected)

        // Wait longer than initial 0.5s reconnect backoff to confirm no reconnect fires.
        try await Task.sleep(nanoseconds: 800_000_000)
        #expect(willReconnectCount.current == 0)
        #expect(client.state == .disconnected)
        #expect(server.connectedPeers().isEmpty)
    }

    @Test("6. Backoff schedule and local IPv4 address filtering")
    func backoffScheduleAndLocalIPFiltering() {
        #expect(MeshClient.backoffDelay(forAttempt: 1) == 0.5)
        #expect(MeshClient.backoffDelay(forAttempt: 2) == 1.0)
        #expect(MeshClient.backoffDelay(forAttempt: 3) == 2.0)
        #expect(MeshClient.backoffDelay(forAttempt: 4) == 2.0)
        #expect(MeshClient.backoffDelay(forAttempt: 10) == 2.0)

        let ips = MeshServer.localIPAddresses()
        for ip in ips {
            #expect(!ip.hasPrefix("127."))
            #expect(!ip.hasPrefix("169.254."))
            #expect(ip.split(separator: ".").count == 4)
        }
    }

    @Test("7. Duplicate peer.id rapid reconnect never fires spurious disconnect after connect")
    func duplicatePeerIdReconnectOrdering() async throws {
        enum PeerEvent: Equatable, Sendable {
            case connected(UUID)
            case disconnected(UUID)
        }

        let master = PeerIdentity(
            name: "Master Dedup",
            deviceClass: .macBookPro,
            modelIdentifier: "Mac16,6",
            isMaster: true
        )
        let sharedPeerId = UUID()
        let peerIdentity = PeerIdentity(
            id: sharedPeerId,
            name: "Flapping Air",
            deviceClass: .macBookAir,
            modelIdentifier: "Mac15,12",
            isMaster: false
        )

        let server = MeshServer()
        var clientsToCleanup: [MeshClient] = []
        defer {
            for c in clientsToCleanup { c.disconnect() }
            server.stop()
        }

        let events = LockedBox<[PeerEvent]>([])
        server.onPeerConnected = { connected in
            events.withLock { $0.append(.connected(connected.id)) }
        }
        server.onPeerDisconnected = { peer in
            events.withLock { $0.append(.disconnected(peer.id)) }
        }

        let ports = try await server.start(
            masterIdentity: master,
            tcpPort: 0,
            udpPort: 0,
            advertiseBonjour: false
        )

        // Initial client connects.
        let firstClient = MeshClient(localIdentity: peerIdentity)
        firstClient.autoReconnect = false
        clientsToCleanup.append(firstClient)
        firstClient.connect(host: "127.0.0.1", port: ports.tcpPort)

        let initialReady = await waitUntil(timeoutSeconds: 5.0) {
            firstClient.state == .connected(master) && events.current == [.connected(sharedPeerId)]
        }
        #expect(initialReady)

        // Rapidly replace the session 5 times with the EXACT same peer.id — alternating between
        // simultaneous old-disconnect + new-connect races and silent takeover while old socket is open.
        var activeClient = firstClient
        for round in 1...5 {
            let previousClient = activeClient
            let replacementClient = MeshClient(localIdentity: peerIdentity)
            replacementClient.autoReconnect = false
            clientsToCleanup.append(replacementClient)

            let expectedEventCount = 1 + round * 2

            if round % 2 == 0 {
                // Race old disconnect right alongside new connect.
                previousClient.disconnect()
                replacementClient.connect(host: "127.0.0.1", port: ports.tcpPort)
            } else {
                // Connect new session while old session is still open on the server.
                replacementClient.connect(host: "127.0.0.1", port: ports.tcpPort)
            }

            let replaced = await waitUntil(timeoutSeconds: 5.0) {
                replacementClient.state == .connected(master) &&
                    events.current.count == expectedEventCount &&
                    events.current.last == .connected(sharedPeerId)
            }
            #expect(replaced)
            #expect(server.connectedPeers() == [peerIdentity])
            activeClient = replacementClient
        }

        // Wait briefly to confirm no delayed spurious disconnect arrives from any replaced session.
        try await Task.sleep(nanoseconds: 250_000_000)

        let finalEvents = events.current
        #expect(finalEvents.count == 11)
        #expect(finalEvents.last == .connected(sharedPeerId))
        for idx in stride(from: 0, to: finalEvents.count, by: 2) {
            #expect(finalEvents[idx] == .connected(sharedPeerId))
        }
        for idx in stride(from: 1, to: finalEvents.count, by: 2) {
            #expect(finalEvents[idx] == .disconnected(sharedPeerId))
        }
        #expect(server.connectedPeers() == [peerIdentity])

        // Verify audio still flows to the latest surviving session.
        let receivedChunks = LockedBox<[AudioChunkPacket]>([])
        activeClient.onAudioChunk = { chunk in
            receivedChunks.withLock { $0.append(chunk) }
        }
        let packet = try AudioChunkPacket(
            seq: 999,
            serverPlayTimeNs: MonotonicClock.nowNs() + 300_000_000,
            pcmData: makeDeterministicPCM(chunkIndex: 999)
        )
        server.broadcastAudio(packet)

        let delivered = await waitUntil(timeoutSeconds: 5.0) {
            receivedChunks.current == [packet]
        }
        #expect(delivered)
    }

    @Test("8. Slow-client backpressure drops audio for stalled peer without blocking healthy peer")
    func slowClientBackpressureIsolation() async throws {
        let master = PeerIdentity(
            name: "Master Backpressure",
            deviceClass: .macBookPro,
            modelIdentifier: "Mac16,6",
            isMaster: true
        )
        let healthyPeer = PeerIdentity(
            name: "Healthy Air",
            deviceClass: .macBookAir,
            modelIdentifier: "Mac15,12",
            isMaster: false
        )
        let slowPeer = PeerIdentity(
            name: "Stalled Air",
            deviceClass: .macBookAir,
            modelIdentifier: "Mac15,13",
            isMaster: false
        )

        let server = MeshServer(maxPendingAudioChunks: 2)
        let healthyClient = MeshClient(localIdentity: healthyPeer)
        healthyClient.autoReconnect = false

        let rawQueue = DispatchQueue(label: "com.meshaudio.test.slowclient")
        var slowConnection: NWConnection?
        defer {
            slowConnection?.cancel()
            healthyClient.disconnect()
            server.stop()
        }

        let healthyChunks = LockedBox<Int>(0)
        healthyClient.onAudioChunk = { _ in
            healthyChunks.withLock { $0 += 1 }
        }
        let healthyConfigs = LockedBox<[ConfigUpdateMessage]>([])
        healthyClient.onConfigUpdate = { cfg in
            healthyConfigs.withLock { $0.append(cfg) }
        }

        let ports = try await server.start(
            masterIdentity: master,
            tcpPort: 0,
            udpPort: 0,
            advertiseBonjour: false
        )

        // Connect healthy client.
        healthyClient.connect(host: "127.0.0.1", port: ports.tcpPort)

        // Connect raw TCP socket for slow client: send Hello, then NEVER call receive()
        // so its TCP receive window fills to zero and triggers server-side audio backpressure.
        let slowHello = try WireCodec.encodeHello(
            HelloMessage(peer: slowPeer, protocolVersion: AudioConstants.protocolVersion, udpClockPort: nil)
        )
        let conn = NWConnection(
            host: NWEndpoint.Host("127.0.0.1"),
            port: NWEndpoint.Port(rawValue: ports.tcpPort)!,
            using: .tcp
        )
        slowConnection = conn
        conn.stateUpdateHandler = { state in
            if case .ready = state {
                conn.send(content: slowHello, completion: .contentProcessed { _ in })
            }
        }
        conn.start(queue: rawQueue)

        let bothConnected = await waitUntil(timeoutSeconds: 5.0) {
            healthyClient.state == .connected(master) && server.connectedPeers().count == 2
        }
        #expect(bothConnected)

        // Blast enough audio frames (~2 MB) to overflow loopback socket buffers on the unread slow socket
        // while pacing just enough (1 ms every 4 chunks) that healthyClient keeps draining cleanly.
        let baseTimeNs = MonotonicClock.nowNs() + 400_000_000
        let totalChunks = 1_100
        for idx in 0..<totalChunks {
            let packet = try AudioChunkPacket(
                seq: UInt64(idx + 1),
                serverPlayTimeNs: baseTimeNs + UInt64(idx) * 10_000_000,
                pcmData: makeDeterministicPCM(chunkIndex: idx)
            )
            server.broadcastAudio(packet)
            if idx % 8 == 0 {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
        }

        let observedBackpressure = await waitUntil(timeoutSeconds: 5.0) {
            server.droppedAudioChunkCount(for: slowPeer.id) > 0 && healthyChunks.current >= 900
        }
        #expect(observedBackpressure)
        #expect(server.droppedAudioChunkCount(for: slowPeer.id) > 0)

        // Confirm healthy client still receives control messages immediately with zero head-of-line blocking.
        let testConfig = ConfigUpdateMessage(
            speakerConfig: SpeakerConfig(role: .right, hpfEnabled: true, crossoverHz: 150),
            masterGainDb: -2.0
        )
        server.sendConfig(testConfig, to: healthyPeer.id)

        let gotConfig = await waitUntil(timeoutSeconds: 5.0) {
            healthyConfigs.current.last == testConfig
        }
        #expect(gotConfig)
    }

    @Test("9. Live client switch between servers and invalid port rejection")
    func liveClientSwitchAndInvalidPort() async throws {
        // Port 0 must be rejected as an invalid client target.
        #expect(throws: MeshClientError.self) {
            _ = try MeshTarget.hostPort(host: "127.0.0.1", port: 0).makeNWEndpoint()
        }

        let masterA = PeerIdentity(
            name: "Master A",
            deviceClass: .macBookPro,
            modelIdentifier: "Mac16,6",
            isMaster: true
        )
        let masterB = PeerIdentity(
            name: "Master B",
            deviceClass: .macBookPro,
            modelIdentifier: "Mac16,6",
            isMaster: true
        )
        let clientIdentity = PeerIdentity(
            name: "Roaming Air",
            deviceClass: .macBookAir,
            modelIdentifier: "Mac15,12",
            isMaster: false
        )

        let serverA = MeshServer()
        let serverB = MeshServer()
        let client = MeshClient(localIdentity: clientIdentity)
        defer {
            client.disconnect()
            serverA.stop()
            serverB.stop()
        }

        let portsA = try await serverA.start(
            masterIdentity: masterA,
            tcpPort: 0,
            udpPort: 0,
            advertiseBonjour: false
        )
        let portsB = try await serverB.start(
            masterIdentity: masterB,
            tcpPort: 0,
            udpPort: 0,
            advertiseBonjour: false
        )

        // Starting an already-running server must throw alreadyRunning.
        do {
            _ = try await serverA.start(masterIdentity: masterA, tcpPort: 0, udpPort: 0, advertiseBonjour: false)
            Issue.record("Expected MeshServerError.alreadyRunning")
        } catch let err as MeshServerError {
            if case .alreadyRunning = err {
                // expected
            } else {
                Issue.record("Unexpected MeshServerError: \(err)")
            }
        }

        client.connect(host: "127.0.0.1", port: portsA.tcpPort)
        let connectedA = await waitUntil(timeoutSeconds: 5.0) {
            client.state == .connected(masterA) &&
                serverA.connectedPeers() == [clientIdentity] &&
                client.clockSynchronizer.snapshot().isSynced
        }
        #expect(connectedA)

        // Switch directly to Master B WITHOUT calling disconnect() first.
        let receivedFromB = LockedBox<[AudioChunkPacket]>([])
        client.onAudioChunk = { chunk in
            receivedFromB.withLock { $0.append(chunk) }
        }
        client.connect(host: "127.0.0.1", port: portsB.tcpPort)

        let switchedToB = await waitUntil(timeoutSeconds: 5.0) {
            client.state == .connected(masterB) &&
                serverA.connectedPeers().isEmpty &&
                serverB.connectedPeers() == [clientIdentity]
        }
        #expect(switchedToB)

        // Verify UDP clock re-locks on Master B and audio flows from Master B.
        let relockedB = await waitUntil(timeoutSeconds: 6.0) {
            client.clockSynchronizer.snapshot().isSynced
        }
        #expect(relockedB)

        let chunkB = try AudioChunkPacket(
            seq: 42,
            serverPlayTimeNs: MonotonicClock.nowNs() + 300_000_000,
            pcmData: makeDeterministicPCM(chunkIndex: 42)
        )
        serverB.broadcastAudio(chunkB)

        let gotChunkB = await waitUntil(timeoutSeconds: 5.0) {
            receivedFromB.current == [chunkB]
        }
        #expect(gotChunkB)
    }

    @Test("10. NetworkPathInfo never misclassifies Wi-Fi/Ethernet/Local as AWDL when awdl0 is available")
    func networkPathInfoClassification() {
        let port = NWEndpoint.Port(rawValue: 54_321)!
        let ipv4Local = NWEndpoint.hostPort(host: .ipv4(IPv4Address("192.168.1.10")!), port: port)
        let ipv4Remote = NWEndpoint.hostPort(host: .ipv4(IPv4Address("192.168.1.42")!), port: port)
        let globalV6Remote = NWEndpoint.hostPort(host: .ipv6(IPv6Address("2001:db8::42")!), port: port)
        let linkLocalV6Remote = NWEndpoint.hostPort(host: .ipv6(IPv6Address("fe80::1234:5678")!), port: port)
        let loopbackV4 = NWEndpoint.hostPort(host: .ipv4(IPv4Address("127.0.0.1")!), port: port)
        let loopbackV6 = NWEndpoint.hostPort(host: .ipv6(IPv6Address.loopback), port: port)
        let mappedLoopbackV6 = NWEndpoint.hostPort(host: .ipv6(IPv6Address("::ffff:127.0.0.1")!), port: port)
        let localhostName = NWEndpoint.hostPort(host: .name("localhost", nil), port: port)

        let awdl = NetworkPathInfo.InterfaceDescriptor(name: "awdl0", type: .other, isUsedByPath: true)
        let awdlWifiTyped = NetworkPathInfo.InterfaceDescriptor(name: "awdl0", type: .wifi, isUsedByPath: true)
        let wifi = NetworkPathInfo.InterfaceDescriptor(name: "en0", type: .wifi, isUsedByPath: true)
        let ethernet = NetworkPathInfo.InterfaceDescriptor(name: "en5", type: .wiredEthernet, isUsedByPath: true)

        // 1. IPv4 over Wi-Fi MUST return "Wi-Fi" even if awdl0 appears first in availableInterfaces
        #expect(
            NetworkPathInfo.classify(
                localEndpoint: ipv4Local,
                remoteEndpoint: ipv4Remote,
                availableInterfaces: [awdl, wifi],
                usesWiFi: true,
                usesWiredEthernet: false,
                usesLoopback: false
            ) == "Wi-Fi"
        )
        #expect(
            NetworkPathInfo.classify(
                localEndpoint: ipv4Local,
                remoteEndpoint: ipv4Remote,
                availableInterfaces: [awdlWifiTyped, wifi],
                usesWiFi: true,
                usesWiredEthernet: false,
                usesLoopback: false
            ) == "Wi-Fi"
        )

        // 2. IPv4 over Ethernet MUST return "Ethernet" even if awdl0 is listed
        #expect(
            NetworkPathInfo.classify(
                localEndpoint: ipv4Local,
                remoteEndpoint: ipv4Remote,
                availableInterfaces: [awdl, ethernet],
                usesWiFi: false,
                usesWiredEthernet: true,
                usesLoopback: false
            ) == "Ethernet"
        )

        // 3. Non-link-local IPv6 over Wi-Fi MUST return "Wi-Fi" even if awdl0 is listed
        #expect(
            NetworkPathInfo.classify(
                localEndpoint: nil,
                remoteEndpoint: globalV6Remote,
                availableInterfaces: [awdl, wifi],
                usesWiFi: true,
                usesWiredEthernet: false,
                usesLoopback: false
            ) == "Wi-Fi"
        )

        // 4. Link-local IPv6 with awdl0 as primary active interface returns "AWDL"
        #expect(
            NetworkPathInfo.classify(
                localEndpoint: nil,
                remoteEndpoint: linkLocalV6Remote,
                availableInterfaces: [awdl],
                usesWiFi: false,
                usesWiredEthernet: false,
                usesLoopback: false
            ) == "AWDL"
        )

        // 5. Link-local IPv6 with en0 as primary and awdl0 secondary returns "Wi-Fi"
        #expect(
            NetworkPathInfo.classify(
                localEndpoint: nil,
                remoteEndpoint: linkLocalV6Remote,
                availableInterfaces: [wifi, awdlWifiTyped],
                usesWiFi: true,
                usesWiredEthernet: false,
                usesLoopback: false
            ) == "Wi-Fi"
        )

        // 6. All loopback forms (IPv4, IPv6, IPv4-mapped IPv6, localhost) MUST return "Local"
        for ep in [loopbackV4, loopbackV6, mappedLoopbackV6, localhostName] {
            #expect(
                NetworkPathInfo.classify(
                    localEndpoint: nil,
                    remoteEndpoint: ep,
                    availableInterfaces: [awdl, wifi],
                    usesWiFi: true,
                    usesWiredEthernet: false,
                    usesLoopback: false
                ) == "Local"
            )
        }

        // 7. Fallback endpoint classifies loopback when path is nil
        #expect(NetworkPathInfo.interfaceLabel(from: nil, fallbackEndpoint: loopbackV4) == "Local")
        #expect(NetworkPathInfo.interfaceLabel(from: nil, fallbackEndpoint: nil) == "Other")

        // 8. Endpoint formatting
        #expect(NetworkPathInfo.formatEndpoint(ipv4Remote) == "192.168.1.42:54321")
        #expect(NetworkPathInfo.formatEndpoint(loopbackV6) == "[::1]:54321")
        #expect(NetworkPathInfo.formatEndpoint(nil) == "")
    }

    @Test("11. MeshClient disconnect synchronously resets interface label and suppresses stale encoded audio callbacks")
    func clientDisconnectResetsInterfaceAndSuppressesStaleEncodedAudio() async throws {
        let master = PeerIdentity(
            name: "Master Disconnect AAC",
            deviceClass: .macBookPro,
            modelIdentifier: "Mac16,6",
            isMaster: true
        )
        let clientIdentity = PeerIdentity(
            name: "Air Disconnect AAC",
            deviceClass: .macBookAir,
            modelIdentifier: "Mac15,12",
            isMaster: false
        )

        let server = MeshServer()
        let client = MeshClient(localIdentity: clientIdentity)
        client.autoReconnect = false
        defer {
            client.disconnect()
            server.stop()
        }

        let receivedSeqs = LockedBox<[UInt64]>([])
        client.onEncodedAudioChunk = { packet in
            receivedSeqs.withLock { $0.append(packet.seq) }
        }

        let ports = try await server.start(
            masterIdentity: master,
            tcpPort: 0,
            udpPort: 0,
            advertiseBonjour: false
        )
        client.connect(host: "127.0.0.1", port: ports.tcpPort)

        let connected = await waitUntil(timeoutSeconds: 5.0) {
            client.state == .connected(master) && client.currentInterfaceLabel() == "Local"
        }
        #expect(connected)

        // Send a valid encoded audio packet and confirm receipt.
        let sampleBatch = try EncodedAudioChunkPacket(
            seq: 1,
            serverPlayTimeNs: MonotonicClock.nowNs() + 300_000_000,
            codec: .aac256,
            sampleRate: 48_000,
            frameCount: 1024,
            packetSizes: [16],
            payloadData: Data(repeating: 0xAA, count: 16)
        )
        server.broadcastEncodedAudio(sampleBatch)
        let gotFirst = await waitUntil(timeoutSeconds: 3.0) {
            receivedSeqs.current == [1]
        }
        #expect(gotFirst)

        // Disconnect while server broadcasts additional encoded batches:
        // interface label must reset synchronously and packets sent after disconnect must never be delivered.
        client.disconnect()
        #expect(client.currentInterfaceLabel() == "Other")

        for seq in 2...12 {
            let batch = try EncodedAudioChunkPacket(
                seq: UInt64(seq),
                serverPlayTimeNs: MonotonicClock.nowNs() + 300_000_000,
                codec: .aac256,
                sampleRate: 48_000,
                frameCount: 1024,
                packetSizes: [16],
                payloadData: Data(repeating: 0xBB, count: 16)
            )
            server.broadcastEncodedAudio(batch)
        }

        let finishedDisconnect = await waitUntil(timeoutSeconds: 3.0) {
            client.state == .disconnected && server.connectedPeers().isEmpty
        }
        #expect(finishedDisconnect)
        try await Task.sleep(nanoseconds: 100_000_000)

        #expect(client.currentInterfaceLabel() == "Other")
        #expect(receivedSeqs.current == [1])

        // Reconnect and confirm interface label and encoded audio delivery recover cleanly.
        client.connect(host: "127.0.0.1", port: ports.tcpPort)
        let reconnected = await waitUntil(timeoutSeconds: 5.0) {
            client.state == .connected(master) &&
                client.currentInterfaceLabel() == "Local" &&
                server.connectedPeers() == [clientIdentity]
        }
        #expect(reconnected)

        let postReconnectBatch = try EncodedAudioChunkPacket(
            seq: 99,
            serverPlayTimeNs: MonotonicClock.nowNs() + 300_000_000,
            codec: .aac256,
            sampleRate: 48_000,
            frameCount: 1024,
            packetSizes: [16],
            payloadData: Data(repeating: 0xCC, count: 16)
        )
        server.broadcastEncodedAudio(postReconnectBatch)
        let gotPostReconnect = await waitUntil(timeoutSeconds: 3.0) {
            receivedSeqs.current == [1, 99]
        }
        #expect(gotPostReconnect)
    }

    @Test("12. DiscoveredMaster.hasAWDL defaults to false when awdlInterface is nil")
    func discoveredMasterAWDLDefaults() {
        let endpoint = NWEndpoint.service(
            name: "Master Pro",
            type: AudioConstants.bonjourServiceType,
            domain: "local.",
            interface: nil
        )
        let defaultMaster = DiscoveredMaster(
            id: "Master Pro._meshaudio._tcp.local.",
            name: "Master Pro",
            endpoint: endpoint
        )
        #expect(defaultMaster.awdlInterface == nil)
        #expect(defaultMaster.hasAWDL == false)
        #expect(defaultMaster.target == .bonjour(
            name: "Master Pro",
            type: AudioConstants.bonjourServiceType,
            domain: "local."
        ))

        let explicitNilMaster = DiscoveredMaster(
            id: "Master Pro._meshaudio._tcp.local.",
            name: "Master Pro",
            endpoint: endpoint,
            masterId: UUID(),
            udpPort: 50000,
            awdlInterface: nil
        )
        #expect(explicitNilMaster.awdlInterface == nil)
        #expect(explicitNilMaster.hasAWDL == false)
    }

    @Test("13. MeshClient.preferAWDL defaults to true, toggles cleanly, and connects with default preferredInterface")
    func clientPreferAWDLPropertyAndLocalhostConnect() async throws {
        let master = PeerIdentity(
            name: "Master AWDL Toggle",
            deviceClass: .macBookPro,
            modelIdentifier: "Mac16,6",
            isMaster: true
        )
        let clientIdentity = PeerIdentity(
            name: "Air AWDL Toggle",
            deviceClass: .macBookAir,
            modelIdentifier: "Mac15,12",
            isMaster: false
        )

        let server = MeshServer()
        let client = MeshClient(localIdentity: clientIdentity)
        defer {
            client.disconnect()
            server.stop()
        }

        #expect(MeshClient.awdlHandshakeTimeoutSeconds == 4.0)
        #expect(client.preferAWDL == true)

        client.preferAWDL = false
        #expect(client.preferAWDL == false)

        client.preferAWDL = true
        #expect(client.preferAWDL == true)

        let ports = try await server.start(
            masterIdentity: master,
            tcpPort: 0,
            udpPort: 0,
            advertiseBonjour: false
        )

        // Verify backward-compatible `connect(to:)` and explicit `preferredInterface: nil`.
        client.connect(to: .hostPort(host: "127.0.0.1", port: ports.tcpPort))
        let connectedDefault = await waitUntil(timeoutSeconds: 5.0) {
            client.state == .connected(master)
        }
        #expect(connectedDefault)

        client.disconnect()
        let disconnected = await waitUntil(timeoutSeconds: 3.0) {
            client.state == .disconnected
        }
        #expect(disconnected)

        client.preferAWDL = false
        client.connect(to: .hostPort(host: "127.0.0.1", port: ports.tcpPort), preferredInterface: nil)
        let connectedExplicitNil = await waitUntil(timeoutSeconds: 5.0) {
            client.state == .connected(master)
        }
        #expect(connectedExplicitNil)
    }

    @Test("14. MeshBrowser.mergeDiscoveredMasters preserves TXT metadata and AWDL interface regardless of arrival order")
    func browserDeduplicationPreservesMetadataAndAWDL() async {
        // Grab a real NWInterface from NWPathMonitor (if any interface is active on the test host)
        // so we can exercise non-nil awdlInterface merging and DiscoveredMaster.hasAWDL == true.
        let ifaceBox = LockedBox<NWInterface?>(nil)
        let monitor = NWPathMonitor()
        let monitorQueue = DispatchQueue(label: "com.meshaudio.test.pathmonitor")
        monitor.pathUpdateHandler = { path in
            if let first = path.availableInterfaces.first {
                ifaceBox.withLock {
                    if $0 == nil { $0 = first }
                }
            }
        }
        monitor.start(queue: monitorQueue)
        _ = await waitUntil(timeoutSeconds: 1.0) { ifaceBox.current != nil }
        monitor.cancel()

        let sampleInterface = ifaceBox.current
        let expectedMasterId = UUID()
        let expectedUDPPort: UInt16 = 54_321
        let serviceEndpoint = NWEndpoint.service(
            name: "Studio Master",
            type: AudioConstants.bonjourServiceType,
            domain: "local.",
            interface: nil
        )
        let id = "Studio Master.\(AudioConstants.bonjourServiceType).local."

        let wifiResultWithMetadata = DiscoveredMaster(
            id: id,
            name: "Studio Master",
            endpoint: serviceEndpoint,
            masterId: expectedMasterId,
            udpPort: expectedUDPPort,
            awdlInterface: nil
        )
        let awdlResultWithoutMetadata = DiscoveredMaster(
            id: id,
            name: "Studio Master",
            endpoint: serviceEndpoint,
            masterId: nil,
            udpPort: nil,
            awdlInterface: sampleInterface
        )

        // Order A: Wi-Fi TXT record arrives first, then AWDL result without TXT metadata.
        let mergedOrderA = MeshBrowser.mergeDiscoveredMasters([wifiResultWithMetadata, awdlResultWithoutMetadata])
        // Order B: AWDL result arrives first, then Wi-Fi TXT record.
        let mergedOrderB = MeshBrowser.mergeDiscoveredMasters([awdlResultWithoutMetadata, wifiResultWithMetadata])

        #expect(mergedOrderA.count == 1)
        #expect(mergedOrderB.count == 1)
        #expect(mergedOrderA == mergedOrderB)

        let merged = mergedOrderA[0]
        #expect(merged.id == id)
        #expect(merged.masterId == expectedMasterId)
        #expect(merged.udpPort == expectedUDPPort)
        #expect(merged.awdlInterface == sampleInterface)
        #expect(merged.hasAWDL == (sampleInterface != nil))

        // Split TXT metadata across two records (masterId on one, udpPort on the other).
        let partialIdOnly = DiscoveredMaster(
            id: id,
            name: "Studio Master",
            endpoint: serviceEndpoint,
            masterId: expectedMasterId,
            udpPort: nil,
            awdlInterface: nil
        )
        let partialPortAndIface = DiscoveredMaster(
            id: id,
            name: "Studio Master",
            endpoint: serviceEndpoint,
            masterId: nil,
            udpPort: expectedUDPPort,
            awdlInterface: sampleInterface
        )
        let mergedSplitA = MeshBrowser.mergeDiscoveredMasters([partialIdOnly, partialPortAndIface])
        let mergedSplitB = MeshBrowser.mergeDiscoveredMasters([partialPortAndIface, partialIdOnly])
        #expect(mergedSplitA == mergedSplitB)
        #expect(mergedSplitA.first?.masterId == expectedMasterId)
        #expect(mergedSplitA.first?.udpPort == expectedUDPPort)
        #expect(mergedSplitA.first?.awdlInterface == sampleInterface)
    }

    @Test("15. MeshClient AWDL-first pinning and fast Auto fallback state machine")
    func clientAWDLFirstAndFallbackStateMachine() {
        let bonjourTarget = MeshTarget.bonjour(
            name: "Studio Master",
            type: AudioConstants.bonjourServiceType,
            domain: "local."
        )
        let hostTarget = MeshTarget.hostPort(host: "192.168.1.50", port: 50_000)

        // 1. Pinning rules: only Bonjour + preferAWDL + usePreferredInterfaceOnAttempt + non-nil interface.
        #expect(MeshClient.shouldPinPreferredInterface(
            target: bonjourTarget,
            preferAWDL: true,
            usePreferredInterfaceOnAttempt: true,
            hasPreferredInterface: true
        ) == true)
        #expect(MeshClient.shouldPinPreferredInterface(
            target: hostTarget,
            preferAWDL: true,
            usePreferredInterfaceOnAttempt: true,
            hasPreferredInterface: true
        ) == false)
        #expect(MeshClient.shouldPinPreferredInterface(
            target: bonjourTarget,
            preferAWDL: false,
            usePreferredInterfaceOnAttempt: true,
            hasPreferredInterface: true
        ) == false)
        #expect(MeshClient.shouldPinPreferredInterface(
            target: bonjourTarget,
            preferAWDL: true,
            usePreferredInterfaceOnAttempt: false,
            hasPreferredInterface: true
        ) == false)
        #expect(MeshClient.shouldPinPreferredInterface(
            target: bonjourTarget,
            preferAWDL: true,
            usePreferredInterfaceOnAttempt: true,
            hasPreferredInterface: false
        ) == false)

        // 2. Direct AWDL fails before handshake (e.g. 4.0 s timeout or immediate .failed):
        // must flip off preferred interface and schedule fast 0.25 s fallback to Auto (AWDL + Wi-Fi).
        let initialFailDecision = MeshClient.resolvePreferredInterfaceDisconnect(
            usedPreferredInterface: true,
            wasConnected: false,
            nextAttempt: 1,
            preferAWDL: true,
            hasPreferredInterface: true,
            currentUsePreferredInterface: true
        )
        #expect(initialFailDecision.nextUsePreferredInterface == false)
        #expect(initialFailDecision.fastFallbackToAuto == true)
        #expect(initialFailDecision.backoffSeconds == MeshClient.awdlFallbackDelaySeconds)
        #expect(initialFailDecision.backoffSeconds == 0.25)

        // Next attempt runs in Auto mode (does not pin AWDL).
        #expect(MeshClient.shouldPinPreferredInterface(
            target: bonjourTarget,
            preferAWDL: true,
            usePreferredInterfaceOnAttempt: initialFailDecision.nextUsePreferredInterface,
            hasPreferredInterface: true
        ) == false)

        // 3. Direct AWDL succeeded earlier and later dropped: retry AWDL once on attempt 1 with normal backoff.
        let postConnectedDrop = MeshClient.resolvePreferredInterfaceDisconnect(
            usedPreferredInterface: true,
            wasConnected: true,
            nextAttempt: 1,
            preferAWDL: true,
            hasPreferredInterface: true,
            currentUsePreferredInterface: true
        )
        #expect(postConnectedDrop.nextUsePreferredInterface == true)
        #expect(postConnectedDrop.fastFallbackToAuto == false)
        #expect(postConnectedDrop.backoffSeconds == 0.5)

        // If that attempt 1 AWDL retry fails before handshake, immediately fall back to Auto in 0.25 s.
        let retryAWDLFailed = MeshClient.resolvePreferredInterfaceDisconnect(
            usedPreferredInterface: true,
            wasConnected: false,
            nextAttempt: 2,
            preferAWDL: true,
            hasPreferredInterface: true,
            currentUsePreferredInterface: true
        )
        #expect(retryAWDLFailed.nextUsePreferredInterface == false)
        #expect(retryAWDLFailed.fastFallbackToAuto == true)
        #expect(retryAWDLFailed.backoffSeconds == 0.25)

        // 4. If user disabled preferAWDL while connected over AWDL and link drops, attempt 1 switches to Auto.
        let disabledMidSessionDrop = MeshClient.resolvePreferredInterfaceDisconnect(
            usedPreferredInterface: true,
            wasConnected: true,
            nextAttempt: 1,
            preferAWDL: false,
            hasPreferredInterface: true,
            currentUsePreferredInterface: true
        )
        #expect(disabledMidSessionDrop.nextUsePreferredInterface == false)
        #expect(disabledMidSessionDrop.fastFallbackToAuto == false)
        #expect(disabledMidSessionDrop.backoffSeconds == 0.5)

        // 5. Auto-mode failure uses standard exponential backoff without fast fallback.
        let autoFail = MeshClient.resolvePreferredInterfaceDisconnect(
            usedPreferredInterface: false,
            wasConnected: false,
            nextAttempt: 2,
            preferAWDL: true,
            hasPreferredInterface: true,
            currentUsePreferredInterface: false
        )
        #expect(autoFail.nextUsePreferredInterface == false)
        #expect(autoFail.fastFallbackToAuto == false)
        #expect(autoFail.backoffSeconds == 1.0)
    }
}
