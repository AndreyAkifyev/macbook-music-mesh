import Foundation
import os

// MARK: - ClockSnapshot

/// Immutable point-in-time snapshot of the client-to-server clock alignment state.
public struct ClockSnapshot: Equatable, Sendable {
    /// Estimated offset such that `serverTimeNs ≈ localTimeNs + offsetNs`.
    public let offsetNs: Int64
    /// Estimated baseline round-trip time in milliseconds (median of lowest-RTT quartile).
    public let estimatedRttMs: Double
    /// Network RTT jitter in milliseconds (standard deviation across the sliding window).
    public let jitterMs: Double
    /// `true` once enough valid samples have been collected for a stable clock lock.
    public let isSynced: Bool
    /// Number of valid samples currently held in the sliding window (`0...24`).
    public let sampleCount: Int

    public init(
        offsetNs: Int64 = 0,
        estimatedRttMs: Double = 0.0,
        jitterMs: Double = 0.0,
        isSynced: Bool = false,
        sampleCount: Int = 0
    ) {
        self.offsetNs = offsetNs
        self.estimatedRttMs = estimatedRttMs
        self.jitterMs = jitterMs
        self.isSynced = isSynced
        self.sampleCount = sampleCount
    }
}

// MARK: - ClockSynchronizer

/// Thread-safe SNTP-style clock synchronizer aligning a client's monotonic clock
/// to the master server's monotonic clock over noisy Wi-Fi networks.
///
/// Design:
/// - Maintains a sliding window of the last 24 valid `(rttNs, offsetNs)` exchanges.
/// - Selects the lowest-RTT quartile (`max(3, count / 4)` for `count >= 4`, else `1`)
///   and takes the median offset to reject asymmetric Wi-Fi jitter spikes.
/// - Jumps immediately during initial lock (first 4 samples) and applies a smooth
///   exponential moving average (`alpha = 0.15`) once synced so audio phase never jumps.
/// - Detects genuine server clock resets (> 50 ms step not explainable by RTT asymmetry)
///   and immediately snaps and resets the sliding window.
public final class ClockSynchronizer: @unchecked Sendable {

    private struct Sample {
        let rttNs: Int64
        let offsetNs: Int64
    }

    public static let windowCapacity: Int = 24
    public static let syncThresholdSamples: Int = 4
    public static let emaAlpha: Double = 0.15
    public static let jumpResetThresholdNs: Int64 = 50_000_000 // 50 ms

    private let lock: os_unfair_lock_t
    /// Dedicated micro-lock protecting ONLY `publishedOffsetNs` (single 8-byte load/store,
    /// zero allocations) so real-time audio threads calling `localToServerTimeNs` /
    /// `serverToLocalTimeNs` never contend with sorting/allocations in `recordSample`.
    private let offsetLock: os_unfair_lock_t
    private var publishedOffsetNs: Int64 = 0

    private var samples: [Sample] = []
    private var currentOffsetNs: Int64 = 0
    private var estimatedRttMs: Double = 0.0
    private var jitterMs: Double = 0.0
    private var isSynced: Bool = false

    public init() {
        self.lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.lock.initialize(to: os_unfair_lock())
        self.offsetLock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.offsetLock.initialize(to: os_unfair_lock())
        self.samples.reserveCapacity(Self.windowCapacity)
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
        offsetLock.deinitialize(count: 1)
        offsetLock.deallocate()
    }

    /// Records an SNTP four-timestamp exchange and updates the clock alignment estimate.
    ///
    /// Invalid or backwards timestamps (`t4 < t1` or `t3 < t2`) are ignored.
    @discardableResult
    public func recordSample(
        t1ClientSendNs: UInt64,
        t2ServerRecvNs: UInt64,
        t3ServerSendNs: UInt64,
        t4ClientRecvNs: UInt64
    ) -> ClockSnapshot {
        guard t4ClientRecvNs >= t1ClientSendNs, t3ServerSendNs >= t2ServerRecvNs else {
            return snapshot()
        }

        let clientElapsed = t4ClientRecvNs - t1ClientSendNs
        let serverProcessing = t3ServerSendNs - t2ServerRecvNs
        // Reject physically impossible negative-RTT exchanges (server processing > client RTT)
        // so corrupted timestamps cannot receive rttNs == 0 and hijack the lowest-RTT quartile.
        guard clientElapsed >= serverProcessing else {
            return snapshot()
        }
        let rawRtt = clientElapsed - serverProcessing
        let rttNs: Int64 = rawRtt <= UInt64(Int64.max) ? Int64(rawRtt) : Int64.max

        // Compute offset = ((t2 - t1) + (t3 - t4)) / 2 safely for arbitrary UInt64 uptimes.
        let d1 = MonotonicClock.signedDiff(t2ServerRecvNs, t1ClientSendNs)
        let d2 = MonotonicClock.signedDiff(t3ServerSendNs, t4ClientRecvNs)
        let sampleOffsetNs = Self.overflowSafeAverage(d1, d2)

        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }

        // Detect a genuine server clock jump (e.g. server restarted) once locked.
        // Because any pure network asymmetry produces |offsetError| <= RTT / 2,
        // a step > 50 ms where RTT < |step| cannot be caused by a Wi-Fi spike.
        if isSynced {
            let absJump = Self.absDiff(sampleOffsetNs, currentOffsetNs)
            if absJump > UInt64(Self.jumpResetThresholdNs) && UInt64(rttNs) < absJump {
                samples.removeAll(keepingCapacity: true)
                samples.append(Sample(rttNs: rttNs, offsetNs: sampleOffsetNs))
                currentOffsetNs = sampleOffsetNs
                publishOffset(sampleOffsetNs)
                estimatedRttMs = Double(rttNs) / 1_000_000.0
                jitterMs = 0.0
                isSynced = false
                return lockedSnapshot()
            }
        }

