import Foundation
import Testing
@testable import MeshCore

@Suite("ClockSynchronizer")
struct ClockSynchronizerTests {

    private func makeExchange(
        clientSendNs t1: UInt64,
        trueOffsetNs: Int64,
        forwardDelayNs: UInt64,
        serverProcNs: UInt64,
        backwardDelayNs: UInt64
    ) -> (t1: UInt64, t2: UInt64, t3: UInt64, t4: UInt64) {
        let t2 = MonotonicClock.addingSignedOffset(t1 + forwardDelayNs, offsetNs: trueOffsetNs)
        let t3 = t2 + serverProcNs
        let t4 = t1 + forwardDelayNs + serverProcNs + backwardDelayNs
        return (t1, t2, t3, t4)
    }

    @Test("Exact offset when client uptime < server uptime (positive offset)")
    func positiveOffsetWhenClientUptimeLessThanServer() {
        let sync = ClockSynchronizer()
        let clientBase: UInt64 = 5 * 3_600 * 1_000_000_000 // 5 hours
        let trueOffsetNs: Int64 = 72 * 3_600 * 1_000_000_000 // server is +72 hours ahead

        for i in 0..<8 {
            let ex = makeExchange(
                clientSendNs: clientBase + UInt64(i) * 500_000_000,
                trueOffsetNs: trueOffsetNs,
                forwardDelayNs: 2_000_000,
                serverProcNs: 100_000,
                backwardDelayNs: 2_000_000
            )
            sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
        }

        let snap = sync.snapshot()
        #expect(snap.isSynced == true)
        #expect(snap.sampleCount == 8)
        #expect(snap.offsetNs == trueOffsetNs)
        #expect(abs(snap.estimatedRttMs - 4.0) < 0.01)

        let localTime: UInt64 = clientBase + 10_000_000_000
        let serverTime = sync.localToServerTimeNs(localTime)
        #expect(serverTime == localTime + UInt64(trueOffsetNs))
        #expect(sync.serverToLocalTimeNs(serverTime) == localTime)
    }

    @Test("Exact offset when client uptime > server uptime (negative offset)")
    func negativeOffsetWhenClientUptimeGreaterThanServer() {
        let sync = ClockSynchronizer()
        let clientBase: UInt64 = 200 * 3_600 * 1_000_000_000 // 200 hours
        let trueOffsetNs: Int64 = -(195 * 3_600 * 1_000_000_000) // server booted 195 hours later

        for i in 0..<8 {
            let ex = makeExchange(
                clientSendNs: clientBase + UInt64(i) * 500_000_000,
                trueOffsetNs: trueOffsetNs,
                forwardDelayNs: 1_500_000,
                serverProcNs: 50_000,
                backwardDelayNs: 1_500_000
            )
            sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
        }

        let snap = sync.snapshot()
        #expect(snap.isSynced == true)
        #expect(snap.offsetNs == trueOffsetNs)
        #expect(abs(snap.estimatedRttMs - 3.0) < 0.01)

        let localTime: UInt64 = clientBase + 1_000_000_000
        let serverTime = sync.localToServerTimeNs(localTime)
        #expect(serverTime == localTime - UInt64(-trueOffsetNs))
        #expect(sync.serverToLocalTimeNs(serverTime) == localTime)

        // Clamping at 0 when local time is smaller than |negative offset|
        #expect(sync.localToServerTimeNs(1_000) == 0)
    }

