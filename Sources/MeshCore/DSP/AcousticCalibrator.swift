import Accelerate
import Foundation

// MARK: - NoiseFloorReport

/// Ambient room noise assessment measured before playing calibration sweeps.
public struct NoiseFloorReport: Equatable, Sendable {
    /// Bandpass-filtered (350–4500 Hz) ambient RMS level in dBFS (clamped >= -96 dBFS).
    public let rmsDbFS: Double
    /// Adaptive sweep linear playback gain in `0.20...0.75`.
    public let recommendedSweepGain: Float
    /// Localized Russian description of the room acoustic noise environment.
    public let environmentLabel: String

    public init(
        rmsDbFS: Double,
        recommendedSweepGain: Float,
        environmentLabel: String
    ) {
        self.rmsDbFS = rmsDbFS
        self.recommendedSweepGain = recommendedSweepGain
        self.environmentLabel = environmentLabel
    }
}

// MARK: - SweepTrialMeasurement

/// Result of correlating a single recorded microphone trial against a scheduled log-sweep.
public struct SweepTrialMeasurement: Equatable, Sendable {
    /// Measured acoustic arrival delay relative to `command.startServerTimeNs` in milliseconds.
    public let arrivalDelayMs: Double
    /// Peak-to-Sidelobe Ratio (`|peak| / max(noiseStd, 1e-9)`).
    public let psrScore: Double
    /// Equivalent correlation SNR in dB (`20 * log10(max(psrScore, 1.0))`).
    public let snrDb: Double
    /// Bandpass-filtered trial RMS level in dBFS.
    public let trialRmsDbFS: Double
    /// `true` when `psrScore >= minPSR` and the delay estimate is finite.
    public let isValid: Bool
    /// Arrival delay (ms) of the global maximum GCC-PHAT peak before first-arrival lookback.
    public let globalMaxDelayMs: Double
    /// Peak-to-Sidelobe Ratio of the global maximum GCC-PHAT peak before first-arrival lookback.
    public let globalMaxPSR: Double
    /// `true` if first-arrival lookback selected an earlier peak than the global maximum.
    public let usedFirstArrivalLookback: Bool

    public init(
        arrivalDelayMs: Double,
        psrScore: Double,
        snrDb: Double,
        trialRmsDbFS: Double,
        isValid: Bool,
        globalMaxDelayMs: Double = 0.0,
        globalMaxPSR: Double = 0.0,
        usedFirstArrivalLookback: Bool = false
    ) {
        self.arrivalDelayMs = arrivalDelayMs
        self.psrScore = psrScore
        self.snrDb = snrDb
        self.trialRmsDbFS = trialRmsDbFS
        self.isValid = isValid
        self.globalMaxDelayMs = globalMaxDelayMs
        self.globalMaxPSR = globalMaxPSR
        self.usedFirstArrivalLookback = usedFirstArrivalLookback
    }
}

// MARK: - SpeakerCalibrationStatus

/// Outcome of calibrating an individual speaker node across one or more sweep trials.
public enum SpeakerCalibrationStatus: String, Equatable, Sendable {
    case ok
    case tooNoisy
    case skipped
}

// MARK: - SpeakerCalibrationResult

/// Aggregated acoustic arrival measurement for a single speaker node.
public struct SpeakerCalibrationResult: Equatable, Sendable, Identifiable {
    public var id: UUID { peerId }
    public let peerId: UUID
    public let peerName: String
    public let measuredArrivalMs: Double?
    public let confidenceSnrDb: Double
    public let acceptedTrials: Int
    public let totalTrials: Int
    public let status: SpeakerCalibrationStatus

    public init(
        peerId: UUID,
        peerName: String,
        measuredArrivalMs: Double?,
        confidenceSnrDb: Double,
        acceptedTrials: Int,
        totalTrials: Int,
        status: SpeakerCalibrationStatus
    ) {
        self.peerId = peerId
        self.peerName = peerName
        self.measuredArrivalMs = measuredArrivalMs
        self.confidenceSnrDb = confidenceSnrDb
        self.acceptedTrials = acceptedTrials
        self.totalTrials = totalTrials
        self.status = status
    }
}

