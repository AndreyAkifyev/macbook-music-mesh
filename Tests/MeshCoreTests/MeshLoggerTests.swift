import Foundation
import Testing
@testable import MeshCore

@Suite("MeshLogger, ProcessDiagnostics, & Stage 3 Protocol Tests")
struct MeshLoggerTests {

    @Test("In-memory ring buffer caps at 500 entries and preserves chronological order")
    func ringBufferCapsAt500Entries() {
        let logger = MeshLogger(
            maxEntries: MeshLogger.defaultMaxEntries,
            fileLoggingEnabled: false,
            osLogEnabled: false
        )

        for i in 0..<750 {
            logger.info(category: .audio, "entry-\(i)")
        }

        #expect(logger.entryCount == 500)
        let all = logger.recentEntries()
        #expect(all.count == 500)
        #expect(all.first?.message == "entry-250")
        #expect(all.last?.message == "entry-749")

        let tail = logger.recentEntries(limit: 10)
        #expect(tail.count == 10)
        #expect(tail.first?.message == "entry-740")
        #expect(tail.last?.message == "entry-749")

        logger.clear()
        #expect(logger.entryCount == 0)
        #expect(logger.recentEntries().isEmpty)
    }

    @Test("Rate-limited logging suppresses bursts and reports suppressed count on next emission")
    func rateLimitedLoggingWithSuppressedCount() {
        let logger = MeshLogger(fileLoggingEnabled: false, osLogEnabled: false)
        let originNs: UInt64 = 10_000_000_000

        // First emission always passes
        let first = logger.logRateLimited(
            key: "underrun",
            minIntervalSeconds: 2.0,
            level: .warning,
            category: .audio,
            "Jitter buffer underrun",
            nowNs: originNs
        )
        #expect(first == true)

        // Four rapid occurrences within 2 seconds are suppressed
        for step in 1...4 {
            let emitted = logger.logRateLimited(
                key: "underrun",
                minIntervalSeconds: 2.0,
                level: .warning,
                category: .audio,
                "Jitter buffer underrun",
                nowNs: originNs + UInt64(step) * 300_000_000
            )
            #expect(emitted == false)
        }

        // Independent key is NOT suppressed
        let otherKey = logger.logRateLimited(
            key: "drop",
            minIntervalSeconds: 2.0,
            level: .warning,
            category: .network,
            "Dropped chunk",
            nowNs: originNs + 500_000_000
        )
        #expect(otherKey == true)
        #expect(logger.entryCount == 2)

        // After 2.5 s, next emission succeeds and reports "(suppressed 4)"
        let resumed = logger.logRateLimited(
            key: "underrun",
            minIntervalSeconds: 2.0,
            level: .warning,
            category: .audio,
            "Jitter buffer underrun",
            nowNs: originNs + 2_500_000_000
        )
        #expect(resumed == true)

        let entries = logger.recentEntries()
        #expect(entries.count == 3)
        #expect(entries[0].message == "Jitter buffer underrun")
        #expect(entries[2].message.contains("Jitter buffer underrun"))
        #expect(entries[2].message.contains("suppressed 4"))
    }

    @Test("Rolling file logger creates and rotates log file asynchronously")
    func rollingLogFileRotation() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshLoggerTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logger = MeshLogger(
            maxEntries: 100,
            fileLoggingEnabled: true,
            osLogEnabled: false,
            logDirectoryURL: tempDir,
            maxFileSizeBytes: 1024
        )

        let payload = String(repeating: "X", count: 200)
        for i in 0..<20 {
            logger.info(category: .perf, "line-\(i) \(payload)")
        }
        logger.flushFileWrites()

        #expect(FileManager.default.fileExists(atPath: logger.logFileURL.path))
        #expect(FileManager.default.fileExists(atPath: logger.backupLogFileURL.path))

