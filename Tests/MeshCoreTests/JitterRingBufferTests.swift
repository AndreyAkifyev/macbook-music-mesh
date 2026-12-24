import Foundation
import Testing
@testable import MeshCore

@Suite("JitterRingBuffer")
struct JitterRingBufferTests {

    /// Encodes stereo Float32 arrays into an interleaved Int16 `AudioChunkPacket`.
    private func makeChunk(
        seq: UInt64,
        serverPlayTimeNs: UInt64,
        left: [Float],
        right: [Float]
    ) throws -> AudioChunkPacket {
        let count = left.count
        var pcm = Data(count: count * AudioConstants.bytesPerFrame)
        pcm.withUnsafeMutableBytes { raw in
            let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            for i in 0..<count {
                let lClamped = min(max(left[i], -1.0), 0.99996948)
                let rClamped = min(max(right[i], -1.0), 0.99996948)
                let lInt = Int16((lClamped * 32767.0).rounded())
                let rInt = Int16((rClamped * 32767.0).rounded())
                let lBits = UInt16(bitPattern: lInt)
                let rBits = UInt16(bitPattern: rInt)
                let off = i * 4
                ptr[off] = UInt8(lBits & 0xFF)
                ptr[off + 1] = UInt8((lBits >> 8) & 0xFF)
                ptr[off + 2] = UInt8(rBits & 0xFF)
                ptr[off + 3] = UInt8((rBits >> 8) & 0xFF)
            }
        }
        return try AudioChunkPacket(
            seq: seq,
            serverPlayTimeNs: serverPlayTimeNs,
            frameCount: UInt32(count),
            pcmData: pcm
        )
    }

    @Test("Exact alignment and positive delayOffsetMs delays playback by exact ms")
    func exactAlignmentAndDelayOffset() throws {
        let baseNs: UInt64 = 1_000_000_000
        let sampleRate = 48_000.0
        let chunkFrames = 480 // 10 ms

        // Create 200 ms of silence with a single bright impulse at frame 4800 (100 ms after baseNs)
        let totalChunks = 20
        let impulseFrame = 4_800 // 100.0 ms

        func runWithDelay(delayOffsetMs: Double) throws -> Int {
            let ring = JitterRingBuffer(capacityFrames: 96_000, streamSampleRate: sampleRate)
            for c in 0..<totalChunks {
                var l = [Float](repeating: 0.0, count: chunkFrames)
                var r = [Float](repeating: 0.0, count: chunkFrames)
                let chunkStartFrame = c * chunkFrames
                if impulseFrame >= chunkStartFrame && impulseFrame < chunkStartFrame + chunkFrames {
                    let localIdx = impulseFrame - chunkStartFrame
                    l[localIdx] = 0.9
                    r[localIdx] = -0.9
                }
                let packet = try makeChunk(
                    seq: UInt64(c),
                    serverPlayTimeNs: baseNs + UInt64(c) * 10_000_000,
                    left: l,
                    right: r
                )
                ring.enqueue(chunk: packet)
            }

            // Read 180 ms in 10 ms blocks starting at baseNs (50 ms fade-in completes well before 100 ms)
            var outL = [Float](repeating: 0.0, count: 18 * chunkFrames)
            var outR = [Float](repeating: 0.0, count: 18 * chunkFrames)

            outL.withUnsafeMutableBufferPointer { lBuf in
                outR.withUnsafeMutableBufferPointer { rBuf in
                    for c in 0..<18 {
                        ring.read(
                            intoLeft: lBuf.baseAddress!.advanced(by: c * chunkFrames),
                            intoRight: rBuf.baseAddress!.advanced(by: c * chunkFrames),
                            frameCount: chunkFrames,
                            outputServerTimeNs: baseNs + UInt64(c) * 10_000_000,
                            deviceSampleRate: sampleRate,
                            delayOffsetMs: delayOffsetMs
                        )
                    }
                }
            }

            // Locate the peak impulse index
            var peakIdx = 0
            var peakVal: Float = 0.0
            for i in 0..<outL.count {
                if abs(outL[i]) > peakVal {
                    peakVal = abs(outL[i])
                    peakIdx = i
                }
            }
            #expect(peakVal > 0.85)
            return peakIdx
        }

        let peakZeroDelay = try runWithDelay(delayOffsetMs: 0.0)
        let peakPlus10Ms = try runWithDelay(delayOffsetMs: 10.0)
        let peakMinus10Ms = try runWithDelay(delayOffsetMs: -10.0)

        #expect(peakZeroDelay == 4_800)       // exactly 100 ms
        #expect(peakPlus10Ms == 5_280)        // +10 ms delay => played 480 frames LATER (110 ms)
        #expect(peakMinus10Ms == 4_320)       // -10 ms advance => played 480 frames EARLIER (90 ms)
    }

