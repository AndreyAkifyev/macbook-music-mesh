import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import MeshCore
import os

// MARK: - RecordedMicSegment

/// A mono Float32 microphone recording segment anchored to a monotonic server/host timestamp.
public struct RecordedMicSegment: Equatable, Sendable {
    /// Recorded mono Float32 audio samples.
    public let samples: [Float]
    /// Hardware input sample rate in Hz at which `samples` were captured.
    public let sampleRate: Double
    /// Exact `MonotonicClock.hostTimeToNs` timestamp of `samples[0]`.
    public let startServerTimeNs: UInt64

    public init(samples: [Float], sampleRate: Double, startServerTimeNs: UInt64) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.startServerTimeNs = startServerTimeNs
    }
}

// MARK: - MicrophoneRecorderError

/// Errors thrown while configuring, starting, or capturing with `MicrophoneRecorder`.
public enum MicrophoneRecorderError: Error, LocalizedError, Equatable, Sendable {
    case permissionDenied
    case noInputDevice
    case audioUnitSetupFailed(OSStatus)
    case startFailed(OSStatus)
    case alreadyRecording
    case notRunning
    case captureCancelled

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Microphone permission has not been granted."
        case .noInputDevice:
            return "No default macOS audio input device is available."
        case .audioUnitSetupFailed(let status):
            return "Failed to configure HAL input AudioUnit (OSStatus \(status))."
        case .startFailed(let status):
            return "Failed to start HAL input AudioUnit (OSStatus \(status))."
        case .alreadyRecording:
            return "A microphone recording segment is already in progress."
        case .notRunning:
            return "MicrophoneRecorder must be started before recording a segment."
        case .captureCancelled:
            return "Microphone segment capture was cancelled."
        }
    }
}

// MARK: - MicrophoneRecorder

/// Real-time-safe macOS microphone recorder backed by `kAudioUnitSubType_HALOutput` (macOS 13.0+).
///
/// Designed for acoustic delay calibration on the Master node:
/// - Queries the default input device's native sample rate and channel count (supporting 1-ch,
///   2-ch, and 3-ch MacBook Pro microphone arrays without format conversion errors).
/// - Pre-allocates all scratch `AudioBufferList` channel buffers and the recording capture buffer
///   in `start()` before the AudioUnit begins running — ZERO allocations and ZERO blocking locks
///   inside the CoreAudio real-time input callback.
/// - Disposes the AudioUnit immediately on `stop()` / `deinit` so macOS turns off the orange
///   microphone indicator promptly when calibration completes.
public final class MicrophoneRecorder: @unchecked Sendable {

    private enum CaptureState {
        case idle
        case armed
        case draining
    }

    private static let defaultMaxSegmentSeconds: Double = 3.0
    private static let maximumAllowedSegmentSeconds: Double = 60.0
    private static let minimumMaxFramesPerSlice: Int = 4096
    private static let maximumAllowedFramesPerSlice: Int = 131_072
    private static let completionQueueKey = DispatchSpecificKey<UInt8>()

    private let maxSegmentDurationSeconds: Double
    private let lifecycleLock = NSLock()
    private let stateLock: os_unfair_lock_t

    private let completionQueue = DispatchQueue(
        label: "com.meshaudio.mic.completion",
        qos: .userInitiated
    )
    private let completionSource: DispatchSourceUserDataOr

    // Lifecycle & hardware state (guarded by lifecycleLock; read by RT only while AudioUnit runs)
    private var audioUnit: AudioUnit?
    private var _isRunning: Bool = false
    private var activeSampleRate: Double = AudioConstants.sampleRate
    private var activeChannelCount: Int = 1

    // Pre-allocated RT scratch buffers (allocated in start(), freed in stop() after AU disposal)
    private var scratchABL: UnsafeMutableAudioBufferListPointer?
    private var scratchChannelTable: UnsafeMutablePointer<UnsafeMutablePointer<Float>>?
    private var scratchChannelCount: Int = 0
    private var scratchMaxFrames: Int = 0

    // Pre-allocated capture buffer (allocated in start(), freed in stop() after AU + completionQueue drain)
    private var captureBuffer: UnsafeMutablePointer<Float>?
    private var captureCapacity: Int = 0

