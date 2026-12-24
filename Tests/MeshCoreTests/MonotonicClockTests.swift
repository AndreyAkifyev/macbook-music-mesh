import Foundation
import Testing
@testable import MeshCore

@Suite("MonotonicClock")
struct MonotonicClockTests {

    @Test("nowHostTime and nowNs are monotonic and advance over time")
    func monotonicAdvancement() {
        let t0Host = MonotonicClock.nowHostTime()
        let t0Ns = MonotonicClock.nowNs()

        var prevHost = t0Host
        var prevNs = t0Ns
        for _ in 0..<100 {
            let h = MonotonicClock.nowHostTime()
            let n = MonotonicClock.nowNs()
            #expect(h >= prevHost)
            #expect(n >= prevNs)
            prevHost = h
            prevNs = n
        }

        // Sleep 2 ms and verify elapsed nanoseconds are in a sane positive range
        usleep(2_000)
        let t1Host = MonotonicClock.nowHostTime()
        let t1Ns = MonotonicClock.nowNs()
        #expect(t1Host > t0Host)
        #expect(t1Ns > t0Ns)
        let elapsedNs = t1Ns - t0Ns
        #expect(elapsedNs >= 1_000_000) // at least 1 ms
        #expect(elapsedNs < 500_000_000) // less than 500 ms
    }

    @Test("hostTime <-> ns roundtrip is exact on current host timebase")
    func hostTimeNsRoundtrip() {
        let nowHost = MonotonicClock.nowHostTime()
        let testHostValues: [UInt64] = [
            0, 1, 2, 3, 10, 1_000, 24_000_000, nowHost, nowHost &+ 123_456_789
        ]

        for host in testHostValues {
            let ns = MonotonicClock.hostTimeToNs(host)
            let roundtripHost = MonotonicClock.nsToHostTime(ns)
            // With nearest-integer rounding, ticks -> ns -> ticks is exact for Apple Silicon (125/3) and Intel (1/1)
            #expect(roundtripHost == host)
        }

        // ns -> host -> ns stays within half a tick (<= 50 ns on 24 MHz Apple Silicon)
        let testNsValues: [UInt64] = [0, 1_000, 1_000_000, 1_000_000_000, MonotonicClock.nowNs()]
        for ns in testNsValues {
            let host = MonotonicClock.nsToHostTime(ns)
            let roundtripNs = MonotonicClock.hostTimeToNs(host)
            let diff = abs(MonotonicClock.signedDiff(roundtripNs, ns))
            #expect(diff <= 50)
        }
    }

    @Test("128-bit arithmetic handles 100+ days and 10+ years of uptime without overflow")
    func largeUptimeOverflowSafety() {
        // 100 days and 10 years in nanoseconds
        let oneDayNs: UInt64 = 86_400 * 1_000_000_000
        let hundredDaysNs: UInt64 = 100 * oneDayNs
        let tenYearsNs: UInt64 = 3_650 * oneDayNs

        // Test Apple Silicon timebase (24 MHz: numer = 125, denom = 3)
        for uptimeNs in [hundredDaysNs, tenYearsNs] {
            let ticks = MonotonicClock.scale(uptimeNs, numer: 3, denom: 125)
            let backNs = MonotonicClock.scale(ticks, numer: 125, denom: 3)
            #expect(abs(MonotonicClock.signedDiff(backNs, uptimeNs)) <= 42)
        }

        // Test large numerator (e.g., 1_000_000_000 / 24_000_000) where naive 64-bit multiplication
        // would overflow after just ~18 seconds!
        let ticksFor100DaysAt24MHz: UInt64 = 100 * 86_400 * 24_000_000
        let nsResult = MonotonicClock.scale(
            ticksFor100DaysAt24MHz,
            numer: 1_000_000_000,
            denom: 24_000_000
        )
        #expect(nsResult == hundredDaysNs)

        // Saturation when true result exceeds UInt64.max (must not trap!)
        let saturated = MonotonicClock.scale(UInt64.max, numer: 125, denom: 3)
        #expect(saturated == UInt64.max)

        // Zero denominator safety
        #expect(MonotonicClock.scale(12345, numer: 125, denom: 0) == 0)
    }

    @Test("signedDiff and signed offset helpers handle arbitrary UInt64 pairs safely")
    func signedDiffAndOffsetHelpers() {
        let tenDaysNs: UInt64 = 10 * 86_400 * 1_000_000_000
        let twoDaysNs: UInt64 = 2 * 86_400 * 1_000_000_000

        #expect(MonotonicClock.signedDiff(tenDaysNs, twoDaysNs) == Int64(tenDaysNs - twoDaysNs))
        #expect(MonotonicClock.signedDiff(twoDaysNs, tenDaysNs) == -Int64(tenDaysNs - twoDaysNs))
        #expect(MonotonicClock.signedDiff(UInt64.max, 0) == Int64.max)
        #expect(MonotonicClock.signedDiff(0, UInt64.max) == Int64.min)

        // Adding / subtracting signed offsets with clamping
        #expect(MonotonicClock.addingSignedOffset(1_000, offsetNs: -5_000) == 0)
        #expect(MonotonicClock.addingSignedOffset(UInt64.max - 10, offsetNs: 100) == UInt64.max)
        #expect(MonotonicClock.subtractingSignedOffset(1_000, offsetNs: 5_000) == 0)
        #expect(MonotonicClock.subtractingSignedOffset(UInt64.max - 10, offsetNs: -100) == UInt64.max)

        // Int64.min / Int64.max extremes must never trap
        let minMag = UInt64(Int64.max) &+ 1
        #expect(MonotonicClock.addingSignedOffset(minMag, offsetNs: Int64.min) == 0)
        #expect(MonotonicClock.addingSignedOffset(minMag + 42, offsetNs: Int64.min) == 42)
        #expect(MonotonicClock.addingSignedOffset(10, offsetNs: Int64.min) == 0)
        #expect(MonotonicClock.subtractingSignedOffset(0, offsetNs: Int64.min) == minMag)
        #expect(MonotonicClock.subtractingSignedOffset(UInt64.max, offsetNs: Int64.min) == UInt64.max)
    }

    @Test("scale guards exact product.high == denom boundary without trapping")
    func scaleDivisionBoundarySafety() {
        // Choose value = (1 << 63), numer = 2, denom = 1 -> product = (high: 1, low: 0), high == denom!
        // dividingFullWidth would trap if high >= denom were not guarded.
        #expect(MonotonicClock.scale(1 << 63, numer: 2, denom: 1) == UInt64.max)

        // Exact boundary just below overflow: ((1 << 63) - 1) * 2 / 1 == UInt64.max - 1
        #expect(MonotonicClock.scale((1 << 63) - 1, numer: 2, denom: 1) == UInt64.max - 1)

        // Quotient == UInt64.max with remainder * 2 >= denom must saturate at UInt64.max without wrapping to 0
        // (UInt64.max * 3) / 3 == UInt64.max (handled by numer == denom), test numer = 4, denom = 4 vs numer = 3, denom = 2
        #expect(MonotonicClock.scale(UInt64.max, numer: 3, denom: 2) == UInt64.max)
        // Value such that quotient == UInt64.max and remainder == 2 with denom == 3:
        // Let denom = 3, numer = 4 -> (UInt64.max / 4 * 3) won't hit UInt64.max; use numer = UInt32.max, denom = UInt32.max - 1
        #expect(MonotonicClock.scale(UInt64.max, numer: UInt32.max, denom: UInt32.max - 1) == UInt64.max)
    }
}
