import AudioToolbox
import CoreAudio
import Foundation
import MeshCore

// MARK: - VolumeControlMode

/// Operating mode for macOS hardware system volume synchronization and locking.
public enum VolumeControlMode: Equatable, Sendable {
    /// Detached: neither forwards hardware volume changes nor enforces remote targets.
    case detached
    /// Master sync: observes hardware F11/F12/Mute changes on the default output device
    /// and forwards them via `SystemVolumeController.onMasterVolumeChanged`.
    case masterSync
    /// Slave lock: enforces the Master's `(volume, muted)` target on the default output
    /// device, immediately reverts local F11/F12/Mute tamper attempts, and restores the
    /// user's original volume/mute when leaving `.slaveLock` or calling `stop()`.
    case slaveLock
}

// MARK: - SystemVolumeSnapshot

/// Point-in-time snapshot of the default macOS audio output device's hardware volume and mute state.
public struct SystemVolumeSnapshot: Equatable, Sendable {
    /// Normalized hardware output volume in `0.0...1.0`.
    public let volume: Float
    /// Hardware output mute state (`true` when muted).
    public let muted: Bool
    /// `true` when the active default output device exposes readable hardware volume/mute control.
    public let isAvailable: Bool

    public init(volume: Float, muted: Bool, isAvailable: Bool) {
        self.volume = SystemVolumeController.clampVolume(volume)
        self.muted = muted
        self.isAvailable = isAvailable
    }
}

// MARK: - SystemVolumeBackend

/// Hardware abstraction backing `SystemVolumeController` so CoreAudio HAL calls can be
/// swapped for a deterministic mock in unit tests without mutating host speakers.
public protocol SystemVolumeBackend: AnyObject {
    /// Returns the active default output `AudioDeviceID`, or `nil` if unavailable.
    func defaultOutputDeviceID() -> AudioDeviceID?
    /// Reads normalized output volume (`0.0...1.0`) for `deviceID`, or `nil` if unsupported.
    func readVolume(deviceID: AudioDeviceID) -> Float?
    /// Writes normalized output volume (`0.0...1.0`) for `deviceID`. Returns `true` on success.
    @discardableResult
    func writeVolume(_ volume: Float, deviceID: AudioDeviceID) -> Bool
    /// Reads output mute state for `deviceID`, or `nil` if unsupported.
    func readMute(deviceID: AudioDeviceID) -> Bool?
    /// Writes output mute state for `deviceID`. Returns `true` on success.
    @discardableResult
    func writeMute(_ muted: Bool, deviceID: AudioDeviceID) -> Bool

    /// Registers or removes (`handler == nil`) a listener for default output device switches.
    func setDefaultDeviceChangeHandler(
        on queue: DispatchQueue,
        handler: (() -> Void)?
    )

    /// Registers or removes (`deviceID == nil` or `handler == nil`) volume/mute listeners on `deviceID`.
    func setDeviceVolumeChangeHandler(
        for deviceID: AudioDeviceID?,
        on queue: DispatchQueue,
        handler: ((AudioDeviceID) -> Void)?
    )
}

// MARK: - CoreAudioVolumeBackend

/// Production `SystemVolumeBackend` backed by CoreAudio HAL & AudioHardwareService (macOS 13.0+).
///
/// Uses `kAudioHardwareServiceDeviceProperty_VirtualMainVolume` on the main output element
/// and automatically falls back to `kAudioDevicePropertyVolumeScalar` (main element, then
/// stereo channels 1 & 2) for external USB DACs whose main element is not directly settable.
public final class CoreAudioVolumeBackend: SystemVolumeBackend, @unchecked Sendable {

    private let listenerLock = NSLock()
    private var defaultListenerBlock: AudioObjectPropertyListenerBlock?
    private var defaultListenerQueue: DispatchQueue?

    private var observedDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var observedAddresses: [AudioObjectPropertyAddress] = []
    private var deviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var deviceListenerQueue: DispatchQueue?

    public init() {}

    deinit {
        listenerLock.lock()
        removeDefaultDeviceListenerLocked()
        removeDeviceVolumeListenersLocked()
        listenerLock.unlock()
    }