    @Test("Rejects asymmetric Wi-Fi jitter spikes using lowest-RTT quartile")
    func rejectsWiFiJitterSpikes() {
        let sync = ClockSynchronizer()
        let clientBase: UInt64 = 10_000_000_000_000
        let trueOffsetNs: Int64 = 42_123_456_789

        // Interleave 20 clean ~4 ms RTT samples with 4 asymmetric 15–40 ms spikes
        let spikeDelays: [Int: (fwd: UInt64, bwd: UInt64)] = [
            5: (17_000_000, 2_000_000),   // +15 ms forward spike (RTT 19 ms)
            10: (2_000_000, 27_000_000),  // +25 ms backward spike (RTT 29 ms)
            15: (42_000_000, 2_000_000),  // +40 ms forward spike (RTT 44 ms)
            20: (2_000_000, 32_000_000)   // +30 ms backward spike (RTT 34 ms)
        ]

        for i in 0..<24 {
            let delays = spikeDelays[i] ?? (fwd: 2_000_000, bwd: 2_000_000)
            let ex = makeExchange(
                clientSendNs: clientBase + UInt64(i) * 500_000_000,
                trueOffsetNs: trueOffsetNs,
                forwardDelayNs: delays.fwd,
                serverProcNs: 100_000,
                backwardDelayNs: delays.bwd
            )
            sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
        }

        let snap = sync.snapshot()
        #expect(snap.isSynced == true)
        // 20 clean 4 ms samples + 1 spike at 19 ms (<= 25 ms gate, filtered by quartile);
        // 3 spikes at 29/44/34 ms exceed the 25 ms RTT gate and are rejected before entering `samples`.
        #expect(snap.sampleCount == 21)
        let errorNs = abs(snap.offsetNs - trueOffsetNs)
        #expect(errorNs < 1_000_000) // strictly < 1 ms error despite 15–40 ms asymmetric spikes!
        #expect(abs(snap.estimatedRttMs - 4.0) < 0.5)
        #expect(snap.jitterMs > 0.0)
    }

    @Test("Smooth EMA convergence once synced and immediate snap+reset on >50 ms server jump")
    func smoothConvergenceAndServerJumpReset() {
        let sync = ClockSynchronizer()
        let clientBase: UInt64 = 50_000_000_000_000
        let initialOffset: Int64 = 1_000_000_000

        // Establish initial lock with 4 samples
        for i in 0..<4 {
            let ex = makeExchange(
                clientSendNs: clientBase + UInt64(i) * 500_000_000,
                trueOffsetNs: initialOffset,
                forwardDelayNs: 2_000_000,
                serverProcNs: 100_000,
                backwardDelayNs: 2_000_000
            )
            sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
        }
        #expect(sync.snapshot().isSynced == true)
        #expect(sync.snapshot().offsetNs == initialOffset)

        // Introduce a small 4 ms shift (< 50 ms) with lower RTT so it enters the lowest-RTT quartile.
        // Because we are already synced, EMA (alpha = 0.15) should move gradually rather than snapping.
        let shiftedOffset = initialOffset + 4_000_000
        for i in 4..<12 {
            let ex = makeExchange(
                clientSendNs: clientBase + UInt64(i) * 500_000_000,
                trueOffsetNs: shiftedOffset,
                forwardDelayNs: 1_000_000, // 2 ms RTT < initial 4 ms RTT
                serverProcNs: 100_000,
                backwardDelayNs: 1_000_000
            )
            let snap = sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
            if i == 6 {
                // Once median shifts to shiftedOffset, first EMA step should be partial (~15%), not 100%
                let moved = snap.offsetNs - initialOffset
                #expect(moved > 0 && moved < 4_000_000)
            }
        }
        // After additional samples, it should have moved well toward shiftedOffset
        let afterEma = sync.snapshot()
        #expect(afterEma.offsetNs > initialOffset + 2_000_000)
        #expect(afterEma.offsetNs <= shiftedOffset)

        // Inject an extreme 200 ms asymmetric Wi-Fi spike (offset error = 100 ms, RTT = 204 ms)
        // Must NOT trigger a false server-jump reset!
        let hugeSpike = makeExchange(
            clientSendNs: clientBase + 13 * 500_000_000,
            trueOffsetNs: shiftedOffset,
            forwardDelayNs: 202_000_000,
            serverProcNs: 100_000,
            backwardDelayNs: 2_000_000
        )
        let afterSpike = sync.recordSample(
            t1ClientSendNs: hugeSpike.t1,
            t2ServerRecvNs: hugeSpike.t2,
            t3ServerSendNs: hugeSpike.t3,
            t4ClientRecvNs: hugeSpike.t4
        )
        #expect(afterSpike.isSynced == true)
        #expect(abs(afterSpike.offsetNs - shiftedOffset) < 2_000_000)

        // Now simulate a genuine server restart (+5 seconds jump with normal 4 ms RTT)
        let restartedOffset: Int64 = initialOffset + 5_000_000_000
        let restartEx = makeExchange(
            clientSendNs: clientBase + 14 * 500_000_000,
            trueOffsetNs: restartedOffset,
            forwardDelayNs: 2_000_000,
            serverProcNs: 100_000,
            backwardDelayNs: 2_000_000
        )
        let afterRestart = sync.recordSample(
            t1ClientSendNs: restartEx.t1,
            t2ServerRecvNs: restartEx.t2,
            t3ServerSendNs: restartEx.t3,
            t4ClientRecvNs: restartEx.t4
        )
        #expect(afterRestart.offsetNs == restartedOffset)
        #expect(afterRestart.sampleCount == 1) // window was reset!
    }

