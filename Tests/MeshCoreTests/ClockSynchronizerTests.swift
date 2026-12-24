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
        #expect(snap.sampleCount == 24)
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
}
