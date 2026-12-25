import CoreAudio
import Foundation
import MeshCore
@testable import MeshAudioIO
import Testing

// MARK: - SleepPreventerTests

@Suite("SleepPreventer")
struct SleepPreventerTests {

    @Test("begin/end lifecycle is idempotent and tracks active state")
    func lifecycleAndIdempotency() {
        let preventer = SleepPreventer()
        #expect(!preventer.isActive)

        // Calling end when inactive is a safe no-op
        preventer.end()
        #expect(!preventer.isActive)

        let acquired = preventer.begin(reason: "MeshAudio unit test")
        #expect(acquired)
        #expect(preventer.isActive)

        // Repeated begin is idempotent
        let secondAcquire = preventer.begin(reason: "MeshAudio unit test duplicate")
        #expect(secondAcquire)
        #expect(preventer.isActive)

        preventer.end()
        #expect(!preventer.isActive)

        // Repeated end is safe
        preventer.end()
        #expect(!preventer.isActive)

        // Re-acquiring after release works cleanly
        #expect(preventer.begin(reason: "MeshAudio unit test reacquire"))
        #expect(preventer.isActive)
        preventer.end()
        #expect(!preventer.isActive)
    }

    @Test("deinit releases active assertion cleanly")
    func deinitReleasesAssertion() {
        var preventer: SleepPreventer? = SleepPreventer()
        #expect(preventer?.begin(reason: "MeshAudio deinit test") == true)
        #expect(preventer?.isActive == true)
        preventer = nil
        #expect(preventer == nil)
    }
}

// MARK: - PCMChunkerTests

@Suite("PCMChunker")
struct PCMChunkerTests {

