import Foundation
import os

// MARK: - BiquadFilter

/// Double-precision Direct Form II Transposed 2nd-order IIR biquad filter.
///
/// Using `Double` internal state (`z1`, `z2`) prevents low-frequency quantization
/// noise and limit-cycle drift at low crossover ratios (e.g. 140 Hz at 48 kHz).
public struct BiquadFilter: Sendable {
    public var b0: Double
    public var b1: Double
    public var b2: Double
    public var a1: Double
    public var a2: Double

    private var z1: Double = 0.0
    private var z2: Double = 0.0

    public init(
        b0: Double = 1.0,
        b1: Double = 0.0,
        b2: Double = 0.0,
        a1: Double = 0.0,
        a2: Double = 0.0
    ) {
        self.b0 = b0
        self.b1 = b1
        self.b2 = b2
        self.a1 = a1
        self.a2 = a2
    }

    /// Creates a 2nd-order Butterworth low-pass filter (`Q = 1 / sqrt(2)`).
    public static func butterworthLowPass(cutoffHz: Double, sampleRate: Double) -> BiquadFilter {
        var filter = BiquadFilter()
        filter.setButterworthLowPass(cutoffHz: cutoffHz, sampleRate: sampleRate)
        return filter
    }

    /// Creates a 2nd-order Butterworth high-pass filter (`Q = 1 / sqrt(2)`).
    public static func butterworthHighPass(cutoffHz: Double, sampleRate: Double) -> BiquadFilter {
        var filter = BiquadFilter()
        filter.setButterworthHighPass(cutoffHz: cutoffHz, sampleRate: sampleRate)
        return filter
    }

    /// Updates coefficients in place for a 2nd-order Butterworth LPF (`Q = 1 / sqrt(2)`).
    public mutating func setButterworthLowPass(cutoffHz: Double, sampleRate: Double) {
        let sr = (sampleRate.isFinite && sampleRate > 0.0) ? sampleRate : AudioConstants.sampleRate
        let fc = min(max(cutoffHz.isFinite ? cutoffHz : AudioConstants.defaultCrossoverHz, 10.0), sr * 0.45)
        let w0 = 2.0 * Double.pi * fc / sr
        let cosW0 = cos(w0)
        let sinW0 = sin(w0)
        // Q = 1 / sqrt(2) => alpha = sin(w0) / (2 * Q) = sin(w0) / sqrt(2)
        let alpha = sinW0 / sqrt(2.0)
        let a0 = 1.0 + alpha

        let oneMinusCos = 1.0 - cosW0
        self.b0 = (oneMinusCos * 0.5) / a0
        self.b1 = oneMinusCos / a0
        self.b2 = self.b0
        self.a1 = (-2.0 * cosW0) / a0
        self.a2 = (1.0 - alpha) / a0
    }

    /// Updates coefficients in place for a 2nd-order Butterworth HPF (`Q = 1 / sqrt(2)`).
    public mutating func setButterworthHighPass(cutoffHz: Double, sampleRate: Double) {
        let sr = (sampleRate.isFinite && sampleRate > 0.0) ? sampleRate : AudioConstants.sampleRate
        let fc = min(max(cutoffHz.isFinite ? cutoffHz : AudioConstants.defaultCrossoverHz, 10.0), sr * 0.45)
        let w0 = 2.0 * Double.pi * fc / sr
        let cosW0 = cos(w0)
        let sinW0 = sin(w0)
        let alpha = sinW0 / sqrt(2.0)
        let a0 = 1.0 + alpha

        let onePlusCos = 1.0 + cosW0
        self.b0 = (onePlusCos * 0.5) / a0
        self.b1 = -onePlusCos / a0
        self.b2 = self.b0
        self.a1 = (-2.0 * cosW0) / a0
        self.a2 = (1.0 - alpha) / a0
    }

    /// Clears internal filter delay elements.
    @inline(__always)
    public mutating func reset() {
        z1 = 0.0
        z2 = 0.0
    }

    /// Processes a single sample using Direct Form II Transposed.
    /// Guards against non-finite state propagation and flushes subnormals for Intel CPU safety.
    @inline(__always)
    public mutating func process(_ input: Double) -> Double {
        let output = b0 * input + z1
        guard output.isFinite else {
            z1 = 0.0
            z2 = 0.0
            return 0.0
        }
        var nextZ1 = b1 * input - a1 * output + z2
        var nextZ2 = b2 * input - a2 * output
        // Flush subnormals (< -500 dB) to prevent x86_64 denormal performance cliffs on silence
        if abs(nextZ1) < 1e-25 { nextZ1 = 0.0 }
        if abs(nextZ2) < 1e-25 { nextZ2 = 0.0 }
        z1 = nextZ1
        z2 = nextZ2
        return output
    }
}

// MARK: - LR4Filter

/// Linkwitz-Riley 4th-order (24 dB/octave) filter built from two cascaded identical
/// 2nd-order Butterworth biquad sections.
///
/// Paired LR4 LPF and HPF sections are in-phase at the crossover frequency (-6 dB each)
/// and sum flat to 0 dB across the entire spectrum (`|LPF(f) + HPF(f)| == 1.0`).
public struct LR4Filter: Sendable {
    private var stage1: BiquadFilter
    private var stage2: BiquadFilter

    public init() {
        self.stage1 = BiquadFilter()
        self.stage2 = BiquadFilter()
    }

