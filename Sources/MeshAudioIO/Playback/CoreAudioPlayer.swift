import AudioToolbox
import CoreAudio
import Foundation
import MeshCore
import os

// MARK: - CoreAudioPlayerError

/// Errors thrown while initializing or starting `CoreAudioPlayer`'s AudioUnit.
public enum CoreAudioPlayerError: Error, LocalizedError, Equatable, Sendable {
    case componentNotFound
    case instanceCreationFailed(OSStatus)
    case propertySetupFailed(OSStatus)
    case initializationFailed(OSStatus)
    case startFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .componentNotFound:
            return "Apple DefaultOutput AudioUnit component could not be found."
        case .instanceCreationFailed(let status):
            return "Failed to instantiate DefaultOutput AudioUnit (OSStatus \(status))."
        case .propertySetupFailed(let status):
            return "Failed to configure DefaultOutput AudioUnit properties (OSStatus \(status))."
        case .initializationFailed(let status):
            return "Failed to initialize DefaultOutput AudioUnit (OSStatus \(status))."
        case .startFailed(let status):
            return "Failed to start DefaultOutput AudioUnit (OSStatus \(status))."
        }
    }
}

// MARK: - CoreAudioPlayer

/// Real-time synchronized stereo audio player backed by macOS's `DefaultOutput` AudioUnit,
/// `JitterRingBuffer`, and `CrossoverDSP` (macOS 13.0+).
///
/// Architecture:
/// - Queries and tracks the active default output device's true sample rate and hardware
///   output latency (`kAudioDevicePropertyLatency` + `kAudioDevicePropertySafetyOffset` +
///   `kAudioDevicePropertyBufferFrameSize` + output stream `kAudioStreamPropertyLatency`).
/// - Automatically listens for default output device changes (e.g. headphones plugged/unplugged)
///   and sample-rate/latency updates, reconfiguring the `AudioUnit` and `CrossoverDSP` seamlessly.
/// - Real-time `AURenderCallback` performs ZERO heap allocations, ZERO Objective-C calls,
///   and ZERO blocking locks.
public final class CoreAudioPlayer: @unchecked Sendable {

    /// Plain POD parameters synced non-blockingly from control/device threads to the render thread.
    private struct RenderParams {
        var sampleRate: Double
        var outputLatencyNs: UInt64
        var delayOffsetMs: Double
        var calibrationBypassActive: Bool
    }

    private let lifecycleLock = NSLock()
    private let paramsLock: os_unfair_lock_t
    private var sharedParams: RenderParams

    // Audio-thread-exclusive cached copy of RenderParams
    private var rtParams: RenderParams

    private let ringBuffer: JitterRingBuffer
    private let dsp: CrossoverDSP
    private let clockSynchronizer: ClockSynchronizer?

    // CoreAudio resources (guarded by lifecycleLock)
    private var audioUnit: AudioUnit?
    private var configuredSampleRate: Double
    private var _isRunning: Bool = false
    private var lifecycleGeneration: UInt64 = 0