    @Test("44.1 kHz output device reading 48 kHz stream preserves 1000 Hz sine cleanly")
    func resample48kTo441kPreservesSineWave() throws {
        let streamSR = 48_000.0
        let deviceSR = 44_100.0
        let freqHz = 1000.0
        let baseNs: UInt64 = 5_000_000_000
        let ring = JitterRingBuffer(capacityFrames: 96_000, streamSampleRate: streamSR)

        // Enqueue 500 ms (50 chunks of 480 frames) of 1000 Hz sine at 48 kHz
        for c in 0..<50 {
            var l = [Float](repeating: 0.0, count: 480)
            var r = [Float](repeating: 0.0, count: 480)
            for i in 0..<480 {
                let sampleIdx = c * 480 + i
                let t = Double(sampleIdx) / streamSR
                l[i] = Float(0.7 * sin(2.0 * Double.pi * freqHz * t))
                r[i] = Float(0.7 * cos(2.0 * Double.pi * freqHz * t))
            }
            let chunk = try makeChunk(
                seq: UInt64(c),
                serverPlayTimeNs: baseNs + UInt64(c) * 10_000_000,
                left: l,
                right: r
            )
            ring.enqueue(chunk: chunk)
        }

        // Read 400 ms at 44.1 kHz in 441-frame (10 ms) callbacks
        let outBlockFrames = 441
        let numBlocks = 40
        var outL = [Float](repeating: 0.0, count: numBlocks * outBlockFrames)
        var outR = [Float](repeating: 0.0, count: numBlocks * outBlockFrames)

        outL.withUnsafeMutableBufferPointer { lBuf in
            outR.withUnsafeMutableBufferPointer { rBuf in
                for b in 0..<numBlocks {
                    let callbackTimeNs = baseNs + UInt64((Double(b * outBlockFrames) * 1e9 / deviceSR).rounded())
                    ring.read(
                        intoLeft: lBuf.baseAddress!.advanced(by: b * outBlockFrames),
                        intoRight: rBuf.baseAddress!.advanced(by: b * outBlockFrames),
                        frameCount: outBlockFrames,
                        outputServerTimeNs: callbackTimeNs,
                        deviceSampleRate: deviceSR,
                        delayOffsetMs: 0.0
                    )
                }
            }
        }

        // Evaluate steady-state segment (100 ms .. 350 ms, well after 50 ms initial fade-in)
        let startIdx = Int(deviceSR * 0.10)
        let endIdx = Int(deviceSR * 0.35)
        var signalPower = 0.0
        var errorPower = 0.0
        var zeroCrossings = 0

        for i in startIdx..<endIdx {
            let t = Double(i) / deviceSR
            let expectedL = 0.7 * sin(2.0 * Double.pi * freqHz * t)
            let actualL = Double(outL[i])
            let err = actualL - expectedL
            signalPower += expectedL * expectedL
            errorPower += err * err
            if i > startIdx && outL[i - 1] <= 0.0 && outL[i] > 0.0 {
                zeroCrossings += 1
            }
        }

        // Frequency check: 250 ms of 1000 Hz sine has ~250 rising zero crossings
        let measuredFreqHz = Double(zeroCrossings) / 0.25
        #expect(abs(measuredFreqHz - freqHz) < 5.0)

        // SNR check: Hermite cubic interpolation + Int16 quantization should achieve > 45 dB SNR
        let snrDb = 10.0 * log10(signalPower / max(errorPower, 1e-12))
        #expect(snrDb > 45.0)
        #expect(ring.telemetry().underrunCount == 0)
        #expect(ring.telemetry().resyncCount == 0)
    }