    @Test("Ignores corrupted/backwards timestamps and supports reset()")
    func ignoresBackwardsTimestampsAndReset() {
        let sync = ClockSynchronizer()

        // t4 < t1 (backwards client clock)
        sync.recordSample(
            t1ClientSendNs: 5_000,
            t2ServerRecvNs: 6_000,
            t3ServerSendNs: 6_100,
            t4ClientRecvNs: 4_000
        )
        #expect(sync.snapshot().sampleCount == 0)

        // t3 < t2 (backwards server clock)
        sync.recordSample(
            t1ClientSendNs: 5_000,
            t2ServerRecvNs: 6_100,
            t3ServerSendNs: 6_000,
            t4ClientRecvNs: 7_000
        )
        #expect(sync.snapshot().sampleCount == 0)

        // Valid samples then reset
        for i in 0..<5 {
            let t1 = UInt64(10_000_000 + i * 1_000_000)
            sync.recordSample(
                t1ClientSendNs: t1,
                t2ServerRecvNs: t1 + 1_000_000,
                t3ServerSendNs: t1 + 1_100_000,
                t4ClientRecvNs: t1 + 2_100_000
            )
        }
        #expect(sync.snapshot().isSynced == true)

        sync.reset()
        let resetSnap = sync.snapshot()
        #expect(resetSnap.sampleCount == 0)
        #expect(resetSnap.isSynced == false)
        #expect(resetSnap.offsetNs == 0)
    }

    @Test("Rejects physically impossible negative-RTT samples so they cannot hijack lowest-RTT quartile")
    func rejectsNegativeRttSamples() {
        let sync = ClockSynchronizer()
        let clientBase: UInt64 = 100_000_000_000
        let trueOffsetNs: Int64 = 5_000_000_000

        // Lock onto trueOffsetNs with clean 4 ms RTT samples
        for i in 0..<8 {
            let ex = makeExchange(
                clientSendNs: clientBase + UInt64(i) * 500_000_000,
                trueOffsetNs: trueOffsetNs,
                forwardDelayNs: 2_000_000,
                serverProcNs: 100_000,
                backwardDelayNs: 2_000_000
            )
            sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
        }
        #expect(sync.snapshot().sampleCount == 8)
        #expect(sync.snapshot().offsetNs == trueOffsetNs)

        // Inject corrupted exchange where serverProc (20 ms) > clientElapsed (4 ms) -> negative RTT,
        // carrying a wildly wrong +30 ms offset. Must be ignored, NOT given rttNs = 0!
        let bogusT1 = clientBase + 10 * 500_000_000
        let bogusT4 = bogusT1 + 4_000_000
        let bogusT2 = MonotonicClock.addingSignedOffset(bogusT1 + 30_000_000, offsetNs: trueOffsetNs)
        let bogusT3 = bogusT2 + 20_000_000
        let afterBogus = sync.recordSample(
            t1ClientSendNs: bogusT1,
            t2ServerRecvNs: bogusT2,
            t3ServerSendNs: bogusT3,
            t4ClientRecvNs: bogusT4
        )
        #expect(afterBogus.sampleCount == 8)
        #expect(afterBogus.offsetNs == trueOffsetNs)
        #expect(abs(afterBogus.estimatedRttMs - 4.0) < 0.01)
    }