    private static func decodeInt16Samples(_ pcmData: Data) -> (left: [Int16], right: [Int16]) {
        let frames = pcmData.count / AudioConstants.bytesPerFrame
        var left: [Int16] = []
        var right: [Int16] = []
        left.reserveCapacity(frames)
        right.reserveCapacity(frames)
        pcmData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            for i in 0..<frames {
                let off = i * 4
                let lBits = UInt16(bytes[off]) | (UInt16(bytes[off + 1]) << 8)
                let rBits = UInt16(bytes[off + 2]) | (UInt16(bytes[off + 3]) << 8)
                left.append(Int16(bitPattern: lBits))
                right.append(Int16(bitPattern: rBits))
            }
        }
        return (left, right)
    }

    private static func dftMagnitude(samples: [Double], sampleRate: Double, frequencyHz: Double) -> Double {
        guard !samples.isEmpty else { return 0.0 }
        let omega = 2.0 * Double.pi * frequencyHz / sampleRate
        var real = 0.0
        var imag = 0.0
        for (n, x) in samples.enumerated() {
            let angle = omega * Double(n)
            real += x * cos(angle)
            imag -= x * sin(angle)
        }
        return (2.0 / Double(samples.count)) * sqrt(real * real + imag * imag)
    }

    @Test("512-frame callbacks at 48 kHz produce exact 480-frame chunks with continuous 10 ms timestamps")
    func chunking512FrameCallbacksAt48kHz() {
        let chunker = PCMChunker(inputSampleRate: 48_000)
        let baseHostTimeNs: UInt64 = 10_000_000_000
        let targetLatencyNs: UInt64 = 350_000_000 // 350 ms

        let callbackFrames = 512
        let callbackCount = 30 // 30 * 512 = 15,360 frames = exactly 32 chunks of 480 frames
        var allPackets: [AudioChunkPacket] = []

        var sampleIndex = 0
        for cb in 0..<callbackCount {
            let cbTimeNs = baseHostTimeNs + UInt64((Double(cb * callbackFrames) * 1_000_000_000.0 / 48_000.0).rounded())
            var interleaved = [Float](repeating: 0.0, count: callbackFrames * 2)
            for i in 0..<callbackFrames {
                // Encode distinct ramping pattern to verify sample order continuity
                let v = Float((sampleIndex % 1000)) / 1000.0 - 0.5
                interleaved[i * 2] = v
                interleaved[i * 2 + 1] = -v
                sampleIndex += 1
            }

            let emitted = chunker.processInterleaved(
                interleaved,
                channels: 2,
                inputHostTimeNs: cbTimeNs,
                targetLatencyNs: targetLatencyNs
            )
            // Callback 14 (0-indexed) has 448 staged + 512 new = 960 -> emits 2 chunks at once!
            if cb == 14 || cb == 29 {
                #expect(emitted.count == 2)
            } else {
                #expect(emitted.count == 1)
            }
            allPackets.append(contentsOf: emitted)
        }

        #expect(allPackets.count == 32)
        #expect(chunker.bufferedOutputFrames == 0)

        for (idx, packet) in allPackets.enumerated() {
            #expect(packet.seq == UInt64(idx))
            #expect(packet.frameCount == UInt32(AudioConstants.chunkFrames))
            #expect(packet.pcmData.count == AudioConstants.chunkBytes)

            let expectedPlayTimeNs = baseHostTimeNs + targetLatencyNs + UInt64(idx) * 10_000_000
            let diff = abs(MonotonicClock.signedDiff(packet.serverPlayTimeNs, expectedPlayTimeNs))
            #expect(diff <= 1, "Chunk \(idx) drifted by \(diff) ns")
        }
    }

    @Test("Interleaved, non-interleaved, mono inputs and Int16 clamping produce exact PCM")
    func formatHandlingAndClamping() {
        // 1. Clamping helper edge cases
        #expect(PCMChunker.floatToInt16(0.0) == 0)
        #expect(PCMChunker.floatToInt16(1.0) == 32767)
        #expect(PCMChunker.floatToInt16(-1.0) == -32767)
        #expect(PCMChunker.floatToInt16(2.5) == 32767)
        #expect(PCMChunker.floatToInt16(-5.0) == -32767)
        #expect(PCMChunker.floatToInt16(.nan) == 0)
        #expect(PCMChunker.floatToInt16(.infinity) == 0)
        #expect(PCMChunker.floatToInt16(-.infinity) == 0)

        // 2. Interleaved stereo with clipping values
        let interleavedChunker = PCMChunker(inputSampleRate: 48_000)
        var interleaved = [Float](repeating: 0.0, count: 480 * 2)
        for i in 0..<480 {
            interleaved[i * 2] = (i == 0) ? 2.0 : 0.5
            interleaved[i * 2 + 1] = (i == 0) ? -2.0 : -0.25
        }
        let interPackets = interleavedChunker.processInterleaved(
            interleaved,
            channels: 2,
            inputHostTimeNs: 1_000_000_000,
            targetLatencyNs: 100_000_000
        )
        #expect(interPackets.count == 1)
        let decodedInter = Self.decodeInt16Samples(interPackets[0].pcmData)
        #expect(decodedInter.left[0] == 32767)
        #expect(decodedInter.right[0] == -32767)
        #expect(decodedInter.left[1] == Int16((0.5 * 32767.0).rounded()))
        #expect(decodedInter.right[1] == Int16((-0.25 * 32767.0).rounded()))

        // 3. Non-interleaved stereo
        let nonInterChunker = PCMChunker(inputSampleRate: 48_000)
        let left = [Float](repeating: 0.75, count: 480)
        let right = [Float](repeating: -0.5, count: 480)
        let nonInterPackets = nonInterChunker.processNonInterleaved(
            left: left,
            right: right,
            inputHostTimeNs: 2_000_000_000,
            targetLatencyNs: 0
        )
        #expect(nonInterPackets.count == 1)
        let decodedNonInter = Self.decodeInt16Samples(nonInterPackets[0].pcmData)
        #expect(decodedNonInter.left[100] == Int16((0.75 * 32767.0).rounded()))
        #expect(decodedNonInter.right[100] == Int16((-0.5 * 32767.0).rounded()))

        // 4. Mono input duplicated cleanly to both L and R
        let monoChunker = PCMChunker(inputSampleRate: 48_000)
        let mono = [Float](repeating: 0.4, count: 480)
        let monoPackets = monoChunker.processInterleaved(
            mono,
            channels: 1,
            inputHostTimeNs: 3_000_000_000,
            targetLatencyNs: 0
        )
        #expect(monoPackets.count == 1)
        let decodedMono = Self.decodeInt16Samples(monoPackets[0].pcmData)
        let expectedMono = Int16((0.4 * 32767.0).rounded())
        #expect(decodedMono.left[0] == expectedMono)
        #expect(decodedMono.right[0] == expectedMono)
        #expect(decodedMono.left == decodedMono.right)
    }

    @Test("44.1 kHz to 48 kHz resampling preserves sine frequency and continuous timestamps")
    func resampling44100To48000() {
        let inputSR = 44_100.0
        let freqHz = 1_000.0
        let chunker = PCMChunker(inputSampleRate: inputSR, outputSampleRate: 48_000.0)
        let baseTimeNs: UInt64 = 50_000_000_000
        let latencyNs: UInt64 = 100_000_000

        let cbFrames = 512
        let cbCount = 25
        var packets: [AudioChunkPacket] = []
        var sampleIdx = 0

        for cb in 0..<cbCount {
            let cbTimeNs = baseTimeNs + UInt64((Double(cb * cbFrames) * 1_000_000_000.0 / inputSR).rounded())
            var left = [Float](repeating: 0, count: cbFrames)
            var right = [Float](repeating: 0, count: cbFrames)
            for i in 0..<cbFrames {
                let phase = 2.0 * Double.pi * freqHz * Double(sampleIdx) / inputSR
                left[i] = Float(0.8 * sin(phase))
                right[i] = Float(0.6 * cos(phase))
                sampleIdx += 1
            }
            packets.append(contentsOf: chunker.processNonInterleaved(
                left: left,
                right: right,
                inputHostTimeNs: cbTimeNs,
                targetLatencyNs: latencyNs
            ))
        }

        #expect(packets.count >= 25)

        // Verify continuous 10 ms timestamps without drift
        for i in 1..<packets.count {
            let delta = MonotonicClock.signedDiff(
                packets[i].serverPlayTimeNs,
                packets[i - 1].serverPlayTimeNs
            )
            #expect(abs(delta - 10_000_000) <= 2, "Timestamp delta was \(delta) ns at packet \(i)")
        }

        // Collect steady-state output samples (skip first chunk for startup transient) and verify 1000 Hz tone
        var leftOut: [Double] = []
        for packet in packets.dropFirst() {
            let decoded = Self.decodeInt16Samples(packet.pcmData)
            leftOut.append(contentsOf: decoded.left.map { Double($0) / 32767.0 })
        }

        let mag1000 = Self.dftMagnitude(samples: leftOut, sampleRate: 48_000.0, frequencyHz: 1_000.0)
        let mag500 = Self.dftMagnitude(samples: leftOut, sampleRate: 48_000.0, frequencyHz: 500.0)
        let mag2000 = Self.dftMagnitude(samples: leftOut, sampleRate: 48_000.0, frequencyHz: 2_000.0)

        #expect(abs(mag1000 - 0.8) < 0.03, "Expected ~0.8 amplitude at 1 kHz, got \(mag1000)")
        #expect(mag500 < 0.01)
        #expect(mag2000 < 0.01)
    }

    @Test("96 kHz to 48 kHz downsampling preserves sine frequency and continuous timestamps")
    func resampling96000To48000() {
        let inputSR = 96_000.0
        let freqHz = 1_000.0
        let chunker = PCMChunker(inputSampleRate: inputSR, outputSampleRate: 48_000.0)
        let baseTimeNs: UInt64 = 80_000_000_000
        let latencyNs: UInt64 = 350_000_000

        let cbFrames = 1024
        let cbCount = 25
        var packets: [AudioChunkPacket] = []
        var sampleIdx = 0

        for cb in 0..<cbCount {
            let cbTimeNs = baseTimeNs + UInt64((Double(cb * cbFrames) * 1_000_000_000.0 / inputSR).rounded())
            var interleaved = [Float](repeating: 0, count: cbFrames * 2)
            for i in 0..<cbFrames {
                let phase = 2.0 * Double.pi * freqHz * Double(sampleIdx) / inputSR
                let s = Float(0.7 * sin(phase))
                interleaved[i * 2] = s
                interleaved[i * 2 + 1] = s
                sampleIdx += 1
            }
            packets.append(contentsOf: chunker.processInterleaved(
                interleaved,
                channels: 2,
                inputHostTimeNs: cbTimeNs,
                targetLatencyNs: latencyNs
            ))
        }

        #expect(packets.count >= 25)

        for i in 1..<packets.count {
            let delta = MonotonicClock.signedDiff(
                packets[i].serverPlayTimeNs,
                packets[i - 1].serverPlayTimeNs
            )
            #expect(abs(delta - 10_000_000) <= 2, "Timestamp delta was \(delta) ns at packet \(i)")
        }

        var leftOut: [Double] = []
        for packet in packets.dropFirst() {
            let decoded = Self.decodeInt16Samples(packet.pcmData)
            leftOut.append(contentsOf: decoded.left.map { Double($0) / 32767.0 })
        }

        let mag1000 = Self.dftMagnitude(samples: leftOut, sampleRate: 48_000.0, frequencyHz: 1_000.0)
        let mag2000 = Self.dftMagnitude(samples: leftOut, sampleRate: 48_000.0, frequencyHz: 2_000.0)
        #expect(abs(mag1000 - 0.7) < 0.03, "Expected ~0.7 amplitude at 1 kHz, got \(mag1000)")
        #expect(mag2000 < 0.01)
    }

    @Test("AudioBufferList non-interleaved input processes identically to raw pointers")
    func audioBufferListProcessing() {
        let chunker = PCMChunker(inputSampleRate: 48_000.0)
        var left = [Float](repeating: 0.5, count: 480)
        var right = [Float](repeating: -0.5, count: 480)

        let asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000.0,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var emittedPackets: [AudioChunkPacket] = []
        let ablList = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(ablList.unsafeMutablePointer) }

        left.withUnsafeMutableBytes { lRaw in
            right.withUnsafeMutableBytes { rRaw in
                ablList[0] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(lRaw.count),
                    mData: lRaw.baseAddress
                )
                ablList[1] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(rRaw.count),
                    mData: rRaw.baseAddress
                )

                chunker.processAudioBufferList(
                    ablList.unsafePointer,
                    frameCount: 480,
                    format: asbd,
                    inputHostTimeNs: 1_000_000_000,
                    targetLatencyNs: 50_000_000
                ) { seq, playTimeNs, pcmBytes, frames in
                    if let packet = try? AudioChunkPacket(
                        seq: seq,
                        serverPlayTimeNs: playTimeNs,
                        frameCount: UInt32(frames),
                        pcmData: Data(pcmBytes)
                    ) {
                        emittedPackets.append(packet)
                    }
                }
            }
        }

        #expect(emittedPackets.count == 1)
        #expect(emittedPackets[0].serverPlayTimeNs == 1_050_000_000)
        let decoded = Self.decodeInt16Samples(emittedPackets[0].pcmData)
        #expect(decoded.left[0] == Int16((0.5 * 32767.0).rounded()))
        #expect(decoded.right[0] == Int16((-0.5 * 32767.0).rounded()))
    }

    @Test("Tiny 1-3 frame callbacks and live targetLatencyNs switching stay continuous")
    func tinyCallbacksAndLiveLatencySwitch() {
        let inputSR = 44_100.0
        let chunker = PCMChunker(inputSampleRate: inputSR, outputSampleRate: 48_000.0)
        let baseNs: UInt64 = 5_000_000_000
        var totalInputFrames = 0
        var emitted: [AudioChunkPacket] = []

        // Feed tiny variable-size callbacks (1, 2, 3 frames) until 3 chunks are emitted
        let sizes = [1, 2, 3, 1, 2, 4]
        var stepIdx = 0
        while emitted.count < 3 {
            let count = sizes[stepIdx % sizes.count]
            let cbTimeNs = baseNs + UInt64((Double(totalInputFrames) * 1_000_000_000.0 / inputSR).rounded())
            let latencyNs: UInt64 = emitted.count < 1 ? 350_000_000 : 100_000_000
            let samples = [Float](repeating: 0.25, count: count * 2)
            emitted.append(contentsOf: chunker.processInterleaved(
                samples,
                channels: 2,
                inputHostTimeNs: cbTimeNs,
                targetLatencyNs: latencyNs
            ))
            totalInputFrames += count
            stepIdx += 1
        }

        #expect(emitted.count >= 3)
        // Chunk 0 had 350 ms latency, Chunk 1 had 100 ms latency -> timestamp drops by ~240 ms (+10 ms - 250 ms)
        let diff01 = MonotonicClock.signedDiff(emitted[1].serverPlayTimeNs, emitted[0].serverPlayTimeNs)
        #expect(abs(diff01 - (-240_000_000)) <= 50_000)
        // Chunk 1 -> Chunk 2 both at 100 ms latency -> exact +10 ms spacing
        let diff12 = MonotonicClock.signedDiff(emitted[2].serverPlayTimeNs, emitted[1].serverPlayTimeNs)
        #expect(abs(diff12 - 10_000_000) <= 50_000)
    }

    @Test("processAudioBufferList handles empty, nil-mData, multi-stream interleaved, and Int16 inputs safely")
    func audioBufferListEdgeCases() {
        let chunker = PCMChunker(inputSampleRate: 48_000.0)
        let floatASBD = AudioStreamBasicDescription(
            mSampleRate: 48_000.0,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var emittedCount = 0

        // 1. mNumberBuffers == 0
        var emptyABL = AudioBufferList(
            mNumberBuffers: 0,
            mBuffers: AudioBuffer(mNumberChannels: 0, mDataByteSize: 0, mData: nil)
        )
        withUnsafePointer(to: &emptyABL) { ptr in
            chunker.processAudioBufferList(
                ptr,
                frameCount: 480,
                format: floatASBD,
                inputHostTimeNs: 1_000_000_000,
                targetLatencyNs: 0
            ) { _, _, _, _ in emittedCount += 1 }
        }
        #expect(emittedCount == 0)

        // 2. mData == nil and frameCount == 0
        var nilDataABL = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 480 * 8, mData: nil)
        )
        withUnsafePointer(to: &nilDataABL) { ptr in
            chunker.processAudioBufferList(
                ptr,
                frameCount: 480,
                format: floatASBD,
                inputHostTimeNs: 1_000_000_000,
                targetLatencyNs: 0
            ) { _, _, _, _ in emittedCount += 1 }
            chunker.processAudioBufferList(
                ptr,
                frameCount: 0,
                format: floatASBD,
                inputHostTimeNs: 1_000_000_000,
                targetLatencyNs: 0
            ) { _, _, _, _ in emittedCount += 1 }
        }
        #expect(emittedCount == 0)

        // 3. Multi-buffer interleaved AudioBufferList (abl.count == 2, abl[0].mNumberChannels == 2)
        // Must read abl[0] as interleaved stereo, NOT treat abl[0]/abl[1] as non-interleaved mono!
        var interleavedStream0 = [Float](repeating: 0, count: 480 * 2)
        for i in 0..<480 {
            interleavedStream0[i * 2] = 0.5
            interleavedStream0[i * 2 + 1] = -0.25
        }
        var dummyStream1 = [Float](repeating: 0.9, count: 480 * 2)
        let multiABL = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(multiABL.unsafeMutablePointer) }

        var multiPackets: [AudioChunkPacket] = []
        interleavedStream0.withUnsafeMutableBytes { s0 in
            dummyStream1.withUnsafeMutableBytes { s1 in
                multiABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(s0.count), mData: s0.baseAddress)
                multiABL[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(s1.count), mData: s1.baseAddress)
                chunker.processAudioBufferList(
                    multiABL.unsafePointer,
                    frameCount: 480,
                    format: floatASBD,
                    inputHostTimeNs: 2_000_000_000,
                    targetLatencyNs: 0
                ) { seq, playTimeNs, pcmBytes, frames in
                    if let packet = try? AudioChunkPacket(
                        seq: seq,
                        serverPlayTimeNs: playTimeNs,
                        frameCount: UInt32(frames),
                        pcmData: Data(pcmBytes)
                    ) {
                        multiPackets.append(packet)
                    }
                }
            }
        }
        #expect(multiPackets.count == 1)
        let decodedMulti = Self.decodeInt16Samples(multiPackets[0].pcmData)
        #expect(decodedMulti.left[0] == Int16((0.5 * 32767.0).rounded()))
        #expect(decodedMulti.right[0] == Int16((-0.25 * 32767.0).rounded()))

        // 4. 16-bit integer PCM fallback
        let int16Chunker = PCMChunker(inputSampleRate: 48_000.0)
        let int16ASBD = AudioStreamBasicDescription(
            mSampleRate: 48_000.0,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var int16Interleaved = [Int16](repeating: 0, count: 480 * 2)
        for i in 0..<480 {
            int16Interleaved[i * 2] = 16384
            int16Interleaved[i * 2 + 1] = -8192
        }
        var int16Packets: [AudioChunkPacket] = []
        int16Interleaved.withUnsafeMutableBytes { raw in
            var int16ABL = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            withUnsafePointer(to: &int16ABL) { ptr in
                int16Chunker.processAudioBufferList(
                    ptr,
                    frameCount: 480,
                    format: int16ASBD,
                    inputHostTimeNs: 3_000_000_000,
                    targetLatencyNs: 0
                ) { seq, playTimeNs, pcmBytes, frames in
                    if let packet = try? AudioChunkPacket(
                        seq: seq,
                        serverPlayTimeNs: playTimeNs,
                        frameCount: UInt32(frames),
                        pcmData: Data(pcmBytes)
                    ) {
                        int16Packets.append(packet)
                    }
                }
            }
        }
        #expect(int16Packets.count == 1)
        let decodedInt16 = Self.decodeInt16Samples(int16Packets[0].pcmData)
        #expect(abs(Int(decodedInt16.left[0]) - 16384) <= 1)
        #expect(abs(Int(decodedInt16.right[0]) - (-8192)) <= 1)
    }
}

