import CoreAudio
import Foundation
import MeshCore
@testable import MeshAudioIO
import Testing

// MARK: - MockSystemVolumeBackend

/// Deterministic, thread-safe mock `SystemVolumeBackend` that simulates macOS CoreAudio HAL
/// volume/mute storage, asynchronous property listener notifications, device switching, and
/// coarse-DAC quantization without touching the host Mac's speakers.
private final class MockSystemVolumeBackend: SystemVolumeBackend, @unchecked Sendable {

    struct DeviceState {
        var volume: Float
        var muted: Bool
        var volumeSupported: Bool = true
        var muteSupported: Bool = true
        var volumeWriteFails: Bool = false
        var muteWriteFails: Bool = false
        /// Optional quantization step (e.g. 0.05) to simulate coarse USB DAC volume steps.
        var quantizeStep: Float? = nil
    }

    private let lock = NSLock()
    private var devices: [AudioDeviceID: DeviceState]
    private var currentDefaultDeviceID: AudioDeviceID?
    /// Optional hook invoked inside `readVolume` (which runs on `workQueue` during HAL callbacks).
    var onReadVolumeHook: (() -> Void)?

    private var defaultDeviceQueue: DispatchQueue?
    private var defaultDeviceHandler: (() -> Void)?

    private var observedDeviceID: AudioDeviceID?
    private var deviceVolumeQueue: DispatchQueue?
    private var deviceVolumeHandler: ((AudioDeviceID) -> Void)?

    // Counters for assertions
    private(set) var volumeWriteCount: Int = 0
    private(set) var muteWriteCount: Int = 0
    private(set) var defaultListenerActive: Bool = false
    private(set) var deviceListenerActive: Bool = false

    init(
        defaultDeviceID: AudioDeviceID? = 100,
        devices: [AudioDeviceID: DeviceState] = [
            100: DeviceState(volume: 0.4, muted: false)
        ]
    ) {
        self.currentDefaultDeviceID = defaultDeviceID
        self.devices = devices
    }

    // MARK: - SystemVolumeBackend

    func defaultOutputDeviceID() -> AudioDeviceID? {
        lock.lock()
        defer { lock.unlock() }
        return currentDefaultDeviceID
    }

    func readVolume(deviceID: AudioDeviceID) -> Float? {
        lock.lock()
        let hook = onReadVolumeHook
        let result: Float? = {
            guard let dev = devices[deviceID], dev.volumeSupported else { return nil }
            return dev.volume
        }()
        lock.unlock()
        hook?()
        return result
    }

    @discardableResult
    func writeVolume(_ volume: Float, deviceID: AudioDeviceID) -> Bool {
        var notifyQueue: DispatchQueue?
        var notifyHandler: ((AudioDeviceID) -> Void)?

        lock.lock()
        guard var dev = devices[deviceID], dev.volumeSupported, !dev.volumeWriteFails else {
            lock.unlock()
            return false
        }
        var target = SystemVolumeController.clampVolume(volume)
        if let step = dev.quantizeStep, step > 0 {
            target = min(max((target / step).rounded() * step, 0.0), 1.0)
        }
        dev.volume = target
        devices[deviceID] = dev
        volumeWriteCount += 1

        // Real macOS CoreAudio fires the property listener asynchronously on programmatic writes too!
        if observedDeviceID == deviceID {
            notifyQueue = deviceVolumeQueue
            notifyHandler = deviceVolumeHandler
        }
        lock.unlock()

        if let notifyQueue, let notifyHandler {
            notifyQueue.async {
                notifyHandler(deviceID)
            }
        }
        return true
    }

