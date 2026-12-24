import Foundation
import os

/// Lightweight, allocation-safe wrapper around `os_unfair_lock` for macOS 13+.
internal final class UnfairLock: @unchecked Sendable {
    private let lock: os_unfair_lock_t

    init() {
        self.lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.lock.initialize(to: os_unfair_lock())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    @inline(__always)
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return try body()
    }
}

/// Lock-protected mutable box safe to capture in `@Sendable` closures.
internal final class LockedValue<Value>: @unchecked Sendable {
    private let lock = UnfairLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    @inline(__always)
    func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T {
        try lock.withLock {
            try body(&value)
        }
    }
}
