import Foundation
import Testing
@testable import MeshAudioIO
@testable import MeshCore

@Suite("AACAudioCodec Tests")
struct AACAudioCodecTests {

    private static let sampleRate: Double = 48_000.0
    private static let chunkFrames: Int = 480 // 10 ms @ 48 kHz

    // MARK: - Helpers

    private func makeInterleavedPCMData(left: [Float], right: [Float]) -> Data {
        precondition(left.count == right.count)
        let count = left.count
        var bytes = Data(count: count * AudioConstants.bytesPerFrame)
        bytes.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<count {
                let lClamped = min(max(left[i], -1.0), 1.0)
                let rClamped = min(max(right[i], -1.0), 1.0)
                let lInt = Int16(clamping: Int(round(lClamped * 32767.0)))
                let rInt = Int16(clamping: Int(round(rClamped * 32767.0)))
                let lBits = UInt16(bitPattern: lInt)
                let rBits = UInt16(bitPattern: rInt)
                let off = i * 4
                base[off] = UInt8(lBits & 0xFF)
                base[off + 1] = UInt8((lBits >> 8) & 0xFF)
                base[off + 2] = UInt8(rBits & 0xFF)
                base[off + 3] = UInt8((rBits >> 8) & 0xFF)
            }
        }
        return bytes
    }

    private func extractStereoSamples(from chunk: AudioChunkPacket) -> (left: [Float], right: [Float]) {
        let count = Int(chunk.frameCount)
        var left = [Float](repeating: 0, count: count)
        var right = [Float](repeating: 0, count: count)
        chunk.pcmData.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<count {
                let off = i * 4
                let lBits = UInt16(base[off]) | (UInt16(base[off + 1]) << 8)
                let rBits = UInt16(base[off + 2]) | (UInt16(base[off + 3]) << 8)
                left[i] = Float(Int16(bitPattern: lBits)) / 32768.0
                right[i] = Float(Int16(bitPattern: rBits)) / 32768.0
            }
        }
        return (left, right)
    }

    /// Computes normalized Goertzel magnitude at a target frequency in Hz.
    private func goertzelMagnitude(samples: [Float], frequencyHz: Double, sampleRate: Double) -> Double {
        let n = samples.count
        guard n > 0 else { return 0 }
        let omega = 2.0 * Double.pi * frequencyHz / sampleRate
        let coeff = 2.0 * cos(omega)
        var s0 = 0.0
        var s1 = 0.0
        var s2 = 0.0
        for x in samples {
            s0 = Double(x) + coeff * s1 - s2
            s2 = s1
            s1 = s0
        }
        let power = s1 * s1 + s2 * s2 - coeff * s1 * s2
        return sqrt(max(power, 0.0)) * 2.0 / Double(n)
    }

    // MARK: - Tests

    @Test("Encode & decode 1.5s stereo 1000 Hz sine wave with ~5-6x compression and ~23.4 batches/s")
    func sineWaveRoundtripAndBitrate() throws {
        let encoder = try AACEncoder(bitrate: 256_000, packetsPerBatch: 2)
        let decoder = try AACDecoder()

        let durationSeconds = 1.5
        let totalChunks = Int(durationSeconds * 100.0) // 150 x 10 ms chunks
        let originNs: UInt64 = 10_000_000_000 // 10 s
        let freqHz = 1000.0
        let amplitude: Float = 0.6

        var encodedBatches: [EncodedAudioChunkPacket] = []
        var decodedChunks: [AudioChunkPacket] = []

        for chunkIdx in 0..<totalChunks {
            let startFrame = chunkIdx * Self.chunkFrames
            var left = [Float](repeating: 0, count: Self.chunkFrames)
            var right = [Float](repeating: 0, count: Self.chunkFrames)
            for i in 0..<Self.chunkFrames {
                let t = Double(startFrame + i) / Self.sampleRate
                let sample = amplitude * Float(sin(2.0 * Double.pi * freqHz * t))
                left[i] = sample
                right[i] = sample * 0.85
            }

            let playTimeNs = originNs + MonotonicClock.scale(
                UInt64(startFrame),
                numer: 1_000_000_000,
                denom: UInt32(Self.sampleRate)
            )
            let pcmChunk = try AudioChunkPacket(
                seq: UInt64(chunkIdx),
                serverPlayTimeNs: playTimeNs,
                frameCount: UInt32(Self.chunkFrames),
                pcmData: makeInterleavedPCMData(left: left, right: right)
            )

            let batches = try encoder.encode(chunk: pcmChunk)
            encodedBatches.append(contentsOf: batches)
            for batch in batches {
                #expect(batch.codec == .aac256)
                #expect(batch.packetSizes.count == 2)
                #expect(batch.frameCount == 2048)
                let decoded = try decoder.decode(packet: batch)
                decodedChunks.append(contentsOf: decoded)
            }
        }

        // Verify batch rate (~23.4 batches/s over 1.5 s ≈ 33-36 batches)
        #expect(encodedBatches.count >= 30 && encodedBatches.count <= 38)
        let batchesPerSecond = Double(encodedBatches.count) / durationSeconds
        #expect(batchesPerSecond >= 20.0 && batchesPerSecond <= 26.0)

        // Verify compressed wire bitrate < 320 kbps (vs 1536 kbps PCM — >= 5x reduction!)
        let totalCompressedBytes = encodedBatches.reduce(0) { $0 + $1.payloadData.count }
        let totalEncodedFrames = encodedBatches.reduce(0) { $0 + Int($1.frameCount) }
        let encodedDurationSec = Double(totalEncodedFrames) / Self.sampleRate
        let measuredBitrateKbps = (Double(totalCompressedBytes) * 8.0) / encodedDurationSec / 1000.0
        #expect(measuredBitrateKbps > 40.0 && measuredBitrateKbps < 320.0)

        // Average payload size per 2-packet batch (pure sine compresses very efficiently, well under 2 KB)
        let avgBatchPayloadBytes = Double(totalCompressedBytes) / Double(encodedBatches.count)
        #expect(avgBatchPayloadBytes > 200.0 && avgBatchPayloadBytes <= 2000.0)

        // Verify decoded timestamps & seq are strictly monotonically increasing
        #expect(decodedChunks.count == encodedBatches.count * 2)
        for i in 1..<decodedChunks.count {
            #expect(decodedChunks[i].seq == decodedChunks[i - 1].seq + 1)
            #expect(decodedChunks[i].serverPlayTimeNs > decodedChunks[i - 1].serverPlayTimeNs)
        }

        // Analyze steady-state middle segment (skip startup priming & trailing edge)
        var steadyLeft: [Float] = []
        var steadyRight: [Float] = []
        for chunk in decodedChunks.dropFirst(6).dropLast(2) {
            let (l, r) = extractStereoSamples(from: chunk)
            steadyLeft.append(contentsOf: l)
            steadyRight.append(contentsOf: r)
        }
        #expect(steadyLeft.count > 20_000)

        let mag1000L = goertzelMagnitude(samples: steadyLeft, frequencyHz: 1000.0, sampleRate: Self.sampleRate)
        let mag1000R = goertzelMagnitude(samples: steadyRight, frequencyHz: 1000.0, sampleRate: Self.sampleRate)
        let noise1500L = goertzelMagnitude(samples: steadyLeft, frequencyHz: 1500.0, sampleRate: Self.sampleRate)
        let noise1500R = goertzelMagnitude(samples: steadyRight, frequencyHz: 1500.0, sampleRate: Self.sampleRate)

        // Strong 1000 Hz signal recovered cleanly on BOTH L and R channels
        #expect(mag1000L > 0.50 && mag1000L < 0.70)
        #expect(mag1000R > 0.42 && mag1000R < 0.60)
        #expect(noise1500L < 0.01)
        #expect(noise1500R < 0.01)
    }

    @Test("Exact priming compensation aligns Hann-windowed burst peak within ±1.5 ms")
    func exactPrimingTimestampAlignment() throws {
        let encoder = try AACEncoder(bitrate: 256_000, packetsPerBatch: 2)
        let decoder = try AACDecoder()

        let durationSeconds = 1.0
        let totalFrames = Int(durationSeconds * Self.sampleRate) // 48_000
        let burstCenterMs = 500.0
        let burstDurationMs = 10.0
        let burstCenterFrame = Int(burstCenterMs * Self.sampleRate / 1000.0) // 24_000
        let burstHalfFrames = Int((burstDurationMs / 2.0) * Self.sampleRate / 1000.0) // 240
        let burstStart = burstCenterFrame - burstHalfFrames
        let burstEnd = burstCenterFrame + burstHalfFrames
        let burstLength = burstEnd - burstStart

        // Build 1.0 s PCM stream containing a crisp 10 ms 1000 Hz Hann-windowed burst centered at t = 500.0 ms
        var inputLeft = [Float](repeating: 0.0, count: totalFrames)
        var inputRight = [Float](repeating: 0.0, count: totalFrames)
        for i in burstStart..<burstEnd {
            let phaseIdx = Double(i - burstStart) / Double(burstLength - 1)
            let hann = 0.5 * (1.0 - cos(2.0 * Double.pi * phaseIdx))
            // Use cosine centered at burstCenterFrame so the literal peak amplitude lands at burstCenterFrame!
            let carrier = cos(2.0 * Double.pi * 1000.0 * Double(i - burstCenterFrame) / Self.sampleRate)
            let sample = Float(0.8 * hann * carrier)
            inputLeft[i] = sample
            inputRight[i] = sample
        }

        let originNs: UInt64 = 10_000_000_000
        var decodedChunks: [AudioChunkPacket] = []

        for startFrame in stride(from: 0, to: totalFrames, by: Self.chunkFrames) {
            let endFrame = min(startFrame + Self.chunkFrames, totalFrames)
            let leftSlice = Array(inputLeft[startFrame..<endFrame])
            let rightSlice = Array(inputRight[startFrame..<endFrame])

            let playTimeNs = originNs + MonotonicClock.scale(
                UInt64(startFrame),
                numer: 1_000_000_000,
                denom: UInt32(Self.sampleRate)
            )
            let chunk = try AudioChunkPacket(
                seq: UInt64(startFrame / Self.chunkFrames),
                serverPlayTimeNs: playTimeNs,
                frameCount: UInt32(endFrame - startFrame),
                pcmData: makeInterleavedPCMData(left: leftSlice, right: rightSlice)
            )

            let batches = try encoder.encode(chunk: chunk)
            for batch in batches {
                decodedChunks.append(contentsOf: try decoder.decode(packet: batch))
            }
        }

        // Locate peak-energy timestamp across all decoded PCM samples
        var peakAbs: Float = 0.0
        var peakTimestampNs: UInt64 = 0
        var energyWeightedTimeSum = 0.0
        var energySum = 0.0

        for chunk in decodedChunks {
            let (l, _) = extractStereoSamples(from: chunk)
            for i in 0..<l.count {
                let sampleNs = chunk.serverPlayTimeNs + MonotonicClock.scale(
                    UInt64(i),
                    numer: 1_000_000_000,
                    denom: UInt32(Self.sampleRate)
                )
                let absVal = abs(l[i])
                if absVal > peakAbs {
                    peakAbs = absVal
                    peakTimestampNs = sampleNs
                }
                let e = Double(l[i] * l[i])
                if e > 0.01 {
                    let relMs = Double(MonotonicClock.signedDiff(sampleNs, originNs)) / 1_000_000.0
                    energyWeightedTimeSum += e * relMs
                    energySum += e
                }
            }
        }

        #expect(peakAbs > 0.5)
        #expect(energySum > 0.0)

        let decodedPeakMs = Double(MonotonicClock.signedDiff(peakTimestampNs, originNs)) / 1_000_000.0
        let decodedCentroidMs = energyWeightedTimeSum / energySum

        #expect(abs(decodedPeakMs - burstCenterMs) < 1.0)
        #expect(abs(decodedCentroidMs - burstCenterMs) < 1.0)
    }

    @Test("Video mode (packetsPerBatch = 1) and reset() recovery cleanly decode a fresh stream")
    func videoModeAndResetRecovery() throws {
        let encoder = try AACEncoder(bitrate: 256_000, packetsPerBatch: 2)
        encoder.setPacketsPerBatch(1)
        #expect(encoder.currentPacketsPerBatch == 1)

        let decoder = try AACDecoder()
        let origin1: UInt64 = 5_000_000_000

        // First stream: 500 ms of 440 Hz tone in 1-packet (21.3 ms) batches
        var firstBatches: [EncodedAudioChunkPacket] = []
        for idx in 0..<50 {
            let startFrame = idx * Self.chunkFrames
            var left = [Float](repeating: 0, count: Self.chunkFrames)
            var right = [Float](repeating: 0, count: Self.chunkFrames)
            for i in 0..<Self.chunkFrames {
                let s = 0.5 * Float(sin(2.0 * Double.pi * 440.0 * Double(startFrame + i) / Self.sampleRate))
                left[i] = s
                right[i] = s
            }
            let chunk = try AudioChunkPacket(
                seq: UInt64(idx),
                serverPlayTimeNs: origin1 + UInt64(idx) * 10_000_000,
                frameCount: UInt32(Self.chunkFrames),
                pcmData: makeInterleavedPCMData(left: left, right: right)
            )
            let batches = try encoder.encode(chunk: chunk)
            for batch in batches {
                #expect(batch.packetSizes.count == 1)
                #expect(batch.frameCount == 1024)
                firstBatches.append(batch)
                _ = try decoder.decode(packet: batch)
            }
        }
        #expect(firstBatches.count >= 20)

        // Reset both encoder and decoder (simulating reconnect / stream restart)
        encoder.reset()
        decoder.reset()

        // Second stream: 600 ms of 880 Hz tone at a new timestamp origin
        let origin2: UInt64 = 50_000_000_000
        var secondDecoded: [AudioChunkPacket] = []
        var firstSecondBatchSeq: UInt64?

        for idx in 0..<60 {
            let startFrame = idx * Self.chunkFrames
            var left = [Float](repeating: 0, count: Self.chunkFrames)
            var right = [Float](repeating: 0, count: Self.chunkFrames)
            for i in 0..<Self.chunkFrames {
                let s = 0.5 * Float(sin(2.0 * Double.pi * 880.0 * Double(startFrame + i) / Self.sampleRate))
                left[i] = s
                right[i] = s
            }
            let chunk = try AudioChunkPacket(
                seq: UInt64(idx),
                serverPlayTimeNs: origin2 + UInt64(idx) * 10_000_000,
                frameCount: UInt32(Self.chunkFrames),
                pcmData: makeInterleavedPCMData(left: left, right: right)
            )
            let batches = try encoder.encode(chunk: chunk)
            for batch in batches {
                if firstSecondBatchSeq == nil {
                    firstSecondBatchSeq = batch.seq
                }
                secondDecoded.append(contentsOf: try decoder.decode(packet: batch))
            }
        }

        // Sequence numbers restarted cleanly at 0
        #expect(firstSecondBatchSeq == 0)
        #expect(secondDecoded.first?.seq == 0)
        #expect(secondDecoded.count >= 24)

        // Verify 880 Hz tone cleanly recovered and 440 Hz tone is absent
        var steady: [Float] = []
        for chunk in secondDecoded.dropFirst(4) {
            steady.append(contentsOf: extractStereoSamples(from: chunk).left)
        }
        let mag880 = goertzelMagnitude(samples: steady, frequencyHz: 880.0, sampleRate: Self.sampleRate)
        let mag440 = goertzelMagnitude(samples: steady, frequencyHz: 440.0, sampleRate: Self.sampleRate)
        #expect(mag880 > 0.40)
        #expect(mag440 < 0.02)
    }

    @Test("Broadband stereo audio achieves ~256 kbps AAC-LC and feeds cleanly into JitterRingBuffer")
    func broadbandAudioBitrateAndJitterBufferIntegration() throws {
        let encoder = try AACEncoder(bitrate: 256_000, packetsPerBatch: 2)
        let decoder = try AACDecoder()
        let ringBuffer = JitterRingBuffer(capacityFrames: 48_000)

        let originNs: UInt64 = 20_000_000_000
        var prngState: UInt64 = 0x1234_5678_9ABC_DEF0
        func nextNoise() -> Float {
            prngState = prngState &* 6364136223846793005 &+ 1442695040888963407
            let val = Int32(bitPattern: UInt32(truncatingIfNeeded: prngState >> 33))
            return Float(val) / Float(Int32.max)
        }

        var totalBytes = 0
        var totalFrames = 0
        var batchCount = 0

        for idx in 0..<100 { // 1.0 s
            let startFrame = idx * Self.chunkFrames
            var left = [Float](repeating: 0, count: Self.chunkFrames)
            var right = [Float](repeating: 0, count: Self.chunkFrames)
            for i in 0..<Self.chunkFrames {
                let t = Double(startFrame + i) / Self.sampleRate
                let chordL = 0.25 * Float(sin(2.0 * Double.pi * 220.0 * t))
                    + 0.20 * Float(sin(2.0 * Double.pi * 554.37 * t))
                    + 0.15 * Float(sin(2.0 * Double.pi * 1320.0 * t))
                    + 0.15 * nextNoise()
                let chordR = 0.25 * Float(sin(2.0 * Double.pi * 329.63 * t))
                    + 0.20 * Float(sin(2.0 * Double.pi * 659.25 * t))
                    + 0.15 * Float(sin(2.0 * Double.pi * 1760.0 * t))
                    + 0.15 * nextNoise()
                left[i] = chordL
                right[i] = chordR
            }

            let chunk = try AudioChunkPacket(
                seq: UInt64(idx),
                serverPlayTimeNs: originNs + UInt64(idx) * 10_000_000,
                frameCount: UInt32(Self.chunkFrames),
                pcmData: makeInterleavedPCMData(left: left, right: right)
            )
            for batch in try encoder.encode(chunk: chunk) {
                batchCount += 1
                totalBytes += batch.payloadData.count
                totalFrames += Int(batch.frameCount)
                for decodedChunk in try decoder.decode(packet: batch) {
                    ringBuffer.enqueue(chunk: decodedChunk)
                }
            }
        }

        let durationSec = Double(totalFrames) / Self.sampleRate
        let bitrateKbps = (Double(totalBytes) * 8.0) / durationSec / 1000.0
        let avgBatchBytes = Double(totalBytes) / Double(batchCount)

        // Broadband stereo content hits ~256 kbps (~1.2-1.6 KB per 42.67 ms batch)
        #expect(bitrateKbps >= 180.0 && bitrateKbps <= 320.0)
        #expect(avgBatchBytes >= 900.0 && avgBatchBytes <= 1800.0)

        // Verify AACDecoder rejects non-AAC packets
        let pcmBatch = try EncodedAudioChunkPacket(
            seq: 0,
            serverPlayTimeNs: originNs,
            codec: .pcm16,
            sampleRate: 48_000,
            frameCount: 480,
            packetSizes: [1920],
            payloadData: Data(repeating: 0, count: 1920)
        )
        #expect(throws: AACCodecError.unsupportedCodec(.pcm16)) {
            _ = try decoder.decode(packet: pcmBatch)
        }
    }

    @Test("Mid-stream Air #2 join into AACDecoder aligns within < 1.0 ms of ground truth and Air #1")
    func midStreamDecoderJoinAlignment() throws {
        let encoder = try AACEncoder(bitrate: 256_000, packetsPerBatch: 2)
        let air1Decoder = try AACDecoder()

        let durationSeconds = 1.6
        let totalFrames = Int(durationSeconds * Self.sampleRate) // 76_800
        let burst1CenterMs = 250.0
        let burst2CenterMs = 1100.0
        let burstDurationMs = 10.0

        var inputLeft = [Float](repeating: 0.0, count: totalFrames)
        var inputRight = [Float](repeating: 0.0, count: totalFrames)

        func addBurst(centerMs: Double) {
            let centerFrame = Int(centerMs * Self.sampleRate / 1000.0)
            let halfFrames = Int((burstDurationMs / 2.0) * Self.sampleRate / 1000.0)
            let start = centerFrame - halfFrames
            let end = centerFrame + halfFrames
            let length = end - start
            for i in start..<end {
                let phaseIdx = Double(i - start) / Double(length - 1)
                let hann = 0.5 * (1.0 - cos(2.0 * Double.pi * phaseIdx))
                let carrier = cos(2.0 * Double.pi * 1000.0 * Double(i - centerFrame) / Self.sampleRate)
                let sample = Float(0.8 * hann * carrier)
                inputLeft[i] = sample
                inputRight[i] = sample
            }
        }

        addBurst(centerMs: burst1CenterMs)
        addBurst(centerMs: burst2CenterMs)

        let originNs: UInt64 = 30_000_000_000
        var allBatches: [EncodedAudioChunkPacket] = []

        for startFrame in stride(from: 0, to: totalFrames, by: Self.chunkFrames) {
            let endFrame = min(startFrame + Self.chunkFrames, totalFrames)
            let playTimeNs = originNs + MonotonicClock.scale(
                UInt64(startFrame),
                numer: 1_000_000_000,
                denom: UInt32(Self.sampleRate)
            )
            let chunk = try AudioChunkPacket(
                seq: UInt64(startFrame / Self.chunkFrames),
                serverPlayTimeNs: playTimeNs,
                frameCount: UInt32(endFrame - startFrame),
                pcmData: makeInterleavedPCMData(
                    left: Array(inputLeft[startFrame..<endFrame]),
                    right: Array(inputRight[startFrame..<endFrame])
                )
            )
            allBatches.append(contentsOf: try encoder.encode(chunk: chunk))
        }

        #expect(allBatches.count >= 30)

        // Air #1 decodes from batch 0; Air #2 joins mid-stream at batch 14 (~600 ms in).
        let joinBatchIndex = 14
        let air2Decoder = try AACDecoder()

        var air1Chunks: [AudioChunkPacket] = []
        var air2Chunks: [AudioChunkPacket] = []

        for (idx, batch) in allBatches.enumerated() {
            let d1 = try air1Decoder.decode(packet: batch)
            air1Chunks.append(contentsOf: d1)

            if idx >= joinBatchIndex {
                let d2 = try air2Decoder.decode(packet: batch)
                if idx == joinBatchIndex {
                    // Air #2 must produce full decoded PCM immediately on its very first mid-stream batch
                    // with exact nanosecond timestamp parity against Air #1.
                    #expect(d2.count == 2)
                    #expect(d2[0].frameCount == 1024)
                    #expect(d2[1].frameCount == 1024)
                    #expect(d2[0].serverPlayTimeNs == d1[0].serverPlayTimeNs)
                    #expect(d2[1].serverPlayTimeNs == d1[1].serverPlayTimeNs)
                }
                air2Chunks.append(contentsOf: d2)
            }
        }

        func measureBurst(in chunks: [AudioChunkPacket], windowStartMs: Double, windowEndMs: Double) -> (peakMs: Double, centroidMs: Double, peakAbs: Float) {
            var peakAbs: Float = 0.0
            var peakMs: Double = 0.0
            var weightedSum = 0.0
            var energySum = 0.0

            for chunk in chunks {
                let (l, _) = extractStereoSamples(from: chunk)
                for i in 0..<l.count {
                    let sampleNs = chunk.serverPlayTimeNs + MonotonicClock.scale(
                        UInt64(i),
                        numer: 1_000_000_000,
                        denom: UInt32(Self.sampleRate)
                    )
                    let relMs = Double(MonotonicClock.signedDiff(sampleNs, originNs)) / 1_000_000.0
                    guard relMs >= windowStartMs && relMs <= windowEndMs else { continue }
                    let absVal = abs(l[i])
                    if absVal > peakAbs {
                        peakAbs = absVal
                        peakMs = relMs
                    }
                    let e = Double(l[i] * l[i])
                    if e > 0.01 {
                        weightedSum += e * relMs
                        energySum += e
                    }
                }
            }
            return (peakMs, energySum > 0 ? weightedSum / energySum : 0, peakAbs)
        }

        let air1Burst2 = measureBurst(in: air1Chunks, windowStartMs: 1000.0, windowEndMs: 1200.0)
        let air2Burst2 = measureBurst(in: air2Chunks, windowStartMs: 1000.0, windowEndMs: 1200.0)

        #expect(air1Burst2.peakAbs > 0.5)
        #expect(air2Burst2.peakAbs > 0.5)
        #expect(abs(air1Burst2.peakMs - burst2CenterMs) < 1.0)
        #expect(abs(air2Burst2.peakMs - burst2CenterMs) < 1.0)
        #expect(abs(air2Burst2.centroidMs - burst2CenterMs) < 1.0)
        // Air #1 and mid-stream Air #2 must be phase/time-locked to each other!
        #expect(abs(air1Burst2.centroidMs - air2Burst2.centroidMs) < 0.1)
    }

    @Test("Live targetLatencyMs jump (.music -> .video -> .weakWiFi) cleanly re-anchors AACEncoder and stays in sync")
    func liveLatencyModeJumpReanchoring() throws {
        let encoder = try AACEncoder(bitrate: 256_000, packetsPerBatch: 2)
        let decoder = try AACDecoder()

        let originNs: UInt64 = 50_000_000_000
        let totalMs = 2100
        let totalChunks = totalMs / 10 // 210 x 10 ms chunks
        let totalFrames = totalChunks * Self.chunkFrames

        // Three bursts, one in each LatencyMode phase:
        // Phase 1 [0..700 ms): .music (+350 ms), packetsPerBatch = 2, burst at input 350 ms -> target 700 ms
        // Phase 2 [700..1400 ms): .video (+100 ms, -250 ms jump!), packetsPerBatch = 1, burst at input 1050 ms -> target 1150 ms
        // Phase 3 [1400..2100 ms): .weakWiFi (+500 ms, +400 ms jump!), packetsPerBatch = 2, burst at input 1750 ms -> target 2250 ms
        var inputLeft = [Float](repeating: 0.0, count: totalFrames)
        var inputRight = [Float](repeating: 0.0, count: totalFrames)

        func addBurst(inputCenterMs: Double) {
            let centerFrame = Int(inputCenterMs * Self.sampleRate / 1000.0)
            let halfFrames = Int(5.0 * Self.sampleRate / 1000.0)
            let start = centerFrame - halfFrames
            let end = centerFrame + halfFrames
            let length = end - start
            for i in start..<end {
                let phaseIdx = Double(i - start) / Double(length - 1)
                let hann = 0.5 * (1.0 - cos(2.0 * Double.pi * phaseIdx))
                let carrier = cos(2.0 * Double.pi * 1000.0 * Double(i - centerFrame) / Self.sampleRate)
                let sample = Float(0.8 * hann * carrier)
                inputLeft[i] = sample
                inputRight[i] = sample
            }
        }

        addBurst(inputCenterMs: 350.0)
        addBurst(inputCenterMs: 1050.0)
        addBurst(inputCenterMs: 1750.0)

        var allBatches: [EncodedAudioChunkPacket] = []
        var decodedChunks: [AudioChunkPacket] = []

        for chunkIdx in 0..<totalChunks {
            let latencyMs: Int
            if chunkIdx < 70 {
                latencyMs = LatencyMode.music.targetLatencyMs // 350 ms
            } else if chunkIdx < 140 {
                if chunkIdx == 70 {
                    encoder.setPacketsPerBatch(1)
                }
                latencyMs = LatencyMode.video.targetLatencyMs // 100 ms (-250 ms jump)
            } else {
                if chunkIdx == 140 {
                    encoder.setPacketsPerBatch(2)
                }
                latencyMs = LatencyMode.weakWiFi.targetLatencyMs // 500 ms (+400 ms jump)
            }

            let startFrame = chunkIdx * Self.chunkFrames
            let endFrame = startFrame + Self.chunkFrames
            let baseNs = originNs + MonotonicClock.scale(
                UInt64(startFrame),
                numer: 1_000_000_000,
                denom: UInt32(Self.sampleRate)
            )
            let serverPlayTimeNs = baseNs + UInt64(latencyMs) * 1_000_000

            let chunk = try AudioChunkPacket(
                seq: UInt64(chunkIdx),
                serverPlayTimeNs: serverPlayTimeNs,
                frameCount: UInt32(Self.chunkFrames),
                pcmData: makeInterleavedPCMData(
                    left: Array(inputLeft[startFrame..<endFrame]),
                    right: Array(inputRight[startFrame..<endFrame])
                )
            )

            let batches = try encoder.encode(chunk: chunk)
            for batch in batches {
                if let last = allBatches.last {
                    #expect(batch.seq == last.seq + 1)
                }
                allBatches.append(batch)
                decodedChunks.append(contentsOf: try decoder.decode(packet: batch))
            }
        }

        func measureBurstCentroid(targetMs: Double) -> (peakMs: Double, centroidMs: Double, peakAbs: Float) {
            var peakAbs: Float = 0.0
            var peakMs: Double = 0.0
            var weightedSum = 0.0
            var energySum = 0.0

            for chunk in decodedChunks {
                let (l, _) = extractStereoSamples(from: chunk)
                for i in 0..<l.count {
                    let sampleNs = chunk.serverPlayTimeNs + MonotonicClock.scale(
                        UInt64(i),
                        numer: 1_000_000_000,
                        denom: UInt32(Self.sampleRate)
                    )
                    let relMs = Double(MonotonicClock.signedDiff(sampleNs, originNs)) / 1_000_000.0
                    guard abs(relMs - targetMs) <= 80.0 else { continue }
                    let absVal = abs(l[i])
                    if absVal > peakAbs {
                        peakAbs = absVal
                        peakMs = relMs
                    }
                    let e = Double(l[i] * l[i])
                    if e > 0.01 {
                        weightedSum += e * relMs
                        energySum += e
                    }
                }
            }
            return (peakMs, energySum > 0 ? weightedSum / energySum : 0, peakAbs)
        }

        let phase1 = measureBurstCentroid(targetMs: 700.0)  // 350 + 350
        let phase2 = measureBurstCentroid(targetMs: 1150.0) // 1050 + 100
        let phase3 = measureBurstCentroid(targetMs: 2250.0) // 1750 + 500

        #expect(phase1.peakAbs > 0.5)
        #expect(phase2.peakAbs > 0.5)
        #expect(phase3.peakAbs > 0.5)
        #expect(abs(phase1.centroidMs - 700.0) < 1.0)
        #expect(abs(phase2.centroidMs - 1150.0) < 1.0)
        #expect(abs(phase3.centroidMs - 2250.0) < 1.0)
    }

    @Test("Dynamic setPacketsPerBatch(2 -> 1 -> 2) flushes staged packet cleanly without orphan or oversized batch")
    func dynamicPacketsPerBatchFlushesStagedPacket() throws {
        let encoder = try AACEncoder(bitrate: 256_000, packetsPerBatch: 2)
        let originNs: UInt64 = 10_000_000_000
        let silentLeft = [Float](repeating: 0.0, count: Self.chunkFrames)
        let silentRight = [Float](repeating: 0.0, count: Self.chunkFrames)
        let silentPCM = makeInterleavedPCMData(left: silentLeft, right: silentRight)

        // Feed chunks until we have produced an odd number of AAC packets (so 1 packet is staged in pendingPackets).
        // First batch emits after ~2 packets (~5-7 chunks). Then feed 2 more chunks (~960 frames) + 1 chunk (480 frames)
        // so one more AAC packet is encoded and staged while waiting for the 2nd packet of batch #2.
        var emittedBeforeSwitch: [EncodedAudioChunkPacket] = []
        var chunkIdx = 0
        while emittedBeforeSwitch.count < 1 && chunkIdx < 20 {
            let chunk = try AudioChunkPacket(
                seq: UInt64(chunkIdx),
                serverPlayTimeNs: originNs + UInt64(chunkIdx) * 10_000_000,
                frameCount: UInt32(Self.chunkFrames),
                pcmData: silentPCM
            )
            emittedBeforeSwitch.append(contentsOf: try encoder.encode(chunk: chunk))
            chunkIdx += 1
        }
        #expect(emittedBeforeSwitch.count == 1)
        #expect(emittedBeforeSwitch[0].packetSizes.count == 2)

        // Feed 3 more 480-frame chunks (= 1440 frames >= 1024) to stage exactly 1 AAC packet without emitting a 2-packet batch.
        var intermediateBatches: [EncodedAudioChunkPacket] = []
        for _ in 0..<3 {
            let chunk = try AudioChunkPacket(
                seq: UInt64(chunkIdx),
                serverPlayTimeNs: originNs + UInt64(chunkIdx) * 10_000_000,
                frameCount: UInt32(Self.chunkFrames),
                pcmData: silentPCM
            )
            intermediateBatches.append(contentsOf: try encoder.encode(chunk: chunk))
            chunkIdx += 1
        }
        #expect(intermediateBatches.isEmpty)

        // Switch packetsPerBatch 2 -> 1 while 1 packet is staged!
        encoder.setPacketsPerBatch(1)

        // Next single 480-frame chunk MUST immediately flush the staged packet as a 1-packet batch
        // (and never emit a 2-packet oversized batch).
        let flushChunk = try AudioChunkPacket(
            seq: UInt64(chunkIdx),
            serverPlayTimeNs: originNs + UInt64(chunkIdx) * 10_000_000,
            frameCount: UInt32(Self.chunkFrames),
            pcmData: silentPCM
        )
        chunkIdx += 1
        let flushedBatches = try encoder.encode(chunk: flushChunk)
        #expect(!flushedBatches.isEmpty)
        for batch in flushedBatches {
            #expect(batch.packetSizes.count == 1)
            #expect(batch.frameCount == 1024)
        }
        #expect(flushedBatches[0].seq == emittedBeforeSwitch[0].seq + 1)
        #expect(flushedBatches[0].serverPlayTimeNs > emittedBeforeSwitch[0].serverPlayTimeNs)

        // Switch back 1 -> 2 and verify subsequent batches cleanly return to 2 packets.
        encoder.setPacketsPerBatch(2)
        var afterReturnBatches: [EncodedAudioChunkPacket] = []
        for _ in 0..<10 {
            let chunk = try AudioChunkPacket(
                seq: UInt64(chunkIdx),
                serverPlayTimeNs: originNs + UInt64(chunkIdx) * 10_000_000,
                frameCount: UInt32(Self.chunkFrames),
                pcmData: silentPCM
            )
            afterReturnBatches.append(contentsOf: try encoder.encode(chunk: chunk))
            chunkIdx += 1
        }
        #expect(!afterReturnBatches.isEmpty)
        for batch in afterReturnBatches {
            #expect(batch.packetSizes.count == 2)
            #expect(batch.frameCount == 2048)
        }
    }

    @Test("AACDecoder handles corrupt packets, mismatched sampleRate, and recovers cleanly on valid packets")
    func decoderErrorHandlingAndRecovery() throws {
        let encoder = try AACEncoder(bitrate: 256_000, packetsPerBatch: 1)
        let decoder = try AACDecoder()
        let originNs: UInt64 = 15_000_000_000

        // Reject unsupported sampleRate
        let wrongRateBatch = try EncodedAudioChunkPacket(
            seq: 0,
            serverPlayTimeNs: originNs,
            codec: .aac256,
            sampleRate: 44_100,
            frameCount: 1024,
            packetSizes: [4],
            payloadData: Data([0xDE, 0xAD, 0xBE, 0xEF])
        )
        #expect(throws: AACCodecError.self) {
            _ = try decoder.decode(packet: wrongRateBatch)
        }

        // Feed corrupt/truncated AAC packet (must fail gracefully or return safely without crashing/leaking)
        let corruptBatch = try EncodedAudioChunkPacket(
            seq: 1,
            serverPlayTimeNs: originNs,
            codec: .aac256,
            sampleRate: 48_000,
            frameCount: 1024,
            packetSizes: [2],
            payloadData: Data([0xFF, 0xFF])
        )
        _ = try? decoder.decode(packet: corruptBatch)

        // Verify decoder still cleanly decodes a fresh valid 1000 Hz sine stream afterward!
        var recovered: [Float] = []
        for idx in 0..<60 {
            let startFrame = idx * Self.chunkFrames
            var left = [Float](repeating: 0, count: Self.chunkFrames)
            var right = [Float](repeating: 0, count: Self.chunkFrames)
            for i in 0..<Self.chunkFrames {
                let s = 0.5 * Float(sin(2.0 * Double.pi * 1000.0 * Double(startFrame + i) / Self.sampleRate))
                left[i] = s
                right[i] = s
            }
            let chunk = try AudioChunkPacket(
                seq: UInt64(idx),
                serverPlayTimeNs: originNs + UInt64(idx) * 10_000_000,
                frameCount: UInt32(Self.chunkFrames),
                pcmData: makeInterleavedPCMData(left: left, right: right)
            )
            for batch in try encoder.encode(chunk: chunk) {
                for decoded in try decoder.decode(packet: batch) {
                    recovered.append(contentsOf: extractStereoSamples(from: decoded).left)
                }
            }
        }
        #expect(recovered.count > 10_000)
        let steady = Array(recovered.dropFirst(4096))
        let mag1000 = goertzelMagnitude(samples: steady, frequencyHz: 1000.0, sampleRate: Self.sampleRate)
        #expect(mag1000 > 0.40)

        // Verify invalid bitrate throws cleanly without leaking AudioConverterRef
        #expect(throws: AACCodecError.self) {
            _ = try AACEncoder(bitrate: 1, packetsPerBatch: 1)
        }
    }

    // MARK: - PCMBatcher Tests

    @Test("PCMBatcher batches 480-frame chunks into exact 1920-frame batches with continuous timestamps")
    func pcmBatcher480To1920AndContinuity() throws {
        let batcher = PCMBatcher(framesPerBatch: 1920)
        #expect(batcher.currentFramesPerBatch == 1920)

        let originNs: UInt64 = 10_000_000_000
        var allInputBytes = Data()
        var emittedBatches: [AudioChunkPacket] = []

        for idx in 0..<12 {
            var left = [Float](repeating: 0, count: Self.chunkFrames)
            var right = [Float](repeating: 0, count: Self.chunkFrames)
            for i in 0..<Self.chunkFrames {
                let sampleIdx = idx * Self.chunkFrames + i
                left[i] = 0.5 * Float(sin(2.0 * Double.pi * 440.0 * Double(sampleIdx) / Self.sampleRate))
                right[i] = 0.5 * Float(cos(2.0 * Double.pi * 880.0 * Double(sampleIdx) / Self.sampleRate))
            }
            let pcm = makeInterleavedPCMData(left: left, right: right)
            allInputBytes.append(pcm)

            let chunk = try AudioChunkPacket(
                seq: UInt64(idx),
                serverPlayTimeNs: originNs + UInt64(idx) * 10_000_000,
                frameCount: UInt32(Self.chunkFrames),
                pcmData: pcm
            )
            let batches = batcher.append(chunk: chunk)
            if (idx + 1) % 4 == 0 {
                #expect(batches.count == 1)
            } else {
                #expect(batches.isEmpty)
            }
            emittedBatches.append(contentsOf: batches)
        }

        #expect(emittedBatches.count == 3)
        #expect(batcher.bufferedFrameCount == 0)

        var reconstructedBytes = Data()
        for (i, batch) in emittedBatches.enumerated() {
            #expect(batch.seq == UInt64(i))
            #expect(batch.frameCount == 1920)
            #expect(batch.pcmData.count == 1920 * AudioConstants.bytesPerFrame)
            #expect(batch.serverPlayTimeNs == originNs + UInt64(i) * 40_000_000)
            reconstructedBytes.append(batch.pcmData)
        }
        #expect(reconstructedBytes == allInputBytes)
    }

    @Test("PCMBatcher flushes staged frames and re-anchors immediately on >50 ms timestamp discontinuity")
    func pcmBatcherDiscontinuityReanchor() throws {
        let batcher = PCMBatcher(framesPerBatch: 1920)
        let originNs: UInt64 = 20_000_000_000

        func makeChunk(index: Int, playTimeNs: UInt64, fillByte: UInt8) throws -> AudioChunkPacket {
            try AudioChunkPacket(
                seq: UInt64(index),
                serverPlayTimeNs: playTimeNs,
                frameCount: UInt32(Self.chunkFrames),
                pcmData: Data(repeating: fillByte, count: Self.chunkFrames * AudioConstants.bytesPerFrame)
            )
        }

        // Phase 1 (.music +350 ms): stage 2 chunks (960 frames, not yet a full 1920-frame batch)
        #expect(batcher.append(chunk: try makeChunk(index: 0, playTimeNs: originNs + 350_000_000, fillByte: 0x11)).isEmpty)
        #expect(batcher.append(chunk: try makeChunk(index: 1, playTimeNs: originNs + 360_000_000, fillByte: 0x22)).isEmpty)
        #expect(batcher.bufferedFrameCount == 960)

        // Phase 2 (.video +100 ms): -250 ms discontinuity jump at chunk 2 -> must immediately flush old 960 frames
        // and re-anchor to the new playTimeNs without mixing timelines!
        let newPhaseStartNs = originNs + 20_000_000 + 100_000_000 // +120 ms (vs expected +370 ms -> -250 ms jump)
        let onJump = batcher.append(chunk: try makeChunk(index: 2, playTimeNs: newPhaseStartNs, fillByte: 0x33))
        #expect(onJump.count == 1)
        #expect(onJump[0].seq == 0)
        #expect(onJump[0].frameCount == 960)
        #expect(onJump[0].serverPlayTimeNs == originNs + 350_000_000)
        #expect(onJump[0].pcmData.first == 0x11)
        #expect(onJump[0].pcmData.last == 0x22)
        #expect(batcher.bufferedFrameCount == 480)

        // Feed 3 more continuous chunks on the new timeline to complete a full 1920-frame batch
        #expect(batcher.append(chunk: try makeChunk(index: 3, playTimeNs: newPhaseStartNs + 10_000_000, fillByte: 0x44)).isEmpty)
        #expect(batcher.append(chunk: try makeChunk(index: 4, playTimeNs: newPhaseStartNs + 20_000_000, fillByte: 0x55)).isEmpty)
        let afterJump = batcher.append(chunk: try makeChunk(index: 5, playTimeNs: newPhaseStartNs + 30_000_000, fillByte: 0x66))
        #expect(afterJump.count == 1)
        #expect(afterJump[0].seq == 1)
        #expect(afterJump[0].frameCount == 1920)
        #expect(afterJump[0].serverPlayTimeNs == newPhaseStartNs)
        #expect(afterJump[0].pcmData.first == 0x33)
        #expect(afterJump[0].pcmData.last == 0x66)

        // Phase 3 (.weakWiFi +500 ms): +400 ms forward discontinuity jump after 1 staged chunk
        #expect(batcher.append(chunk: try makeChunk(index: 6, playTimeNs: newPhaseStartNs + 40_000_000, fillByte: 0x77)).isEmpty)
        let forwardJumpNs = newPhaseStartNs + 450_000_000
        let onForwardJump = batcher.append(chunk: try makeChunk(index: 7, playTimeNs: forwardJumpNs, fillByte: 0x88))
        #expect(onForwardJump.count == 1)
        #expect(onForwardJump[0].seq == 2)
        #expect(onForwardJump[0].frameCount == 480)
        #expect(onForwardJump[0].serverPlayTimeNs == newPhaseStartNs + 40_000_000)
        #expect(batcher.bufferedFrameCount == 480)
    }

    @Test("PCMBatcher dynamic setFramesPerBatch(1920 -> 960 -> 1920) flushes ready batches cleanly and reset() clears state")
    func pcmBatcherDynamicBatchSizeAndReset() throws {
        let batcher = PCMBatcher(framesPerBatch: 1920)
        let originNs: UInt64 = 30_000_000_000
        let silentData = Data(count: Self.chunkFrames * AudioConstants.bytesPerFrame)

        // Stage 3 chunks (1440 frames) under 1920-frame mode -> nothing emitted yet
        for idx in 0..<3 {
            let chunk = try AudioChunkPacket(
                seq: UInt64(idx),
                serverPlayTimeNs: originNs + UInt64(idx) * 10_000_000,
                frameCount: UInt32(Self.chunkFrames),
                pcmData: silentData
            )
            #expect(batcher.append(chunk: chunk).isEmpty)
        }
        #expect(batcher.bufferedFrameCount == 1440)

        // Lower batch size 1920 -> 960 (Music -> Video)
        batcher.setFramesPerBatch(960)
        #expect(batcher.currentFramesPerBatch == 960)

        // Next 480-frame chunk brings total to 1920 -> must cleanly emit TWO exact 960-frame batches
        let chunk3 = try AudioChunkPacket(
            seq: 3,
            serverPlayTimeNs: originNs + 30_000_000,
            frameCount: UInt32(Self.chunkFrames),
            pcmData: silentData
        )
        let flushed = batcher.append(chunk: chunk3)
        #expect(flushed.count == 2)
        #expect(flushed[0].seq == 0)
        #expect(flushed[0].frameCount == 960)
        #expect(flushed[0].serverPlayTimeNs == originNs)
        #expect(flushed[1].seq == 1)
        #expect(flushed[1].frameCount == 960)
        #expect(flushed[1].serverPlayTimeNs == originNs + 20_000_000)
        #expect(batcher.bufferedFrameCount == 0)

        // Switch back 960 -> 1920 and feed 4 chunks -> emits one 1920-frame batch
        batcher.setFramesPerBatch(1920)
        var backBatches: [AudioChunkPacket] = []
        for idx in 4..<8 {
            let chunk = try AudioChunkPacket(
                seq: UInt64(idx),
                serverPlayTimeNs: originNs + UInt64(idx) * 10_000_000,
                frameCount: UInt32(Self.chunkFrames),
                pcmData: silentData
            )
            backBatches.append(contentsOf: batcher.append(chunk: chunk))
        }
        #expect(backBatches.count == 1)
        #expect(backBatches[0].seq == 2)
        #expect(backBatches[0].frameCount == 1920)
        #expect(backBatches[0].serverPlayTimeNs == originNs + 40_000_000)

        // Explicit flush() drains partial remainder; reset() restarts seq at 0
        let chunk8 = try AudioChunkPacket(
            seq: 8,
            serverPlayTimeNs: originNs + 80_000_000,
            frameCount: UInt32(Self.chunkFrames),
            pcmData: silentData
        )
        #expect(batcher.append(chunk: chunk8).isEmpty)
        let tail = batcher.flush()
        #expect(tail?.frameCount == 480)
        #expect(tail?.seq == 3)
        #expect(tail?.serverPlayTimeNs == originNs + 80_000_000)
        #expect(batcher.flush() == nil)

        batcher.reset()
        batcher.setFramesPerBatch(960)
        let freshOriginNs: UInt64 = 90_000_000_000
        #expect(batcher.append(chunk: try AudioChunkPacket(seq: 0, serverPlayTimeNs: freshOriginNs, frameCount: UInt32(Self.chunkFrames), pcmData: silentData)).isEmpty)
        let afterReset = batcher.append(chunk: try AudioChunkPacket(seq: 1, serverPlayTimeNs: freshOriginNs + 10_000_000, frameCount: UInt32(Self.chunkFrames), pcmData: silentData))
        #expect(afterReset.count == 1)
        #expect(afterReset[0].seq == 0)
        #expect(afterReset[0].frameCount == 960)
        #expect(afterReset[0].serverPlayTimeNs == freshOriginNs)
    }

    @Test("PCMBatcher handles empty chunks, oversized single chunks, batch-size clamping, and zero cumulative timestamp drift")
    func pcmBatcherEdgeCasesAndZeroCumulativeDrift() throws {
        // 1. Extreme framesPerBatch values clamp safely without overflow/OOM
        let zeroBatcher = PCMBatcher(framesPerBatch: 0)
        #expect(zeroBatcher.currentFramesPerBatch == 1)
        zeroBatcher.setFramesPerBatch(-50)
        #expect(zeroBatcher.currentFramesPerBatch == 1)
        zeroBatcher.setFramesPerBatch(Int.max)
        #expect(zeroBatcher.currentFramesPerBatch == PCMBatcher.maxFramesPerBatch)

        // 2. Zero-frame chunk is ignored cleanly
        let batcher = PCMBatcher(framesPerBatch: 1920)
        let emptyChunk = try AudioChunkPacket(seq: 0, serverPlayTimeNs: 10_000_000_000, frameCount: 0, pcmData: Data())
        #expect(batcher.append(chunk: emptyChunk).isEmpty)
        #expect(batcher.bufferedFrameCount == 0)

        // 3. Single incoming chunk larger than framesPerBatch (5000 frames -> two 1920 batches + 1160 staged)
        let bigFrames = 5000
        var bigBytes = Data(count: bigFrames * AudioConstants.bytesPerFrame)
        for i in 0..<bigBytes.count {
            bigBytes[i] = UInt8(truncatingIfNeeded: i &* 31 &+ 7)
        }
        let originNs: UInt64 = 100_000_000_000
        let bigChunk = try AudioChunkPacket(
            seq: 0,
            serverPlayTimeNs: originNs,
            frameCount: UInt32(bigFrames),
            pcmData: bigBytes
        )
        let emittedFromBig = batcher.append(chunk: bigChunk)
        #expect(emittedFromBig.count == 2)
        #expect(emittedFromBig[0].frameCount == 1920)
        #expect(emittedFromBig[0].serverPlayTimeNs == originNs)
        #expect(emittedFromBig[1].frameCount == 1920)
        #expect(emittedFromBig[1].serverPlayTimeNs == originNs + 40_000_000)
        #expect(batcher.bufferedFrameCount == 1160)

        let remainder = try #require(batcher.flush())
        #expect(remainder.frameCount == 1160)
        #expect(remainder.serverPlayTimeNs == originNs + 80_000_000)

        var reconstructed = Data()
        reconstructed.append(emittedFromBig[0].pcmData)
        reconstructed.append(emittedFromBig[1].pcmData)
        reconstructed.append(remainder.pcmData)
        #expect(reconstructed == bigBytes)

        // 4. Non-divisor batch size (1000 frames from 480-frame chunks over 100 chunks) must have
        //    ZERO cumulative rounding drift (exact within <= 1 ns of MonotonicClock.scale)
        let nonDivisorBatcher = PCMBatcher(framesPerBatch: 1000)
        let silent480 = Data(count: Self.chunkFrames * AudioConstants.bytesPerFrame)
        var nonDivisorBatches: [AudioChunkPacket] = []
        for idx in 0..<100 {
            let chunk = try AudioChunkPacket(
                seq: UInt64(idx),
                serverPlayTimeNs: originNs + UInt64(idx) * 10_000_000,
                frameCount: UInt32(Self.chunkFrames),
                pcmData: silent480
            )
            nonDivisorBatches.append(contentsOf: nonDivisorBatcher.append(chunk: chunk))
        }
        #expect(nonDivisorBatches.count == 48) // 48,000 / 1,000 = 48 exact batches
        for (i, b) in nonDivisorBatches.enumerated() {
            let expectedNs = originNs + MonotonicClock.scale(
                UInt64(i * 1000),
                numer: 1_000_000_000,
                denom: UInt32(Self.sampleRate)
            )
            #expect(abs(MonotonicClock.signedDiff(b.serverPlayTimeNs, expectedNs)) <= 1)
        }

        // 5. Simultaneous setFramesPerBatch lowering + >50 ms timestamp jump flushes old ready batch
        //    and old remainder separately without mixing timelines
        let comboBatcher = PCMBatcher(framesPerBatch: 1920)
        for idx in 0..<3 {
            let c = try AudioChunkPacket(
                seq: UInt64(idx),
                serverPlayTimeNs: originNs + UInt64(idx) * 10_000_000,
                frameCount: UInt32(Self.chunkFrames),
                pcmData: Data(repeating: 0xAA, count: Self.chunkFrames * AudioConstants.bytesPerFrame)
            )
            #expect(comboBatcher.append(chunk: c).isEmpty)
        }
        comboBatcher.setFramesPerBatch(960)
        let jumpedChunk = try AudioChunkPacket(
            seq: 3,
            serverPlayTimeNs: originNs + 500_000_000, // +470 ms jump
            frameCount: UInt32(Self.chunkFrames),
            pcmData: Data(repeating: 0xBB, count: Self.chunkFrames * AudioConstants.bytesPerFrame)
        )
        let comboOut = comboBatcher.append(chunk: jumpedChunk)
        #expect(comboOut.count == 2)
        #expect(comboOut[0].frameCount == 960)
        #expect(comboOut[0].serverPlayTimeNs == originNs)
        #expect(comboOut[0].pcmData.allSatisfy { $0 == 0xAA })
        #expect(comboOut[1].frameCount == 480)
        #expect(comboOut[1].serverPlayTimeNs == originNs + 20_000_000)
        #expect(comboOut[1].pcmData.allSatisfy { $0 == 0xAA })
        #expect(comboBatcher.bufferedFrameCount == 480)
    }

    @Test("Live AAC -> PCM (PCMBatcher) -> AAC codec switch into single JitterRingBuffer stays seamless and artifact-free")
    func liveCodecSwitchAACToPCMToAACSeamlessRingBuffer() throws {
        let encoder = try AACEncoder(bitrate: 256_000, packetsPerBatch: 2)
        let pcmBatcher = PCMBatcher(framesPerBatch: 1920)
        let decoder = try AACDecoder()
        let ringBuffer = JitterRingBuffer(capacityFrames: 96_000) // 2.0 s @ 48 kHz

        let originNs: UInt64 = 40_000_000_000
        let totalChunks = 150 // 1.5 s: [0..50) AAC 500 Hz, [50..100) PCM 1000 Hz, [100..150) AAC 1500 Hz
        var receivedEncodedSinceReset = false

        for idx in 0..<totalChunks {
            let freqHz: Double
            if idx < 50 {
                freqHz = 500.0
            } else if idx < 100 {
                freqHz = 1000.0
            } else {
                freqHz = 1500.0
            }

            if idx == 50 || idx == 100 {
                // Mirror MasterAudioBroadcastPipeline.update(codecMode:) reset on codec switch.
                encoder.reset()
                pcmBatcher.reset()
            }

            let startFrame = idx * Self.chunkFrames
            var left = [Float](repeating: 0, count: Self.chunkFrames)
            var right = [Float](repeating: 0, count: Self.chunkFrames)
            for i in 0..<Self.chunkFrames {
                let t = Double(startFrame + i) / Self.sampleRate
                let s = 0.55 * Float(sin(2.0 * Double.pi * freqHz * t))
                left[i] = s
                right[i] = s
            }

            let playTimeNs = originNs + MonotonicClock.scale(
                UInt64(startFrame),
                numer: 1_000_000_000,
                denom: UInt32(Self.sampleRate)
            )
            let chunk = try AudioChunkPacket(
                seq: UInt64(idx),
                serverPlayTimeNs: playTimeNs,
                frameCount: UInt32(Self.chunkFrames),
                pcmData: makeInterleavedPCMData(left: left, right: right)
            )

            if idx < 50 || idx >= 100 {
                let batches = try encoder.encode(chunk: chunk)
                for batch in batches {
                    receivedEncodedSinceReset = true
                    let decoded = try decoder.decode(packet: batch)
                    for pcm in decoded {
                        ringBuffer.enqueue(chunk: pcm)
                    }
                }
            } else {
                let pcmBatches = pcmBatcher.append(chunk: chunk)
                for pcm in pcmBatches {
                    // Mirror ClientCodecStreamTracker: reset AACDecoder when switching AAC -> PCM.
                    if receivedEncodedSinceReset {
                        decoder.reset()
                        receivedEncodedSinceReset = false
                    }
                    ringBuffer.enqueue(chunk: pcm)
                }
            }
        }

        // Render 1.35 s starting 60 ms into the stream (well inside buffered range [0..1.45 s])
        let renderStartMs = 60.0
        let renderStartNs = originNs + UInt64(renderStartMs) * 1_000_000
        let blockFrames = 480
        let renderBlocks = 135 // 1.35 s
        var renderedLeft: [Float] = []
        renderedLeft.reserveCapacity(renderBlocks * blockFrames)
        var outL = [Float](repeating: 0, count: blockFrames)
        var outR = [Float](repeating: 0, count: blockFrames)

        for b in 0..<renderBlocks {
            let blockTimeNs = renderStartNs + UInt64(b * 10) * 1_000_000
            outL.withUnsafeMutableBufferPointer { lBuf in
                outR.withUnsafeMutableBufferPointer { rBuf in
                    ringBuffer.read(
                        intoLeft: lBuf.baseAddress!,
                        intoRight: rBuf.baseAddress!,
                        frameCount: blockFrames,
                        outputServerTimeNs: blockTimeNs,
                        deviceSampleRate: Self.sampleRate
                    )
                }
            }
            renderedLeft.append(contentsOf: outL)
        }

        // Verify zero underruns across the entire AAC -> PCM -> AAC transition
        #expect(ringBuffer.telemetry().underrunCount == 0)

        // Inspect steady interior 250 ms slice of each phase:
        // Phase 1 (500 Hz AAC): stream 180..430 ms -> rendered offset 120..370 ms
        // Phase 2 (1000 Hz PCM): stream 620..870 ms -> rendered offset 560..810 ms
        // Phase 3 (1500 Hz AAC): stream 1120..1370 ms -> rendered offset 1060..1310 ms
        func sliceSamples(fromMs: Int, toMs: Int) -> [Float] {
            let s = fromMs * 48
            let e = min(renderedLeft.count, toMs * 48)
            return Array(renderedLeft[s..<e])
        }

        let p1 = sliceSamples(fromMs: 120, toMs: 370)
        let p2 = sliceSamples(fromMs: 560, toMs: 810)
        let p3 = sliceSamples(fromMs: 1060, toMs: 1310)

        #expect(goertzelMagnitude(samples: p1, frequencyHz: 500.0, sampleRate: Self.sampleRate) > 0.45)
        #expect(goertzelMagnitude(samples: p1, frequencyHz: 1000.0, sampleRate: Self.sampleRate) < 0.02)

        #expect(goertzelMagnitude(samples: p2, frequencyHz: 1000.0, sampleRate: Self.sampleRate) > 0.45)
        #expect(goertzelMagnitude(samples: p2, frequencyHz: 500.0, sampleRate: Self.sampleRate) < 0.02)

        #expect(goertzelMagnitude(samples: p3, frequencyHz: 1500.0, sampleRate: Self.sampleRate) > 0.45)
        #expect(goertzelMagnitude(samples: p3, frequencyHz: 1000.0, sampleRate: Self.sampleRate) < 0.02)
    }

    @Test("Concurrent AACDecoder decode/reset and AACEncoder encode/reconfigure/reset are thread-safe")
    func concurrentCodecReconfigureAndResetStress() throws {
        let encoder = try AACEncoder(bitrate: 256_000, packetsPerBatch: 2)
        let decoder = try AACDecoder()

        // Pre-generate 25 valid encoded AAC batches so the decoder stress loop never stalls on encoding.
        let originNs: UInt64 = 70_000_000_000
        var validBatches: [EncodedAudioChunkPacket] = []
        var pcmChunks: [AudioChunkPacket] = []
        for idx in 0..<60 {
            let startFrame = idx * Self.chunkFrames
            var left = [Float](repeating: 0, count: Self.chunkFrames)
            var right = [Float](repeating: 0, count: Self.chunkFrames)
            for i in 0..<Self.chunkFrames {
                let s = 0.5 * Float(sin(2.0 * Double.pi * 1000.0 * Double(startFrame + i) / Self.sampleRate))
                left[i] = s
                right[i] = s
            }
            let chunk = try AudioChunkPacket(
                seq: UInt64(idx),
                serverPlayTimeNs: originNs + UInt64(idx) * 10_000_000,
                frameCount: UInt32(Self.chunkFrames),
                pcmData: makeInterleavedPCMData(left: left, right: right)
            )
            pcmChunks.append(chunk)
            validBatches.append(contentsOf: try encoder.encode(chunk: chunk))
        }
        #expect(validBatches.count >= 12)
        encoder.reset()

        let group = DispatchGroup()
        let audioQueue = DispatchQueue(label: "test.codec.audio", qos: .userInteractive)
        let controlQueue = DispatchQueue(label: "test.codec.control", qos: .userInitiated)

        // 1. Concurrent AACEncoder.encode on audioQueue vs setPacketsPerBatch/reset on controlQueue
        group.enter()
        audioQueue.async {
            defer { group.leave() }
            for i in 0..<180 {
                let chunk = pcmChunks[i % pcmChunks.count]
                _ = try? encoder.encode(chunk: chunk)
            }
        }
        group.enter()
        controlQueue.async {
            defer { group.leave() }
            for i in 0..<60 {
                encoder.setPacketsPerBatch((i % 2) + 1)
                if i % 7 == 0 {
                    encoder.reset()
                }
            }
        }

        // 2. Concurrent AACDecoder.decode (networkQueue) vs AACDecoder.reset (callbackQueue onWillReconnect)
        group.enter()
        audioQueue.async {
            defer { group.leave() }
            for i in 0..<160 {
                let batch = validBatches[i % validBatches.count]
                _ = try? decoder.decode(packet: batch)
            }
        }
        group.enter()
        controlQueue.async {
            defer { group.leave() }
            for _ in 0..<50 {
                decoder.reset()
            }
        }

        let waitResult = group.wait(timeout: .now() + 10.0)
        #expect(waitResult == .success)

        // After concurrent stress, both encoder and decoder must still produce clean output!
        encoder.reset()
        encoder.setPacketsPerBatch(2)
        decoder.reset()

        var postStressDecoded: [AudioChunkPacket] = []
        for chunk in pcmChunks {
            for batch in try encoder.encode(chunk: chunk) {
                postStressDecoded.append(contentsOf: try decoder.decode(packet: batch))
            }
        }
        #expect(postStressDecoded.count >= 20)
        var steady: [Float] = []
        for chunk in postStressDecoded.dropFirst(4) {
            steady.append(contentsOf: extractStereoSamples(from: chunk).left)
        }
        #expect(goertzelMagnitude(samples: steady, frequencyHz: 1000.0, sampleRate: Self.sampleRate) > 0.40)
    }
}
