import AudioToolbox
import CoreAudio
import Foundation
import MeshCore
import os

// MARK: - CaptureSourceMode

/// Selects which macOS system audio sources `ProcessTapCapture` captures.
public enum CaptureSourceMode: Equatable, Sendable {
    /// Captures all system output audio except MeshAudio's own process.
    case allSystem
    /// Captures only the specified process IDs (always excluding MeshAudio itself).
    case selectedApps(Set<pid_t>)
}

// MARK: - ProcessTapError

/// Errors thrown while configuring or starting a CoreAudio Process Tap capture session.
public enum ProcessTapError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedOS
    case noSelectedProcesses
    case tapCreationFailed(OSStatus)
    case aggregateCreationFailed(OSStatus)
    case ioProcCreationFailed(OSStatus)
    case startFailed(OSStatus)
    case formatReadFailed(OSStatus)
    case converterCreationFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .unsupportedOS:
            return "CoreAudio Process Tap requires macOS 14.2 or later."
        case .noSelectedProcesses:
            return "No eligible audio processes were found for the selected capture source."
        case .tapCreationFailed(let status):
            return "Failed to create CoreAudio process tap (OSStatus \(status))."
        case .aggregateCreationFailed(let status):
            return "Failed to create private aggregate audio device (OSStatus \(status))."
        case .ioProcCreationFailed(let status):
            return "Failed to install CoreAudio IOProc (OSStatus \(status))."
        case .startFailed(let status):
            return "Failed to start CoreAudio tap aggregate device (OSStatus \(status))."
        case .formatReadFailed(let status):
            return "Failed to read tap stream format or UID (OSStatus \(status))."
        case .converterCreationFailed(let status):
            return "Failed to configure audio sample-rate converter (OSStatus \(status))."
        }
    }
}

// MARK: - PCMChunker

/// Real-time-safe audio converter, resampler, and fixed-size 480-frame (10 ms @ 48 kHz)
/// interleaved Int16 stereo chunker.
///
/// Design:
/// - Pre-allocates all working buffers in `init`; `process*` methods perform zero heap
///   allocations on the hot callback path when using the zero-copy `emitRaw` callback.
/// - Handles interleaved Float32, non-interleaved Float32, mono Float32 (duplicated to L/R),
///   and Int16 fallback inputs from CoreAudio `AudioBufferList`s.
/// - Resamples arbitrary input rates (e.g. 44.1 kHz, 96 kHz) to 48 kHz using stateful
///   4-point Catmull-Rom / Hermite cubic interpolation (with a Butterworth anti-aliasing LPF
///   when downsampling).
/// - Back-dates every emitted chunk's host timestamp accurately across arbitrary CoreAudio
///   callback sizes (e.g. 512 frames -> 480-frame chunks) with zero cumulative drift.
public final class PCMChunker {

    private static let historyFrames: Int = 4
    private static let maxBlockFrames: Int = 4096

    public let inputSampleRate: Double
    public let outputSampleRate: Double
    public let chunkFrames: Int

    private let needsResampling: Bool
    private let needsAntiAliasFilter: Bool
    private let resampleStep: Double

    // Pre-allocated input stereo buffers with 4-frame history prefix for Hermite resampling
    private let inputCapacity: Int
    private let inputLeft: UnsafeMutablePointer<Float>
    private let inputRight: UnsafeMutablePointer<Float>

    // Optional anti-aliasing LPF for downsampling (e.g. 96 kHz -> 48 kHz)
    private var aaFilterL: BiquadFilter
    private var aaFilterR: BiquadFilter

    // Stateful fractional read phase relative to frame 0 of the current input block
    private var readPhase: Double = 0.0

    // Pre-allocated interleaved stereo Int16 staging buffer (exact chunk size: 480 * 2 Int16s)
    private let stagingPCM: UnsafeMutablePointer<Int16>
    private var stagedFrames: Int = 0
    private var nextSeq: UInt64 = 0

    public init(
        inputSampleRate: Double,
        outputSampleRate: Double = AudioConstants.sampleRate,
        chunkFrames: Int = AudioConstants.chunkFrames
    ) {
        let validInSR = (inputSampleRate.isFinite && inputSampleRate > 0.0)
            ? inputSampleRate
            : AudioConstants.sampleRate
        let validOutSR = (outputSampleRate.isFinite && outputSampleRate > 0.0)
            ? outputSampleRate
            : AudioConstants.sampleRate
        let validChunkFrames = max(1, chunkFrames)

        self.inputSampleRate = validInSR
        self.outputSampleRate = validOutSR
        self.chunkFrames = validChunkFrames
        self.needsResampling = abs(validInSR - validOutSR) > 1e-6
        self.needsAntiAliasFilter = validInSR > validOutSR * 1.05
        self.resampleStep = validInSR / validOutSR

        self.inputCapacity = Self.historyFrames + Self.maxBlockFrames
        self.inputLeft = UnsafeMutablePointer<Float>.allocate(capacity: inputCapacity)
        self.inputRight = UnsafeMutablePointer<Float>.allocate(capacity: inputCapacity)
        self.inputLeft.initialize(repeating: 0.0, count: inputCapacity)
        self.inputRight.initialize(repeating: 0.0, count: inputCapacity)

        self.aaFilterL = BiquadFilter.butterworthLowPass(
            cutoffHz: 0.45 * validOutSR,
            sampleRate: validInSR
        )
        self.aaFilterR = BiquadFilter.butterworthLowPass(
            cutoffHz: 0.45 * validOutSR,
            sampleRate: validInSR
        )

        self.stagingPCM = UnsafeMutablePointer<Int16>.allocate(capacity: validChunkFrames * 2)
        self.stagingPCM.initialize(repeating: 0, count: validChunkFrames * 2)
    }

    deinit {
        inputLeft.deinitialize(count: inputCapacity)
        inputLeft.deallocate()
        inputRight.deinitialize(count: inputCapacity)
        inputRight.deallocate()
        stagingPCM.deinitialize(count: chunkFrames * 2)
        stagingPCM.deallocate()
    }

    /// Resets resampling history, staging buffer, and sequence counter.
    public func reset() {
        for i in 0..<Self.historyFrames {
            inputLeft[i] = 0.0
            inputRight[i] = 0.0
        }
        aaFilterL.reset()
        aaFilterR.reset()
        readPhase = 0.0
        stagedFrames = 0
        nextSeq = 0
    }