    public func defaultOutputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceID
        )
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return nil
        }
        return deviceID
    }

    public func readVolume(deviceID: AudioDeviceID) -> Float? {
        guard deviceID != AudioDeviceID(kAudioObjectUnknown) else { return nil }

        // 1. Preferred: VirtualMainVolume on Output/Main
        if let v = readFloat32Property(
            deviceID: deviceID,
            selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            element: kAudioObjectPropertyElementMain
        ) {
            return SystemVolumeController.clampVolume(v)
        }

        // 2. Fallback: VolumeScalar on Output/Main
        if let v = readFloat32Property(
            deviceID: deviceID,
            selector: kAudioDevicePropertyVolumeScalar,
            element: kAudioObjectPropertyElementMain
        ) {
            return SystemVolumeController.clampVolume(v)
        }

        // 3. Fallback: VolumeScalar on stereo channels 1 and 2 (external DACs)
        let ch1 = readFloat32Property(
            deviceID: deviceID,
            selector: kAudioDevicePropertyVolumeScalar,
            element: 1
        )
        let ch2 = readFloat32Property(
            deviceID: deviceID,
            selector: kAudioDevicePropertyVolumeScalar,
            element: 2
        )
        switch (ch1, ch2) {
        case let (v1?, v2?):
            return SystemVolumeController.clampVolume((v1 + v2) * 0.5)
        case let (v1?, nil):
            return SystemVolumeController.clampVolume(v1)
        case let (nil, v2?):
            return SystemVolumeController.clampVolume(v2)
        case (nil, nil):
            return nil
        }
    }

    @discardableResult
    public func writeVolume(_ volume: Float, deviceID: AudioDeviceID) -> Bool {
        guard deviceID != AudioDeviceID(kAudioObjectUnknown) else { return false }
        let clamped = SystemVolumeController.clampVolume(volume)

        // 1. Preferred: VirtualMainVolume on Output/Main
        if writeFloat32PropertyIfSettable(
            clamped,
            deviceID: deviceID,
            selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            element: kAudioObjectPropertyElementMain
        ) {
            return true
        }

        // 2. Fallback: VolumeScalar on Output/Main
        if writeFloat32PropertyIfSettable(
            clamped,
            deviceID: deviceID,
            selector: kAudioDevicePropertyVolumeScalar,
            element: kAudioObjectPropertyElementMain
        ) {
            return true
        }

        // 3. Fallback: VolumeScalar on channels 1 and 2 (external DACs)
        let wrote1 = writeFloat32PropertyIfSettable(
            clamped,
            deviceID: deviceID,
            selector: kAudioDevicePropertyVolumeScalar,
            element: 1
        )
        let wrote2 = writeFloat32PropertyIfSettable(
            clamped,
            deviceID: deviceID,
            selector: kAudioDevicePropertyVolumeScalar,
            element: 2
        )
        return wrote1 || wrote2
    }

    public func readMute(deviceID: AudioDeviceID) -> Bool? {
        guard deviceID != AudioDeviceID(kAudioObjectUnknown) else { return nil }

        if let m = readUInt32Property(
            deviceID: deviceID,
            selector: kAudioDevicePropertyMute,
            element: kAudioObjectPropertyElementMain
        ) {
            return m != 0
        }

        let ch1 = readUInt32Property(deviceID: deviceID, selector: kAudioDevicePropertyMute, element: 1)
        let ch2 = readUInt32Property(deviceID: deviceID, selector: kAudioDevicePropertyMute, element: 2)
        switch (ch1, ch2) {
        case let (m1?, m2?):
            return m1 != 0 && m2 != 0
        case let (m1?, nil):
            return m1 != 0
        case let (nil, m2?):
            return m2 != 0
        case (nil, nil):
            return nil
        }
    }

    @discardableResult
    public func writeMute(_ muted: Bool, deviceID: AudioDeviceID) -> Bool {
        guard deviceID != AudioDeviceID(kAudioObjectUnknown) else { return false }
        let rawValue: UInt32 = muted ? 1 : 0

        if writeUInt32PropertyIfSettable(
            rawValue,
            deviceID: deviceID,
            selector: kAudioDevicePropertyMute,
            element: kAudioObjectPropertyElementMain
        ) {
            return true
        }

        let wrote1 = writeUInt32PropertyIfSettable(
            rawValue,
            deviceID: deviceID,
            selector: kAudioDevicePropertyMute,
            element: 1
        )
        let wrote2 = writeUInt32PropertyIfSettable(
            rawValue,
            deviceID: deviceID,
            selector: kAudioDevicePropertyMute,
            element: 2
        )
        return wrote1 || wrote2
    }

    public func setDefaultDeviceChangeHandler(
        on queue: DispatchQueue,
        handler: (() -> Void)?
    ) {
        listenerLock.lock()
        defer { listenerLock.unlock() }

        removeDefaultDeviceListenerLocked()

        guard let handler else { return }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            handler()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            queue,
            block
        )
        if status == noErr {
            self.defaultListenerBlock = block
            self.defaultListenerQueue = queue
        }
    }

    public func setDeviceVolumeChangeHandler(
        for deviceID: AudioDeviceID?,
        on queue: DispatchQueue,
        handler: ((AudioDeviceID) -> Void)?
    ) {
        listenerLock.lock()
        defer { listenerLock.unlock() }

        removeDeviceVolumeListenersLocked()

        guard let deviceID,
              deviceID != AudioDeviceID(kAudioObjectUnknown),
              let handler else {
            return
        }

        let candidateAddresses: [AudioObjectPropertyAddress] = [
            AudioObjectPropertyAddress(
                mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: 1
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: 2
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: 1
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: 2
            )
        ]

        let block: AudioObjectPropertyListenerBlock = { _, _ in
            handler(deviceID)
        }

        var installed: [AudioObjectPropertyAddress] = []
        for var address in candidateAddresses {
            guard AudioObjectHasProperty(deviceID, &address) else { continue }
            let status = AudioObjectAddPropertyListenerBlock(deviceID, &address, queue, block)
            if status == noErr {
                installed.append(address)
            }
        }

        if !installed.isEmpty {
            self.observedDeviceID = deviceID
            self.observedAddresses = installed
            self.deviceListenerBlock = block
            self.deviceListenerQueue = queue
        }
    }

    // MARK: - Private CoreAudio Property Helpers

    private func removeDefaultDeviceListenerLocked() {
        guard let block = defaultListenerBlock, let queue = defaultListenerQueue else {
            defaultListenerBlock = nil
            defaultListenerQueue = nil
            return
        }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            queue,
            block
        )
        defaultListenerBlock = nil
        defaultListenerQueue = nil
    }

    private func removeDeviceVolumeListenersLocked() {
        guard let block = deviceListenerBlock,
              let queue = deviceListenerQueue,
              observedDeviceID != AudioDeviceID(kAudioObjectUnknown) else {
            observedDeviceID = AudioDeviceID(kAudioObjectUnknown)
            observedAddresses.removeAll()
            deviceListenerBlock = nil
            deviceListenerQueue = nil
            return
        }
        for var address in observedAddresses {
            AudioObjectRemovePropertyListenerBlock(observedDeviceID, &address, queue, block)
        }
        observedDeviceID = AudioDeviceID(kAudioObjectUnknown)
        observedAddresses.removeAll()
        deviceListenerBlock = nil
        deviceListenerQueue = nil
    }

    private func readFloat32Property(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        element: AudioObjectPropertyElement
    ) -> Float32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var value: Float32 = 0.0
        var dataSize = UInt32(MemoryLayout<Float32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &value)
        guard status == noErr, value.isFinite else { return nil }
        return value
    }

    private func writeFloat32PropertyIfSettable(
        _ value: Float32,
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        element: AudioObjectPropertyElement
    ) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr,
              settable.boolValue else {
            return false
        }
        var mutableValue = value
        let status = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<Float32>.size),
            &mutableValue
        )
        return status == noErr
    }

    private func readUInt32Property(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        element: AudioObjectPropertyElement
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var value: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &value)
        return status == noErr ? value : nil
    }

    private func writeUInt32PropertyIfSettable(
        _ value: UInt32,
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        element: AudioObjectPropertyElement
    ) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr,
              settable.boolValue else {
            return false
        }
        var mutableValue = value
        let status = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &mutableValue
        )
        return status == noErr
    }
}