    func readMute(deviceID: AudioDeviceID) -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        guard let dev = devices[deviceID], dev.muteSupported else { return nil }
        return dev.muted
    }

    @discardableResult
    func writeMute(_ muted: Bool, deviceID: AudioDeviceID) -> Bool {
        var notifyQueue: DispatchQueue?
        var notifyHandler: ((AudioDeviceID) -> Void)?

        lock.lock()
        guard var dev = devices[deviceID], dev.muteSupported, !dev.muteWriteFails else {
            lock.unlock()
            return false
        }
        dev.muted = muted
        devices[deviceID] = dev
        muteWriteCount += 1

        if observedDeviceID == deviceID {
            notifyQueue = deviceVolumeQueue
            notifyHandler = deviceVolumeHandler
        }
        lock.unlock()

        if let notifyQueue, let notifyHandler {
            notifyQueue.async {
                notifyHandler(deviceID)
            }
        }
        return true
    }

    func setDefaultDeviceChangeHandler(
        on queue: DispatchQueue,
        handler: (() -> Void)?
    ) {
        lock.lock()
        defaultDeviceQueue = handler != nil ? queue : nil
        defaultDeviceHandler = handler
        defaultListenerActive = (handler != nil)
        lock.unlock()
    }

    func setDeviceVolumeChangeHandler(
        for deviceID: AudioDeviceID?,
        on queue: DispatchQueue,
        handler: ((AudioDeviceID) -> Void)?
    ) {
        lock.lock()
        if let deviceID, let handler {
            observedDeviceID = deviceID
            deviceVolumeQueue = queue
            deviceVolumeHandler = handler
            deviceListenerActive = true
        } else {
            observedDeviceID = nil
            deviceVolumeQueue = nil
            deviceVolumeHandler = nil
            deviceListenerActive = false
        }
        lock.unlock()
    }

    // MARK: - Test Simulation Helpers

    /// Simulates the user pressing F11/F12/Mute directly on the MacBook keyboard.
    func simulateExternalUserChange(
        deviceID: AudioDeviceID? = nil,
        volume: Float? = nil,
        muted: Bool? = nil
    ) {
        var notifyQueue: DispatchQueue?
        var notifyHandler: ((AudioDeviceID) -> Void)?
        var targetID: AudioDeviceID?

        lock.lock()
        let id = deviceID ?? currentDefaultDeviceID
        if let id, var dev = devices[id] {
            if let volume {
                dev.volume = SystemVolumeController.clampVolume(volume)
            }
            if let muted {
                dev.muted = muted
            }
            devices[id] = dev
            if observedDeviceID == id {
                targetID = id
                notifyQueue = deviceVolumeQueue
                notifyHandler = deviceVolumeHandler
            }
        }
        lock.unlock()

        if let targetID, let notifyQueue, let notifyHandler {
            notifyQueue.async {
                notifyHandler(targetID)
            }
        }
    }

    /// Simulates macOS switching the default output device (e.g. headphones plugged/unplugged).
    func simulateDefaultDeviceSwitch(to newDeviceID: AudioDeviceID?, removeOldDeviceID: AudioDeviceID? = nil) {
        var notifyQueue: DispatchQueue?
        var notifyHandler: (() -> Void)?

        lock.lock()
        if let removeOldDeviceID {
            devices.removeValue(forKey: removeOldDeviceID)
        }
        currentDefaultDeviceID = newDeviceID
        notifyQueue = defaultDeviceQueue
        notifyHandler = defaultDeviceHandler
        lock.unlock()

        if let notifyQueue, let notifyHandler {
            notifyQueue.async {
                notifyHandler()
            }
        }
    }

    func deviceState(_ deviceID: AudioDeviceID) -> DeviceState? {
        lock.lock()
        defer { lock.unlock() }
        return devices[deviceID]
    }

    func stats() -> (volumeWrites: Int, muteWrites: Int, defaultListener: Bool, deviceListener: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (volumeWriteCount, muteWriteCount, defaultListenerActive, deviceListenerActive)
    }
}

// MARK: - Thread-safe test event collector

private final class LockedEvents<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [T] = []

    func append(_ value: T) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }

    func snapshot() -> [T] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func clear() {
        lock.lock()
        storage.removeAll()
        lock.unlock()
    }
}