    @Test("PI drift controller tracks +100 ppm and -100 ppm clock drift without underruns or resyncs")
    func piDriftControllerTracks100PpmDrift() throws {
        let streamSR = 48_000.0
        let blockFrames = 480 // 10 ms
        let baseNs: UInt64 = 10_000_000_000

        for driftPpm in [100.0, -100.0] {
            let ring = JitterRingBuffer(capacityFrames: 96_000, streamSampleRate: streamSR)
            let driftFactor = 1.0 + (driftPpm * 1e-6)
            var nextChunkSeq: UInt64 = 0

            // Pre-buffer 350 ms (35 chunks) of 440 Hz tone
            func enqueueUpTo(targetSeq: UInt64) throws {
                while nextChunkSeq < targetSeq {
                    var l = [Float](repeating: 0.0, count: blockFrames)
                    var r = [Float](repeating: 0.0, count: blockFrames)
                    for i in 0..<blockFrames {
                        let sampleIdx = Int(nextChunkSeq) * blockFrames + i
                        let s = Float(0.5 * sin(2.0 * Double.pi * 440.0 * Double(sampleIdx) / streamSR))
                        l[i] = s
                        r[i] = s
                    }
                    let chunk = try makeChunk(
                        seq: nextChunkSeq,
                        serverPlayTimeNs: baseNs + nextChunkSeq * 10_000_000,
                        left: l,
                        right: r
                    )
                    ring.enqueue(chunk: chunk)
                    nextChunkSeq += 1
                }
            }

            try enqueueUpTo(targetSeq: 35)

            var outL = [Float](repeating: 0.0, count: blockFrames)
            var outR = [Float](repeating: 0.0, count: blockFrames)
            var maxAbsErrorMs = 0.0

            // Simulate 5 seconds (500 callbacks of 10 ms).
            // Start reading at +50 ms into the pre-buffered audio so even -100 ppm never runs ahead of buffer start.
            let readStartOffsetNs = 50_000_000.0

            for callbackIdx in 0..<500 {
                // Keep ~350 ms buffered ahead of playback
                try enqueueUpTo(targetSeq: UInt64(callbackIdx + 45))

                // Local DAC clock ticks 480 frames nominally, while server time advances at driftFactor
                let elapsedServerNs = readStartOffsetNs + Double(callbackIdx) * 10_000_000.0 * driftFactor
                let outputServerTimeNs = baseNs + UInt64(elapsedServerNs.rounded())

                outL.withUnsafeMutableBufferPointer { lBuf in
                    outR.withUnsafeMutableBufferPointer { rBuf in
                        ring.read(
                            intoLeft: lBuf.baseAddress!,
                            intoRight: rBuf.baseAddress!,
                            frameCount: blockFrames,
                            outputServerTimeNs: outputServerTimeNs,
                            deviceSampleRate: streamSR,
                            delayOffsetMs: 0.0
                        )
                    }
                }

                let tel = ring.telemetry()
                maxAbsErrorMs = max(maxAbsErrorMs, abs(tel.trackingErrorMs))
            }

            let finalTel = ring.telemetry()
            #expect(finalTel.underrunCount == 0)
            #expect(finalTel.resyncCount == 0)
            #expect(maxAbsErrorMs < 1.0) // stays strictly within < 1 ms error throughout!
            // Steady-state tracking error converged near 0 ms and PI drift estimate matches simulated ppm
            #expect(abs(finalTel.trackingErrorMs) < 0.05)
            #expect(abs(finalTel.driftPpm - driftPpm) < 10.0)
        }
    }