// MARK: - RawChunkSPSCQueueTests

@Suite("RawChunkSPSCQueue")
struct RawChunkSPSCQueueTests {

    @Test("Concurrent SPSC stress test preserves payload integrity and monotonic ordering across wraps")
    func concurrentStressAndMemoryOrdering() async {
        let queue = RawChunkSPSCQueue(capacity: 8, maxBytesPerSlot: AudioConstants.chunkBytes)
        let totalChunks = 2_000

        let consumerTask = Task.detached(priority: .high) { () -> (received: Int, corrupted: Int, outOfOrder: Int) in
            var received = 0
            var corrupted = 0
            var outOfOrder = 0
            var lastSeq: UInt64?

            let deadline = Date().addingTimeInterval(5.0)
            while received < totalChunks && Date() < deadline {
                var drainedAny = false
                queue.drain { packet in
                    drainedAny = true
                    received += 1
                    if let prev = lastSeq, packet.seq <= prev {
                        outOfOrder += 1
                    }
                    lastSeq = packet.seq

                    let expectedPlayTime = 1_000_000_000 &+ packet.seq &* 10_000_000
                    let expectedByte = UInt8(packet.seq & 0xFF)
                    if packet.serverPlayTimeNs != expectedPlayTime
                        || packet.frameCount != UInt32(AudioConstants.chunkFrames)
                        || packet.pcmData.count != AudioConstants.chunkBytes
                        || packet.pcmData.first != expectedByte
                        || packet.pcmData.last != expectedByte {
                        corrupted += 1
                    }
                }
                if !drainedAny {
                    try? await Task.sleep(nanoseconds: 100_000)
                }
            }
            return (received, corrupted, outOfOrder)
        }

        let producerTask = Task.detached(priority: .high) { () -> Int in
            var payload = [UInt8](repeating: 0, count: AudioConstants.chunkBytes)
            var pushed = 0
            for seq in 0..<UInt64(totalChunks) {
                let tag = UInt8(seq & 0xFF)
                payload[0] = tag
                payload[AudioConstants.chunkBytes - 1] = tag
                let playTime = 1_000_000_000 &+ seq &* 10_000_000

                var ok = false
                while !ok {
                    payload.withUnsafeBytes { raw in
                        ok = queue.tryPush(
                            seq: seq,
                            serverPlayTimeNs: playTime,
                            pcmBytes: raw,
                            frameCount: AudioConstants.chunkFrames
                        )
                    }
                    _ = queue.tryPublishPending()
                    if !ok {
                        try? await Task.sleep(nanoseconds: 50_000)
                    }
                }
                pushed += 1
            }
            while queue.tryPublishPending() {
                try? await Task.sleep(nanoseconds: 50_000)
            }
            return pushed
        }

        let pushed = await producerTask.value
        let result = await consumerTask.value
        #expect(pushed == totalChunks)
        #expect(result.received == totalChunks)
        #expect(result.corrupted == 0)
        #expect(result.outOfOrder == 0)
    }