// MARK: - SystemVolumeControllerTests

@Suite("SystemVolumeController")
struct SystemVolumeControllerTests {

    @Test("masterSync emits on external hardware changes and suppresses programmatic write echoes")
    func masterSyncExternalChangesAndEchoSuppression() {
        var clockNs: UInt64 = 10_000_000_000
        let backend = MockSystemVolumeBackend(
            defaultDeviceID: 100,
            devices: [100: .init(volume: 0.4, muted: false)]
        )
        let controller = SystemVolumeController(backend: backend, nowNs: { clockNs })
        let events = LockedEvents<(Float, Bool)>()
        controller.onMasterVolumeChanged = { vol, muted in
            events.append((vol, muted))
        }

        // Entering .masterSync without emitCurrentSnapshot does not emit immediately
        controller.setMode(.masterSync)
        controller.flushCallbacksForTesting()
        #expect(events.snapshot().isEmpty)
        #expect(backend.stats().defaultListener)
        #expect(backend.stats().deviceListener)

        // External user presses F12 -> fires onMasterVolumeChanged
        backend.simulateExternalUserChange(volume: 0.5625)
        controller.flushCallbacksForTesting()
        #expect(events.snapshot().count == 1)
        #expect(abs(events.snapshot()[0].0 - 0.5625) < 0.001)
        #expect(events.snapshot()[0].1 == false)

        // External user presses Mute -> fires onMasterVolumeChanged
        backend.simulateExternalUserChange(muted: true)
        controller.flushCallbacksForTesting()
        #expect(events.snapshot().count == 2)
        #expect(events.snapshot()[1].1 == true)

        // Duplicate identical notification does not double-fire
        backend.simulateExternalUserChange(volume: 0.5625, muted: true)
        controller.flushCallbacksForTesting()
        #expect(events.snapshot().count == 2)

        // Transitioning .masterSync -> .slaveLock -> .masterSync performs programmatic restore write;
        // the self-induced CoreAudio listener callback MUST NOT echo to onMasterVolumeChanged!
        events.clear()
        controller.setMode(.slaveLock)
        controller.applyRemoteTarget(volume: 0.8, muted: false)
        controller.flushCallbacksForTesting()
        #expect(abs(backend.deviceState(100)!.volume - 0.8) < 0.001)

        // Switch back to .masterSync -> restores (0.5625, true) programmatically
        clockNs += 10_000_000
        controller.setMode(.masterSync)
        controller.flushCallbacksForTesting()
        #expect(abs(backend.deviceState(100)!.volume - 0.5625) < 0.001)
        #expect(backend.deviceState(100)!.muted == true)
        #expect(events.snapshot().isEmpty, "Programmatic restore write must not echo into onMasterVolumeChanged")

        // Even within 80 ms, a genuine user change away from restored value MUST still emit immediately!
        clockNs += 5_000_000
        backend.simulateExternalUserChange(volume: 0.75, muted: false)
        controller.flushCallbacksForTesting()
        #expect(events.snapshot().count == 1)
        #expect(abs(events.snapshot()[0].0 - 0.75) < 0.001)
        #expect(events.snapshot()[0].1 == false)

        controller.stop()
        #expect(!backend.stats().defaultListener)
        #expect(!backend.stats().deviceListener)
    }

    @Test("masterSync with emitCurrentSnapshot immediately emits current hardware state")
    func masterSyncEmitCurrentSnapshot() {
        let backend = MockSystemVolumeBackend(
            defaultDeviceID: 100,
            devices: [100: .init(volume: 0.625, muted: false)]
        )
        let controller = SystemVolumeController(backend: backend)
        let events = LockedEvents<(Float, Bool)>()
        controller.onMasterVolumeChanged = { vol, muted in
            events.append((vol, muted))
        }

        controller.setMode(.masterSync, emitCurrentSnapshot: true)
        controller.flushCallbacksForTesting()

        #expect(events.snapshot().count == 1)
        #expect(abs(events.snapshot()[0].0 - 0.625) < 0.001)
        #expect(events.snapshot()[0].1 == false)

        controller.stop()
    }