// MARK: - AcousticCalibrator

/// Offline DSP toolkit for acoustic speaker time-alignment using band-limited GCC-PHAT
/// logarithmic sine sweeps, zero-phase pre-filtering, first-arrival echo rejection,
/// and robust multi-trial outlier filtering.
public enum AcousticCalibrator {

    // MARK: - Sweep Generation

    /// Generates an exact exponential (logarithmic) sine sweep with 10 ms Hann fade-in/fade-out.
    ///
    /// Instantaneous phase:
    /// `phase(t) = 2 * pi * startHz * (T / k) * (exp(k * t / T) - 1)` where `k = ln(endHz / startHz)`.
    public static func generateLogSweep(
        sampleRate: Double = AudioConstants.sampleRate,
        durationMs: Int = 350,
        startHz: Double = 400.0,
        endHz: Double = 4000.0
    ) -> [Float] {
        let sr = (sampleRate.isFinite && sampleRate > 0.0) ? sampleRate : AudioConstants.sampleRate
        let clampedDurationMs = max(1, durationMs)
        let count = max(1, Int((sr * Double(clampedDurationMs) / 1000.0).rounded()))

        let nyquistLimit = sr * 0.45
        let safeStart = (startHz.isFinite && startHz > 0.0)
            ? min(startHz, nyquistLimit)
            : min(CalibrationSweepCommand.defaultStartHz, nyquistLimit)
        let safeEnd = (endHz.isFinite && endHz > safeStart)
            ? min(endHz, nyquistLimit)
            : min(max(safeStart * 2.0, CalibrationSweepCommand.defaultEndHz), nyquistLimit)

        var output = [Float](repeating: 0.0, count: count)
        let durationSec = Double(count) / sr

        if safeEnd > safeStart {
            let k = log(safeEnd / safeStart)
            let phaseScale = 2.0 * Double.pi * safeStart * (durationSec / k)
            let invCount = 1.0 / Double(count)
            for n in 0..<count {
                let frac = Double(n) * invCount
                let phase = phaseScale * (exp(k * frac) - 1.0)
                output[n] = Float(sin(phase))
            }
        } else {
            let step = 2.0 * Double.pi * safeStart / sr
            for n in 0..<count {
                output[n] = Float(sin(step * Double(n)))
            }
        }

        // Apply 10 ms Hann fade-in and fade-out (capped at count / 4) to avoid click transients.
        let fadeSamples = min(Int((0.010 * sr).rounded()), count / 4)
        if fadeSamples > 0 {
            let invFade = Double.pi / Double(fadeSamples)
            for i in 0..<fadeSamples {
                let window = Float(0.5 * (1.0 - cos(Double(i) * invFade)))
                output[i] *= window
                output[count - 1 - i] *= window
            }
        }

        return output
    }

    // MARK: - Zero-Phase Bandpass Filter

