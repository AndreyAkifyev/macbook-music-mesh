import Foundation
import Testing
@testable import MeshCore

@Suite("CrossoverDSP")
struct CrossoverDSPTests {

    private func generateSine(
        frequencyHz: Double,
        sampleRate: Double,
        frameCount: Int,
        amplitude: Float = 0.5
    ) -> [Float] {
        var buffer = [Float](repeating: 0.0, count: frameCount)
        let phaseStep = 2.0 * Double.pi * frequencyHz / sampleRate
        for i in 0..<frameCount {
            buffer[i] = amplitude * Float(sin(phaseStep * Double(i)))
        }
        return buffer
    }

    private func rms(_ samples: ArraySlice<Float>) -> Double {
        guard !samples.isEmpty else { return 0.0 }
        var sumSq = 0.0
        for s in samples {
            let d = Double(s)
            sumSq += d * d
        }
        return sqrt(sumSq / Double(samples.count))
    }

    private func gainDb(outputRms: Double, inputRms: Double) -> Double {
        guard outputRms > 1e-12, inputRms > 1e-12 else { return -240.0 }
        return 20.0 * log10(outputRms / inputRms)
    }

    private func measureFrequencyResponseDb(
        role: SpeakerRole,
        hpfEnabled: Bool,
        crossoverHz: Double = 140.0,
        frequencyHz: Double,
        sampleRate: Double = 48_000.0
    ) -> Double {
        let dsp = CrossoverDSP(sampleRate: sampleRate)
        dsp.updateConfig(
            SpeakerConfig(role: role, hpfEnabled: hpfEnabled, crossoverHz: crossoverHz),
            masterGainDb: 0.0,
            masterMuted: false,
            localMuted: false
        )

        let totalFrames = Int(sampleRate * 0.6) // 600 ms
        let settleFrames = Int(sampleRate * 0.3) // ignore first 300 ms transient
        var left = generateSine(frequencyHz: frequencyHz, sampleRate: sampleRate, frameCount: totalFrames)
        var right = left
        let inputRms = rms(left[settleFrames..<totalFrames])

        // Process in realistic 480-frame chunks
        let blockSize = 480
        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                var offset = 0
                while offset < totalFrames {
                    let n = min(blockSize, totalFrames - offset)
                    dsp.process(
                        left: lBuf.baseAddress!.advanced(by: offset),
                        right: rBuf.baseAddress!.advanced(by: offset),
                        frameCount: n,
                        bufferStartServerTimeNs: 0
                    )
                    offset += n
                }
            }
        }

        let outputRms = rms(left[settleFrames..<totalFrames])
        return gainDb(outputRms: outputRms, inputRms: inputRms)
    }

    @Test("LR4 .sub LPF and .full HPF frequency responses at 50 Hz, 140 Hz, 1000 Hz")
    func subAndFullHpfFrequencyResponse() {
        // .sub (140 Hz LR4 LPF)
        let sub50 = measureFrequencyResponseDb(role: .sub, hpfEnabled: false, frequencyHz: 50.0)
        let sub140 = measureFrequencyResponseDb(role: .sub, hpfEnabled: false, frequencyHz: 140.0)
        let sub1000 = measureFrequencyResponseDb(role: .sub, hpfEnabled: false, frequencyHz: 1000.0)

        #expect(abs(sub50 - 0.0) < 0.5)       // passes 50 Hz (~0 dB)
        #expect(abs(sub140 - (-6.02)) < 0.5)  // -6 dB at crossover frequency
        #expect(sub1000 < -40.0)              // strongly attenuates 1000 Hz (24 dB/oct)

        // .full with hpfEnabled = true (140 Hz LR4 HPF)
        let hpf50 = measureFrequencyResponseDb(role: .full, hpfEnabled: true, frequencyHz: 50.0)
        let hpf140 = measureFrequencyResponseDb(role: .full, hpfEnabled: true, frequencyHz: 140.0)
        let hpf1000 = measureFrequencyResponseDb(role: .full, hpfEnabled: true, frequencyHz: 1000.0)

        #expect(hpf50 < -20.0)                // strongly attenuates 50 Hz
        #expect(abs(hpf140 - (-6.02)) < 0.5)  // -6 dB at crossover frequency
        #expect(abs(hpf1000 - 0.0) < 0.5)     // passes 1000 Hz (~0 dB)
    }

    @Test("LR4 phase-coherent sum LPF(x) + HPF(x) is flat 0 dB across 50 Hz, 140 Hz, 1000 Hz")
    func lr4PhaseCoherentFlatSum() {
        let sampleRate = 48_000.0
        let totalFrames = Int(sampleRate * 0.6)
        let settleFrames = Int(sampleRate * 0.3)

        for freq in [50.0, 140.0, 1000.0] {
            let subDsp = CrossoverDSP(sampleRate: sampleRate)
            subDsp.updateConfig(
                SpeakerConfig(role: .sub, hpfEnabled: false, crossoverHz: 140.0),
                masterGainDb: 0.0,
                masterMuted: false,
                localMuted: false
            )

            let hpfDsp = CrossoverDSP(sampleRate: sampleRate)
            hpfDsp.updateConfig(
                SpeakerConfig(role: .full, hpfEnabled: true, crossoverHz: 140.0),
                masterGainDb: 0.0,
                masterMuted: false,
                localMuted: false
            )

            let source = generateSine(frequencyHz: freq, sampleRate: sampleRate, frameCount: totalFrames)
            var subL = source
            var subR = source
            var hpfL = source
            var hpfR = source

            subL.withUnsafeMutableBufferPointer { lBuf in
                subR.withUnsafeMutableBufferPointer { rBuf in
                    subDsp.process(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: totalFrames)
                }
            }
            hpfL.withUnsafeMutableBufferPointer { lBuf in
                hpfR.withUnsafeMutableBufferPointer { rBuf in
                    hpfDsp.process(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: totalFrames)
                }
            }

            var summed = [Float](repeating: 0.0, count: totalFrames)
            for i in 0..<totalFrames {
                summed[i] = subL[i] + hpfL[i]
            }

            let inRms = rms(source[settleFrames..<totalFrames])
            let sumRms = rms(summed[settleFrames..<totalFrames])
            let sumDb = gainDb(outputRms: sumRms, inputRms: inRms)

            // Proof of zero crossover dip and exact LR4 phase coherence!
            #expect(abs(sumDb) < 0.5)
        }
    }

    @Test(".leftWithMonoBass passes 50 Hz R bass, blocks 1000 Hz R, and passes 1000 Hz L")
    func leftWithMonoBassRouting() {
        let sampleRate = 48_000.0
        let totalFrames = Int(sampleRate * 0.6)
        let settleFrames = Int(sampleRate * 0.3)

        func runLeftWithMonoBass(leftIn: [Float], rightIn: [Float]) -> (outL: [Float], outR: [Float]) {
            let dsp = CrossoverDSP(sampleRate: sampleRate)
            dsp.updateConfig(
                SpeakerConfig(role: .leftWithMonoBass, hpfEnabled: false, crossoverHz: 140.0),
                masterGainDb: 0.0,
                masterMuted: false,
                localMuted: false
            )
            var l = leftIn
            var r = rightIn
            l.withUnsafeMutableBufferPointer { lBuf in
                r.withUnsafeMutableBufferPointer { rBuf in
                    dsp.process(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: totalFrames)
                }
            }
            return (l, r)
        }

        let silence = [Float](repeating: 0.0, count: totalFrames)

        // 1. 50 Hz on Right channel ONLY -> mono sum (0.5 * R) passes through LPF (~ -6 dB)
        let sine50 = generateSine(frequencyHz: 50.0, sampleRate: sampleRate, frameCount: totalFrames)
        let bassFromR = runLeftWithMonoBass(leftIn: silence, rightIn: sine50)
        let bassGainDb = gainDb(
            outputRms: rms(bassFromR.outL[settleFrames..<totalFrames]),
            inputRms: rms(sine50[settleFrames..<totalFrames])
        )
        #expect(abs(bassGainDb - (-6.02)) < 0.5)
        #expect(bassFromR.outL == bassFromR.outR)

        // 2. 1000 Hz on Right channel ONLY -> blocked by LPF (< -40 dB)
        let sine1000 = generateSine(frequencyHz: 1000.0, sampleRate: sampleRate, frameCount: totalFrames)
        let highFromR = runLeftWithMonoBass(leftIn: silence, rightIn: sine1000)
        let highRGainDb = gainDb(
            outputRms: rms(highFromR.outL[settleFrames..<totalFrames]),
            inputRms: rms(sine1000[settleFrames..<totalFrames])
        )
        #expect(highRGainDb < -40.0)

        // 3. 1000 Hz on Left channel ONLY -> passes cleanly through HPF (~ 0 dB)
        let highFromL = runLeftWithMonoBass(leftIn: sine1000, rightIn: silence)
        let highLGainDb = gainDb(
            outputRms: rms(highFromL.outL[settleFrames..<totalFrames]),
            inputRms: rms(sine1000[settleFrames..<totalFrames])
        )
        #expect(abs(highLGainDb - 0.0) < 0.5)
        #expect(highFromL.outL == highFromL.outR)
    }

    @Test(".subCenter passes mono bass at 0 dB, sums constructively at 140 Hz, and mono mids/highs at -6 dB")
    func subCenterRouting() {
        let subCenter50 = measureFrequencyResponseDb(role: .subCenter, hpfEnabled: false, frequencyHz: 50.0)
        let subCenter140 = measureFrequencyResponseDb(role: .subCenter, hpfEnabled: false, frequencyHz: 140.0)
        let subCenter1000 = measureFrequencyResponseDb(role: .subCenter, hpfEnabled: false, frequencyHz: 1000.0)
        #expect(abs(subCenter50 - 0.0) < 0.5)
        // In-phase LR4 sum at crossover: 0.5 (LPF) + 0.25 (HPF * 0.5) = 0.75 = -2.50 dB (zero dip!)
        #expect(abs(subCenter140 - (-2.50)) < 0.5)
        #expect(abs(subCenter1000 - (-6.02)) < 0.5)
    }

    @Test("Soft-knee limiter caps loud peaks <= 1.0 and sanitizes NaN/Inf")
    func softLimiterAndNanSafety() {
        let dsp = CrossoverDSP(sampleRate: 48_000.0)
        dsp.updateConfig(
            SpeakerConfig(role: .full, hpfEnabled: false, gainDb: 6.0),
            masterGainDb: 6.0, // +12 dB total (~4x gain)
            masterMuted: false,
            localMuted: false
        )

        var left: [Float] = [0.95, -0.95, 2.5, -10.0, .nan, .infinity, -.infinity, 0.25]
        var right: [Float] = [0.95, -0.95, 2.5, -10.0, .nan, .infinity, -.infinity, -0.25]
        let n = left.count

        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                dsp.process(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: n)
            }
        }

        for i in 0..<n {
            #expect(left[i].isFinite)
            #expect(right[i].isFinite)
            #expect(abs(left[i]) <= 1.0)
            #expect(abs(right[i]) <= 1.0)
        }
        // Extreme positive/negative peaks smoothly limited above threshold 0.891 but <= 1.0
        #expect(left[2] > 0.891 && left[2] <= 1.0)
        #expect(left[3] < -0.891 && left[3] >= -1.0)
        // NaN / Inf inputs become 0.0
        #expect(left[4] == 0.0)
        #expect(left[5] == 0.0)
        #expect(left[6] == 0.0)
        // Subsequent valid sample is clean (filter/DSP not poisoned)
        #expect(left[7] > 0.891 && left[7] <= 1.0)
    }

    @Test("Mute toggling ramps smoothly over ~10 ms without abrupt step click")
    func smoothMuteRamping() {
        let sampleRate = 48_000.0
        let dsp = CrossoverDSP(sampleRate: sampleRate)
        dsp.updateConfig(
            SpeakerConfig(role: .full, hpfEnabled: false),
            masterGainDb: 0.0,
            masterMuted: false,
            localMuted: false
        )

        // Warm up first buffer at constant DC 0.5
        var warmL = [Float](repeating: 0.5, count: 480)
        var warmR = [Float](repeating: 0.5, count: 480)
        warmL.withUnsafeMutableBufferPointer { lBuf in
            warmR.withUnsafeMutableBufferPointer { rBuf in
                dsp.process(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: 480)
            }
        }
        #expect(abs(warmL[479] - 0.5) < 1e-4)

        // Toggle local mute and process 20 ms (960 frames)
        dsp.updateConfig(
            SpeakerConfig(role: .full, hpfEnabled: false),
            masterGainDb: 0.0,
            masterMuted: false,
            localMuted: true
        )

        var muteL = [Float](repeating: 0.5, count: 960)
        var muteR = [Float](repeating: 0.5, count: 960)
        muteL.withUnsafeMutableBufferPointer { lBuf in
            muteR.withUnsafeMutableBufferPointer { rBuf in
                dsp.process(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: 960)
            }
        }

        // First sample should still be near 0.5 (smooth ramp, not instant drop to 0)
        #expect(muteL[0] > 0.45)
        // Midpoint (~5 ms = sample 240) should be near 0.25
        #expect(abs(muteL[240] - 0.25) < 0.02)
        // After 10 ms (sample >= 480) should be strictly 0.0
        #expect(muteL[480] == 0.0)
        #expect(muteL[959] == 0.0)
    }

    @Test("Calibration click fires at exact sample offset and stays silent outside window")
    func calibrationClickTiming() {
        let sampleRate = 48_000.0
        let dsp = CrossoverDSP(sampleRate: sampleRate)
        // Even in .sub mode, calibration click must remain audible!
        dsp.updateConfig(
            SpeakerConfig(role: .sub, hpfEnabled: false, crossoverHz: 140.0),
            masterGainDb: 0.0,
            masterMuted: false,
            localMuted: false
        )

        let baseTimeNs: UInt64 = 10_000_000_000
        // Schedule click at +25 ms (25,000,000 ns) -> 10 ms duration => ends at +35 ms
        // Buffer 0: [0, 20 ms) -> silent
        // Buffer 1: [20, 40 ms) -> click starts at sample 240 (5 ms into buffer 1) and runs 480 samples (to sample 720)
        // Buffer 2: [40, 60 ms) -> silent
        let clickTimeNs = baseTimeNs + 25_000_000
        dsp.scheduleTestClick(atServerTimeNs: clickTimeNs)

        let blockFrames = 960 // 20 ms at 48 kHz
        let blockDurationNs: UInt64 = 20_000_000

        // Buffer 0: before click
        var b0L = [Float](repeating: 0.0, count: blockFrames)
        var b0R = [Float](repeating: 0.0, count: blockFrames)
        b0L.withUnsafeMutableBufferPointer { lBuf in
            b0R.withUnsafeMutableBufferPointer { rBuf in
                dsp.process(
                    left: lBuf.baseAddress!,
                    right: rBuf.baseAddress!,
                    frameCount: blockFrames,
                    bufferStartServerTimeNs: baseTimeNs
                )
            }
        }
        #expect(b0L.allSatisfy { $0 == 0.0 })

        // Buffer 1: covers [20 ms, 40 ms) -> click at indices [240, 720)
        var b1L = [Float](repeating: 0.0, count: blockFrames)
        var b1R = [Float](repeating: 0.0, count: blockFrames)
        b1L.withUnsafeMutableBufferPointer { lBuf in
            b1R.withUnsafeMutableBufferPointer { rBuf in
                dsp.process(
                    left: lBuf.baseAddress!,
                    right: rBuf.baseAddress!,
                    frameCount: blockFrames,
                    bufferStartServerTimeNs: baseTimeNs + blockDurationNs
                )
            }
        }

        // Silent strictly before sample 240 and strictly after sample 719
        #expect(b1L[0..<240].allSatisfy { $0 == 0.0 })
        #expect(b1L[720..<blockFrames].allSatisfy { $0 == 0.0 })
        // Active inside [240, 720) with peak near amplitude 0.6
        let clickPeak = b1L[240..<720].map { abs($0) }.max() ?? 0.0
        #expect(clickPeak > 0.55 && clickPeak <= 0.61)
        // First non-zero sample right after k=0 (where Hann window == 0) is at index 241
        #expect(b1L[240] == 0.0)
        #expect(abs(b1L[241]) > 0.0)
        #expect(b1L == b1R)

        // Buffer 2: after click -> silent again
        var b2L = [Float](repeating: 0.0, count: blockFrames)
        var b2R = [Float](repeating: 0.0, count: blockFrames)
        b2L.withUnsafeMutableBufferPointer { lBuf in
            b2R.withUnsafeMutableBufferPointer { rBuf in
                dsp.process(
                    left: lBuf.baseAddress!,
                    right: rBuf.baseAddress!,
                    frameCount: blockFrames,
                    bufferStartServerTimeNs: baseTimeNs + 2 * blockDurationNs
                )
            }
        }
        #expect(b2L.allSatisfy { $0 == 0.0 })
    }

    @Test("Calibration click spanning a buffer boundary renders seamlessly across both buffers")
    func calibrationClickAcrossBufferBoundary() {
        let sampleRate = 48_000.0
        let dsp = CrossoverDSP(sampleRate: sampleRate)
        let baseNs: UInt64 = 50_000_000_000
        let blockFrames = 480 // 10 ms
        let blockNs: UInt64 = 10_000_000

        // Schedule 10 ms click starting 7 ms into buffer 0 -> 3 ms (144 samples) in buffer 0, 7 ms (336 samples) in buffer 1
        dsp.scheduleTestClick(atServerTimeNs: baseNs + 7_000_000)

        var b0L = [Float](repeating: 0.0, count: blockFrames)
        var b0R = [Float](repeating: 0.0, count: blockFrames)
        var b1L = [Float](repeating: 0.0, count: blockFrames)
        var b1R = [Float](repeating: 0.0, count: blockFrames)
        var b2L = [Float](repeating: 0.0, count: blockFrames)
        var b2R = [Float](repeating: 0.0, count: blockFrames)

        b0L.withUnsafeMutableBufferPointer { lBuf in
            b0R.withUnsafeMutableBufferPointer { rBuf in
                dsp.process(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: blockFrames, bufferStartServerTimeNs: baseNs)
            }
        }
        b1L.withUnsafeMutableBufferPointer { lBuf in
            b1R.withUnsafeMutableBufferPointer { rBuf in
                dsp.process(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: blockFrames, bufferStartServerTimeNs: baseNs + blockNs)
            }
        }
        b2L.withUnsafeMutableBufferPointer { lBuf in
            b2R.withUnsafeMutableBufferPointer { rBuf in
                dsp.process(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: blockFrames, bufferStartServerTimeNs: baseNs + 2 * blockNs)
            }
        }

        // First 336 samples (7 ms) of buffer 0 are silent
        #expect(b0L[0..<336].allSatisfy { $0 == 0.0 })
        // Remaining 144 samples of buffer 0 contain start of burst
        #expect((b0L[336..<480].map { abs($0) }.max() ?? 0.0) > 0.1)
        // First 336 samples of buffer 1 contain peak of burst (~0.6)
        let b1Peak = b1L[0..<336].map { abs($0) }.max() ?? 0.0
        #expect(b1Peak > 0.55 && b1Peak <= 0.61)
        // Remaining samples of buffer 1 and all of buffer 2 are silent
        #expect(b1L[336..<480].allSatisfy { $0 == 0.0 })
        #expect(b2L.allSatisfy { $0 == 0.0 })
    }

    @Test("Dynamic configure(sampleRate: 44100) preserves 140 Hz crossover frequency")
    func dynamicSampleRate44100() {
        let sub140 = measureFrequencyResponseDb(
            role: .sub,
            hpfEnabled: false,
            crossoverHz: 140.0,
            frequencyHz: 140.0,
            sampleRate: 44_100.0
        )
        #expect(abs(sub140 - (-6.02)) < 0.5)
    }

    @Test("Muted speaker suppresses calibration click and gain scales/caps click safely")
    func calibrationClickRespectsMuteAndGain() {
        let sampleRate = 48_000.0
        let blockFrames = 960
        let baseNs: UInt64 = 10_000_000_000

        func runClickPeak(
            speakerMuted: Bool = false,
            masterMuted: Bool = false,
            localMuted: Bool = false,
            gainDb: Double = 0.0,
            masterGainDb: Double = 0.0
        ) -> Float {
            let dsp = CrossoverDSP(sampleRate: sampleRate)
            dsp.updateConfig(
                SpeakerConfig(role: .full, gainDb: gainDb, muted: speakerMuted),
                masterGainDb: masterGainDb,
                masterMuted: masterMuted,
                localMuted: localMuted
            )
            dsp.scheduleTestClick(atServerTimeNs: baseNs + 2_000_000)
            var left = [Float](repeating: 0.0, count: blockFrames)
            var right = [Float](repeating: 0.0, count: blockFrames)
            left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    dsp.process(
                        left: lBuf.baseAddress!,
                        right: rBuf.baseAddress!,
                        frameCount: blockFrames,
                        bufferStartServerTimeNs: baseNs
                    )
                }
            }
            return left.map { abs($0) }.max() ?? 0.0
        }

        // All three mute sources MUST silence the calibration click completely
        #expect(runClickPeak(speakerMuted: true) == 0.0)
        #expect(runClickPeak(masterMuted: true) == 0.0)
        #expect(runClickPeak(localMuted: true) == 0.0)

        // Attenuated gain (-6 dB ≈ 0.5x) scales the click down proportionally (~0.3)
        let peakMinus6Db = runClickPeak(gainDb: -6.0)
        #expect(peakMinus6Db > 0.25 && peakMinus6Db < 0.35)

        // Boosted gain (+12 dB) must cap click safely at ~0.6 (never blast or clip)
        let peakPlus12Db = runClickPeak(gainDb: 6.0, masterGainDb: 6.0)
        #expect(peakPlus12Db > 0.55 && peakPlus12Db <= 0.61)
    }

    @Test("Rapid crossoverHz slider sweeps stay finite, stable, and settle to target cutoff")
    func rapidCrossoverSliderSweepStability() {
        let sampleRate = 48_000.0
        let dsp = CrossoverDSP(sampleRate: sampleRate)
        let blockFrames = 480

        // Rapidly alternate crossover between 80 Hz and 220 Hz while processing loud 120 Hz sine
        let sweepFrequencies: [Double] = [80, 220, 90, 210, 100, 200, 80, 220, 140, 220]
        var sampleCounter = 0

        for fc in sweepFrequencies {
            dsp.updateConfig(
                SpeakerConfig(role: .sub, hpfEnabled: false, crossoverHz: fc),
                masterGainDb: 0.0,
                masterMuted: false,
                localMuted: false
            )
            var left = [Float](repeating: 0.0, count: blockFrames)
            var right = [Float](repeating: 0.0, count: blockFrames)
            for i in 0..<blockFrames {
                let s = Float(0.8 * sin(2.0 * Double.pi * 120.0 * Double(sampleCounter + i) / sampleRate))
                left[i] = s
                right[i] = s
            }
            sampleCounter += blockFrames

            left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    dsp.process(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: blockFrames)
                }
            }
            for s in left {
                #expect(s.isFinite)
                #expect(abs(s) <= 1.0)
            }
        }

        // After settling at final crossover 220 Hz, verify 220 Hz sine is at -6.02 dB
        let totalFrames = Int(sampleRate * 0.6)
        let settleFrames = Int(sampleRate * 0.3)
        var testL = generateSine(frequencyHz: 220.0, sampleRate: sampleRate, frameCount: totalFrames)
        var testR = testL
        let inRms = rms(testL[settleFrames..<totalFrames])
        testL.withUnsafeMutableBufferPointer { lBuf in
            testR.withUnsafeMutableBufferPointer { rBuf in
                var offset = 0
                while offset < totalFrames {
                    let n = min(blockFrames, totalFrames - offset)
                    dsp.process(
                        left: lBuf.baseAddress!.advanced(by: offset),
                        right: rBuf.baseAddress!.advanced(by: offset),
                        frameCount: n
                    )
                    offset += n
                }
            }
        }
        let outRms = rms(testL[settleFrames..<totalFrames])
        let db = gainDb(outputRms: outRms, inputRms: inRms)
        #expect(abs(db - (-6.02)) < 0.5)
    }

    // MARK: - Locate Chime & RT Audio Level Metering Tests

    private func dftMagnitude(
        _ samples: ArraySlice<Float>,
        sampleRate: Double,
        frequencyHz: Double
    ) -> Double {
        guard !samples.isEmpty else { return 0.0 }
        let omega = 2.0 * Double.pi * frequencyHz / sampleRate
        var real = 0.0
        var imag = 0.0
        for (idx, s) in samples.enumerated() {
            let angle = omega * Double(idx)
            let v = Double(s)
            real += v * cos(angle)
            imag -= v * sin(angle)
        }
        return (2.0 / Double(samples.count)) * sqrt(real * real + imag * imag)
    }

    @Test("Locate chime renders two-tone ascending C5 -> G5 harmonic chime at scheduled server timestamp")
    func locateChimeTimingAndSpectrum() {
        let sampleRate = 48_000.0
        let dsp = CrossoverDSP(sampleRate: sampleRate)
        // Even on a .sub speaker, locate chime must render full harmonic tones cleanly
        dsp.updateConfig(
            SpeakerConfig(role: .sub, hpfEnabled: false, crossoverHz: 140.0),
            masterGainDb: 0.0,
            masterMuted: false,
            localMuted: false
        )

        let baseNs: UInt64 = 20_000_000_000
        let chimeStartOffsetMs = 20 // starts at +20 ms (sample 960), duration 200 ms (9600 samples) -> ends at sample 10560
        dsp.scheduleLocateChime(atServerTimeNs: baseNs + UInt64(chimeStartOffsetMs) * 1_000_000)

        let blockFrames = 480 // 10 ms blocks
        let totalBlocks = 26 // 260 ms total
        var renderedL = [Float](repeating: 0.0, count: blockFrames * totalBlocks)
        var renderedR = [Float](repeating: 0.0, count: blockFrames * totalBlocks)

        renderedL.withUnsafeMutableBufferPointer { lBuf in
            renderedR.withUnsafeMutableBufferPointer { rBuf in
                for b in 0..<totalBlocks {
                    let offset = b * blockFrames
                    let blockStartNs = baseNs + UInt64(b) * 10_000_000
                    dsp.process(
                        left: lBuf.baseAddress!.advanced(by: offset),
                        right: rBuf.baseAddress!.advanced(by: offset),
                        frameCount: blockFrames,
                        bufferStartServerTimeNs: blockStartNs
                    )
                }
            }
        }

        let startSample = Int((Double(chimeStartOffsetMs) * 0.001 * sampleRate).rounded()) // 960
        let tone1Samples = Int((0.085 * sampleRate).rounded()) // 4080
        let tone2Samples = Int((0.115 * sampleRate).rounded()) // 5520
        let endSample = startSample + tone1Samples + tone2Samples // 10560

        // Strictly silent before chime window and after chime window
        #expect(renderedL[0..<startSample].allSatisfy { $0 == 0.0 })
        #expect(renderedL[endSample..<renderedL.count].allSatisfy { $0 == 0.0 })
        #expect(renderedL == renderedR)

        // Bounded waveform inside [startSample, endSample)
        let chimeSlice = renderedL[startSample..<endSample]
        let peak = chimeSlice.map { abs($0) }.max() ?? 0.0
        #expect(peak > 0.25 && peak <= 0.35)
        #expect(chimeSlice.allSatisfy { $0.isFinite && abs($0) <= 1.0 })

        // Verify Tone 1 is dominated by C5 (523.25 Hz) over G5 (783.99 Hz)
        let tone1Slice = renderedL[startSample..<(startSample + tone1Samples)]
        let tone1C5 = dftMagnitude(tone1Slice, sampleRate: sampleRate, frequencyHz: 523.25)
        let tone1G5 = dftMagnitude(tone1Slice, sampleRate: sampleRate, frequencyHz: 783.99)
        #expect(tone1C5 > 0.10)
        #expect(tone1C5 > tone1G5 * 5.0)

        // Verify Tone 2 is dominated by G5 (783.99 Hz) over C5 (523.25 Hz)
        let tone2Slice = renderedL[(startSample + tone1Samples)..<endSample]
        let tone2G5 = dftMagnitude(tone2Slice, sampleRate: sampleRate, frequencyHz: 783.99)
        let tone2C5 = dftMagnitude(tone2Slice, sampleRate: sampleRate, frequencyHz: 523.25)
        #expect(tone2G5 > 0.10)
        #expect(tone2G5 > tone2C5 * 5.0)
    }

    @Test("Locate chime respects localMuted and calibrationBypass, plays when speakerMuted or masterMuted, and cancels on reset")
    func locateChimeMuteBypassAndResetRules() {
        let sampleRate = 48_000.0
        let baseNs: UInt64 = 30_000_000_000
        let blockFrames = 4800 // 100 ms (covers Tone 1 completely)

        func runChimePeak(
            speakerMuted: Bool = false,
            masterMuted: Bool = false,
            localMuted: Bool = false,
            calibrationBypassActive: Bool = false,
            resetBeforeProcess: Bool = false
        ) -> Float {
            let dsp = CrossoverDSP(sampleRate: sampleRate)
            dsp.updateConfig(
                SpeakerConfig(role: .full, muted: speakerMuted),
                masterGainDb: 0.0,
                masterMuted: masterMuted,
                localMuted: localMuted,
                calibrationBypassActive: calibrationBypassActive
            )
            dsp.scheduleLocateChime(atServerTimeNs: baseNs + 5_000_000)
            if resetBeforeProcess {
                dsp.reset()
            }

            var left = [Float](repeating: 0.0, count: blockFrames)
            var right = [Float](repeating: 0.0, count: blockFrames)
            left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    dsp.process(
                        left: lBuf.baseAddress!,
                        right: rBuf.baseAddress!,
                        frameCount: blockFrames,
                        bufferStartServerTimeNs: baseNs
                    )
                }
            }
            return left.map { abs($0) }.max() ?? 0.0
        }

        // Local mute MUST silence locate chime completely
        #expect(runChimePeak(localMuted: true) == 0.0)
        // Calibration bypass MUST suppress locate chime so mic sweep is never contaminated
        #expect(runChimePeak(calibrationBypassActive: true) == 0.0)
        // reset() MUST cancel any pending chime
        #expect(runChimePeak(resetBeforeProcess: true) == 0.0)

        // Software mute from Master (speakerMuted or masterMuted) MUST STILL play locate chime!
        #expect(runChimePeak(speakerMuted: true) > 0.25)
        #expect(runChimePeak(masterMuted: true) > 0.25)
        #expect(runChimePeak(speakerMuted: true, masterMuted: true) > 0.25)
    }

    @Test("currentAudioLevels tracks silence, 100 Hz bass energy, 4 kHz treble, stereo split, and reset")
    func audioLevelMeteringBehavior() {
        let sampleRate = 48_000.0
        let dsp = CrossoverDSP(sampleRate: sampleRate)
        dsp.updateConfig(
            SpeakerConfig(role: .full, hpfEnabled: false),
            masterGainDb: 0.0,
            masterMuted: false,
            localMuted: false
        )

        // Initial state is silent
        #expect(dsp.currentAudioLevels() == .silent)

        let blockFrames = 480

        func feedBlocks(left: [Float], right: [Float]) -> AudioLevelSnapshot {
            var l = left
            var r = right
            let total = min(l.count, r.count)
            l.withUnsafeMutableBufferPointer { lBuf in
                r.withUnsafeMutableBufferPointer { rBuf in
                    var offset = 0
                    while offset < total {
                        let n = min(blockFrames, total - offset)
                        dsp.process(
                            left: lBuf.baseAddress!.advanced(by: offset),
                            right: rBuf.baseAddress!.advanced(by: offset),
                            frameCount: n
                        )
                        offset += n
                    }
                }
            }
            return dsp.currentAudioLevels()
        }

        // 1. Silence stays ~0
        let silenceFrames = Int(sampleRate * 0.1)
        let silentLevels = feedBlocks(
            left: [Float](repeating: 0.0, count: silenceFrames),
            right: [Float](repeating: 0.0, count: silenceFrames)
        )
        #expect(silentLevels.rmsLeft < 1e-4)
        #expect(silentLevels.rmsRight < 1e-4)
        #expect(silentLevels.bassEnergy < 1e-4)
        #expect(silentLevels.peak < 1e-4)

        // 2. Full-scale 100 Hz bass -> high RMS, high bassEnergy, high peak
        let toneFrames = Int(sampleRate * 0.3) // 300 ms = 30 blocks
        let bass100 = generateSine(frequencyHz: 100.0, sampleRate: sampleRate, frameCount: toneFrames, amplitude: 0.95)
        let bassLevels = feedBlocks(left: bass100, right: bass100)
        #expect(bassLevels.rmsLeft > 0.55 && bassLevels.rmsLeft <= 1.0)
        #expect(bassLevels.rmsRight > 0.55 && bassLevels.rmsRight <= 1.0)
        #expect(bassLevels.bassEnergy > 0.45 && bassLevels.bassEnergy <= 1.0)
        #expect(bassLevels.peak > 0.85 && bassLevels.peak <= 1.0)

        // 3. Full-scale 4 kHz treble -> high RMS & peak, but LOW bassEnergy
        dsp.reset()
        #expect(dsp.currentAudioLevels() == .silent)
        let treble4k = generateSine(frequencyHz: 4000.0, sampleRate: sampleRate, frameCount: toneFrames, amplitude: 0.95)
        let trebleLevels = feedBlocks(left: treble4k, right: treble4k)
        #expect(trebleLevels.rmsLeft > 0.55 && trebleLevels.rmsLeft <= 1.0)
        #expect(trebleLevels.rmsRight > 0.55 && trebleLevels.rmsRight <= 1.0)
        #expect(trebleLevels.peak > 0.85 && trebleLevels.peak <= 1.0)
        #expect(trebleLevels.bassEnergy < 0.08)
        #expect(bassLevels.bassEnergy > trebleLevels.bassEnergy * 6.0)

        // 4. Stereo asymmetry (left-only signal)
        dsp.reset()
        let leftOnlyLevels = feedBlocks(
            left: generateSine(frequencyHz: 1000.0, sampleRate: sampleRate, frameCount: toneFrames, amplitude: 0.8),
            right: [Float](repeating: 0.0, count: toneFrames)
        )
        #expect(leftOnlyLevels.rmsLeft > 0.45)
        #expect(leftOnlyLevels.rmsRight < 1e-4)

        // 5. Silence after loud signal decays cleanly toward zero
        let decayedLevels = feedBlocks(
            left: [Float](repeating: 0.0, count: Int(sampleRate * 0.5)),
            right: [Float](repeating: 0.0, count: Int(sampleRate * 0.5))
        )
        #expect(decayedLevels.rmsLeft < 0.01)
        #expect(decayedLevels.peak < 0.01)

        // 6. reset() immediately clears published levels to .silent
        _ = feedBlocks(left: bass100, right: bass100)
        #expect(dsp.currentAudioLevels().rmsLeft > 0.5)
        dsp.reset()
        #expect(dsp.currentAudioLevels() == .silent)
    }

    @Test("Locate chime handles past timestamps, mid-buffer boundaries, mid-chime reset, and dynamic rescheduling")
    func locateChimeEdgeCases() {
        let sampleRate = 48_000.0
        let dsp = CrossoverDSP(sampleRate: sampleRate)
        let baseNs: UInt64 = 100_000_000_000
        let blockFrames = 480 // 10 ms
        let blockNs: UInt64 = 10_000_000

        // 1. Chime scheduled completely in the past (> 200 ms ago) is discarded silently
        dsp.scheduleLocateChime(atServerTimeNs: baseNs - 300_000_000)
        var pastL = [Float](repeating: 0.0, count: blockFrames)
        var pastR = [Float](repeating: 0.0, count: blockFrames)
        pastL.withUnsafeMutableBufferPointer { lBuf in
            pastR.withUnsafeMutableBufferPointer { rBuf in
                dsp.process(
                    left: lBuf.baseAddress!,
                    right: rBuf.baseAddress!,
                    frameCount: blockFrames,
                    bufferStartServerTimeNs: baseNs
                )
            }
        }
        #expect(pastL.allSatisfy { $0 == 0.0 })
        #expect(pastR.allSatisfy { $0 == 0.0 })

        // 2. Chime starting mid-buffer (+5 ms) renders identically across 10 ms chunks vs single contiguous buffer
        let midStartNs = baseNs + 5_000_000
        let totalBlocks = 22 // 220 ms
        let totalFrames = blockFrames * totalBlocks

        let chunkedDsp = CrossoverDSP(sampleRate: sampleRate)
        chunkedDsp.scheduleLocateChime(atServerTimeNs: midStartNs)
        var chunkedL = [Float](repeating: 0.0, count: totalFrames)
        var chunkedR = [Float](repeating: 0.0, count: totalFrames)
        chunkedL.withUnsafeMutableBufferPointer { lBuf in
            chunkedR.withUnsafeMutableBufferPointer { rBuf in
                for b in 0..<totalBlocks {
                    chunkedDsp.process(
                        left: lBuf.baseAddress!.advanced(by: b * blockFrames),
                        right: rBuf.baseAddress!.advanced(by: b * blockFrames),
                        frameCount: blockFrames,
                        bufferStartServerTimeNs: baseNs + UInt64(b) * blockNs
                    )
                }
            }
        }

        let singleDsp = CrossoverDSP(sampleRate: sampleRate)
        singleDsp.scheduleLocateChime(atServerTimeNs: midStartNs)
        var singleL = [Float](repeating: 0.0, count: totalFrames)
        var singleR = [Float](repeating: 0.0, count: totalFrames)
        singleL.withUnsafeMutableBufferPointer { lBuf in
            singleR.withUnsafeMutableBufferPointer { rBuf in
                singleDsp.process(
                    left: lBuf.baseAddress!,
                    right: rBuf.baseAddress!,
                    frameCount: totalFrames,
                    bufferStartServerTimeNs: baseNs
                )
            }
        }

        // Exact sample-for-sample continuity across buffer boundaries (0 samples silent before +5 ms = frame 240)
        #expect(chunkedL[0..<240].allSatisfy { $0 == 0.0 })
        #expect(chunkedL[9840..<totalFrames].allSatisfy { $0 == 0.0 })
        for i in 0..<totalFrames {
            #expect(abs(chunkedL[i] - singleL[i]) < 1e-6)
        }

        // 3. Calling reset() mid-chime immediately silences remaining buffers AND zeroes audio levels
        let cancelDsp = CrossoverDSP(sampleRate: sampleRate)
        cancelDsp.scheduleLocateChime(atServerTimeNs: baseNs)
        var firstHalfL = [Float](repeating: 0.0, count: 2400) // 50 ms
        var firstHalfR = [Float](repeating: 0.0, count: 2400)
        firstHalfL.withUnsafeMutableBufferPointer { lBuf in
            firstHalfR.withUnsafeMutableBufferPointer { rBuf in
                cancelDsp.process(
                    left: lBuf.baseAddress!,
                    right: rBuf.baseAddress!,
                    frameCount: 2400,
                    bufferStartServerTimeNs: baseNs
                )
            }
        }
        #expect((firstHalfL.map { abs($0) }.max() ?? 0.0) > 0.25)
        #expect(cancelDsp.currentAudioLevels().rmsLeft > 0.05)

        cancelDsp.reset()
        #expect(cancelDsp.currentAudioLevels() == .silent)

        var afterResetL = [Float](repeating: 0.0, count: 2400)
        var afterResetR = [Float](repeating: 0.0, count: 2400)
        afterResetL.withUnsafeMutableBufferPointer { lBuf in
            afterResetR.withUnsafeMutableBufferPointer { rBuf in
                cancelDsp.process(
                    left: lBuf.baseAddress!,
                    right: rBuf.baseAddress!,
                    frameCount: 2400,
                    bufferStartServerTimeNs: baseNs + 50_000_000
                )
            }
        }
        #expect(afterResetL.allSatisfy { $0 == 0.0 })
        #expect(afterResetR.allSatisfy { $0 == 0.0 })
        #expect(cancelDsp.currentAudioLevels() == .silent)
    }

    @Test("currentAudioLevels updates 1-pole bass LPF across dynamic sample-rate changes and stays finite on NaN inputs")
    func audioLevelMeteringSampleRateChangeAndNanSafety() {
        let dsp = CrossoverDSP(sampleRate: 48_000.0)

        for sr in [44_100.0, 96_000.0] {
            dsp.configure(sampleRate: sr)
            dsp.reset()

            let blockFrames = Int((sr * 0.010).rounded())
            let toneFrames = blockFrames * 30

            func measure(freqHz: Double) -> AudioLevelSnapshot {
                dsp.reset()
                var left = generateSine(frequencyHz: freqHz, sampleRate: sr, frameCount: toneFrames, amplitude: 0.9)
                var right = left
                left.withUnsafeMutableBufferPointer { lBuf in
                    right.withUnsafeMutableBufferPointer { rBuf in
                        var offset = 0
                        while offset < toneFrames {
                            let n = min(blockFrames, toneFrames - offset)
                            dsp.process(
                                left: lBuf.baseAddress!.advanced(by: offset),
                                right: rBuf.baseAddress!.advanced(by: offset),
                                frameCount: n
                            )
                            offset += n
                        }
                    }
                }
                return dsp.currentAudioLevels()
            }

            let bassLevels = measure(freqHz: 100.0)
            let trebleLevels = measure(freqHz: 4000.0)
            #expect(bassLevels.bassEnergy > 0.40)
            #expect(trebleLevels.bassEnergy < 0.08)
            #expect(bassLevels.bassEnergy > trebleLevels.bassEnergy * 6.0)
        }

        // NaN / Inf inputs must never poison meter outputs
        var badL: [Float] = [.nan, .infinity, -.infinity, 0.5, .nan, 0.5]
        var badR: [Float] = [.infinity, .nan, 0.5, -.infinity, 0.5, .nan]
        let badCount = badL.count
        badL.withUnsafeMutableBufferPointer { lBuf in
            badR.withUnsafeMutableBufferPointer { rBuf in
                dsp.process(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: badCount)
            }
        }
        let levels = dsp.currentAudioLevels()
        #expect(levels.rmsLeft.isFinite && levels.rmsLeft >= 0.0 && levels.rmsLeft <= 1.0)
        #expect(levels.rmsRight.isFinite && levels.rmsRight >= 0.0 && levels.rmsRight <= 1.0)
        #expect(levels.bassEnergy.isFinite && levels.bassEnergy >= 0.0 && levels.bassEnergy <= 1.0)
        #expect(levels.peak.isFinite && levels.peak >= 0.0 && levels.peak <= 1.0)
    }
}