    @Test("slaveLock saves original volume, enforces target, reverts tamper immediately, and restores on stop")
    func slaveLockSaveEnforceRevertAndRestoreOnStop() {
        var clockNs: UInt64 = 1_000_000_000
        let backend = MockSystemVolumeBackend(
            defaultDeviceID: 100,
            devices: [100: .init(volume: 0.4, muted: false)]
        )
        let controller = SystemVolumeController(backend: backend, nowNs: { clockNs })
        let revertEvents = LockedEvents<Void>()
        controller.onVolumeLockReverted = {
            revertEvents.append(())
        }

        // Enter .slaveLock -> saves original (0.4, false)
        controller.setMode(.slaveLock)
        controller.flushCallbacksForTesting()
        #expect(abs(backend.deviceState(100)!.volume - 0.4) < 0.001)
        #expect(backend.deviceState(100)!.muted == false)

        // Apply Master target (0.75, false) -> writes to hardware without triggering revert loop
        controller.applyRemoteTarget(volume: 0.75, muted: false)
        controller.flushCallbacksForTesting()
        #expect(abs(backend.deviceState(100)!.volume - 0.75) < 0.001)
        #expect(backend.deviceState(100)!.muted == false)
        #expect(revertEvents.snapshot().isEmpty)
        let writesAfterApply = backend.stats().volumeWrites

        // Simulate local user pressing F11 to 0.25 just 2 ms later -> MUST revert immediately!
        clockNs += 2_000_000
        backend.simulateExternalUserChange(volume: 0.25)
        controller.flushCallbacksForTesting()
        #expect(abs(backend.deviceState(100)!.volume - 0.75) < 0.001)
        #expect(backend.deviceState(100)!.muted == false)
        #expect(revertEvents.snapshot().count == 1)
        #expect(backend.stats().volumeWrites == writesAfterApply + 1)

        // Simulate local user pressing Mute key -> MUST revert mute immediately!
        clockNs += 5_000_000
        backend.simulateExternalUserChange(muted: true)
        controller.flushCallbacksForTesting()
        #expect(backend.deviceState(100)!.muted == false)
        #expect(revertEvents.snapshot().count == 2)

        // Tiny sub-tolerance hardware jitter (within 0.015) does NOT cause spurious reverts
        clockNs += 200_000_000
        backend.simulateExternalUserChange(volume: 0.755)
        controller.flushCallbacksForTesting()
        #expect(revertEvents.snapshot().count == 2)

        // stop() removes listeners and restores original (0.4, false)
        controller.stop()
        controller.flushCallbacksForTesting()
        #expect(controller.currentMode == .detached)
        #expect(abs(backend.deviceState(100)!.volume - 0.4) < 0.001)
        #expect(backend.deviceState(100)!.muted == false)
        #expect(!backend.stats().defaultListener)
        #expect(!backend.stats().deviceListener)
    }

