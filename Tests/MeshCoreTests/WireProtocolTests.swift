import Foundation
import Testing
@testable import MeshCore

@Suite("WireProtocol")
struct WireProtocolTests {

    // MARK: - TCP Roundtrip Tests

    @Test("AudioChunkPacket TCP roundtrip")
    func audioChunkRoundtrip() throws {
        var pcm = Data(count: AudioConstants.chunkBytes)
        for i in 0..<pcm.count {
            pcm[i] = UInt8(i & 0xFF)
        }
        let packet = try AudioChunkPacket(
            seq: 0x0102_0304_0506_0708,
            serverPlayTimeNs: 987_654_321_012_345,
            frameCount: UInt32(AudioConstants.chunkFrames),
            pcmData: pcm
        )

        let framed = try WireCodec.encodeAudioChunk(packet)
        #expect(framed.count == WireFrame.headerSize + AudioChunkPacket.headerSize + AudioConstants.chunkBytes)
        #expect(framed[0] == WirePacketType.audioChunk.rawValue)
        // Outer frame payload length = 20 + 1920 = 1940 = 0x00000794 (big-endian)
        #expect(Array(framed[1..<5]) == [0x00, 0x00, 0x07, 0x94])
        // Inner AudioChunkPacket header big-endian bytes: seq, serverPlayTimeNs, frameCount (480 = 0x000001E0)
        #expect(Array(framed[5..<13]) == [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        #expect(Array(framed[21..<25]) == [0x00, 0x00, 0x01, 0xE0])

        var parser = TCPFrameParser()
        let frames = try parser.append(framed)
        #expect(frames.count == 1)
        #expect(parser.bufferedByteCount == 0)

        let decoded = try WireCodec.decodeAudioChunk(frames[0].payload)
        #expect(decoded == packet)

        let message = try WireCodec.decodeFrame(frames[0])
        #expect(message == .audioChunk(packet))
    }

    @Test("HelloMessage TCP roundtrip")
    func helloMessageRoundtrip() throws {
        let peer = PeerIdentity(
            id: UUID(),
            name: "MacBook Pro M4",
            deviceClass: .macBookPro,
            modelIdentifier: "Mac16,7",
            isMaster: true
        )
        let hello = HelloMessage(
            peer: peer,
            protocolVersion: AudioConstants.protocolVersion,
            udpClockPort: 54321
        )

        let framed = try WireCodec.encodeHello(hello)
        var parser = TCPFrameParser()
        let frames = try parser.append(framed)
        #expect(frames.count == 1)
        #expect(frames[0].type == .hello)

        let decoded = try WireCodec.decodeHello(frames[0].payload)
        #expect(decoded == hello)
        #expect(try WireCodec.decodeFrame(frames[0]) == .hello(hello))
    }

    @Test("ConfigUpdateMessage TCP roundtrip")
    func configUpdateRoundtrip() throws {
        let config = SpeakerConfig(
            role: .subCenter,
            hpfEnabled: false,
            crossoverHz: 150.0,
            gainDb: -3.5,
            delayOffsetMs: 4.25,
            muted: false
        )
        let update = ConfigUpdateMessage(
            speakerConfig: config,
            masterGainDb: -6.0,
            masterMuted: false,
            targetLatencyMs: LatencyMode.video.targetLatencyMs,
            testClickServerTimeNs: 42_000_000_000
        )

        let framed = try WireCodec.encodeConfigUpdate(update)
        var parser = TCPFrameParser()
        let frames = try parser.append(framed)
        #expect(frames.count == 1)
        #expect(frames[0].type == .configUpdate)

        let decoded = try WireCodec.decodeConfigUpdate(frames[0].payload)
        #expect(decoded == update)
        #expect(try WireCodec.decodeFrame(frames[0]) == .configUpdate(update))
    }

