import Darwin
import Foundation

/// High-resolution monotonic clock backed by `mach_absolute_time()`.
///
/// `mach_absolute_time()` uses the exact same host tick counter as CoreAudio's
/// `AudioTimeStamp.mHostTime`, making conversions between network timestamps
/// (nanoseconds) and hardware audio render timestamps exact and jitter-free.
///
/// All tick ↔ nanosecond conversions use full 128-bit intermediate multiplication
/// and division (`multipliedFullWidth` / `dividingFullWidth`) so there is zero
/// `UInt64` overflow even after years of uptime.
public enum MonotonicClock {

    /// Cached Mach timebase info (`numer / denom` converts host ticks to nanoseconds).
    /// Swift `static let` initialization is thread-safe (`dispatch_once`) and lock-free
    /// on subsequent reads, making it safe to use from real-time audio threads.
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t(numer: 1, denom: 1)
        let status = mach_timebase_info(&info)
        if status != KERN_SUCCESS || info.numer == 0 || info.denom == 0 {
            return mach_timebase_info_data_t(numer: 1, denom: 1)
        }
        return info
    }()

    /// Returns the current Mach host time in ticks (identical to `AudioTimeStamp.mHostTime`).
    @inline(__always)
    public static func nowHostTime() -> UInt64 {
        mach_absolute_time()
    }

    /// Returns the current monotonic timestamp in nanoseconds.
    @inline(__always)
    public static func nowNs() -> UInt64 {
        hostTimeToNs(mach_absolute_time())
    }

    /// Converts Mach host ticks (`AudioTimeStamp.mHostTime`) to nanoseconds using
    /// overflow-safe 128-bit arithmetic with nearest-integer rounding.
    @inline(__always)
    public static func hostTimeToNs(_ hostTime: UInt64) -> UInt64 {
        scale(hostTime, numer: timebase.numer, denom: timebase.denom)
    }

    /// Converts nanoseconds to Mach host ticks (`AudioTimeStamp.mHostTime`) using
    /// overflow-safe 128-bit arithmetic with nearest-integer rounding.
    @inline(__always)
    public static func nsToHostTime(_ ns: UInt64) -> UInt64 {
        scale(ns, numer: timebase.denom, denom: timebase.numer)
    }

    /// Computes `round(value * numer / denom)` using 128-bit intermediate arithmetic,
    /// saturating at `UInt64.max` if the true quotient exceeds `UInt64.max`.
    @inline(__always)
    public static func scale(_ value: UInt64, numer: UInt32, denom: UInt32) -> UInt64 {
        guard denom > 0 else { return 0 }
        if numer == denom {
            return value
        }
        if value == 0 || numer == 0 {
            return 0
        }

        let product = value.multipliedFullWidth(by: UInt64(numer))
        let divisor = UInt64(denom)

        // Ensure the quotient fits in UInt64 before calling dividingFullWidth.
        if product.high >= divisor {
            return UInt64.max
        }

        let (quotient, remainder) = divisor.dividingFullWidth(product)

        // Round half up; remainder < divisor <= UInt32.max, so remainder * 2 cannot overflow UInt64.
        if remainder &* 2 >= divisor && quotient < UInt64.max {
            return quotient &+ 1
        }
        return quotient
    }

    /// Computes the signed difference `a - b` for two arbitrary `UInt64` timestamps
    /// without trapping or overflowing, clamping to `[Int64.min, Int64.max]`.
    @inline(__always)
    public static func signedDiff(_ a: UInt64, _ b: UInt64) -> Int64 {
        if a >= b {
            let diff = a - b
            return diff <= UInt64(Int64.max) ? Int64(diff) : Int64.max
        } else {
            let diff = b - a
            if diff <= UInt64(Int64.max) {
                return -Int64(diff)
            }
            return Int64.min
        }
    }

    /// Safely adds a signed nanosecond offset to an unsigned base timestamp,
    /// clamping to `[0, UInt64.max]`.
    @inline(__always)
    public static func addingSignedOffset(_ base: UInt64, offsetNs: Int64) -> UInt64 {
        if offsetNs >= 0 {
            let (result, overflow) = base.addingReportingOverflow(UInt64(offsetNs))
            return overflow ? UInt64.max : result
        } else {
            let magnitude: UInt64 = offsetNs == Int64.min
                ? (UInt64(Int64.max) &+ 1)
                : UInt64(-offsetNs)
            return base >= magnitude ? (base - magnitude) : 0
        }
    }

    /// Safely subtracts a signed nanosecond offset from an unsigned base timestamp,
    /// clamping to `[0, UInt64.max]`.
    @inline(__always)
    public static func subtractingSignedOffset(_ base: UInt64, offsetNs: Int64) -> UInt64 {
        if offsetNs >= 0 {
            let magnitude = UInt64(offsetNs)
            return base >= magnitude ? (base - magnitude) : 0
        } else {
            let magnitude: UInt64 = offsetNs == Int64.min
                ? (UInt64(Int64.max) &+ 1)
                : UInt64(-offsetNs)
            let (result, overflow) = base.addingReportingOverflow(magnitude)
            return overflow ? UInt64.max : result
        }
    }
}