    /// Applies a zero-phase forward-backward (`filtfilt`) 2nd-order Butterworth HPF @ 350 Hz
    /// and LPF @ 4500 Hz (effective 4th-order 24 dB/oct roll-off with zero group-delay distortion).
    public static func bandpassFilter350To4500(
        _ samples: [Float],
        sampleRate: Double = AudioConstants.sampleRate
    ) -> [Float] {
        let count = samples.count
        guard count > 0 else { return [] }
        if count == 1 {
            return [samples[0].isFinite ? samples[0] : 0.0]
        }

        let sr = (sampleRate.isFinite && sampleRate > 0.0) ? sampleRate : AudioConstants.sampleRate
        let hpCutoff = min(350.0, sr * 0.35)
        let lpCutoff = min(4500.0, sr * 0.45)

        // Odd-symmetric reflection padding eliminates edge step transients (e.g. loud 50/80 Hz hum).
        let padLen = min(768, count - 1)
        let totalLen = count + 2 * padLen
        var work = [Double](repeating: 0.0, count: totalLen)

        let first = samples[0].isFinite ? Double(samples[0]) : 0.0
        let last = samples[count - 1].isFinite ? Double(samples[count - 1]) : 0.0

        for i in 0..<padLen {
            let mirror = samples[padLen - i]
            let val = mirror.isFinite ? Double(mirror) : 0.0
            work[i] = 2.0 * first - val
        }
        for i in 0..<count {
            let s = samples[i]
            work[padLen + i] = s.isFinite ? Double(s) : 0.0
        }
        for i in 0..<padLen {
            let mirror = samples[count - 2 - i]
            let val = mirror.isFinite ? Double(mirror) : 0.0
            work[padLen + count + i] = 2.0 * last - val
        }

        // Forward pass
        var fwdHPF = BiquadFilter.butterworthHighPass(cutoffHz: hpCutoff, sampleRate: sr)
        var fwdLPF = BiquadFilter.butterworthLowPass(cutoffHz: lpCutoff, sampleRate: sr)
        for i in 0..<totalLen {
            work[i] = fwdLPF.process(fwdHPF.process(work[i]))
        }

        // Backward pass (cancels phase distortion identically -> zero group delay)
        var bwdHPF = BiquadFilter.butterworthHighPass(cutoffHz: hpCutoff, sampleRate: sr)
        var bwdLPF = BiquadFilter.butterworthLowPass(cutoffHz: lpCutoff, sampleRate: sr)
        for i in stride(from: totalLen - 1, through: 0, by: -1) {
            work[i] = bwdLPF.process(bwdHPF.process(work[i]))
        }

        var output = [Float](repeating: 0.0, count: count)
        for i in 0..<count {
            let fv = Float(work[padLen + i])
            output[i] = fv.isFinite ? fv : 0.0
        }
        return output
    }

    // MARK: - Ambient Noise Floor

    /// Measures ambient room noise in the 350–4500 Hz calibration passband and recommends
    /// an adaptive playback gain for the acoustic sweeps.
    public static func measureNoiseFloor(
        micSamples: [Float],
        sampleRate: Double = AudioConstants.sampleRate
    ) -> NoiseFloorReport {
        let filtered = bandpassFilter350To4500(micSamples, sampleRate: sampleRate)
        let db = computeRmsDbFS(filtered)

        let rawGain: Float
        if db <= -50.0 {
            rawGain = 0.22
        } else if db >= -28.0 {
            rawGain = 0.70
        } else {
            let t = (db - (-50.0)) / (-28.0 - (-50.0))
            rawGain = Float(0.22 + t * (0.70 - 0.22))
        }
        let recommendedGain = min(max(rawGain, 0.20), 0.75)

        let label: String
        if db < -48.0 {
            label = "Тихо"
        } else if db < -34.0 {
            label = "Умеренный шум"
        } else {
            label = "Шумно"
        }

        return NoiseFloorReport(
            rmsDbFS: db,
            recommendedSweepGain: recommendedGain,
            environmentLabel: label
        )
    }

    // MARK: - Band-Limited GCC-PHAT Trial Estimator