    @Test("Handles large negative offset with server restart jump cleanly")
    func largeNegativeOffsetWithServerRestart() {
        let sync = ClockSynchronizer()
        let oneDayNs: UInt64 = 86_400 * 1_000_000_000
        let clientBase: UInt64 = 100 * oneDayNs
        let initialOffset: Int64 = -Int64(99 * oneDayNs) // server booted 99 days after client

        for i in 0..<6 {
            let ex = makeExchange(
                clientSendNs: clientBase + UInt64(i) * 500_000_000,
                trueOffsetNs: initialOffset,
                forwardDelayNs: 2_000_000,
                serverProcNs: 100_000,
                backwardDelayNs: 2_000_000
            )
            sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
        }
        #expect(sync.snapshot().isSynced == true)
        #expect(sync.snapshot().offsetNs == initialOffset)

        // Server reboots (offset jumps by -2 seconds)
        let rebootedOffset = initialOffset - 2_000_000_000
        let ex = makeExchange(
            clientSendNs: clientBase + 10 * 500_000_000,
            trueOffsetNs: rebootedOffset,
            forwardDelayNs: 2_000_000,
            serverProcNs: 100_000,
            backwardDelayNs: 2_000_000
        )
        let afterReboot = sync.recordSample(
            t1ClientSendNs: ex.t1,
            t2ServerRecvNs: ex.t2,
            t3ServerSendNs: ex.t3,
            t4ClientRecvNs: ex.t4
        )
        #expect(afterReboot.offsetNs == rebootedOffset)
        #expect(afterReboot.sampleCount == 1)
    }

    @Test("Survives prolonged asymmetric Wi-Fi Power-Save RTT storm without clock drift")
    func survivesHotelWiFiPowerSaveStormWithoutClockDrift() {
        let sync = ClockSynchronizer()
        let clientBase: UInt64 = 1_000_000_000_000_000 // ~11.5 days uptime
        let trueOffsetNs: Int64 = -797_605_038_000_000 // -797,605,038 ms (reproducing M5 Air log)

        // 1. Establish clean LAN lock at 6 ms RTT (3 ms fwd + 3 ms bwd).
        for i in 0..<12 {
            let ex = makeExchange(
                clientSendNs: clientBase + UInt64(i) * 500_000_000,
                trueOffsetNs: trueOffsetNs,
                forwardDelayNs: 3_000_000,
                serverProcNs: 100_000,
                backwardDelayNs: 3_000_000
            )
            sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
        }
        let lockedSnap = sync.snapshot()
        #expect(lockedSnap.isSynced == true)
        #expect(lockedSnap.offsetNs == trueOffsetNs)
        #expect(abs(lockedSnap.estimatedRttMs - 6.0) < 0.05)

        // 2. Feed 40 consecutive asymmetric Wi-Fi Power-Save spikes (exceeding 24-sample window!):
        //    RTT = 220...255 ms with +110...+125 ms asymmetric offset bias.
        for j in 0..<40 {
            let rttMs = UInt64(220 + (j * 7) % 36) // 220...255 ms
            // Forward delay dominates so SNTP offset = trueOffset + (fwd - bwd)/2 ≈ trueOffset + 108...126 ms
            let bwdNs: UInt64 = 3_000_000
            let fwdNs: UInt64 = rttMs * 1_000_000 - bwdNs
            let ex = makeExchange(
                clientSendNs: clientBase + UInt64(12 + j) * 500_000_000,
                trueOffsetNs: trueOffsetNs,
                forwardDelayNs: fwdNs,
                serverProcNs: 100_000,
                backwardDelayNs: bwdNs
            )
            let snap = sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
            #expect(snap.isSynced == true)
            #expect(abs(snap.offsetNs - trueOffsetNs) <= 1_000_000)
            #expect(abs(snap.estimatedRttMs - 6.0) < 0.5)
        }

        let afterStorm = sync.snapshot()
        #expect(afterStorm.isSynced == true)
        #expect(abs(afterStorm.offsetNs - trueOffsetNs) <= 1_000_000)
        #expect(abs(afterStorm.estimatedRttMs - 6.0) < 0.5)
        #expect(afterStorm.jitterMs > 20.0)

        // 3. Storm clears: feed clean 6 ms samples with +0.5 ms real crystal drift and verify smooth tracking.
        let driftedOffsetNs = trueOffsetNs + 500_000 // +0.5 ms
        for k in 0..<30 {
            let ex = makeExchange(
                clientSendNs: clientBase + UInt64(52 + k) * 500_000_000,
                trueOffsetNs: driftedOffsetNs,
                forwardDelayNs: 3_000_000,
                serverProcNs: 100_000,
                backwardDelayNs: 3_000_000
            )
            sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
        }

        let recovered = sync.snapshot()
        #expect(recovered.isSynced == true)
        #expect(abs(recovered.offsetNs - driftedOffsetNs) < 150_000) // converged within 0.15 ms of +0.5 ms drift
        #expect(abs(recovered.estimatedRttMs - 6.0) < 0.1)
    }