    @Test("Jump > 25 ms triggers resync with smooth 50 ms linear fade-in")
    func jumpOver25MsTriggersResyncWithFadeIn() throws {
        let sampleRate = 48_000.0
        let blockFrames = 480 // 10 ms
        let baseNs: UInt64 = 20_000_000_000
        let ring = JitterRingBuffer(capacityFrames: 96_000, streamSampleRate: sampleRate)

        // Enqueue 300 ms of constant DC +0.8 so the fade-in envelope is directly observable
        let dc = [Float](repeating: 0.8, count: blockFrames)
        for c in 0..<30 {
            let chunk = try makeChunk(
                seq: UInt64(c),
                serverPlayTimeNs: baseNs + UInt64(c) * 10_000_000,
                left: dc,
                right: dc
            )
            ring.enqueue(chunk: chunk)
        }

        var outL = [Float](repeating: 0.0, count: blockFrames)
        var outR = [Float](repeating: 0.0, count: blockFrames)

        // Play first 80 ms normally (initial 50 ms fade-in completes, settles to ~0.8)
        for c in 0..<8 {
            outL.withUnsafeMutableBufferPointer { lBuf in
                outR.withUnsafeMutableBufferPointer { rBuf in
                    ring.read(
                        intoLeft: lBuf.baseAddress!,
                        intoRight: rBuf.baseAddress!,
                        frameCount: blockFrames,
                        outputServerTimeNs: baseNs + UInt64(c) * 10_000_000,
                        deviceSampleRate: sampleRate
                    )
                }
            }
        }
        #expect(abs(outL[blockFrames - 1] - 0.8) < 0.01)
        #expect(ring.telemetry().resyncCount == 0)

        // Jump forward by +40 ms (> 25 ms threshold): from 80 ms to 120 ms!
        let fadeCaptureFrames = 6 * blockFrames // 60 ms = 2880 samples (50 ms fade + 10 ms steady)
        var postJumpL = [Float](repeating: 0.0, count: fadeCaptureFrames)
        var postJumpR = [Float](repeating: 0.0, count: fadeCaptureFrames)

        postJumpL.withUnsafeMutableBufferPointer { lBuf in
            postJumpR.withUnsafeMutableBufferPointer { rBuf in
                for c in 0..<6 {
                    ring.read(
                        intoLeft: lBuf.baseAddress!.advanced(by: c * blockFrames),
                        intoRight: rBuf.baseAddress!.advanced(by: c * blockFrames),
                        frameCount: blockFrames,
                        outputServerTimeNs: baseNs + UInt64(12 + c) * 10_000_000,
                        deviceSampleRate: sampleRate
                    )
                }
            }
        }

        #expect(ring.telemetry().resyncCount == 1)
        // Sample 0 starts at 0.0 (smooth fade-in)
        #expect(abs(postJumpL[0]) < 0.005)
        // Midpoint of 50 ms fade-in (25 ms = sample 1200) is near 0.4 (= 0.5 * 0.8)
        #expect(abs(postJumpL[1200] - 0.4) < 0.02)
        // After 50 ms (sample >= 2400) has reached full ~0.8
        #expect(abs(postJumpL[2400] - 0.8) < 0.01)
        #expect(abs(postJumpL[2879] - 0.8) < 0.01)
    }