    /// Number of output frames currently staged waiting to complete the next chunk.
    public var bufferedOutputFrames: Int {
        stagedFrames
    }

    /// Clamps a Float32 sample in `[-1.0, 1.0]` and converts it to Int16 in `[-32767, 32767]`.
    @inline(__always)
    public static func floatToInt16(_ sample: Float) -> Int16 {
        guard sample.isFinite else { return 0 }
        let clamped = min(max(sample, -1.0), 1.0)
        let scaled = (clamped * 32767.0).rounded()
        return Int16(min(max(scaled, -32767.0), 32767.0))
    }

    // MARK: - Zero-Allocation Real-Time Entry Points

    /// Processes a CoreAudio `AudioBufferList` on the real-time IO thread without allocating.
    public func processAudioBufferList(
        _ bufferList: UnsafePointer<AudioBufferList>,
        frameCount: Int,
        format: AudioStreamBasicDescription,
        inputHostTimeNs: UInt64,
        targetLatencyNs: UInt64,
        emitRaw: (UInt64, UInt64, UnsafeRawBufferPointer, Int) -> Void
    ) {
        guard frameCount > 0 else { return }

        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
        guard !abl.isEmpty else { return }

        let isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let bitsPerChannel = format.mBitsPerChannel

        if isFloat && bitsPerChannel == 32 {
            if abl.count >= 2,
               abl[0].mNumberChannels == 1,
               abl[1].mNumberChannels == 1,
               let leftData = abl[0].mData,
               let rightData = abl[1].mData {
                let leftPtr = leftData.assumingMemoryBound(to: Float.self)
                let rightPtr = rightData.assumingMemoryBound(to: Float.self)
                let maxFramesL = Int(abl[0].mDataByteSize) / MemoryLayout<Float>.stride
                let maxFramesR = Int(abl[1].mDataByteSize) / MemoryLayout<Float>.stride
                let safeFrames = min(frameCount, min(maxFramesL, maxFramesR))
                processNonInterleavedFloat32(
                    left: leftPtr,
                    right: rightPtr,
                    frameCount: safeFrames,
                    inputHostTimeNs: inputHostTimeNs,
                    targetLatencyNs: targetLatencyNs,
                    emitRaw: emitRaw
                )
            } else if let data = abl[0].mData {
                let channels = max(1, Int(abl[0].mNumberChannels))
                let floatPtr = data.assumingMemoryBound(to: Float.self)
                let maxFrames = Int(abl[0].mDataByteSize) / (channels * MemoryLayout<Float>.stride)
                let safeFrames = min(frameCount, maxFrames)
                processInterleavedFloat32(
                    floatPtr,
                    channels: channels,
                    frameCount: safeFrames,
                    inputHostTimeNs: inputHostTimeNs,
                    targetLatencyNs: targetLatencyNs,
                    emitRaw: emitRaw
                )
            }
        } else if !isFloat && bitsPerChannel == 16 {
            // Fallback for 16-bit integer linear PCM taps
            let scale: Float = 1.0 / 32768.0
            if abl.count >= 2,
               abl[0].mNumberChannels == 1,
               abl[1].mNumberChannels == 1,
               let leftData = abl[0].mData,
               let rightData = abl[1].mData {
                let leftPtr = leftData.assumingMemoryBound(to: Int16.self)
                let rightPtr = rightData.assumingMemoryBound(to: Int16.self)
                let maxFramesL = Int(abl[0].mDataByteSize) / MemoryLayout<Int16>.stride
                let maxFramesR = Int(abl[1].mDataByteSize) / MemoryLayout<Int16>.stride
                let safeFrames = min(frameCount, min(maxFramesL, maxFramesR))
                processSamples(
                    frameCount: safeFrames,
                    inputHostTimeNs: inputHostTimeNs,
                    targetLatencyNs: targetLatencyNs,
                    emitRaw: emitRaw
                ) { i in
                    (Float(leftPtr[i]) * scale, Float(rightPtr[i]) * scale)
                }
            } else if let data = abl[0].mData {
                let channels = max(1, Int(abl[0].mNumberChannels))
                let intPtr = data.assumingMemoryBound(to: Int16.self)
                let maxFrames = Int(abl[0].mDataByteSize) / (channels * MemoryLayout<Int16>.stride)
                let safeFrames = min(frameCount, maxFrames)
                processSamples(
                    frameCount: safeFrames,
                    inputHostTimeNs: inputHostTimeNs,
                    targetLatencyNs: targetLatencyNs,
                    emitRaw: emitRaw
                ) { i in
                    let base = i * channels
                    let l = Float(intPtr[base]) * scale
                    let r = channels >= 2 ? Float(intPtr[base + 1]) * scale : l
                    return (l, r)
                }
            }
        }
    }

    /// Processes interleaved Float32 samples (mono duplicated to stereo, or >=2 channels taking ch 0/1).
    public func processInterleavedFloat32(
        _ samples: UnsafePointer<Float>,
        channels: Int,
        frameCount: Int,
        inputHostTimeNs: UInt64,
        targetLatencyNs: UInt64,
        emitRaw: (UInt64, UInt64, UnsafeRawBufferPointer, Int) -> Void
    ) {
        guard frameCount > 0, channels > 0 else { return }
        if channels == 1 {
            processSamples(
                frameCount: frameCount,
                inputHostTimeNs: inputHostTimeNs,
                targetLatencyNs: targetLatencyNs,
                emitRaw: emitRaw
            ) { i in
                let s = samples[i]
                return (s, s)
            }
        } else {
            processSamples(
                frameCount: frameCount,
                inputHostTimeNs: inputHostTimeNs,
                targetLatencyNs: targetLatencyNs,
                emitRaw: emitRaw
            ) { i in
                let base = i * channels
                return (samples[base], samples[base + 1])
            }
        }
    }