        let primaryContent = try String(contentsOf: logger.logFileURL, encoding: .utf8)
        let backupContent = try String(contentsOf: logger.backupLogFileURL, encoding: .utf8)
        #expect(!primaryContent.isEmpty)
        #expect(!backupContent.isEmpty)
    }

    @Test("ProcessDiagnostics captures finite non-negative CPU, RAM, thread count, and thermal state")
    func processDiagnosticsCapture() {
        let snapshot = ProcessDiagnostics.capture()
        #expect(snapshot.cpuUsagePercent.isFinite)
        #expect(snapshot.cpuUsagePercent >= 0.0)
        #expect(snapshot.memoryResidentMB.isFinite)
        #expect(snapshot.memoryResidentMB > 0.0)
        #expect(snapshot.threadCount > 0)

        let validThermalLabels: Set<String> = ["Норма", "Тёплый", "Горячий", "Критический"]
        #expect(validThermalLabels.contains(snapshot.thermalState))
    }

    @Test("exportDiagnosticReport contains system info, summary, and caps logs at 200 lines")
    func exportDiagnosticReportFormatting() {
        let logger = MeshLogger(fileLoggingEnabled: false, osLogEnabled: false)
        for i in 0..<250 {
            logger.info(category: .network, "diag-event-\(i)")
        }

        let report = logger.exportDiagnosticReport(extraSummary: "Codec: AAC 256 | Peers: 2")
        #expect(report.contains("MeshAudio Diagnostic Report"))
        #expect(report.contains(DeviceClass.currentModelIdentifier()))
        #expect(report.contains("Codec: AAC 256 | Peers: 2"))
        #expect(report.contains("Recent Logs (200 entries)"))
        #expect(!report.contains("diag-event-0\n"))
        #expect(report.contains("diag-event-50"))
        #expect(report.contains("diag-event-249"))
    }

    @Test("EncodedAudioChunkPacket binary and framed wire roundtrip")
    func encodedAudioChunkRoundtrip() throws {
        let p1 = Data([0xAA, 0xBB, 0xCC, 0xDD])
        let p2 = Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66])
        var combined = Data()
        combined.append(p1)
        combined.append(p2)

        let packet = try EncodedAudioChunkPacket(
            seq: 99,
            serverPlayTimeNs: 123_456_789_012,
            codec: .aac256,
            sampleRate: 48_000,
            frameCount: 2048,
            packetSizes: [UInt16(p1.count), UInt16(p2.count)],
            payloadData: combined
        )

        // Direct binary encode/decode
        let raw = packet.encode()
        #expect(raw.count == 28 + 2 * 2 + combined.count)
        let decodedDirect = try EncodedAudioChunkPacket.decode(raw)
        #expect(decodedDirect == packet)

        // Framed TCP roundtrip through WireCodec & TCPFrameParser
        let framed = try WireCodec.encodeEncodedAudioChunk(packet)
        #expect(framed[0] == WirePacketType.encodedAudioChunk.rawValue)

        var parser = TCPFrameParser()
        let frames = try parser.append(framed)
        #expect(frames.count == 1)
        #expect(frames[0].type == .encodedAudioChunk)

        let wireMessage = try WireCodec.decodeFrame(frames[0])
        #expect(wireMessage == .encodedAudioChunk(packet))
    }

    @Test("EncodedAudioChunkPacket rejects invalid packet size sums and malformed headers")
    func encodedAudioChunkValidation() throws {
        // Mismatched sum in initializer
        #expect(throws: WireProtocolError.self) {
            _ = try EncodedAudioChunkPacket(
                seq: 1,
                serverPlayTimeNs: 1000,
                codec: .aac256,
                sampleRate: 48_000,
                frameCount: 2048,
                packetSizes: [4, 6],
                payloadData: Data(repeating: 0x01, count: 9)
            )
        }

        // Empty packetSizes
        #expect(throws: WireProtocolError.self) {
            _ = try EncodedAudioChunkPacket(
                seq: 1,
                serverPlayTimeNs: 1000,
                codec: .aac256,
                sampleRate: 48_000,
                frameCount: 1024,
                packetSizes: [],
                payloadData: Data()
            )
        }

        // packetCount > 64
        #expect(throws: WireProtocolError.self) {
            _ = try EncodedAudioChunkPacket(
                seq: 1,
                serverPlayTimeNs: 1000,
                codec: .aac256,
                sampleRate: 48_000,
                frameCount: 1024,
                packetSizes: Array(repeating: 1, count: 65),
                payloadData: Data(repeating: 0x01, count: 65)
            )
        }

        // Corrupt wire bytes: wrong packet size sum
        let valid = try EncodedAudioChunkPacket(
            seq: 5,
            serverPlayTimeNs: 55_000,
            codec: .aac256,
            sampleRate: 48_000,
            frameCount: 2048,
            packetSizes: [3, 5],
            payloadData: Data(repeating: 0x42, count: 8)
        )
        var corruptedSum = valid.encode()
        // Corrupt first packet size (offset 28..29) from 3 to 4
        corruptedSum[29] = 4
        #expect(throws: WireProtocolError.self) {
            _ = try EncodedAudioChunkPacket.decode(corruptedSum)
        }

        // Corrupt wire bytes: unknown codec wireID (offset 16)
        var unknownCodec = valid.encode()
        unknownCodec[16] = 99
        #expect(throws: WireProtocolError.self) {
            _ = try EncodedAudioChunkPacket.decode(unknownCodec)
        }

        // Corrupt wire bytes: zero sampleRate (offset 20..23)
        var zeroSampleRate = valid.encode()
        zeroSampleRate[20] = 0
        zeroSampleRate[21] = 0
        zeroSampleRate[22] = 0
        zeroSampleRate[23] = 0
        #expect(throws: WireProtocolError.self) {
            _ = try EncodedAudioChunkPacket.decode(zeroSampleRate)
        }

        // Truncated header
        #expect(throws: WireProtocolError.invalidAudioChunkHeader) {
            _ = try EncodedAudioChunkPacket.decode(Data(repeating: 0, count: 10))
        }
    }

    @Test("ConfigUpdateMessage.audioCodec is backward-compatible with older payloads")
    func configUpdateAudioCodecBackwardCompatibility() throws {
        // Legacy JSON payload without `audioCodec`
        let legacyJSON = """
        {
            "speakerConfig": {
                "role": "full",
                "hpfEnabled": false,
                "crossoverHz": 140.0,
                "gainDb": 0.0,
                "delayOffsetMs": 0.0,
                "muted": false
            },
            "masterGainDb": -2.0,
            "masterMuted": false,
            "targetLatencyMs": 350
        }
        """.data(using: .utf8)!

        let decodedLegacy = try JSONDecoder().decode(ConfigUpdateMessage.self, from: legacyJSON)
        #expect(decodedLegacy.audioCodec == nil)
        #expect(decodedLegacy.targetLatencyMs == 350)

        // New payload with `audioCodec: .aac256` and weakWiFi latency (500 ms)
        let modern = ConfigUpdateMessage(
            speakerConfig: SpeakerConfig(role: .left),
            targetLatencyMs: LatencyMode.weakWiFi.targetLatencyMs,
            audioCodec: .aac256
        )
        let encoded = try JSONEncoder().encode(modern)
        let decodedModern = try JSONDecoder().decode(ConfigUpdateMessage.self, from: encoded)
        #expect(decodedModern == modern)
        #expect(decodedModern.audioCodec == .aac256)
        #expect(decodedModern.targetLatencyMs == 500)
    }

    @Test("Stage 3 model definitions: AudioCodecMode, LatencyMode.weakWiFi, PeerNetworkDiagnostics")
    func stage3ModelsMetadata() {
        #expect(AudioCodecMode.aac256.displayName == "AAC 256 (Wi-Fi)")
        #expect(AudioCodecMode.aac256.shortName == "AAC 256")
        #expect(AudioCodecMode.aac256.nominalBitrateKbps == 256)
        #expect(AudioCodecMode.aac256.wireID == 1)
        #expect(AudioCodecMode(wireID: 1) == .aac256)

        #expect(AudioCodecMode.pcm16.displayName == "PCM (Lossless)")
        #expect(AudioCodecMode.pcm16.shortName == "PCM")
        #expect(AudioCodecMode.pcm16.nominalBitrateKbps == 1536)
        #expect(AudioCodecMode.pcm16.wireID == 0)
        #expect(AudioCodecMode(wireID: 0) == .pcm16)
        #expect(AudioCodecMode(wireID: 255) == nil)

        #expect(LatencyMode.video.targetLatencyMs == 100)
        #expect(LatencyMode.video.displayName == "Видео (100 мс)")
        #expect(LatencyMode.music.targetLatencyMs == 350)
        #expect(LatencyMode.music.displayName == "Музыка (350 мс)")
        #expect(LatencyMode.weakWiFi.targetLatencyMs == 500)
        #expect(LatencyMode.weakWiFi.displayName == "Слабый Wi-Fi (500 мс)")

        let peerId = UUID()
        let diag = PeerNetworkDiagnostics(
            peerId: peerId,
            inFlightChunks: 3,
            droppedChunks: 1,
            bytesSent: 512_000,
            interfaceLabel: "AWDL",
            remoteEndpoint: "fe80::1:50000"
        )
        #expect(diag.peerId == peerId)
        #expect(diag.inFlightChunks == 3)
        #expect(diag.droppedChunks == 1)
        #expect(diag.bytesSent == 512_000)
        #expect(diag.interfaceLabel == "AWDL")
        #expect(diag.remoteEndpoint == "fe80::1:50000")
    }

    @Test("EncodedAudioChunkPacket handles non-zero Data.startIndex slice and rejects zero/overflow/out-of-range counts")
    func encodedAudioChunkSliceAndEdgeCases() throws {
        let packet = try EncodedAudioChunkPacket(
            seq: 42,
            serverPlayTimeNs: 99_000_000_000,
            codec: .aac256,
            sampleRate: 48_000,
            frameCount: 2048,
            packetSizes: [3, 4],
            payloadData: Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
        )
        let encoded = packet.encode()

        // Non-zero Data.startIndex slice
        var padded = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x11, 0x22, 0x33])
        padded.append(encoded)
        padded.append(Data([0x99, 0x88]))
        let slice = padded[7..<(7 + encoded.count)]
        #expect(slice.startIndex == 7)
        let decodedFromSlice = try EncodedAudioChunkPacket.decode(slice)
        #expect(decodedFromSlice == packet)

        // packetSize == 0 rejected in initializer
        #expect(throws: WireProtocolError.self) {
            _ = try EncodedAudioChunkPacket(
                seq: 1,
                serverPlayTimeNs: 1000,
                codec: .aac256,
                sampleRate: 48_000,
                frameCount: 1024,
                packetSizes: [0],
                payloadData: Data()
            )
        }

        // packetSize == 0 rejected in wire decoder (corrupt [3, 4] -> [0, 7])
        var zeroPacketSizeWire = encoded
        zeroPacketSizeWire[28] = 0
        zeroPacketSizeWire[29] = 0
        zeroPacketSizeWire[30] = 0
        zeroPacketSizeWire[31] = 7
        #expect(throws: WireProtocolError.self) {
            _ = try EncodedAudioChunkPacket.decode(zeroPacketSizeWire)
        }

        // packetCount == 0 in wire bytes
        var zeroPacketCountWire = encoded
        zeroPacketCountWire[18] = 0
        zeroPacketCountWire[19] = 0
        #expect(throws: WireProtocolError.self) {
            _ = try EncodedAudioChunkPacket.decode(zeroPacketCountWire)
        }

        // packetCount == 65 in wire bytes
        var tooManyPacketsWire = encoded
        tooManyPacketsWire[18] = 0
        tooManyPacketsWire[19] = 65
        #expect(throws: WireProtocolError.self) {
            _ = try EncodedAudioChunkPacket.decode(tooManyPacketsWire)
        }
    }

    @Test("MeshLogger rate-limit keys stay bounded, unwritable log paths fail safely, and extreme timestamps format cleanly")
    func meshLoggerEdgeCasesAndBurstSafety() throws {
        // 1. Bounded rate-limit key pruning even with UInt64.max timestamps
        let logger = MeshLogger(fileLoggingEnabled: false, osLogEnabled: false)
        for i in 0..<400 {
            let emitted = logger.logRateLimited(
                key: "unique-key-\(i)",
                minIntervalSeconds: 10.0,
                level: .info,
                category: .network,
                "msg-\(i)",
                nowNs: UInt64.max
            )
            #expect(emitted == true)
        }
        #expect(logger.entryCount == 400)

        // 2. Unwritable log directory (a regular file occupying the directory path) never crashes
        let blockerFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshLoggerBlocker-\(UUID().uuidString)", isDirectory: false)
        try Data("blocker".utf8).write(to: blockerFile)
        defer { try? FileManager.default.removeItem(at: blockerFile) }

        let badPathLogger = MeshLogger(
            maxEntries: 10,
            fileLoggingEnabled: true,
            osLogEnabled: false,
            logDirectoryURL: blockerFile,
            maxFileSizeBytes: 1024
        )
        badPathLogger.error(category: .audio, "should not crash on unwritable dir")
        badPathLogger.flushFileWrites()
        #expect(badPathLogger.entryCount == 1)

        // 3. High-frequency burst coalescing + rotation
        let burstDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshLoggerBurst-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: burstDir) }

        let burstLogger = MeshLogger(
            maxEntries: 500,
            fileLoggingEnabled: true,
            osLogEnabled: false,
            logDirectoryURL: burstDir,
            maxFileSizeBytes: 4096
        )
        for i in 0..<250 {
            burstLogger.info(category: .perf, "burst-entry-\(i) payload-0123456789abcdef")
        }
        burstLogger.flushFileWrites()
        #expect(FileManager.default.fileExists(atPath: burstLogger.logFileURL.path))
        #expect(FileManager.default.fileExists(atPath: burstLogger.backupLogFileURL.path))

        // 4. Extreme / pre-1970 fractional / non-finite timestamps format cleanly without trapping
        let pre1970 = LogEntry.format(
            timestamp: Date(timeIntervalSince1970: -0.25),
            level: .debug,
            category: .clock,
            message: "pre-epoch"
        )
        #expect(pre1970.contains(".750"))
        let nanDate = LogEntry.format(
            timestamp: Date(timeIntervalSince1970: .nan),
            level: .warning,
            category: .clock,
            message: "nan-date"
        )
        #expect(nanDate.contains("1970-01-01 00:00:00.000"))
    }
}