    /// Estimates the acoustic arrival delay (in milliseconds) of a scheduled log-sweep from
    /// a recorded microphone buffer using Band-Limited GCC-PHAT, MAD noise floor estimation,
    /// first-arrival echo rejection, and parabolic sub-sample interpolation.
    public static func estimateTrialArrival(
        micSamples: [Float],
        micStartServerTimeNs: UInt64,
        command: CalibrationSweepCommand,
        sampleRate: Double = AudioConstants.sampleRate,
        searchWindowMs: ClosedRange<Double> = -60.0...250.0,
        minPSR: Double = 7.5
    ) -> SweepTrialMeasurement {
        let sr = (sampleRate.isFinite && sampleRate > 0.0) ? sampleRate : AudioConstants.sampleRate
        guard !micSamples.isEmpty else {
            return SweepTrialMeasurement(
                arrivalDelayMs: 0.0,
                psrScore: 0.0,
                snrDb: 0.0,
                trialRmsDbFS: -96.0,
                isValid: false
            )
        }

        let filteredMic = bandpassFilter350To4500(micSamples, sampleRate: sr)
        let trialRmsDbFS = computeRmsDbFS(filteredMic)

        let refSweep = generateLogSweep(
            sampleRate: sr,
            durationMs: command.durationMs,
            startHz: command.startHz,
            endHz: command.endHz
        )

        let minFFTSize = max(2048, filteredMic.count + refSweep.count)
        let (fftSize, log2n) = nextPowerOfTwo(atLeast: minFFTSize)
        let halfN = fftSize / 2

        guard let fftSetup = vDSP_create_fftsetup(vDSP_Length(log2n), FFTRadix(kFFTRadix2)) else {
            return SweepTrialMeasurement(
                arrivalDelayMs: 0.0,
                psrScore: 0.0,
                snrDb: 0.0,
                trialRmsDbFS: trialRmsDbFS,
                isValid: false
            )
        }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        // Pack zero-padded signals into split-complex arrays (even -> real, odd -> imag)
        var xReal = [Float](repeating: 0.0, count: halfN)
        var xImag = [Float](repeating: 0.0, count: halfN)
        packRealToSplitComplex(filteredMic, real: &xReal, imag: &xImag)

        var yReal = [Float](repeating: 0.0, count: halfN)
        var yImag = [Float](repeating: 0.0, count: halfN)
        packRealToSplitComplex(refSweep, real: &yReal, imag: &yImag)

        // Forward real FFTs
        xReal.withUnsafeMutableBufferPointer { xr in
            xImag.withUnsafeMutableBufferPointer { xi in
                var splitX = DSPSplitComplex(realp: xr.baseAddress!, imagp: xi.baseAddress!)
                vDSP_fft_zrip(fftSetup, &splitX, 1, vDSP_Length(log2n), FFTDirection(kFFTDirection_Forward))
            }
        }
        yReal.withUnsafeMutableBufferPointer { yr in
            yImag.withUnsafeMutableBufferPointer { yi in
                var splitY = DSPSplitComplex(realp: yr.baseAddress!, imagp: yi.baseAddress!)
                vDSP_fft_zrip(fftSetup, &splitY, 1, vDSP_Length(log2n), FFTDirection(kFFTDirection_Forward))
            }
        }

        // Cross-spectrum R[k] = X[k] * conj(Y[k]) restricted to the sweep passband
        let passLowHz = min(command.startHz, 350.0) * 0.85
        let passHighHz = max(command.endHz, 4000.0) * 1.15
        let binHz = sr / Double(fftSize)

        let lowBin = max(1, Int(ceil(passLowHz / binHz)))
        let highBin = min(halfN - 1, Int(floor(passHighHz / binHz)))

        var rReal = [Float](repeating: 0.0, count: halfN)
        var rImag = [Float](repeating: 0.0, count: halfN)

        if lowBin <= highBin {
            var mags = [Float](repeating: 0.0, count: highBin - lowBin + 1)
            var magSum: Double = 0.0

            for k in lowBin...highBin {
                let xr = xReal[k]
                let xi = xImag[k]
                let yr = yReal[k]
                let yi = yImag[k]
                let re = xr * yr + xi * yi
                let im = xi * yr - xr * yi
                let mag = hypot(re, im)
                rReal[k] = re
                rImag[k] = im
                mags[k - lowBin] = mag
                magSum += Double(mag)
            }

            let meanMag = Float(magSum / Double(mags.count))
            let reg: Float = 0.02 * meanMag + 1e-9

            for k in lowBin...highBin {
                let inv = 1.0 / (mags[k - lowBin] + reg)
                rReal[k] *= inv
                rImag[k] *= inv
            }
        }

        // Inverse FFT -> circular cross-correlation
        rReal.withUnsafeMutableBufferPointer { rr in
            rImag.withUnsafeMutableBufferPointer { ri in
                var splitR = DSPSplitComplex(realp: rr.baseAddress!, imagp: ri.baseAddress!)
                vDSP_fft_zrip(fftSetup, &splitR, 1, vDSP_Length(log2n), FFTDirection(kFFTDirection_Inverse))
            }
        }

        var corr = [Float](repeating: 0.0, count: fftSize)
        let invScale: Float = 1.0 / Float(2 * fftSize)
        for i in 0..<halfN {
            corr[2 * i] = rReal[i] * invScale
            corr[2 * i + 1] = rImag[i] * invScale
        }

        // Expected nominal lag of sweep start inside micSamples.
        // Because fftSize >= filteredMic.count + refSweep.count, linear cross-correlation lags
        // in [-(refSweep.count - 1), filteredMic.count - 1] have zero circular aliasing:
        // lag >= 0 lives at corr[lag], and lag < 0 lives at corr[fftSize + lag].
        guard searchWindowMs.lowerBound.isFinite, searchWindowMs.upperBound.isFinite else {
            return SweepTrialMeasurement(
                arrivalDelayMs: 0.0,
                psrScore: 0.0,
                snrDb: 0.0,
                trialRmsDbFS: trialRmsDbFS,
                isValid: false
            )
        }

        let deltaNs = MonotonicClock.signedDiff(command.startServerTimeNs, micStartServerTimeNs)
        let expectedOffsetSamples = Double(deltaNs) * sr / 1_000_000_000.0
        let minValidLag = -(refSweep.count - 1)
        let maxValidLag = filteredMic.count - 1

        let rawStartD = floor(expectedOffsetSamples + searchWindowMs.lowerBound * sr / 1000.0)
        let rawEndD = ceil(expectedOffsetSamples + searchWindowMs.upperBound * sr / 1000.0)

        guard rawStartD.isFinite, rawEndD.isFinite,
              rawEndD >= Double(minValidLag),
              rawStartD <= Double(maxValidLag) else {
            return SweepTrialMeasurement(
                arrivalDelayMs: 0.0,
                psrScore: 0.0,
                snrDb: 0.0,
                trialRmsDbFS: trialRmsDbFS,
                isValid: false
            )
        }

        let searchStartLag = Int(max(Double(minValidLag), rawStartD))
        let searchEndLag = Int(min(Double(maxValidLag), rawEndD))
        guard searchStartLag < searchEndLag else {
            return SweepTrialMeasurement(
                arrivalDelayMs: 0.0,
                psrScore: 0.0,
                snrDb: 0.0,
                trialRmsDbFS: trialRmsDbFS,
                isValid: false
            )
        }

        @inline(__always)
        func corrAtLag(_ lag: Int) -> Float {
            let idx = lag >= 0 ? lag : (fftSize + lag)
            return corr[idx]
        }

        // 1. Global maximum magnitude peak inside search window (polarity-agnostic via abs)
        var maxLag = searchStartLag
        var maxVal: Double = 0.0
        for lag in searchStartLag...searchEndLag {
            let v = Double(abs(corrAtLag(lag)))
            if v > maxVal {
                maxVal = v
                maxLag = lag
            }
        }

        guard maxVal > 1e-12 else {
            return SweepTrialMeasurement(
                arrivalDelayMs: 0.0,
                psrScore: 0.0,
                snrDb: 0.0,
                trialRmsDbFS: trialRmsDbFS,
                isValid: false
            )
        }

        // 2. Robust MAD noise floor outside ±3 ms exclusion zone around maxLag
        let exclusionRadius = max(1, Int((0.003 * sr).rounded()))
        var noiseSamples: [Double] = []
        noiseSamples.reserveCapacity(searchEndLag - searchStartLag + 1)
        for lag in searchStartLag...searchEndLag {
            if abs(lag - maxLag) > exclusionRadius {
                noiseSamples.append(Double(corrAtLag(lag)))
            }
        }

        let noiseStd: Double
        if noiseSamples.count >= 8 {
            let med = median(noiseSamples)
            var absDevs = [Double](repeating: 0.0, count: noiseSamples.count)
            for i in 0..<noiseSamples.count {
                absDevs[i] = abs(noiseSamples[i] - med)
            }
            let mad = median(absDevs)
            noiseStd = max(1.4826 * mad, 1e-9)
        } else {
            var sumSq = 0.0
            let count = searchEndLag - searchStartLag + 1
            for lag in searchStartLag...searchEndLag {
                let v = Double(corrAtLag(lag))
                sumSq += v * v
            }
            noiseStd = max(sqrt(sumSq / Double(max(1, count))), 1e-9)
        }

        // 3. First-arrival (direct sound) detection within [maxLag - 30 ms, maxLag]
        let lookbackSamples = Int((0.030 * sr).rounded())
        let scanStartLag = max(searchStartLag, maxLag - lookbackSamples)
        let firstArrivalThreshold = max(0.55 * maxVal, 6.0 * noiseStd)

        var chosenLag = maxLag
        if scanStartLag < maxLag {
            var firstHit: Int?
            for lag in scanStartLag...maxLag {
                let v = Double(abs(corrAtLag(lag)))
                guard v >= firstArrivalThreshold else { continue }
                let leftVal = lag > searchStartLag ? Double(abs(corrAtLag(lag - 1))) : 0.0
                let rightVal = lag < searchEndLag ? Double(abs(corrAtLag(lag + 1))) : 0.0
                if v >= leftVal && v >= rightVal {
                    firstHit = lag
                    break
                }
            }

            if let hit = firstHit {
                // Refine within a tight ±1.5 ms main-lobe cluster so a pre-sidelobe
                // right before the direct wave snaps onto the true direct peak without
                // ever jumping to a later wall echo.
                let clusterEndLag = min(maxLag, hit + Int((0.0015 * sr).rounded()))
                var bestLag = hit
                var bestVal = Double(abs(corrAtLag(hit)))
                if hit < clusterEndLag {
                    for lag in (hit + 1)...clusterEndLag {
                        let v = Double(abs(corrAtLag(lag)))
                        if v > bestVal {
                            bestVal = v
                            bestLag = lag
                        }
                    }
                }
                chosenLag = bestLag
            }
        }

        // 4. Parabolic sub-sample interpolation around chosenLag (only on concave local maxima)
        var delta = 0.0
        if chosenLag > minValidLag && chosenLag < maxValidLag {
            let y0 = Double(abs(corrAtLag(chosenLag - 1)))
            let y1 = Double(abs(corrAtLag(chosenLag)))
            let y2 = Double(abs(corrAtLag(chosenLag + 1)))
            let denom = y0 - 2.0 * y1 + y2
            if denom < -1e-12 && y1 >= y0 && y1 >= y2 {
                let rawDelta = 0.5 * (y0 - y2) / denom
                if rawDelta.isFinite {
                    delta = min(max(rawDelta, -0.5), 0.5)
                }
            }
        }

        let fractionalLag = Double(chosenLag) + delta
        let arrivalDelayMs = (fractionalLag - expectedOffsetSamples) * 1000.0 / sr
        let chosenPeak = Double(abs(corrAtLag(chosenLag)))
        let psrScore = chosenPeak / noiseStd
        let snrDb = 20.0 * log10(max(psrScore, 1.0))
        let safeMinPSR = minPSR.isFinite ? minPSR : 7.5
        let isValid = psrScore.isFinite && psrScore >= safeMinPSR && arrivalDelayMs.isFinite

        let globalMaxDelayMs = (Double(maxLag) - expectedOffsetSamples) * 1000.0 / sr
        let globalMaxPSR = maxVal / noiseStd
        let usedFirstArrivalLookback = (chosenLag != maxLag)

        return SweepTrialMeasurement(
            arrivalDelayMs: arrivalDelayMs.isFinite ? arrivalDelayMs : 0.0,
            psrScore: psrScore.isFinite ? psrScore : 0.0,
            snrDb: snrDb.isFinite ? snrDb : 0.0,
            trialRmsDbFS: trialRmsDbFS,
            isValid: isValid,
            globalMaxDelayMs: globalMaxDelayMs.isFinite ? globalMaxDelayMs : 0.0,
            globalMaxPSR: globalMaxPSR.isFinite ? globalMaxPSR : 0.0,
            usedFirstArrivalLookback: usedFirstArrivalLookback
        )
    }