    /// Processes non-interleaved stereo Float32 buffers.
    public func processNonInterleavedFloat32(
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        frameCount: Int,
        inputHostTimeNs: UInt64,
        targetLatencyNs: UInt64,
        emitRaw: (UInt64, UInt64, UnsafeRawBufferPointer, Int) -> Void
    ) {
        guard frameCount > 0 else { return }
        processSamples(
            frameCount: frameCount,
            inputHostTimeNs: inputHostTimeNs,
            targetLatencyNs: targetLatencyNs,
            emitRaw: emitRaw
        ) { i in
            (left[i], right[i])
        }
    }

    // MARK: - Convenience Packet-Producing Wrappers (for Unit Tests & Non-RT Callers)

    /// Processes interleaved Float32 samples and returns all completed `AudioChunkPacket`s.
    public func processInterleaved(
        _ samples: [Float],
        channels: Int,
        inputHostTimeNs: UInt64,
        targetLatencyNs: UInt64
    ) -> [AudioChunkPacket] {
        guard channels > 0 else { return [] }
        let frameCount = samples.count / channels
        guard frameCount > 0 else { return [] }
        var packets: [AudioChunkPacket] = []
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            processInterleavedFloat32(
                base,
                channels: channels,
                frameCount: frameCount,
                inputHostTimeNs: inputHostTimeNs,
                targetLatencyNs: targetLatencyNs
            ) { seq, serverPlayTimeNs, pcmBytes, frames in
                if let packet = try? AudioChunkPacket(
                    seq: seq,
                    serverPlayTimeNs: serverPlayTimeNs,
                    frameCount: UInt32(frames),
                    pcmData: Data(pcmBytes)
                ) {
                    packets.append(packet)
                }
            }
        }
        return packets
    }

    /// Processes non-interleaved stereo Float32 samples and returns all completed `AudioChunkPacket`s.
    public func processNonInterleaved(
        left: [Float],
        right: [Float],
        inputHostTimeNs: UInt64,
        targetLatencyNs: UInt64
    ) -> [AudioChunkPacket] {
        let frameCount = min(left.count, right.count)
        guard frameCount > 0 else { return [] }
        var packets: [AudioChunkPacket] = []
        left.withUnsafeBufferPointer { lBuf in
            right.withUnsafeBufferPointer { rBuf in
                guard let lBase = lBuf.baseAddress, let rBase = rBuf.baseAddress else { return }
                processNonInterleavedFloat32(
                    left: lBase,
                    right: rBase,
                    frameCount: frameCount,
                    inputHostTimeNs: inputHostTimeNs,
                    targetLatencyNs: targetLatencyNs
                ) { seq, serverPlayTimeNs, pcmBytes, frames in
                    if let packet = try? AudioChunkPacket(
                        seq: seq,
                        serverPlayTimeNs: serverPlayTimeNs,
                        frameCount: UInt32(frames),
                        pcmData: Data(pcmBytes)
                    ) {
                        packets.append(packet)
                    }
                }
            }
        }
        return packets
    }

    // MARK: - Core Processing Pipeline

    @inline(__always)
    private func processSamples(
        frameCount: Int,
        inputHostTimeNs: UInt64,
        targetLatencyNs: UInt64,
        emitRaw: (UInt64, UInt64, UnsafeRawBufferPointer, Int) -> Void,
        sampleAt: (Int) -> (Float, Float)
    ) {
        if !needsResampling {
            // Fast 1:1 pass-through (48 kHz -> 48 kHz)
            let stagedBefore = stagedFrames
            var emittedInCall = 0
            for i in 0..<frameCount {
                let (l, r) = sampleAt(i)
                appendOutputFrame(
                    left: l,
                    right: r,
                    firstOutputSampleHostTimeNs: inputHostTimeNs,
                    stagedBefore: stagedBefore,
                    emittedInBlock: &emittedInCall,
                    targetLatencyNs: targetLatencyNs,
                    emitRaw: emitRaw
                )
            }
            return
        }

        // Resampling path: process in bounded sub-blocks so pre-allocated input staging never overflows
        var offset = 0
        while offset < frameCount {
            let blockCount = min(Self.maxBlockFrames, frameCount - offset)
            let subOffsetNs = Int64((Double(offset) * 1_000_000_000.0 / inputSampleRate).rounded())
            let subHostTimeNs = MonotonicClock.addingSignedOffset(inputHostTimeNs, offsetNs: subOffsetNs)

            // Copy block into inputLeft/inputRight after the 4-frame history prefix
            for i in 0..<blockCount {
                let (rawL, rawR) = sampleAt(offset + i)
                let cleanL = rawL.isFinite ? rawL : 0.0
                let cleanR = rawR.isFinite ? rawR : 0.0
                if needsAntiAliasFilter {
                    inputLeft[Self.historyFrames + i] = Float(aaFilterL.process(Double(cleanL)))
                    inputRight[Self.historyFrames + i] = Float(aaFilterR.process(Double(cleanR)))
                } else {
                    inputLeft[Self.historyFrames + i] = cleanL
                    inputRight[Self.historyFrames + i] = cleanR
                }
            }

            let stagedBefore = stagedFrames
            var emittedInBlock = 0
            let phaseOffsetNs = Int64((readPhase * 1_000_000_000.0 / inputSampleRate).rounded())
            let firstOutputSampleHostTimeNs = MonotonicClock.addingSignedOffset(
                subHostTimeNs,
                offsetNs: phaseOffsetNs
            )

            // Emit resampled frames while all 4 Hermite taps [floor(p)-1 .. floor(p)+2] are available
            while true {
                let baseIdx = Int(floor(readPhase))
                if baseIdx + 2 >= blockCount {
                    break
                }
                let t = readPhase - Double(baseIdx)
                let bufIdx = baseIdx + Self.historyFrames

                let outL = Self.hermite(
                    y0: Double(inputLeft[bufIdx - 1]),
                    y1: Double(inputLeft[bufIdx]),
                    y2: Double(inputLeft[bufIdx + 1]),
                    y3: Double(inputLeft[bufIdx + 2]),
                    t: t
                )
                let outR = Self.hermite(
                    y0: Double(inputRight[bufIdx - 1]),
                    y1: Double(inputRight[bufIdx]),
                    y2: Double(inputRight[bufIdx + 1]),
                    y3: Double(inputRight[bufIdx + 2]),
                    t: t
                )

                appendOutputFrame(
                    left: outL,
                    right: outR,
                    firstOutputSampleHostTimeNs: firstOutputSampleHostTimeNs,
                    stagedBefore: stagedBefore,
                    emittedInBlock: &emittedInBlock,
                    targetLatencyNs: targetLatencyNs,
                    emitRaw: emitRaw
                )

                readPhase += resampleStep
            }

            // Advance phase relative to next block and shift the trailing 4 history samples
            readPhase -= Double(blockCount)
            for k in 0..<Self.historyFrames {
                inputLeft[k] = inputLeft[blockCount + k]
                inputRight[k] = inputRight[blockCount + k]
            }

            offset += blockCount
        }
    }

    @inline(__always)
    private func appendOutputFrame(
        left: Float,
        right: Float,
        firstOutputSampleHostTimeNs: UInt64,
        stagedBefore: Int,
        emittedInBlock: inout Int,
        targetLatencyNs: UInt64,
        emitRaw: (UInt64, UInt64, UnsafeRawBufferPointer, Int) -> Void
    ) {
        let idx = stagedFrames * 2
        stagingPCM[idx] = Self.floatToInt16(left).littleEndian
        stagingPCM[idx + 1] = Self.floatToInt16(right).littleEndian
        stagedFrames += 1

        if stagedFrames == chunkFrames {
            let offsetFrames = emittedInBlock * chunkFrames - stagedBefore
            let offsetNs = Int64((Double(offsetFrames) * 1_000_000_000.0 / outputSampleRate).rounded())
            let chunkStartHostTimeNs = MonotonicClock.addingSignedOffset(
                firstOutputSampleHostTimeNs,
                offsetNs: offsetNs
            )
            let (serverPlayTimeNs, overflow) = chunkStartHostTimeNs.addingReportingOverflow(targetLatencyNs)
            let safePlayTimeNs = overflow ? UInt64.max : serverPlayTimeNs

            let seq = nextSeq
            nextSeq &+= 1
            stagedFrames = 0
            emittedInBlock += 1

            let byteCount = chunkFrames * AudioConstants.bytesPerFrame
            let rawBuffer = UnsafeRawBufferPointer(start: UnsafeRawPointer(stagingPCM), count: byteCount)
            emitRaw(seq, safePlayTimeNs, rawBuffer, chunkFrames)
        }
    }

    @inline(__always)
    private static func hermite(y0: Double, y1: Double, y2: Double, y3: Double, t: Double) -> Float {
        let c0 = y1
        let c1 = 0.5 * (y2 - y0)
        let c2 = y0 - 2.5 * y1 + 2.0 * y2 - 0.5 * y3
        let c3 = 0.5 * (y3 - y0) + 1.5 * (y1 - y2)
        return Float(((c3 * t + c2) * t + c1) * t + c0)
    }
}