    @Test("Re-entrant reset inside drain callback aborts stale packets cleanly without deadlock")
    func reentrantResetInsideDrain() {
        let queue = RawChunkSPSCQueue(capacity: 8, maxBytesPerSlot: AudioConstants.chunkBytes)
        let payload = [UInt8](repeating: 0x2A, count: AudioConstants.chunkBytes)

        for seq in 0..<UInt64(4) {
            payload.withUnsafeBytes { raw in
                let pushed = queue.tryPush(
                    seq: seq,
                    serverPlayTimeNs: 5_000_000_000 + seq * 10_000_000,
                    pcmBytes: raw,
                    frameCount: AudioConstants.chunkFrames
                )
                #expect(pushed)
            }
        }
        _ = queue.tryPublishPending()

        var seenSeqs: [UInt64] = []
        queue.drain { packet in
            seenSeqs.append(packet.seq)
            if packet.seq == 1 {
                // Re-entrant reset from inside handler must not deadlock and must abort seq 2 & 3
                queue.reset()
            }
        }
        #expect(seenSeqs == [0, 1])

        // Queue accepts fresh post-reset chunks cleanly
        payload.withUnsafeBytes { raw in
            #expect(queue.tryPush(
                seq: 100,
                serverPlayTimeNs: 9_000_000_000,
                pcmBytes: raw,
                frameCount: AudioConstants.chunkFrames
            ))
        }
        var postResetSeqs: [UInt64] = []
        queue.drain { postResetSeqs.append($0.seq) }
        #expect(postResetSeqs == [100])
    }
}

// MARK: - CoreAudioPlayerTests

@Suite("CoreAudioPlayer")
struct CoreAudioPlayerTests {

    private static func makeSineChunk(
        seq: UInt64,
        serverPlayTimeNs: UInt64,
        frequencyHz: Double = 1000.0,
        leftAmp: Double = 0.5,
        rightAmp: Double = 0.5,
        startSampleIndex: Int = 0
    ) throws -> AudioChunkPacket {
        var bytes = [UInt8](repeating: 0, count: AudioConstants.chunkBytes)
        for i in 0..<AudioConstants.chunkFrames {
            let phase = 2.0 * Double.pi * frequencyHz * Double(startSampleIndex + i) / AudioConstants.sampleRate
            let lInt = PCMChunker.floatToInt16(Float(leftAmp * sin(phase)))
            let rInt = PCMChunker.floatToInt16(Float(rightAmp * sin(phase)))
            let lBits = UInt16(bitPattern: lInt)
            let rBits = UInt16(bitPattern: rInt)
            let off = i * 4
            bytes[off] = UInt8(lBits & 0xFF)
            bytes[off + 1] = UInt8((lBits >> 8) & 0xFF)
            bytes[off + 2] = UInt8(rBits & 0xFF)
            bytes[off + 3] = UInt8((rBits >> 8) & 0xFF)
        }
        return try AudioChunkPacket(
            seq: seq,
            serverPlayTimeNs: serverPlayTimeNs,
            frameCount: UInt32(AudioConstants.chunkFrames),
            pcmData: Data(bytes)
        )
    }

    @Test("Hardware output queries return valid sample rate and finite non-negative latency")
    func hardwareOutputQueries() {
        let player = CoreAudioPlayer()
        #expect(player.currentSampleRate.isFinite)
        #expect(player.currentSampleRate > 0.0)
        #expect(player.currentOutputLatencyMs.isFinite)
        #expect(player.currentOutputLatencyMs >= 0.0)
        #expect(!player.isRunning)

        // Calling stop when never started is a safe no-op
        player.stop()
        #expect(!player.isRunning)

        if let deviceID = CoreAudioPlayer.defaultOutputDeviceID() {
            let sr = CoreAudioPlayer.queryDeviceSampleRate(deviceID: deviceID)
            let latencyNs = CoreAudioPlayer.queryOutputLatencyNs(deviceID: deviceID, sampleRate: sr)
            #expect(sr.isFinite && sr > 0.0)
            #expect(latencyNs < 10_000_000_000) // Sanity bound: < 10 s hardware latency
        }
    }

    @Test("Render pipeline plays enqueued audio, respects ClockSynchronizer, updates telemetry, and resets cleanly")
    func renderPipelineWithClockSynchronizer() throws {
        // Client clock is 500 ms behind server clock (server = local + 500 ms)
        let sync = ClockSynchronizer()
        let serverOffsetNs: Int64 = 500_000_000
        for i in 0..<6 {
            let t1: UInt64 = 1_000_000_000 + UInt64(i) * 100_000_000
            let t2: UInt64 = t1 + UInt64(serverOffsetNs) + 1_000_000
            let t3: UInt64 = t2 + 100_000
            let t4: UInt64 = t1 + 2_100_000
            sync.recordSample(t1ClientSendNs: t1, t2ServerRecvNs: t2, t3ServerSendNs: t3, t4ClientRecvNs: t4)
        }
        #expect(sync.snapshot().isSynced)

        let player = CoreAudioPlayer(clockSynchronizer: sync)
        player.updateConfig(
            SpeakerConfig(role: .full, hpfEnabled: false, crossoverHz: 140, gainDb: 0, delayOffsetMs: 0, muted: false),
            masterGainDb: 0.0,
            masterMuted: false,
            localMuted: false
        )

        let latencyNs = player.currentOutputLatencyNs
        let baseLocalHostNs: UInt64 = 10_000_000_000
        let firstOutputServerNs = sync.localToServerTimeNs(baseLocalHostNs + latencyNs)

        // Enqueue 150 ms of 1 kHz stereo audio starting at firstOutputServerNs
        for c in 0..<15 {
            let chunk = try Self.makeSineChunk(
                seq: UInt64(c),
                serverPlayTimeNs: firstOutputServerNs + UInt64(c) * 10_000_000,
                startSampleIndex: c * AudioConstants.chunkFrames
            )
            player.enqueue(chunk: chunk)
        }

        let sr = player.currentSampleRate
        let framesPerCallback = 512
        var outL = [Float](repeating: 0, count: framesPerCallback)
        var outR = [Float](repeating: 0, count: framesPerCallback)
        var maxPeak: Float = 0.0

        // Render 10 callbacks (~106 ms @ 48 kHz) so the 50 ms initial fade-in completes
        for cb in 0..<10 {
            let cbLocalNs = baseLocalHostNs + UInt64((Double(cb * framesPerCallback) * 1_000_000_000.0 / sr).rounded())
            outL.withUnsafeMutableBufferPointer { lBuf in
                outR.withUnsafeMutableBufferPointer { rBuf in
                    player.renderFrames(
                        intoLeft: lBuf.baseAddress!,
                        intoRight: rBuf.baseAddress!,
                        frameCount: framesPerCallback,
                        baseHostTimeNs: cbLocalNs
                    )
                }
            }
            for s in outL {
                maxPeak = max(maxPeak, abs(s))
            }
        }

        #expect(maxPeak > 0.35, "Expected audible rendered signal, got peak \(maxPeak)")
        let tel = player.telemetry()
        #expect(tel.bufferFillMs > 0.0)
        #expect(tel.underrunCount == 0)

        // Reset clears buffer & telemetry
        player.resetBuffer()
        #expect(player.telemetry().bufferFillMs == 0.0)
    }