        if samples.count >= Self.windowCapacity {
            samples.removeFirst()
        }
        samples.append(Sample(rttNs: rttNs, offsetNs: sampleOffsetNs))

        let count = samples.count
        let sortedByRtt = samples.sorted { $0.rttNs < $1.rttNs }
        let selectedCount: Int
        if count >= Self.syncThresholdSamples {
            selectedCount = min(count, max(3, count / 4))
        } else {
            selectedCount = 1
        }

        let bestSamples = sortedByRtt.prefix(selectedCount)
        let sortedOffsets = bestSamples.map(\.offsetNs).sorted()
        let medianOffsetNs = Self.median(ofSorted: sortedOffsets)

        let sortedBestRtts = bestSamples.map(\.rttNs)
        let medianRttNs = Self.median(ofSorted: sortedBestRtts)
        estimatedRttMs = Double(medianRttNs) / 1_000_000.0
        jitterMs = Self.computeJitterMs(samples: samples)

        if !isSynced {
            // Initial lock phase (samples 1...4): jump immediately to median.
            currentOffsetNs = medianOffsetNs
            if count >= Self.syncThresholdSamples {
                isSynced = true
            }
        } else {
            // Already synced: smooth EMA unless median itself jumped > 50 ms.
            let absDelta = Self.absDiff(medianOffsetNs, currentOffsetNs)
            if absDelta > UInt64(Self.jumpResetThresholdNs) {
                currentOffsetNs = medianOffsetNs
            } else {
                let delta = medianOffsetNs - currentOffsetNs
                let step = Int64((Self.emaAlpha * Double(delta)).rounded())
                if step != 0 {
                    currentOffsetNs &+= step
                } else if delta != 0 {
                    currentOffsetNs &+= (delta > 0 ? 1 : -1)
                }
            }
        }

        publishOffset(currentOffsetNs)
        return lockedSnapshot()
    }

    /// Clears the sliding window and sync state (e.g. on reconnect).
    public func reset() {
        os_unfair_lock_lock(lock)
        samples.removeAll(keepingCapacity: true)
        currentOffsetNs = 0
        publishOffset(0)
        estimatedRttMs = 0.0
        jitterMs = 0.0
        isSynced = false
        os_unfair_lock_unlock(lock)
    }

    /// Returns a thread-safe snapshot of the current synchronization metrics.
    public func snapshot() -> ClockSnapshot {
        os_unfair_lock_lock(lock)
        let snap = lockedSnapshot()
        os_unfair_lock_unlock(lock)
        return snap
    }

    /// Converts a local monotonic timestamp (ns) to the server's monotonic timeline (ns),
    /// clamping at `0` (and `UInt64.max` on overflow).
    public func localToServerTimeNs(_ localNs: UInt64) -> UInt64 {
        os_unfair_lock_lock(offsetLock)
        let offset = publishedOffsetNs
        os_unfair_lock_unlock(offsetLock)
        return MonotonicClock.addingSignedOffset(localNs, offsetNs: offset)
    }

    /// Converts a server monotonic timestamp (ns) to the local monotonic timeline (ns),
    /// clamping at `0` (and `UInt64.max` on overflow).
    public func serverToLocalTimeNs(_ serverNs: UInt64) -> UInt64 {
        os_unfair_lock_lock(offsetLock)
        let offset = publishedOffsetNs
        os_unfair_lock_unlock(offsetLock)
        return MonotonicClock.subtractingSignedOffset(serverNs, offsetNs: offset)
    }

    // MARK: - Helpers

    @inline(__always)
    private func publishOffset(_ offset: Int64) {
        os_unfair_lock_lock(offsetLock)
        publishedOffsetNs = offset
        os_unfair_lock_unlock(offsetLock)
    }

    private func lockedSnapshot() -> ClockSnapshot {
        ClockSnapshot(
            offsetNs: currentOffsetNs,
            estimatedRttMs: estimatedRttMs,
            jitterMs: jitterMs,
            isSynced: isSynced,
            sampleCount: samples.count
        )
    }

    @inline(__always)
    private static func overflowSafeAverage(_ a: Int64, _ b: Int64) -> Int64 {
        (a / 2) + (b / 2) + ((a % 2) + (b % 2)) / 2
    }

    @inline(__always)
    private static func absDiff(_ a: Int64, _ b: Int64) -> UInt64 {
        if a >= b {
            return UInt64(bitPattern: a &- b)
        } else {
            return UInt64(bitPattern: b &- a)
        }
    }

    private static func median(ofSorted sorted: [Int64]) -> Int64 {
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 {
            return sorted[mid]
        }
        return overflowSafeAverage(sorted[mid - 1], sorted[mid])
    }

    private static func computeJitterMs(samples: [Sample]) -> Double {
        guard samples.count >= 2 else { return 0.0 }
        let n = Double(samples.count)
        var sum = 0.0
        for s in samples {
            sum += Double(s.rttNs)
        }
        let mean = sum / n
        var varianceSum = 0.0
        for s in samples {
            let diff = Double(s.rttNs) - mean
            varianceSum += diff * diff
        }
        let stdDevNs = sqrt(varianceSum / n)
        return stdDevNs / 1_000_000.0
    }
}
