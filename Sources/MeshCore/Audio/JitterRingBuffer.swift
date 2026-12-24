import Foundation
import os

// MARK: - JitterBufferTelemetry

/// Non-blocking runtime telemetry snapshot reported by `JitterRingBuffer`.
public struct JitterBufferTelemetry: Equatable, Sendable {
    /// Buffered audio ahead of the current playback position, in milliseconds.
    public let bufferFillMs: Double
    /// Active PI clock-drift compensation in parts per million (ppm).
    public let driftPpm: Double
    /// Cumulative number of distinct buffer underrun events.
    public let underrunCount: UInt64
    /// Cumulative number of hard timeline resyncs (errors > 25 ms or timeline discontinuities).
    public let resyncCount: UInt64
    /// Instantaneous tracking error `(desiredStreamFrame - readPosition)` in milliseconds.
    public let trackingErrorMs: Double

    public init(
        bufferFillMs: Double = 0.0,
        driftPpm: Double = 0.0,
        underrunCount: UInt64 = 0,
        resyncCount: UInt64 = 0,
        trackingErrorMs: Double = 0.0
    ) {
        self.bufferFillMs = bufferFillMs
        self.driftPpm = driftPpm
        self.underrunCount = underrunCount
        self.resyncCount = resyncCount
        self.trackingErrorMs = trackingErrorMs
    }
}

// MARK: - JitterRingBuffer

/// Real-time-safe stereo Float32 jitter ring buffer with 4-point Hermite (Catmull-Rom)
/// cubic resampling and a PI clock-drift controller.
///
/// Timeline & `delayOffsetMs` sign convention:
/// - Incoming audio chunks carry a server-clock `serverPlayTimeNs` for frame 0 of the chunk.
/// - On hardware render, CoreAudio supplies the scheduled playback time `outputServerTimeNs`
///   for frame 0 of the output buffer.
/// - Positive `delayOffsetMs` **delays** audio on this speaker (e.g. `+10 ms` fixes a speaker
///   that plays 10 ms too early) by reading the stream timestamp `outputServerTimeNs - delayOffsetNs`.
/// - Negative `delayOffsetMs` **advances** audio on this speaker by reading
///   `outputServerTimeNs + |delayOffsetNs|`.
///
/// Thread safety:
/// - Single producer (`enqueue`) on the network/capture thread and single consumer (`read`)
///   on the CoreAudio real-time render thread.
/// - Storage is pre-allocated once in `init`; neither `enqueue` nor `read` allocates memory.
/// - `read(...)` never blocks: it uses `os_unfair_lock_trylock` to snapshot the tiny
///   cursor struct (held by the producer for only a few integer operations) and falls back
///   to the previous snapshot if momentarily contended.
public final class JitterRingBuffer: @unchecked Sendable {

    private struct TimelineMetadata {
        var hasOrigin: Bool = false
        var originServerTimeNs: UInt64 = 0
        var originFrame: Int64 = 0
        var writeFrameStart: Int64 = 0
        var writeFrameEnd: Int64 = 0
        var timelineEpoch: UInt64 = 0
        var resetCounter: UInt64 = 0
    }

    // Default 2 seconds @ 48 kHz
    public static let defaultCapacityFrames: Int = 96_000
    // Resync threshold: 25 ms
    private static let resyncThresholdSeconds: Double = 0.025
    // Fade-in duration after startup or resync: 50 ms
    private static let resyncFadeInSeconds: Double = 0.050
    // Short fade-in duration when recovering from a brief underrun without resync: 10 ms
    private static let underrunRecoveryFadeInSeconds: Double = 0.010
    // Short fade-out samples when transitioning into underrun (~1.3 ms @ 48 kHz)
    private static let underrunFadeOutSamples: Int = 64

    // PI controller gains (tuned for critically damped convergence on ±100 ppm crystal drift)
    private static let kp: Double = 0.00015
    private static let ki: Double = 0.000005
    // Max fractional pitch shift: ±0.2% (±2000 ppm, imperceptible)
    private static let maxCorrection: Double = 0.002
    // Guard band kept between write head and evicted tail during wrap-around
    private static let wrapGuardFrames: Int = 256

