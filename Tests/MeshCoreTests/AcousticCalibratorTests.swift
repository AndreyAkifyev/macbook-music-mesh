import Foundation
import Testing
@testable import MeshCore

@Suite("AcousticCalibrator")
struct AcousticCalibratorTests {

    // MARK: - Deterministic Test Signal Helpers

    private struct DeterministicRNG {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed
        }

        mutating func nextUInt64() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func nextUniform() -> Double {
            let v = nextUInt64() >> 11
            return Double(v) * (1.0 / Double(1 << 53))
        }

        mutating func nextGaussian() -> Double {
            let u1 = max(nextUniform(), 1e-12)
            let u2 = nextUniform()
            return sqrt(-2.0 * log(u1)) * cos(2.0 * Double.pi * u2)
        }
    }

    /// Synthesizes a microphone buffer containing an exact continuous-time delayed sweep
    /// (so sub-sample fractional delays like 12.35 ms are modeled with exact phase).
    private func renderSweepIntoMic(
        micLengthSamples: Int,
        sweepStartInMicSamples: Double,
        command: CalibrationSweepCommand,
        sampleRate: Double = AudioConstants.sampleRate,
        amplitude: Double = 0.5
    ) -> [Float] {
        var mic = [Float](repeating: 0.0, count: micLengthSamples)
        addSweepToMic(
            &mic,
            sweepStartInMicSamples: sweepStartInMicSamples,
            command: command,
            sampleRate: sampleRate,
            amplitude: amplitude
        )
        return mic
    }

    private func addSweepToMic(
        _ mic: inout [Float],
        sweepStartInMicSamples: Double,
        command: CalibrationSweepCommand,
        sampleRate: Double = AudioConstants.sampleRate,
        amplitude: Double = 0.5
    ) {
        let count = Int((sampleRate * Double(command.durationMs) / 1000.0).rounded())
        let durationSec = Double(count) / sampleRate
        let k = log(command.endHz / command.startHz)
        let phaseScale = 2.0 * Double.pi * command.startHz * (durationSec / k)
        let fadeSamples = min(Int((0.010 * sampleRate).rounded()), count / 4)

        let firstIdx = max(0, Int(floor(sweepStartInMicSamples)))
        let lastIdx = min(mic.count - 1, Int(ceil(sweepStartInMicSamples + Double(count))))
        guard firstIdx <= lastIdx else { return }

        for idx in firstIdx...lastIdx {
            let localSample = Double(idx) - sweepStartInMicSamples
            if localSample < 0.0 || localSample >= Double(count) {
                continue
            }
            let frac = localSample / Double(count)
            let phase = phaseScale * (exp(k * frac) - 1.0)
            var sample = sin(phase)

            if fadeSamples > 0 {
                if localSample < Double(fadeSamples) {
                    let w = 0.5 * (1.0 - cos(Double.pi * localSample / Double(fadeSamples)))
                    sample *= w
                } else if localSample > Double(count - 1 - fadeSamples) {
                    let distFromEnd = Double(count - 1) - localSample
                    if distFromEnd >= 0.0 && distFromEnd < Double(fadeSamples) {
                        let w = 0.5 * (1.0 - cos(Double.pi * distFromEnd / Double(fadeSamples)))
                        sample *= w
                    }
                }
            }

            mic[idx] += Float(amplitude * sample)
        }
    }

    private func rms(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0.0 }
        var sumSq = 0.0
        for s in samples {
            let d = Double(s)
            sumSq += d * d
        }
        return sqrt(sumSq / Double(samples.count))
    }

    // MARK: - Test 1: Clean Acoustic Delay Recovery

    @Test("Clean recovery of known acoustic delays (0.0, 12.35, 42.7, -8.5 ms) within < 0.15 ms")
    func cleanDelayRecovery() {
        let sr = AudioConstants.sampleRate
        let micStartNs: UInt64 = 10_000_000_000
        // Mic recording starts 100 ms before nominal sweep start
        let preRollMs = 100.0
        let sweepStartNs = micStartNs + UInt64(preRollMs * 1_000_000.0)
        let micLength = Int(sr * 1.0) // 1.0 s capture window

        for expectedDelayMs in [0.0, 12.35, 42.7, -8.5] {
            let cmd = CalibrationSweepCommand(startServerTimeNs: sweepStartNs)
            let exactStartSample = (preRollMs + expectedDelayMs) * sr / 1000.0
            let mic = renderSweepIntoMic(
                micLengthSamples: micLength,
                sweepStartInMicSamples: exactStartSample,
                command: cmd,
                sampleRate: sr,
                amplitude: 0.4
            )

            let measurement = AcousticCalibrator.estimateTrialArrival(
                micSamples: mic,
                micStartServerTimeNs: micStartNs,
                command: cmd,
                sampleRate: sr
            )

            #expect(measurement.isValid)
            #expect(measurement.psrScore > 20.0)
            #expect(abs(measurement.arrivalDelayMs - expectedDelayMs) < 0.15)
        }
    }

    // MARK: - Test 2: Heavy Noise Immunity (-10 dB SNR + 80 Hz AC Hum)

    @Test("Heavy noise immunity: -10 dB SNR broadband white noise + 0.8 amplitude 80 Hz AC hum")
    func heavyNoiseImmunity() {
        let sr = AudioConstants.sampleRate
        let micStartNs: UInt64 = 20_000_000_000
        let preRollMs = 100.0
        let sweepStartNs = micStartNs + UInt64(preRollMs * 1_000_000.0)
        let trueDelayMs = 23.65
        let micLength = Int(sr * 1.0)

        let cmd = CalibrationSweepCommand(startServerTimeNs: sweepStartNs)
        let sweepStartSample = (preRollMs + trueDelayMs) * sr / 1000.0
        let sweepAmplitude = 0.25

        var mic = renderSweepIntoMic(
            micLengthSamples: micLength,
            sweepStartInMicSamples: sweepStartSample,
            command: cmd,
            sampleRate: sr,
            amplitude: sweepAmplitude
        )

        // Compute sweep RMS over its active duration so white noise is genuinely -10 dB SNR
        // (noise RMS = 10^(10/20) * sweepRMS = 3.162 * sweepRMS)
        let sweepSamplesCount = Int((sr * Double(cmd.durationMs) / 1000.0).rounded())
        let startIdx = Int(sweepStartSample.rounded())
        let sweepSlice = Array(mic[startIdx..<(startIdx + sweepSamplesCount)])
        let sweepRms = rms(sweepSlice)
        let noiseStd = sweepRms * pow(10.0, 10.0 / 20.0) // -10 dB SNR!

        var rng = DeterministicRNG(seed: 0xC0FFEE_2026)
        let humStep = 2.0 * Double.pi * 80.0 / sr
        for i in 0..<micLength {
            let whiteNoise = rng.nextGaussian() * noiseStd
            let acHum = 0.8 * sin(humStep * Double(i))
            mic[i] += Float(whiteNoise + acHum)
        }

        let measurement = AcousticCalibrator.estimateTrialArrival(
            micSamples: mic,
            micStartServerTimeNs: micStartNs,
            command: cmd,
            sampleRate: sr
        )

        #expect(measurement.isValid)
        #expect(measurement.psrScore >= 7.5)
        #expect(abs(measurement.arrivalDelayMs - trueDelayMs) < 0.25)
    }

    // MARK: - Test 3: Inverted Acoustic Polarity

    @Test("Inverted acoustic polarity (-1.0x) recovers exact delay within < 0.15 ms")
    func invertedPolarityRecovery() {
        let sr = AudioConstants.sampleRate
        let micStartNs: UInt64 = 30_000_000_000
        let preRollMs = 100.0
        let sweepStartNs = micStartNs + UInt64(preRollMs * 1_000_000.0)
        let trueDelayMs = 17.42
        let micLength = Int(sr * 1.0)

        let cmd = CalibrationSweepCommand(startServerTimeNs: sweepStartNs)
        let sweepStartSample = (preRollMs + trueDelayMs) * sr / 1000.0

        let mic = renderSweepIntoMic(
            micLengthSamples: micLength,
            sweepStartInMicSamples: sweepStartSample,
            command: cmd,
            sampleRate: sr,
            amplitude: -0.45 // Inverted polarity
        )

        let measurement = AcousticCalibrator.estimateTrialArrival(
            micSamples: mic,
            micStartServerTimeNs: micStartNs,
            command: cmd,
            sampleRate: sr
        )

        #expect(measurement.isValid)
        #expect(measurement.psrScore > 20.0)
        #expect(abs(measurement.arrivalDelayMs - trueDelayMs) < 0.15)
    }

    // MARK: - Test 4: Multi-Path Wall Echo Rejection (First-Arrival)

    @Test("Multi-path wall echo rejection locks onto direct wave for both 0.85x and 1.15x echoes at +15 ms")
    func multiPathWallEchoRejection() {
        let sr = AudioConstants.sampleRate
        let micStartNs: UInt64 = 40_000_000_000
        let preRollMs = 100.0
        let sweepStartNs = micStartNs + UInt64(preRollMs * 1_000_000.0)
        let directDelayMs = 19.3
        let echoDelayMs = directDelayMs + 15.0
        let micLength = Int(sr * 1.0)

        for echoGainRatio in [0.85, 1.15] {
            let cmd = CalibrationSweepCommand(startServerTimeNs: sweepStartNs)
            let directStartSample = (preRollMs + directDelayMs) * sr / 1000.0
            let echoStartSample = (preRollMs + echoDelayMs) * sr / 1000.0

            var mic = renderSweepIntoMic(
                micLengthSamples: micLength,
                sweepStartInMicSamples: directStartSample,
                command: cmd,
                sampleRate: sr,
                amplitude: 0.40
            )
            addSweepToMic(
                &mic,
                sweepStartInMicSamples: echoStartSample,
                command: cmd,
                sampleRate: sr,
                amplitude: 0.40 * echoGainRatio
            )

            // Add realistic room noise
            var rng = DeterministicRNG(seed: UInt64(echoGainRatio * 1000.0) ^ 0xA1B2_C3D4)
            for i in 0..<micLength {
                mic[i] += Float(rng.nextGaussian() * 0.02)
            }

            let measurement = AcousticCalibrator.estimateTrialArrival(
                micSamples: mic,
                micStartServerTimeNs: micStartNs,
                command: cmd,
                sampleRate: sr
            )

            #expect(measurement.isValid)
            // Must lock onto direct wave (19.3 ms), NOT the echo (34.3 ms)!
            #expect(abs(measurement.arrivalDelayMs - directDelayMs) < 0.25)
        }
    }

    // MARK: - Test 5: Impulsive Noise / Outlier Rejection Across 3 Trials

    @Test("combineTrials rejects 1 corrupted outlier out of 3 trials and returns consensus delay")
    func combineTrialsRejectsCorruptedOutlier() {
        let peerId = UUID()
        let t1 = SweepTrialMeasurement(
            arrivalDelayMs: 18.35,
            psrScore: 22.0,
            snrDb: 26.8,
            trialRmsDbFS: -24.0,
            isValid: true
        )
        let t2 = SweepTrialMeasurement(
            arrivalDelayMs: 18.45,
            psrScore: 24.0,
            snrDb: 27.6,
            trialRmsDbFS: -23.5,
            isValid: true
        )
        // Corrupted trial locked onto a loud impulsive knock / wrong echo at 55.0 ms
        let t3Corrupted = SweepTrialMeasurement(
            arrivalDelayMs: 55.0,
            psrScore: 15.0,
            snrDb: 23.5,
            trialRmsDbFS: -12.0,
            isValid: true
        )

        let result = AcousticCalibrator.combineTrials(
            peerId: peerId,
            peerName: "MacBook Air Left",
            trials: [t1, t2, t3Corrupted]
        )

        #expect(result.status == .ok)
        #expect(result.acceptedTrials == 2)
        #expect(result.totalTrials == 3)
        #expect(result.measuredArrivalMs != nil)
        if let arrival = result.measuredArrivalMs {
            #expect(abs(arrival - 18.4) < 0.2)
        }
    }

    // MARK: - Test 6: Pure Noise Returns Invalid / .tooNoisy

    @Test("Pure noise with no sweep returns isValid == false and combineTrials returns .tooNoisy")
    func pureNoiseRejected() {
        let sr = AudioConstants.sampleRate
        let micStartNs: UInt64 = 50_000_000_000
        let sweepStartNs = micStartNs + 100_000_000
        let micLength = Int(sr * 1.0)

        var trials: [SweepTrialMeasurement] = []
        for seedOffset in 0..<3 {
            var rng = DeterministicRNG(seed: 0xDEAD_BEEF + UInt64(seedOffset) * 7919)
            var mic = [Float](repeating: 0.0, count: micLength)
            for i in 0..<micLength {
                mic[i] = Float(rng.nextGaussian() * 0.15)
            }
            let cmd = CalibrationSweepCommand(startServerTimeNs: sweepStartNs)
            let measurement = AcousticCalibrator.estimateTrialArrival(
                micSamples: mic,
                micStartServerTimeNs: micStartNs,
                command: cmd,
                sampleRate: sr
            )
            #expect(!measurement.isValid)
            trials.append(measurement)
        }

        let combined = AcousticCalibrator.combineTrials(
            peerId: UUID(),
            peerName: "Noisy Speaker",
            trials: trials
        )
        #expect(combined.status == .tooNoisy)
        #expect(combined.measuredArrivalMs == nil)
        #expect(combined.acceptedTrials == 0)
        #expect(combined.totalTrials == 3)
    }

    // MARK: - Test 7: Ambient Noise Floor Assessment

    @Test("measureNoiseFloor distinguishes quiet, moderate, and noisy rooms with monotonic sweep gain")
    func noiseFloorAssessment() {
        let sr = AudioConstants.sampleRate
        let count = Int(sr * 0.5)

        func makeBandNoise(amplitude: Double, seed: UInt64) -> [Float] {
            var rng = DeterministicRNG(seed: seed)
            var buf = [Float](repeating: 0.0, count: count)
            for i in 0..<count {
                buf[i] = Float(rng.nextGaussian() * amplitude)
            }
            return buf
        }

        // Quiet room (~ -66 dBFS in-band)
        let quiet = AcousticCalibrator.measureNoiseFloor(micSamples: makeBandNoise(amplitude: 0.001, seed: 1), sampleRate: sr)
        // Moderate room (~ -41 dBFS in-band)
        let moderate = AcousticCalibrator.measureNoiseFloor(micSamples: makeBandNoise(amplitude: 0.02, seed: 2), sampleRate: sr)
        // Noisy room (~ -22 dBFS in-band)
        let noisy = AcousticCalibrator.measureNoiseFloor(micSamples: makeBandNoise(amplitude: 0.20, seed: 3), sampleRate: sr)

        #expect(quiet.rmsDbFS < -50.0)
        #expect(quiet.environmentLabel == "Тихо")
        #expect(abs(quiet.recommendedSweepGain - 0.22) < 1e-4)

        #expect(moderate.rmsDbFS >= -48.0 && moderate.rmsDbFS < -34.0)
        #expect(moderate.environmentLabel == "Умеренный шум")
        #expect(moderate.recommendedSweepGain > quiet.recommendedSweepGain)
        #expect(moderate.recommendedSweepGain < noisy.recommendedSweepGain)

        #expect(noisy.rmsDbFS >= -28.0)
        #expect(noisy.environmentLabel == "Шумно")
        #expect(abs(noisy.recommendedSweepGain - 0.70) < 1e-4)

        // All recommended gains stay within 0.20...0.75
        for report in [quiet, moderate, noisy] {
            #expect(report.recommendedSweepGain >= 0.20 && report.recommendedSweepGain <= 0.75)
        }

        // Silence clamps cleanly to -96 dBFS
        let silence = AcousticCalibrator.measureNoiseFloor(micSamples: [Float](repeating: 0.0, count: 1024), sampleRate: sr)
        #expect(silence.rmsDbFS == -96.0)
        #expect(silence.environmentLabel == "Тихо")
    }

    // MARK: - Test 8: Multi-Speaker Delay Alignment Solver

    @Test("computeAlignedDelays assigns 0.0 ms to slowest Mac and exact T_max - T_i to all 4 Macs")
    func multiSpeakerAlignedDelays() {
        let masterPro = UUID()
        let air1 = UUID()
        let air2 = UUID()
        let air3 = UUID()
        let failedAir = UUID()

        let results: [SpeakerCalibrationResult] = [
            SpeakerCalibrationResult(
                peerId: masterPro,
                peerName: "MacBook Pro (Master)",
                measuredArrivalMs: 14.0,
                confidenceSnrDb: 28.0,
                acceptedTrials: 3,
                totalTrials: 3,
                status: .ok
            ),
            SpeakerCalibrationResult(
                peerId: air1,
                peerName: "MacBook Air 1",
                measuredArrivalMs: 26.5,
                confidenceSnrDb: 26.0,
                acceptedTrials: 3,
                totalTrials: 3,
                status: .ok
            ),
            SpeakerCalibrationResult(
                peerId: air2,
                peerName: "MacBook Air 2",
                measuredArrivalMs: 19.2,
                confidenceSnrDb: 27.0,
                acceptedTrials: 3,
                totalTrials: 3,
                status: .ok
            ),
            SpeakerCalibrationResult(
                peerId: air3,
                peerName: "MacBook Air 3",
                measuredArrivalMs: 31.8,
                confidenceSnrDb: 25.0,
                acceptedTrials: 3,
                totalTrials: 3,
                status: .ok
            ),
            SpeakerCalibrationResult(
                peerId: failedAir,
                peerName: "Noisy Air",
                measuredArrivalMs: nil,
                confidenceSnrDb: 0.0,
                acceptedTrials: 0,
                totalTrials: 3,
                status: .tooNoisy
            )
        ]

        let aligned = AcousticCalibrator.computeAlignedDelays(results: results)

        #expect(aligned.count == 4)
        #expect(aligned[failedAir] == nil)
        #expect(abs((aligned[masterPro] ?? -1) - 17.8) < 1e-6)
        #expect(abs((aligned[air1] ?? -1) - 5.3) < 1e-6)
        #expect(abs((aligned[air2] ?? -1) - 12.6) < 1e-6)
        #expect(abs((aligned[air3] ?? -1) - 0.0) < 1e-6)
    }

    // MARK: - Test 9: CrossoverDSP Calibration Bypass, Sweep Timing & Deduplication

    @Test("CrossoverDSP silences music during calibration bypass, plays 400-4000 Hz sweep in .sub mode at exact time, and deduplicates command.id")
    func crossoverDSPCalibrationSweepAndDedup() {
        let sr = AudioConstants.sampleRate
        let dsp = CrossoverDSP(sampleRate: sr)

        // Configure speaker as .sub (140 Hz LPF) with speakerMuted = true AND calibrationBypassActive = true
        dsp.updateConfig(
            SpeakerConfig(role: .sub, hpfEnabled: false, crossoverHz: 140.0, gainDb: -18.0, muted: true),
            masterGainDb: -12.0,
            masterMuted: true,
            localMuted: false,
            calibrationBypassActive: true
        )

        let baseNs: UInt64 = 100_000_000_000
        let sweepOffsetMs = 50.0
        let sweepStartNs = baseNs + UInt64(sweepOffsetMs * 1_000_000.0)
        let cmd = CalibrationSweepCommand(
            id: UUID(),
            startServerTimeNs: sweepStartNs,
            durationMs: 350,
            startHz: 400.0,
            endHz: 4000.0,
            gainLinear: 0.45
        )
        dsp.scheduleCalibrationSweep(cmd)

        // Render 600 ms in 480-frame (10 ms) blocks with loud 60 Hz music input
        let blockFrames = 480
        let blockDurationNs: UInt64 = 10_000_000
        let totalBlocks = 60 // 600 ms
        var capturedL = [Float]()
        capturedL.reserveCapacity(blockFrames * totalBlocks)

        for block in 0..<totalBlocks {
            var left = [Float](repeating: 0.0, count: blockFrames)
            var right = [Float](repeating: 0.0, count: blockFrames)
            // Feed loud 60 Hz music that MUST be silenced by calibrationBypassActive
            for i in 0..<blockFrames {
                let sampleIdx = block * blockFrames + i
                let music = Float(0.7 * sin(2.0 * Double.pi * 60.0 * Double(sampleIdx) / sr))
                left[i] = music
                right[i] = music
            }

            let blockStartNs = baseNs + UInt64(block) * blockDurationNs
            left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    dsp.process(
                        left: lBuf.baseAddress!,
                        right: rBuf.baseAddress!,
                        frameCount: blockFrames,
                        bufferStartServerTimeNs: blockStartNs
                    )
                }
            }
            #expect(left == right)
            capturedL.append(contentsOf: left)
        }

        let sweepStartSample = Int((sweepOffsetMs * sr / 1000.0).rounded()) // 2400
        let sweepLengthSamples = Int((Double(cmd.durationMs) * sr / 1000.0).rounded()) // 16800
        let sweepEndSample = sweepStartSample + sweepLengthSamples // 19200

        // Before and after the sweep, music MUST be strictly 0.0 (zero bleed)
        #expect(capturedL[0..<sweepStartSample].allSatisfy { $0 == 0.0 })
        #expect(capturedL[sweepEndSample..<capturedL.count].allSatisfy { $0 == 0.0 })

        // During the sweep, full 400-4000 Hz sweep plays at ~gainLinear (0.45) even though role is .sub!
        let sweepPeak = capturedL[sweepStartSample..<sweepEndSample].map { abs($0) }.max() ?? 0.0
        #expect(sweepPeak > 0.42 && sweepPeak <= 0.46)

        // End-to-end check: AcousticCalibrator recovers 0.0 ms delay from CrossoverDSP's rendered sweep!
        let trial = AcousticCalibrator.estimateTrialArrival(
            micSamples: capturedL,
            micStartServerTimeNs: baseNs,
            command: cmd,
            sampleRate: sr
        )
        #expect(trial.isValid)
        #expect(abs(trial.arrivalDelayMs - 0.0) < 0.15)

        // Deduplication test: re-scheduling the SAME command.id at a new timestamp MUST be ignored!
        let replayStartNs = baseNs + 1_000_000_000
        let duplicateCmd = CalibrationSweepCommand(
            id: cmd.id,
            startServerTimeNs: replayStartNs,
            durationMs: 350,
            startHz: 400.0,
            endHz: 4000.0,
            gainLinear: 0.45
        )
        dsp.scheduleCalibrationSweep(duplicateCmd)

        var dupL = [Float](repeating: 0.5, count: 4800)
        var dupR = [Float](repeating: 0.5, count: 4800)
        dupL.withUnsafeMutableBufferPointer { lBuf in
            dupR.withUnsafeMutableBufferPointer { rBuf in
                dsp.process(
                    left: lBuf.baseAddress!,
                    right: rBuf.baseAddress!,
                    frameCount: 4800,
                    bufferStartServerTimeNs: replayStartNs
                )
            }
        }
        // Strictly silent: music is bypassed AND duplicate sweep ID did not replay
        #expect(dupL.allSatisfy { $0 == 0.0 })
    }

    // MARK: - Test 10: ConfigUpdateMessage Roundtrip & Legacy Backward Compatibility

    @Test("ConfigUpdateMessage JSON roundtrip with calibration fields, sanitization, and legacy backward compatibility")
    func configUpdateMessageRoundtripAndBackwardCompatibility() throws {
        let sweep = CalibrationSweepCommand(
            id: UUID(),
            startServerTimeNs: 987_654_321_000,
            durationMs: 350,
            startHz: 400.0,
            endHz: 4000.0,
            gainLinear: 0.42
        )
        let fullMessage = ConfigUpdateMessage(
            speakerConfig: SpeakerConfig(role: .left, hpfEnabled: true, crossoverHz: 140.0, gainDb: -2.0, delayOffsetMs: 65.5),
            masterGainDb: -3.0,
            masterMuted: false,
            targetLatencyMs: 350,
            testClickServerTimeNs: nil,
            systemVolume: 0.72,
            systemMuted: false,
            volumeLockEnabled: true,
            calibrationBypassActive: true,
            calibrationSweep: sweep
        )

        let encoded = try WireCodec.encodeConfigUpdate(fullMessage)
        var parser = TCPFrameParser()
        let frames = try parser.append(encoded)
        #expect(frames.count == 1)
        let decoded = try WireCodec.decodeConfigUpdate(frames[0].payload)
        #expect(decoded == fullMessage)
        #expect(decoded.systemVolume == 0.72)
        #expect(decoded.systemMuted == false)
        #expect(decoded.volumeLockEnabled == true)
        #expect(decoded.calibrationBypassActive == true)
        #expect(decoded.calibrationSweep == sweep)

        // Clamping & NaN/Inf sanitization on CalibrationSweepCommand and systemVolume
        let clampedCmd = CalibrationSweepCommand(
            startServerTimeNs: 123,
            durationMs: 9999,
            startHz: .nan,
            endHz: .infinity,
            gainLinear: 5.0
        )
        #expect(clampedCmd.durationMs == 1000)
        #expect(clampedCmd.startHz == 400.0)
        #expect(clampedCmd.endHz == 4000.0)
        #expect(clampedCmd.gainLinear == 0.90)

        let lowClampedCmd = CalibrationSweepCommand(
            startServerTimeNs: 123,
            durationMs: 10,
            startHz: 20.0,
            endHz: 50.0,
            gainLinear: -1.0
        )
        #expect(lowClampedCmd.durationMs == 100)
        #expect(lowClampedCmd.startHz == 100.0)
        #expect(lowClampedCmd.endHz == 500.0)
        #expect(lowClampedCmd.gainLinear == 0.05)

        let nanVolMsg = ConfigUpdateMessage(speakerConfig: SpeakerConfig(), systemVolume: .nan)
        #expect(nanVolMsg.systemVolume == nil)
        let clampedVolMsg = ConfigUpdateMessage(speakerConfig: SpeakerConfig(), systemVolume: 1.5)
        #expect(clampedVolMsg.systemVolume == 1.0)
        let lowVolMsg = ConfigUpdateMessage(speakerConfig: SpeakerConfig(), systemVolume: -0.4)
        #expect(lowVolMsg.systemVolume == 0.0)

        // Legacy JSON (pre-Stage 2) without the 5 new optional fields must decode cleanly with nils
        let legacyJSON = """
        {
          "speakerConfig": {
            "role": "sub",
            "hpfEnabled": false,
            "crossoverHz": 140.0,
            "gainDb": 0.0,
            "delayOffsetMs": 12.5,
            "muted": false
          },
          "masterGainDb": -6.0,
          "masterMuted": false,
          "targetLatencyMs": 350
        }
        """.data(using: .utf8)!

        let legacyDecoded = try JSONDecoder().decode(ConfigUpdateMessage.self, from: legacyJSON)
        #expect(legacyDecoded.speakerConfig.role == .sub)
        #expect(legacyDecoded.speakerConfig.delayOffsetMs == 12.5)
        #expect(legacyDecoded.masterGainDb == -6.0)
        #expect(legacyDecoded.masterMuted == false)
        #expect(legacyDecoded.targetLatencyMs == 350)
        #expect(legacyDecoded.testClickServerTimeNs == nil)
        #expect(legacyDecoded.systemVolume == nil)
        #expect(legacyDecoded.systemMuted == nil)
        #expect(legacyDecoded.volumeLockEnabled == nil)
        #expect(legacyDecoded.calibrationBypassActive == nil)
        #expect(legacyDecoded.calibrationSweep == nil)
    }

    // MARK: - Test 11: Negative Lag & Circular Wrap-Around Recovery

    @Test("estimateTrialArrival recovers exact delays across negative lags and lag == 0 via circular FFT wrap-around")
    func negativeLagAndZeroLagRecovery() {
        let sr = AudioConstants.sampleRate
        let micLength = Int(sr * 1.0)

        // Case A: micStart == sweepStart (expectedOffset == 0), testing lag == 0 and negative arrival (-12.4 ms)
        do {
            let startNs: UInt64 = 60_000_000_000
            let cmd = CalibrationSweepCommand(startServerTimeNs: startNs)

            for expectedDelayMs in [0.0, -12.4] {
                let sweepStartInMic = expectedDelayMs * sr / 1000.0
                let mic = renderSweepIntoMic(
                    micLengthSamples: micLength,
                    sweepStartInMicSamples: sweepStartInMic,
                    command: cmd,
                    sampleRate: sr,
                    amplitude: 0.45
                )
                let measurement = AcousticCalibrator.estimateTrialArrival(
                    micSamples: mic,
                    micStartServerTimeNs: startNs,
                    command: cmd,
                    sampleRate: sr
                )
                #expect(measurement.isValid)
                #expect(measurement.psrScore > 20.0)
                #expect(abs(measurement.arrivalDelayMs - expectedDelayMs) < 0.15)
            }
        }

        // Case B: mic started 20 ms AFTER startServerTimeNs (expectedOffsetSamples == -960),
        // with true arrivalDelayMs == +8.25 ms -> sweep actually started 11.75 ms BEFORE mic[0]!
        do {
            let sweepStartNs: UInt64 = 70_000_000_000
            let micStartNs: UInt64 = sweepStartNs + 20_000_000 // +20 ms later
            let trueDelayMs = 8.25
            let cmd = CalibrationSweepCommand(startServerTimeNs: sweepStartNs)
            let sweepStartInMic = (trueDelayMs - 20.0) * sr / 1000.0 // -11.75 ms in samples

            let mic = renderSweepIntoMic(
                micLengthSamples: micLength,
                sweepStartInMicSamples: sweepStartInMic,
                command: cmd,
                sampleRate: sr,
                amplitude: 0.45
            )
            let measurement = AcousticCalibrator.estimateTrialArrival(
                micSamples: mic,
                micStartServerTimeNs: micStartNs,
                command: cmd,
                sampleRate: sr
            )
            #expect(measurement.isValid)
            #expect(abs(measurement.arrivalDelayMs - trueDelayMs) < 0.15)
        }
    }

    // MARK: - Test 12: Bandpass & Trial Estimator Defensive Edge Cases

    @Test("bandpassFilter350To4500 and estimateTrialArrival handle empty, tiny, non-finite, and out-of-bounds inputs safely")
    func bandpassAndEstimatorEdgeCases() {
        // Empty, 1-sample, 2-sample, short (< padLen), and non-finite/extreme inputs
        #expect(AcousticCalibrator.bandpassFilter350To4500([]).isEmpty)
        #expect(AcousticCalibrator.bandpassFilter350To4500([.nan]) == [0.0])
        #expect(AcousticCalibrator.bandpassFilter350To4500([.infinity]) == [0.0])

        let twoSamples = AcousticCalibrator.bandpassFilter350To4500([0.5, -0.5])
        #expect(twoSamples.count == 2)
        #expect(twoSamples.allSatisfy { $0.isFinite })

        var dirtyShort = [Float](repeating: 0.1, count: 64)
        dirtyShort[0] = .nan
        dirtyShort[10] = .infinity
        dirtyShort[20] = -.infinity
        dirtyShort[30] = .greatestFiniteMagnitude
        dirtyShort[63] = .nan
        let filteredDirty = AcousticCalibrator.bandpassFilter350To4500(dirtyShort)
        #expect(filteredDirty.count == 64)
        #expect(filteredDirty.allSatisfy { $0.isFinite })

        let cmd = CalibrationSweepCommand(startServerTimeNs: 10_000_000_000)

        // Empty mic
        let emptyRes = AcousticCalibrator.estimateTrialArrival(
            micSamples: [],
            micStartServerTimeNs: 10_000_000_000,
            command: cmd
        )
        #expect(!emptyRes.isValid)
        #expect(emptyRes.arrivalDelayMs.isFinite)

        // 1-sample mic
        let oneRes = AcousticCalibrator.estimateTrialArrival(
            micSamples: [1.0],
            micStartServerTimeNs: 10_000_000_000,
            command: cmd
        )
        #expect(!oneRes.isValid)
        #expect(oneRes.arrivalDelayMs.isFinite)

        // Non-positive / non-finite sampleRate falls back safely without crashing
        let badSR = AcousticCalibrator.estimateTrialArrival(
            micSamples: [Float](repeating: 0.0, count: 4096),
            micStartServerTimeNs: 10_000_000_000,
            command: cmd,
            sampleRate: 0.0
        )
        #expect(!badSR.isValid)

        // Non-finite searchWindowMs and completely out-of-bounds searchWindowMs
        let infWindow = AcousticCalibrator.estimateTrialArrival(
            micSamples: [Float](repeating: 0.0, count: 4096),
            micStartServerTimeNs: 10_000_000_000,
            command: cmd,
            searchWindowMs: -Double.infinity...250.0
        )
        #expect(!infWindow.isValid)

        let oobWindow = AcousticCalibrator.estimateTrialArrival(
            micSamples: [Float](repeating: 0.0, count: 4096),
            micStartServerTimeNs: 10_000_000_000,
            command: cmd,
            searchWindowMs: 5000.0...6000.0
        )
        #expect(!oobWindow.isValid)
    }

    // MARK: - Test 13: combineTrials Disagreement & computeAlignedDelays > 100 ms Clamping

    @Test("combineTrials returns .tooNoisy when all 3 valid trials disagree by > maxSpreadMs and guards non-finite PSR")
    func combineTrialsDisagreementAndNonFiniteGuards() {
        let peerId = UUID()
        let makeTrial = { (delay: Double, psr: Double, snr: Double) in
            SweepTrialMeasurement(
                arrivalDelayMs: delay,
                psrScore: psr,
                snrDb: snr,
                trialRmsDbFS: -25.0,
                isValid: true
            )
        }

        // 3 valid trials all disagreeing wildly -> MUST return .tooNoisy (never pick a random single trial!)
        let threeDisagree = AcousticCalibrator.combineTrials(
            peerId: peerId,
            peerName: "Disagreeing Speaker",
            trials: [
                makeTrial(10.0, 20.0, 26.0),
                makeTrial(40.0, 22.0, 26.8),
                makeTrial(85.0, 18.0, 25.1)
            ],
            maxSpreadMs: 1.5
        )
        #expect(threeDisagree.status == .tooNoisy)
        #expect(threeDisagree.measuredArrivalMs == nil)
        #expect(threeDisagree.acceptedTrials == 0)
        #expect(threeDisagree.totalTrials == 3)

        // 2 valid trials disagreeing -> MUST return .tooNoisy
        let twoDisagree = AcousticCalibrator.combineTrials(
            peerId: peerId,
            peerName: "Two Disagree",
            trials: [makeTrial(10.0, 20.0, 26.0), makeTrial(40.0, 22.0, 26.8)],
            maxSpreadMs: 1.5
        )
        #expect(twoDisagree.status == .tooNoisy)
        #expect(twoDisagree.measuredArrivalMs == nil)

        // Non-finite psrScore (.infinity) must be rejected so weighted average never yields NaN
        let infPsr = AcousticCalibrator.combineTrials(
            peerId: peerId,
            peerName: "Inf PSR",
            trials: [
                makeTrial(15.0, .infinity, .nan),
                makeTrial(15.1, 20.0, .nan),
                makeTrial(15.2, 22.0, 26.8)
            ]
        )
        #expect(infPsr.status == .ok)
        #expect(infPsr.acceptedTrials == 2)
        #expect(infPsr.measuredArrivalMs?.isFinite == true)
        #expect(infPsr.confidenceSnrDb.isFinite)

        // computeAlignedDelays clamps offsets > 100 ms while preserving 0.0 ms for the slowest speaker
        let fastId = UUID()
        let midId = UUID()
        let slowId = UUID()
        let aligned = AcousticCalibrator.computeAlignedDelays(results: [
            SpeakerCalibrationResult(peerId: fastId, peerName: "Fast", measuredArrivalMs: 5.0, confidenceSnrDb: 25.0, acceptedTrials: 3, totalTrials: 3, status: .ok),
            SpeakerCalibrationResult(peerId: midId, peerName: "Mid", measuredArrivalMs: 40.0, confidenceSnrDb: 25.0, acceptedTrials: 3, totalTrials: 3, status: .ok),
            SpeakerCalibrationResult(peerId: slowId, peerName: "Slow", measuredArrivalMs: 155.0, confidenceSnrDb: 25.0, acceptedTrials: 3, totalTrials: 3, status: .ok)
        ])
        #expect(aligned[slowId] == 0.0)
        #expect(aligned[midId] == AudioConstants.maxDelayOffsetMs) // 115 ms clamped to 100 ms
        #expect(aligned[fastId] == AudioConstants.maxDelayOffsetMs) // 150 ms clamped to 100 ms
    }

    // MARK: - Test 14: CrossoverDSP Click-Free Bypass, localMuted, 96 kHz & Triple-Buffer Concurrency

    @Test("CrossoverDSP transitions calibrationBypassActive click-free, honors localMuted, handles 96 kHz & rate changes, and survives concurrent sweep scheduling")
    func crossoverDSPBypassSmoothnessLocalMuteAndConcurrency() {
        let sr = AudioConstants.sampleRate
        let dsp = CrossoverDSP(sampleRate: sr)
        let cfg = SpeakerConfig(role: .full, hpfEnabled: false, crossoverHz: 140.0, gainDb: 0.0, muted: false)

        // 1. Start playing steady DC-like 0.7 signal, then enable calibrationBypassActive mid-stream
        dsp.updateConfig(cfg, masterGainDb: 0.0, masterMuted: false, localMuted: false, calibrationBypassActive: false)
        var blockL = [Float](repeating: 0.7, count: 480)
        var blockR = [Float](repeating: 0.7, count: 480)
        blockL.withUnsafeMutableBufferPointer { l in
            blockR.withUnsafeMutableBufferPointer { r in
                dsp.process(left: l.baseAddress!, right: r.baseAddress!, frameCount: 480, bufferStartServerTimeNs: 0)
            }
        }
        let lastBeforeBypass = blockL.last ?? 0.0
        #expect(abs(lastBeforeBypass - 0.7) < 0.01)

        // Enter calibration bypass -> MUST fade out smoothly over 10 ms (no single-sample pop!)
        dsp.updateConfig(cfg, masterGainDb: 0.0, masterMuted: false, localMuted: false, calibrationBypassActive: true)
        var fadeOutL = [Float](repeating: 0.7, count: 960) // 20 ms
        var fadeOutR = [Float](repeating: 0.7, count: 960)
        fadeOutL.withUnsafeMutableBufferPointer { l in
            fadeOutR.withUnsafeMutableBufferPointer { r in
                dsp.process(left: l.baseAddress!, right: r.baseAddress!, frameCount: 960, bufferStartServerTimeNs: 10_000_000)
            }
        }
        var maxStepOnEnter: Float = abs(fadeOutL[0] - lastBeforeBypass)
        for i in 1..<fadeOutL.count {
            maxStepOnEnter = max(maxStepOnEnter, abs(fadeOutL[i] - fadeOutL[i - 1]))
        }
        #expect(maxStepOnEnter < 0.02)
        // After 10 ms (480 samples), output MUST be strictly 0.0 (zero music bleed)
        #expect(fadeOutL[480..<960].allSatisfy { $0 == 0.0 })

        // Exit calibration bypass -> MUST fade in smoothly over 10 ms (no single-sample pop!)
        dsp.updateConfig(cfg, masterGainDb: 0.0, masterMuted: false, localMuted: false, calibrationBypassActive: false)
        var fadeInL = [Float](repeating: 0.7, count: 960)
        var fadeInR = [Float](repeating: 0.7, count: 960)
        fadeInL.withUnsafeMutableBufferPointer { l in
            fadeInR.withUnsafeMutableBufferPointer { r in
                dsp.process(left: l.baseAddress!, right: r.baseAddress!, frameCount: 960, bufferStartServerTimeNs: 30_000_000)
            }
        }
        var maxStepOnExit: Float = abs(fadeInL[0] - 0.0)
        for i in 1..<fadeInL.count {
            maxStepOnExit = max(maxStepOnExit, abs(fadeInL[i] - fadeInL[i - 1]))
        }
        #expect(maxStepOnExit < 0.02)
        #expect(abs((fadeInL.last ?? 0.0) - 0.7) < 0.01)

        // 2. localMuted == true MUST stay strictly silent even when calibrationBypassActive == true
        let mutedDsp = CrossoverDSP(sampleRate: sr)
        mutedDsp.updateConfig(cfg, masterGainDb: 0.0, masterMuted: false, localMuted: true, calibrationBypassActive: true)
        let baseNs: UInt64 = 200_000_000_000
        mutedDsp.scheduleCalibrationSweep(CalibrationSweepCommand(startServerTimeNs: baseNs, durationMs: 200, gainLinear: 0.5))
        var mutedL = [Float](repeating: 0.5, count: 4800)
        var mutedR = [Float](repeating: 0.5, count: 4800)
        mutedL.withUnsafeMutableBufferPointer { l in
            mutedR.withUnsafeMutableBufferPointer { r in
                mutedDsp.process(left: l.baseAddress!, right: r.baseAddress!, frameCount: 4800, bufferStartServerTimeNs: baseNs)
            }
        }
        #expect(mutedL.allSatisfy { $0 == 0.0 })

        // 3. 96 kHz sample rate supports full 1.0 s (96,000 samples) sweep and invalidates stale-rate sweeps
        let sr96: Double = 96_000.0
        let dsp96 = CrossoverDSP(sampleRate: sr)
        dsp96.configure(sampleRate: sr96)
        dsp96.updateConfig(cfg, masterGainDb: 0.0, masterMuted: false, localMuted: false, calibrationBypassActive: true)
        let cmd96 = CalibrationSweepCommand(startServerTimeNs: baseNs + 20_000_000, durationMs: 1000, gainLinear: 0.4)
        dsp96.scheduleCalibrationSweep(cmd96)

        let total96 = Int(sr96 * 1.1) // 1.1 s
        var buf96L = [Float](repeating: 0.0, count: total96)
        var buf96R = [Float](repeating: 0.0, count: total96)
        buf96L.withUnsafeMutableBufferPointer { l in
            buf96R.withUnsafeMutableBufferPointer { r in
                dsp96.process(left: l.baseAddress!, right: r.baseAddress!, frameCount: total96, bufferStartServerTimeNs: baseNs)
            }
        }
        let trial96 = AcousticCalibrator.estimateTrialArrival(
            micSamples: buf96L,
            micStartServerTimeNs: baseNs,
            command: cmd96,
            sampleRate: sr96
        )
        #expect(trial96.isValid)
        #expect(abs(trial96.arrivalDelayMs - 0.0) < 0.15)

        // Changing sampleRate AFTER scheduling a sweep must invalidate that stale-rate sweep
        let staleStartNs = baseNs + 5_000_000_000
        dsp96.scheduleCalibrationSweep(CalibrationSweepCommand(startServerTimeNs: staleStartNs, durationMs: 200, gainLinear: 0.5))
        dsp96.configure(sampleRate: 44_100.0)
        var staleL = [Float](repeating: 0.0, count: 4410)
        var staleR = [Float](repeating: 0.0, count: 4410)
        staleL.withUnsafeMutableBufferPointer { l in
            staleR.withUnsafeMutableBufferPointer { r in
                dsp96.process(left: l.baseAddress!, right: r.baseAddress!, frameCount: 4410, bufferStartServerTimeNs: staleStartNs)
            }
        }
        #expect(staleL.allSatisfy { $0 == 0.0 })

        // 4. Concurrent triple-buffer stress: rapid back-to-back sweep writes while RT process() reads
        let stressDsp = CrossoverDSP(sampleRate: sr)
        stressDsp.updateConfig(cfg, masterGainDb: 0.0, masterMuted: false, localMuted: false, calibrationBypassActive: true)
        let group = DispatchGroup()
        let stressStartNs: UInt64 = 300_000_000_000

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            for k in 0..<40 {
                let cmd = CalibrationSweepCommand(
                    id: UUID(),
                    startServerTimeNs: stressStartNs + UInt64(k) * 5_000_000,
                    durationMs: 150,
                    gainLinear: 0.4
                )
                stressDsp.scheduleCalibrationSweep(cmd)
            }
            group.leave()
        }

        var allFiniteAndBounded = true
        var sL = [Float](repeating: 0.0, count: 480)
        var sR = [Float](repeating: 0.0, count: 480)
        for iter in 0..<200 {
            let tNs = stressStartNs + UInt64(iter) * 2_000_000
            sL.withUnsafeMutableBufferPointer { l in
                sR.withUnsafeMutableBufferPointer { r in
                    stressDsp.process(left: l.baseAddress!, right: r.baseAddress!, frameCount: 480, bufferStartServerTimeNs: tNs)
                }
            }
            for s in sL where !s.isFinite || abs(s) > 1.0001 {
                allFiniteAndBounded = false
            }
        }
        group.wait()
        #expect(allFiniteAndBounded)
    }

    // MARK: - Test 15: JSON Decode Sanitization for CalibrationSweepCommand & ConfigUpdateMessage

    @Test("CalibrationSweepCommand and ConfigUpdateMessage sanitize endHz <= startHz and NaN/Inf/out-of-range values during JSON decode")
    func jsonDecodeSanitizationForCalibrationAndVolume() throws {
        // CalibrationSweepCommand with endHz <= startHz in JSON
        let reversedSweepJSON = """
        {
          "id": "11111111-2222-3333-4444-555555555555",
          "startServerTimeNs": 42000,
          "durationMs": 50,
          "startHz": 1800.0,
          "endHz": 600.0,
          "gainLinear": 2.5
        }
        """.data(using: .utf8)!
        let decodedReversed = try JSONDecoder().decode(CalibrationSweepCommand.self, from: reversedSweepJSON)
        #expect(decodedReversed.durationMs == 100)
        #expect(decodedReversed.startHz == 1800.0)
        #expect(decodedReversed.endHz == 1900.0) // enforced >= startHz + 100 Hz
        #expect(decodedReversed.gainLinear == 0.90)

        // Direct clampEndHz with non-finite minAbove
        #expect(CalibrationSweepCommand.clampEndHz(4000.0, minAbove: .nan) == 4000.0)
        #expect(CalibrationSweepCommand.clampEndHz(.nan, minAbove: .infinity) == 4000.0)

        // Non-conforming NaN/Inf float decoding in both CalibrationSweepCommand and ConfigUpdateMessage
        let nonConformingDecoder = JSONDecoder()
        nonConformingDecoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Inf",
            negativeInfinity: "-Inf",
            nan: "NaN"
        )
        let nanConfigJSON = """
        {
          "speakerConfig": {
            "role": "full",
            "hpfEnabled": false,
            "crossoverHz": 140.0,
            "gainDb": 0.0,
            "delayOffsetMs": 0.0,
            "muted": false
          },
          "masterGainDb": 0.0,
          "masterMuted": false,
          "targetLatencyMs": 350,
          "systemVolume": "NaN",
          "calibrationSweep": {
            "id": "11111111-2222-3333-4444-555555555555",
            "startServerTimeNs": 999,
            "startHz": "NaN",
            "endHz": "-Inf",
            "gainLinear": "Inf"
          }
        }
        """.data(using: .utf8)!
        let decodedNaN = try nonConformingDecoder.decode(ConfigUpdateMessage.self, from: nanConfigJSON)
        #expect(decodedNaN.systemVolume == nil)
        #expect(decodedNaN.calibrationSweep?.startHz == 400.0)
        #expect(decodedNaN.calibrationSweep?.endHz == 4000.0)
        #expect(decodedNaN.calibrationSweep?.gainLinear == 0.35)

        // Out-of-range finite systemVolume (-0.5 and 1.5) in JSON decode
        for (raw, expected) in [(-0.5, Float(0.0)), (1.5, Float(1.0))] {
            let volJSON = """
            {
              "speakerConfig": {
                "role": "full",
                "hpfEnabled": false,
                "crossoverHz": 140.0,
                "gainDb": 0.0,
                "delayOffsetMs": 0.0,
                "muted": false
              },
              "masterGainDb": 0.0,
              "masterMuted": false,
              "targetLatencyMs": 350,
              "systemVolume": \(raw)
            }
            """.data(using: .utf8)!
            let decodedVol = try JSONDecoder().decode(ConfigUpdateMessage.self, from: volJSON)
            #expect(decodedVol.systemVolume == expected)
        }
    }

    // MARK: - Test 16: SweepTrialMeasurement Global-Max & Lookback Diagnostics (v1.1.3)

    @Test("SweepTrialMeasurement populates globalMaxDelayMs, globalMaxPSR, and usedFirstArrivalLookback accurately")
    func sweepTrialGlobalMaxAndLookbackDiagnostics() {
        // 1. Backward-compatible initializer defaults
        let legacyInit = SweepTrialMeasurement(
            arrivalDelayMs: 12.0,
            psrScore: 18.0,
            snrDb: 25.1,
            trialRmsDbFS: -24.0,
            isValid: true
        )
        #expect(legacyInit.globalMaxDelayMs == 0.0)
        #expect(legacyInit.globalMaxPSR == 0.0)
        #expect(legacyInit.usedFirstArrivalLookback == false)

        let sr = AudioConstants.sampleRate
        let micStartNs: UInt64 = 80_000_000_000
        let preRollMs = 100.0
        let sweepStartNs = micStartNs + UInt64(preRollMs * 1_000_000.0)
        let micLength = Int(sr * 1.0)

        // 2. Direct-only sweep -> usedFirstArrivalLookback == false, globalMax matches direct peak
        do {
            let directDelayMs = 21.4
            let cmd = CalibrationSweepCommand(startServerTimeNs: sweepStartNs)
            let directStartSample = (preRollMs + directDelayMs) * sr / 1000.0
            let mic = renderSweepIntoMic(
                micLengthSamples: micLength,
                sweepStartInMicSamples: directStartSample,
                command: cmd,
                sampleRate: sr,
                amplitude: 0.45
            )

            let measurement = AcousticCalibrator.estimateTrialArrival(
                micSamples: mic,
                micStartServerTimeNs: micStartNs,
                command: cmd,
                sampleRate: sr
            )

            #expect(measurement.isValid)
            #expect(measurement.usedFirstArrivalLookback == false)
            #expect(abs(measurement.arrivalDelayMs - directDelayMs) < 0.15)
            #expect(abs(measurement.globalMaxDelayMs - directDelayMs) < 0.15)
            #expect(measurement.globalMaxPSR > 20.0)
            #expect(abs(measurement.globalMaxPSR - measurement.psrScore) < 1e-6)
        }

        // 3. Strong wall echo (1.15x at +15 ms) -> usedFirstArrivalLookback == true,
        //    arrivalDelayMs locks on direct wave while globalMaxDelayMs reports the stronger echo
        do {
            let directDelayMs = 19.3
            let echoDelayMs = directDelayMs + 15.0
            let cmd = CalibrationSweepCommand(startServerTimeNs: sweepStartNs)
            let directStartSample = (preRollMs + directDelayMs) * sr / 1000.0
            let echoStartSample = (preRollMs + echoDelayMs) * sr / 1000.0

            var mic = renderSweepIntoMic(
                micLengthSamples: micLength,
                sweepStartInMicSamples: directStartSample,
                command: cmd,
                sampleRate: sr,
                amplitude: 0.40
            )
            addSweepToMic(
                &mic,
                sweepStartInMicSamples: echoStartSample,
                command: cmd,
                sampleRate: sr,
                amplitude: 0.40 * 1.15
            )
            var rng = DeterministicRNG(seed: 0x113_BEEF)
            for i in 0..<micLength {
                mic[i] += Float(rng.nextGaussian() * 0.02)
            }

            let measurement = AcousticCalibrator.estimateTrialArrival(
                micSamples: mic,
                micStartServerTimeNs: micStartNs,
                command: cmd,
                sampleRate: sr
            )

            #expect(measurement.isValid)
            #expect(measurement.usedFirstArrivalLookback == true)
            #expect(abs(measurement.arrivalDelayMs - directDelayMs) < 0.25)
            #expect(abs(measurement.globalMaxDelayMs - echoDelayMs) < 0.25)
            #expect(measurement.globalMaxPSR > measurement.psrScore)
            #expect(measurement.globalMaxPSR > 7.5)
        }
    }
}