    @Test("slaveLock to detached transition restores original volume and deinit restores if stopped implicitly")
    func slaveLockToDetachedAndDeinitRestore() {
        let backend = MockSystemVolumeBackend(
            defaultDeviceID: 100,
            devices: [100: .init(volume: 0.35, muted: true)]
        )

        do {
            let controller = SystemVolumeController(backend: backend)
            // Apply target BEFORE entering .slaveLock -> should be enforced once .slaveLock begins
            controller.applyRemoteTarget(volume: 0.85, muted: false)
            #expect(abs(backend.deviceState(100)!.volume - 0.35) < 0.001)
            #expect(backend.deviceState(100)!.muted == true)

            controller.setMode(.slaveLock)
            controller.flushCallbacksForTesting()
            #expect(abs(backend.deviceState(100)!.volume - 0.85) < 0.001)
            #expect(backend.deviceState(100)!.muted == false)

            // Transition .slaveLock -> .detached restores (0.35, true)
            controller.setMode(.detached)
            controller.flushCallbacksForTesting()
            #expect(abs(backend.deviceState(100)!.volume - 0.35) < 0.001)
            #expect(backend.deviceState(100)!.muted == true)
            #expect(!backend.stats().defaultListener)
            #expect(!backend.stats().deviceListener)

            // Re-enter .slaveLock and let controller deallocate without explicit stop()
            controller.setMode(.slaveLock)
            controller.applyRemoteTarget(volume: 0.9, muted: false)
            controller.flushCallbacksForTesting()
            #expect(abs(backend.deviceState(100)!.volume - 0.9) < 0.001)
        }

        // deinit restored original (0.35, true) and detached all listeners
        #expect(abs(backend.deviceState(100)!.volume - 0.35) < 0.001)
        #expect(backend.deviceState(100)!.muted == true)
        #expect(!backend.stats().defaultListener)
        #expect(!backend.stats().deviceListener)
    }

    @Test("Output device switch while in slaveLock restores old device and locks new device")
    func outputDeviceSwitchDuringSlaveLock() {
        let backend = MockSystemVolumeBackend(
            defaultDeviceID: 100,
            devices: [
                100: .init(volume: 0.3, muted: false),
                200: .init(volume: 0.5, muted: true)
            ]
        )
        let controller = SystemVolumeController(backend: backend)
        let revertEvents = LockedEvents<Void>()
        controller.onVolumeLockReverted = { revertEvents.append(()) }

        controller.setMode(.slaveLock)
        controller.applyRemoteTarget(volume: 0.8, muted: false)
        controller.flushCallbacksForTesting()
        #expect(abs(backend.deviceState(100)!.volume - 0.8) < 0.001)
        #expect(abs(backend.deviceState(200)!.volume - 0.5) < 0.001)

        // Switch default output device from 100 -> 200 (e.g. user plugs in headphones)
        backend.simulateDefaultDeviceSwitch(to: 200)
        controller.flushCallbacksForTesting()

        // Old device 100 was restored to its original (0.3, false)
        #expect(abs(backend.deviceState(100)!.volume - 0.3) < 0.001)
        #expect(backend.deviceState(100)!.muted == false)
        // New device 200 is now locked to Master's target (0.8, false)
        #expect(abs(backend.deviceState(200)!.volume - 0.8) < 0.001)
        #expect(backend.deviceState(200)!.muted == false)

        // Tampering with new device 200 reverts immediately
        backend.simulateExternalUserChange(deviceID: 200, volume: 0.1)
        controller.flushCallbacksForTesting()
        #expect(abs(backend.deviceState(200)!.volume - 0.8) < 0.001)
        #expect(revertEvents.snapshot().count == 1)

        // Stopping restores device 200 to its saved original (0.5, true)
        controller.stop()
        controller.flushCallbacksForTesting()
        #expect(abs(backend.deviceState(200)!.volume - 0.5) < 0.001)
        #expect(backend.deviceState(200)!.muted == true)
    }

    @Test("Coarse-quantizing DAC does not oscillate on self-write echoes in slaveLock")
    func coarseQuantizingDACNoOscillation() {
        var clockNs: UInt64 = 5_000_000_000
        // Quantizes in 0.05 steps so target 0.725 settles at 0.75 (delta 0.025 > tolerance 0.015)
        let backend = MockSystemVolumeBackend(
            defaultDeviceID: 100,
            devices: [100: .init(volume: 0.4, muted: false, quantizeStep: 0.05)]
        )
        let controller = SystemVolumeController(backend: backend, nowNs: { clockNs })
        let revertEvents = LockedEvents<Void>()
        controller.onVolumeLockReverted = { revertEvents.append(()) }

        controller.setMode(.slaveLock)
        controller.applyRemoteTarget(volume: 0.725, muted: false)
        controller.flushCallbacksForTesting()

        // Must NOT loop or fire onVolumeLockReverted for the DAC's quantized settled value
        #expect(backend.stats().volumeWrites == 1)
        #expect(revertEvents.snapshot().isEmpty)
        #expect(abs(backend.deviceState(100)!.volume - 0.75) < 0.001)

        // Genuine user move away from settled value still reverts immediately
        clockNs += 5_000_000
        backend.simulateExternalUserChange(volume: 0.20)
        controller.flushCallbacksForTesting()
        #expect(abs(backend.deviceState(100)!.volume - 0.75) < 0.001)
        #expect(revertEvents.snapshot().count == 1)

        controller.stop()
    }