    public let capacityFrames: Int
    public let streamSampleRate: Double

    // Pre-allocated stereo Float32 ring storage
    private let leftBuffer: UnsafeMutablePointer<Float>
    private let rightBuffer: UnsafeMutablePointer<Float>

    // Tiny metadata lock (never held during PCM copy!)
    private let stateLock: os_unfair_lock_t
    private var metadata = TimelineMetadata()

    // Separate lightweight lock for telemetry snapshots
    private let telemetryLock: os_unfair_lock_t
    private var sharedTelemetry = JitterBufferTelemetry()

    // Consumer-only state (accessed exclusively by the CoreAudio render thread)
    private var cachedMetadata = TimelineMetadata()
    private var consumerResetCounter: UInt64 = 0
    private var consumerTimelineEpoch: UInt64 = 0
    private var hasEverLocked: Bool = false
    private var isLocked: Bool = false
    private var readPosition: Double = 0.0
    private var integralError: Double = 0.0
    private var currentCorrection: Double = 0.0
    private var fadeSamplesRemaining: Int = 0
    private var fadeTotalSamples: Int = 1
    private var inUnderrun: Bool = false
    private var underrunFadeOutRemaining: Int = 0
    private var lastOutputL: Float = 0.0
    private var lastOutputR: Float = 0.0
    private var localUnderrunCount: UInt64 = 0
    private var localResyncCount: UInt64 = 0

    public init(
        capacityFrames: Int = JitterRingBuffer.defaultCapacityFrames,
        streamSampleRate: Double = AudioConstants.sampleRate
    ) {
        let validCapacity = max(1024, capacityFrames)
        let validSR = (streamSampleRate.isFinite && streamSampleRate > 0.0)
            ? streamSampleRate
            : AudioConstants.sampleRate
        self.capacityFrames = validCapacity
        self.streamSampleRate = validSR

        self.leftBuffer = UnsafeMutablePointer<Float>.allocate(capacity: validCapacity)
        self.rightBuffer = UnsafeMutablePointer<Float>.allocate(capacity: validCapacity)
        self.leftBuffer.initialize(repeating: 0.0, count: validCapacity)
        self.rightBuffer.initialize(repeating: 0.0, count: validCapacity)

        self.stateLock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.stateLock.initialize(to: os_unfair_lock())

        self.telemetryLock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.telemetryLock.initialize(to: os_unfair_lock())
    }

    deinit {
        leftBuffer.deinitialize(count: capacityFrames)
        leftBuffer.deallocate()
        rightBuffer.deinitialize(count: capacityFrames)
        rightBuffer.deallocate()
        stateLock.deinitialize(count: 1)
        stateLock.deallocate()
        telemetryLock.deinitialize(count: 1)
        telemetryLock.deallocate()
    }

    // MARK: - Producer API (Network / Capture Thread)