// MARK: - SystemVolumeController

/// Synchronizes and/or locks macOS hardware system volume (`F11`/`F12`/`Mute`) across MeshAudio nodes.
///
/// Thread safety:
/// - All hardware reads, writes, and HAL listener notifications are serialized on a private
///   dedicated `workQueue`, ensuring CoreAudio objects are never mutated synchronously inside
///   a HAL callback thread.
/// - Public user callbacks (`onMasterVolumeChanged`, `onVolumeLockReverted`) are dispatched
///   asynchronously onto a separate serial `callbackQueue` so callers can safely query or
///   reconfigure `SystemVolumeController` inside those callbacks without deadlocking.
public final class SystemVolumeController: @unchecked Sendable {

    /// Volume comparison tolerance (macOS full step is `1/16 = 0.0625`, quarter step is `1/64 = 0.015625`).
    public static let volumeTolerance: Float = 0.015
    /// Brief suppression window (80 ms) to ignore delayed self-write echoes while still reverting
    /// genuine local tamper attempts immediately.
    internal static let selfWriteSuppressionNs: UInt64 = 80_000_000
    /// Maximum plausible DAC quantization deviation treated as a settled target value.
    private static let maxQuantizationTolerance: Float = 0.10
    /// Anti-oscillation circuit breaker: trip cooldown if a buggy/fighting driver triggers more
    /// than `maxRevertsInBurstWindow` reverts inside `revertBurstWindowNs` (>80 reverts/sec).
    internal static let revertBurstWindowNs: UInt64 = 100_000_000
    internal static let maxRevertsInBurstWindow: Int = 8
    internal static let revertCooldownNs: UInt64 = 250_000_000