    @Test("ClientTelemetry TCP roundtrip")
    func clientTelemetryRoundtrip() throws {
        let telemetry = ClientTelemetry(
            localMuted: true,
            bufferFillMs: 348.5,
            driftPpm: -12.4,
            rttMs: 2.8,
            jitterMs: 0.45,
            clockSynced: true,
            underrunCount: 3
        )

        let framed = try WireCodec.encodeClientStatus(telemetry)
        var parser = TCPFrameParser()
        let frames = try parser.append(framed)
        #expect(frames.count == 1)
        #expect(frames[0].type == .clientStatus)

        let decoded = try WireCodec.decodeClientStatus(frames[0].payload)
        #expect(decoded == telemetry)
        #expect(try WireCodec.decodeFrame(frames[0]) == .clientStatus(telemetry))
    }

    @Test("Heartbeat TCP roundtrip")
    func heartbeatRoundtrip() throws {
        let framed = WireCodec.encodeHeartbeat()
        #expect(framed == Data([0x05, 0x00, 0x00, 0x00, 0x00]))

        var parser = TCPFrameParser()
        let frames = try parser.append(framed)
        #expect(frames.count == 1)
        #expect(frames[0].type == .heartbeat)
        #expect(frames[0].payload.isEmpty)
        #expect(try WireCodec.decodeFrame(frames[0]) == .heartbeat)
    }

    // MARK: - Fragmentation & Coalescing Tests

    @Test("Byte-by-byte fragmented TCP parsing")
    func byteByByteFragmentedTCPParsing() throws {
        let hello = HelloMessage(
            peer: PeerIdentity(
                name: "Air Left",
                deviceClass: .macBookAir,
                modelIdentifier: "Mac15,12",
                isMaster: false
            ),
            udpClockPort: nil
        )
        let audio = try AudioChunkPacket(
            seq: 77,
            serverPlayTimeNs: 123_456_789,
            pcmData: Data(repeating: 0x5A, count: 40)
        )

        var stream = Data()
        stream.append(try WireCodec.encodeHello(hello))
        stream.append(WireCodec.encodeHeartbeat())
        stream.append(try WireCodec.encodeAudioChunk(audio))

        var parser = TCPFrameParser()
        var received: [WireFrame] = []

        for byte in stream {
            let chunkFrames = try parser.append(Data([byte]))
            received.append(contentsOf: chunkFrames)
        }

        #expect(received.count == 3)
        #expect(parser.bufferedByteCount == 0)
        #expect(try WireCodec.decodeFrame(received[0]) == .hello(hello))
        #expect(try WireCodec.decodeFrame(received[1]) == .heartbeat)
        #expect(try WireCodec.decodeFrame(received[2]) == .audioChunk(audio))
    }

    @Test("Coalesced and partial TCP stream parsing")
    func coalescedAndPartialTCPStreamParsing() throws {
        let f1 = WireCodec.encodeHeartbeat()
        let f2 = try WireCodec.encodeClientStatus(ClientTelemetry(bufferFillMs: 100.0, clockSynced: true))
        let f3 = try WireCodec.encodeAudioChunk(
            try AudioChunkPacket(seq: 1, serverPlayTimeNs: 999, pcmData: Data(repeating: 0x11, count: 16))
        )

        var combined = Data()
        combined.append(f1)
        combined.append(f2)
        combined.append(f3)

        // Split midway through the third frame
        let splitPoint = f1.count + f2.count + 7
        let part1 = combined.subdata(in: 0..<splitPoint)
        let part2 = combined.subdata(in: splitPoint..<combined.count)

        var parser = TCPFrameParser()
        let firstBatch = try parser.append(part1)
        #expect(firstBatch.count == 2)
        #expect(firstBatch[0].type == .heartbeat)
        #expect(firstBatch[1].type == .clientStatus)
        #expect(parser.bufferedByteCount == 7)

        let secondBatch = try parser.append(part2)
        #expect(secondBatch.count == 1)
        #expect(secondBatch[0].type == .audioChunk)
        #expect(parser.bufferedByteCount == 0)
    }