    // MARK: - Multi-Trial Robust Combination

    /// Combines multiple sweep trials for a speaker, discarding low-PSR or outlier trials
    /// and returning a PSR-weighted consensus arrival time.
    public static func combineTrials(
        peerId: UUID,
        peerName: String,
        trials: [SweepTrialMeasurement],
        maxSpreadMs: Double = 1.5,
        minPSR: Double = 7.5
    ) -> SpeakerCalibrationResult {
        let totalTrials = trials.count
        let safeMaxSpread = (maxSpreadMs.isFinite && maxSpreadMs >= 0.0) ? maxSpreadMs : 1.5
        let safeMinPSR = minPSR.isFinite ? minPSR : 7.5
        let valid = trials.filter {
            $0.isValid && $0.psrScore.isFinite && $0.psrScore >= safeMinPSR && $0.arrivalDelayMs.isFinite
        }

        guard !valid.isEmpty else {
            return SpeakerCalibrationResult(
                peerId: peerId,
                peerName: peerName,
                measuredArrivalMs: nil,
                confidenceSnrDb: 0.0,
                acceptedTrials: 0,
                totalTrials: totalTrials,
                status: .tooNoisy
            )
        }

        if valid.count == 1 {
            let single = valid[0]
            let snr = single.snrDb.isFinite ? single.snrDb : 20.0 * log10(max(single.psrScore, 1.0))
            return SpeakerCalibrationResult(
                peerId: peerId,
                peerName: peerName,
                measuredArrivalMs: single.arrivalDelayMs,
                confidenceSnrDb: snr,
                acceptedTrials: 1,
                totalTrials: totalTrials,
                status: .ok
            )
        }

        // Find consensus center robust to corrupted outliers.
        // First check if a close pair (spread <= maxSpreadMs) forms a consistent cluster.
        var bestCluster: [SweepTrialMeasurement] = []
        var bestWeightSum: Double = -1.0
        var bestSpread: Double = Double.infinity

        if valid.count == 3 {
            // For 3 trials, inspect all pairs so 1 corrupted outlier out of 3 is cleanly rejected.
            let pairs = [(0, 1), (0, 2), (1, 2)]
            var closestPair: (Int, Int)?
            var minDiff = Double.infinity
            for (i, j) in pairs {
                let diff = abs(valid[i].arrivalDelayMs - valid[j].arrivalDelayMs)
                if diff <= safeMaxSpread && diff < minDiff {
                    minDiff = diff
                    closestPair = (i, j)
                }
            }
            if let (i, j) = closestPair {
                let center = 0.5 * (valid[i].arrivalDelayMs + valid[j].arrivalDelayMs)
                let inliers = valid.filter { abs($0.arrivalDelayMs - center) <= safeMaxSpread }
                bestCluster = inliers
            }
        } else {
            // General N >= 2: pick the largest cluster within maxSpreadMs of any candidate center
            // (with ties broken by higher total PSR, then smaller spread).
            for anchor in valid {
                let cluster = valid.filter { abs($0.arrivalDelayMs - anchor.arrivalDelayMs) <= safeMaxSpread }
                guard cluster.count >= 2 else { continue }
                let weightSum = cluster.reduce(0.0) { $0 + $1.psrScore }
                let delays = cluster.map(\.arrivalDelayMs)
                let spread = (delays.max() ?? 0.0) - (delays.min() ?? 0.0)

                if cluster.count > bestCluster.count
                    || (cluster.count == bestCluster.count && weightSum > bestWeightSum)
                    || (cluster.count == bestCluster.count && weightSum == bestWeightSum && spread < bestSpread) {
                    bestCluster = cluster
                    bestWeightSum = weightSum
                    bestSpread = spread
                }
            }
        }

        guard bestCluster.count >= 2 else {
            return SpeakerCalibrationResult(
                peerId: peerId,
                peerName: peerName,
                measuredArrivalMs: nil,
                confidenceSnrDb: 0.0,
                acceptedTrials: 0,
                totalTrials: totalTrials,
                status: .tooNoisy
            )
        }

        // Re-center around the cluster median and keep all valid trials within maxSpreadMs
        let center = median(bestCluster.map(\.arrivalDelayMs))
        let accepted = valid.filter { abs($0.arrivalDelayMs - center) <= safeMaxSpread }
        let finalAccepted = accepted.isEmpty ? bestCluster : accepted

        var weightedSum = 0.0
        var weightTotal = 0.0
        var snrSum = 0.0
        for trial in finalAccepted {
            let w = max(trial.psrScore, 1e-6)
            weightedSum += trial.arrivalDelayMs * w
            weightTotal += w
            let snr = trial.snrDb.isFinite ? trial.snrDb : 20.0 * log10(max(trial.psrScore, 1.0))
            snrSum += snr
        }

        let finalArrivalMs = weightedSum / max(weightTotal, 1e-9)
        let avgSnrDb = snrSum / Double(finalAccepted.count)

        return SpeakerCalibrationResult(
            peerId: peerId,
            peerName: peerName,
            measuredArrivalMs: finalArrivalMs,
            confidenceSnrDb: avgSnrDb,
            acceptedTrials: finalAccepted.count,
            totalTrials: totalTrials,
            status: .ok
        )
    }