    @Test("NaN, infinity, and out-of-range remote volumes clamp safely to 0.0...1.0")
    func remoteVolumeClamping() {
        let backend = MockSystemVolumeBackend(
            defaultDeviceID: 100,
            devices: [100: .init(volume: 0.5, muted: false)]
        )
        let controller = SystemVolumeController(backend: backend)
        controller.setMode(.slaveLock)

        controller.applyRemoteTarget(volume: 1.75, muted: false)
        controller.flushCallbacksForTesting()
        #expect(backend.deviceState(100)!.volume == 1.0)

        controller.applyRemoteTarget(volume: -0.5, muted: false)
        controller.flushCallbacksForTesting()
        #expect(backend.deviceState(100)!.volume == 0.0)

        controller.applyRemoteTarget(volume: .nan, muted: false)
        controller.flushCallbacksForTesting()
        #expect(backend.deviceState(100)!.volume == 0.0)

        controller.applyRemoteTarget(volume: .infinity, muted: false)
        controller.flushCallbacksForTesting()
        #expect(backend.deviceState(100)!.volume == 0.0)

        controller.applyRemoteTarget(volume: -.infinity, muted: true)
        controller.flushCallbacksForTesting()
        #expect(backend.deviceState(100)!.volume == 0.0)
        #expect(backend.deviceState(100)!.muted == true)

        controller.stop()
        #expect(abs(backend.deviceState(100)!.volume - 0.5) < 0.001)
        #expect(backend.deviceState(100)!.muted == false)
    }

    @Test("Fast F11 tamper inside 80 ms window reverts immediately and coarse DAC stays stable past 80 ms")
    func fastTamperWithinWindowAndCoarseDACLongTermStability() {
        var clockNs: UInt64 = 10_000_000_000
        let backend = MockSystemVolumeBackend(
            defaultDeviceID: 100,
            devices: [100: .init(volume: 0.4, muted: false)]
        )
        let controller = SystemVolumeController(backend: backend, nowNs: { clockNs })
        let revertEvents = LockedEvents<Void>()
        controller.onVolumeLockReverted = { revertEvents.append(()) }

        controller.setMode(.slaveLock)
        controller.applyRemoteTarget(volume: 0.50, muted: false)
        controller.flushCallbacksForTesting()
        #expect(abs(backend.deviceState(100)!.volume - 0.50) < 0.001)
        #expect(revertEvents.snapshot().isEmpty)

        // 30 ms later (well inside 80 ms suppression window), user presses F11 to 0.4375 (-1 step)
        clockNs += 30_000_000
        backend.simulateExternalUserChange(volume: 0.4375)
        controller.flushCallbacksForTesting()
        #expect(abs(backend.deviceState(100)!.volume - 0.50) < 0.001)
        #expect(revertEvents.snapshot().count == 1)
        controller.stop()

        // Coarse-quantizing DAC (0.05 step): target 0.725 settles at 0.75
        let coarseBackend = MockSystemVolumeBackend(
            defaultDeviceID: 100,
            devices: [100: .init(volume: 0.4, muted: false, quantizeStep: 0.05)]
        )
        let coarseController = SystemVolumeController(backend: coarseBackend, nowNs: { clockNs })
        let coarseReverts = LockedEvents<Void>()
        coarseController.onVolumeLockReverted = { coarseReverts.append(()) }

        coarseController.setMode(.slaveLock)
        coarseController.applyRemoteTarget(volume: 0.725, muted: false)
        coarseController.flushCallbacksForTesting()
        #expect(coarseBackend.stats().volumeWrites == 1)
        #expect(coarseReverts.snapshot().isEmpty)

        // 500 ms later (well AFTER 80 ms window), a spurious notification at settled 0.75 MUST NOT revert!
        clockNs += 500_000_000
        coarseBackend.simulateExternalUserChange(volume: 0.75)
        coarseController.flushCallbacksForTesting()
        #expect(coarseBackend.stats().volumeWrites == 1)
        #expect(coarseReverts.snapshot().isEmpty)

        // Genuine 1-step tamper to 0.70 still reverts immediately
        clockNs += 5_000_000
        coarseBackend.simulateExternalUserChange(volume: 0.70)
        coarseController.flushCallbacksForTesting()
        #expect(abs(coarseBackend.deviceState(100)!.volume - 0.75) < 0.001)
        #expect(coarseReverts.snapshot().count == 1)
        coarseController.stop()
    }