    public mutating func setLowPass(cutoffHz: Double, sampleRate: Double) {
        stage1.setButterworthLowPass(cutoffHz: cutoffHz, sampleRate: sampleRate)
        stage2.setButterworthLowPass(cutoffHz: cutoffHz, sampleRate: sampleRate)
    }

    public mutating func setHighPass(cutoffHz: Double, sampleRate: Double) {
        stage1.setButterworthHighPass(cutoffHz: cutoffHz, sampleRate: sampleRate)
        stage2.setButterworthHighPass(cutoffHz: cutoffHz, sampleRate: sampleRate)
    }

    @inline(__always)
    public mutating func reset() {
        stage1.reset()
        stage2.reset()
    }

    @inline(__always)
    public mutating func process(_ input: Double) -> Double {
        stage2.process(stage1.process(input))
    }
}

// MARK: - CrossoverDSP

/// Real-time-safe multi-role Linkwitz-Riley 4th-order (LR4) crossover, channel router,
/// smooth gain/mute ramper, synchronous calibration click generator, and soft-knee limiter.
///
/// Thread safety:
/// - Configuration updates (`updateConfig`, `configure`, `scheduleTestClick`, `reset`)
///   may be called from any UI/network thread.
/// - `process(...)` performs ZERO heap allocations and ZERO blocking locks: it uses
///   `os_unfair_lock_trylock` to latch pending POD parameters and keeps previous parameters
///   for that callback if momentarily contended.
public final class CrossoverDSP: @unchecked Sendable {

    /// Plain POD parameter block exchanged between control threads and the audio thread.
    private struct PendingState {
        var role: SpeakerRole = .full
        var hpfEnabled: Bool = false
        var crossoverHz: Double = AudioConstants.defaultCrossoverHz
        var gainDb: Double = 0.0
        var speakerMuted: Bool = false
        var masterGainDb: Double = 0.0
        var masterMuted: Bool = false
        var localMuted: Bool = false
        var calibrationBypassActive: Bool = false
        var sampleRate: Double = AudioConstants.sampleRate
        var version: UInt64 = 0
        var resetToken: UInt64 = 0
        var scheduledClickServerTimeNs: UInt64 = 0
        var hasScheduledClick: Bool = false
        var clickToken: UInt64 = 0
        var scheduledChimeServerTimeNs: UInt64 = 0
        var hasScheduledChime: Bool = false
        var chimeToken: UInt64 = 0
        var sweepSlot: Int = 0
        var rtInUseSlot: Int = 0
        var sweepLength: Int = 0
        var sweepSampleRate: Double = AudioConstants.sampleRate
        var sweepStartServerTimeNs: UInt64 = 0
        var sweepGainLinear: Float = CalibrationSweepCommand.defaultGainLinear
        var hasScheduledSweep: Bool = false
        var sweepToken: UInt64 = 0
    }

    // Limiter threshold (-1 dBFS)
    private static let limiterThreshold: Double = 0.891
    // Calibration click parameters: 10 ms, 1000 Hz Hann-windowed sine burst, amplitude 0.6
    private static let clickDurationSeconds: Double = 0.010
    private static let clickFrequencyHz: Double = 1000.0
    private static let clickAmplitude: Double = 0.6
    // Locate chime parameters: two-tone ascending C5 (85 ms) -> G5 (115 ms) harmonic chime
    private static let chimeTone1FrequencyHz: Double = 523.25
    private static let chimeTone1DurationSeconds: Double = 0.085
    private static let chimeTone2FrequencyHz: Double = 783.99
    private static let chimeTone2DurationSeconds: Double = 0.115
    private static let chimeAmplitude: Double = 0.28
    private static let chimeSecondHarmonicGain: Double = 0.15
    // RT-safe output level metering parameters (1-pole bass LPF @ 160 Hz, fast attack / smooth release)
    private static let meterBassCutoffHz: Double = 160.0
    private static let meterAttackCoeff: Double = 0.55
    private static let meterReleaseCoeff: Double = 0.22
    // Smooth gain ramp time constant (~10 ms)
    private static let gainRampSeconds: Double = 0.010
    // Smooth crossover frequency slew duration (~20 ms) and coefficient update stride
    private static let crossoverRampSeconds: Double = 0.020
    private static let crossoverUpdateStride: Int = 64
    // Pre-allocated calibration sweep capacity (supports up to 1.0 s @ 192 kHz / 2.0 s @ 96 kHz / 4.0 s @ 48 kHz)
    private static let maxSweepSamples: Int = 192_000
    private static let maxTrackedSweepIds: Int = 32

    // Shared control-to-audio POD state protected by a lightweight unfair lock
    private let lock: os_unfair_lock_t
    private var pending: PendingState

    // Dedicated audio-to-UI metering lock (RT thread only uses os_unfair_lock_trylock, never blocks)
    private let meterLock: os_unfair_lock_t
    private var publishedLevels: AudioLevelSnapshot = .silent
    private var publishedResetToken: UInt64 = 0

    // Control-thread-only lock serializing sweep pre-generation & ID deduplication (never taken on RT thread)
    private let sweepWriteLock: os_unfair_lock_t
    private var recentSweepIds: [UUID] = []

    // Triple-buffered pre-allocated sweep PCM slots (zero allocations & zero copies on RT thread)
    private let sweepBuffer0: UnsafeMutablePointer<Float>
    private let sweepBuffer1: UnsafeMutablePointer<Float>
    private let sweepBuffer2: UnsafeMutablePointer<Float>

