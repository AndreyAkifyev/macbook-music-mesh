import Foundation
import MeshAudioIO
import MeshCore
@testable import MeshNet
import os
import Testing

// MARK: - Helpers

private final class PipelineLockedBox<T>: @unchecked Sendable {
    private let lock: os_unfair_lock_t
    private var value: T

    init(_ initial: T) {
        self.lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.lock.initialize(to: os_unfair_lock())
        self.value = initial
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    func withLock<R>(_ body: (inout T) -> R) -> R {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return body(&value)
    }

    var current: T {
        withLock { $0 }
    }
}

private func waitForCondition(
    timeoutSeconds: Double = 6.0,
    pollIntervalMs: UInt64 = 15,
    condition: @escaping () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
        if condition() {
            return true
        }
        try? await Task.sleep(nanoseconds: pollIntervalMs * 1_000_000)
    }
    return condition()
}

/// Exact single-frequency DFT amplitude & phase estimate over `samples`.
/// For an exact integer number of cycles of `A * sin(2πft + φ)`, `magnitude` returns `A`
/// and `phase` returns the complex DFT phase angle in `[-π, π]`.
private func toneSpectrum(
    samples: ArraySlice<Float>,
    frequencyHz: Double,
    sampleRate: Double = AudioConstants.sampleRate
) -> (magnitude: Double, phase: Double) {
    let count = samples.count
    guard count > 0 else { return (0.0, 0.0) }
    let omega = 2.0 * Double.pi * frequencyHz / sampleRate
    var re = 0.0
    var im = 0.0
    var index = 0
    for sample in samples {
        let s = Double(sample)
        let angle = omega * Double(index)
        re += s * cos(angle)
        im -= s * sin(angle)
        index += 1
    }
    return (magnitude: (2.0 / Double(count)) * hypot(re, im), phase: atan2(im, re))
}

private func toneMagnitude(
    samples: ArraySlice<Float>,
    frequencyHz: Double,
    sampleRate: Double = AudioConstants.sampleRate
) -> Double {
    toneSpectrum(samples: samples, frequencyHz: frequencyHz, sampleRate: sampleRate).magnitude
}

/// Shortest signed angular difference `(a - b)` wrapped to `[-π, π]`.
private func wrappedPhaseDifference(_ a: Double, _ b: Double) -> Double {
    var diff = (a - b).truncatingRemainder(dividingBy: 2.0 * Double.pi)
    if diff > Double.pi {
        diff -= 2.0 * Double.pi
    } else if diff < -Double.pi {
        diff += 2.0 * Double.pi
    }
    return diff
}

/// Renders one hardware-sized callback through `JitterRingBuffer` -> `CrossoverDSP`
/// using the exact same clock conversion order as `CoreAudioPlayer.renderFrames(...)`.
/// Returns the `serverTimeNs` actually used for this block's start timestamp.
@discardableResult
private func renderBlock(
    ringBuffer: JitterRingBuffer,
    dsp: CrossoverDSP,
    clockSynchronizer: ClockSynchronizer?,
    localHostTimeNs: UInt64,
    frameCount: Int,
    sampleRate: Double = AudioConstants.sampleRate,
    delayOffsetMs: Double = 0.0,
    intoLeft: inout [Float],
    intoRight: inout [Float]
) -> UInt64 {
    let serverTimeNs = clockSynchronizer?.localToServerTimeNs(localHostTimeNs) ?? localHostTimeNs
    let delayOffsetNs = Int64((delayOffsetMs * 1_000_000.0).rounded())
    let shiftedServerTimeNs = MonotonicClock.subtractingSignedOffset(serverTimeNs, offsetNs: delayOffsetNs)

    var blockL = [Float](repeating: 0.0, count: frameCount)
    var blockR = [Float](repeating: 0.0, count: frameCount)

    blockL.withUnsafeMutableBufferPointer { lBuf in
        blockR.withUnsafeMutableBufferPointer { rBuf in
            guard let lPtr = lBuf.baseAddress, let rPtr = rBuf.baseAddress else { return }
            ringBuffer.read(
                intoLeft: lPtr,
                intoRight: rPtr,
                frameCount: frameCount,
                outputServerTimeNs: serverTimeNs,
                deviceSampleRate: sampleRate,
                delayOffsetMs: delayOffsetMs
            )
            dsp.process(
                left: lPtr,
                right: rPtr,
                frameCount: frameCount,
                bufferStartServerTimeNs: shiftedServerTimeNs
            )
        }
    }

    intoLeft.append(contentsOf: blockL)
    intoRight.append(contentsOf: blockR)
    return serverTimeNs
}

/// Detects the onset, peak amplitude, and energy-weighted center sample index of a calibration click.
private struct ClickMeasurement {
    let firstActiveSampleIndex: Int
    let lastActiveSampleIndex: Int
    let energyCenterSampleIndex: Double
    let peakAmplitude: Float
}

private func measureCalibrationClick(
    in samples: [Float],
    searchRange: Range<Int>,
    threshold: Float = 0.01
) -> ClickMeasurement? {
    var firstIdx: Int?
    var lastIdx: Int?
    var peak: Float = 0.0
    var energySum = 0.0
    var weightedIndexSum = 0.0

    for i in searchRange {
        let absVal = abs(samples[i])
        if absVal > peak {
            peak = absVal
        }
        if absVal >= threshold {
            if firstIdx == nil {
                firstIdx = i
            }
            lastIdx = i
            let energy = Double(absVal) * Double(absVal)
            energySum += energy
            weightedIndexSum += Double(i) * energy
        }
    }

    guard let first = firstIdx, let last = lastIdx, energySum > 0.0 else {
        return nil
    }

    return ClickMeasurement(
        firstActiveSampleIndex: first,
        lastActiveSampleIndex: last,
        energyCenterSampleIndex: weightedIndexSum / energySum,
        peakAmplitude: peak
    )
}

// MARK: - End-to-End Pipeline Tests

@Suite("End-to-End Audio Pipeline", .serialized)
struct EndToEndAudioPipelineTests {