    /// Enqueues a network `AudioChunkPacket` (interleaved stereo little-endian Int16 PCM)
    /// into the ring buffer at its scheduled `serverPlayTimeNs` position.
    public func enqueue(chunk: AudioChunkPacket) {
        let count = Int(chunk.frameCount)
        guard count > 0, chunk.pcmData.count >= count * AudioConstants.bytesPerFrame else {
            return
        }

        chunk.pcmData.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            let bytePtr = base.assumingMemoryBound(to: UInt8.self)
            enqueueFrames(serverPlayTimeNs: chunk.serverPlayTimeNs, frameCount: count) { i in
                let offset = i * 4
                let lBits = UInt16(bytePtr[offset]) | (UInt16(bytePtr[offset + 1]) << 8)
                let rBits = UInt16(bytePtr[offset + 2]) | (UInt16(bytePtr[offset + 3]) << 8)
                let lInt = Int16(bitPattern: lBits)
                let rInt = Int16(bitPattern: rBits)
                return (Float(lInt) * (1.0 / 32768.0), Float(rInt) * (1.0 / 32768.0))
            }
        }
    }

    /// Enqueues non-interleaved stereo Float32 frames directly into the ring buffer.
    public func enqueue(
        serverPlayTimeNs: UInt64,
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }
        enqueueFrames(serverPlayTimeNs: serverPlayTimeNs, frameCount: frameCount) { i in
            let l = left[i]
            let r = right[i]
            return (l.isFinite ? l : 0.0, r.isFinite ? r : 0.0)
        }
    }

    /// Clears all buffered audio and resets synchronization/telemetry state (e.g. on reconnect).
    public func reset() {
        os_unfair_lock_lock(stateLock)
        metadata.hasOrigin = false
        metadata.originServerTimeNs = 0
        metadata.originFrame = 0
        metadata.writeFrameStart = 0
        metadata.writeFrameEnd = 0
        metadata.timelineEpoch &+= 1
        metadata.resetCounter &+= 1
        os_unfair_lock_unlock(stateLock)

        os_unfair_lock_lock(telemetryLock)
        sharedTelemetry = JitterBufferTelemetry()
        os_unfair_lock_unlock(telemetryLock)
    }

    // MARK: - Consumer API (CoreAudio Real-Time Render Thread)

    /// Reads and resamples `frameCount` stereo frames aligned to `outputServerTimeNs`.
    ///
    /// - Parameters:
    ///   - intoLeft: Destination buffer for left channel (`frameCount` Floats).
    ///   - intoRight: Destination buffer for right channel (`frameCount` Floats).
    ///   - frameCount: Number of hardware output frames to synthesize.
    ///   - outputServerTimeNs: Server monotonic timestamp (ns) when frame 0 will hit the DAC.
    ///   - deviceSampleRate: Hardware output device sample rate in Hz (e.g. 48000 or 44100).
    ///   - delayOffsetMs: Per-speaker manual delay in ms. Positive values delay playback
    ///     (`targetServerTime = outputServerTime - delayOffset`).
    public func read(
        intoLeft: UnsafeMutablePointer<Float>,
        intoRight: UnsafeMutablePointer<Float>,
        frameCount: Int,
        outputServerTimeNs: UInt64,
        deviceSampleRate: Double,
        delayOffsetMs: Double = 0.0
    ) {
        guard frameCount > 0 else { return }
        let safeDeviceSR = (deviceSampleRate.isFinite && deviceSampleRate > 0.0)
            ? deviceSampleRate
            : streamSampleRate
        let safeDelayMs = delayOffsetMs.isFinite ? delayOffsetMs : 0.0

        // Non-blocking snapshot of producer cursors
        if os_unfair_lock_trylock(stateLock) {
            cachedMetadata = metadata
            os_unfair_lock_unlock(stateLock)
        }

        // Handle full reset triggered from control thread
        if cachedMetadata.resetCounter != consumerResetCounter {
            consumerResetCounter = cachedMetadata.resetCounter
            consumerTimelineEpoch = cachedMetadata.timelineEpoch
            hasEverLocked = false
            isLocked = false
            readPosition = 0.0
            integralError = 0.0
            currentCorrection = 0.0
            fadeSamplesRemaining = 0
            inUnderrun = false
            underrunFadeOutRemaining = 0
            lastOutputL = 0.0
            lastOutputR = 0.0
            localUnderrunCount = 0
            localResyncCount = 0
        }

        guard cachedMetadata.hasOrigin, cachedMetadata.writeFrameEnd > cachedMetadata.writeFrameStart else {
            if hasEverLocked {
                fillUnderrunSilence(intoLeft: intoLeft, intoRight: intoRight, startIndex: 0, frameCount: frameCount)
            } else {
                fillPreStartSilence(intoLeft: intoLeft, intoRight: intoRight, frameCount: frameCount)
            }
            publishTelemetry(
                bufferFillMs: 0.0,
                driftPpm: 0.0,
                trackingErrorMs: 0.0
            )
            return
        }

        let timelineChanged = cachedMetadata.timelineEpoch != consumerTimelineEpoch
        if timelineChanged {
            consumerTimelineEpoch = cachedMetadata.timelineEpoch
        }

        // Target stream frame for output sample 0:
        // Positive delayOffsetMs delays audio => read earlier stream timestamp (outputTime - delay).
        let elapsedNs = MonotonicClock.signedDiff(outputServerTimeNs, cachedMetadata.originServerTimeNs)
        let targetElapsedNs = Double(elapsedNs) - safeDelayMs * 1_000_000.0
        let desiredStreamFrame = Double(cachedMetadata.originFrame)
            + (targetElapsedNs * streamSampleRate / 1_000_000_000.0)

        guard desiredStreamFrame.isFinite else {
            if hasEverLocked {
                fillUnderrunSilence(intoLeft: intoLeft, intoRight: intoRight, startIndex: 0, frameCount: frameCount)
            } else {
                fillPreStartSilence(intoLeft: intoLeft, intoRight: intoRight, frameCount: frameCount)
            }
            publishTelemetry(bufferFillMs: 0.0, driftPpm: 0.0, trackingErrorMs: 0.0)
            return
        }

        let writeStart = cachedMetadata.writeFrameStart
        let writeEnd = cachedMetadata.writeFrameEnd
        let resyncThresholdFrames = Self.resyncThresholdSeconds * streamSampleRate
        var trackingErrorFrames = 0.0

        // Initial lock, timeline discontinuity, or >25 ms tracking error => snap + 50 ms fade-in
        let needsSnap = !isLocked
            || timelineChanged
            || abs(readPosition - desiredStreamFrame) > resyncThresholdFrames

        if needsSnap {
            // Only acquire initial lock once the target timestamp is inside buffered audio;
            // if not yet buffered, output pre-start silence without counting an underrun.
            let targetAvailable = desiredStreamFrame >= Double(writeStart)
                && desiredStreamFrame <= Double(writeEnd - 1)

            if !hasEverLocked && !targetAvailable {
                fillPreStartSilence(intoLeft: intoLeft, intoRight: intoRight, frameCount: frameCount)
                let bufferedMs = (Double(writeEnd - writeStart) / streamSampleRate) * 1000.0
                publishTelemetry(bufferFillMs: bufferedMs, driftPpm: 0.0, trackingErrorMs: 0.0)
                return
            }

            if hasEverLocked {
                localResyncCount &+= 1
            } else {
                hasEverLocked = true
            }

            readPosition = desiredStreamFrame
            isLocked = true
            integralError = 0.0
            currentCorrection = 0.0
            let fadeSamples = max(1, Int((safeDeviceSR * Self.resyncFadeInSeconds).rounded()))
            fadeTotalSamples = fadeSamples
            fadeSamplesRemaining = fadeSamples
            trackingErrorFrames = 0.0
        } else {
            // Locked within ±25 ms: update PI drift controller with conditional-integration anti-windup
            let errorFrames = desiredStreamFrame - readPosition
            trackingErrorFrames = errorFrames

            if !inUnderrun {
                let callbackScale = Double(frameCount) / Double(AudioConstants.chunkFrames)
                let maxIntegral = Self.maxCorrection / Self.ki
                let candidateIntegral = min(
                    max(integralError + errorFrames * callbackScale, -maxIntegral),
                    maxIntegral
                )
                let candidateCorrection = Self.kp * errorFrames + Self.ki * candidateIntegral

                let saturatedHigh = candidateCorrection > Self.maxCorrection && errorFrames > 0.0
                let saturatedLow = candidateCorrection < -Self.maxCorrection && errorFrames < 0.0
                if !saturatedHigh && !saturatedLow {
                    integralError = candidateIntegral
                }

                let rawCorrection = Self.kp * errorFrames + Self.ki * integralError
                currentCorrection = min(max(rawCorrection, -Self.maxCorrection), Self.maxCorrection)
            }
        }

        let step = (streamSampleRate / safeDeviceSR) * (1.0 + currentCorrection)
        let writeStartDouble = Double(writeStart)
        let maxValidFrame = writeEnd - 1
        let maxValidDouble = Double(maxValidFrame)

        for i in 0..<frameCount {
            let pos = readPosition

            // Check bounds in Double BEFORE converting to Int64 so NaN/Inf/out-of-range can never trap.
            if pos >= writeStartDouble && pos <= maxValidDouble {
                if inUnderrun {
                    // Recovering from underrun: trigger click-free fade-in if not already fading
                    inUnderrun = false
                    underrunFadeOutRemaining = 0
                    if fadeSamplesRemaining == 0 {
                        let recoverySamples = max(1, Int((safeDeviceSR * Self.underrunRecoveryFadeInSeconds).rounded()))
                        fadeTotalSamples = recoverySamples
                        fadeSamplesRemaining = recoverySamples
                    }
                }

                let rawIdx = Int64(floor(pos))
                let idx = min(max(rawIdx, writeStart), maxValidFrame)
                let frac = min(max(pos - Double(idx), 0.0), 1.0)
                var sampleL: Float
                var sampleR: Float

                if idx - 1 >= writeStart && idx + 2 < writeEnd {
                    // Interior fast path: pure 4-point Catmull-Rom / Hermite cubic interpolation
                    let s0 = slotIndex(for: idx - 1)
                    let s1 = slotIndex(for: idx)
                    let s2 = slotIndex(for: idx + 1)
                    let s3 = slotIndex(for: idx + 2)

                    sampleL = Self.hermite(
                        y0: Double(leftBuffer[s0]),
                        y1: Double(leftBuffer[s1]),
                        y2: Double(leftBuffer[s2]),
                        y3: Double(leftBuffer[s3]),
                        t: frac
                    )
                    sampleR = Self.hermite(
                        y0: Double(rightBuffer[s0]),
                        y1: Double(rightBuffer[s1]),
                        y2: Double(rightBuffer[s2]),
                        y3: Double(rightBuffer[s3]),
                        t: frac
                    )
                } else {
                    // Buffer start/end edge: clamp outer taps into [writeStart, writeEnd - 1]
                    let s0 = slotIndex(for: max(idx - 1, writeStart))
                    let s1 = slotIndex(for: idx)
                    let s2 = slotIndex(for: min(idx + 1, maxValidFrame))
                    let s3 = slotIndex(for: min(idx + 2, maxValidFrame))

                    sampleL = Self.hermite(
                        y0: Double(leftBuffer[s0]),
                        y1: Double(leftBuffer[s1]),
                        y2: Double(leftBuffer[s2]),
                        y3: Double(leftBuffer[s3]),
                        t: frac
                    )
                    sampleR = Self.hermite(
                        y0: Double(rightBuffer[s0]),
                        y1: Double(rightBuffer[s1]),
                        y2: Double(rightBuffer[s2]),
                        y3: Double(rightBuffer[s3]),
                        t: frac
                    )
                }

                if fadeSamplesRemaining > 0 {
                    let completed = fadeTotalSamples - fadeSamplesRemaining
                    let gain = Float(completed) / Float(fadeTotalSamples)
                    sampleL *= gain
                    sampleR *= gain
                    fadeSamplesRemaining -= 1
                }

                intoLeft[i] = sampleL
                intoRight[i] = sampleR
                lastOutputL = sampleL
                lastOutputR = sampleR
            } else {
                // Underrun: short fade-out on transition, then silence
                if !inUnderrun {
                    inUnderrun = true
                    localUnderrunCount &+= 1
                    underrunFadeOutRemaining = (lastOutputL != 0.0 || lastOutputR != 0.0)
                        ? Self.underrunFadeOutSamples
                        : 0
                }

                if underrunFadeOutRemaining > 0 {
                    underrunFadeOutRemaining -= 1
                    let gain = Float(underrunFadeOutRemaining) / Float(Self.underrunFadeOutSamples)
                    intoLeft[i] = lastOutputL * gain
                    intoRight[i] = lastOutputR * gain
                    if underrunFadeOutRemaining == 0 {
                        lastOutputL = 0.0
                        lastOutputR = 0.0
                    }
                } else {
                    intoLeft[i] = 0.0
                    intoRight[i] = 0.0
                }
            }

            readPosition += step
        }

        let framesAhead = max(0.0, Double(writeEnd) - max(readPosition, writeStartDouble))
        let bufferFillMs = (framesAhead / streamSampleRate) * 1000.0
        let driftPpm = currentCorrection * 1_000_000.0
        let trackingErrorMs = (trackingErrorFrames / streamSampleRate) * 1000.0
        publishTelemetry(
            bufferFillMs: bufferFillMs,
            driftPpm: driftPpm,
            trackingErrorMs: trackingErrorMs
        )
    }

    /// Returns a non-blocking snapshot of ring buffer telemetry for `ClientTelemetry`.
    public func telemetry() -> JitterBufferTelemetry {
        os_unfair_lock_lock(telemetryLock)
        let snap = sharedTelemetry
        os_unfair_lock_unlock(telemetryLock)
        return snap
    }

    // MARK: - Internal Helpers

    private func enqueueFrames(
        serverPlayTimeNs: UInt64,
        frameCount: Int,
        sampleAt: (Int) -> (Float, Float)
    ) {
        let count64 = Int64(frameCount)
        let cap64 = Int64(capacityFrames)
        let guard64 = Int64(min(Self.wrapGuardFrames, capacityFrames / 8))

        // Step 1: inspect/reserve timeline range under a tiny lock (no PCM copy while locked)
        os_unfair_lock_lock(stateLock)
        let capturedResetCounter = metadata.resetCounter
        var reanchor = false
        var startFrame: Int64 = 0
        var gapStart: Int64 = 0
        var gapEnd: Int64 = 0
        var minWritableFrame: Int64 = 0

        if !metadata.hasOrigin {
            reanchor = true
        } else {
            let deltaNs = MonotonicClock.signedDiff(serverPlayTimeNs, metadata.originServerTimeNs)
            let offsetFramesDouble = (Double(deltaNs) * streamSampleRate) / 1_000_000_000.0
            if !offsetFramesDouble.isFinite || abs(offsetFramesDouble) > Double(Int64.max / 4) {
                reanchor = true
            } else {
                let computedStart = metadata.originFrame + Int64(offsetFramesDouble.rounded())
                let gap = computedStart - metadata.writeFrameEnd

                // Re-anchor on massive forward gap (> capacity) or backwards jump before window start
                if gap > cap64 || (computedStart + count64) < metadata.writeFrameStart {
                    reanchor = true
                } else {
                    startFrame = computedStart
                    if gap > 0 {
                        gapStart = metadata.writeFrameEnd
                        gapEnd = computedStart
                    }
                }
            }
        }

        if reanchor {
            // Continue writing forward past the existing write head + guard band so a concurrent
            // consumer reading the previous epoch cannot race with slots being written for the new epoch.
            let newOriginFrame: Int64
            if metadata.hasOrigin && metadata.writeFrameEnd < (Int64.max / 2) {
                newOriginFrame = metadata.writeFrameEnd + guard64
            } else {
                newOriginFrame = 0
            }
            startFrame = newOriginFrame
            let endFrame = startFrame + count64
            minWritableFrame = max(startFrame, endFrame - (cap64 - guard64))

            if metadata.hasOrigin {
                let requiredStart = endFrame - (cap64 - guard64)
                if requiredStart > metadata.writeFrameStart {
                    metadata.writeFrameStart = min(metadata.writeFrameEnd, requiredStart)
                }
            }
        } else {
            let endFrame = startFrame + count64
            // Ignore duplicate / already-published packets so we never overwrite slots
            // that the consumer render thread may currently be reading.
            if endFrame <= metadata.writeFrameEnd {
                os_unfair_lock_unlock(stateLock)
                return
            }

            if endFrame - metadata.writeFrameStart > (cap64 - guard64) {
                // Advance tail before overwriting wrapped slots so consumer stays clear
                metadata.writeFrameStart = max(metadata.writeFrameStart, endFrame - (cap64 - guard64))
            }
            // Only write frames strictly at or beyond the previously published write head
            minWritableFrame = max(metadata.writeFrameStart, metadata.writeFrameEnd)
        }
        os_unfair_lock_unlock(stateLock)

        let endFrame = startFrame + count64

        // Step 2: zero-fill any skipped gap and write PCM samples outside the lock
        if !reanchor && gapEnd > gapStart {
            let clampedGapStart = max(gapStart, minWritableFrame)
            var frame = clampedGapStart
            while frame < gapEnd {
                let slot = slotIndex(for: frame)
                leftBuffer[slot] = 0.0
                rightBuffer[slot] = 0.0
                frame += 1
            }
        }

        let skipFrames = minWritableFrame - startFrame
        let minSampleIdx = skipFrames > 0 ? Int(min(skipFrames, count64)) : 0
        let startSample = max(minSampleIdx, frameCount > capacityFrames ? (frameCount - capacityFrames) : 0)
        if startSample < frameCount {
            for i in startSample..<frameCount {
                let (l, r) = sampleAt(i)
                let slot = slotIndex(for: startFrame + Int64(i))
                leftBuffer[slot] = l
                rightBuffer[slot] = r
            }
        }

        // Step 3: atomically publish updated write head / new epoch under tiny lock
        os_unfair_lock_lock(stateLock)
        // If reset() ran concurrently while copying PCM, discard this stale publish.
        guard metadata.resetCounter == capturedResetCounter else {
            os_unfair_lock_unlock(stateLock)
            return
        }
        if reanchor {
            metadata.hasOrigin = true
            metadata.originServerTimeNs = serverPlayTimeNs
            metadata.originFrame = startFrame
            metadata.writeFrameStart = max(minWritableFrame, endFrame - cap64)
            metadata.writeFrameEnd = endFrame
            metadata.timelineEpoch &+= 1
        } else {
            let publishedEnd = max(metadata.writeFrameEnd, endFrame)
            metadata.writeFrameEnd = publishedEnd
            let minAllowedStart = publishedEnd - cap64
            if metadata.writeFrameStart < minAllowedStart {
                metadata.writeFrameStart = minAllowedStart
            }
        }
        os_unfair_lock_unlock(stateLock)
    }

    private func fillPreStartSilence(
        intoLeft: UnsafeMutablePointer<Float>,
        intoRight: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        for i in 0..<frameCount {
            intoLeft[i] = 0.0
            intoRight[i] = 0.0
        }
    }

    private func fillUnderrunSilence(
        intoLeft: UnsafeMutablePointer<Float>,
        intoRight: UnsafeMutablePointer<Float>,
        startIndex: Int,
        frameCount: Int
    ) {
        if !inUnderrun {
            inUnderrun = true
            localUnderrunCount &+= 1
            underrunFadeOutRemaining = (lastOutputL != 0.0 || lastOutputR != 0.0)
                ? Self.underrunFadeOutSamples
                : 0
        }

        for i in startIndex..<frameCount {
            if underrunFadeOutRemaining > 0 {
                underrunFadeOutRemaining -= 1
                let gain = Float(underrunFadeOutRemaining) / Float(Self.underrunFadeOutSamples)
                intoLeft[i] = lastOutputL * gain
                intoRight[i] = lastOutputR * gain
                if underrunFadeOutRemaining == 0 {
                    lastOutputL = 0.0
                    lastOutputR = 0.0
                }
            } else {
                intoLeft[i] = 0.0
                intoRight[i] = 0.0
            }
        }
    }

    private func publishTelemetry(
        bufferFillMs: Double,
        driftPpm: Double,
        trackingErrorMs: Double
    ) {
        if os_unfair_lock_trylock(telemetryLock) {
            sharedTelemetry = JitterBufferTelemetry(
                bufferFillMs: bufferFillMs,
                driftPpm: driftPpm,
                underrunCount: localUnderrunCount,
                resyncCount: localResyncCount,
                trackingErrorMs: trackingErrorMs
            )
            os_unfair_lock_unlock(telemetryLock)
        }
    }

    @inline(__always)
    private func slotIndex(for frameIndex: Int64) -> Int {
        let cap = Int64(capacityFrames)
        let rem = frameIndex % cap
        return Int(rem >= 0 ? rem : rem + cap)
    }

    /// 4-point Catmull-Rom / Hermite cubic interpolation between `y1` (`t = 0`) and `y2` (`t = 1`).
    @inline(__always)
    private static func hermite(y0: Double, y1: Double, y2: Double, y3: Double, t: Double) -> Float {
        let c0 = y1
        let c1 = 0.5 * (y2 - y0)
        let c2 = y0 - 2.5 * y1 + 2.0 * y2 - 0.5 * y3
        let c3 = 0.5 * (y3 - y0) + 1.5 * (y1 - y2)
        return Float(((c3 * t + c2) * t + c1) * t + c0)
    }
}