    // Capture state machine (guarded by stateLock; accessed non-blockingly on RT thread via trylock)
    private var captureState: CaptureState = .idle
    private var activeToken: UInt64 = 0
    private var nextTokenCounter: UInt64 = 1
    private var targetSamples: Int = 0
    private var writtenSamples: Int = 0
    private var hasFirstTimestamp: Bool = false
    private var firstFrameHostTimeNs: UInt64 = 0
    private var activeContinuation: CheckedContinuation<RecordedMicSegment, Error>?

    public init(maxSegmentDurationSeconds: Double = 3.0) {
        let finiteDuration = maxSegmentDurationSeconds.isFinite
            ? maxSegmentDurationSeconds
            : Self.defaultMaxSegmentSeconds
        self.maxSegmentDurationSeconds = min(
            max(0.5, finiteDuration),
            Self.maximumAllowedSegmentSeconds
        )
        self.stateLock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.stateLock.initialize(to: os_unfair_lock())

        if let deviceID = Self.defaultInputDeviceID() {
            self.activeSampleRate = Self.queryDeviceSampleRate(deviceID: deviceID)
        } else {
            self.activeSampleRate = AudioConstants.sampleRate
        }

        self.completionQueue.setSpecific(key: Self.completionQueueKey, value: 1)
        self.completionSource = DispatchSource.makeUserDataOrSource(queue: completionQueue)
        self.completionSource.setEventHandler { [weak self] in
            self?.handleCaptureCompletedOnCompletionQueue()
        }
        self.completionSource.resume()
    }

    deinit {
        stop()
        completionSource.cancel()
        stateLock.deinitialize(count: 1)
        stateLock.deallocate()
    }

    // MARK: - Permission Helpers

    /// Returns the current macOS TCC microphone authorization status.
    public static func permissionStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    /// Prompts the user for macOS microphone access if not yet determined.
    public static func requestPermission() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    // MARK: - Public Status & Lifecycle

    /// Active (or last queried default input device) microphone sample rate in Hz.
    public var currentSampleRate: Double {
        os_unfair_lock_lock(stateLock)
        let sr = activeSampleRate
        os_unfair_lock_unlock(stateLock)
        return sr
    }

    /// `true` while the microphone HAL AudioUnit is running.
    public var isRunning: Bool {
        lifecycleLock.lock()
        let running = _isRunning
        lifecycleLock.unlock()
        return running
    }

    /// Opens, configures, pre-allocates buffers for, and starts the default input HAL AudioUnit.
    ///
    /// Idempotent if already running.
    public func start() throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        if _isRunning {
            return
        }

        guard Self.permissionStatus() == .authorized else {
            let err = MicrophoneRecorderError.permissionDenied
            MeshLogger.shared.error(category: .audio, "MicrophoneRecorder start failed: \(err.localizedDescription)")
            throw err
        }