    @Test("Full 2.1 pipeline: PCMChunker -> MeshServer -> 2 MeshClients -> JitterRingBuffer + CrossoverDSP + Calibration Click")
    func full21AudioPipelineAndCalibrationClick() async throws {
        let sampleRate = AudioConstants.sampleRate // 48_000 Hz
        let halBlockFrames = 512
        let targetLatencyMs = LatencyMode.music.targetLatencyMs // 350 ms
        let targetLatencyNs = UInt64(targetLatencyMs) * 1_000_000
        let crossoverHz = AudioConstants.defaultCrossoverHz // 140 Hz

        // 1. Define 1 MacBook Pro Master + 2 MacBook Air Clients
        let masterPro = PeerIdentity(
            name: "MacBook Pro Master",
            deviceClass: .macBookPro,
            modelIdentifier: "Mac16,6",
            isMaster: true
        )
        let airL = PeerIdentity(
            name: "MacBook Air Left",
            deviceClass: .macBookAir,
            modelIdentifier: "Mac15,12",
            isMaster: false
        )
        let airR = PeerIdentity(
            name: "MacBook Air Right",
            deviceClass: .macBookAir,
            modelIdentifier: "Mac15,13",
            isMaster: false
        )

        // 2. Plan 2.1 roles via AutoLayoutPlanner
        let plannedConfigs = AutoLayoutPlanner.plan(
            peers: [masterPro, airL, airR],
            masterBroadcastOnly: false,
            crossoverHz: crossoverHz,
            preset: .auto
        )

        let masterConfig = try #require(plannedConfigs[masterPro.id])
        let airLConfig = try #require(plannedConfigs[airL.id])
        let airRConfig = try #require(plannedConfigs[airR.id])

        #expect(masterConfig.role == .subCenter)
        #expect(masterConfig.hpfEnabled == false)
        #expect(masterConfig.crossoverHz == crossoverHz)

        #expect(airLConfig.role == .left)
        #expect(airLConfig.hpfEnabled == true)
        #expect(airLConfig.crossoverHz == crossoverHz)

        #expect(airRConfig.role == .right)
        #expect(airRConfig.hpfEnabled == true)
        #expect(airRConfig.crossoverHz == crossoverHz)

        // 3. Instantiate Master & Client audio pipelines
        let masterRing = JitterRingBuffer()
        let masterDSP = CrossoverDSP(sampleRate: sampleRate)
        masterDSP.updateConfig(masterConfig, masterGainDb: 0.0, masterMuted: false, localMuted: false)

        let airLRing = JitterRingBuffer()
        let airLDSP = CrossoverDSP(sampleRate: sampleRate)

        let airRRing = JitterRingBuffer()
        let airRDSP = CrossoverDSP(sampleRate: sampleRate)

        // 4. Start real MeshServer + 2 simultaneous MeshClients over localhost TCP + UDP clock sync
        let server = MeshServer()
        let clientAirL = MeshClient(localIdentity: airL)
        let clientAirR = MeshClient(localIdentity: airR)
        clientAirL.autoReconnect = false
        clientAirR.autoReconnect = false

        defer {
            clientAirL.disconnect()
            clientAirR.disconnect()
            server.stop()
        }

        let airLChunksReceived = PipelineLockedBox<Int>(0)
        let airRChunksReceived = PipelineLockedBox<Int>(0)
        let airLConfigsReceived = PipelineLockedBox<Int>(0)
        let airRConfigsReceived = PipelineLockedBox<Int>(0)
        let airLReceivedClickTimeNs = PipelineLockedBox<UInt64?>(nil)
        let airRReceivedClickTimeNs = PipelineLockedBox<UInt64?>(nil)

        clientAirL.onAudioChunk = { chunk in
            airLRing.enqueue(chunk: chunk)
            airLChunksReceived.withLock { $0 += 1 }
        }
        clientAirR.onAudioChunk = { chunk in
            airRRing.enqueue(chunk: chunk)
            airRChunksReceived.withLock { $0 += 1 }
        }

        clientAirL.onConfigUpdate = { configMsg in
            airLDSP.updateConfig(
                configMsg.speakerConfig,
                masterGainDb: configMsg.masterGainDb,
                masterMuted: configMsg.masterMuted,
                localMuted: false
            )
            if let clickNs = configMsg.testClickServerTimeNs {
                airLDSP.scheduleTestClick(atServerTimeNs: clickNs)
                airLReceivedClickTimeNs.withLock { $0 = clickNs }
            }
            airLConfigsReceived.withLock { $0 += 1 }
        }

        clientAirR.onConfigUpdate = { configMsg in
            airRDSP.updateConfig(
                configMsg.speakerConfig,
                masterGainDb: configMsg.masterGainDb,
                masterMuted: configMsg.masterMuted,
                localMuted: false
            )
            if let clickNs = configMsg.testClickServerTimeNs {
                airRDSP.scheduleTestClick(atServerTimeNs: clickNs)
                airRReceivedClickTimeNs.withLock { $0 = clickNs }
            }
            airRConfigsReceived.withLock { $0 += 1 }
        }

        let ports = try await server.start(
            masterIdentity: masterPro,
            tcpPort: 0,
            udpPort: 0,
            advertiseBonjour: false
        )

        clientAirL.connect(host: "127.0.0.1", port: ports.tcpPort)
        clientAirR.connect(host: "127.0.0.1", port: ports.tcpPort)

        let bothConnected = await waitForCondition(timeoutSeconds: 5.0) {
            clientAirL.state == .connected(masterPro) &&
                clientAirR.state == .connected(masterPro) &&
                server.connectedPeers().count == 2
        }
        #expect(bothConnected)

        // Wait for UDP SNTP clock lock on both clients
        let bothClocksLocked = await waitForCondition(timeoutSeconds: 6.0) {
            clientAirL.clockSynchronizer.snapshot().isSynced &&
                clientAirR.clockSynchronizer.snapshot().isSynced
        }
        #expect(bothClocksLocked)

        let snapL = clientAirL.clockSynchronizer.snapshot()
        let snapR = clientAirR.clockSynchronizer.snapshot()
        #expect(snapL.isSynced)
        #expect(snapR.isSynced)
        #expect(abs(snapL.offsetNs) < 5_000_000) // < 5 ms
        #expect(abs(snapR.offsetNs) < 5_000_000) // < 5 ms

        // Broadcast planned 2.1 configs to Air L and Air R
        server.broadcastConfigs([
            airL.id: ConfigUpdateMessage(
                speakerConfig: airLConfig,
                masterGainDb: 0.0,
                masterMuted: false,
                targetLatencyMs: targetLatencyMs
            ),
            airR.id: ConfigUpdateMessage(
                speakerConfig: airRConfig,
                masterGainDb: 0.0,
                masterMuted: false,
                targetLatencyMs: targetLatencyMs
            )
        ])

        let configsApplied = await waitForCondition(timeoutSeconds: 5.0) {
            airLConfigsReceived.current == 1 && airRConfigsReceived.current == 1
        }
        #expect(configsApplied)

        // 5. Phase 1: Stream ~1.54 s of 48 kHz multi-tone stereo audio through PCMChunker (512-frame callbacks)
        //    - 50 Hz bass in BOTH Left & Right (amplitude 0.30)
        //    - 1000 Hz tone in LEFT only (amplitude 0.30)
        //    - 2000 Hz tone in RIGHT only (amplitude 0.30)
        let chunker = PCMChunker(inputSampleRate: sampleRate, outputSampleRate: sampleRate)
        let streamStartHostTimeNs = MonotonicClock.nowNs()
        let firstPlayTimeNs = streamStartHostTimeNs + targetLatencyNs

        let phase1Callbacks = 144 // 144 * 512 = 73,728 frames = 1.536 s -> 153 chunks (73,440 frames)
        var totalInputFrames = 0
        var totalChunksEmitted = 0

        let bassAmp = 0.30
        let leftToneAmp = 0.30
        let rightToneAmp = 0.30

        var interleavedBlock = [Float](repeating: 0.0, count: halBlockFrames * 2)
        for cb in 0..<phase1Callbacks {
            let blockOffsetNs = UInt64((Double(totalInputFrames) * 1_000_000_000.0 / sampleRate).rounded())
            let blockHostTimeNs = streamStartHostTimeNs + blockOffsetNs

            for f in 0..<halBlockFrames {
                let t = Double(totalInputFrames + f) / sampleRate
                let bass = bassAmp * sin(2.0 * Double.pi * 50.0 * t)
                let toneL = leftToneAmp * sin(2.0 * Double.pi * 1000.0 * t)
                let toneR = rightToneAmp * sin(2.0 * Double.pi * 2000.0 * t)
                interleavedBlock[f * 2] = Float(bass + toneL)
                interleavedBlock[f * 2 + 1] = Float(bass + toneR)
            }
            totalInputFrames += halBlockFrames

            let packets = chunker.processInterleaved(
                interleavedBlock,
                channels: 2,
                inputHostTimeNs: blockHostTimeNs,
                targetLatencyNs: targetLatencyNs
            )
            for packet in packets {
                masterRing.enqueue(chunk: packet)
                server.broadcastAudio(packet)
                totalChunksEmitted += 1
            }

            // Pace gently so loopback TCP drains cleanly without tripping slow-client drops.
            if cb % 2 == 0 {
                try await Task.sleep(nanoseconds: 4_000_000)
            }
        }

        let phase1Delivered = await waitForCondition(timeoutSeconds: 6.0) {
            airLChunksReceived.current == totalChunksEmitted &&
                airRChunksReceived.current == totalChunksEmitted
        }
        #expect(phase1Delivered)
        #expect(totalChunksEmitted == (phase1Callbacks * halBlockFrames) / AudioConstants.chunkFrames)
        #expect(server.droppedAudioChunkCount(for: airL.id) == 0)
        #expect(server.droppedAudioChunkCount(for: airR.id) == 0)

        // 6. Render Phase 1 across all 3 pipelines at matching synchronized timestamps.
        // Start 20 ms inside the buffered stream so even with up to ±5 ms clock offset on localhost
        // every pipeline locks immediately on callback 0 without any pre-start silence or underrun.
        let renderOriginLocalTimeNs = firstPlayTimeNs + 20_000_000
        let phase1RenderBlocks = 135 // 135 * 512 = 69,120 frames = 1.440 s (ends at 1.460 s < 1.530 s)

        var masterOutL: [Float] = []
        var masterOutR: [Float] = []
        var airLOutL: [Float] = []
        var airLOutR: [Float] = []
        var airROutL: [Float] = []
        var airROutR: [Float] = []

        let reserveFrames = (phase1RenderBlocks + 32) * halBlockFrames
        masterOutL.reserveCapacity(reserveFrames)
        masterOutR.reserveCapacity(reserveFrames)
        airLOutL.reserveCapacity(reserveFrames)
        airLOutR.reserveCapacity(reserveFrames)
        airROutL.reserveCapacity(reserveFrames)
        airROutR.reserveCapacity(reserveFrames)

        var airLBlockOffsetsNs: [Int64] = []
        var airRBlockOffsetsNs: [Int64] = []
        airLBlockOffsetsNs.reserveCapacity(phase1RenderBlocks + 32)
        airRBlockOffsetsNs.reserveCapacity(phase1RenderBlocks + 32)

        var renderedBlocks = 0
        for _ in 0..<phase1RenderBlocks {
            let blockTimeNs = renderOriginLocalTimeNs
                + UInt64((Double(renderedBlocks * halBlockFrames) * 1_000_000_000.0 / sampleRate).rounded())

            renderBlock(
                ringBuffer: masterRing,
                dsp: masterDSP,
                clockSynchronizer: nil,
                localHostTimeNs: blockTimeNs,
                frameCount: halBlockFrames,
                intoLeft: &masterOutL,
                intoRight: &masterOutR
            )
            let airLServerNs = renderBlock(
                ringBuffer: airLRing,
                dsp: airLDSP,
                clockSynchronizer: clientAirL.clockSynchronizer,
                localHostTimeNs: blockTimeNs,
                frameCount: halBlockFrames,
                intoLeft: &airLOutL,
                intoRight: &airLOutR
            )
            let airRServerNs = renderBlock(
                ringBuffer: airRRing,
                dsp: airRDSP,
                clockSynchronizer: clientAirR.clockSynchronizer,
                localHostTimeNs: blockTimeNs,
                frameCount: halBlockFrames,
                intoLeft: &airROutL,
                intoRight: &airROutR
            )
            airLBlockOffsetsNs.append(MonotonicClock.signedDiff(airLServerNs, blockTimeNs))
            airRBlockOffsetsNs.append(MonotonicClock.signedDiff(airRServerNs, blockTimeNs))

            renderedBlocks += 1
        }

        // Verify zero underruns and zero resyncs after lock on all 3 pipelines
        let masterPhase1Tel = masterRing.telemetry()
        let airLPhase1Tel = airLRing.telemetry()
        let airRPhase1Tel = airRRing.telemetry()
        #expect(masterPhase1Tel.underrunCount == 0)
        #expect(airLPhase1Tel.underrunCount == 0)
        #expect(airRPhase1Tel.underrunCount == 0)
        #expect(masterPhase1Tel.resyncCount == 0)
        #expect(airLPhase1Tel.resyncCount == 0)
        #expect(airRPhase1Tel.resyncCount == 0)

        // Analyze a clean 1.000-second steady-state window (48,000 samples = exact integer cycles
        // of 50 Hz, 1000 Hz, and 2000 Hz) well after the 50 ms initial fade-in and IIR settling.
        let analysisStart = 12_000 // 250 ms after render start
        let analysisLength = 48_000 // 1.000 s
        let analysisRange = analysisStart..<(analysisStart + analysisLength)

        let airL50 = toneMagnitude(samples: airLOutL[analysisRange], frequencyHz: 50.0)
        let airL1000 = toneMagnitude(samples: airLOutL[analysisRange], frequencyHz: 1000.0)
        let airL2000 = toneMagnitude(samples: airLOutL[analysisRange], frequencyHz: 2000.0)

        let airR50 = toneMagnitude(samples: airROutL[analysisRange], frequencyHz: 50.0)
        let airR1000 = toneMagnitude(samples: airROutL[analysisRange], frequencyHz: 1000.0)
        let airR2000 = toneMagnitude(samples: airROutL[analysisRange], frequencyHz: 2000.0)

        let master50 = toneMagnitude(samples: masterOutL[analysisRange], frequencyHz: 50.0)
        let master1000 = toneMagnitude(samples: masterOutL[analysisRange], frequencyHz: 1000.0)
        let master2000 = toneMagnitude(samples: masterOutL[analysisRange], frequencyHz: 2000.0)

        // Air L (.left + 140 Hz LR4 HPF): strong 1000 Hz, heavily attenuated 50 Hz, rejected 2000 Hz
        #expect(airL1000 > 0.25 && airL1000 < 0.33)
        #expect(airL50 < 0.015) // LR4 HPF at 50 Hz / 140 Hz ~ -36 dB (~0.0048)
        #expect(airL50 / airL1000 < 0.05) // > 26 dB bass attenuation
        #expect(airL2000 < 0.005) // Right-only tone completely rejected

        // Air R (.right + 140 Hz LR4 HPF): strong 2000 Hz, heavily attenuated 50 Hz, rejected 1000 Hz
        #expect(airR2000 > 0.25 && airR2000 < 0.33)
        #expect(airR50 < 0.015) // LR4 HPF at 50 Hz / 140 Hz ~ -36 dB (~0.0048)
        #expect(airR50 / airR2000 < 0.05) // > 26 dB bass attenuation
        #expect(airR1000 < 0.005) // Left-only tone completely rejected

        // Master (.subCenter @ 140 Hz): strong 50 Hz bass (~0.30) + -6 dB mono center mids (~0.075)
        #expect(master50 > 0.25 && master50 < 0.33)
        #expect(master50 > airL50 * 20.0)
        #expect(master50 > airR50 * 20.0)
        #expect(master1000 > 0.05 && master1000 < 0.10)
        #expect(master2000 > 0.05 && master2000 < 0.10)

        // End-to-end audio payload phase coherence across Master <-> Air L (1000 Hz) and Master <-> Air R (2000 Hz).
        // Because Air L/R and Master all route mids/highs through the same 140 Hz LR4 HPF, compensating for
        // each client's clock offset aligns the transported PCM waveforms to sub-millisecond phase accuracy.
        let midAnalysisBlock = (analysisStart + analysisLength / 2) / halBlockFrames
        let airLOffsetSec = Double(airLBlockOffsetsNs[midAnalysisBlock]) / 1_000_000_000.0
        let airROffsetSec = Double(airRBlockOffsetsNs[midAnalysisBlock]) / 1_000_000_000.0

        let masterSpec1000 = toneSpectrum(samples: masterOutL[analysisRange], frequencyHz: 1000.0)
        let airLSpec1000 = toneSpectrum(samples: airLOutL[analysisRange], frequencyHz: 1000.0)
        let expectedAirLPhase1000 = masterSpec1000.phase + 2.0 * Double.pi * 1000.0 * airLOffsetSec
        let airLPhaseError1000 = abs(wrappedPhaseDifference(airLSpec1000.phase, expectedAirLPhase1000))
        #expect(airLPhaseError1000 < 0.35) // < 56 µs (< 2.7 samples @ 48 kHz)

        let masterSpec2000 = toneSpectrum(samples: masterOutL[analysisRange], frequencyHz: 2000.0)
        let airRSpec2000 = toneSpectrum(samples: airROutL[analysisRange], frequencyHz: 2000.0)
        let expectedAirRPhase2000 = masterSpec2000.phase + 2.0 * Double.pi * 2000.0 * airROffsetSec
        let airRPhaseError2000 = abs(wrappedPhaseDifference(airRSpec2000.phase, expectedAirRPhase2000))
        #expect(airRPhaseError2000 < 0.55) // < 44 µs (< 2.1 samples @ 48 kHz)

        // Dual-mono sanity check for .subCenter, .left, .right
        for i in analysisRange {
            #expect(abs(masterOutL[i] - masterOutR[i]) < 1e-6)
            #expect(abs(airLOutL[i] - airLOutR[i]) < 1e-6)
            #expect(abs(airROutL[i] - airROutR[i]) < 1e-6)
        }

        // 7. Phase 2: Stream 256 ms of continuous silence + send synchronized calibration click
        //    via ConfigUpdateMessage.testClickServerTimeNs and verify exact timestamp alignment!
        let silenceStartServerTimeNs = firstPlayTimeNs
            + UInt64((Double(totalInputFrames) * 1_000_000_000.0 / sampleRate).rounded())
        // Place calibration click 120 ms into the silent tail so LR4 IIR filter tails decay to 0.
        let clickTargetServerTimeNs = silenceStartServerTimeNs + 120_000_000

        let silentBlock = [Float](repeating: 0.0, count: halBlockFrames * 2)
        let phase2Callbacks = 24 // 24 * 512 = 12,288 frames = 256 ms (total stream ~1.792 s < 2.0 s cap)
        for cb in 0..<phase2Callbacks {
            let blockOffsetNs = UInt64((Double(totalInputFrames) * 1_000_000_000.0 / sampleRate).rounded())
            let blockHostTimeNs = streamStartHostTimeNs + blockOffsetNs
            totalInputFrames += halBlockFrames

            let packets = chunker.processInterleaved(
                silentBlock,
                channels: 2,
                inputHostTimeNs: blockHostTimeNs,
                targetLatencyNs: targetLatencyNs
            )
            for packet in packets {
                masterRing.enqueue(chunk: packet)
                server.broadcastAudio(packet)
                totalChunksEmitted += 1
            }
            if cb % 2 == 0 {
                try await Task.sleep(nanoseconds: 4_000_000)
            }
        }

        // Trigger synchronized calibration click on Master + both Air clients via ConfigUpdateMessage
        masterDSP.scheduleTestClick(atServerTimeNs: clickTargetServerTimeNs)
        server.broadcastConfigs([
            airL.id: ConfigUpdateMessage(
                speakerConfig: airLConfig,
                masterGainDb: 0.0,
                masterMuted: false,
                targetLatencyMs: targetLatencyMs,
                testClickServerTimeNs: clickTargetServerTimeNs
            ),
            airR.id: ConfigUpdateMessage(
                speakerConfig: airRConfig,
                masterGainDb: 0.0,
                masterMuted: false,
                targetLatencyMs: targetLatencyMs,
                testClickServerTimeNs: clickTargetServerTimeNs
            )
        ])

        let phase2Ready = await waitForCondition(timeoutSeconds: 6.0) {
            airLChunksReceived.current == totalChunksEmitted &&
                airRChunksReceived.current == totalChunksEmitted &&
                airLReceivedClickTimeNs.current == clickTargetServerTimeNs &&
                airRReceivedClickTimeNs.current == clickTargetServerTimeNs
        }
        #expect(phase2Ready)

        // Continue rendering seamlessly through the silent tail and calibration click window
        // (ends around 1.723 s, safely inside the 1.792 s buffered stream).
        let phase2RenderBlocks = 25 // 25 * 512 = 12,800 frames (~266.7 ms)
        for _ in 0..<phase2RenderBlocks {
            let blockTimeNs = renderOriginLocalTimeNs
                + UInt64((Double(renderedBlocks * halBlockFrames) * 1_000_000_000.0 / sampleRate).rounded())

            renderBlock(
                ringBuffer: masterRing,
                dsp: masterDSP,
                clockSynchronizer: nil,
                localHostTimeNs: blockTimeNs,
                frameCount: halBlockFrames,
                intoLeft: &masterOutL,
                intoRight: &masterOutR
            )
            let airLServerNs = renderBlock(
                ringBuffer: airLRing,
                dsp: airLDSP,
                clockSynchronizer: clientAirL.clockSynchronizer,
                localHostTimeNs: blockTimeNs,
                frameCount: halBlockFrames,
                intoLeft: &airLOutL,
                intoRight: &airLOutR
            )
            let airRServerNs = renderBlock(
                ringBuffer: airRRing,
                dsp: airRDSP,
                clockSynchronizer: clientAirR.clockSynchronizer,
                localHostTimeNs: blockTimeNs,
                frameCount: halBlockFrames,
                intoLeft: &airROutL,
                intoRight: &airROutR
            )
            airLBlockOffsetsNs.append(MonotonicClock.signedDiff(airLServerNs, blockTimeNs))
            airRBlockOffsetsNs.append(MonotonicClock.signedDiff(airRServerNs, blockTimeNs))

            renderedBlocks += 1
        }

        // Still 0 underruns and 0 resyncs across the entire ~1.71 s continuous E2E stream
        #expect(masterRing.telemetry().underrunCount == 0)
        #expect(airLRing.telemetry().underrunCount == 0)
        #expect(airRRing.telemetry().underrunCount == 0)
        #expect(masterRing.telemetry().resyncCount == 0)
        #expect(airLRing.telemetry().resyncCount == 0)
        #expect(airRRing.telemetry().resyncCount == 0)

        // Measure calibration click timing in the settled silent region: [click - 40 ms, click + 40 ms]
        let expectedClickSampleFromOrigin = Double(
            MonotonicClock.signedDiff(clickTargetServerTimeNs, renderOriginLocalTimeNs)
        ) * sampleRate / 1_000_000_000.0

        let searchStart = max(0, Int((expectedClickSampleFromOrigin - 0.040 * sampleRate).rounded()))
        let searchEnd = min(masterOutL.count, Int((expectedClickSampleFromOrigin + 0.040 * sampleRate).rounded()))
        let searchRange = searchStart..<searchEnd

        let masterClick = try #require(measureCalibrationClick(in: masterOutL, searchRange: searchRange))
        let airLClick = try #require(measureCalibrationClick(in: airLOutL, searchRange: searchRange))
        let airRClick = try #require(measureCalibrationClick(in: airROutL, searchRange: searchRange))

        // Peak amplitude of 10 ms 1000 Hz Hann-windowed click is 0.6
        #expect(masterClick.peakAmplitude > 0.55 && masterClick.peakAmplitude < 0.65)
        #expect(airLClick.peakAmplitude > 0.55 && airLClick.peakAmplitude < 0.65)
        #expect(airRClick.peakAmplitude > 0.55 && airRClick.peakAmplitude < 0.65)

        // Verify exact duration (~10 ms = 480 samples; outer Hann edges near zero are below threshold 0.01)
        #expect((masterClick.lastActiveSampleIndex - masterClick.firstActiveSampleIndex) > 350)
        #expect((masterClick.lastActiveSampleIndex - masterClick.firstActiveSampleIndex) <= 480)
        #expect((airLClick.lastActiveSampleIndex - airLClick.firstActiveSampleIndex) > 350)
        #expect((airLClick.lastActiveSampleIndex - airLClick.firstActiveSampleIndex) <= 480)
        #expect((airRClick.lastActiveSampleIndex - airRClick.firstActiveSampleIndex) > 350)
        #expect((airRClick.lastActiveSampleIndex - airRClick.firstActiveSampleIndex) <= 480)

        // Expected energy center of the 10 ms symmetric Hann-windowed click is clickTargetServerTimeNs + 5.0 ms
        let expectedCenterServerTimeNs = clickTargetServerTimeNs + 5_000_000

        func localTimeNs(forSampleIndex idx: Double) -> UInt64 {
            let offsetNs = Int64((idx * 1_000_000_000.0 / sampleRate).rounded())
            return MonotonicClock.addingSignedOffset(renderOriginLocalTimeNs, offsetNs: offsetNs)
        }

        let masterClickLocalNs = localTimeNs(forSampleIndex: masterClick.energyCenterSampleIndex)
        let airLClickLocalNs = localTimeNs(forSampleIndex: airLClick.energyCenterSampleIndex)
        let airRClickLocalNs = localTimeNs(forSampleIndex: airRClick.energyCenterSampleIndex)

        // Convert each client's detected local click time using the exact clock offset active
        // when that click block was rendered (immune to subsequent background SNTP ticks):
        // must match the target server timestamp to sub-millisecond precision!
        let airLClickBlock = min(
            airLBlockOffsetsNs.count - 1,
            max(0, Int(airLClick.energyCenterSampleIndex) / halBlockFrames)
        )
        let airRClickBlock = min(
            airRBlockOffsetsNs.count - 1,
            max(0, Int(airRClick.energyCenterSampleIndex) / halBlockFrames)
        )
        let airLClickServerNs = MonotonicClock.addingSignedOffset(
            airLClickLocalNs,
            offsetNs: airLBlockOffsetsNs[airLClickBlock]
        )
        let airRClickServerNs = MonotonicClock.addingSignedOffset(
            airRClickLocalNs,
            offsetNs: airRBlockOffsetsNs[airRClickBlock]
        )

        let masterServerErrorNs = abs(MonotonicClock.signedDiff(masterClickLocalNs, expectedCenterServerTimeNs))
        let airLServerErrorNs = abs(MonotonicClock.signedDiff(airLClickServerNs, expectedCenterServerTimeNs))
        let airRServerErrorNs = abs(MonotonicClock.signedDiff(airRClickServerNs, expectedCenterServerTimeNs))

        #expect(masterServerErrorNs < 500_000) // < 0.5 ms
        #expect(airLServerErrorNs < 500_000) // < 0.5 ms
        #expect(airRServerErrorNs < 500_000) // < 0.5 ms

        // In shared physical (wall-clock) localhost time, all 3 speakers fire synchronously (< 5 ms)
        let airLPhysicalSkewNs = abs(MonotonicClock.signedDiff(airLClickLocalNs, masterClickLocalNs))
        let airRPhysicalSkewNs = abs(MonotonicClock.signedDiff(airRClickLocalNs, masterClickLocalNs))
        let interAirSkewNs = abs(MonotonicClock.signedDiff(airLClickLocalNs, airRClickLocalNs))

        #expect(airLPhysicalSkewNs < 5_000_000)
        #expect(airRPhysicalSkewNs < 5_000_000)
        #expect(interAirSkewNs < 5_000_000)

        // Verify strict silence before (click - 25 ms ... click - 10 ms) and after (click + 10 ms ... click + 25 ms)
        func expectSilenceAround(click: ClickMeasurement, in samples: [Float]) {
            let preStart = max(0, click.firstActiveSampleIndex - Int(0.025 * sampleRate))
            let preEnd = max(preStart, click.firstActiveSampleIndex - Int(0.010 * sampleRate))
            let postStart = min(samples.count, click.lastActiveSampleIndex + Int(0.010 * sampleRate))
            let postEnd = min(samples.count, click.lastActiveSampleIndex + Int(0.025 * sampleRate))

            for i in preStart..<preEnd {
                #expect(abs(samples[i]) < 1e-3)
            }
            for i in postStart..<postEnd {
                #expect(abs(samples[i]) < 1e-4)
            }
        }

        expectSilenceAround(click: masterClick, in: masterOutL)
        expectSilenceAround(click: airLClick, in: airLOutL)
        expectSilenceAround(click: airRClick, in: airROutL)
    }

