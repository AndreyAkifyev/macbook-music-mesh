import Foundation
import IOKit.pwr_mgt
import os

/// Thread-safe RAII wrapper around `IOPMAssertionCreateWithName` that prevents
/// idle system sleep while a MeshAudio streaming or playback session is active.
public final class SleepPreventer: @unchecked Sendable {

    private let lock: os_unfair_lock_t
    private var assertionID: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID)
    private var active: Bool = false

    public init() {
        self.lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.lock.initialize(to: os_unfair_lock())
    }

    deinit {
        end()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    /// `true` while a power-management sleep-prevention assertion is currently held.
    public var isActive: Bool {
        os_unfair_lock_lock(lock)
        let current = active
        os_unfair_lock_unlock(lock)
        return current
    }

    /// Acquires a `kIOPMAssertionTypePreventUserIdleSystemSleep` assertion.
    ///
    /// Idempotent: calling `begin(reason:)` while already active is a no-op and
    /// does not leak a second system assertion.
    ///
    /// - Parameter reason: Human-readable reason shown in `pmset -g assertions`.
    /// - Returns: `true` if the assertion is active (either already held or newly acquired).
    @discardableResult
    public func begin(reason: String = "MeshAudio active session") -> Bool {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }

        if active {
            return true
        }

        var newID = IOPMAssertionID(kIOPMNullAssertionID)
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &newID
        )

        guard result == kIOReturnSuccess else {
            return false
        }

        assertionID = newID
        active = true
        return true
    }

    /// Releases the currently held power-management assertion, if any.
    ///
    /// Idempotent: safe to call multiple times or when inactive.
    public func end() {
        os_unfair_lock_lock(lock)
        guard active else {
            os_unfair_lock_unlock(lock)
            return
        }
        let idToRelease = assertionID
        assertionID = IOPMAssertionID(kIOPMNullAssertionID)
        active = false
        os_unfair_lock_unlock(lock)

        IOPMAssertionRelease(idToRelease)
    }
}