    private static let workQueueKey = DispatchSpecificKey<UInt8>()

    private struct SavedDeviceState {
        let deviceID: AudioDeviceID
        let volume: Float?
        let muted: Bool?
    }

    private struct ProgrammaticWriteRecord {
        let deviceID: AudioDeviceID
        let settledVolume: Float?
        let settledMuted: Bool?
        let timestampNs: UInt64
    }

    private struct SettledTargetState {
        let deviceID: AudioDeviceID
        let targetVolume: Float
        let targetMuted: Bool
        let settledVolume: Float?
        let settledMuted: Bool?
    }

    private let backend: SystemVolumeBackend
    private let nowNs: () -> UInt64
    private let workQueue = DispatchQueue(label: "com.meshaudio.volume.work", qos: .userInitiated)
    private let callbackQueue = DispatchQueue(label: "com.meshaudio.volume.callback", qos: .userInitiated)

    // Protected by callbackLock so properties can be assigned/read from any thread safely
    private let callbackLock = NSLock()
    private var _onMasterVolumeChanged: ((Float, Bool) -> Void)?
    private var _onVolumeLockReverted: (() -> Void)?

    // State exclusively accessed on workQueue
    private var mode: VolumeControlMode = .detached
    private var observedDeviceID: AudioDeviceID?
    private var targetVolume: Float?
    private var targetMuted: Bool?
    private var savedOriginal: SavedDeviceState?
    private var lastProgrammaticWrite: ProgrammaticWriteRecord?
    private var settledTarget: SettledTargetState?
    private var lastEmittedMasterVolume: Float?
    private var lastEmittedMasterMuted: Bool?
    private var recentRevertTimestampsNs: [UInt64] = []
    private var revertCooldownUntilNs: UInt64?

    /// Called on a dedicated serial callback queue whenever the user changes hardware
    /// volume/mute while in `.masterSync` mode (never fired for programmatic writes).
    public var onMasterVolumeChanged: ((Float, Bool) -> Void)? {
        get {
            callbackLock.lock()
            defer { callbackLock.unlock() }
            return _onMasterVolumeChanged
        }
        set {
            callbackLock.lock()
            _onMasterVolumeChanged = newValue
            callbackLock.unlock()
        }
    }

    /// Called on a dedicated serial callback queue whenever a local volume/mute tamper
    /// attempt was detected and reverted while in `.slaveLock` mode.
    public var onVolumeLockReverted: (() -> Void)? {
        get {
            callbackLock.lock()
            defer { callbackLock.unlock() }
            return _onVolumeLockReverted
        }
        set {
            callbackLock.lock()
            _onVolumeLockReverted = newValue
            callbackLock.unlock()
        }
    }

    /// Creates a `SystemVolumeController` backed by `CoreAudioVolumeBackend` (or a custom backend for testing).
    public convenience init(backend: SystemVolumeBackend? = nil) {
        self.init(backend: backend ?? CoreAudioVolumeBackend(), nowNs: MonotonicClock.nowNs)
    }

    internal init(backend: SystemVolumeBackend, nowNs: @escaping () -> UInt64) {
        self.backend = backend
        self.nowNs = nowNs
        self.workQueue.setSpecific(key: Self.workQueueKey, value: 1)
    }

    deinit {
        stop()
    }