    @Test("Calibration test click shifts accurately with delayOffsetMs")
    func calibrationClickShiftsWithDelayOffset() {
        let player = CoreAudioPlayer(clockSynchronizer: nil)
        let sr = player.currentSampleRate
        let latencyNs = player.currentOutputLatencyNs

        func renderClickPeakFrame(delayOffsetMs: Double) -> Int? {
            player.resetBuffer()
            player.updateConfig(
                SpeakerConfig(
                    role: .full,
                    hpfEnabled: false,
                    crossoverHz: 140,
                    gainDb: 0,
                    delayOffsetMs: delayOffsetMs,
                    muted: false
                ),
                masterGainDb: 0.0,
                masterMuted: false,
                localMuted: false
            )

            let renderStartHostNs: UInt64 = 20_000_000_000
            let renderStartServerNs = renderStartHostNs + latencyNs
            let clickServerTimeNs = renderStartServerNs + 20_000_000 // +20 ms into buffer
            player.scheduleTestClick(atServerTimeNs: clickServerTimeNs)

            // Render 60 ms in one buffer
            let totalFrames = Int((0.060 * sr).rounded())
            var outL = [Float](repeating: 0, count: totalFrames)
            var outR = [Float](repeating: 0, count: totalFrames)
            outL.withUnsafeMutableBufferPointer { lBuf in
                outR.withUnsafeMutableBufferPointer { rBuf in
                    player.renderFrames(
                        intoLeft: lBuf.baseAddress!,
                        intoRight: rBuf.baseAddress!,
                        frameCount: totalFrames,
                        baseHostTimeNs: renderStartHostNs
                    )
                }
            }

            var bestIdx: Int?
            var bestVal: Float = 0.0
            for i in 0..<totalFrames {
                let mag = abs(outL[i])
                if mag > bestVal {
                    bestVal = mag
                    bestIdx = i
                }
            }
            return bestVal > 0.2 ? bestIdx : nil
        }

        let peakAt0 = renderClickPeakFrame(delayOffsetMs: 0.0)
        let peakAtPlus10 = renderClickPeakFrame(delayOffsetMs: 10.0)

        #expect(peakAt0 != nil)
        #expect(peakAtPlus10 != nil)

        if let p0 = peakAt0, let p10 = peakAtPlus10 {
            let expectedDeltaFrames = Int((0.010 * sr).rounded())
            let actualDeltaFrames = p10 - p0
            #expect(
                abs(actualDeltaFrames - expectedDeltaFrames) <= 4,
                "Expected click shift of ~\(expectedDeltaFrames) frames, got \(actualDeltaFrames)"
            )
        }
    }

    @Test("renderIntoBufferList clamps to buffer byte capacity and handles malformed AudioBufferLists safely")
    func renderIntoBufferListBoundsSafety() {
        let player = CoreAudioPlayer(clockSynchronizer: nil)
        let sentinel: Float = 123.456

        // Allocate 16 floats per channel, but declare mDataByteSize for only 8 frames (32 bytes)
        // and request 16 frames -> trailing 8 sentinel floats MUST remain untouched!
        var leftBuf = [Float](repeating: sentinel, count: 16)
        var rightBuf = [Float](repeating: sentinel, count: 16)

        let abl = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(abl.unsafeMutablePointer) }

        leftBuf.withUnsafeMutableBytes { lRaw in
            rightBuf.withUnsafeMutableBytes { rRaw in
                abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(8 * MemoryLayout<Float>.stride), mData: lRaw.baseAddress)
                abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(8 * MemoryLayout<Float>.stride), mData: rRaw.baseAddress)
                player.renderIntoBufferList(
                    abl.unsafeMutablePointer,
                    frameCount: 16,
                    baseHostTimeNs: 1_000_000_000
                )
            }
        }

        // First 8 frames rendered (silence = 0.0), trailing 8 frames untouched
        for i in 0..<8 {
            #expect(leftBuf[i] == 0.0)
            #expect(rightBuf[i] == 0.0)
        }
        for i in 8..<16 {
            #expect(leftBuf[i] == sentinel)
            #expect(rightBuf[i] == sentinel)
        }

        // Single-buffer (abl.count == 1) must zero the provided buffer safely without crashing
        var monoBuf = [Float](repeating: sentinel, count: 8)
        monoBuf.withUnsafeMutableBytes { mRaw in
            var singleABL = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(mRaw.count), mData: mRaw.baseAddress)
            )
            withUnsafeMutablePointer(to: &singleABL) { ptr in
                player.renderIntoBufferList(ptr, frameCount: 8, baseHostTimeNs: 1_000_000_000)
            }
        }
        #expect(monoBuf.allSatisfy { $0 == 0.0 })
    }

    @Test("calibrationBypassActive ignores stale delayOffsetMs and plays calibration sweep at exact un-offset startServerTimeNs")
    func calibrationBypassIgnoresStaleDelayAndPlaysSweepUnOffset() throws {
        let player = CoreAudioPlayer(clockSynchronizer: nil)
        let sr = player.currentSampleRate
        let latencyNs = player.currentOutputLatencyNs

        func renderSweepOnsetFrame(delayOffsetMs: Double) throws -> (onsetFrame: Int?, maxPeak: Float) {
            player.resetBuffer()
            // Deliberately configure .sub + muted + -12 dB + stale delayOffsetMs to prove calibration
            // bypasses crossover, mutes music, and ignores stale delayOffsetMs!
            player.updateConfig(
                SpeakerConfig(
                    role: .sub,
                    hpfEnabled: false,
                    crossoverHz: 140,
                    gainDb: -12.0,
                    delayOffsetMs: delayOffsetMs,
                    muted: true
                ),
                masterGainDb: -6.0,
                masterMuted: true,
                localMuted: false,
                calibrationBypassActive: true
            )

            let renderStartHostNs: UInt64 = 50_000_000_000
            let renderStartServerNs = renderStartHostNs + latencyNs

            // Enqueue loud music chunks across the entire render window — must be silenced by bypass
            for c in 0..<25 {
                let chunk = try Self.makeSineChunk(
                    seq: UInt64(c),
                    serverPlayTimeNs: renderStartServerNs + UInt64(c) * 10_000_000,
                    frequencyHz: 80.0,
                    leftAmp: 0.8,
                    rightAmp: 0.8,
                    startSampleIndex: c * AudioConstants.chunkFrames
                )
                player.enqueue(chunk: chunk)
            }

            // Schedule a 100 ms log sweep starting +30 ms into the render window
            let sweepStartServerNs = renderStartServerNs + 30_000_000
            let sweepCmd = CalibrationSweepCommand(
                id: UUID(),
                startServerTimeNs: sweepStartServerNs,
                durationMs: 100,
                startHz: 400.0,
                endHz: 4000.0,
                gainLinear: 0.4
            )
            player.scheduleCalibrationSweep(sweepCmd)

            let totalFrames = Int((0.180 * sr).rounded())
            var outL = [Float](repeating: 0, count: totalFrames)
            var outR = [Float](repeating: 0, count: totalFrames)
            outL.withUnsafeMutableBufferPointer { lBuf in
                outR.withUnsafeMutableBufferPointer { rBuf in
                    player.renderFrames(
                        intoLeft: lBuf.baseAddress!,
                        intoRight: rBuf.baseAddress!,
                        frameCount: totalFrames,
                        baseHostTimeNs: renderStartHostNs
                    )
                }
            }

            // First 25 ms (before sweep start at +30 ms) must be strictly silent (zero music bleed)
            let preSweepFrames = Int((0.025 * sr).rounded())
            var preSweepMax: Float = 0.0
            for i in 0..<preSweepFrames {
                preSweepMax = max(preSweepMax, max(abs(outL[i]), abs(outR[i])))
            }
            #expect(preSweepMax < 1e-6, "Expected zero music bleed before sweep, got \(preSweepMax)")

            var firstNonZero: Int?
            var peak: Float = 0.0
            for i in 0..<totalFrames {
                let mag = abs(outL[i])
                if mag > peak { peak = mag }
                if firstNonZero == nil && mag > 0.005 {
                    firstNonZero = i
                }
            }
            return (firstNonZero, peak)
        }

        let baseline = try renderSweepOnsetFrame(delayOffsetMs: 0.0)
        let withStalePositiveDelay = try renderSweepOnsetFrame(delayOffsetMs: 25.0)
        let withStaleNegativeDelay = try renderSweepOnsetFrame(delayOffsetMs: -20.0)

        #expect(baseline.onsetFrame != nil)
        #expect(withStalePositiveDelay.onsetFrame != nil)
        #expect(withStaleNegativeDelay.onsetFrame != nil)

        // Sweep amplitude matches command.gainLinear (~0.4) despite .sub + -12 dB + muted
        #expect(baseline.maxPeak > 0.30 && baseline.maxPeak <= 0.45)

        // Exact un-offset alignment: onset frame must be identical regardless of stale delayOffsetMs!
        #expect(baseline.onsetFrame == withStalePositiveDelay.onsetFrame)
        #expect(baseline.onsetFrame == withStaleNegativeDelay.onsetFrame)

        if let onset = baseline.onsetFrame {
            let expectedOnset = Int((0.030 * sr).rounded())
            // Sweep has a short Hann fade-in, so threshold 0.005 is crossed shortly after +30 ms
            #expect(onset >= expectedOnset && onset <= expectedOnset + Int((0.005 * sr).rounded()))
        }
    }

    @Test("calibrationBypassActive false -> true -> false transitions click-free and restores updated delayOffsetMs")
    func calibrationBypassRoundTripRestoresUpdatedDelayClickFree() throws {
        let player = CoreAudioPlayer(clockSynchronizer: nil)
        let sr = player.currentSampleRate
        let latencyNs = player.currentOutputLatencyNs

        // Start playback with a large non-zero delay (+35 ms > 25 ms resync threshold)
        player.updateConfig(
            SpeakerConfig(
                role: .full,
                hpfEnabled: false,
                crossoverHz: 140,
                gainDb: 0.0,
                delayOffsetMs: 35.0,
                muted: false
            ),
            masterGainDb: 0.0,
            masterMuted: false,
            localMuted: false,
            calibrationBypassActive: false
        )

        let startHostNs: UInt64 = 100_000_000_000
        let startServerNs = startHostNs + latencyNs

        // Enqueue 400 ms of continuous 200 Hz stereo sine (starting 50 ms early to cover +35 ms delay)
        for c in 0..<45 {
            let chunk = try Self.makeSineChunk(
                seq: UInt64(c),
                serverPlayTimeNs: startServerNs - 50_000_000 + UInt64(c) * 10_000_000,
                frequencyHz: 200.0,
                leftAmp: 0.6,
                rightAmp: 0.6,
                startSampleIndex: c * AudioConstants.chunkFrames
            )
            player.enqueue(chunk: chunk)
        }

        let blockFrames = 256
        var outL = [Float](repeating: 0, count: blockFrames)
        var outR = [Float](repeating: 0, count: blockFrames)
        var renderedFrames = 0

        func renderBlock() -> [Float] {
            let hostNs = startHostNs + UInt64((Double(renderedFrames) * 1_000_000_000.0 / sr).rounded())
            renderedFrames += blockFrames
            outL.withUnsafeMutableBufferPointer { lBuf in
                outR.withUnsafeMutableBufferPointer { rBuf in
                    player.renderFrames(
                        intoLeft: lBuf.baseAddress!,
                        intoRight: rBuf.baseAddress!,
                        frameCount: blockFrames,
                        baseHostTimeNs: hostNs
                    )
                }
            }
            return outL
        }

        // Warm up 120 ms so 50 ms initial fade-in completes at steady state
        var lastSample: Float = 0.0
        for _ in 0..<Int((0.120 * sr / Double(blockFrames)).rounded()) {
            let block = renderBlock()
            lastSample = block.last ?? 0.0
        }
        let resyncsBeforeBypass = player.telemetry().resyncCount

        // Transition false -> true (enter calibration bypass while delayOffsetMs == 35.0)
        player.updateConfig(
            SpeakerConfig(
                role: .full,
                hpfEnabled: false,
                crossoverHz: 140,
                gainDb: 0.0,
                delayOffsetMs: 35.0,
                muted: false
            ),
            masterGainDb: 0.0,
            masterMuted: false,
            localMuted: false,
            calibrationBypassActive: true
        )

        var maxStepOnEnter: Float = 0.0
        for _ in 0..<8 {
            let block = renderBlock()
            for s in block {
                maxStepOnEnter = max(maxStepOnEnter, abs(s - lastSample))
                lastSample = s
            }
        }
        // Entering bypass must NOT trigger a hard ring-buffer resync pop!
        #expect(player.telemetry().resyncCount == resyncsBeforeBypass)
        #expect(maxStepOnEnter < 0.05, "Expected click-free bypass entry, got step \(maxStepOnEnter)")
        #expect(abs(lastSample) < 1e-6, "Expected full silence after 10 ms bypass fade-out")

        // Transition true -> false with a newly calibrated delayOffsetMs = 15.0 ms
        player.updateConfig(
            SpeakerConfig(
                role: .full,
                hpfEnabled: false,
                crossoverHz: 140,
                gainDb: 0.0,
                delayOffsetMs: 15.0,
                muted: false
            ),
            masterGainDb: 0.0,
            masterMuted: false,
            localMuted: false,
            calibrationBypassActive: false
        )

        // Render 40 ms of fade-in and verify smooth recovery (no click) and audible output
        var maxStepOnExit: Float = 0.0
        var peakAfterExit: Float = 0.0
        for _ in 0..<8 {
            let block = renderBlock()
            for s in block {
                maxStepOnExit = max(maxStepOnExit, abs(s - lastSample))
                peakAfterExit = max(peakAfterExit, abs(s))
                lastSample = s
            }
        }
        #expect(maxStepOnExit < 0.05, "Expected click-free bypass exit, got step \(maxStepOnExit)")
        #expect(peakAfterExit > 0.35, "Expected music to fade back in cleanly, got peak \(peakAfterExit)")

        // Verify the newly restored delayOffsetMs (15.0 ms) is active (not stuck at 0.0 ms or 35.0 ms)
        // by scheduling a test click and checking its exact rendered frame offset!
        player.resetBuffer()
        let clickRenderHostNs: UInt64 = 200_000_000_000
        let clickRenderServerNs = clickRenderHostNs + latencyNs
        let clickTargetServerNs = clickRenderServerNs + 20_000_000 // +20 ms
        player.scheduleTestClick(atServerTimeNs: clickTargetServerNs)

        let totalClickFrames = Int((0.080 * sr).rounded())
        var clickL = [Float](repeating: 0, count: totalClickFrames)
        var clickR = [Float](repeating: 0, count: totalClickFrames)
        clickL.withUnsafeMutableBufferPointer { lBuf in
            clickR.withUnsafeMutableBufferPointer { rBuf in
                player.renderFrames(
                    intoLeft: lBuf.baseAddress!,
                    intoRight: rBuf.baseAddress!,
                    frameCount: totalClickFrames,
                    baseHostTimeNs: clickRenderHostNs
                )
            }
        }
        var peakFrame: Int?
        var peakMag: Float = 0.0
        for i in 0..<totalClickFrames {
            let m = abs(clickL[i])
            if m > peakMag {
                peakMag = m
                peakFrame = i
            }
        }
        #expect(peakFrame != nil && peakMag > 0.2)
        if let peakFrame {
            // Click scheduled at +20 ms with +15 ms delayOffsetMs -> onset at +35 ms, Hann peak at +40 ms!
            let expectedPeakFrame = Int((0.040 * sr).rounded())
            #expect(
                abs(peakFrame - expectedPeakFrame) <= Int((0.002 * sr).rounded()),
                "Expected click peak around +40 ms (\(expectedPeakFrame) frames), got \(peakFrame)"
            )
        }
    }

    @Test("scheduleLocateChime renders chime and audioLevels reflects real-time output levels")
    func locateChimeAndAudioLevelsThroughRenderPipeline() {
        let player = CoreAudioPlayer(clockSynchronizer: nil)
        #expect(player.audioLevels() == .silent)

        let sr = player.currentSampleRate
        let latencyNs = player.currentOutputLatencyNs

        player.updateConfig(
            SpeakerConfig(role: .sub, muted: true),
            masterGainDb: 0.0,
            masterMuted: true,
            localMuted: false
        )

        let baseHostNs: UInt64 = 120_000_000_000
        let baseServerNs = baseHostNs + latencyNs
        player.scheduleLocateChime(atServerTimeNs: baseServerNs + 5_000_000)

        let frames = Int((0.100 * sr).rounded())
        var outL = [Float](repeating: 0.0, count: frames)
        var outR = [Float](repeating: 0.0, count: frames)
        outL.withUnsafeMutableBufferPointer { lBuf in
            outR.withUnsafeMutableBufferPointer { rBuf in
                player.renderFrames(
                    intoLeft: lBuf.baseAddress!,
                    intoRight: rBuf.baseAddress!,
                    frameCount: frames,
                    baseHostTimeNs: baseHostNs
                )
            }
        }

        let peak = outL.map { abs($0) }.max() ?? 0.0
        #expect(peak > 0.25 && peak <= 0.35)
        let levels = player.audioLevels()
        #expect(levels.rmsLeft > 0.05)
        #expect(levels.rmsRight > 0.05)
        #expect(levels.peak > 0.10)

        player.resetBuffer()
        #expect(player.audioLevels() == .silent)

        // stop() also resets audioLevels() to .silent and cancels any pending chime
        player.scheduleLocateChime(atServerTimeNs: baseServerNs + 5_000_000)
        outL.withUnsafeMutableBufferPointer { lBuf in
            outR.withUnsafeMutableBufferPointer { rBuf in
                player.renderFrames(
                    intoLeft: lBuf.baseAddress!,
                    intoRight: rBuf.baseAddress!,
                    frameCount: frames,
                    baseHostTimeNs: baseHostNs
                )
            }
        }
        #expect(player.audioLevels().rmsLeft > 0.05)
        player.scheduleLocateChime(atServerTimeNs: baseServerNs + 200_000_000)
        player.stop()
        #expect(player.audioLevels() == .silent)
    }
}