    @Test("Underrun outputs silence cleanly and recovers smoothly when packets resume")
    func underrunSilenceAndSmoothRecovery() throws {
        let sampleRate = 48_000.0
        let blockFrames = 480 // 10 ms
        let baseNs: UInt64 = 30_000_000_000
        let ring = JitterRingBuffer(capacityFrames: 96_000, streamSampleRate: sampleRate)

        let dc = [Float](repeating: 0.6, count: blockFrames)

        // Enqueue 80 ms (chunks 0..<8)
        for c in 0..<8 {
            let chunk = try makeChunk(
                seq: UInt64(c),
                serverPlayTimeNs: baseNs + UInt64(c) * 10_000_000,
                left: dc,
                right: dc
            )
            ring.enqueue(chunk: chunk)
        }

        var outL = [Float](repeating: 0.0, count: blockFrames)
        var outR = [Float](repeating: 0.0, count: blockFrames)

        // Read chunks 0..<8 normally (reaches steady 0.6)
        for c in 0..<8 {
            outL.withUnsafeMutableBufferPointer { lBuf in
                outR.withUnsafeMutableBufferPointer { rBuf in
                    ring.read(
                        intoLeft: lBuf.baseAddress!,
                        intoRight: rBuf.baseAddress!,
                        frameCount: blockFrames,
                        outputServerTimeNs: baseNs + UInt64(c) * 10_000_000,
                        deviceSampleRate: sampleRate
                    )
                }
            }
        }
        #expect(abs(outL[blockFrames - 1] - 0.6) < 0.01)
        #expect(ring.telemetry().underrunCount == 0)

        // Read 30 ms with NO packets available (chunks 8, 9, 10) -> underrun!
        for c in 8..<11 {
            outL.withUnsafeMutableBufferPointer { lBuf in
                outR.withUnsafeMutableBufferPointer { rBuf in
                    ring.read(
                        intoLeft: lBuf.baseAddress!,
                        intoRight: rBuf.baseAddress!,
                        frameCount: blockFrames,
                        outputServerTimeNs: baseNs + UInt64(c) * 10_000_000,
                        deviceSampleRate: sampleRate
                    )
                }
            }
            if c >= 9 {
                // After the brief 64-sample fade-out in chunk 8, chunks 9 and 10 must be pure silence
                #expect(outL.allSatisfy { $0 == 0.0 })
                #expect(outR.allSatisfy { $0 == 0.0 })
            }
        }
        #expect(ring.telemetry().underrunCount == 1)

        // Resume packets at chunk 11..<16 (50 ms)
        for c in 11..<16 {
            let chunk = try makeChunk(
                seq: UInt64(c),
                serverPlayTimeNs: baseNs + UInt64(c) * 10_000_000,
                left: dc,
                right: dc
            )
            ring.enqueue(chunk: chunk)
        }

        // Read resumed chunks 11..<16
        var firstResumedSample: Float = 1.0
        for c in 11..<16 {
            outL.withUnsafeMutableBufferPointer { lBuf in
                outR.withUnsafeMutableBufferPointer { rBuf in
                    ring.read(
                        intoLeft: lBuf.baseAddress!,
                        intoRight: rBuf.baseAddress!,
                        frameCount: blockFrames,
                        outputServerTimeNs: baseNs + UInt64(c) * 10_000_000,
                        deviceSampleRate: sampleRate
                    )
                }
            }
            if c == 11 {
                firstResumedSample = outL[0]
            }
        }

        // Recovery starts smoothly from ~0 (no click) and returns cleanly to ~0.6
        #expect(abs(firstResumedSample) < 0.02)
        #expect(abs(outL[blockFrames - 1] - 0.6) < 0.01)
        #expect(ring.telemetry().underrunCount == 1) // no extra underrun during recovery

        // Verify reset() clears counters and state
        ring.reset()
        let resetTel = ring.telemetry()
        #expect(resetTel.underrunCount == 0)
        #expect(resetTel.resyncCount == 0)
        #expect(resetTel.bufferFillMs == 0.0)
    }