    private func performOnWorkQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: Self.workQueueKey) != nil {
            return body()
        }
        return workQueue.sync(execute: body)
    }

    // MARK: - Public API

    /// Clamps a volume scalar to `[0.0, 1.0]`, mapping `NaN` / `±inf` safely to `0.0`.
    public static func clampVolume(_ volume: Float) -> Float {
        guard volume.isFinite else { return 0.0 }
        return min(max(volume, 0.0), 1.0)
    }

    /// Returns the currently active `VolumeControlMode`.
    public var currentMode: VolumeControlMode {
        performOnWorkQueue { mode }
    }

    /// Reads the current default output device's hardware volume and mute state.
    public func currentSnapshot() -> SystemVolumeSnapshot {
        performOnWorkQueue {
            readCurrentSnapshotOnQueue()
        }
    }

    /// Transitions the controller into `newMode`.
    ///
    /// - Parameters:
    ///   - newMode: Desired volume control mode.
    ///   - emitCurrentSnapshot: When transitioning into `.masterSync`, if `true` and hardware
    ///     volume is available, emits the current snapshot immediately via `onMasterVolumeChanged`.
    public func setMode(_ newMode: VolumeControlMode, emitCurrentSnapshot: Bool = false) {
        performOnWorkQueue {
            setModeOnQueue(newMode, emitCurrentSnapshot: emitCurrentSnapshot)
        }
    }

    /// Stores the Master's desired hardware `(volume, muted)` target (clamping `volume` to
    /// `0.0...1.0`, `NaN`-safe). When currently in `.slaveLock`, immediately writes the target
    /// to hardware with self-write suppression.
    public func applyRemoteTarget(volume: Float, muted: Bool) {
        let clampedVolume = Self.clampVolume(volume)
        performOnWorkQueue {
            targetVolume = clampedVolume
            targetMuted = muted
            settledTarget = nil
            resetRevertRateLimiterOnQueue()

            guard mode == .slaveLock else { return }
            guard let deviceID = currentObservedOrDefaultDeviceOnQueue() else { return }
            if savedOriginal == nil {
                saveOriginalStateOnQueue(deviceID: deviceID)
            }
            _ = writeTargetOnQueue(
                deviceID: deviceID,
                volume: clampedVolume,
                muted: muted,
                writeVolume: true,
                writeMute: true
            )
        }
    }

    /// Removes all hardware listeners, restores any saved pre-lock volume/mute state,
    /// and resets the controller to `.detached`. Idempotent and safe to call repeatedly.
    public func stop() {
        performOnWorkQueue {
            let previousMode = mode
            removeAllListenersOnQueue()
            restoreSavedOriginalIfNeededOnQueue()
            mode = .detached
            observedDeviceID = nil
            targetVolume = nil
            targetMuted = nil
            lastProgrammaticWrite = nil
            settledTarget = nil
            lastEmittedMasterVolume = nil
            lastEmittedMasterMuted = nil
            resetRevertRateLimiterOnQueue()
            if previousMode != .detached {
                MeshLogger.shared.info(
                    category: .volume,
                    "SystemVolumeController mode changed: \(previousMode) -> detached (stop)"
                )
            }
        }
    }

    /// Flushes any queued async notifications on `callbackQueue` (internal helper for deterministic tests).
    internal func flushCallbacksForTesting() {
        performOnWorkQueue {}
        callbackQueue.sync {}
    }

    // MARK: - Serialized State Machine (workQueue only)

    private func setModeOnQueue(_ newMode: VolumeControlMode, emitCurrentSnapshot: Bool) {
        let previousMode = mode
        if previousMode == newMode {
            if newMode == .masterSync && emitCurrentSnapshot {
                let snap = readCurrentSnapshotOnQueue()
                if snap.isAvailable {
                    emitMasterVolumeIfChangedOnQueue(volume: snap.volume, muted: snap.muted, force: true)
                }
            }
            return
        }

        // When detaching, remove listeners BEFORE restoring so the restore write does not
        // enqueue unnecessary listener notifications.
        if newMode == .detached {
            removeAllListenersOnQueue()
            observedDeviceID = nil
        }

        // Leaving .slaveLock restores the user's saved volume/mute cleanly
        if previousMode == .slaveLock {
            restoreSavedOriginalIfNeededOnQueue()
            settledTarget = nil
            resetRevertRateLimiterOnQueue()
        }

        mode = newMode
        MeshLogger.shared.info(
            category: .volume,
            "SystemVolumeController mode changed: \(previousMode) -> \(newMode)"
        )

        switch newMode {
        case .detached:
            lastEmittedMasterVolume = nil
            lastEmittedMasterMuted = nil

        case .masterSync:
            let deviceID = backend.defaultOutputDeviceID()
            installListenersOnQueue(deviceID: deviceID)
            let snap = readSnapshotOnQueue(deviceID: deviceID)
            if snap.isAvailable {
                lastEmittedMasterVolume = snap.volume
                lastEmittedMasterMuted = snap.muted
                if emitCurrentSnapshot {
                    dispatchMasterVolumeChanged(volume: snap.volume, muted: snap.muted)
                }
            } else {
                lastEmittedMasterVolume = nil
                lastEmittedMasterMuted = nil
            }

        case .slaveLock:
            lastEmittedMasterVolume = nil
            lastEmittedMasterMuted = nil
            settledTarget = nil
            resetRevertRateLimiterOnQueue()
            let deviceID = backend.defaultOutputDeviceID()
            if let deviceID, savedOriginal == nil {
                saveOriginalStateOnQueue(deviceID: deviceID)
            }
            installListenersOnQueue(deviceID: deviceID)
            if let deviceID, let vol = targetVolume, let muted = targetMuted {
                _ = writeTargetOnQueue(
                    deviceID: deviceID,
                    volume: vol,
                    muted: muted,
                    writeVolume: true,
                    writeMute: true
                )
            }
        }
    }

    private func readCurrentSnapshotOnQueue() -> SystemVolumeSnapshot {
        readSnapshotOnQueue(deviceID: backend.defaultOutputDeviceID())
    }

    private func readSnapshotOnQueue(deviceID: AudioDeviceID?) -> SystemVolumeSnapshot {
        guard let deviceID else {
            return SystemVolumeSnapshot(volume: 0.0, muted: false, isAvailable: false)
        }
        let vol = backend.readVolume(deviceID: deviceID)
        let mute = backend.readMute(deviceID: deviceID)
        let available = (vol != nil) || (mute != nil)
        return SystemVolumeSnapshot(
            volume: vol ?? 0.0,
            muted: mute ?? false,
            isAvailable: available
        )
    }

    private func currentObservedOrDefaultDeviceOnQueue() -> AudioDeviceID? {
        if let observedDeviceID {
            return observedDeviceID
        }
        let deviceID = backend.defaultOutputDeviceID()
        if let deviceID, mode != .detached {
            installDeviceListenerOnQueue(deviceID: deviceID)
        }
        return deviceID
    }

    private func saveOriginalStateOnQueue(deviceID: AudioDeviceID) {
        let vol = backend.readVolume(deviceID: deviceID)
        let muted = backend.readMute(deviceID: deviceID)
        savedOriginal = SavedDeviceState(deviceID: deviceID, volume: vol, muted: muted)
    }

    private func restoreSavedOriginalIfNeededOnQueue() {
        guard let saved = savedOriginal else { return }
        savedOriginal = nil

        var wroteAny = false
        if let originalVolume = saved.volume {
            if backend.writeVolume(originalVolume, deviceID: saved.deviceID) {
                wroteAny = true
            }
        }
        if let originalMuted = saved.muted {
            if backend.writeMute(originalMuted, deviceID: saved.deviceID) {
                wroteAny = true
            }
        }

        if wroteAny {
            recordProgrammaticWriteOnQueue(
                deviceID: saved.deviceID,
                requestedVolume: saved.volume,
                requestedMuted: saved.muted
            )
        }
    }

    @discardableResult
    private func writeTargetOnQueue(
        deviceID: AudioDeviceID,
        volume: Float,
        muted: Bool,
        writeVolume: Bool,
        writeMute: Bool
    ) -> Bool {
        let wroteVolume = writeVolume ? backend.writeVolume(volume, deviceID: deviceID) : false
        let wroteMute = writeMute ? backend.writeMute(muted, deviceID: deviceID) : false

        guard wroteVolume || wroteMute else {
            return false
        }

        recordProgrammaticWriteOnQueue(
            deviceID: deviceID,
            requestedVolume: wroteVolume ? volume : nil,
            requestedMuted: wroteMute ? muted : nil
        )

        let existingSettled = (settledTarget?.deviceID == deviceID
            && settledTarget?.targetVolume == volume
            && settledTarget?.targetMuted == muted) ? settledTarget : nil

        let settledVol: Float?
        if wroteVolume {
            let readBack = backend.readVolume(deviceID: deviceID)
            if let readBack, abs(readBack - volume) <= Self.maxQuantizationTolerance {
                settledVol = readBack
            } else {
                settledVol = nil
            }
        } else {
            settledVol = existingSettled?.settledVolume
        }

        let settledMute: Bool?
        if wroteMute {
            settledMute = backend.readMute(deviceID: deviceID) ?? muted
        } else {
            settledMute = existingSettled?.settledMuted
        }

        settledTarget = SettledTargetState(
            deviceID: deviceID,
            targetVolume: volume,
            targetMuted: muted,
            settledVolume: settledVol,
            settledMuted: settledMute
        )
        return true
    }

    private func resetRevertRateLimiterOnQueue() {
        recentRevertTimestampsNs.removeAll(keepingCapacity: true)
        revertCooldownUntilNs = nil
    }

    private func canAttemptRevertOnQueue() -> Bool {
        let now = nowNs()
        if let until = revertCooldownUntilNs {
            if MonotonicClock.signedDiff(now, until) < 0 {
                return false
            }
            revertCooldownUntilNs = nil
            recentRevertTimestampsNs.removeAll(keepingCapacity: true)
        }

        recentRevertTimestampsNs.removeAll { ts in
            let elapsed = MonotonicClock.signedDiff(now, ts)
            return elapsed < 0 || UInt64(elapsed) > Self.revertBurstWindowNs
        }

        if recentRevertTimestampsNs.count >= Self.maxRevertsInBurstWindow {
            revertCooldownUntilNs = now &+ Self.revertCooldownNs
            return false
        }

        recentRevertTimestampsNs.append(now)
        return true
    }

    private func recordProgrammaticWriteOnQueue(
        deviceID: AudioDeviceID,
        requestedVolume: Float?,
        requestedMuted: Bool?
    ) {
        // Read back the actual settled hardware value so coarse-quantizing DACs never oscillate.
        let settledVol = backend.readVolume(deviceID: deviceID) ?? requestedVolume
        let settledMute = backend.readMute(deviceID: deviceID) ?? requestedMuted
        lastProgrammaticWrite = ProgrammaticWriteRecord(
            deviceID: deviceID,
            settledVolume: settledVol,
            settledMuted: settledMute,
            timestampNs: nowNs()
        )
    }

    private func isSelfWriteEchoOnQueue(
        deviceID: AudioDeviceID,
        currentVolume: Float?,
        currentMuted: Bool?
    ) -> Bool {
        guard let record = lastProgrammaticWrite, record.deviceID == deviceID else {
            return false
        }
        let elapsedNs = MonotonicClock.signedDiff(nowNs(), record.timestampNs)
        guard elapsedNs >= 0 && UInt64(elapsedNs) <= Self.selfWriteSuppressionNs else {
            return false
        }
        let volumeMatches: Bool
        if let curV = currentVolume, let settledV = record.settledVolume {
            volumeMatches = abs(curV - settledV) <= Self.volumeTolerance
        } else {
            volumeMatches = true
        }
        let muteMatches: Bool
        if let curM = currentMuted, let settledM = record.settledMuted {
            muteMatches = (curM == settledM)
        } else {
            muteMatches = true
        }
        return volumeMatches && muteMatches
    }

    // MARK: - Listener Registration & Event Handling (workQueue only)

    private func installListenersOnQueue(deviceID: AudioDeviceID?) {
        backend.setDefaultDeviceChangeHandler(on: workQueue) { [weak self] in
            self?.handleDefaultOutputDeviceChangedOnQueue()
        }
        installDeviceListenerOnQueue(deviceID: deviceID)
    }

    private func installDeviceListenerOnQueue(deviceID: AudioDeviceID?) {
        observedDeviceID = deviceID
        guard let deviceID else {
            backend.setDeviceVolumeChangeHandler(for: nil, on: workQueue, handler: nil)
            return
        }
        backend.setDeviceVolumeChangeHandler(for: deviceID, on: workQueue) { [weak self] changedDeviceID in
            self?.handleDeviceVolumeOrMuteChangedOnQueue(deviceID: changedDeviceID)
        }
    }

    private func removeAllListenersOnQueue() {
        backend.setDefaultDeviceChangeHandler(on: workQueue, handler: nil)
        backend.setDeviceVolumeChangeHandler(for: nil, on: workQueue, handler: nil)
    }

    private func handleDefaultOutputDeviceChangedOnQueue() {
        guard mode != .detached else { return }

        let newDeviceID = backend.defaultOutputDeviceID()
        guard newDeviceID != observedDeviceID else { return }

        switch mode {
        case .detached:
            return

        case .masterSync:
            installDeviceListenerOnQueue(deviceID: newDeviceID)
            let snap = readSnapshotOnQueue(deviceID: newDeviceID)
            if snap.isAvailable {
                emitMasterVolumeIfChangedOnQueue(volume: snap.volume, muted: snap.muted, force: false)
            }

        case .slaveLock:
            // Detach/switch device listener BEFORE restoring the previous device so the
            // restore write cannot enqueue a stale callback for the old device.
            installDeviceListenerOnQueue(deviceID: newDeviceID)
            settledTarget = nil
            resetRevertRateLimiterOnQueue()
            if let saved = savedOriginal, saved.deviceID != newDeviceID {
                restoreSavedOriginalIfNeededOnQueue()
            }
            if let newDeviceID {
                if savedOriginal == nil {
                    saveOriginalStateOnQueue(deviceID: newDeviceID)
                }
                if let vol = targetVolume, let muted = targetMuted {
                    _ = writeTargetOnQueue(
                        deviceID: newDeviceID,
                        volume: vol,
                        muted: muted,
                        writeVolume: true,
                        writeMute: true
                    )
                }
            }
        }
    }

    private func handleDeviceVolumeOrMuteChangedOnQueue(deviceID: AudioDeviceID) {
        guard mode != .detached else { return }
        guard let observedDeviceID, observedDeviceID == deviceID else {
            return
        }

        let currentVol = backend.readVolume(deviceID: deviceID)
        let currentMuted = backend.readMute(deviceID: deviceID)
        guard currentVol != nil || currentMuted != nil else { return }

        switch mode {
        case .detached:
            return

        case .masterSync:
            if isSelfWriteEchoOnQueue(
                deviceID: deviceID,
                currentVolume: currentVol,
                currentMuted: currentMuted
            ) {
                return
            }
            let vol = currentVol ?? lastEmittedMasterVolume ?? 0.0
            let muted = currentMuted ?? lastEmittedMasterMuted ?? false
            emitMasterVolumeIfChangedOnQueue(volume: vol, muted: muted, force: false)

        case .slaveLock:
            guard let targetVol = targetVolume, let targetMute = targetMuted else { return }

            let activeSettled = (settledTarget?.deviceID == deviceID
                && settledTarget?.targetVolume == targetVol
                && settledTarget?.targetMuted == targetMute) ? settledTarget : nil

            let volumeAtTarget: Bool
            if let currentVol {
                let matchesTarget = abs(currentVol - targetVol) <= Self.volumeTolerance
                let matchesSettled = activeSettled?.settledVolume.map {
                    abs(currentVol - $0) <= Self.volumeTolerance
                } ?? false
                volumeAtTarget = matchesTarget || matchesSettled
            } else {
                volumeAtTarget = true
            }
            let muteAtTarget: Bool
            if let currentMuted {
                muteAtTarget = (currentMuted == targetMute)
            } else {
                muteAtTarget = true
            }

            if volumeAtTarget && muteAtTarget {
                // Hardware already matches Master's target (or its coarse-quantized settled value).
                return
            }

            // Guard against delayed self-write echoes within the 80 ms suppression window
            // ONLY when hardware still matches our own recorded post-write settled value.
            if isSelfWriteEchoOnQueue(
                deviceID: deviceID,
                currentVolume: currentVol,
                currentMuted: currentMuted
            ) {
                return
            }

            // Protect against infinite loops on broken/fighting hardware drivers without
            // throttling normal human F11/F12 key repeat.
            guard canAttemptRevertOnQueue() else {
                return
            }

            // Genuine local tamper attempt (F11/F12/Mute) — revert deviating property(ies) immediately!
            let reverted = writeTargetOnQueue(
                deviceID: deviceID,
                volume: targetVol,
                muted: targetMute,
                writeVolume: !volumeAtTarget,
                writeMute: !muteAtTarget
            )
            if reverted {
                MeshLogger.shared.logRateLimited(
                    key: "vol.revert",
                    minIntervalSeconds: 3.0,
                    level: .info,
                    category: .volume,
                    String(
                        format: "Slave volume lock reverted local change -> target vol=%.0f%%, muted=%@",
                        targetVol * 100.0,
                        targetMute ? "true" : "false"
                    )
                )
                dispatchVolumeLockReverted()
            }
        }
    }

    private func emitMasterVolumeIfChangedOnQueue(volume: Float, muted: Bool, force: Bool) {
        let clamped = Self.clampVolume(volume)
        if !force,
           let lastV = lastEmittedMasterVolume,
           let lastM = lastEmittedMasterMuted,
           abs(clamped - lastV) <= 0.001,
           muted == lastM {
            return
        }
        lastEmittedMasterVolume = clamped
        lastEmittedMasterMuted = muted
        dispatchMasterVolumeChanged(volume: clamped, muted: muted)
    }

    private func dispatchMasterVolumeChanged(volume: Float, muted: Bool) {
        callbackLock.lock()
        let handler = _onMasterVolumeChanged
        callbackLock.unlock()
        guard let handler else { return }
        callbackQueue.async {
            handler(volume, muted)
        }
    }

    private func dispatchVolumeLockReverted() {
        callbackLock.lock()
        let handler = _onVolumeLockReverted
        callbackLock.unlock()
        guard let handler else { return }
        callbackQueue.async {
            handler()
        }
    }
}