    @Test("Data slices with non-zero startIndex decode cleanly")
    func dataSliceWithNonZeroStartIndex() throws {
        let audio = try AudioChunkPacket(seq: 5, serverPlayTimeNs: 555, pcmData: Data([1, 2, 3, 4, 5, 6, 7, 8]))
        let rawAudio = audio.encode()
        let prefixed = Data([0xFF, 0xEE, 0xDD]) + rawAudio
        let slice = prefixed[3..<prefixed.endIndex]
        #expect(slice.startIndex == 3)

        let decodedAudio = try AudioChunkPacket.decode(slice)
        #expect(decodedAudio == audio)

        let udp = UDPClockPacket(seq: 9, t1ClientSendNs: 100, t2ServerRecvNs: 200, t3ServerSendNs: 205)
        let udpPrefixed = Data([0xAA, 0xBB]) + udp.encode()
        let udpSlice = udpPrefixed[2..<udpPrefixed.endIndex]
        #expect(udpSlice.startIndex == 2)
        #expect(UDPClockPacket.decode(udpSlice) == udp)
    }

    // MARK: - Error & Guard Tests

    @Test("Rejects unknown TCP packet type and recovers cleanly for subsequent frames")
    func rejectsUnknownPacketType() throws {
        var parser = TCPFrameParser()
        let malformed = Data([0x99, 0x00, 0x00, 0x00, 0x00])
        #expect(throws: WireProtocolError.unknownPacketType(0x99)) {
            _ = try parser.append(malformed)
        }
        #expect(parser.bufferedByteCount == 0)