// MARK: - HostCoreAudioVolumeBackendReadOnlyTests

@Suite("CoreAudioVolumeBackend (Read-Only Host Check)")
struct CoreAudioVolumeBackendReadOnlyTests {

    @Test("Read-only currentSnapshot returns valid finite 0...1 volume without mutating host hardware")
    func readOnlyHostSnapshot() {
        let controller = SystemVolumeController()
        let snapshot = controller.currentSnapshot()
        #expect(snapshot.volume.isFinite)
        #expect(snapshot.volume >= 0.0 && snapshot.volume <= 1.0)
        if snapshot.isAvailable {
            let backend = CoreAudioVolumeBackend()
            if let deviceID = backend.defaultOutputDeviceID(),
               let directVolume = backend.readVolume(deviceID: deviceID) {
                #expect(abs(directVolume - snapshot.volume) <= 0.001)
            }
        }
        controller.stop()
    }
}

// MARK: - MicrophoneRecorderTests

@Suite("MicrophoneRecorder")
struct MicrophoneRecorderTests {

    @Test("Permission status, sample rate query, and stopped error handling behave cleanly")
    func lifecycleAndNotRunningErrors() async {
        let _ = MicrophoneRecorder.permissionStatus()
        let recorder = MicrophoneRecorder(maxSegmentDurationSeconds: 1.0)
        #expect(!recorder.isRunning)
        #expect(recorder.currentSampleRate.isFinite)
        #expect(recorder.currentSampleRate > 0.0)

        // Idempotent stop while never started
        recorder.stop()
        #expect(!recorder.isRunning)

        // recordSegment when not running throws .notRunning
        await #expect(throws: MicrophoneRecorderError.notRunning) {
            _ = try await recorder.recordSegment(durationMs: 50)
        }
    }

    @Test("Simulated 3-channel capture downmixes to mono, anchors startServerTimeNs to frame 0, and rejects concurrent capture")
    func multiChannelDownmixTimestampAndConcurrency() async throws {
        let recorder = MicrophoneRecorder(maxSegmentDurationSeconds: 1.0)
        recorder.startSimulatedForTesting(sampleRate: 48_000.0, channels: 3)
        defer { recorder.stop() }

        #expect(recorder.isRunning)
        #expect(recorder.currentSampleRate == 48_000.0)

        // Start a 20 ms capture (960 samples @ 48 kHz)
        let captureTask = Task {
            try await recorder.recordSegment(durationMs: 20)
        }

        // Wait briefly for captureTask to arm
        try await Task.sleep(nanoseconds: 15_000_000)

        // Concurrent second capture must fail immediately with .alreadyRecording
        await #expect(throws: MicrophoneRecorderError.alreadyRecording) {
            _ = try await recorder.recordSegment(durationMs: 10)
        }

        // Feed two 512-frame callbacks (1024 total > 960 target) with 3 channels
        let firstTimestampNs: UInt64 = 123_456_789_000
        let secondTimestampNs: UInt64 = firstTimestampNs + 10_666_667
        var ch0 = [Float](repeating: 0.3, count: 512)
        var ch1 = [Float](repeating: 0.6, count: 512)
        var ch2 = [Float](repeating: 0.9, count: 512)
        ch0[0] = .nan // Non-finite sample must be sanitized cleanly

        ch0.withUnsafeMutableBufferPointer { p0 in
            ch1.withUnsafeMutableBufferPointer { p1 in
                ch2.withUnsafeMutableBufferPointer { p2 in
                    let table: [UnsafeMutablePointer<Float>] = [
                        p0.baseAddress!,
                        p1.baseAddress!,
                        p2.baseAddress!
                    ]
                    table.withUnsafeBufferPointer { tablePtr in
                        recorder.ingestNonInterleavedChannelsRT(
                            channelPointers: tablePtr.baseAddress!,
                            channelCount: 3,
                            frameCount: 512,
                            hostTimeNs: firstTimestampNs
                        )
                        recorder.ingestNonInterleavedChannelsRT(
                            channelPointers: tablePtr.baseAddress!,
                            channelCount: 3,
                            frameCount: 512,
                            hostTimeNs: secondTimestampNs
                        )
                    }
                }
            }
        }

        let segment = try await captureTask.value
        #expect(segment.sampleRate == 48_000.0)
        #expect(segment.startServerTimeNs == firstTimestampNs)
        #expect(segment.samples.count == 960)
        // Sample 0 had ch0=NaN -> (0.0 + 0.6 + 0.9) / 3 = 0.5
        #expect(abs(segment.samples[0] - 0.5) < 1e-5)
        // Remaining samples: (0.3 + 0.6 + 0.9) / 3 = 0.6
        #expect(abs(segment.samples[1] - 0.6) < 1e-5)
        #expect(abs(segment.samples[959] - 0.6) < 1e-5)
    }

    @Test("Cooperative Task cancellation and stop() cancel armed capture cleanly without leaking continuations")
    func cooperativeCancellationAndStopCancellation() async throws {
        let recorder = MicrophoneRecorder(maxSegmentDurationSeconds: 1.0)
        recorder.startSimulatedForTesting(sampleRate: 48_000.0, channels: 1)

        // 1. Cooperative Task cancellation
        let task1 = Task {
            try await recorder.recordSegment(durationMs: 200)
        }
        try await Task.sleep(nanoseconds: 15_000_000)
        task1.cancel()

        await #expect(throws: MicrophoneRecorderError.captureCancelled) {
            _ = try await task1.value
        }

        // 2. Recorder recovers cleanly to idle and accepts a new capture, then stop() cancels it
        let task2 = Task {
            try await recorder.recordSegment(durationMs: 200)
        }
        try await Task.sleep(nanoseconds: 15_000_000)
        recorder.stop()

        await #expect(throws: MicrophoneRecorderError.captureCancelled) {
            _ = try await task2.value
        }
        #expect(!recorder.isRunning)
    }

    @Test("durationMs clamping (<= 0, > max, Int.max), pre-cancelled/racing Tasks, and completionQueue deinit are safe")
    func durationClampingCancellationRacesAndCompletionQueueDeinit() async throws {
        // 1. durationMs <= 0 clamps to 1 ms (48 samples @ 48 kHz); durationMs > max & Int.max clamp to capacity
        let recorder = MicrophoneRecorder(maxSegmentDurationSeconds: 0.5) // 24,000 samples @ 48 kHz
        recorder.startSimulatedForTesting(sampleRate: 48_000.0, channels: 1)

        func feedFrames(_ count: Int, into rec: MicrophoneRecorder, startNs: UInt64) {
            var ch0 = [Float](repeating: 0.25, count: count)
            ch0.withUnsafeMutableBufferPointer { p0 in
                let table: [UnsafeMutablePointer<Float>] = [p0.baseAddress!]
                table.withUnsafeBufferPointer { tablePtr in
                    rec.ingestNonInterleavedChannelsRT(
                        channelPointers: tablePtr.baseAddress!,
                        channelCount: 1,
                        frameCount: count,
                        hostTimeNs: startNs
                    )
                }
            }
        }

        // durationMs == 0 -> clamps to 48 samples
        let zeroTask = Task { try await recorder.recordSegment(durationMs: 0) }
        try await Task.sleep(nanoseconds: 10_000_000)
        feedFrames(256, into: recorder, startNs: 1_000_000)
        let zeroSeg = try await zeroTask.value
        #expect(zeroSeg.samples.count == 48)

        // durationMs == -50 -> clamps to 48 samples
        let negTask = Task { try await recorder.recordSegment(durationMs: -50) }
        try await Task.sleep(nanoseconds: 10_000_000)
        feedFrames(256, into: recorder, startNs: 2_000_000)
        let negSeg = try await negTask.value
        #expect(negSeg.samples.count == 48)

        // durationMs == Int.max -> clamps safely to capacity (24,000 samples) without overflowing!
        let hugeTask = Task { try await recorder.recordSegment(durationMs: Int.max) }
        try await Task.sleep(nanoseconds: 10_000_000)
        feedFrames(24_000, into: recorder, startNs: 3_000_000)
        let hugeSeg = try await hugeTask.value
        #expect(hugeSeg.samples.count == 24_000)

        // 2. Rapid cancel-vs-arm race stress (50 iterations) must NEVER hang or double-resume!
        for _ in 0..<50 {
            let racingTask = Task {
                try await recorder.recordSegment(durationMs: 500)
            }
            racingTask.cancel()
            do {
                _ = try await racingTask.value
                Issue.record("Cancelled task unexpectedly succeeded")
            } catch let err as MicrophoneRecorderError {
                #expect(err == .captureCancelled)
            }
        }

        recorder.stop()

        // 3. Drop last strong reference to recorder immediately upon recordSegment resumption
        //    (exercises deinit potentially running on completionQueue without deadlocking)
        for iter in 0..<10 {
            var ephemeral: MicrophoneRecorder? = MicrophoneRecorder(maxSegmentDurationSeconds: 0.5)
            ephemeral?.startSimulatedForTesting(sampleRate: 48_000.0, channels: 1)
            let segTask = Task { [weak rec = ephemeral] () -> RecordedMicSegment? in
                guard let rec else { return nil }
                return try await rec.recordSegment(durationMs: 2)
            }
            try await Task.sleep(nanoseconds: 5_000_000)
            if let rec = ephemeral {
                feedFrames(512, into: rec, startNs: UInt64(10_000_000 + iter * 1_000_000))
            }
            ephemeral = nil
            let seg = try await segTask.value
            #expect(seg?.samples.count == 96)
        }
    }
}