    @Test("Live ConfigUpdateMessage over TCP applies masterGainDb, delayOffsetMs shift, and masterMuted cleanly")
    func liveConfigDelayGainAndMutePropagation() async throws {
        let sampleRate = AudioConstants.sampleRate
        let halBlockFrames = 512
        let targetLatencyMs = LatencyMode.music.targetLatencyMs
        let targetLatencyNs = UInt64(targetLatencyMs) * 1_000_000

        let master = PeerIdentity(
            name: "Master Pro",
            deviceClass: .macBookPro,
            modelIdentifier: "Mac16,6",
            isMaster: true
        )
        let air = PeerIdentity(
            name: "Air Speaker",
            deviceClass: .macBookAir,
            modelIdentifier: "Mac15,12",
            isMaster: false
        )

        let ring = JitterRingBuffer()
        let dsp = CrossoverDSP(sampleRate: sampleRate)
        let currentDelayMs = PipelineLockedBox<Double>(0.0)
        let configCount = PipelineLockedBox<Int>(0)
        let receivedChunks = PipelineLockedBox<Int>(0)

        let server = MeshServer()
        let client = MeshClient(localIdentity: air)
        client.autoReconnect = false

        defer {
            client.disconnect()
            server.stop()
        }

        client.onAudioChunk = { chunk in
            ring.enqueue(chunk: chunk)
            receivedChunks.withLock { $0 += 1 }
        }
        client.onConfigUpdate = { cfg in
            dsp.updateConfig(
                cfg.speakerConfig,
                masterGainDb: cfg.masterGainDb,
                masterMuted: cfg.masterMuted,
                localMuted: false
            )
            currentDelayMs.withLock { $0 = cfg.speakerConfig.delayOffsetMs }
            if let clickNs = cfg.testClickServerTimeNs {
                dsp.scheduleTestClick(atServerTimeNs: clickNs)
            }
            configCount.withLock { $0 += 1 }
        }

        let ports = try await server.start(
            masterIdentity: master,
            tcpPort: 0,
            udpPort: 0,
            advertiseBonjour: false
        )
        client.connect(host: "127.0.0.1", port: ports.tcpPort)

        let ready = await waitForCondition(timeoutSeconds: 6.0) {
            client.state == .connected(master) &&
                server.connectedPeers().count == 1 &&
                client.clockSynchronizer.snapshot().isSynced
        }
        #expect(ready)

        // 1. Apply -6 dB masterGainDb + 12 ms delayOffsetMs via ConfigUpdateMessage over TCP
        let delayedConfig = SpeakerConfig(
            role: .full,
            hpfEnabled: false,
            crossoverHz: 140.0,
            gainDb: 0.0,
            delayOffsetMs: 12.0,
            muted: false
        )

        let chunker = PCMChunker(inputSampleRate: sampleRate, outputSampleRate: sampleRate)
        let streamStartHostNs = MonotonicClock.nowNs()
        let firstPlayNs = streamStartHostNs + targetLatencyNs

        // Stream 0.85 s of 1000 Hz stereo tone (amplitude 0.40) followed by 0.26 s silence for click
        let toneCallbacks = 80 // 80 * 512 = 40,960 frames (~853 ms)
        let silenceCallbacks = 25 // 25 * 512 = 12,800 frames (~267 ms)
        var totalFrames = 0
        var totalChunks = 0
        var block = [Float](repeating: 0.0, count: halBlockFrames * 2)

        for cb in 0..<(toneCallbacks + silenceCallbacks) {
            let offsetNs = UInt64((Double(totalFrames) * 1_000_000_000.0 / sampleRate).rounded())
            let hostNs = streamStartHostNs + offsetNs
            if cb < toneCallbacks {
                for f in 0..<halBlockFrames {
                    let t = Double(totalFrames + f) / sampleRate
                    let s = Float(0.40 * sin(2.0 * Double.pi * 1000.0 * t))
                    block[f * 2] = s
                    block[f * 2 + 1] = s
                }
            } else {
                for i in 0..<block.count { block[i] = 0.0 }
            }
            totalFrames += halBlockFrames

            let packets = chunker.processInterleaved(
                block,
                channels: 2,
                inputHostTimeNs: hostNs,
                targetLatencyNs: targetLatencyNs
            )
            for p in packets {
                server.broadcastAudio(p)
                totalChunks += 1
            }
            if cb % 2 == 0 {
                try await Task.sleep(nanoseconds: 4_000_000)
            }
        }

        let silenceStartServerNs = firstPlayNs
            + UInt64((Double(toneCallbacks * halBlockFrames) * 1_000_000_000.0 / sampleRate).rounded())
        let clickTargetServerNs = silenceStartServerNs + 80_000_000

        server.broadcastConfigs([
            air.id: ConfigUpdateMessage(
                speakerConfig: delayedConfig,
                masterGainDb: -6.0,
                masterMuted: false,
                targetLatencyMs: targetLatencyMs,
                testClickServerTimeNs: clickTargetServerNs
            )
        ])

        let delivered = await waitForCondition(timeoutSeconds: 6.0) {
            receivedChunks.current == totalChunks && configCount.current == 1
        }
        #expect(delivered)
        #expect(abs(currentDelayMs.current - 12.0) < 1e-6)

        // Render through tone + click with +12 ms delayOffsetMs
        let renderOriginNs = firstPlayNs + 30_000_000
        let totalRenderBlocks = 98 // 98 * 512 = 50,176 frames (~1.045 s)
        var outL: [Float] = []
        var outR: [Float] = []
        var offsetsNs: [Int64] = []
        outL.reserveCapacity(totalRenderBlocks * halBlockFrames)
        outR.reserveCapacity(totalRenderBlocks * halBlockFrames)
        offsetsNs.reserveCapacity(totalRenderBlocks)

        for b in 0..<totalRenderBlocks {
            let blockLocalNs = renderOriginNs
                + UInt64((Double(b * halBlockFrames) * 1_000_000_000.0 / sampleRate).rounded())
            let srvNs = renderBlock(
                ringBuffer: ring,
                dsp: dsp,
                clockSynchronizer: client.clockSynchronizer,
                localHostTimeNs: blockLocalNs,
                frameCount: halBlockFrames,
                delayOffsetMs: currentDelayMs.current,
                intoLeft: &outL,
                intoRight: &outR
            )
            offsetsNs.append(MonotonicClock.signedDiff(srvNs, blockLocalNs))
        }

        // Verify -6 dB gain applied to 0.40 tone -> ~0.2005
        let toneMag = toneMagnitude(samples: outL[9_600..<33_600], frequencyHz: 1000.0)
        #expect(toneMag > 0.18 && toneMag < 0.22)

        // Verify click was shifted by +12 ms (+5 ms Hann center = +17 ms from clickTargetServerNs)
        let expectedClickSample = Double(
            MonotonicClock.signedDiff(clickTargetServerNs + 12_000_000, renderOriginNs)
        ) * sampleRate / 1_000_000_000.0
        let sStart = max(0, Int((expectedClickSample - 0.040 * sampleRate).rounded()))
        let sEnd = min(outL.count, Int((expectedClickSample + 0.040 * sampleRate).rounded()))
        let click = try #require(measureCalibrationClick(in: outL, searchRange: sStart..<sEnd))

        // -6 dB scales the 0.6 peak click to ~0.30
        #expect(click.peakAmplitude > 0.25 && click.peakAmplitude < 0.35)

        let clickBlock = min(offsetsNs.count - 1, max(0, Int(click.energyCenterSampleIndex) / halBlockFrames))
        let clickLocalNs = MonotonicClock.addingSignedOffset(
            renderOriginNs,
            offsetNs: Int64((click.energyCenterSampleIndex * 1_000_000_000.0 / sampleRate).rounded())
        )
        let clickServerNs = MonotonicClock.addingSignedOffset(clickLocalNs, offsetNs: offsetsNs[clickBlock])
        let expectedShiftedCenterNs = clickTargetServerNs + 12_000_000 + 5_000_000
        #expect(abs(MonotonicClock.signedDiff(clickServerNs, expectedShiftedCenterNs)) < 500_000)

        // 2. Send masterMuted = true + new calibration click over TCP -> verify ramp to silence & click suppression
        let mutedClickNs = renderOriginNs + 2_000_000_000
        server.broadcastConfigs([
            air.id: ConfigUpdateMessage(
                speakerConfig: delayedConfig,
                masterGainDb: 0.0,
                masterMuted: true,
                targetLatencyMs: targetLatencyMs,
                testClickServerTimeNs: mutedClickNs
            )
        ])
        let mutedApplied = await waitForCondition(timeoutSeconds: 5.0) {
            configCount.current == 2
        }
        #expect(mutedApplied)

        var mutedL = [Float](repeating: 0.5, count: 2048)
        var mutedR = [Float](repeating: 0.5, count: 2048)
        mutedL.withUnsafeMutableBufferPointer { lBuf in
            mutedR.withUnsafeMutableBufferPointer { rBuf in
                guard let lPtr = lBuf.baseAddress, let rPtr = rBuf.baseAddress else { return }
                dsp.process(
                    left: lPtr,
                    right: rPtr,
                    frameCount: 2048,
                    bufferStartServerTimeNs: mutedClickNs - 5_000_000
                )
            }
        }
        // After ~10 ms mute ramp (480 samples), output and suppressed click must be strictly silent
        for i in 1024..<2048 {
            #expect(abs(mutedL[i]) < 1e-4)
            #expect(abs(mutedR[i]) < 1e-4)
        }
    }