// MARK: - Real-Time SPSC Chunk Handoff Ring

/// Pre-allocated single-producer / single-consumer chunk queue allowing the CoreAudio HAL
/// IOProc to hand completed 480-frame PCM chunks to a `.userInteractive` dispatch queue
/// with zero heap allocations and zero blocking locks on the audio thread.
///
/// Memory ordering (Apple Silicon / ARM64):
/// - Producer writes slot payload (`headers[slot]` + `storage[slot]`) BEFORE publishing
///   `sharedWriteIndex` under `indexLock` (`os_unfair_lock_unlock` provides release semantics).
/// - Consumer acquires `indexLock` (acquire semantics) to read `sharedWriteIndex` BEFORE
///   reading slot payload, and releases `indexLock` AFTER advancing `sharedReadIndex`.
/// - `drainLock` is strictly non-RT (used only to serialize `drain` slot reads with `reset`
///   without ever holding a lock across user `handler(packet)` callbacks).
internal final class RawChunkSPSCQueue: @unchecked Sendable {

    private struct SlotHeader {
        var seq: UInt64 = 0
        var serverPlayTimeNs: UInt64 = 0
        var frameCount: UInt32 = 0
        var byteCount: Int = 0
    }

    private let capacity: Int
    private let maxBytesPerSlot: Int
    private let headers: UnsafeMutablePointer<SlotHeader>
    private let storage: UnsafeMutablePointer<UInt8>

    // Tiny lock for cursor exchange (RT thread only uses non-blocking trylock)
    private let indexLock: os_unfair_lock_t
    // Non-RT lock serializing consumer slot reads with stop/reset (NEVER touched on RT thread,
    // and NEVER held while invoking user delivery callbacks).
    private let drainLock: os_unfair_lock_t

    private var sharedWriteIndex: UInt64 = 0
    private var sharedReadIndex: UInt64 = 0
    private var sharedDroppedCount: UInt64 = 0
    private var lastConsumedDroppedCount: UInt64 = 0
    private var generation: UInt64 = 0

    // Producer-only state (accessed exclusively by RT IOProc, or by reset() while stopped)
    private var producerWriteIndex: UInt64 = 0
    private var producerCachedReadIndex: UInt64 = 0
    private var producerDroppedCount: UInt64 = 0
    private var hasUnpublishedWrites: Bool = false

    init(capacity: Int = 64, maxBytesPerSlot: Int = AudioConstants.chunkBytes) {
        self.capacity = max(4, capacity)
        self.maxBytesPerSlot = max(4, maxBytesPerSlot)

        self.headers = UnsafeMutablePointer<SlotHeader>.allocate(capacity: self.capacity)
        self.headers.initialize(repeating: SlotHeader(), count: self.capacity)

        self.storage = UnsafeMutablePointer<UInt8>.allocate(capacity: self.capacity * self.maxBytesPerSlot)
        self.storage.initialize(repeating: 0, count: self.capacity * self.maxBytesPerSlot)

        self.indexLock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.indexLock.initialize(to: os_unfair_lock())

        self.drainLock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.drainLock.initialize(to: os_unfair_lock())
    }

    deinit {
        headers.deinitialize(count: capacity)
        headers.deallocate()
        storage.deinitialize(count: capacity * maxBytesPerSlot)
        storage.deallocate()
        indexLock.deinitialize(count: 1)
        indexLock.deallocate()
        drainLock.deinitialize(count: 1)
        drainLock.deallocate()
    }