    @Test("Ring buffer wraps cleanly across multiple full buffer cycles")
    func ringBufferWrapAroundContinuity() throws {
        let sampleRate = 48_000.0
        let blockFrames = 480 // 10 ms
        let baseNs: UInt64 = 40_000_000_000
        // Small 100 ms capacity (4800 frames) to force 6 full wrap-arounds over 600 ms
        let ring = JitterRingBuffer(capacityFrames: 4_800, streamSampleRate: sampleRate)
        let freqHz = 500.0

        // Pre-buffer 50 ms (5 chunks)
        var nextSeq: UInt64 = 0
        func enqueueNext() throws {
            var l = [Float](repeating: 0.0, count: blockFrames)
            var r = [Float](repeating: 0.0, count: blockFrames)
            for i in 0..<blockFrames {
                let idx = Int(nextSeq) * blockFrames + i
                let v = Float(0.6 * sin(2.0 * Double.pi * freqHz * Double(idx) / sampleRate))
                l[i] = v
                r[i] = -v
            }
            let chunk = try makeChunk(
                seq: nextSeq,
                serverPlayTimeNs: baseNs + nextSeq * 10_000_000,
                left: l,
                right: r
            )
            ring.enqueue(chunk: chunk)
            nextSeq += 1
        }

        for _ in 0..<5 { try enqueueNext() }

        var outL = [Float](repeating: 0.0, count: blockFrames)
        var outR = [Float](repeating: 0.0, count: blockFrames)

        // Stream 600 ms (60 chunks = 6x capacity wrap-around) keeping ~50 ms buffer fill
        for c in 0..<60 {
            try enqueueNext()
            outL.withUnsafeMutableBufferPointer { lBuf in
                outR.withUnsafeMutableBufferPointer { rBuf in
                    ring.read(
                        intoLeft: lBuf.baseAddress!,
                        intoRight: rBuf.baseAddress!,
                        frameCount: blockFrames,
                        outputServerTimeNs: baseNs + UInt64(c) * 10_000_000,
                        deviceSampleRate: sampleRate
                    )
                }
            }
            // After initial 50 ms fade-in, verify every sample matches expected sine tightly
            if c >= 10 {
                for i in 0..<blockFrames {
                    let idx = c * blockFrames + i
                    let expected = Float(0.6 * sin(2.0 * Double.pi * freqHz * Double(idx) / sampleRate))
                    #expect(abs(outL[i] - expected) < 0.002)
                    #expect(abs(outR[i] + expected) < 0.002)
                }
            }
        }

        let tel = ring.telemetry()
        #expect(tel.underrunCount == 0)
        #expect(tel.resyncCount == 0)
        #expect(tel.bufferFillMs > 30.0 && tel.bufferFillMs < 80.0)
    }

    @Test("Pre-buffering before initial lock outputs silence without counting false underruns")
    func preBufferingDoesNotCountUnderruns() throws {
        let sampleRate = 48_000.0
        let blockFrames = 480
        let baseNs: UInt64 = 50_000_000_000
        let ring = JitterRingBuffer(capacityFrames: 96_000, streamSampleRate: sampleRate)

        var outL = [Float](repeating: 1.0, count: blockFrames)
        var outR = [Float](repeating: 1.0, count: blockFrames)

        // Read before any packet arrives -> pure silence, underrunCount == 0
        outL.withUnsafeMutableBufferPointer { lBuf in
            outR.withUnsafeMutableBufferPointer { rBuf in
                ring.read(
                    intoLeft: lBuf.baseAddress!,
                    intoRight: rBuf.baseAddress!,
                    frameCount: blockFrames,
                    outputServerTimeNs: baseNs,
                    deviceSampleRate: sampleRate
                )
            }
        }
        #expect(outL.allSatisfy { $0 == 0.0 })
        #expect(ring.telemetry().underrunCount == 0)

        // Enqueue packets scheduled 100 ms in the future (pre-buffering)
        let dc = [Float](repeating: 0.5, count: blockFrames)
        for c in 0..<10 {
            let chunk = try makeChunk(
                seq: UInt64(c),
                serverPlayTimeNs: baseNs + 100_000_000 + UInt64(c) * 10_000_000,
                left: dc,
                right: dc
            )
            ring.enqueue(chunk: chunk)
        }

        // Read during the 100 ms pre-buffer wait -> still silence, STILL zero underruns!
        for c in 0..<10 {
            outL.withUnsafeMutableBufferPointer { lBuf in
                outR.withUnsafeMutableBufferPointer { rBuf in
                    ring.read(
                        intoLeft: lBuf.baseAddress!,
                        intoRight: rBuf.baseAddress!,
                        frameCount: blockFrames,
                        outputServerTimeNs: baseNs + UInt64(c) * 10_000_000,
                        deviceSampleRate: sampleRate
                    )
                }
            }
            #expect(outL.allSatisfy { $0 == 0.0 })
        }
        #expect(ring.telemetry().underrunCount == 0)
        #expect(ring.telemetry().resyncCount == 0)
    }