    @Test("Relaxes baseline after 120 consecutive high-RTT samples on permanent route change")
    func relaxesBaselineAfterPermanentRouteChange() {
        let sync = ClockSynchronizer()
        let clientBase: UInt64 = 50_000_000_000_000
        let initialOffsetNs: Int64 = 2_000_000_000

        // Lock cleanly at 6 ms RTT.
        for i in 0..<8 {
            let ex = makeExchange(
                clientSendNs: clientBase + UInt64(i) * 500_000_000,
                trueOffsetNs: initialOffsetNs,
                forwardDelayNs: 3_000_000,
                serverProcNs: 100_000,
                backwardDelayNs: 3_000_000
            )
            sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
        }
        #expect(sync.snapshot().isSynced == true)
        #expect(abs(sync.snapshot().estimatedRttMs - 6.0) < 0.1)

        // User moves to a permanently higher-RTT link (60 ms symmetric RTT, +2 ms real drift).
        let shiftedOffsetNs = initialOffsetNs + 2_000_000
        let threshold = ClockSynchronizer.maxConsecutiveHighRttRejects

        // First 119 samples are gated out, preserving clean lock.
        for j in 0..<(threshold - 1) {
            let ex = makeExchange(
                clientSendNs: clientBase + UInt64(8 + j) * 500_000_000,
                trueOffsetNs: shiftedOffsetNs,
                forwardDelayNs: 30_000_000,
                serverProcNs: 100_000,
                backwardDelayNs: 30_000_000
            )
            let snap = sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
            #expect(snap.isSynced == true)
            #expect(snap.offsetNs == initialOffsetNs)
            #expect(abs(snap.estimatedRttMs - 6.0) < 0.1)
        }

        // Sample #120 triggers baseline relaxation to 60 ms; EMA smoothly begins tracking without dropping sync.
        let relaxEx = makeExchange(
            clientSendNs: clientBase + UInt64(8 + threshold - 1) * 500_000_000,
            trueOffsetNs: shiftedOffsetNs,
            forwardDelayNs: 30_000_000,
            serverProcNs: 100_000,
            backwardDelayNs: 30_000_000
        )
        let relaxedSnap = sync.recordSample(
            t1ClientSendNs: relaxEx.t1,
            t2ServerRecvNs: relaxEx.t2,
            t3ServerSendNs: relaxEx.t3,
            t4ClientRecvNs: relaxEx.t4
        )
        #expect(relaxedSnap.isSynced == true)
        #expect(abs(relaxedSnap.estimatedRttMs - 60.0) < 0.5)
        // Smooth EMA step (~15% of +2 ms = +0.3 ms), not an abrupt full snap.
        #expect(relaxedSnap.offsetNs > initialOffsetNs)
        #expect(relaxedSnap.offsetNs < shiftedOffsetNs)

        // Subsequent 60 ms samples pass the relaxed gate (max(60*3, 25) = 180 ms) and converge smoothly.
        for k in 0..<24 {
            let ex = makeExchange(
                clientSendNs: clientBase + UInt64(8 + threshold + k) * 500_000_000,
                trueOffsetNs: shiftedOffsetNs,
                forwardDelayNs: 30_000_000,
                serverProcNs: 100_000,
                backwardDelayNs: 30_000_000
            )
            sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
        }
        let adaptedSnap = sync.snapshot()
        #expect(adaptedSnap.isSynced == true)
        #expect(abs(adaptedSnap.estimatedRttMs - 60.0) < 0.5)
        #expect(abs(adaptedSnap.offsetNs - shiftedOffsetNs) < 100_000) // converged within 0.1 ms
    }