    // Audio-thread-exclusive DSP state (never touched outside process or init)
    private var appliedVersion: UInt64 = 0
    private var appliedResetToken: UInt64 = 0
    private var appliedClickToken: UInt64 = 0
    private var appliedChimeToken: UInt64 = 0
    private var appliedSweepToken: UInt64 = 0
    private var hasProcessedFirstBuffer: Bool = false

    private var activeRole: SpeakerRole = .full
    private var activeHpfEnabled: Bool = false
    private var activeCalibrationBypass: Bool = false
    private var activeLocalMuted: Bool = false
    private var activeCrossoverHz: Double = AudioConstants.defaultCrossoverHz
    private var targetCrossoverHz: Double = AudioConstants.defaultCrossoverHz
    private var crossoverStepPerSample: Double = 0.0
    private var crossoverRampSamplesRemaining: Int = 0
    private var crossoverStrideCounter: Int = 0
    private var activeSampleRate: Double = AudioConstants.sampleRate

    // 8 biquad sections total: LPF L/R (4) + HPF L/R (4)
    private var lpfL = LR4Filter()
    private var lpfR = LR4Filter()
    private var hpfL = LR4Filter()
    private var hpfR = LR4Filter()

    // Smooth linear gain ramp state
    private var currentGain: Double = 1.0
    private var targetGain: Double = 1.0
    private var gainStep: Double = 0.0
    private var rampSamplesRemaining: Int = 0

    // Active calibration click state on audio thread
    private var hasPendingClick: Bool = false
    private var pendingClickServerTimeNs: UInt64 = 0

    // Active locate chime state on audio thread
    private var hasPendingChime: Bool = false
    private var pendingChimeServerTimeNs: UInt64 = 0

    // Audio-thread-exclusive output level metering state
    private var meterBassAlpha: Double = 0.0
    private var meterBassLPState: Double = 0.0
    private var meterRmsL: Double = 0.0
    private var meterRmsR: Double = 0.0
    private var meterBass: Double = 0.0
    private var meterPeak: Double = 0.0

    // Active calibration sweep state on audio thread
    private var hasPendingSweep: Bool = false
    private var activeSweepSlot: Int = 0
    private var activeSweepLength: Int = 0
    private var activeSweepSampleRate: Double = AudioConstants.sampleRate
    private var activeSweepStartServerTimeNs: UInt64 = 0
    private var activeSweepGainLinear: Double = Double(CalibrationSweepCommand.defaultGainLinear)

    public init(sampleRate: Double = AudioConstants.sampleRate) {
        let validSR = (sampleRate.isFinite && sampleRate > 0.0) ? sampleRate : AudioConstants.sampleRate
        self.lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.lock.initialize(to: os_unfair_lock())
        self.meterLock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.meterLock.initialize(to: os_unfair_lock())
        self.sweepWriteLock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.sweepWriteLock.initialize(to: os_unfair_lock())
        self.sweepBuffer0 = UnsafeMutablePointer<Float>.allocate(capacity: Self.maxSweepSamples)
        self.sweepBuffer0.initialize(repeating: 0.0, count: Self.maxSweepSamples)
        self.sweepBuffer1 = UnsafeMutablePointer<Float>.allocate(capacity: Self.maxSweepSamples)
        self.sweepBuffer1.initialize(repeating: 0.0, count: Self.maxSweepSamples)
        self.sweepBuffer2 = UnsafeMutablePointer<Float>.allocate(capacity: Self.maxSweepSamples)
        self.sweepBuffer2.initialize(repeating: 0.0, count: Self.maxSweepSamples)
        var initial = PendingState()
        initial.sampleRate = validSR
        initial.sweepSampleRate = validSR
        self.pending = initial
        self.activeSampleRate = validSR
        self.activeSweepSampleRate = validSR
        self.meterBassAlpha = Self.computeBassMeterAlpha(sampleRate: validSR)
        recomputeFilterCoefficients(cutoffHz: activeCrossoverHz, sampleRate: validSR)
    }