        guard let inputDeviceID = Self.defaultInputDeviceID() else {
            let err = MicrophoneRecorderError.noInputDevice
            MeshLogger.shared.error(category: .audio, "MicrophoneRecorder start failed: \(err.localizedDescription)")
            throw err
        }

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )

        guard let component = AudioComponentFindNext(nil, &desc) else {
            let err = MicrophoneRecorderError.audioUnitSetupFailed(kAudioUnitErr_InvalidProperty)
            MeshLogger.shared.error(category: .audio, "MicrophoneRecorder start failed: \(err.localizedDescription)")
            throw err
        }

        var unitOpt: AudioUnit?
        let createStatus = AudioComponentInstanceNew(component, &unitOpt)
        guard createStatus == noErr, let unit = unitOpt else {
            let err = MicrophoneRecorderError.audioUnitSetupFailed(createStatus)
            MeshLogger.shared.error(category: .audio, "MicrophoneRecorder start failed: \(err.localizedDescription)")
            throw err
        }

        var allocatedABL: UnsafeMutableAudioBufferListPointer?
        var allocatedChannelTable: UnsafeMutablePointer<UnsafeMutablePointer<Float>>?
        var allocatedChannelCount = 0
        var allocatedMaxFrames = 0
        var allocatedCaptureBuf: UnsafeMutablePointer<Float>?
        var allocatedCaptureCap = 0

        func cleanupOnFailure(resetCommittedState: Bool = false) {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            if resetCommittedState {
                resetBuffersAfterFailedStartLocked()
            }
            Self.deallocateScratchBuffers(
                abl: &allocatedABL,
                channelTable: &allocatedChannelTable,
                channelCount: &allocatedChannelCount,
                maxFrames: allocatedMaxFrames
            )
            if let buf = allocatedCaptureBuf {
                buf.deinitialize(count: allocatedCaptureCap)
                buf.deallocate()
                allocatedCaptureBuf = nil
                allocatedCaptureCap = 0
            }
        }

        // 1. Enable input on bus 1, disable output on bus 0
        var enableInput: UInt32 = 1
        let enableInStatus = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Input,
            1,
            &enableInput,
            UInt32(MemoryLayout<UInt32>.size)
        )
        guard enableInStatus == noErr else {
            cleanupOnFailure()
            let err = MicrophoneRecorderError.audioUnitSetupFailed(enableInStatus)
            MeshLogger.shared.error(category: .audio, "MicrophoneRecorder start failed: \(err.localizedDescription)")
            throw err
        }

        var enableOutput: UInt32 = 0
        let enableOutStatus = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Output,
            0,
            &enableOutput,
            UInt32(MemoryLayout<UInt32>.size)
        )
        guard enableOutStatus == noErr else {
            cleanupOnFailure()
            let err = MicrophoneRecorderError.audioUnitSetupFailed(enableOutStatus)
            MeshLogger.shared.error(category: .audio, "MicrophoneRecorder start failed: \(err.localizedDescription)")
            throw err
        }

        // 2. Bind AudioUnit to the default input device
        var mutableDeviceID = inputDeviceID
        let setDevStatus = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &mutableDeviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard setDevStatus == noErr else {
            cleanupOnFailure()
            let err = MicrophoneRecorderError.audioUnitSetupFailed(setDevStatus)
            MeshLogger.shared.error(category: .audio, "MicrophoneRecorder start failed: \(err.localizedDescription)")
            throw err
        }

        // 3. Query native hardware input format on Input scope, element 1
        var nativeFormat = AudioStreamBasicDescription()
        var nativeFormatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let getFmtStatus = AudioUnitGetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            1,
            &nativeFormat,
            &nativeFormatSize
        )
        guard getFmtStatus == noErr else {
            cleanupOnFailure()
            let err = MicrophoneRecorderError.audioUnitSetupFailed(getFmtStatus)
            MeshLogger.shared.error(category: .audio, "MicrophoneRecorder start failed: \(err.localizedDescription)")
            throw err
        }

        let sampleRate: Double
        if nativeFormat.mSampleRate.isFinite && nativeFormat.mSampleRate > 0.0 {
            sampleRate = nativeFormat.mSampleRate
        } else {
            sampleRate = Self.queryDeviceSampleRate(deviceID: inputDeviceID)
        }
        let channels = max(1, Int(nativeFormat.mChannelsPerFrame))

        // 4. Configure Output scope of element 1 to Float32 non-interleaved at exact native SR & channels
        var clientFormat = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat
                | kAudioFormatFlagIsNonInterleaved
                | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let setFmtStatus = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output,
            1,
            &clientFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard setFmtStatus == noErr else {
            cleanupOnFailure()
            let err = MicrophoneRecorderError.audioUnitSetupFailed(setFmtStatus)
            MeshLogger.shared.error(category: .audio, "MicrophoneRecorder start failed: \(err.localizedDescription)")
            throw err
        }

        // 5. Determine maximum frames per slice and pre-allocate scratch + capture buffers
        var maxFramesPerSlice: UInt32 = 0
        var maxSliceSize = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioUnitGetProperty(
            unit,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &maxFramesPerSlice,
            &maxSliceSize
        )
        let deviceBufferFrames = Self.queryInputBufferFrameSize(deviceID: inputDeviceID) ?? 0
        allocatedMaxFrames = min(
            Self.maximumAllowedFramesPerSlice,
            max(
                Self.minimumMaxFramesPerSlice,
                max(Int(maxFramesPerSlice), Int(deviceBufferFrames))
            )
        )
        var requestedMaxSlice = UInt32(allocatedMaxFrames)
        _ = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &requestedMaxSlice,
            UInt32(MemoryLayout<UInt32>.size)
        )

        let abl = AudioBufferList.allocate(maximumBuffers: channels)
        allocatedABL = abl
        let table = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: channels)
        allocatedChannelTable = table
        allocatedChannelCount = channels
        for ch in 0..<channels {
            let ptr = UnsafeMutablePointer<Float>.allocate(capacity: allocatedMaxFrames)
            ptr.initialize(repeating: 0.0, count: allocatedMaxFrames)
            (table + ch).initialize(to: ptr)
            abl[ch] = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: UInt32(allocatedMaxFrames * MemoryLayout<Float>.stride),
                mData: UnsafeMutableRawPointer(ptr)
            )
        }

        allocatedCaptureCap = max(1, Int((sampleRate * maxSegmentDurationSeconds).rounded()))
        let capPtr = UnsafeMutablePointer<Float>.allocate(capacity: allocatedCaptureCap)
        capPtr.initialize(repeating: 0.0, count: allocatedCaptureCap)
        allocatedCaptureBuf = capPtr

        // 6. Install real-time input callback
        var callbackStruct = AURenderCallbackStruct(
            inputProc: Self.inputCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        let cbStatus = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_SetInputCallback,
            kAudioUnitScope_Global,
            0,
            &callbackStruct,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard cbStatus == noErr else {
            cleanupOnFailure()
            let err = MicrophoneRecorderError.audioUnitSetupFailed(cbStatus)
            MeshLogger.shared.error(category: .audio, "MicrophoneRecorder start failed: \(err.localizedDescription)")
            throw err
        }

        // Commit pre-allocated buffers & metadata BEFORE starting AU so RT callback sees them immediately
        self.audioUnit = unit
        self.scratchABL = allocatedABL
        self.scratchChannelTable = allocatedChannelTable
        self.scratchChannelCount = allocatedChannelCount
        self.scratchMaxFrames = allocatedMaxFrames
        self.activeChannelCount = channels

        os_unfair_lock_lock(stateLock)
        self.activeSampleRate = sampleRate
        self.captureBuffer = allocatedCaptureBuf
        self.captureCapacity = allocatedCaptureCap
        self.captureState = .idle
        self.targetSamples = 0
        self.writtenSamples = 0
        self.hasFirstTimestamp = false
        self.firstFrameHostTimeNs = 0
        os_unfair_lock_unlock(stateLock)

        // 7. Initialize & start the AudioUnit
        let initStatus = AudioUnitInitialize(unit)
        guard initStatus == noErr else {
            cleanupOnFailure(resetCommittedState: true)
            let err = MicrophoneRecorderError.audioUnitSetupFailed(initStatus)
            MeshLogger.shared.error(category: .audio, "MicrophoneRecorder start failed: \(err.localizedDescription)")
            throw err
        }

        let startStatus = AudioOutputUnitStart(unit)
        guard startStatus == noErr else {
            cleanupOnFailure(resetCommittedState: true)
            let err = MicrophoneRecorderError.startFailed(startStatus)
            MeshLogger.shared.error(category: .audio, "MicrophoneRecorder start failed: \(err.localizedDescription)")
            throw err
        }

        self._isRunning = true

        MeshLogger.shared.info(
            category: .audio,
            String(
                format: "MicrophoneRecorder started: sampleRate=%.0f Hz, channels=%d",
                sampleRate,
                channels
            )
        )
    }

    /// Stops and disposes the microphone AudioUnit immediately so macOS turns off the orange
    /// mic indicator, cancels any in-flight recording, and releases pre-allocated buffers.
    ///
    /// Idempotent: safe to call multiple times or when already stopped.
    public func stop() {
        var continuationToCancel: CheckedContinuation<RecordedMicSegment, Error>?

        lifecycleLock.lock()
        let unitToDispose = audioUnit
        audioUnit = nil
        _isRunning = false

        // Stop & dispose AU first so the real-time input callback can no longer execute
        if let unit = unitToDispose {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            MeshLogger.shared.info(category: .audio, "MicrophoneRecorder stopped")
        }

        // Cancel any armed/pending capture continuation before draining completionQueue
        os_unfair_lock_lock(stateLock)
        continuationToCancel = activeContinuation
        activeContinuation = nil
        captureState = .idle
        targetSamples = 0
        writtenSamples = 0
        hasFirstTimestamp = false
        firstFrameHostTimeNs = 0
        let bufToFree = captureBuffer
        let capToFree = captureCapacity
        captureBuffer = nil
        captureCapacity = 0
        os_unfair_lock_unlock(stateLock)

        // Ensure any in-flight completionQueue handler has finished reading captureBuffer.
        // Guard against re-entrancy in case deinit runs on completionQueue after the last
        // external strong reference was released during continuation resumption.
        if DispatchQueue.getSpecific(key: Self.completionQueueKey) == nil {
            completionQueue.sync {}
        }

        Self.deallocateScratchBuffers(
            abl: &scratchABL,
            channelTable: &scratchChannelTable,
            channelCount: &scratchChannelCount,
            maxFrames: scratchMaxFrames
        )
        scratchMaxFrames = 0

        if let bufToFree {
            bufToFree.deinitialize(count: capToFree)
            bufToFree.deallocate()
        }
        lifecycleLock.unlock()

        continuationToCancel?.resume(throwing: MicrophoneRecorderError.captureCancelled)
    }

    /// Records a mono microphone segment of `durationMs` milliseconds (clamped to pre-allocated
    /// capacity), anchored to the exact `MonotonicClock.hostTimeToNs` timestamp of sample 0.
    ///
    /// Supports cooperative Swift `Task` cancellation cleanly without leaking continuations.
    public func recordSegment(durationMs: Int) async throws -> RecordedMicSegment {
        guard isRunning else {
            throw MicrophoneRecorderError.notRunning
        }

        let token = allocateCaptureToken()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RecordedMicSegment, Error>) in
                self.armCapture(
                    token: token,
                    durationMs: durationMs,
                    continuation: continuation
                )
            }
        } onCancel: {
            self.cancelActiveCapture(token: token)
        }
    }

    private func allocateCaptureToken() -> UInt64 {
        os_unfair_lock_lock(stateLock)
        let token = nextTokenCounter
        nextTokenCounter &+= 1
        os_unfair_lock_unlock(stateLock)
        return token
    }

    private func armCapture(
        token: UInt64,
        durationMs: Int,
        continuation: CheckedContinuation<RecordedMicSegment, Error>
    ) {
        var immediateError: Error?

        os_unfair_lock_lock(stateLock)
        // Evaluate Task.isCancelled INSIDE stateLock so a concurrent onCancel firing
        // before armCapture acquires stateLock can never be missed.
        if Task.isCancelled {
            immediateError = MicrophoneRecorderError.captureCancelled
        } else if captureBuffer == nil || captureCapacity == 0 {
            immediateError = MicrophoneRecorderError.notRunning
        } else if captureState != .idle {
            immediateError = MicrophoneRecorderError.alreadyRecording
        } else {
            let safeMs = max(1, durationMs)
            let requestedDouble = (activeSampleRate * Double(safeMs) / 1000.0).rounded()
            let clampedTarget: Int
            if !requestedDouble.isFinite || requestedDouble >= Double(captureCapacity) {
                clampedTarget = captureCapacity
            } else {
                clampedTarget = max(1, Int(requestedDouble))
            }
            activeToken = token
            targetSamples = clampedTarget
            writtenSamples = 0
            hasFirstTimestamp = false
            firstFrameHostTimeNs = 0
            activeContinuation = continuation
            captureState = .armed
        }
        os_unfair_lock_unlock(stateLock)

        if let immediateError {
            continuation.resume(throwing: immediateError)
        }
    }

    // MARK: - Real-Time Input Callback (Zero Allocations, Zero Blocking Locks)

    private static let inputCallback: AURenderCallback = {
        inRefCon, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, _ in
        let recorder = Unmanaged<MicrophoneRecorder>.fromOpaque(inRefCon).takeUnretainedValue()
        return recorder.handleInputCallback(
            ioActionFlags: ioActionFlags,
            inTimeStamp: inTimeStamp,
            inBusNumber: inBusNumber,
            inNumberFrames: inNumberFrames
        )
    }

    private func handleInputCallback(
        ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        inTimeStamp: UnsafePointer<AudioTimeStamp>,
        inBusNumber: UInt32,
        inNumberFrames: UInt32
    ) -> OSStatus {
        guard let unit = audioUnit,
              let abl = scratchABL,
              let channelTable = scratchChannelTable,
              inNumberFrames > 0 else {
            return noErr
        }

        let frameCount = Int(inNumberFrames)
        guard frameCount <= scratchMaxFrames else {
            return noErr
        }

        let channels = scratchChannelCount
        guard channels > 0 else { return noErr }
        let byteSize = UInt32(frameCount * MemoryLayout<Float>.stride)
        abl.unsafeMutablePointer.pointee.mNumberBuffers = UInt32(channels)
        for ch in 0..<channels {
            abl[ch].mNumberChannels = 1
            abl[ch].mDataByteSize = byteSize
            abl[ch].mData = UnsafeMutableRawPointer(channelTable[ch])
        }

        let status = AudioUnitRender(
            unit,
            ioActionFlags,
            inTimeStamp,
            inBusNumber,
            inNumberFrames,
            abl.unsafeMutablePointer
        )
        guard status == noErr else {
            return status
        }

        var renderedFrames = frameCount
        for ch in 0..<channels {
            let chFrames = Int(abl[ch].mDataByteSize) / MemoryLayout<Float>.stride
            if chFrames < renderedFrames {
                renderedFrames = chFrames
            }
        }
        guard renderedFrames > 0 else {
            return noErr
        }

        let hostTimeNs: UInt64
        if inTimeStamp.pointee.mFlags.contains(.hostTimeValid) {
            hostTimeNs = MonotonicClock.hostTimeToNs(inTimeStamp.pointee.mHostTime)
        } else {
            hostTimeNs = MonotonicClock.nowNs()
        }

        ingestNonInterleavedChannelsRT(
            channelPointers: UnsafePointer(channelTable),
            channelCount: channels,
            frameCount: renderedFrames,
            hostTimeNs: hostTimeNs
        )

        return noErr
    }

    /// Real-time-safe channel downmix and copy into the pre-allocated capture buffer.
    /// Zero heap allocations, zero ARC traffic, and non-blocking (`os_unfair_lock_trylock`).
    internal func ingestNonInterleavedChannelsRT(
        channelPointers: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int,
        hostTimeNs: UInt64
    ) {
        guard frameCount > 0, channelCount > 0 else { return }

        var shouldSignalCompletion = false

        if os_unfair_lock_trylock(stateLock) {
            if captureState == .armed, let dst = captureBuffer {
                if !hasFirstTimestamp {
                    firstFrameHostTimeNs = hostTimeNs
                    hasFirstTimestamp = true
                }

                let remaining = targetSamples - writtenSamples
                let toCopy = min(frameCount, remaining)
                if toCopy > 0 {
                    let writeOffset = writtenSamples
                    if channelCount == 1 {
                        let ch0 = channelPointers[0]
                        for i in 0..<toCopy {
                            let s = ch0[i]
                            dst[writeOffset + i] = s.isFinite ? s : 0.0
                        }
                    } else {
                        let invChannels = 1.0 / Float(channelCount)
                        for i in 0..<toCopy {
                            var sum: Float = 0.0
                            for ch in 0..<channelCount {
                                let s = channelPointers[ch][i]
                                if s.isFinite {
                                    sum += s
                                }
                            }
                            let avg = sum * invChannels
                            dst[writeOffset + i] = avg.isFinite ? avg : 0.0
                        }
                    }
                    writtenSamples += toCopy
                }

                if writtenSamples >= targetSamples {
                    captureState = .draining
                    shouldSignalCompletion = true
                }
            }
            os_unfair_lock_unlock(stateLock)
        }

        if shouldSignalCompletion {
            completionSource.or(data: 1)
        }
    }

    // MARK: - Non-RT Completion & Cancellation

    private func handleCaptureCompletedOnCompletionQueue() {
        var continuation: CheckedContinuation<RecordedMicSegment, Error>?
        var bufferPtr: UnsafeMutablePointer<Float>?
        var sampleCount: Int = 0
        var sampleRate: Double = AudioConstants.sampleRate
        var startNs: UInt64 = 0

        os_unfair_lock_lock(stateLock)
        if captureState == .draining,
           let cont = activeContinuation,
           let buf = captureBuffer {
            continuation = cont
            activeContinuation = nil
            bufferPtr = buf
            sampleCount = writtenSamples
            sampleRate = activeSampleRate
            startNs = firstFrameHostTimeNs
        }
        os_unfair_lock_unlock(stateLock)

        guard let continuation, let bufferPtr else { return }

        // Copy samples off the pre-allocated RT buffer on completionQueue (non-RT)
        let samples = Array(UnsafeBufferPointer(start: bufferPtr, count: sampleCount))

        os_unfair_lock_lock(stateLock)
        if captureState == .draining {
            captureState = .idle
            writtenSamples = 0
            targetSamples = 0
            hasFirstTimestamp = false
        }
        os_unfair_lock_unlock(stateLock)

        let segment = RecordedMicSegment(
            samples: samples,
            sampleRate: sampleRate,
            startServerTimeNs: startNs
        )
        continuation.resume(returning: segment)
    }

    private func cancelActiveCapture(token: UInt64) {
        var continuationToCancel: CheckedContinuation<RecordedMicSegment, Error>?

        os_unfair_lock_lock(stateLock)
        if activeToken == token, let cont = activeContinuation {
            continuationToCancel = cont
            activeContinuation = nil
            captureState = .idle
            writtenSamples = 0
            targetSamples = 0
            hasFirstTimestamp = false
        }
        os_unfair_lock_unlock(stateLock)

        continuationToCancel?.resume(throwing: MicrophoneRecorderError.captureCancelled)
    }

    // MARK: - Testing Helpers (Internal)

    /// Starts the capture buffer in a simulated (no-hardware) mode for deterministic unit testing
    /// of multi-channel mono downmix, timestamping, `alreadyRecording`, and `Task` cancellation
    /// without requiring live macOS microphone permission.
    internal func startSimulatedForTesting(sampleRate: Double, channels: Int) {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        guard !_isRunning else { return }
        let safeSR = (sampleRate.isFinite && sampleRate > 0.0) ? sampleRate : AudioConstants.sampleRate
        let cap = max(1, Int((safeSR * maxSegmentDurationSeconds).rounded()))
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: cap)
        buf.initialize(repeating: 0.0, count: cap)

        activeChannelCount = max(1, channels)
        os_unfair_lock_lock(stateLock)
        activeSampleRate = safeSR
        captureBuffer = buf
        captureCapacity = cap
        captureState = .idle
        writtenSamples = 0
        targetSamples = 0
        hasFirstTimestamp = false
        firstFrameHostTimeNs = 0
        os_unfair_lock_unlock(stateLock)

        _isRunning = true
    }

    // MARK: - CoreAudio Hardware Queries & Cleanup Helpers

    private func resetBuffersAfterFailedStartLocked() {
        audioUnit = nil
        scratchABL = nil
        scratchChannelTable = nil
        scratchChannelCount = 0
        scratchMaxFrames = 0
        os_unfair_lock_lock(stateLock)
        captureBuffer = nil
        captureCapacity = 0
        captureState = .idle
        os_unfair_lock_unlock(stateLock)
    }

    private static func deallocateScratchBuffers(
        abl: inout UnsafeMutableAudioBufferListPointer?,
        channelTable: inout UnsafeMutablePointer<UnsafeMutablePointer<Float>>?,
        channelCount: inout Int,
        maxFrames: Int
    ) {
        if let list = abl {
            free(list.unsafeMutablePointer)
            abl = nil
        }
        if let table = channelTable {
            for ch in 0..<channelCount {
                let ptr = table[ch]
                if maxFrames > 0 {
                    ptr.deinitialize(count: maxFrames)
                }
                ptr.deallocate()
            }
            table.deinitialize(count: channelCount)
            table.deallocate()
            channelTable = nil
        }
        channelCount = 0
    }

    public static func defaultInputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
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

    private static func queryDeviceSampleRate(deviceID: AudioDeviceID) -> Double {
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

    private static func queryInputBufferFrameSize(deviceID: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var frames: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &dataSize,
            &frames
        )
        return status == noErr ? frames : nil
    }
}