    @Test("PI controller anti-windup prevents overshoot after a 10 ms step offset")
    func piAntiWindupPreventsOvershootOnStep() throws {
        let sampleRate = 48_000.0
        let blockFrames = 480
        let baseNs: UInt64 = 60_000_000_000
        let ring = JitterRingBuffer(capacityFrames: 96_000, streamSampleRate: sampleRate)

        let dc = [Float](repeating: 0.5, count: blockFrames)
        var nextSeq: UInt64 = 0
        func enqueueUpTo(_ target: UInt64) throws {
            while nextSeq < target {
                let chunk = try makeChunk(
                    seq: nextSeq,
                    serverPlayTimeNs: baseNs + nextSeq * 10_000_000,
                    left: dc,
                    right: dc
                )
                ring.enqueue(chunk: chunk)
                nextSeq += 1
            }
        }
        try enqueueUpTo(40)

        var outL = [Float](repeating: 0.0, count: blockFrames)
        var outR = [Float](repeating: 0.0, count: blockFrames)

        // Lock cleanly for 10 callbacks (100 ms) at 0 ms delay
        for c in 0..<10 {
            try enqueueUpTo(UInt64(c + 45))
            outL.withUnsafeMutableBufferPointer { lBuf in
                outR.withUnsafeMutableBufferPointer { rBuf in
                    ring.read(
                        intoLeft: lBuf.baseAddress!,
                        intoRight: rBuf.baseAddress!,
                        frameCount: blockFrames,
                        outputServerTimeNs: baseNs + 50_000_000 + UInt64(c) * 10_000_000,
                        deviceSampleRate: sampleRate,
                        delayOffsetMs: 0.0
                    )
                }
            }
        }

        // Introduce a -10 ms delay change (desiredStreamFrame jumps +10 ms = +480 frames, < 25 ms resync threshold)
        // With anti-windup, PI slews smoothly at +2000 ppm (~5 seconds) and lands near 0 ms with NO large negative overshoot!
        var minErrorMs = 0.0
        for c in 10..<750 {
            try enqueueUpTo(UInt64(c + 45))
            outL.withUnsafeMutableBufferPointer { lBuf in
                outR.withUnsafeMutableBufferPointer { rBuf in
                    ring.read(
                        intoLeft: lBuf.baseAddress!,
                        intoRight: rBuf.baseAddress!,
                        frameCount: blockFrames,
                        outputServerTimeNs: baseNs + 50_000_000 + UInt64(c) * 10_000_000,
                        deviceSampleRate: sampleRate,
                        delayOffsetMs: -10.0
                    )
                }
            }
            minErrorMs = min(minErrorMs, ring.telemetry().trackingErrorMs)
        }

        let finalTel = ring.telemetry()
        #expect(finalTel.resyncCount == 0)
        #expect(finalTel.underrunCount == 0)
        // Without anti-windup, integral would slam to +2000 ppm and overshoot past -2 ms;
        // with anti-windup, overshoot stays tiny (< 0.5 ms) and settles near 0 ms.
        #expect(minErrorMs > -0.5)
        #expect(abs(finalTel.trackingErrorMs) < 0.05)
        #expect(abs(finalTel.driftPpm) < 10.0)
    }