    @Test("Clean low-RTT >50 ms server reset triggers jump reset, while 250 ms RTT spike does not")
    func cleanLowRttJumpResetsButHighRttSpikeDoesNot() {
        let sync = ClockSynchronizer()
        let clientBase: UInt64 = 20_000_000_000_000
        let initialOffsetNs: Int64 = 10_000_000_000

        // Lock cleanly at 6 ms RTT.
        for i in 0..<6 {
            let ex = makeExchange(
                clientSendNs: clientBase + UInt64(i) * 500_000_000,
                trueOffsetNs: initialOffsetNs,
                forwardDelayNs: 3_000_000,
                serverProcNs: 100_000,
                backwardDelayNs: 3_000_000
            )
            sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
        }
        #expect(sync.snapshot().isSynced == true)
        #expect(sync.snapshot().offsetNs == initialOffsetNs)

        // Inject a 250 ms RTT spike with +120 ms asymmetric offset bias (fwd = 245 ms, bwd = 5 ms).
        // Must be gated out: NO jump reset, stays synced, offset untouched!
        let spikeEx = makeExchange(
            clientSendNs: clientBase + 10 * 500_000_000,
            trueOffsetNs: initialOffsetNs,
            forwardDelayNs: 245_000_000,
            serverProcNs: 100_000,
            backwardDelayNs: 5_000_000
        )
        let afterSpike = sync.recordSample(
            t1ClientSendNs: spikeEx.t1,
            t2ServerRecvNs: spikeEx.t2,
            t3ServerSendNs: spikeEx.t3,
            t4ClientRecvNs: spikeEx.t4
        )
        #expect(afterSpike.isSynced == true)
        #expect(afterSpike.offsetNs == initialOffsetNs)
        #expect(afterSpike.sampleCount == 6)

        // Now inject a genuine +80 ms server clock reset with clean 6 ms RTT.
        // Passes the RTT gate and triggers immediate jump reset!
        let resetOffsetNs = initialOffsetNs + 80_000_000
        let resetEx = makeExchange(
            clientSendNs: clientBase + 11 * 500_000_000,
            trueOffsetNs: resetOffsetNs,
            forwardDelayNs: 3_000_000,
            serverProcNs: 100_000,
            backwardDelayNs: 3_000_000
        )
        let afterReset = sync.recordSample(
            t1ClientSendNs: resetEx.t1,
            t2ServerRecvNs: resetEx.t2,
            t3ServerSendNs: resetEx.t3,
            t4ClientRecvNs: resetEx.t4
        )
        #expect(afterReset.isSynced == false)
        #expect(afterReset.offsetNs == resetOffsetNs)
        #expect(afterReset.sampleCount == 1)
    }