        // Parser should be cleanly reusable after reset on error
        let validFrames = try parser.append(WireCodec.encodeHeartbeat())
        #expect(validFrames.count == 1)
        #expect(validFrames[0].type == .heartbeat)
        #expect(parser.bufferedByteCount == 0)
    }

    @Test("Rejects oversized frame header immediately even when header is split")
    func rejectsOversizedFrameHeaderImmediately() throws {
        var parser = TCPFrameParser(maxFramePayloadSize: 1024)
        // Header claims payload of 2048 bytes (0x00000800), split across two appends
        let part1 = Data([WirePacketType.audioChunk.rawValue, 0x00, 0x00])
        let part2 = Data([0x08, 0x00])

        let initial = try parser.append(part1)
        #expect(initial.isEmpty)
        #expect(parser.bufferedByteCount == 3)

        #expect(throws: WireProtocolError.frameTooLarge(2048)) {
            _ = try parser.append(part2)
        }
        #expect(parser.bufferedByteCount == 0)

        // Clean recovery after oversized frame error
        let validFrames = try parser.append(WireCodec.encodeHeartbeat())
        #expect(validFrames.count == 1)
        #expect(validFrames[0].type == .heartbeat)
    }

    @Test("Rejects non-empty heartbeat payload")
    func rejectsNonEmptyHeartbeatPayload() throws {
        let malformedHeartbeat = try WireCodec.encodeFrame(type: .heartbeat, payload: Data([0x01, 0x02]))
        var parser = TCPFrameParser()
        let frames = try parser.append(malformedHeartbeat)
        #expect(frames.count == 1)
        #expect(frames[0].type == .heartbeat)

        #expect(throws: WireProtocolError.invalidPayload("Heartbeat payload must be empty, got 2 bytes")) {
            _ = try WireCodec.decodeFrame(frames[0])
        }
        #expect(throws: WireProtocolError.invalidPayload("Heartbeat payload must be empty, got 1 bytes")) {
            try WireCodec.decodeHeartbeat(Data([0xFF]))
        }
    }

    @Test("TCPFrameParser handles non-zero slice input and compacts large buffers safely")
    func parserSliceAndCompaction() throws {
        let chunk = try AudioChunkPacket(
            seq: 10,
            serverPlayTimeNs: 1_000,
            pcmData: Data(repeating: 0x33, count: AudioConstants.chunkBytes)
        )
        let encodedChunk = try WireCodec.encodeAudioChunk(chunk)
        let trailing = WireCodec.encodeHeartbeat()

        // 3 full audio chunks (> 4096 bytes) + first 3 bytes of a trailing heartbeat triggers compaction
        var stream = Data()
        stream.append(encodedChunk)
        stream.append(encodedChunk)
        stream.append(encodedChunk)
        stream.append(trailing.prefix(3))

        let prefixed = Data([0xAA, 0xBB, 0xCC, 0xDD]) + stream
        let slice = prefixed[4..<prefixed.endIndex]
        #expect(slice.startIndex == 4)

        var parser = TCPFrameParser()
        let firstBatch = try parser.append(slice)
        #expect(firstBatch.count == 3)
        #expect(parser.bufferedByteCount == 3)

        let remainder = Data([0xEE]) + trailing.suffix(2)
        let secondBatch = try parser.append(remainder[1..<remainder.endIndex])
        #expect(secondBatch.count == 1)
        #expect(secondBatch[0].type == .heartbeat)
        #expect(parser.bufferedByteCount == 0)
    }

    @Test("Rejects invalid JSON payloads with WireProtocolError.invalidPayload")
    func rejectsInvalidJSONPayloads() {
        let garbage = Data("not-json".utf8)
        let helloFrame = WireFrame(type: .hello, payload: garbage)
        let configFrame = WireFrame(type: .configUpdate, payload: garbage)
        let statusFrame = WireFrame(type: .clientStatus, payload: garbage)

        for frame in [helloFrame, configFrame, statusFrame] {
            do {
                _ = try WireCodec.decodeFrame(frame)
                Issue.record("Expected invalidPayload for \(frame.type)")
            } catch WireProtocolError.invalidPayload {
                // Expected
            } catch {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }

    @Test("Rejects oversized frame on encode")
    func rejectsOversizedFrameOnEncode() {
        let largePayload = Data(count: 2048)
        #expect(throws: WireProtocolError.frameTooLarge(2048)) {
            _ = try WireFrame(type: .audioChunk, payload: largePayload).encode(maxPayloadSize: 1024)
        }
    }

    @Test("Rejects invalid AudioChunkPacket header and PCM length")
    func rejectsInvalidAudioChunkHeaderAndLength() throws {
        // Header shorter than 20 bytes
        #expect(throws: WireProtocolError.invalidAudioChunkHeader) {
            _ = try AudioChunkPacket.decode(Data(count: 19))
        }

        // Frame count mismatch in init
        #expect(throws: WireProtocolError.invalidAudioChunkLength(expected: 1920, actual: 1916)) {
            _ = try AudioChunkPacket(seq: 1, serverPlayTimeNs: 100, frameCount: 480, pcmData: Data(count: 1916))
        }

        // Unaligned PCM length in convenience init
        #expect(throws: WireProtocolError.invalidAudioChunkLength(expected: 8, actual: 10)) {
            _ = try AudioChunkPacket(seq: 1, serverPlayTimeNs: 100, pcmData: Data(count: 10))
        }

        // Craft wire payload claiming frameCount = 100 (400 bytes) with only 4 bytes attached
        var badPayload = Data(count: 24)
        badPayload[19] = 100
        #expect(throws: WireProtocolError.invalidAudioChunkLength(expected: 400, actual: 4)) {
            _ = try AudioChunkPacket.decode(badPayload)
        }

        // Craft wire payload claiming frameCount = UInt32.max
        var maxFramePayload = Data(count: 20)
        maxFramePayload[16] = 0xFF
        maxFramePayload[17] = 0xFF
        maxFramePayload[18] = 0xFF
        maxFramePayload[19] = 0xFF
        #expect(
            throws: WireProtocolError.invalidAudioChunkLength(
                expected: Int(UInt32.max) * AudioConstants.bytesPerFrame,
                actual: 0
            )
        ) {
            _ = try AudioChunkPacket.decode(maxFramePayload)
        }

        // 0-frame audio chunk is valid and roundtrips cleanly
        let emptyChunk = try AudioChunkPacket(seq: 0, serverPlayTimeNs: 0, frameCount: 0, pcmData: Data())
        #expect(try AudioChunkPacket.decode(emptyChunk.encode()) == emptyChunk)
    }

    // MARK: - UDPClockPacket Tests

    @Test("UDPClockPacket roundtrip and big-endian layout")
    func udpClockPacketRoundtripAndBigEndianLayout() {
        let packet = UDPClockPacket(
            seq: 0x0A0B_0C0D,
            t1ClientSendNs: 0x0102_0304_0506_0708,
            t2ServerRecvNs: 0x1112_1314_1516_1718,
            t3ServerSendNs: 0x2122_2324_2526_2728
        )
        let encoded = packet.encode()
        #expect(encoded.count == UDPClockPacket.packetSize)

        // Magic bytes must be ASCII "MSHC"
        #expect(Array(encoded[0..<4]) == [0x4D, 0x53, 0x48, 0x43])
        #expect(Array(encoded[4..<8]) == [0x0A, 0x0B, 0x0C, 0x0D])

        let decoded = UDPClockPacket.decode(encoded)
        #expect(decoded == packet)
    }

    @Test("UDPClockPacket rejects invalid magic and wrong length")
    func udpClockPacketRejectsInvalidMagicAndLength() {
        let valid = UDPClockPacket(seq: 1, t1ClientSendNs: 10).encode()

        var badMagic = valid
        badMagic[0] = 0x00
        #expect(UDPClockPacket.decode(badMagic) == nil)

        #expect(UDPClockPacket.decode(valid.prefix(31)) == nil)

        var tooLong = valid
        tooLong.append(0x00)
        #expect(UDPClockPacket.decode(tooLong) == nil)
    }

    // MARK: - SpeakerConfig Clamping Tests

    @Test("SpeakerConfig clamps gain, delay, and crossover on init, mutation, and decode")
    func speakerConfigClampsBounds() throws {
        var cfg = SpeakerConfig(
            role: .full,
            hpfEnabled: false,
            crossoverHz: 999.0,
            gainDb: 18.0,
            delayOffsetMs: -200.0,
            muted: false
        )
        #expect(cfg.crossoverHz == AudioConstants.maxCrossoverHz)
        #expect(cfg.gainDb == AudioConstants.maxGainDb)
        #expect(cfg.delayOffsetMs == AudioConstants.minDelayOffsetMs)

        cfg.crossoverHz = 10.0
        cfg.gainDb = -100.0
        cfg.delayOffsetMs = 500.0
        #expect(cfg.crossoverHz == AudioConstants.minCrossoverHz)
        #expect(cfg.gainDb == AudioConstants.minGainDb)
        #expect(cfg.delayOffsetMs == AudioConstants.maxDelayOffsetMs)

        let rawJSON = """
        {
          "role": "sub",
          "hpfEnabled": false,
          "crossoverHz": 500.0,
          "gainDb": 12.0,
          "delayOffsetMs": 180.0,
          "muted": false
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(SpeakerConfig.self, from: rawJSON)
        #expect(AudioConstants.minDelayOffsetMs == -100.0)
        #expect(AudioConstants.maxDelayOffsetMs == 100.0)
        #expect(decoded.crossoverHz == AudioConstants.maxCrossoverHz)
        #expect(decoded.gainDb == AudioConstants.maxGainDb)
        #expect(decoded.delayOffsetMs == AudioConstants.maxDelayOffsetMs)

        // Values inside the expanded ±100 ms range must pass through unclamped
        let inRange = SpeakerConfig(delayOffsetMs: 80.0)
        #expect(inRange.delayOffsetMs == 80.0)
        let negInRange = SpeakerConfig(delayOffsetMs: -85.5)
        #expect(negInRange.delayOffsetMs == -85.5)
    }

    @Test("SpeakerConfig sanitizes NaN and +/-Infinity to safe defaults")
    func speakerConfigSanitizesNonFiniteValues() {
        for badValue in [Double.nan, Double.infinity, -Double.infinity] {
            var cfg = SpeakerConfig(
                role: .full,
                hpfEnabled: false,
                crossoverHz: badValue,
                gainDb: badValue,
                delayOffsetMs: badValue,
                muted: false
            )
            #expect(cfg.crossoverHz == AudioConstants.defaultCrossoverHz)
            #expect(cfg.gainDb == 0.0)
            #expect(cfg.delayOffsetMs == 0.0)

            cfg.crossoverHz = 180.0
            cfg.gainDb = -4.0
            cfg.delayOffsetMs = 12.0

            cfg.crossoverHz = badValue
            cfg.gainDb = badValue
            cfg.delayOffsetMs = badValue
            #expect(cfg.crossoverHz == AudioConstants.defaultCrossoverHz)
            #expect(cfg.gainDb == 0.0)
            #expect(cfg.delayOffsetMs == 0.0)
        }
    }
}