    /// Resets all cursors when the producer is stopped.
    ///
    /// Safe to call from any control thread (or even re-entrantly from inside a delivery
    /// callback) without requiring `deliveryQueue.sync` and without risking deadlock.
    func reset() {
        os_unfair_lock_lock(drainLock)
        os_unfair_lock_lock(indexLock)
        sharedWriteIndex = 0
        sharedReadIndex = 0
        sharedDroppedCount = 0
        lastConsumedDroppedCount = 0
        producerWriteIndex = 0
        producerCachedReadIndex = 0
        producerDroppedCount = 0
        hasUnpublishedWrites = false
        generation &+= 1
        os_unfair_lock_unlock(indexLock)
        os_unfair_lock_unlock(drainLock)
    }

    /// Non-blocking, zero-allocation push called exclusively on the CoreAudio IOProc thread.
    @discardableResult
    func tryPush(
        seq: UInt64,
        serverPlayTimeNs: UInt64,
        pcmBytes: UnsafeRawBufferPointer,
        frameCount: Int
    ) -> Bool {
        guard pcmBytes.count > 0,
              pcmBytes.count <= maxBytesPerSlot,
              frameCount > 0,
              let srcBase = pcmBytes.baseAddress else {
            return false
        }

        // Fast capacity check using cached read index; only refresh via trylock if apparently full
        if (producerWriteIndex &- producerCachedReadIndex) >= UInt64(capacity) {
            guard os_unfair_lock_trylock(indexLock) else {
                producerDroppedCount &+= 1
                hasUnpublishedWrites = true
                return false
            }
            producerCachedReadIndex = sharedReadIndex
            if (producerWriteIndex &- producerCachedReadIndex) >= UInt64(capacity) {
                producerDroppedCount &+= 1
                sharedDroppedCount = producerDroppedCount
                os_unfair_lock_unlock(indexLock)
                return false
            }
            os_unfair_lock_unlock(indexLock)
        }

        let slot = Int(producerWriteIndex % UInt64(capacity))
        headers[slot] = SlotHeader(
            seq: seq,
            serverPlayTimeNs: serverPlayTimeNs,
            frameCount: UInt32(frameCount),
            byteCount: pcmBytes.count
        )
        let dst = storage.advanced(by: slot * maxBytesPerSlot)
        memcpy(dst, srcBase, pcmBytes.count)

        producerWriteIndex &+= 1

        // Publish updated write cursor (release barrier) and opportunistically refresh read index
        if os_unfair_lock_trylock(indexLock) {
            sharedWriteIndex = producerWriteIndex
            sharedDroppedCount = producerDroppedCount
            producerCachedReadIndex = sharedReadIndex
            hasUnpublishedWrites = false
            os_unfair_lock_unlock(indexLock)
        } else {
            hasUnpublishedWrites = true
        }
        return true
    }

    /// Flushes any unpublished producer writes (called if a prior publish trylock was contended).
    /// Returns `true` if previously unpublished writes were published in this call.
    @discardableResult
    func tryPublishPending() -> Bool {
        guard hasUnpublishedWrites else { return false }
        if os_unfair_lock_trylock(indexLock) {
            sharedWriteIndex = producerWriteIndex
            sharedDroppedCount = producerDroppedCount
            producerCachedReadIndex = sharedReadIndex
            hasUnpublishedWrites = false
            os_unfair_lock_unlock(indexLock)
            return true
        }
        return false
    }

    /// Consumes newly accumulated RT queue drop counts on the non-RT delivery queue.
    func consumeDroppedCount() -> (delta: UInt64, total: UInt64) {
        os_unfair_lock_lock(indexLock)
        let total = sharedDroppedCount
        let delta = total &- lastConsumedDroppedCount
        lastConsumedDroppedCount = total
        os_unfair_lock_unlock(indexLock)
        return (delta, total)
    }

    /// Drains all available chunks on the delivery dispatch queue.
    func drain(handler: (AudioChunkPacket) -> Void) {
        var pinnedGeneration: UInt64?

        while true {
            os_unfair_lock_lock(drainLock)

            os_unfair_lock_lock(indexLock)
            let currentGeneration = generation
            if let expected = pinnedGeneration, expected != currentGeneration {
                os_unfair_lock_unlock(indexLock)
                os_unfair_lock_unlock(drainLock)
                return
            }
            pinnedGeneration = currentGeneration

            let readIdx = sharedReadIndex
            let availableWrite = sharedWriteIndex
            if readIdx == availableWrite {
                os_unfair_lock_unlock(indexLock)
                os_unfair_lock_unlock(drainLock)
                return
            }
            os_unfair_lock_unlock(indexLock)

            let slot = Int(readIdx % UInt64(capacity))
            let header = headers[slot]
            var packet: AudioChunkPacket?
            if header.byteCount > 0, header.byteCount <= maxBytesPerSlot {
                let src = storage.advanced(by: slot * maxBytesPerSlot)
                let data = Data(bytes: src, count: header.byteCount)
                packet = try? AudioChunkPacket(
                    seq: header.seq,
                    serverPlayTimeNs: header.serverPlayTimeNs,
                    frameCount: header.frameCount,
                    pcmData: data
                )
            }

            os_unfair_lock_lock(indexLock)
            let sameGeneration = (generation == currentGeneration)
            if sameGeneration {
                sharedReadIndex = readIdx &+ 1
            }
            os_unfair_lock_unlock(indexLock)
            os_unfair_lock_unlock(drainLock)

            if !sameGeneration {
                return
            }

            if let packet {
                handler(packet)
            }
        }
    }
}

// MARK: - ProcessTapCapture

/// Captures macOS system or per-application output audio via CoreAudio Process Taps
/// (macOS 14.2+), converts/resamples to 48 kHz stereo Int16 PCM, and emits 10 ms
/// (480-frame) `AudioChunkPacket`s on a dedicated `.userInteractive` serial queue.
///
/// The tapped audio is muted on the local system output (`CATapMuteBehavior.mutedWhenTapped`)
/// while the tap is running so MeshAudio's `CoreAudioPlayer` acts as the single synchronized
/// playback path on the master MacBook without double-audio echo.
@available(macOS 14.2, *)
public final class ProcessTapCapture: @unchecked Sendable {

    private let lifecycleLock = NSLock()