    @Test("Initial lock during temporary 180 ms burst converges cleanly when 6 ms samples arrive and tightens RTT gate")
    func initialLockDuringHighRttBurstRecoversAndTightensGate() {
        let sync = ClockSynchronizer()
        let clientBase: UInt64 = 30_000_000_000_000
        let trueOffsetNs: Int64 = 5_000_000_000

        // 1. All 4 initial lock samples suffer a temporary 180 ms burst with +30 ms asymmetric bias
        //    (fwd = 120 ms, bwd = 60 ms -> offset = trueOffset + 30 ms).
        for i in 0..<4 {
            let ex = makeExchange(
                clientSendNs: clientBase + UInt64(i) * 200_000_000,
                trueOffsetNs: trueOffsetNs,
                forwardDelayNs: 120_000_000,
                serverProcNs: 100_000,
                backwardDelayNs: 60_000_000
            )
            sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
        }
        let burstLock = sync.snapshot()
        #expect(burstLock.isSynced == true)
        #expect(abs(burstLock.estimatedRttMs - 180.0) < 0.5)
        #expect(abs(burstLock.offsetNs - (trueOffsetNs + 30_000_000)) < 100_000)

        // 2. Burst clears: clean 6 ms samples arrive (<= 180*3 = 540 ms gate).
        //    Lowest-RTT quartile quickly drops estimatedRttMs & baselineMinRttNs to 6 ms,
        //    and EMA converges offset smoothly toward trueOffsetNs.
        for k in 0..<30 {
            let ex = makeExchange(
                clientSendNs: clientBase + UInt64(4 + k) * 500_000_000,
                trueOffsetNs: trueOffsetNs,
                forwardDelayNs: 3_000_000,
                serverProcNs: 100_000,
                backwardDelayNs: 3_000_000
            )
            sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
        }
        let converged = sync.snapshot()
        #expect(converged.isSynced == true)
        #expect(abs(converged.estimatedRttMs - 6.0) < 0.1)
        #expect(abs(converged.offsetNs - trueOffsetNs) < 500_000) // converged within 0.5 ms

        // 3. Verify baselineMinRttNs tightened to 6 ms (gate = 25 ms): a subsequent 200 ms asymmetric
        //    spike must now be gated out instead of entering the window!
        let countBeforeSpike = converged.sampleCount
        let offsetBeforeSpike = converged.offsetNs
        let spike = makeExchange(
            clientSendNs: clientBase + 40 * 500_000_000,
            trueOffsetNs: trueOffsetNs,
            forwardDelayNs: 195_000_000,
            serverProcNs: 100_000,
            backwardDelayNs: 5_000_000
        )
        let afterSpike = sync.recordSample(
            t1ClientSendNs: spike.t1,
            t2ServerRecvNs: spike.t2,
            t3ServerSendNs: spike.t3,
            t4ClientRecvNs: spike.t4
        )
        #expect(afterSpike.isSynced == true)
        #expect(afterSpike.sampleCount == countBeforeSpike)
        #expect(afterSpike.offsetNs == offsetBeforeSpike)
    }