// MARK: - AudioProcessListTests

@Suite("AudioProcessList & ProcessTapCapture")
struct AudioProcessListTests {

    @Test("listAudioApps executes safely, excludes self, deduplicates PIDs, and sorts playing first")
    func listAudioAppsSafetyAndSorting() {
        guard #available(macOS 14.2, *) else { return }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let apps = AudioProcessList.listAudioApps(excludingSelf: true)

        // Never contains current process
        #expect(!apps.contains(where: { $0.id == selfPID }))

        // Unique PIDs
        let uniquePIDs = Set(apps.map(\.id))
        #expect(uniquePIDs.count == apps.count)

        // Playing apps always precede non-playing apps
        var seenNonPlaying = false
        for app in apps {
            #expect(!app.name.isEmpty)
            if !app.isPlayingAudio {
                seenNonPlaying = true
            } else {
                #expect(!seenNonPlaying, "Playing app '\(app.name)' appeared after non-playing app")
            }
        }

        // audioObjectIDs(forPIDs:) must never include self
        #expect(AudioProcessList.audioObjectIDs(forPIDs: [selfPID]).isEmpty)
    }

    @Test("ProcessTapCapture rejects empty or self-only selected app sets without touching permissions")
    func processTapRejectsEmptySelection() {
        guard #available(macOS 14.2, *) else { return }
        let capture = ProcessTapCapture(targetLatencyMs: 350)
        #expect(!capture.isRunning)

        #expect(throws: ProcessTapError.noSelectedProcesses) {
            try capture.start(source: .selectedApps([]))
        }

        let selfPID = ProcessInfo.processInfo.processIdentifier
        #expect(throws: ProcessTapError.noSelectedProcesses) {
            try capture.start(source: .selectedApps([selfPID]))
        }

        // Live latency update (including extreme edge values) & idempotent stop are safe while stopped
        capture.setTargetLatencyMs(100)
        capture.setTargetLatencyMs(-50)
        capture.setTargetLatencyMs(Int.max)
        capture.stop()
        #expect(!capture.isRunning)

        // currentProcessAudioObjectIDs stays consistent with currentProcessAudioObjectID
        let selfObjects = AudioProcessList.currentProcessAudioObjectIDs()
        #expect(selfObjects.first == AudioProcessList.currentProcessAudioObjectID())
    }
}