    // Lock protecting callback closure & latency setting
    private let callbackLock: os_unfair_lock_t
    private var _onAudioChunk: ((AudioChunkPacket) -> Void)?

    private let latencyLock: os_unfair_lock_t
    private var targetLatencyNs: UInt64
    // Cached copy read exclusively on the CoreAudio IOProc thread
    private var rtTargetLatencyNs: UInt64

    // Active CoreAudio resources (guarded by lifecycleLock)
    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var tapFormat = AudioStreamBasicDescription()
    private var chunker: PCMChunker?
    private var _isRunning: Bool = false
    private var _currentSource: CaptureSourceMode?

    // Real-time-safe handoff from CoreAudio HAL IO thread -> .userInteractive serial queue
    private let deliveryQueue: DispatchQueue
    private let deliverySource: DispatchSourceUserDataAdd
    private let chunkQueue = RawChunkSPSCQueue(capacity: 64, maxBytesPerSlot: AudioConstants.chunkBytes)

    /// Invoked on a dedicated `.userInteractive` serial queue whenever a 480-frame
    /// (10 ms @ 48 kHz) `AudioChunkPacket` is ready for local playback and network broadcast.
    public var onAudioChunk: ((AudioChunkPacket) -> Void)? {
        get {
            os_unfair_lock_lock(callbackLock)
            let cb = _onAudioChunk
            os_unfair_lock_unlock(callbackLock)
            return cb
        }
        set {
            os_unfair_lock_lock(callbackLock)
            _onAudioChunk = newValue
            os_unfair_lock_unlock(callbackLock)
        }
    }

    /// `true` while the Process Tap aggregate device is actively streaming.
    public var isRunning: Bool {
        lifecycleLock.lock()
        let running = _isRunning
        lifecycleLock.unlock()
        return running
    }

    /// The currently active capture source, or `nil` if stopped.
    public var currentSource: CaptureSourceMode? {
        lifecycleLock.lock()
        let source = _currentSource
        lifecycleLock.unlock()
        return source
    }

    public init(targetLatencyMs: Int = LatencyMode.music.targetLatencyMs) {
        let initialLatencyNs = Self.latencyMsToNs(targetLatencyMs)
        self.targetLatencyNs = initialLatencyNs
        self.rtTargetLatencyNs = initialLatencyNs

        self.callbackLock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.callbackLock.initialize(to: os_unfair_lock())

        self.latencyLock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.latencyLock.initialize(to: os_unfair_lock())

        self.deliveryQueue = DispatchQueue(
            label: "com.meshaudio.capture.delivery",
            qos: .userInteractive
        )
        self.deliverySource = DispatchSource.makeUserDataAddSource(queue: deliveryQueue)
        self.deliverySource.setEventHandler { [weak self] in
            self?.drainChunksOnDeliveryQueue()
        }
        self.deliverySource.resume()
    }

    deinit {
        stop()
        deliverySource.cancel()
        callbackLock.deinitialize(count: 1)
        callbackLock.deallocate()
        latencyLock.deinitialize(count: 1)
        latencyLock.deallocate()
    }

    /// Updates the target end-to-end playback latency (e.g. 350 ms Music vs 100 ms Video)
    /// live without restarting the CoreAudio Process Tap.
    public func setTargetLatencyMs(_ ms: Int) {
        let clampedNs = Self.latencyMsToNs(ms)
        os_unfair_lock_lock(latencyLock)
        targetLatencyNs = clampedNs
        os_unfair_lock_unlock(latencyLock)
    }

    private static func latencyMsToNs(_ ms: Int) -> UInt64 {
        let nonNegativeMs = UInt64(max(0, ms))
        let (ns, overflow) = nonNegativeMs.multipliedReportingOverflow(by: 1_000_000)
        return overflow ? UInt64.max : ns
    }

    /// Starts capturing audio from the requested `CaptureSourceMode`.
    ///
    /// If already running, stops the previous tap cleanly before starting the new one.
    ///
    /// - Note: For `.allSystem` capture, prefer initializing/starting `CoreAudioPlayer` before
    ///   calling `start(source: .allSystem)` so our process is already registered with CoreAudio
    ///   HAL. `ProcessTapCapture` also primes HAL registration automatically if needed to avoid
    ///   capturing MeshAudio's own playback (feedback loop).
    public func start(source: CaptureSourceMode) throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        if _isRunning {
            stopLocked()
        }

        // 1. Build CATapDescription (always excluding MeshAudio's own process)
        let sourceDescription = Self.describeSource(source)
        let selfPID = getpid()
        let tapDescription: CATapDescription
        let excludedInfo: String
        switch source {
        case .allSystem:
            let excluded = Self.ensureSelfProcessAudioObjectIDs()
            excludedInfo = "selfPID=\(selfPID) (halObjects=\(excluded.count))"
            tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
            if excluded.isEmpty {
                #if compiler(>=6.2)
                if #available(macOS 26.0, *),
                   let bundleID = Bundle.main.bundleIdentifier,
                   !bundleID.isEmpty {
                    tapDescription.bundleIDs = [bundleID]
                }
                #endif
            }

        case .selectedApps(let pids):
            excludedInfo = "selfPID=\(selfPID)"
            let included = AudioProcessList.audioObjectIDs(forPIDs: pids)
            guard !included.isEmpty else {
                let err = ProcessTapError.noSelectedProcesses
                MeshLogger.shared.error(
                    category: .audio,
                    "ProcessTapCapture start failed (\(sourceDescription)): \(err.localizedDescription)"
                )
                throw err
            }
            tapDescription = CATapDescription(stereoMixdownOfProcesses: included)
        }

        tapDescription.name = "MeshAudio Capture Tap"
        tapDescription.isPrivate = true
        tapDescription.muteBehavior = .mutedWhenTapped