    @Test("Baseline relaxation on #120 with >50 ms asymmetric offset uses smooth EMA instead of snapping")
    func baselineRelaxationWithLargeAsymmetryDoesNotSnap() {
        let sync = ClockSynchronizer()
        let clientBase: UInt64 = 40_000_000_000_000
        let initialOffsetNs: Int64 = 3_000_000_000

        // Lock cleanly at 6 ms RTT.
        for i in 0..<8 {
            let ex = makeExchange(
                clientSendNs: clientBase + UInt64(i) * 500_000_000,
                trueOffsetNs: initialOffsetNs,
                forwardDelayNs: 3_000_000,
                serverProcNs: 100_000,
                backwardDelayNs: 3_000_000
            )
            sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
        }
        #expect(sync.snapshot().isSynced == true)
        #expect(sync.snapshot().offsetNs == initialOffsetNs)

        // Feed 120 consecutive 140 ms asymmetric samples (fwd=135 ms, bwd=5 ms -> +65 ms offset bias > 50 ms).
        let threshold = ClockSynchronizer.maxConsecutiveHighRttRejects
        var lastSnap = sync.snapshot()
        for j in 0..<threshold {
            let ex = makeExchange(
                clientSendNs: clientBase + UInt64(8 + j) * 500_000_000,
                trueOffsetNs: initialOffsetNs,
                forwardDelayNs: 135_000_000,
                serverProcNs: 100_000,
                backwardDelayNs: 5_000_000
            )
            lastSnap = sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
        }

        // On sample #120, baseline relaxes to 140 ms and old samples clear, but sync stays true
        // and offset moves smoothly by EMA (~15% of +65 ms = +9.75 ms), NOT a full +65 ms snap!
        #expect(lastSnap.isSynced == true)
        #expect(lastSnap.sampleCount == 1)
        #expect(abs(lastSnap.estimatedRttMs - 140.0) < 0.5)
        let movedNs = lastSnap.offsetNs - initialOffsetNs
        #expect(movedNs > 8_000_000 && movedNs < 12_000_000)
    }

    @Test("Handles 0 ns localhost baseline jitter reporting and extreme RTT values without overflow")
    func zeroBaselineJitterAndExtremeRttOverflowSafety() {
        let sync = ClockSynchronizer()
        let base: UInt64 = 10_000_000_000
        let trueOffsetNs: Int64 = 1_000_000

        // Lock with 0 ns RTT (localhost)
        for i in 0..<6 {
            let ex = makeExchange(
                clientSendNs: base + UInt64(i) * 100_000_000,
                trueOffsetNs: trueOffsetNs,
                forwardDelayNs: 0,
                serverProcNs: 10_000,
                backwardDelayNs: 0
            )
            sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
        }
        #expect(sync.snapshot().isSynced == true)
        #expect(sync.snapshot().estimatedRttMs == 0.0)

        // Feed 30 identical 240 ms spikes -> recentRawRttsNs fills with identical 240 ms values,
        // yet jitterMs must still reflect the 240 ms excursion above the 0 ns baseline.
        for j in 0..<30 {
            let ex = makeExchange(
                clientSendNs: base + UInt64(6 + j) * 500_000_000,
                trueOffsetNs: trueOffsetNs,
                forwardDelayNs: 235_000_000,
                serverProcNs: 10_000,
                backwardDelayNs: 5_000_000
            )
            sync.recordSample(
                t1ClientSendNs: ex.t1,
                t2ServerRecvNs: ex.t2,
                t3ServerSendNs: ex.t3,
                t4ClientRecvNs: ex.t4
            )
        }
        let afterZeroBaseStorm = sync.snapshot()
        #expect(afterZeroBaseStorm.isSynced == true)
        #expect(afterZeroBaseStorm.offsetNs == trueOffsetNs)
        #expect(afterZeroBaseStorm.jitterMs > 200.0)
        #expect(afterZeroBaseStorm.jitterMs.isFinite)

        // Extreme Int64.max-adjacent RTT must not overflow currentRttGateNs() or computeJitterMs()
        let extremeSync = ClockSynchronizer()
        let hugeRtt = UInt64(Int64.max / 2)
        for i in 0..<6 {
            let t1 = UInt64(1_000_000 + i * 10_000)
            let snap = extremeSync.recordSample(
                t1ClientSendNs: t1,
                t2ServerRecvNs: t1 + 100,
                t3ServerSendNs: t1 + 100,
                t4ClientRecvNs: t1 + hugeRtt
            )
            #expect(snap.estimatedRttMs.isFinite)
            #expect(snap.jitterMs.isFinite)
        }
        #expect(extremeSync.snapshot().isSynced == true)
    }
}