    @Test("Switching default device to nil restores old device cleanly without stale re-lock")
    func defaultDeviceSwitchToNilRestoresWithoutStaleRelock() {
        let backend = MockSystemVolumeBackend(
            defaultDeviceID: 100,
            devices: [100: .init(volume: 0.35, muted: false)]
        )
        let controller = SystemVolumeController(backend: backend)
        let revertEvents = LockedEvents<Void>()
        controller.onVolumeLockReverted = { revertEvents.append(()) }

        controller.setMode(.slaveLock)
        controller.applyRemoteTarget(volume: 0.85, muted: true)
        controller.flushCallbacksForTesting()
        #expect(abs(backend.deviceState(100)!.volume - 0.85) < 0.001)
        #expect(backend.deviceState(100)!.muted == true)

        // Default output becomes nil (while old device 100 still exists momentarily)
        backend.simulateDefaultDeviceSwitch(to: nil)
        controller.flushCallbacksForTesting()

        // Old device 100 MUST stay restored to (0.35, false) and NOT get re-locked!
        #expect(abs(backend.deviceState(100)!.volume - 0.35) < 0.001)
        #expect(backend.deviceState(100)!.muted == false)
        #expect(revertEvents.snapshot().isEmpty)

        controller.stop()
    }

    @Test("Read-only hardware and rapid-revert oscillation circuit breaker behave safely")
    func readOnlyHardwareAndRapidRevertCircuitBreaker() {
        var clockNs: UInt64 = 1_000_000_000

        // 1. Read-only device (writes fail) must not emit spurious onVolumeLockReverted
        let readOnlyBackend = MockSystemVolumeBackend(
            defaultDeviceID: 100,
            devices: [100: .init(volume: 0.5, muted: false, volumeWriteFails: true, muteWriteFails: true)]
        )
        let roController = SystemVolumeController(backend: readOnlyBackend, nowNs: { clockNs })
        let roReverts = LockedEvents<Void>()
        roController.onVolumeLockReverted = { roReverts.append(()) }

        roController.setMode(.slaveLock)
        roController.applyRemoteTarget(volume: 0.8, muted: false)
        roController.flushCallbacksForTesting()

        clockNs += 10_000_000
        readOnlyBackend.simulateExternalUserChange(volume: 0.2)
        roController.flushCallbacksForTesting()
        #expect(roReverts.snapshot().isEmpty)
        roController.stop()

        // 2. Rapid runaway oscillation within 100 ms trips burst circuit breaker
        let backend = MockSystemVolumeBackend(
            defaultDeviceID: 100,
            devices: [100: .init(volume: 0.5, muted: false)]
        )
        let controller = SystemVolumeController(backend: backend, nowNs: { clockNs })
        let reverts = LockedEvents<Void>()
        controller.onVolumeLockReverted = { reverts.append(()) }

        controller.setMode(.slaveLock)
        controller.applyRemoteTarget(volume: 0.75, muted: false)
        controller.flushCallbacksForTesting()

        // Simulate 20 runaway tamper events 1 ms apart (1000 Hz driver oscillation)
        for _ in 0..<20 {
            clockNs += 1_000_000
            backend.simulateExternalUserChange(volume: 0.25)
            controller.flushCallbacksForTesting()
        }
        #expect(reverts.snapshot().count == SystemVolumeController.maxRevertsInBurstWindow)

        // New applyRemoteTarget resets the circuit breaker immediately
        controller.applyRemoteTarget(volume: 0.60, muted: false)
        controller.flushCallbacksForTesting()
        clockNs += 5_000_000
        backend.simulateExternalUserChange(volume: 0.20)
        controller.flushCallbacksForTesting()
        #expect(reverts.snapshot().count == SystemVolumeController.maxRevertsInBurstWindow + 1)
        #expect(abs(backend.deviceState(100)!.volume - 0.60) < 0.001)

        controller.stop()
    }