        // 2. Create Process Tap
        var newTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &newTapID)
        guard tapStatus == noErr, newTapID != AudioObjectID(kAudioObjectUnknown) else {
            let err = ProcessTapError.tapCreationFailed(tapStatus)
            MeshLogger.shared.error(
                category: .audio,
                "ProcessTapCapture start failed (\(sourceDescription)): \(err.localizedDescription)"
            )
            throw err
        }

        var newAggregateID = AudioObjectID(kAudioObjectUnknown)
        var newIOProcID: AudioDeviceIOProcID?

        // Clean up partially created CoreAudio objects on any failure path
        func cleanupPartial() {
            if let procID = newIOProcID, newAggregateID != AudioObjectID(kAudioObjectUnknown) {
                AudioDeviceStop(newAggregateID, procID)
                AudioDeviceDestroyIOProcID(newAggregateID, procID)
            }
            if newAggregateID != AudioObjectID(kAudioObjectUnknown) {
                AudioHardwareDestroyAggregateDevice(newAggregateID)
            }
            if newTapID != AudioObjectID(kAudioObjectUnknown) {
                AudioHardwareDestroyProcessTap(newTapID)
            }
        }

        // 3. Read tap UID and native stream format
        let tapUID: String
        do {
            tapUID = try readTapUID(tapID: newTapID)
        } catch {
            cleanupPartial()
            MeshLogger.shared.error(
                category: .audio,
                "ProcessTapCapture start failed (\(sourceDescription)): \(error.localizedDescription)"
            )
            throw error
        }

        let format: AudioStreamBasicDescription
        do {
            format = try readTapFormat(tapID: newTapID)
        } catch {
            cleanupPartial()
            MeshLogger.shared.error(
                category: .audio,
                "ProcessTapCapture start failed (\(sourceDescription)): \(error.localizedDescription)"
            )
            throw error
        }

        guard format.mSampleRate.isFinite, format.mSampleRate > 0.0, format.mChannelsPerFrame > 0 else {
            cleanupPartial()
            let err = ProcessTapError.formatReadFailed(kAudioHardwareBadStreamError)
            MeshLogger.shared.error(
                category: .audio,
                "ProcessTapCapture start failed (\(sourceDescription)): \(err.localizedDescription)"
            )
            throw err
        }

        // 4. Create private Aggregate Device bound to the Process Tap
        let tapEntry: [String: Any] = [
            kAudioSubTapUIDKey: tapUID,
            kAudioSubTapDriftCompensationKey: true
        ]
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MeshAudio Tap Aggregate",
            kAudioAggregateDeviceUIDKey: "com.meshaudio.tap.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [tapEntry]
        ]

        let aggStatus = AudioHardwareCreateAggregateDevice(
            aggregateDescription as CFDictionary,
            &newAggregateID
        )
        guard aggStatus == noErr, newAggregateID != AudioObjectID(kAudioObjectUnknown) else {
            cleanupPartial()
            let err = ProcessTapError.aggregateCreationFailed(aggStatus)
            MeshLogger.shared.error(
                category: .audio,
                "ProcessTapCapture start failed (\(sourceDescription)): \(err.localizedDescription)"
            )
            throw err
        }

        // 5. Prepare real-time chunker & reset SPSC handoff queue BEFORE starting IOProc
        let newChunker = PCMChunker(
            inputSampleRate: format.mSampleRate,
            outputSampleRate: AudioConstants.sampleRate,
            chunkFrames: AudioConstants.chunkFrames
        )
        chunkQueue.reset()

        os_unfair_lock_lock(latencyLock)
        rtTargetLatencyNs = targetLatencyNs
        os_unfair_lock_unlock(latencyLock)

        self.tapID = newTapID
        self.aggregateDeviceID = newAggregateID
        self.tapFormat = format
        self.chunker = newChunker

        // 6. Install C-function IOProc (zero Objective-C/closure allocation overhead)
        let refCon = Unmanaged.passUnretained(self).toOpaque()
        let ioProcStatus = AudioDeviceCreateIOProcID(
            newAggregateID,
            Self.ioProcCallback,
            refCon,
            &newIOProcID
        )
        guard ioProcStatus == noErr, let createdIOProcID = newIOProcID else {
            cleanupPartial()
            self.tapID = AudioObjectID(kAudioObjectUnknown)
            self.aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
            self.chunker = nil
            let err = ProcessTapError.ioProcCreationFailed(ioProcStatus)
            MeshLogger.shared.error(
                category: .audio,
                "ProcessTapCapture start failed (\(sourceDescription)): \(err.localizedDescription)"
            )
            throw err
        }

        self.ioProcID = createdIOProcID

        // 7. Start hardware IO
        let startStatus = AudioDeviceStart(newAggregateID, createdIOProcID)
        guard startStatus == noErr else {
            cleanupPartial()
            self.tapID = AudioObjectID(kAudioObjectUnknown)
            self.aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
            self.ioProcID = nil
            self.chunker = nil
            let err = ProcessTapError.startFailed(startStatus)
            MeshLogger.shared.error(
                category: .audio,
                "ProcessTapCapture start failed (\(sourceDescription)): \(err.localizedDescription)"
            )
            throw err
        }

        self._isRunning = true
        self._currentSource = source

        MeshLogger.shared.info(
            category: .audio,
            String(
                format: "ProcessTapCapture started: source=%@, tapRate=%.0f Hz, channels=%u, excluded=%@",
                sourceDescription,
                format.mSampleRate,
                format.mChannelsPerFrame,
                excludedInfo
            )
        )
    }

    private static func describeSource(_ source: CaptureSourceMode) -> String {
        switch source {
        case .allSystem:
            return "allSystem"
        case .selectedApps(let pids):
            let sorted = pids.sorted().map(String.init).joined(separator: ",")
            return "selectedApps([\(sorted)])"
        }
    }

    /// Ensures the current process has a registered CoreAudio process `AudioObjectID` so
    /// `.allSystem` taps can exclude MeshAudio's own output even if capture starts before playback.
    private static func ensureSelfProcessAudioObjectIDs() -> [AudioObjectID] {
        let existing = AudioProcessList.currentProcessAudioObjectIDs()
        if !existing.isEmpty {
            return existing
        }

        // Prime HAL IPC registration via a lightweight query first
        _ = CoreAudioPlayer.defaultOutputDeviceID()
        let afterQuery = AudioProcessList.currentProcessAudioObjectIDs()
        if !afterQuery.isEmpty {
            return afterQuery
        }

        // Fallback: briefly instantiate (without starting) a DefaultOutput AudioUnit to force
        // CoreAudio HAL process object creation on older macOS 14.2-15.x systems.
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_DefaultOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        if let component = AudioComponentFindNext(nil, &desc) {
            var unit: AudioUnit?
            if AudioComponentInstanceNew(component, &unit) == noErr, let unit {
                AudioComponentInstanceDispose(unit)
            }
        }
        return AudioProcessList.currentProcessAudioObjectIDs()
    }

    /// Stops the active capture session and destroys all CoreAudio tap/aggregate resources.
    ///
    /// Idempotent: safe to call multiple times or when already stopped.
    public func stop() {
        lifecycleLock.lock()
        stopLocked()
        lifecycleLock.unlock()
    }

    /// Atomically switches capture sources by stopping the current tap and starting a new one.
    public func restart(source: CaptureSourceMode) throws {
        MeshLogger.shared.info(
            category: .audio,
            "ProcessTapCapture restarting: source=\(Self.describeSource(source))"
        )
        try start(source: source)
    }

    // MARK: - Teardown Helper

    private func stopLocked() {
        let wasRunning = _isRunning
        let currentAgg = aggregateDeviceID
        let currentProc = ioProcID
        let currentTap = tapID

        _isRunning = false
        _currentSource = nil
        ioProcID = nil
        aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)

        // AudioDeviceStop blocks until any in-flight IOProc callback completes,
        // making subsequent teardown of chunker and CoreAudio objects race-free.
        if currentAgg != AudioObjectID(kAudioObjectUnknown), let proc = currentProc {
            AudioDeviceStop(currentAgg, proc)
            AudioDeviceDestroyIOProcID(currentAgg, proc)
        }
        if currentAgg != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(currentAgg)
        }
        if currentTap != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(currentTap)
        }

        chunker = nil
        chunkQueue.reset()

        if wasRunning {
            MeshLogger.shared.info(category: .audio, "ProcessTapCapture stopped")
        }
    }

    // MARK: - CoreAudio Real-Time IOProc

    private static let ioProcCallback: AudioDeviceIOProc = {
        _, inNow, inInputData, inInputTime, _, _, inClientData in
        guard let inClientData else { return noErr }
        let capture = Unmanaged<ProcessTapCapture>.fromOpaque(inClientData).takeUnretainedValue()
        capture.handleInputAudio(
            inNow: inNow,
            inInputData: inInputData,
            inInputTime: inInputTime
        )
        return noErr
    }

    private func handleInputAudio(
        inNow: UnsafePointer<AudioTimeStamp>,
        inInputData: UnsafePointer<AudioBufferList>,
        inInputTime: UnsafePointer<AudioTimeStamp>
    ) {
        guard let chunker else { return }

        // Non-blocking refresh of live target latency
        if os_unfair_lock_trylock(latencyLock) {
            rtTargetLatencyNs = targetLatencyNs
            os_unfair_lock_unlock(latencyLock)
        }

        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        guard !abl.isEmpty else { return }

        let firstBuf = abl[0]
        let bytesPerSample = max(1, Int(tapFormat.mBitsPerChannel) / 8)
        let bytesPerFrameInBuffer: Int
        if firstBuf.mNumberChannels > 0 {
            bytesPerFrameInBuffer = Int(firstBuf.mNumberChannels) * bytesPerSample
        } else if tapFormat.mBytesPerFrame > 0 {
            bytesPerFrameInBuffer = Int(tapFormat.mBytesPerFrame)
        } else {
            bytesPerFrameInBuffer = bytesPerSample
        }

        let frameCount = Int(firstBuf.mDataByteSize) / bytesPerFrameInBuffer
        guard frameCount > 0 else { return }

        let inputHostTimeNs: UInt64
        if inInputTime.pointee.mFlags.contains(.hostTimeValid) {
            inputHostTimeNs = MonotonicClock.hostTimeToNs(inInputTime.pointee.mHostTime)
        } else if inNow.pointee.mFlags.contains(.hostTimeValid) {
            inputHostTimeNs = MonotonicClock.hostTimeToNs(inNow.pointee.mHostTime)
        } else {
            inputHostTimeNs = MonotonicClock.nowNs()
        }

        var pushedAny = false
        var droppedAny = false
        chunker.processAudioBufferList(
            inInputData,
            frameCount: frameCount,
            format: tapFormat,
            inputHostTimeNs: inputHostTimeNs,
            targetLatencyNs: rtTargetLatencyNs
        ) { seq, serverPlayTimeNs, pcmBytes, frames in
            if chunkQueue.tryPush(
                seq: seq,
                serverPlayTimeNs: serverPlayTimeNs,
                pcmBytes: pcmBytes,
                frameCount: frames
            ) {
                pushedAny = true
            } else {
                droppedAny = true
            }
        }

        let publishedPending = chunkQueue.tryPublishPending()
        if pushedAny || publishedPending || droppedAny {
            // Lock-free, zero-allocation notification to deliveryQueue
            deliverySource.add(data: 1)
        }
    }

    private func drainChunksOnDeliveryQueue() {
        let (droppedDelta, totalDropped) = chunkQueue.consumeDroppedCount()
        if droppedDelta > 0 {
            MeshLogger.shared.logRateLimited(
                key: "tap.spsc.drop",
                minIntervalSeconds: 5.0,
                level: .warning,
                category: .audio,
                "ProcessTap SPSC queue dropped \(droppedDelta) chunk(s) (total=\(totalDropped))"
            )
        }

        chunkQueue.drain { [weak self] packet in
            guard let self else { return }
            if let handler = self.onAudioChunk {
                handler(packet)
            }
        }
    }

    // MARK: - CoreAudio Tap Property Queries

    private func readTapUID(tapID: AudioObjectID) throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfString: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(
            tapID,
            &address,
            0,
            nil,
            &dataSize,
            &cfString
        )
        guard status == noErr, let retained = cfString else {
            throw ProcessTapError.formatReadFailed(status == noErr ? kAudioHardwareUnspecifiedError : status)
        }
        return retained.takeRetainedValue() as String
    }

    private func readTapFormat(tapID: AudioObjectID) throws -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var dataSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(
            tapID,
            &address,
            0,
            nil,
            &dataSize,
            &asbd
        )
        guard status == noErr else {
            throw ProcessTapError.formatReadFailed(status)
        }
        return asbd
    }
}