    // CoreAudio device change listener state (guarded by lifecycleLock)
    private let listenerQueue = DispatchQueue(
        label: "com.meshaudio.playback.device-listener",
        qos: .utility
    )
    private var defaultDeviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var devicePropertyListenerBlock: AudioObjectPropertyListenerBlock?
    private var observedDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)

    /// Creates a new `CoreAudioPlayer`.
    ///
    /// - Parameter clockSynchronizer: Pass `nil` on the Master node (where local monotonic time
    ///   equals server time) or the client's `ClockSynchronizer` on Client nodes.
    public init(clockSynchronizer: ClockSynchronizer? = nil) {
        self.clockSynchronizer = clockSynchronizer

        let initialDeviceID = Self.defaultOutputDeviceID()
        let initialSampleRate = initialDeviceID.map(Self.queryDeviceSampleRate(deviceID:))
            ?? AudioConstants.sampleRate
        let initialLatencyNs = initialDeviceID.map {
            Self.queryOutputLatencyNs(deviceID: $0, sampleRate: initialSampleRate)
        } ?? 0

        let initialParams = RenderParams(
            sampleRate: initialSampleRate,
            outputLatencyNs: initialLatencyNs,
            delayOffsetMs: 0.0,
            calibrationBypassActive: false
        )

        self.paramsLock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.paramsLock.initialize(to: os_unfair_lock())
        self.sharedParams = initialParams
        self.rtParams = initialParams
        self.configuredSampleRate = initialSampleRate

        self.ringBuffer = JitterRingBuffer()
        self.dsp = CrossoverDSP(sampleRate: initialSampleRate)
    }

    deinit {
        stop()
        paramsLock.deinitialize(count: 1)
        paramsLock.deallocate()
    }

    // MARK: - Public Control API

    /// `true` while the `DefaultOutput` AudioUnit is actively rendering.
    public var isRunning: Bool {
        lifecycleLock.lock()
        let running = _isRunning
        lifecycleLock.unlock()
        return running
    }

    /// Cached total hardware output latency of the current default output device, in milliseconds.
    public var currentOutputLatencyMs: Double {
        os_unfair_lock_lock(paramsLock)
        let latencyNs = sharedParams.outputLatencyNs
        os_unfair_lock_unlock(paramsLock)
        return Double(latencyNs) / 1_000_000.0
    }

    /// Cached nominal sample rate of the current default output device, in Hz.
    public var currentSampleRate: Double {
        os_unfair_lock_lock(paramsLock)
        let sr = sharedParams.sampleRate
        os_unfair_lock_unlock(paramsLock)
        return sr
    }

    /// Initializes and starts the `DefaultOutput` AudioUnit and hardware property listeners.
    ///
    /// Idempotent if already running.
    public func start() throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        if _isRunning {
            return
        }

        // Refresh hardware sample rate & latency before configuring the AudioUnit
        let deviceID = Self.defaultOutputDeviceID()
        let sampleRate = deviceID.map(Self.queryDeviceSampleRate(deviceID:)) ?? AudioConstants.sampleRate
        let latencyNs = deviceID.map {
            Self.queryOutputLatencyNs(deviceID: $0, sampleRate: sampleRate)
        } ?? 0

        updateHardwareParams(sampleRate: sampleRate, outputLatencyNs: latencyNs)
        os_unfair_lock_lock(paramsLock)
        rtParams = sharedParams
        os_unfair_lock_unlock(paramsLock)
        dsp.configure(sampleRate: sampleRate)

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_DefaultOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )

        guard let component = AudioComponentFindNext(nil, &desc) else {
            let err = CoreAudioPlayerError.componentNotFound
            MeshLogger.shared.error(category: .audio, "CoreAudioPlayer start failed: \(err.localizedDescription)")
            throw err
        }

        var unit: AudioUnit?
        let createStatus = AudioComponentInstanceNew(component, &unit)
        guard createStatus == noErr, let createdUnit = unit else {
            let err = CoreAudioPlayerError.instanceCreationFailed(createStatus)
            MeshLogger.shared.error(category: .audio, "CoreAudioPlayer start failed: \(err.localizedDescription)")
            throw err
        }

        func cleanupUnit() {
            AudioOutputUnitStop(createdUnit)
            AudioUnitUninitialize(createdUnit)
            AudioComponentInstanceDispose(createdUnit)
        }

        do {
            try applyStreamFormat(sampleRate: sampleRate, to: createdUnit)
        } catch {
            cleanupUnit()
            MeshLogger.shared.error(category: .audio, "CoreAudioPlayer start failed: \(error.localizedDescription)")
            throw error
        }

        var callbackStruct = AURenderCallbackStruct(
            inputProc: Self.renderCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        let callbackStatus = AudioUnitSetProperty(
            createdUnit,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &callbackStruct,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard callbackStatus == noErr else {
            cleanupUnit()
            let err = CoreAudioPlayerError.propertySetupFailed(callbackStatus)
            MeshLogger.shared.error(category: .audio, "CoreAudioPlayer start failed: \(err.localizedDescription)")
            throw err
        }

        let initStatus = AudioUnitInitialize(createdUnit)
        guard initStatus == noErr else {
            cleanupUnit()
            let err = CoreAudioPlayerError.initializationFailed(initStatus)
            MeshLogger.shared.error(category: .audio, "CoreAudioPlayer start failed: \(err.localizedDescription)")
            throw err
        }

        let startStatus = AudioOutputUnitStart(createdUnit)
        guard startStatus == noErr else {
            cleanupUnit()
            let err = CoreAudioPlayerError.startFailed(startStatus)
            MeshLogger.shared.error(category: .audio, "CoreAudioPlayer start failed: \(err.localizedDescription)")
            throw err
        }

        self.audioUnit = createdUnit
        self.configuredSampleRate = sampleRate
        self._isRunning = true
        self.lifecycleGeneration &+= 1

        installPropertyListenersLocked(deviceID: deviceID)

        MeshLogger.shared.info(
            category: .audio,
            String(
                format: "CoreAudioPlayer started: sampleRate=%.0f Hz, hwOutputLatency=%.2f ms",
                sampleRate,
                Double(latencyNs) / 1_000_000.0
            )
        )
    }

    /// Stops playback, unregisters all CoreAudio property listeners, and disposes the AudioUnit.
    ///
    /// Idempotent: safe to call multiple times or when already stopped.
    public func stop() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        lifecycleGeneration &+= 1
        let unitToDispose = audioUnit
        audioUnit = nil
        _isRunning = false
        removePropertyListenersLocked()

        // Stop and dispose inside lifecycleLock so a concurrent start() can never launch a
        // second render callback overlapping with the previous AudioUnit's render thread.
        // Safe from deadlock because renderCallback never acquires lifecycleLock.
        if let unit = unitToDispose {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            MeshLogger.shared.info(category: .audio, "CoreAudioPlayer stopped")
        }
        dsp.reset()
    }

    /// Enqueues a received/captured 48 kHz Int16 stereo `AudioChunkPacket` for synchronized playback.
    public func enqueue(chunk: AudioChunkPacket) {
        ringBuffer.enqueue(chunk: chunk)
    }

    /// Updates speaker DSP routing, crossover, trim, mute, manual delay offset (`delayOffsetMs`),
    /// and acoustic calibration bypass state.
    public func updateConfig(
        _ config: SpeakerConfig,
        masterGainDb: Double,
        masterMuted: Bool,
        localMuted: Bool,
        calibrationBypassActive: Bool = false
    ) {
        let safeDelay = config.delayOffsetMs.isFinite
            ? min(max(config.delayOffsetMs, -10_000.0), 10_000.0)
            : 0.0
        os_unfair_lock_lock(paramsLock)
        sharedParams.delayOffsetMs = safeDelay
        sharedParams.calibrationBypassActive = calibrationBypassActive
        os_unfair_lock_unlock(paramsLock)

        dsp.updateConfig(
            config,
            masterGainDb: masterGainDb,
            masterMuted: masterMuted,
            localMuted: localMuted,
            calibrationBypassActive: calibrationBypassActive
        )
    }

    /// Schedules a synchronous 10 ms 1000 Hz calibration click at the specified server timestamp (ns).
    public func scheduleTestClick(atServerTimeNs serverTimeNs: UInt64) {
        dsp.scheduleTestClick(atServerTimeNs: serverTimeNs)
    }

    /// Schedules a synchronous two-tone harmonic locate chime at the specified server timestamp (ns).
    public func scheduleLocateChime(atServerTimeNs serverTimeNs: UInt64) {
        dsp.scheduleLocateChime(atServerTimeNs: serverTimeNs)
    }

    /// Schedules a synchronous logarithmic acoustic calibration sweep at the specified server timestamp.
    public func scheduleCalibrationSweep(_ command: CalibrationSweepCommand) {
        dsp.scheduleCalibrationSweep(command)
    }

    /// Returns the latest real-time-safe stereo RMS, bass energy, and peak output levels.
    public func audioLevels() -> AudioLevelSnapshot {
        dsp.currentAudioLevels()
    }

    /// Clears all buffered audio and resets DSP filter states (e.g. on reconnect or latency change).
    public func resetBuffer() {
        ringBuffer.reset()
        dsp.reset()
    }

    /// Returns a non-blocking snapshot of jitter buffer health and clock-drift telemetry.
    public func telemetry() -> JitterBufferTelemetry {
        ringBuffer.telemetry()
    }

    // MARK: - CoreAudio Hardware Queries

    /// Returns the `AudioDeviceID` of the current macOS default output device, or `nil` if unavailable.
    public static func defaultOutputDeviceID() -> AudioDeviceID? {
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

    /// Queries `kAudioDevicePropertyNominalSampleRate` for `deviceID` (fallback `48000.0` Hz).
    public static func queryDeviceSampleRate(deviceID: AudioDeviceID) -> Double {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var sampleRate: Float64 = AudioConstants.sampleRate
        var dataSize = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &dataSize,
            &sampleRate
        )
        guard status == noErr, sampleRate.isFinite, sampleRate > 0.0 else {
            return AudioConstants.sampleRate
        }
        return sampleRate
    }

    /// Sums `kAudioDevicePropertyLatency`, `kAudioDevicePropertySafetyOffset`,
    /// `kAudioDevicePropertyBufferFrameSize`, and the output stream's `kAudioStreamPropertyLatency`.
    public static func queryOutputLatencyFrames(deviceID: AudioDeviceID) -> UInt64 {
        let deviceLatency = UInt64(readUInt32Property(
            objectID: deviceID,
            selector: kAudioDevicePropertyLatency,
            scope: kAudioObjectPropertyScopeOutput
        ) ?? 0)
        let safetyOffset = UInt64(readUInt32Property(
            objectID: deviceID,
            selector: kAudioDevicePropertySafetyOffset,
            scope: kAudioObjectPropertyScopeOutput
        ) ?? 0)
        let bufferFrames = UInt64(readUInt32Property(
            objectID: deviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            scope: kAudioObjectPropertyScopeOutput
        ) ?? 0)
        let streamLatency = UInt64(queryFirstOutputStreamLatencyFrames(deviceID: deviceID))

        return deviceLatency &+ safetyOffset &+ bufferFrames &+ streamLatency
    }

    /// Computes total hardware output latency in nanoseconds for `deviceID` at `sampleRate`.
    public static func queryOutputLatencyNs(deviceID: AudioDeviceID, sampleRate: Double) -> UInt64 {
        let validSR = (sampleRate.isFinite && sampleRate > 0.0) ? sampleRate : AudioConstants.sampleRate
        let frames = queryOutputLatencyFrames(deviceID: deviceID)
        let nsDouble = (Double(frames) / validSR) * 1_000_000_000.0
        guard nsDouble.isFinite, nsDouble >= 0.0 else { return 0 }
        let rounded = nsDouble.rounded()
        if rounded >= Double(UInt64.max) {
            return UInt64.max
        }
        return UInt64(rounded)
    }

    private static func queryFirstOutputStreamLatencyFrames(deviceID: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard sizeStatus == noErr, dataSize >= UInt32(MemoryLayout<AudioStreamID>.stride) else {
            return 0
        }

        let count = Int(dataSize) / MemoryLayout<AudioStreamID>.stride
        var streams = [AudioStreamID](repeating: AudioStreamID(kAudioObjectUnknown), count: count)
        var actualSize = dataSize
        let status = streams.withUnsafeMutableBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &actualSize, base)
        }
        guard status == noErr, let firstStream = streams.first,
              firstStream != AudioStreamID(kAudioObjectUnknown) else {
            return 0
        }

        return readUInt32Property(
            objectID: firstStream,
            selector: kAudioStreamPropertyLatency,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? 0
    }

    private static func readUInt32Property(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &value)
        return status == noErr ? value : nil
    }

    // MARK: - Real-Time Render Path (Zero Allocations, Zero Blocking Locks)

    private static let renderCallback: AURenderCallback = {
        inRefCon, _, inTimeStamp, _, inNumberFrames, ioData in
        guard let ioData else { return noErr }
        let player = Unmanaged<CoreAudioPlayer>.fromOpaque(inRefCon).takeUnretainedValue()
        let baseHostTimeNs: UInt64
        if inTimeStamp.pointee.mFlags.contains(.hostTimeValid) {
            baseHostTimeNs = MonotonicClock.hostTimeToNs(inTimeStamp.pointee.mHostTime)
        } else {
            baseHostTimeNs = MonotonicClock.nowNs()
        }
        player.renderIntoBufferList(ioData, frameCount: Int(inNumberFrames), baseHostTimeNs: baseHostTimeNs)
        return noErr
    }

    /// Validates an `AudioBufferList` (buffer count, pointers, and byte capacities) and renders
    /// stereo frames into it with zero heap allocations.
    internal func renderIntoBufferList(
        _ ioData: UnsafeMutablePointer<AudioBufferList>,
        frameCount: Int,
        baseHostTimeNs: UInt64
    ) {
        let abl = UnsafeMutableAudioBufferListPointer(ioData)
        guard frameCount > 0, abl.count >= 2,
              let leftData = abl[0].mData,
              let rightData = abl[1].mData else {
            zeroBufferList(abl)
            return
        }

        let maxFramesL = Int(abl[0].mDataByteSize) / MemoryLayout<Float>.stride
        let maxFramesR = Int(abl[1].mDataByteSize) / MemoryLayout<Float>.stride
        let safeFrameCount = min(frameCount, min(maxFramesL, maxFramesR))
        guard safeFrameCount > 0 else {
            zeroBufferList(abl)
            return
        }

        let outL = leftData.assumingMemoryBound(to: Float.self)
        let outR = rightData.assumingMemoryBound(to: Float.self)

        renderFrames(
            intoLeft: outL,
            intoRight: outR,
            frameCount: safeFrameCount,
            baseHostTimeNs: baseHostTimeNs
        )
    }

    @inline(__always)
    private func zeroBufferList(_ abl: UnsafeMutableAudioBufferListPointer) {
        for i in 0..<abl.count {
            if let ptr = abl[i].mData, abl[i].mDataByteSize > 0 {
                memset(ptr, 0, Int(abl[i].mDataByteSize))
            }
        }
    }

    /// Executes the exact real-time render pipeline (`JitterRingBuffer` + `CrossoverDSP`).
    ///
    /// Exposed internally so unit tests can exercise the complete render path deterministically
    /// without starting live audio hardware.
    internal func renderFrames(
        intoLeft outL: UnsafeMutablePointer<Float>,
        intoRight outR: UnsafeMutablePointer<Float>,
        frameCount: Int,
        baseHostTimeNs: UInt64
    ) {
        guard frameCount > 0 else { return }

        if os_unfair_lock_trylock(paramsLock) {
            rtParams = sharedParams
            os_unfair_lock_unlock(paramsLock)
        }

        let (outputHostTimeNs, overflow) = baseHostTimeNs.addingReportingOverflow(rtParams.outputLatencyNs)
        let safeOutputHostTimeNs = overflow ? UInt64.max : outputHostTimeNs

        let outputServerTimeNs = clockSynchronizer?.localToServerTimeNs(safeOutputHostTimeNs)
            ?? safeOutputHostTimeNs

        let delayOffsetMs = rtParams.delayOffsetMs
        let sampleRate = rtParams.sampleRate

        // Keep reading the jitter ring buffer at `delayOffsetMs` even during calibration bypass
        // so entering bypass from a non-zero delay never triggers a hard ring-buffer resync pop
        // before CrossoverDSP completes its 10 ms fade-out. Calibration sweeps are synthesized
        // directly in CrossoverDSP using un-offset `outputServerTimeNs`.
        ringBuffer.read(
            intoLeft: outL,
            intoRight: outR,
            frameCount: frameCount,
            outputServerTimeNs: outputServerTimeNs,
            deviceSampleRate: sampleRate,
            delayOffsetMs: delayOffsetMs
        )

        let bufferStartServerTimeNs: UInt64
        if rtParams.calibrationBypassActive {
            bufferStartServerTimeNs = outputServerTimeNs
        } else {
            let delayOffsetNs = Int64((delayOffsetMs * 1_000_000.0).rounded())
            bufferStartServerTimeNs = MonotonicClock.subtractingSignedOffset(
                outputServerTimeNs,
                offsetNs: delayOffsetNs
            )
        }

        dsp.process(
            left: outL,
            right: outR,
            frameCount: frameCount,
            bufferStartServerTimeNs: bufferStartServerTimeNs
        )
    }

    /// Cached hardware output latency in nanoseconds (internal helper for deterministic tests).
    internal var currentOutputLatencyNs: UInt64 {
        os_unfair_lock_lock(paramsLock)
        let ns = sharedParams.outputLatencyNs
        os_unfair_lock_unlock(paramsLock)
        return ns
    }

    // MARK: - AudioUnit Format & Property Listener Management

    private func applyStreamFormat(sampleRate: Double, to unit: AudioUnit) throws {
        var streamFormat = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat
                | kAudioFormatFlagIsNonInterleaved
                | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let status = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            0,
            &streamFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard status == noErr else {
            throw CoreAudioPlayerError.propertySetupFailed(status)
        }
    }

    private func updateHardwareParams(sampleRate: Double, outputLatencyNs: UInt64) {
        let safeSR = (sampleRate.isFinite && sampleRate > 0.0) ? sampleRate : AudioConstants.sampleRate
        os_unfair_lock_lock(paramsLock)
        sharedParams.sampleRate = safeSR
        sharedParams.outputLatencyNs = outputLatencyNs
        os_unfair_lock_unlock(paramsLock)
    }

    private static let observedDevicePropertyAddresses: [AudioObjectPropertyAddress] = [
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        ),
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyLatency,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        ),
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertySafetyOffset,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        ),
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
    ]

    private func installPropertyListenersLocked(deviceID: AudioDeviceID?) {
        removePropertyListenersLocked()

        let expectedGeneration = lifecycleGeneration
        let defaultBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDefaultOutputDeviceChanged(expectedGeneration: expectedGeneration)
        }
        var defaultAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let defaultStatus = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddress,
            listenerQueue,
            defaultBlock
        )
        if defaultStatus == noErr {
            self.defaultDeviceListenerBlock = defaultBlock
        }

        if let deviceID {
            installDeviceListenersLocked(deviceID: deviceID)
        }
    }

    private func installDeviceListenersLocked(deviceID: AudioDeviceID) {
        removeDeviceListenersLocked()
        guard deviceID != AudioDeviceID(kAudioObjectUnknown) else { return }

        let expectedGeneration = lifecycleGeneration
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleObservedDevicePropertiesChanged(expectedGeneration: expectedGeneration)
        }

        var installedAny = false
        for var address in Self.observedDevicePropertyAddresses {
            let status = AudioObjectAddPropertyListenerBlock(
                deviceID,
                &address,
                listenerQueue,
                block
            )
            if status == noErr {
                installedAny = true
            }
        }

        if installedAny {
            self.observedDeviceID = deviceID
            self.devicePropertyListenerBlock = block
        }
    }

    private func removePropertyListenersLocked() {
        if let defaultBlock = defaultDeviceListenerBlock {
            var defaultAddress = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &defaultAddress,
                listenerQueue,
                defaultBlock
            )
            defaultDeviceListenerBlock = nil
        }
        removeDeviceListenersLocked()
    }

    private func removeDeviceListenersLocked() {
        guard let block = devicePropertyListenerBlock,
              observedDeviceID != AudioDeviceID(kAudioObjectUnknown) else {
            devicePropertyListenerBlock = nil
            observedDeviceID = AudioDeviceID(kAudioObjectUnknown)
            return
        }

        for var address in Self.observedDevicePropertyAddresses {
            AudioObjectRemovePropertyListenerBlock(
                observedDeviceID,
                &address,
                listenerQueue,
                block
            )
        }
        devicePropertyListenerBlock = nil
        observedDeviceID = AudioDeviceID(kAudioObjectUnknown)
    }

    private func handleDefaultOutputDeviceChanged(expectedGeneration: UInt64) {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        guard _isRunning, lifecycleGeneration == expectedGeneration else { return }

        let newDeviceID = Self.defaultOutputDeviceID()
        if newDeviceID != observedDeviceID {
            if let newDeviceID {
                installDeviceListenersLocked(deviceID: newDeviceID)
            } else {
                removeDeviceListenersLocked()
            }
        }

        refreshHardwareAndReconfigureIfNeededLocked(deviceID: newDeviceID, forceReconfigure: true)
    }

    private func handleObservedDevicePropertiesChanged(expectedGeneration: UInt64) {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        guard _isRunning, lifecycleGeneration == expectedGeneration else { return }
        let deviceID = observedDeviceID != AudioDeviceID(kAudioObjectUnknown)
            ? observedDeviceID
            : Self.defaultOutputDeviceID()
        refreshHardwareAndReconfigureIfNeededLocked(deviceID: deviceID, forceReconfigure: false)
    }

    private func refreshHardwareAndReconfigureIfNeededLocked(
        deviceID: AudioDeviceID?,
        forceReconfigure: Bool
    ) {
        let newSampleRate = deviceID.map(Self.queryDeviceSampleRate(deviceID:)) ?? AudioConstants.sampleRate
        let sampleRateChanged = abs(newSampleRate - configuredSampleRate) > 1e-6

        guard let unit = audioUnit, (sampleRateChanged || forceReconfigure) else {
            let latencyNs = deviceID.map {
                Self.queryOutputLatencyNs(deviceID: $0, sampleRate: configuredSampleRate)
            } ?? 0
            updateHardwareParams(sampleRate: configuredSampleRate, outputLatencyNs: latencyNs)
            return
        }

        // Stop and uninitialize BEFORE changing stream format or updating DSP sample rate so
        // the AudioUnit, RenderParams, and CrossoverDSP never operate at mismatched sample rates.
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)

        let activeSampleRate: Double
        if (try? applyStreamFormat(sampleRate: newSampleRate, to: unit)) != nil {
            configuredSampleRate = newSampleRate
            activeSampleRate = newSampleRate
        } else {
            _ = try? applyStreamFormat(sampleRate: configuredSampleRate, to: unit)
            activeSampleRate = configuredSampleRate
        }

        let activeLatencyNs = deviceID.map {
            Self.queryOutputLatencyNs(deviceID: $0, sampleRate: activeSampleRate)
        } ?? 0

        updateHardwareParams(sampleRate: activeSampleRate, outputLatencyNs: activeLatencyNs)
        os_unfair_lock_lock(paramsLock)
        rtParams = sharedParams
        os_unfair_lock_unlock(paramsLock)
        dsp.configure(sampleRate: activeSampleRate)

        let initStatus = AudioUnitInitialize(unit)
        if initStatus == noErr {
            let startStatus = AudioOutputUnitStart(unit)
            if startStatus == noErr {
                MeshLogger.shared.info(
                    category: .audio,
                    String(
                        format: "CoreAudioPlayer reconfigured (deviceChanged=%@, sampleRateChanged=%@): sampleRate=%.0f Hz, hwOutputLatency=%.2f ms",
                        forceReconfigure ? "true" : "false",
                        sampleRateChanged ? "true" : "false",
                        activeSampleRate,
                        Double(activeLatencyNs) / 1_000_000.0
                    )
                )
            } else {
                MeshLogger.shared.error(
                    category: .audio,
                    "CoreAudioPlayer restart failed after reconfigure (OSStatus \(startStatus))"
                )
            }
        } else {
            MeshLogger.shared.error(
                category: .audio,
                "CoreAudioPlayer re-initialize failed after reconfigure (OSStatus \(initStatus))"
            )
        }
    }
}