    @Test("Releasing last reference during workQueue listener callback or calling stop() from user callback never deadlocks")
    func deinitOnWorkQueueAndStopInsideCallbackNoDeadlock() {
        // 1. Calling stop() from inside onVolumeLockReverted must not deadlock
        let backend1 = MockSystemVolumeBackend(
            defaultDeviceID: 100,
            devices: [100: .init(volume: 0.3, muted: false)]
        )
        let controller1 = SystemVolumeController(backend: backend1)
        let stoppedSem = DispatchSemaphore(value: 0)
        controller1.onVolumeLockReverted = {
            controller1.stop()
            stoppedSem.signal()
        }
        controller1.setMode(.slaveLock)
        controller1.applyRemoteTarget(volume: 0.8, muted: false)
        controller1.flushCallbacksForTesting()

        backend1.simulateExternalUserChange(volume: 0.2)
        #expect(stoppedSem.wait(timeout: .now() + 2.0) == .success)
        #expect(controller1.currentMode == .detached)
        #expect(abs(backend1.deviceState(100)!.volume - 0.3) < 0.001)

        // 2. Dropping the last external reference while workQueue holds the only temporary strong
        //    reference forces deinit -> stop() to execute ON workQueue; must NOT deadlock!
        let backend2 = MockSystemVolumeBackend(
            defaultDeviceID: 100,
            devices: [100: .init(volume: 0.45, muted: false)]
        )
        var controller2: SystemVolumeController? = SystemVolumeController(backend: backend2)
        controller2?.setMode(.slaveLock)
        controller2?.applyRemoteTarget(volume: 0.9, muted: false)
        controller2?.flushCallbacksForTesting()

        let inReadSem = DispatchSemaphore(value: 0)
        let releaseDoneSem = DispatchSemaphore(value: 0)
        let hookFired = LockedEvents<Bool>()
        backend2.onReadVolumeHook = {
            if hookFired.snapshot().isEmpty {
                hookFired.append(true)
                inReadSem.signal()
                _ = releaseDoneSem.wait(timeout: .now() + 2.0)
            }
        }

        // Trigger HAL listener on workQueue
        backend2.simulateExternalUserChange(volume: 0.2)
        #expect(inReadSem.wait(timeout: .now() + 2.0) == .success)
        // Release external reference while workQueue is inside handleDeviceVolumeOrMuteChangedOnQueue
        controller2 = nil
        releaseDoneSem.signal()

        // Wait briefly for deinit on workQueue to complete and verify restoration + listener cleanup
        let deadline = Date().addingTimeInterval(2.0)
        while backend2.stats().defaultListener && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        #expect(!backend2.stats().defaultListener)
        #expect(!backend2.stats().deviceListener)
        #expect(abs(backend2.deviceState(100)!.volume - 0.45) < 0.001)
    }
}