    deinit {
        sweepBuffer0.deinitialize(count: Self.maxSweepSamples)
        sweepBuffer0.deallocate()
        sweepBuffer1.deinitialize(count: Self.maxSweepSamples)
        sweepBuffer1.deallocate()
        sweepBuffer2.deinitialize(count: Self.maxSweepSamples)
        sweepBuffer2.deallocate()
        sweepWriteLock.deinitialize(count: 1)
        sweepWriteLock.deallocate()
        meterLock.deinitialize(count: 1)
        meterLock.deallocate()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    /// Updates the processing sample rate (safe to call from any thread).
    public func configure(sampleRate: Double) {
        guard sampleRate.isFinite && sampleRate > 0.0 else { return }
        os_unfair_lock_lock(lock)
        pending.sampleRate = sampleRate
        pending.version &+= 1
        os_unfair_lock_unlock(lock)
    }

    /// Updates speaker DSP, routing, and volume/mute parameters (safe to call from any thread).
    public func updateConfig(
        _ config: SpeakerConfig,
        masterGainDb: Double,
        masterMuted: Bool,
        localMuted: Bool,
        calibrationBypassActive: Bool = false
    ) {
        let safeMasterGain = masterGainDb.isFinite ? masterGainDb : 0.0
        os_unfair_lock_lock(lock)
        pending.role = config.role
        pending.hpfEnabled = config.hpfEnabled
        pending.crossoverHz = config.crossoverHz
        pending.gainDb = config.gainDb
        pending.speakerMuted = config.muted
        pending.masterGainDb = safeMasterGain
        pending.masterMuted = masterMuted
        pending.localMuted = localMuted
        pending.calibrationBypassActive = calibrationBypassActive
        pending.version &+= 1
        os_unfair_lock_unlock(lock)
    }

    /// Schedules a synchronous 10 ms 1000 Hz Hann-windowed calibration click at the
    /// specified server monotonic timestamp (ns).
    public func scheduleTestClick(atServerTimeNs serverTimeNs: UInt64) {
        os_unfair_lock_lock(lock)
        pending.scheduledClickServerTimeNs = serverTimeNs
        pending.hasScheduledClick = true
        pending.clickToken &+= 1
        os_unfair_lock_unlock(lock)
    }

    /// Schedules a synchronous two-tone ascending harmonic locate chime (C5 -> G5, 200 ms total)
    /// at the specified server monotonic timestamp (ns).
    ///
    /// Synthesized analytically on the audio thread with zero allocations. Respects local mute
    /// (`localMuted`) and suppresses itself during `calibrationBypassActive`, while playing even
    /// if the speaker is software-muted by Master (`speakerMuted` / `masterMuted`) so users can
    /// locate any speaker on the Sound Stage.
    public func scheduleLocateChime(atServerTimeNs serverTimeNs: UInt64) {
        os_unfair_lock_lock(lock)
        pending.scheduledChimeServerTimeNs = serverTimeNs
        pending.hasScheduledChime = true
        pending.chimeToken &+= 1
        os_unfair_lock_unlock(lock)
    }

    /// Returns the latest smoothed stereo RMS, bass energy (~160 Hz LPF), and peak output levels.
    ///
    /// Safe to call from any UI or telemetry thread without ever blocking the audio render thread.
    public func currentAudioLevels() -> AudioLevelSnapshot {
        os_unfair_lock_lock(meterLock)
        let snapshot = publishedLevels
        os_unfair_lock_unlock(meterLock)
        return snapshot
    }

    /// Schedules a synchronous logarithmic calibration sweep (safe to call from any non-RT thread).
    ///
    /// Deduplicates by `command.id` so retransmitted `ConfigUpdateMessage` frames never replay
    /// the same sweep twice, and pre-generates PCM into an unused triple-buffered slot so the
    /// audio render thread never allocates or copies buffers.
    ///
    /// During playback, sweeps bypass crossover role filtering, `gainDb`, `speakerMuted`, and
    /// `masterMuted` so `.sub` and master-muted speakers calibrate cleanly at `command.gainLinear`,
    /// while strictly honoring `localMuted` (local hardware/broadcast-only mute stays silent).
    public func scheduleCalibrationSweep(_ command: CalibrationSweepCommand) {
        os_unfair_lock_lock(sweepWriteLock)
        defer { os_unfair_lock_unlock(sweepWriteLock) }

        if recentSweepIds.contains(command.id) {
            return
        }
        recentSweepIds.append(command.id)
        if recentSweepIds.count > Self.maxTrackedSweepIds {
            recentSweepIds.removeFirst(recentSweepIds.count - Self.maxTrackedSweepIds)
        }

        os_unfair_lock_lock(lock)
        let sr = pending.sampleRate
        let rtSlot = pending.rtInUseSlot
        let publishedSlot = pending.sweepSlot
        os_unfair_lock_unlock(lock)

        let writeSlot = Self.selectFreeSlot(rtSlot: rtSlot, publishedSlot: publishedSlot)
        let generated = AcousticCalibrator.generateLogSweep(
            sampleRate: sr,
            durationMs: command.durationMs,
            startHz: command.startHz,
            endHz: command.endHz
        )
        let copyCount = min(generated.count, Self.maxSweepSamples)
        let dst = sweepBufferPointer(forSlot: writeSlot)
        generated.withUnsafeBufferPointer { src in
            if let base = src.baseAddress, copyCount > 0 {
                dst.update(from: base, count: copyCount)
            }
        }
        // Apply a short Hann fade-out if an ultra-high sample rate ever required truncation
        if generated.count > Self.maxSweepSamples && copyCount > 1 {
            let fadeSamples = min(Int((0.010 * sr).rounded()), copyCount / 4)
            if fadeSamples > 0 {
                let invFade = Double.pi / Double(fadeSamples)
                for i in 0..<fadeSamples {
                    let window = Float(0.5 * (1.0 - cos(Double(i) * invFade)))
                    dst[copyCount - 1 - i] *= window
                }
            }
        }

        os_unfair_lock_lock(lock)
        pending.sweepSlot = writeSlot
        pending.sweepLength = copyCount
        pending.sweepSampleRate = sr
        pending.sweepStartServerTimeNs = command.startServerTimeNs
        pending.sweepGainLinear = command.gainLinear
        pending.hasScheduledSweep = copyCount > 0
        pending.sweepToken &+= 1
        os_unfair_lock_unlock(lock)
    }

    /// Requests clearing all filter states, meter accumulators, and any pending click/chime/sweep.
    public func reset() {
        os_unfair_lock_lock(sweepWriteLock)
        recentSweepIds.removeAll(keepingCapacity: true)
        os_unfair_lock_unlock(sweepWriteLock)

        os_unfair_lock_lock(lock)
        pending.hasScheduledClick = false
        pending.hasScheduledChime = false
        pending.hasScheduledSweep = false
        pending.resetToken &+= 1
        let resetToken = pending.resetToken
        os_unfair_lock_unlock(lock)

        os_unfair_lock_lock(meterLock)
        publishedLevels = .silent
        if Int64(bitPattern: resetToken &- publishedResetToken) > 0 {
            publishedResetToken = resetToken
        }
        os_unfair_lock_unlock(meterLock)
    }

    /// Processes stereo audio buffers in place on the real-time audio render thread.
    ///
    /// Performs zero heap allocations and never blocks on locks.
    public func process(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int,
        bufferStartServerTimeNs: UInt64 = 0
    ) {
        guard frameCount > 0 else { return }

        // Non-blocking parameter sync from control thread
        if os_unfair_lock_trylock(lock) {
            if pending.sweepToken != appliedSweepToken {
                pending.rtInUseSlot = pending.sweepSlot
            }
            let snapshot = pending
            os_unfair_lock_unlock(lock)
            applySnapshotIfNeeded(snapshot)
        }

        // Precompute click overlap for this buffer (zero allocations)
        let clickLengthSamples = max(1, Int((activeSampleRate * Self.clickDurationSeconds).rounded()))
        var clickStartOffset: Int = 0
        var clickActiveInThisBuffer = false

        if hasPendingClick {
            let deltaNs = MonotonicClock.signedDiff(pendingClickServerTimeNs, bufferStartServerTimeNs)
            let startOffsetDouble = (Double(deltaNs) * activeSampleRate) / 1_000_000_000.0
            if startOffsetDouble <= Double(-clickLengthSamples) {
                // Click timestamp is entirely in the past; discard.
                hasPendingClick = false
            } else if startOffsetDouble < Double(frameCount) {
                clickStartOffset = Int(startOffsetDouble.rounded())
                if clickStartOffset + clickLengthSamples <= 0 {
                    hasPendingClick = false
                } else if clickStartOffset < frameCount {
                    clickActiveInThisBuffer = true
                }
            }
        }

        // Precompute locate chime overlap for this buffer (zero allocations)
        let chimeTone1Samples = max(1, Int((activeSampleRate * Self.chimeTone1DurationSeconds).rounded()))
        let chimeTone2Samples = max(1, Int((activeSampleRate * Self.chimeTone2DurationSeconds).rounded()))
        let chimeTotalSamples = chimeTone1Samples + chimeTone2Samples
        var chimeStartOffset: Int = 0
        var chimeActiveInThisBuffer = false

        if hasPendingChime {
            let deltaNs = MonotonicClock.signedDiff(pendingChimeServerTimeNs, bufferStartServerTimeNs)
            let startOffsetDouble = (Double(deltaNs) * activeSampleRate) / 1_000_000_000.0
            if startOffsetDouble <= Double(-chimeTotalSamples) {
                hasPendingChime = false
            } else if startOffsetDouble < Double(frameCount) {
                chimeStartOffset = Int(startOffsetDouble.rounded())
                if chimeStartOffset + chimeTotalSamples <= 0 {
                    hasPendingChime = false
                } else if chimeStartOffset < frameCount {
                    chimeActiveInThisBuffer = true
                }
            }
        }

        // Precompute calibration sweep overlap for this buffer (zero allocations)
        let sweepLength = activeSweepLength
        var sweepStartOffset: Int = 0
        var sweepActiveInThisBuffer = false

        if hasPendingSweep && sweepLength > 0 {
            let deltaNs = MonotonicClock.signedDiff(activeSweepStartServerTimeNs, bufferStartServerTimeNs)
            let startOffsetDouble = (Double(deltaNs) * activeSampleRate) / 1_000_000_000.0
            if startOffsetDouble <= Double(-sweepLength) {
                hasPendingSweep = false
            } else if startOffsetDouble < Double(frameCount) {
                sweepStartOffset = Int(startOffsetDouble.rounded())
                if sweepStartOffset + sweepLength <= 0 {
                    hasPendingSweep = false
                } else if sweepStartOffset < frameCount {
                    sweepActiveInThisBuffer = true
                }
            }
        }

        let role = activeRole
        let hpfEnabled = activeHpfEnabled
        let calibrationBypass = activeCalibrationBypass
        // Strictly honor local hardware/broadcast-only mute (`localMuted`) even during calibration,
        // while allowing sweeps to bypass Master-side mutes (`speakerMuted`, `masterMuted`),
        // crossover role filtering, and `gainDb`.
        let allowSweep = !activeLocalMuted
        let allowChime = !activeLocalMuted && !calibrationBypass
        let sweepPtr = sweepBufferPointer(forSlot: activeSweepSlot)
        let sweepGain = activeSweepGainLinear
        let sampleRate = activeSampleRate
        let clickPhaseStep = 2.0 * Double.pi * Self.clickFrequencyHz / sampleRate
        let hannDenom = Double(max(1, clickLengthSamples - 1))
        let hannStep = 2.0 * Double.pi / hannDenom
        let chimePhaseStep1 = 2.0 * Double.pi * Self.chimeTone1FrequencyHz / sampleRate
        let chimePhaseStep2 = 2.0 * Double.pi * Self.chimeTone2FrequencyHz / sampleRate
        let chimeHannStep1 = 2.0 * Double.pi / Double(max(1, chimeTone1Samples - 1))
        let chimeHannStep2 = 2.0 * Double.pi / Double(max(1, chimeTone2Samples - 1))
        let bassAlpha = meterBassAlpha

        var sumSqL: Double = 0.0
        var sumSqR: Double = 0.0
        var bassSumSq: Double = 0.0
        var bufPeak: Double = 0.0

        for i in 0..<frameCount {
            var outL: Double
            var outR: Double

            if calibrationBypass && currentGain == 0.0 && rampSamplesRemaining == 0 {
                // Music has completed its fade-out (or started bypassed); strictly zero music bleed
                outL = 0.0
                outR = 0.0
            } else {
                // Smooth crossover frequency slewing when user adjusts slider live
                if crossoverRampSamplesRemaining > 0 {
                    activeCrossoverHz += crossoverStepPerSample
                    crossoverRampSamplesRemaining -= 1
                    crossoverStrideCounter -= 1
                    if crossoverRampSamplesRemaining == 0 {
                        activeCrossoverHz = targetCrossoverHz
                        crossoverStepPerSample = 0.0
                        recomputeFilterCoefficients(cutoffHz: activeCrossoverHz, sampleRate: sampleRate)
                    } else if crossoverStrideCounter <= 0 {
                        crossoverStrideCounter = Self.crossoverUpdateStride
                        recomputeFilterCoefficients(cutoffHz: activeCrossoverHz, sampleRate: sampleRate)
                    }
                }

                // Sanitize inputs so a single NaN/Inf cannot poison IIR state
                let rawL = left[i]
                let rawR = right[i]
                let inL = rawL.isFinite ? Double(rawL) : 0.0
                let inR = rawR.isFinite ? Double(rawR) : 0.0

                // Role routing & LR4 crossover
                switch role {
                case .full:
                    if hpfEnabled {
                        outL = hpfL.process(inL)
                        outR = hpfR.process(inR)
                    } else {
                        outL = inL
                        outR = inR
                    }

                case .left:
                    let ch = hpfEnabled ? hpfL.process(inL) : inL
                    outL = ch
                    outR = ch

                case .right:
                    let ch = hpfEnabled ? hpfR.process(inR) : inR
                    outL = ch
                    outR = ch

                case .leftWithMonoBass:
                    let mono = 0.5 * (inL + inR)
                    let bass = lpfL.process(mono)
                    let midHigh = hpfL.process(inL)
                    let combined = bass + midHigh
                    outL = combined
                    outR = combined

                case .sub:
                    let mono = 0.5 * (inL + inR)
                    let bass = lpfL.process(mono)
                    outL = bass
                    outR = bass

                case .subCenter:
                    let mono = 0.5 * (inL + inR)
                    let bass = lpfL.process(mono)
                    let center = hpfL.process(mono) * 0.5 // -6 dB
                    let combined = bass + center
                    outL = combined
                    outR = combined
                }

                // Smooth per-sample linear gain & mute ramp
                if rampSamplesRemaining > 0 {
                    currentGain += gainStep
                    rampSamplesRemaining -= 1
                    if rampSamplesRemaining == 0 {
                        currentGain = targetGain
                        if calibrationBypass && currentGain == 0.0 {
                            // Clear IIR filter memory silently once fade-out reaches zero
                            resetFilters()
                        }
                    }
                }
                outL *= currentGain
                outR *= currentGain

                // Add synchronous calibration click (post-crossover so .sub speakers remain audible).
                // Scales with min(currentGain, 1.0) so muted speakers stay strictly silent (and
                // fade smoothly if muted mid-click), quiet volume levels are respected, and boosted
                // gains never push the click above safe amplitude.
                if clickActiveInThisBuffer && !calibrationBypass {
                    let clickGain = min(currentGain, 1.0)
                    if clickGain > 0.0 {
                        let k = i - clickStartOffset
                        if k >= 0 && k < clickLengthSamples {
                            let window = 0.5 * (1.0 - cos(hannStep * Double(k)))
                            let burst = Self.clickAmplitude * clickGain * window * sin(clickPhaseStep * Double(k))
                            outL += burst
                            outR += burst
                        }
                    }
                }
            }

            // Add synchronous acoustic calibration sweep (bypasses crossover role & gainDb so .sub
            // plays full 400–4000 Hz cleanly at command.gainLinear, routed before peak limiter).
            if sweepActiveInThisBuffer && allowSweep {
                let k = i - sweepStartOffset
                if k >= 0 && k < sweepLength {
                    let sweepSample = Double(sweepPtr[k]) * sweepGain
                    outL += sweepSample
                    outR += sweepSample
                }
            }

            // Add synchronous locate chime (two-tone ascending C5 -> G5 harmonic bell).
            // Bypasses Master-side mutes & crossover so any speaker (even muted or .sub) can be
            // located, while strictly honoring localMuted and skipping during calibration bypass.
            if chimeActiveInThisBuffer && allowChime {
                let k = i - chimeStartOffset
                if k >= 0 && k < chimeTotalSamples {
                    let chimeSample: Double
                    if k < chimeTone1Samples {
                        let kd = Double(k)
                        let env = 0.5 * (1.0 - cos(chimeHannStep1 * kd))
                        let phase = chimePhaseStep1 * kd
                        chimeSample = Self.chimeAmplitude * env
                            * (sin(phase) + Self.chimeSecondHarmonicGain * sin(2.0 * phase))
                    } else {
                        let k2 = Double(k - chimeTone1Samples)
                        let env = 0.5 * (1.0 - cos(chimeHannStep2 * k2))
                        let phase = chimePhaseStep2 * k2
                        chimeSample = Self.chimeAmplitude * env
                            * (sin(phase) + Self.chimeSecondHarmonicGain * sin(2.0 * phase))
                    }
                    outL += chimeSample
                    outR += chimeSample
                }
            }

            // Soft-knee peak limiter & NaN/Inf clamp
            let limitedL = Self.softLimit(outL)
            let limitedR = Self.softLimit(outR)
            left[i] = limitedL
            right[i] = limitedR

            // RT-safe RMS, peak, and ~160 Hz bass energy accumulation
            let mL = Double(limitedL)
            let mR = Double(limitedR)
            sumSqL += mL * mL
            sumSqR += mR * mR
            let absSample = max(abs(mL), abs(mR))
            if absSample > bufPeak {
                bufPeak = absSample
            }
            let monoOut = 0.5 * (mL + mR)
            meterBassLPState += bassAlpha * (monoOut - meterBassLPState)
            if !meterBassLPState.isFinite || abs(meterBassLPState) < 1e-25 {
                meterBassLPState = 0.0
            }
            bassSumSq += meterBassLPState * meterBassLPState
        }

        if clickActiveInThisBuffer && (clickStartOffset + clickLengthSamples) <= frameCount {
            hasPendingClick = false
        }
        if chimeActiveInThisBuffer && (chimeStartOffset + chimeTotalSamples) <= frameCount {
            hasPendingChime = false
        }
        if sweepActiveInThisBuffer && (sweepStartOffset + sweepLength) <= frameCount {
            hasPendingSweep = false
        }

        // Smooth level metering and non-blocking publish
        let invN = 1.0 / Double(frameCount)
        let rawRmsL = sqrt(sumSqL * invN)
        let rawRmsR = sqrt(sumSqR * invN)
        let rawBass = sqrt(bassSumSq * invN)

        meterRmsL = Self.smoothMeter(current: meterRmsL, target: rawRmsL)
        meterRmsR = Self.smoothMeter(current: meterRmsR, target: rawRmsR)
        meterBass = Self.smoothMeter(current: meterBass, target: rawBass)
        meterPeak = Self.smoothMeter(current: meterPeak, target: bufPeak)

        let levelSnapshot = AudioLevelSnapshot(
            rmsLeft: Float(meterRmsL),
            rmsRight: Float(meterRmsR),
            bassEnergy: Float(meterBass),
            peak: Float(meterPeak)
        )
        if os_unfair_lock_trylock(meterLock) {
            if publishedResetToken == appliedResetToken {
                publishedLevels = levelSnapshot
            }
            os_unfair_lock_unlock(meterLock)
        }

        hasProcessedFirstBuffer = true
    }

    // MARK: - Audio-Thread Internal Helpers

    private func applySnapshotIfNeeded(_ snapshot: PendingState) {
        if snapshot.resetToken != appliedResetToken {
            appliedResetToken = snapshot.resetToken
            resetFilters()
            resetMeterState()
            hasPendingClick = false
            hasPendingChime = false
            hasPendingSweep = false
            hasProcessedFirstBuffer = false
            currentGain = targetGain
            gainStep = 0.0
            rampSamplesRemaining = 0
            if crossoverRampSamplesRemaining > 0 {
                activeCrossoverHz = targetCrossoverHz
                crossoverStepPerSample = 0.0
                crossoverRampSamplesRemaining = 0
                recomputeFilterCoefficients(cutoffHz: activeCrossoverHz, sampleRate: activeSampleRate)
            }
        }

        if snapshot.clickToken != appliedClickToken {
            appliedClickToken = snapshot.clickToken
            hasPendingClick = snapshot.hasScheduledClick
            pendingClickServerTimeNs = snapshot.scheduledClickServerTimeNs
        }

        if snapshot.chimeToken != appliedChimeToken {
            appliedChimeToken = snapshot.chimeToken
            hasPendingChime = snapshot.hasScheduledChime
            pendingChimeServerTimeNs = snapshot.scheduledChimeServerTimeNs
        }

        if snapshot.sweepToken != appliedSweepToken {
            appliedSweepToken = snapshot.sweepToken
            activeSweepSlot = snapshot.sweepSlot
            activeSweepLength = snapshot.sweepLength
            activeSweepSampleRate = snapshot.sweepSampleRate
            activeSweepStartServerTimeNs = snapshot.sweepStartServerTimeNs
            activeSweepGainLinear = Double(snapshot.sweepGainLinear)
            hasPendingSweep = snapshot.hasScheduledSweep
        }

        if snapshot.version != appliedVersion {
            appliedVersion = snapshot.version

            let sampleRateChanged = snapshot.sampleRate != activeSampleRate
            let roleChanged = snapshot.role != activeRole
            let hpfToggledOn = snapshot.hpfEnabled && !activeHpfEnabled
            let bypassExited = !snapshot.calibrationBypassActive && activeCalibrationBypass
            let newCrossoverHz = snapshot.crossoverHz

            activeSampleRate = snapshot.sampleRate
            if sampleRateChanged {
                meterBassAlpha = Self.computeBassMeterAlpha(sampleRate: activeSampleRate)
                meterBassLPState = 0.0
            }
            activeRole = snapshot.role
            activeHpfEnabled = snapshot.hpfEnabled
            activeCalibrationBypass = snapshot.calibrationBypassActive
            activeLocalMuted = snapshot.localMuted
            targetCrossoverHz = newCrossoverHz

            if !hasProcessedFirstBuffer || sampleRateChanged {
                activeCrossoverHz = newCrossoverHz
                crossoverStepPerSample = 0.0
                crossoverRampSamplesRemaining = 0
                recomputeFilterCoefficients(cutoffHz: activeCrossoverHz, sampleRate: activeSampleRate)
            } else if abs(newCrossoverHz - activeCrossoverHz) > 1e-6 {
                let rampSamples = max(1, Int((activeSampleRate * Self.crossoverRampSeconds).rounded()))
                crossoverRampSamplesRemaining = rampSamples
                crossoverStepPerSample = (newCrossoverHz - activeCrossoverHz) / Double(rampSamples)
                crossoverStrideCounter = 1
            } else {
                activeCrossoverHz = newCrossoverHz
                crossoverStepPerSample = 0.0
                crossoverRampSamplesRemaining = 0
            }

            // Reset filters on rate/role/HPF changes or when exiting bypass (at zero gain).
            // When entering bypass mid-playback, filters reset once the 10 ms fade-out hits 0.0
            // to prevent a single-sample DC pop/click.
            if sampleRateChanged || roleChanged || hpfToggledOn || bypassExited || (activeCalibrationBypass && currentGain == 0.0) {
                resetFilters()
            }

            let effectivelyMuted = snapshot.speakerMuted
                || snapshot.masterMuted
                || snapshot.localMuted
                || snapshot.calibrationBypassActive

            let newTargetGain: Double
            if effectivelyMuted {
                newTargetGain = 0.0
            } else {
                let totalDb = snapshot.gainDb + snapshot.masterGainDb
                let linear = pow(10.0, totalDb / 20.0)
                newTargetGain = linear.isFinite ? max(0.0, linear) : 0.0
            }

            targetGain = newTargetGain
            if !hasProcessedFirstBuffer {
                // Snap immediately to initial gain before the first audio callback
                currentGain = newTargetGain
                gainStep = 0.0
                rampSamplesRemaining = 0
            } else if abs(newTargetGain - currentGain) > 1e-9 {
                let rampSamples = max(1, Int((activeSampleRate * Self.gainRampSeconds).rounded()))
                rampSamplesRemaining = rampSamples
                gainStep = (newTargetGain - currentGain) / Double(rampSamples)
            } else {
                currentGain = newTargetGain
                gainStep = 0.0
                rampSamplesRemaining = 0
            }
        }

        // Invalidate any pending sweep pre-generated for a different sample rate
        if hasPendingSweep && abs(activeSweepSampleRate - activeSampleRate) > 1e-3 {
            hasPendingSweep = false
        }
    }

    @inline(__always)
    private func sweepBufferPointer(forSlot slot: Int) -> UnsafeMutablePointer<Float> {
        switch slot {
        case 1: return sweepBuffer1
        case 2: return sweepBuffer2
        default: return sweepBuffer0
        }
    }

    private static func selectFreeSlot(rtSlot: Int, publishedSlot: Int) -> Int {
        for candidate in 0..<3 {
            if candidate != rtSlot && candidate != publishedSlot {
                return candidate
            }
        }
        return 0
    }

    private func recomputeFilterCoefficients(cutoffHz: Double, sampleRate: Double) {
        lpfL.setLowPass(cutoffHz: cutoffHz, sampleRate: sampleRate)
        lpfR.setLowPass(cutoffHz: cutoffHz, sampleRate: sampleRate)
        hpfL.setHighPass(cutoffHz: cutoffHz, sampleRate: sampleRate)
        hpfR.setHighPass(cutoffHz: cutoffHz, sampleRate: sampleRate)
    }

    private func resetFilters() {
        lpfL.reset()
        lpfR.reset()
        hpfL.reset()
        hpfR.reset()
    }

    private func resetMeterState() {
        meterBassLPState = 0.0
        meterRmsL = 0.0
        meterRmsR = 0.0
        meterBass = 0.0
        meterPeak = 0.0
    }

    private static func computeBassMeterAlpha(sampleRate: Double) -> Double {
        let validSR = (sampleRate.isFinite && sampleRate > 0.0) ? sampleRate : AudioConstants.sampleRate
        return 1.0 - exp(-2.0 * Double.pi * meterBassCutoffHz / validSR)
    }

    @inline(__always)
    private static func smoothMeter(current: Double, target: Double) -> Double {
        let clampedTarget = target.isFinite ? min(max(target, 0.0), 1.0) : 0.0
        let coeff = clampedTarget >= current ? meterAttackCoeff : meterReleaseCoeff
        let next = current + coeff * (clampedTarget - current)
        return next < 1e-6 ? 0.0 : min(max(next, 0.0), 1.0)
    }

    /// Soft-knee peak limiter above `0.891` (-1 dBFS) with NaN/Inf safety clamp.
    @inline(__always)
    public static func softLimit(_ x: Double) -> Float {
        guard x.isFinite else { return 0.0 }
        let absX = abs(x)
        let threshold = limiterThreshold
        if absX <= threshold {
            return Float(x)
        }
        let headroom = 1.0 - threshold
        let compressed = threshold + headroom * tanh((absX - threshold) / headroom)
        let signed = x >= 0.0 ? compressed : -compressed
        return Float(min(max(signed, -1.0), 1.0))
    }
}