    // MARK: - Delay Alignment Solver

    /// Computes per-speaker playback delay offsets (`delayOffsetMs`) so all calibrated speakers
    /// arrive acoustically in unison at the listening position.
    ///
    /// The slowest speaker receives `0.0 ms`, and every faster speaker receives a positive delay
    /// `maxArrival - arrival`, clamped to `AudioConstants.minDelayOffsetMs...AudioConstants.maxDelayOffsetMs`.
    public static func computeAlignedDelays(results: [SpeakerCalibrationResult]) -> [UUID: Double] {
        let okResults = results.compactMap { result -> (UUID, Double)? in
            guard result.status == .ok,
                  let arrival = result.measuredArrivalMs,
                  arrival.isFinite else {
                return nil
            }
            return (result.peerId, arrival)
        }

        guard let maxArrival = okResults.map(\.1).max() else {
            return [:]
        }

        var delays: [UUID: Double] = [:]
        delays.reserveCapacity(okResults.count)
        for (peerId, arrival) in okResults {
            let offset = maxArrival - arrival
            delays[peerId] = SpeakerConfig.clampDelay(offset)
        }
        return delays
    }

    // MARK: - Private DSP Helpers

    private static func nextPowerOfTwo(atLeast n: Int) -> (size: Int, log2n: Int) {
        var size = 1
        var log2n = 0
        while size < n {
            size <<= 1
            log2n += 1
        }
        return (size, log2n)
    }

    private static func packRealToSplitComplex(
        _ input: [Float],
        real: inout [Float],
        imag: inout [Float]
    ) {
        let maxPairs = min(real.count, imag.count)
        let limit = min(input.count, maxPairs * 2)
        var i = 0
        var pairIdx = 0
        while i + 1 < limit {
            real[pairIdx] = input[i]
            imag[pairIdx] = input[i + 1]
            i += 2
            pairIdx += 1
        }
        if i < limit && pairIdx < maxPairs {
            real[pairIdx] = input[i]
        }
    }

    private static func computeRmsDbFS(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return -96.0 }
        var sumSq = 0.0
        for s in samples {
            if s.isFinite {
                let d = Double(s)
                sumSq += d * d
            }
        }
        let rms = sqrt(sumSq / Double(samples.count))
        guard rms > 1e-12 else { return -96.0 }
        return max(-96.0, 20.0 * log10(rms))
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0.0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 {
            return sorted[mid]
        } else {
            return 0.5 * (sorted[mid - 1] + sorted[mid])
        }
    }
}