    @Test("Duplicate packets are ignored, timeline re-anchor recovers cleanly, and extreme inputs never trap")
    func duplicatePacketsReanchorAndExtremeInputSafety() throws {
        let sampleRate = 48_000.0
        let blockFrames = 480
        let baseNs: UInt64 = 70_000_000_000
        let ring = JitterRingBuffer(capacityFrames: 4_800, streamSampleRate: sampleRate)

        let toneA = [Float](repeating: 0.5, count: blockFrames)
        let bogusDup = [Float](repeating: -0.9, count: blockFrames)

        // Enqueue 10 chunks of +0.5
        for c in 0..<10 {
            let chunk = try makeChunk(
                seq: UInt64(c),
                serverPlayTimeNs: baseNs + UInt64(c) * 10_000_000,
                left: toneA,
                right: toneA
            )
            ring.enqueue(chunk: chunk)
        }

        // Send a duplicate of chunk 5 with bogus -0.9 samples -> must be ignored!
        let dupChunk = try makeChunk(
            seq: 5,
            serverPlayTimeNs: baseNs + 5 * 10_000_000,
            left: bogusDup,
            right: bogusDup
        )
        ring.enqueue(chunk: dupChunk)

        var outL = [Float](repeating: 0.0, count: blockFrames)
        var outR = [Float](repeating: 0.0, count: blockFrames)

        // Read chunks 0..<8: chunk 5..7 must still be +0.5 (not overwritten by bogus -0.9!)
        for c in 0..<8 {
            outL.withUnsafeMutableBufferPointer { lBuf in
                outR.withUnsafeMutableBufferPointer { rBuf in
                    ring.read(
                        intoLeft: lBuf.baseAddress!,
                        intoRight: rBuf.baseAddress!,
                        frameCount: blockFrames,
                        outputServerTimeNs: baseNs + UInt64(c) * 10_000_000,
                        deviceSampleRate: sampleRate
                    )
                }
            }
        }
        #expect(abs(outL[blockFrames - 1] - 0.5) < 0.01)

        // Enqueue a massive +10 second jump (> capacity) -> triggers forward re-anchor!
        let newBaseNs = baseNs + 10_000_000_000
        let toneB = [Float](repeating: -0.4, count: blockFrames)
        for c in 0..<8 {
            let chunk = try makeChunk(
                seq: UInt64(100 + c),
                serverPlayTimeNs: newBaseNs + UInt64(c) * 10_000_000,
                left: toneB,
                right: toneB
            )
            ring.enqueue(chunk: chunk)
        }

        // Read on new timeline -> resyncs and outputs -0.4 cleanly after 50 ms fade-in
        for c in 0..<8 {
            outL.withUnsafeMutableBufferPointer { lBuf in
                outR.withUnsafeMutableBufferPointer { rBuf in
                    ring.read(
                        intoLeft: lBuf.baseAddress!,
                        intoRight: rBuf.baseAddress!,
                        frameCount: blockFrames,
                        outputServerTimeNs: newBaseNs + UInt64(c) * 10_000_000,
                        deviceSampleRate: sampleRate
                    )
                }
            }
        }
        #expect(ring.telemetry().resyncCount == 1)
        #expect(abs(outL[blockFrames - 1] - (-0.4)) < 0.01)

        // Extreme delayOffsetMs and NaN/Inf Float32 inputs must never trap or output non-finite samples
        let badIn: [Float] = [Float.nan, Float.infinity, -Float.infinity, 0.25]
        badIn.withUnsafeBufferPointer { buf in
            ring.enqueue(
                serverPlayTimeNs: newBaseNs + 8 * 10_000_000,
                left: buf.baseAddress!,
                right: buf.baseAddress!,
                frameCount: badIn.count
            )
        }
        for extremeDelay in [Double.greatestFiniteMagnitude, -Double.greatestFiniteMagnitude, .nan, .infinity] {
            outL.withUnsafeMutableBufferPointer { lBuf in
                outR.withUnsafeMutableBufferPointer { rBuf in
                    ring.read(
                        intoLeft: lBuf.baseAddress!,
                        intoRight: rBuf.baseAddress!,
                        frameCount: blockFrames,
                        outputServerTimeNs: newBaseNs + 8 * 10_000_000,
                        deviceSampleRate: sampleRate,
                        delayOffsetMs: extremeDelay
                    )
                }
            }
            #expect(outL.allSatisfy { $0.isFinite })
            #expect(outR.allSatisfy { $0.isFinite })
        }
    }
}