    @Test("Full 2.1 AAC-LC 256 kbps E2E pipeline: PCMChunker -> AACEncoder -> MeshServer -> 2 MeshClients -> AACDecoder -> JitterRingBuffer + CrossoverDSP + Master PCM vs Air AAC burst alignment")
    func full21AACEndToEndPipelineAndBurstAlignment() async throws {
        let previousFileLogging = MeshLogger.shared.fileLoggingEnabled
        MeshLogger.shared.fileLoggingEnabled = false
        defer {
            MeshLogger.shared.fileLoggingEnabled = previousFileLogging
        }

        let sampleRate = AudioConstants.sampleRate // 48_000 Hz
        let halBlockFrames = 512
        let targetLatencyMs = LatencyMode.music.targetLatencyMs // 350 ms
        let targetLatencyNs = UInt64(targetLatencyMs) * 1_000_000
        let crossoverHz = AudioConstants.defaultCrossoverHz // 140 Hz

        // 1. Define 1 MacBook Pro Master + 2 MacBook Air Clients
        let masterPro = PeerIdentity(
            name: "MacBook Pro Master AAC",
            deviceClass: .macBookPro,
            modelIdentifier: "Mac16,6",
            isMaster: true
        )
        let airL = PeerIdentity(
            name: "MacBook Air Left AAC",
            deviceClass: .macBookAir,
            modelIdentifier: "Mac15,12",
            isMaster: false
        )
        let airR = PeerIdentity(
            name: "MacBook Air Right AAC",
            deviceClass: .macBookAir,
            modelIdentifier: "Mac15,13",
            isMaster: false
        )

        // 2. Plan 2.1 roles via AutoLayoutPlanner
        let plannedConfigs = AutoLayoutPlanner.plan(
            peers: [masterPro, airL, airR],
            masterBroadcastOnly: false,
            crossoverHz: crossoverHz,
            preset: .auto
        )

        let masterConfig = try #require(plannedConfigs[masterPro.id])
        let airLConfig = try #require(plannedConfigs[airL.id])
        let airRConfig = try #require(plannedConfigs[airR.id])

        #expect(masterConfig.role == .subCenter)
        #expect(airLConfig.role == .left)
        #expect(airLConfig.hpfEnabled == true)
        #expect(airRConfig.role == .right)
        #expect(airRConfig.hpfEnabled == true)

        // 3. Master raw PCM pipeline + AACEncoder (256 kbps, 2 packets = 42.67 ms/batch)
        //    and per-client AACDecoder -> JitterRingBuffer -> CrossoverDSP
        let masterRing = JitterRingBuffer()
        let masterDSP = CrossoverDSP(sampleRate: sampleRate)
        masterDSP.updateConfig(masterConfig, masterGainDb: 0.0, masterMuted: false, localMuted: false)

        let encoder = try AACEncoder(bitrate: 256_000, packetsPerBatch: 2)
        let airLDecoder = try AACDecoder()
        let airRDecoder = try AACDecoder()

        let airLRing = JitterRingBuffer()
        let airLDSP = CrossoverDSP(sampleRate: sampleRate)

        let airRRing = JitterRingBuffer()
        let airRDSP = CrossoverDSP(sampleRate: sampleRate)

        // 4. Start real MeshServer + 2 simultaneous MeshClients over localhost TCP + UDP clock sync
        let server = MeshServer()
        let clientAirL = MeshClient(localIdentity: airL)
        let clientAirR = MeshClient(localIdentity: airR)
        clientAirL.autoReconnect = false
        clientAirR.autoReconnect = false

        defer {
            clientAirL.disconnect()
            clientAirR.disconnect()
            server.stop()
        }

        let airLBatchesReceived = PipelineLockedBox<Int>(0)
        let airRBatchesReceived = PipelineLockedBox<Int>(0)
        let airLDecodeErrors = PipelineLockedBox<Int>(0)
        let airRDecodeErrors = PipelineLockedBox<Int>(0)
        let airLConfigsReceived = PipelineLockedBox<Int>(0)
        let airRConfigsReceived = PipelineLockedBox<Int>(0)

        clientAirL.onEncodedAudioChunk = { encodedPacket in
            do {
                let decodedChunks = try airLDecoder.decode(packet: encodedPacket)
                for chunk in decodedChunks {
                    airLRing.enqueue(chunk: chunk)
                }
            } catch {
                airLDecodeErrors.withLock { $0 += 1 }
            }
            airLBatchesReceived.withLock { $0 += 1 }
        }

        clientAirR.onEncodedAudioChunk = { encodedPacket in
            do {
                let decodedChunks = try airRDecoder.decode(packet: encodedPacket)
                for chunk in decodedChunks {
                    airRRing.enqueue(chunk: chunk)
                }
            } catch {
                airRDecodeErrors.withLock { $0 += 1 }
            }
            airRBatchesReceived.withLock { $0 += 1 }
        }

        clientAirL.onConfigUpdate = { configMsg in
            airLDSP.updateConfig(
                configMsg.speakerConfig,
                masterGainDb: configMsg.masterGainDb,
                masterMuted: configMsg.masterMuted,
                localMuted: false
            )
            airLConfigsReceived.withLock { $0 += 1 }
        }

        clientAirR.onConfigUpdate = { configMsg in
            airRDSP.updateConfig(
                configMsg.speakerConfig,
                masterGainDb: configMsg.masterGainDb,
                masterMuted: configMsg.masterMuted,
                localMuted: false
            )
            airRConfigsReceived.withLock { $0 += 1 }
        }

        let ports = try await server.start(
            masterIdentity: masterPro,
            tcpPort: 0,
            udpPort: 0,
            advertiseBonjour: false
        )

        clientAirL.connect(host: "127.0.0.1", port: ports.tcpPort)
        clientAirR.connect(host: "127.0.0.1", port: ports.tcpPort)

        let bothConnected = await waitForCondition(timeoutSeconds: 5.0) {
            clientAirL.state == .connected(masterPro) &&
                clientAirR.state == .connected(masterPro) &&
                server.connectedPeers().count == 2
        }
        #expect(bothConnected)

        let bothClocksLocked = await waitForCondition(timeoutSeconds: 6.0) {
            clientAirL.clockSynchronizer.snapshot().isSynced &&
                clientAirR.clockSynchronizer.snapshot().isSynced
        }
        #expect(bothClocksLocked)

        let snapL = clientAirL.clockSynchronizer.snapshot()
        let snapR = clientAirR.clockSynchronizer.snapshot()
        #expect(abs(snapL.offsetNs) < 5_000_000)
        #expect(abs(snapR.offsetNs) < 5_000_000)

        // Push 2.1 configs with AudioCodecMode.aac256
        server.broadcastConfigs([
            airL.id: ConfigUpdateMessage(
                speakerConfig: airLConfig,
                masterGainDb: 0.0,
                masterMuted: false,
                targetLatencyMs: targetLatencyMs,
                audioCodec: .aac256
            ),
            airR.id: ConfigUpdateMessage(
                speakerConfig: airRConfig,
                masterGainDb: 0.0,
                masterMuted: false,
                targetLatencyMs: targetLatencyMs,
                audioCodec: .aac256
            )
        ])

        let configsApplied = await waitForCondition(timeoutSeconds: 5.0) {
            airLConfigsReceived.current == 1 && airRConfigsReceived.current == 1
        }
        #expect(configsApplied)

        // 5. Phase 1: Stream 1.664 s of 48 kHz multi-tone stereo audio:
        //    50 Hz bass in L+R (0.30) + 1000 Hz in L (0.30) + 2000 Hz in R (0.30)
        let chunker = PCMChunker(inputSampleRate: sampleRate, outputSampleRate: sampleRate)
        let streamStartHostTimeNs = MonotonicClock.nowNs()
        let firstPlayTimeNs = streamStartHostTimeNs + targetLatencyNs

        let phase1Callbacks = 156 // 156 * 512 = 79,872 frames = 1.664 s
        var totalInputFrames = 0
        var totalBatchesEmitted = 0

        let bassAmp = 0.30
        let leftToneAmp = 0.30
        let rightToneAmp = 0.30

        var interleavedBlock = [Float](repeating: 0.0, count: halBlockFrames * 2)
        for cb in 0..<phase1Callbacks {
            let blockOffsetNs = UInt64((Double(totalInputFrames) * 1_000_000_000.0 / sampleRate).rounded())
            let blockHostTimeNs = streamStartHostTimeNs + blockOffsetNs

            for f in 0..<halBlockFrames {
                let t = Double(totalInputFrames + f) / sampleRate
                let bass = bassAmp * sin(2.0 * Double.pi * 50.0 * t)
                let toneL = leftToneAmp * sin(2.0 * Double.pi * 1000.0 * t)
                let toneR = rightToneAmp * sin(2.0 * Double.pi * 2000.0 * t)
                interleavedBlock[f * 2] = Float(bass + toneL)
                interleavedBlock[f * 2 + 1] = Float(bass + toneR)
            }
            totalInputFrames += halBlockFrames

            let pcmPackets = chunker.processInterleaved(
                interleavedBlock,
                channels: 2,
                inputHostTimeNs: blockHostTimeNs,
                targetLatencyNs: targetLatencyNs
            )
            for pcmPacket in pcmPackets {
                // Master plays raw un-encoded PCM directly
                masterRing.enqueue(chunk: pcmPacket)
                // Remote Airs receive AAC-LC 256 kbps 2-packet (42.67 ms) batches
                let encodedBatches = try encoder.encode(chunk: pcmPacket)
                for batch in encodedBatches {
                    server.broadcastEncodedAudio(batch)
                    totalBatchesEmitted += 1
                }
            }

            if cb % 2 == 0 {
                try await Task.sleep(nanoseconds: 4_000_000)
            }
        }

        let phase1Delivered = await waitForCondition(timeoutSeconds: 6.0) {
            airLBatchesReceived.current == totalBatchesEmitted &&
                airRBatchesReceived.current == totalBatchesEmitted
        }
        #expect(phase1Delivered)
        #expect(totalBatchesEmitted >= 35)
        #expect(airLDecodeErrors.current == 0)
        #expect(airRDecodeErrors.current == 0)
        #expect(server.droppedAudioChunkCount(for: airL.id) == 0)
        #expect(server.droppedAudioChunkCount(for: airR.id) == 0)

        // Wait for server send completions to settle before reading final wire byte diagnostics
        let sendsSettled = await waitForCondition(timeoutSeconds: 2.0) {
            let dL = server.networkDiagnostics(for: airL.id)
            let dR = server.networkDiagnostics(for: airR.id)
            return dL?.inFlightChunks == 0 && dR?.inFlightChunks == 0
        }
        #expect(sendsSettled)

        // Verify peer network diagnostics and AAC wire throughput (< 360 kbps vs 1536 kbps raw PCM)
        let diagnostics = server.peerNetworkDiagnostics()
        let diagL = try #require(diagnostics[airL.id])
        let diagR = try #require(diagnostics[airR.id])
        let singleDiagL = try #require(server.networkDiagnostics(for: airL.id))
        let singleDiagR = try #require(server.networkDiagnostics(for: airR.id))
        #expect(singleDiagL.peerId == airL.id)
        #expect(singleDiagR.peerId == airR.id)
        #expect(singleDiagL.interfaceLabel == diagL.interfaceLabel)
        #expect(singleDiagR.interfaceLabel == diagR.interfaceLabel)
        #expect(singleDiagL.remoteEndpoint == diagL.remoteEndpoint)
        #expect(singleDiagR.remoteEndpoint == diagR.remoteEndpoint)
        #expect(singleDiagL.bytesSent >= diagL.bytesSent)
        #expect(singleDiagR.bytesSent >= diagR.bytesSent)

        #expect(diagL.bytesSent > 0)
        #expect(diagR.bytesSent > 0)
        #expect(diagL.droppedChunks == 0)
        #expect(diagR.droppedChunks == 0)

        let validInterfaces: Set<String> = ["AWDL", "Wi-Fi", "Ethernet", "Local", "Other"]
        #expect(validInterfaces.contains(diagL.interfaceLabel))
        #expect(validInterfaces.contains(diagR.interfaceLabel))
        #expect(diagL.interfaceLabel == "Local")
        #expect(diagR.interfaceLabel == "Local")
        #expect(!diagL.remoteEndpoint.isEmpty)
        #expect(!diagR.remoteEndpoint.isEmpty)
        #expect(clientAirL.currentInterfaceLabel() == "Local")
        #expect(clientAirR.currentInterfaceLabel() == "Local")

        let phase1StreamDurationSec = Double(phase1Callbacks * halBlockFrames) / sampleRate
        let wireKbpsL = (Double(diagL.bytesSent) * 8.0) / phase1StreamDurationSec / 1000.0
        let wireKbpsR = (Double(diagR.bytesSent) * 8.0) / phase1StreamDurationSec / 1000.0
        #expect(wireKbpsL > 30.0 && wireKbpsL < 360.0)
        #expect(wireKbpsR > 30.0 && wireKbpsR < 360.0)

        // 6. Render Phase 1 across Master (raw PCM) + Air L & Air R (AAC-decoded)
        let renderOriginLocalTimeNs = firstPlayTimeNs + 20_000_000
        let phase1RenderBlocks = 135 // 135 * 512 = 69,120 frames = 1.440 s (ends at 1.460 s)

        var masterOutL: [Float] = []
        var masterOutR: [Float] = []
        var airLOutL: [Float] = []
        var airLOutR: [Float] = []
        var airROutL: [Float] = []
        var airROutR: [Float] = []

        let reserveFrames = (phase1RenderBlocks + 64) * halBlockFrames
        masterOutL.reserveCapacity(reserveFrames)
        masterOutR.reserveCapacity(reserveFrames)
        airLOutL.reserveCapacity(reserveFrames)
        airLOutR.reserveCapacity(reserveFrames)
        airROutL.reserveCapacity(reserveFrames)
        airROutR.reserveCapacity(reserveFrames)

        var airLBlockOffsetsNs: [Int64] = []
        var airRBlockOffsetsNs: [Int64] = []
        airLBlockOffsetsNs.reserveCapacity(phase1RenderBlocks + 64)
        airRBlockOffsetsNs.reserveCapacity(phase1RenderBlocks + 64)

        var renderedBlocks = 0
        for _ in 0..<phase1RenderBlocks {
            let blockTimeNs = renderOriginLocalTimeNs
                + UInt64((Double(renderedBlocks * halBlockFrames) * 1_000_000_000.0 / sampleRate).rounded())

            renderBlock(
                ringBuffer: masterRing,
                dsp: masterDSP,
                clockSynchronizer: nil,
                localHostTimeNs: blockTimeNs,
                frameCount: halBlockFrames,
                intoLeft: &masterOutL,
                intoRight: &masterOutR
            )
            let airLServerNs = renderBlock(
                ringBuffer: airLRing,
                dsp: airLDSP,
                clockSynchronizer: clientAirL.clockSynchronizer,
                localHostTimeNs: blockTimeNs,
                frameCount: halBlockFrames,
                intoLeft: &airLOutL,
                intoRight: &airLOutR
            )
            let airRServerNs = renderBlock(
                ringBuffer: airRRing,
                dsp: airRDSP,
                clockSynchronizer: clientAirR.clockSynchronizer,
                localHostTimeNs: blockTimeNs,
                frameCount: halBlockFrames,
                intoLeft: &airROutL,
                intoRight: &airROutR
            )
            airLBlockOffsetsNs.append(MonotonicClock.signedDiff(airLServerNs, blockTimeNs))
            airRBlockOffsetsNs.append(MonotonicClock.signedDiff(airRServerNs, blockTimeNs))

            renderedBlocks += 1
        }

        // Verify 0 underruns and 0 resyncs across all 3 pipelines
        #expect(masterRing.telemetry().underrunCount == 0)
        #expect(airLRing.telemetry().underrunCount == 0)
        #expect(airRRing.telemetry().underrunCount == 0)
        #expect(masterRing.telemetry().resyncCount == 0)
        #expect(airLRing.telemetry().resyncCount == 0)
        #expect(airRRing.telemetry().resyncCount == 0)

        // Analyze 1.000 s steady-state window [250 ms ... 1250 ms]
        let analysisStart = 12_000
        let analysisLength = 48_000
        let analysisRange = analysisStart..<(analysisStart + analysisLength)

        let airL50 = toneMagnitude(samples: airLOutL[analysisRange], frequencyHz: 50.0)
        let airL1000 = toneMagnitude(samples: airLOutL[analysisRange], frequencyHz: 1000.0)
        let airL2000 = toneMagnitude(samples: airLOutL[analysisRange], frequencyHz: 2000.0)

        let airR50 = toneMagnitude(samples: airROutL[analysisRange], frequencyHz: 50.0)
        let airR1000 = toneMagnitude(samples: airROutL[analysisRange], frequencyHz: 1000.0)
        let airR2000 = toneMagnitude(samples: airROutL[analysisRange], frequencyHz: 2000.0)

        let master50 = toneMagnitude(samples: masterOutL[analysisRange], frequencyHz: 50.0)

        // Air L (.left + 140 Hz LR4 HPF): strong 1000 Hz, >24 dB bass cut (ratio < 0.063), rejects 2000 Hz R
        #expect(airL1000 > 0.24 && airL1000 < 0.34)
        #expect(airL50 < 0.018)
        #expect(airL50 / airL1000 < 0.06) // > 24.4 dB bass attenuation
        #expect(airL2000 < 0.01)

        // Air R (.right + 140 Hz LR4 HPF): strong 2000 Hz, >24 dB bass cut (ratio < 0.063), rejects 1000 Hz L
        #expect(airR2000 > 0.24 && airR2000 < 0.34)
        #expect(airR50 < 0.018)
        #expect(airR50 / airR2000 < 0.06) // > 24.4 dB bass attenuation
        #expect(airR1000 < 0.01)

        // Master (.subCenter): strong 50 Hz bass
        #expect(master50 > 0.24 && master50 < 0.34)
        #expect(master50 > airL50 * 15.0)
        #expect(master50 > airR50 * 15.0)

        // 7. Phase 2: Inject a 10 ms 1000 Hz Hann-windowed burst into PCMChunker after 180 ms of silence
        //    and empirically verify Master raw-PCM output vs Air L AAC-decoded output align within < 2.5 ms!
        let phase2StartFrame = totalInputFrames
        let burstCenterFrame = phase2StartFrame + Int(0.185 * sampleRate) // 185 ms into Phase 2
        let burstHalfFrames = Int(0.005 * sampleRate) // 5 ms half-width -> 10 ms total duration
        let burstStartFrame = burstCenterFrame - burstHalfFrames
        let burstEndFrame = burstCenterFrame + burstHalfFrames
        let burstLength = burstEndFrame - burstStartFrame

        let phase2Callbacks = 48 // 48 * 512 = 24,576 frames = 512 ms (plenty of trailing silence to flush AAC priming)
        for cb in 0..<phase2Callbacks {
            let blockOffsetNs = UInt64((Double(totalInputFrames) * 1_000_000_000.0 / sampleRate).rounded())
            let blockHostTimeNs = streamStartHostTimeNs + blockOffsetNs

            for f in 0..<halBlockFrames {
                let globalFrame = totalInputFrames + f
                let sample: Float
                if globalFrame >= burstStartFrame && globalFrame < burstEndFrame {
                    let phaseIdx = Double(globalFrame - burstStartFrame) / Double(burstLength - 1)
                    let hann = 0.5 * (1.0 - cos(2.0 * Double.pi * phaseIdx))
                    let carrier = cos(2.0 * Double.pi * 1000.0 * Double(globalFrame - burstCenterFrame) / sampleRate)
                    sample = Float(0.8 * hann * carrier)
                } else {
                    sample = 0.0
                }
                interleavedBlock[f * 2] = sample
                interleavedBlock[f * 2 + 1] = sample
            }
            totalInputFrames += halBlockFrames

            let pcmPackets = chunker.processInterleaved(
                interleavedBlock,
                channels: 2,
                inputHostTimeNs: blockHostTimeNs,
                targetLatencyNs: targetLatencyNs
            )
            for pcmPacket in pcmPackets {
                masterRing.enqueue(chunk: pcmPacket)
                let encodedBatches = try encoder.encode(chunk: pcmPacket)
                for batch in encodedBatches {
                    server.broadcastEncodedAudio(batch)
                    totalBatchesEmitted += 1
                }
            }

            if cb % 2 == 0 {
                try await Task.sleep(nanoseconds: 4_000_000)
            }
        }

        let phase2Delivered = await waitForCondition(timeoutSeconds: 6.0) {
            airLBatchesReceived.current == totalBatchesEmitted &&
                airRBatchesReceived.current == totalBatchesEmitted
        }
        #expect(phase2Delivered)
        #expect(airLDecodeErrors.current == 0)
        #expect(airRDecodeErrors.current == 0)
        #expect(server.droppedAudioChunkCount(for: airL.id) == 0)
        #expect(server.droppedAudioChunkCount(for: airR.id) == 0)

        // Continue rendering seamlessly through the burst window (ends at ~1.993 s < 2.089 s decoded tail)
        let phase2RenderBlocks = 50
        for _ in 0..<phase2RenderBlocks {
            let blockTimeNs = renderOriginLocalTimeNs
                + UInt64((Double(renderedBlocks * halBlockFrames) * 1_000_000_000.0 / sampleRate).rounded())

            renderBlock(
                ringBuffer: masterRing,
                dsp: masterDSP,
                clockSynchronizer: nil,
                localHostTimeNs: blockTimeNs,
                frameCount: halBlockFrames,
                intoLeft: &masterOutL,
                intoRight: &masterOutR
            )
            let airLServerNs = renderBlock(
                ringBuffer: airLRing,
                dsp: airLDSP,
                clockSynchronizer: clientAirL.clockSynchronizer,
                localHostTimeNs: blockTimeNs,
                frameCount: halBlockFrames,
                intoLeft: &airLOutL,
                intoRight: &airLOutR
            )
            let airRServerNs = renderBlock(
                ringBuffer: airRRing,
                dsp: airRDSP,
                clockSynchronizer: clientAirR.clockSynchronizer,
                localHostTimeNs: blockTimeNs,
                frameCount: halBlockFrames,
                intoLeft: &airROutL,
                intoRight: &airROutR
            )
            airLBlockOffsetsNs.append(MonotonicClock.signedDiff(airLServerNs, blockTimeNs))
            airRBlockOffsetsNs.append(MonotonicClock.signedDiff(airRServerNs, blockTimeNs))

            renderedBlocks += 1
        }

        // Confirm zero underruns and zero resyncs across the entire ~2.0 s continuous AAC stream
        #expect(masterRing.telemetry().underrunCount == 0)
        #expect(airLRing.telemetry().underrunCount == 0)
        #expect(airRRing.telemetry().underrunCount == 0)
        #expect(masterRing.telemetry().resyncCount == 0)
        #expect(airLRing.telemetry().resyncCount == 0)
        #expect(airRRing.telemetry().resyncCount == 0)

        // Locate the burst in Master raw PCM and Air L / Air R AAC-decoded outputs
        let burstCenterServerTimeNs = firstPlayTimeNs
            + UInt64((Double(burstCenterFrame) * 1_000_000_000.0 / sampleRate).rounded())
        let expectedBurstSample = Double(
            MonotonicClock.signedDiff(burstCenterServerTimeNs, renderOriginLocalTimeNs)
        ) * sampleRate / 1_000_000_000.0

        let burstSearchStart = max(0, Int((expectedBurstSample - 0.040 * sampleRate).rounded()))
        let burstSearchEnd = min(masterOutL.count, Int((expectedBurstSample + 0.040 * sampleRate).rounded()))
        let burstSearchRange = burstSearchStart..<burstSearchEnd

        let masterBurst = try #require(
            measureCalibrationClick(in: masterOutL, searchRange: burstSearchRange, threshold: 0.02)
        )
        let airLBurst = try #require(
            measureCalibrationClick(in: airLOutL, searchRange: burstSearchRange, threshold: 0.02)
        )
        let airRBurst = try #require(
            measureCalibrationClick(in: airROutL, searchRange: burstSearchRange, threshold: 0.02)
        )

        #expect(masterBurst.peakAmplitude > 0.25) // -6 dB mono center of 0.8 burst -> ~0.40
        #expect(airLBurst.peakAmplitude > 0.55)
        #expect(airRBurst.peakAmplitude > 0.55)

        func localTimeNs(forSampleIndex idx: Double) -> UInt64 {
            let offsetNs = Int64((idx * 1_000_000_000.0 / sampleRate).rounded())
            return MonotonicClock.addingSignedOffset(renderOriginLocalTimeNs, offsetNs: offsetNs)
        }

        let masterBurstLocalNs = localTimeNs(forSampleIndex: masterBurst.energyCenterSampleIndex)
        let airLBurstLocalNs = localTimeNs(forSampleIndex: airLBurst.energyCenterSampleIndex)
        let airRBurstLocalNs = localTimeNs(forSampleIndex: airRBurst.energyCenterSampleIndex)

        let airLBurstBlock = min(
            airLBlockOffsetsNs.count - 1,
            max(0, Int(airLBurst.energyCenterSampleIndex) / halBlockFrames)
        )
        let airRBurstBlock = min(
            airRBlockOffsetsNs.count - 1,
            max(0, Int(airRBurst.energyCenterSampleIndex) / halBlockFrames)
        )
        let airLBurstServerNs = MonotonicClock.addingSignedOffset(
            airLBurstLocalNs,
            offsetNs: airLBlockOffsetsNs[airLBurstBlock]
        )
        let airRBurstServerNs = MonotonicClock.addingSignedOffset(
            airRBurstLocalNs,
            offsetNs: airRBlockOffsetsNs[airRBurstBlock]
        )

        // Empirical Master raw PCM vs Air AAC alignment must be < 2.5 ms!
        let masterVsAirLServerSkewNs = abs(MonotonicClock.signedDiff(airLBurstServerNs, masterBurstLocalNs))
        let masterVsAirRServerSkewNs = abs(MonotonicClock.signedDiff(airRBurstServerNs, masterBurstLocalNs))
        let airLVsAirRServerSkewNs = abs(MonotonicClock.signedDiff(airLBurstServerNs, airRBurstServerNs))

        #expect(masterVsAirLServerSkewNs < 2_500_000) // < 2.5 ms
        #expect(masterVsAirRServerSkewNs < 2_500_000) // < 2.5 ms
        #expect(airLVsAirRServerSkewNs < 1_000_000) // < 1.0 ms between Air L & Air R
    }
}
