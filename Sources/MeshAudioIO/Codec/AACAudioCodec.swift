import AudioToolbox
import Foundation
import MeshCore

// MARK: - AACCodecError

/// Errors thrown by `AACEncoder` and `AACDecoder`.
public enum AACCodecError: Error, Equatable, Sendable {
    case converterCreationFailed(OSStatus)
    case propertyConfigurationFailed(OSStatus)
    case encodeFailed(OSStatus)
    case decodeFailed(OSStatus)
    case unsupportedCodec(AudioCodecMode)
    case invalidPacketData(String)
}

// MARK: - Shared AudioToolbox Constants & Callbacks

/// Custom non-EOF sentinel returned by `AudioConverterComplexInputDataProc` when the
/// caller has no more staged input bytes right now (returning `noErr` with 0 packets
/// would signal EOF and flush/terminate the `AudioConverter`).
private let kMeshAudioNeedMoreData: OSStatus = 0x6D6F7265 // 'more'

private let kAACFramesPerPacket: Int = 1024
private let kDefaultAACPrimingFrames: Int = 2112
private let kMaxTimelineJumpNs: Int64 = 50_000_000 // 50 ms discontinuity re-anchor threshold

private struct EncoderInputContext {
    var baseAddress: UnsafeMutableRawPointer
    var totalFrames: Int
    var consumedFrames: Int
}

private struct DecoderInputContext {
    var packetData: UnsafeMutableRawPointer
    var packetByteSize: UInt32
    var packetDescPtr: UnsafeMutablePointer<AudioStreamPacketDescription>
    var consumed: Bool
}

private func aacEncoderInputProc(
    _ inAudioConverter: AudioConverterRef,
    _ ioNumberDataPackets: UnsafeMutablePointer<UInt32>,
    _ ioData: UnsafeMutablePointer<AudioBufferList>,
    _ outDataPacketDescription: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
    _ inUserData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inUserData else {
        ioNumberDataPackets.pointee = 0
        return kMeshAudioNeedMoreData
    }

    let context = inUserData.assumingMemoryBound(to: EncoderInputContext.self)
    let availableFrames = context.pointee.totalFrames - context.pointee.consumedFrames
    let requestedFrames = Int(ioNumberDataPackets.pointee)
    guard availableFrames > 0, requestedFrames > 0 else {
        ioNumberDataPackets.pointee = 0
        ioData.pointee.mNumberBuffers = 1
        ioData.pointee.mBuffers.mData = nil
        ioData.pointee.mBuffers.mDataByteSize = 0
        return kMeshAudioNeedMoreData
    }

    let framesToProvide = min(requestedFrames, availableFrames)
    let byteOffset = context.pointee.consumedFrames * AudioConstants.bytesPerFrame
    let byteCount = framesToProvide * AudioConstants.bytesPerFrame

    ioData.pointee.mNumberBuffers = 1
    ioData.pointee.mBuffers.mNumberChannels = UInt32(AudioConstants.channels)
    ioData.pointee.mBuffers.mData = context.pointee.baseAddress.advanced(by: byteOffset)
    ioData.pointee.mBuffers.mDataByteSize = UInt32(byteCount)
    ioNumberDataPackets.pointee = UInt32(framesToProvide)

    context.pointee.consumedFrames += framesToProvide
    return noErr
}

private func aacDecoderInputProc(
    _ inAudioConverter: AudioConverterRef,
    _ ioNumberDataPackets: UnsafeMutablePointer<UInt32>,
    _ ioData: UnsafeMutablePointer<AudioBufferList>,
    _ outDataPacketDescription: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
    _ inUserData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inUserData else {
        ioNumberDataPackets.pointee = 0
        return kMeshAudioNeedMoreData
    }

    let context = inUserData.assumingMemoryBound(to: DecoderInputContext.self)
    guard !context.pointee.consumed else {
        ioNumberDataPackets.pointee = 0
        ioData.pointee.mNumberBuffers = 1
        ioData.pointee.mBuffers.mData = nil
        ioData.pointee.mBuffers.mDataByteSize = 0
        return kMeshAudioNeedMoreData
    }

    context.pointee.consumed = true
    ioNumberDataPackets.pointee = 1
    ioData.pointee.mNumberBuffers = 1
    ioData.pointee.mBuffers.mNumberChannels = UInt32(AudioConstants.channels)
    ioData.pointee.mBuffers.mData = context.pointee.packetData
    ioData.pointee.mBuffers.mDataByteSize = context.pointee.packetByteSize

    if let outDataPacketDescription {
        outDataPacketDescription.pointee = context.pointee.packetDescPtr
    }

    return noErr
}

private func makePCMFormat() -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(
        mSampleRate: AudioConstants.sampleRate,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        mBytesPerPacket: UInt32(AudioConstants.bytesPerFrame),
        mFramesPerPacket: 1,
        mBytesPerFrame: UInt32(AudioConstants.bytesPerFrame),
        mChannelsPerFrame: UInt32(AudioConstants.channels),
        mBitsPerChannel: UInt32(AudioConstants.bytesPerSample * 8),
        mReserved: 0
    )
}

private func makeAACFormat() -> AudioStreamBasicDescription {
    var asbd = AudioStreamBasicDescription(
        mSampleRate: AudioConstants.sampleRate,
        mFormatID: kAudioFormatMPEG4AAC,
        mFormatFlags: 0,
        mBytesPerPacket: 0,
        mFramesPerPacket: UInt32(kAACFramesPerPacket),
        mBytesPerFrame: 0,
        mChannelsPerFrame: UInt32(AudioConstants.channels),
        mBitsPerChannel: 0,
        mReserved: 0
    )
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    _ = AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nil, &size, &asbd)
    if asbd.mFramesPerPacket == 0 {
        asbd.mFramesPerPacket = UInt32(kAACFramesPerPacket)
    }
    return asbd
}

private func queryLeadingPrimingFrames(converter: AudioConverterRef, fallback: Int) -> Int {
    var primeInfo = AudioConverterPrimeInfo(leadingFrames: 0, trailingFrames: 0)
    var size = UInt32(MemoryLayout<AudioConverterPrimeInfo>.size)
    let status = AudioConverterGetProperty(
        converter,
        kAudioConverterPrimeInfo,
        &size,
        &primeInfo
    )
    if status == noErr, primeInfo.leadingFrames > 0 {
        return Int(primeInfo.leadingFrames)
    }
    return fallback
}

/// Converts a signed frame delta at `sampleRate` Hz into a signed nanosecond delta
/// with nearest-integer rounding (no cumulative truncation drift).
@inline(__always)
private func signedFramesToNs(_ frames: Int64, sampleRate: UInt32 = UInt32(AudioConstants.sampleRate)) -> Int64 {
    guard frames != 0, sampleRate > 0 else { return 0 }
    let negative = frames < 0
    let absFrames = frames.magnitude
    let nsUInt = MonotonicClock.scale(
        absFrames,
        numer: 1_000_000_000,
        denom: sampleRate
    )
    let clamped = nsUInt <= UInt64(Int64.max) ? Int64(nsUInt) : Int64.max
    return negative ? -clamped : clamped
}

// MARK: - AACEncoder

/// Native macOS `AudioToolbox` AAC-LC 48 kHz Stereo encoder (256 kbps default) with
/// automatic priming-delay timestamp compensation and configurable batching.
///
/// Typical batching:
/// - `packetsPerBatch = 1` → 1024 frames = 21.33 ms/batch (Video low-latency mode)
/// - `packetsPerBatch = 2` → 2048 frames = 42.67 ms/batch (Music / Weak Wi-Fi mode)
///
/// Thread safety: protected by an internal `NSLock`. Safe to call from capture/network
/// worker threads; do NOT call from CoreAudio real-time render callbacks.
public final class AACEncoder: @unchecked Sendable {
    public let bitrate: UInt32
    /// Reported encoder priming delay in 48 kHz samples (`kAudioConverterPrimeInfo.leadingFrames`).
    public let primingFrames: Int

    private let lock = NSLock()
    private var converter: AudioConverterRef
    private let maxOutputPacketSize: Int
    private var outputPacketBuffer: [UInt8]
    private var packetsPerBatch: Int

    // Staging PCM buffer (interleaved stereo Int16 bytes)
    private var pcmStaging: [UInt8] = []
    private var pcmReadOffset: Int = 0

    // Sample-accurate timeline tracking
    private var anchorServerPlayTimeNs: UInt64?
    private var totalInputFramesFed: Int64 = 0
    private var totalOutputFramesEmitted: Int64 = 0
    private var nextBatchSeq: UInt64 = 0

    // Pending compressed AAC packets waiting to fill a batch
    private struct PendingAACPacket {
        let data: Data
        let playTimeNs: UInt64
    }
    private var pendingPackets: [PendingAACPacket] = []

    /// Creates a 48 kHz Stereo AAC-LC encoder.
    ///
    /// - Parameters:
    ///   - bitrate: Target AAC-LC bitrate in bits per second (default: `256_000`).
    ///   - packetsPerBatch: Number of 1024-frame AAC packets grouped per `EncodedAudioChunkPacket`
    ///     (`1` for Video 21.33 ms, `2` for Music/WeakWiFi 42.67 ms).
    public init(bitrate: UInt32 = 256_000, packetsPerBatch: Int = 2) throws {
        var inFormat = makePCMFormat()
        var outFormat = makeAACFormat()

        var converterRef: AudioConverterRef?
        let createStatus = AudioConverterNew(&inFormat, &outFormat, &converterRef)
        guard createStatus == noErr, let converterRef else {
            throw AACCodecError.converterCreationFailed(createStatus)
        }

        // Configure target bitrate (clamp/select nearest supported if needed).
        var targetBitrate = bitrate
        let bitrateStatus = AudioConverterSetProperty(
            converterRef,
            kAudioConverterEncodeBitRate,
            UInt32(MemoryLayout<UInt32>.size),
            &targetBitrate
        )
        if bitrateStatus != noErr {
            AudioConverterDispose(converterRef)
            throw AACCodecError.propertyConfigurationFailed(bitrateStatus)
        }

        // Query actual configured bitrate (or retain target) and max output packet size.
        var maxPacketSize: UInt32 = 0
        var maxPacketSizePropSize = UInt32(MemoryLayout<UInt32>.size)
        let maxSizeStatus = AudioConverterGetProperty(
            converterRef,
            kAudioConverterPropertyMaximumOutputPacketSize,
            &maxPacketSizePropSize,
            &maxPacketSize
        )
        let resolvedMaxPacketSize = (maxSizeStatus == noErr && maxPacketSize > 0)
            ? Int(maxPacketSize)
            : 4096

        let queriedPriming = queryLeadingPrimingFrames(
            converter: converterRef,
            fallback: kDefaultAACPrimingFrames
        )

        self.bitrate = bitrate
        self.primingFrames = queriedPriming
        self.converter = converterRef
        self.maxOutputPacketSize = resolvedMaxPacketSize
        self.outputPacketBuffer = Array(repeating: 0, count: resolvedMaxPacketSize)
        self.packetsPerBatch = min(max(packetsPerBatch, 1), EncodedAudioChunkPacket.maxPacketCount)

        self.pcmStaging.reserveCapacity(kAACFramesPerPacket * AudioConstants.bytesPerFrame * 4)
        self.pendingPackets.reserveCapacity(self.packetsPerBatch)
    }

    deinit {
        AudioConverterDispose(converter)
    }

    /// Updates the number of 1024-frame AAC packets grouped into each emitted `EncodedAudioChunkPacket`.
    ///
    /// Use `1` for Video mode (21.33 ms) and `2` for Music / Weak Wi-Fi mode (42.67 ms).
    public func setPacketsPerBatch(_ count: Int) {
        lock.lock()
        packetsPerBatch = min(max(count, 1), EncodedAudioChunkPacket.maxPacketCount)
        lock.unlock()
    }

    /// Current batch size in AAC packets (each packet = 1024 stereo frames).
    public var currentPacketsPerBatch: Int {
        lock.lock()
        defer { lock.unlock() }
        return packetsPerBatch
    }

    /// Feeds an interleaved stereo Int16 48 kHz PCM `AudioChunkPacket` into the AAC encoder
    /// and returns zero or more completed `EncodedAudioChunkPacket` batches with exact
    /// priming-compensated `serverPlayTimeNs` timestamps.
    public func encode(chunk: AudioChunkPacket) throws -> [EncodedAudioChunkPacket] {
        guard chunk.frameCount > 0 else { return [] }

        lock.lock()
        defer { lock.unlock() }

        // Establish or verify continuous sample-accurate timeline.
        if let anchor = anchorServerPlayTimeNs {
            let expectedNs = MonotonicClock.addingSignedOffset(
                anchor,
                offsetNs: signedFramesToNs(totalInputFramesFed)
            )
            let driftNs = MonotonicClock.signedDiff(chunk.serverPlayTimeNs, expectedNs)
            if driftNs.magnitude > UInt64(kMaxTimelineJumpNs) {
                // Capture restarted or jumped significantly (e.g. LatencyMode switch):
                // reset codec state cleanly and re-anchor without losing sequence continuity.
                resetStateLocked(preserveSeq: true)
                anchorServerPlayTimeNs = chunk.serverPlayTimeNs
            }
        } else {
            anchorServerPlayTimeNs = chunk.serverPlayTimeNs
        }

        // Append incoming PCM bytes into staging buffer.
        chunk.pcmData.withUnsafeBytes { rawBuf in
            pcmStaging.append(contentsOf: rawBuf)
        }
        totalInputFramesFed += Int64(chunk.frameCount)

        var emittedBatches: [EncodedAudioChunkPacket] = []

        // If `setPacketsPerBatch` lowered the batch size while packets were already staged,
        // emit ready batches immediately so nothing sits orphaned or gets oversized.
        try flushReadyBatchesLocked(into: &emittedBatches)

        // Encode 1024-frame blocks whenever enough PCM frames are staged.
        while stagedFrameCountLocked >= kAACFramesPerPacket {
            let encodedPacket = try encodeOneAACPacketLocked()
            guard let (packetData, packetPlayTimeNs) = encodedPacket else {
                break
            }

            guard packetData.count <= Int(UInt16.max) else {
                throw AACCodecError.invalidPacketData(
                    "Encoded AAC packet exceeds UInt16 size limit: \(packetData.count) bytes"
                )
            }

            pendingPackets.append(PendingAACPacket(data: packetData, playTimeNs: packetPlayTimeNs))
            try flushReadyBatchesLocked(into: &emittedBatches)
        }

        compactStagingLocked()
        return emittedBatches
    }

    /// Resets the underlying `AudioConverter`, staging PCM buffer, pending batch state, and timeline.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        resetStateLocked(preserveSeq: false)
    }

    // MARK: - Internal Helpers

    private var stagedFrameCountLocked: Int {
        (pcmStaging.count - pcmReadOffset) / AudioConstants.bytesPerFrame
    }

    private func flushReadyBatchesLocked(into emittedBatches: inout [EncodedAudioChunkPacket]) throws {
        while pendingPackets.count >= packetsPerBatch {
            let takeCount = packetsPerBatch
            let batchSlice = pendingPackets.prefix(takeCount)
            let batchPlayTimeNs = batchSlice.first!.playTimeNs

            var packetSizes: [UInt16] = []
            packetSizes.reserveCapacity(takeCount)
            var totalBytes = 0
            for item in batchSlice {
                packetSizes.append(UInt16(item.data.count))
                totalBytes += item.data.count
            }

            var payload = Data()
            payload.reserveCapacity(totalBytes)
            for item in batchSlice {
                payload.append(item.data)
            }

            let batchFrameCount = UInt32(takeCount * kAACFramesPerPacket)
            let batch = try EncodedAudioChunkPacket(
                seq: nextBatchSeq,
                serverPlayTimeNs: batchPlayTimeNs,
                codec: .aac256,
                sampleRate: UInt32(AudioConstants.sampleRate),
                frameCount: batchFrameCount,
                packetSizes: packetSizes,
                payloadData: payload
            )
            nextBatchSeq &+= 1
            emittedBatches.append(batch)

            pendingPackets.removeFirst(takeCount)
        }
    }

    private func resetStateLocked(preserveSeq: Bool) {
        _ = AudioConverterReset(converter)
        pcmStaging.removeAll(keepingCapacity: true)
        pcmReadOffset = 0
        anchorServerPlayTimeNs = nil
        totalInputFramesFed = 0
        totalOutputFramesEmitted = 0
        if !preserveSeq {
            nextBatchSeq = 0
        }
        pendingPackets.removeAll(keepingCapacity: true)
    }

    private func encodeOneAACPacketLocked() throws -> (Data, UInt64)? {
        let availableFrames = stagedFrameCountLocked
        guard availableFrames >= kAACFramesPerPacket else { return nil }

        let readByteOffset = pcmReadOffset
        var consumedFrames = 0
        var outPacketCount: UInt32 = 1
        var outPacketDesc = AudioStreamPacketDescription()
        var status: OSStatus = noErr

        let outBufSize = UInt32(maxOutputPacketSize)
        pcmStaging.withUnsafeMutableBytes { inRawBuf in
            guard let inBase = inRawBuf.baseAddress else { return }
            var inputCtx = EncoderInputContext(
                baseAddress: inBase.advanced(by: readByteOffset),
                totalFrames: availableFrames,
                consumedFrames: 0
            )

            outputPacketBuffer.withUnsafeMutableBytes { outRawBuf in
                guard let outBase = outRawBuf.baseAddress else { return }
                var outBufferList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: UInt32(AudioConstants.channels),
                        mDataByteSize: outBufSize,
                        mData: outBase
                    )
                )

                status = withUnsafeMutablePointer(to: &inputCtx) { ctxPtr in
                    AudioConverterFillComplexBuffer(
                        converter,
                        aacEncoderInputProc,
                        ctxPtr,
                        &outPacketCount,
                        &outBufferList,
                        &outPacketDesc
                    )
                }
            }

            consumedFrames = inputCtx.consumedFrames
        }

        if consumedFrames > 0 {
            pcmReadOffset += consumedFrames * AudioConstants.bytesPerFrame
        }

        if status != noErr && status != kMeshAudioNeedMoreData {
            throw AACCodecError.encodeFailed(status)
        }

        guard outPacketCount == 1 else {
            return nil
        }

        let startOffset = Int(outPacketDesc.mStartOffset)
        let byteSize = Int(outPacketDesc.mDataByteSize)
        guard startOffset >= 0, byteSize > 0, startOffset + byteSize <= outputPacketBuffer.count else {
            throw AACCodecError.invalidPacketData(
                "Invalid AAC output packet range: start=\(startOffset), size=\(byteSize)"
            )
        }

        // Compute priming-compensated serverPlayTimeNs for sample 0 of this emitted AAC packet.
        // Output frame `totalOutputFramesEmitted` corresponds to original input frame
        // `totalOutputFramesEmitted - primingFrames`.
        let anchor = anchorServerPlayTimeNs ?? 0
        let compensatedFrameIndex = totalOutputFramesEmitted - Int64(primingFrames)
        let packetPlayTimeNs = MonotonicClock.addingSignedOffset(
            anchor,
            offsetNs: signedFramesToNs(compensatedFrameIndex)
        )
        totalOutputFramesEmitted += Int64(kAACFramesPerPacket)

        let encodedBytes = Data(outputPacketBuffer[startOffset..<(startOffset + byteSize)])
        return (encodedBytes, packetPlayTimeNs)
    }

    private func compactStagingLocked() {
        if pcmReadOffset == pcmStaging.count {
            pcmStaging.removeAll(keepingCapacity: true)
            pcmReadOffset = 0
        } else if pcmReadOffset >= 16_384 && pcmReadOffset * 2 >= pcmStaging.count {
            pcmStaging.removeFirst(pcmReadOffset)
            pcmReadOffset = 0
        }
    }
}

// MARK: - AACDecoder

/// Native macOS `AudioToolbox` AAC-LC 48 kHz Stereo decoder converting batched
/// `EncodedAudioChunkPacket`s into interleaved Int16 stereo `AudioChunkPacket`s ready
/// for direct enqueue into `JitterRingBuffer`.
///
/// Thread safety: protected by an internal `NSLock`. Safe to call from network worker
/// threads; do NOT call from CoreAudio real-time render callbacks.
public final class AACDecoder: @unchecked Sendable {
    /// Reported decoder priming delay in 48 kHz samples (`kAudioConverterPrimeInfo.leadingFrames`).
    public let primingFrames: Int

    private let lock = NSLock()
    private var converter: AudioConverterRef
    private var pcmScratchBuffer: [UInt8]
    private var nextDecodedSeq: UInt64 = 0

    /// Creates a 48 kHz Stereo AAC-LC decoder.
    public init() throws {
        var inFormat = makeAACFormat()
        var outFormat = makePCMFormat()

        var converterRef: AudioConverterRef?
        let createStatus = AudioConverterNew(&inFormat, &outFormat, &converterRef)
        guard createStatus == noErr, let converterRef else {
            throw AACCodecError.converterCreationFailed(createStatus)
        }

        let queriedPriming = queryLeadingPrimingFrames(converter: converterRef, fallback: 0)

        self.primingFrames = queriedPriming
        self.converter = converterRef
        self.pcmScratchBuffer = Array(
            repeating: 0,
            count: kAACFramesPerPacket * AudioConstants.bytesPerFrame
        )
    }

    deinit {
        AudioConverterDispose(converter)
    }

    /// Decodes every AAC packet inside `packet` into 48 kHz Int16 interleaved Stereo
    /// `AudioChunkPacket`s with monotonically advancing `serverPlayTimeNs` and `seq`.
    public func decode(packet: EncodedAudioChunkPacket) throws -> [AudioChunkPacket] {
        guard packet.codec == .aac256 else {
            throw AACCodecError.unsupportedCodec(packet.codec)
        }
        guard packet.sampleRate == UInt32(AudioConstants.sampleRate) else {
            throw AACCodecError.invalidPacketData(
                "Unsupported AAC sampleRate \(packet.sampleRate) Hz (expected \(UInt32(AudioConstants.sampleRate)) Hz)"
            )
        }

        lock.lock()
        defer { lock.unlock() }

        let sampleRate = packet.sampleRate
        var results: [AudioChunkPacket] = []
        results.reserveCapacity(packet.packetSizes.count)

        var payloadCursor = 0
        var cumulativeDecodedFrames: Int64 = 0

        for packetSizeU16 in packet.packetSizes {
            let packetSize = Int(packetSizeU16)
            guard packetSize > 0, payloadCursor + packetSize <= packet.payloadData.count else {
                throw AACCodecError.invalidPacketData(
                    "Invalid AAC sub-packet slice: offset=\(payloadCursor), size=\(packetSize), total=\(packet.payloadData.count)"
                )
            }

            let decodedFrames = try decodeOnePacketLocked(
                payloadData: packet.payloadData,
                offset: payloadCursor,
                byteCount: packetSize
            )
            payloadCursor += packetSize

            guard decodedFrames > 0 else {
                continue
            }

            let byteCount = decodedFrames * AudioConstants.bytesPerFrame
            guard byteCount <= pcmScratchBuffer.count else {
                throw AACCodecError.invalidPacketData(
                    "Decoded frame count \(decodedFrames) exceeds scratch buffer capacity"
                )
            }

            let frameOffset = cumulativeDecodedFrames - Int64(primingFrames)
            let chunkPlayTimeNs = MonotonicClock.addingSignedOffset(
                packet.serverPlayTimeNs,
                offsetNs: signedFramesToNs(frameOffset, sampleRate: sampleRate)
            )
            cumulativeDecodedFrames += Int64(decodedFrames)

            let pcmData = Data(pcmScratchBuffer[0..<byteCount])
            let chunk = try AudioChunkPacket(
                seq: nextDecodedSeq,
                serverPlayTimeNs: chunkPlayTimeNs,
                frameCount: UInt32(decodedFrames),
                pcmData: pcmData
            )
            nextDecodedSeq &+= 1
            results.append(chunk)
        }

        return results
    }

    /// Resets the underlying `AudioConverter` and sequence counter (e.g. on client reconnect).
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        _ = AudioConverterReset(converter)
        nextDecodedSeq = 0
    }

    // MARK: - Internal Helpers

    private func decodeOnePacketLocked(
        payloadData: Data,
        offset: Int,
        byteCount: Int
    ) throws -> Int {
        var outFrameCount: UInt32 = UInt32(kAACFramesPerPacket)
        var status: OSStatus = noErr
        let outByteCapacity = UInt32(pcmScratchBuffer.count)

        payloadData.withUnsafeBytes { rawInBuf in
            guard let rawBase = rawInBuf.baseAddress else { return }
            let packetPtr = UnsafeMutableRawPointer(mutating: rawBase.advanced(by: offset))
            var packetDesc = AudioStreamPacketDescription(
                mStartOffset: 0,
                mVariableFramesInPacket: 0,
                mDataByteSize: UInt32(byteCount)
            )

            withUnsafeMutablePointer(to: &packetDesc) { descPtr in
                var inputCtx = DecoderInputContext(
                    packetData: packetPtr,
                    packetByteSize: UInt32(byteCount),
                    packetDescPtr: descPtr,
                    consumed: false
                )

                pcmScratchBuffer.withUnsafeMutableBytes { rawOutBuf in
                    guard let outBase = rawOutBuf.baseAddress else { return }
                    var outBufferList = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(
                            mNumberChannels: UInt32(AudioConstants.channels),
                            mDataByteSize: outByteCapacity,
                            mData: outBase
                        )
                    )

                    status = withUnsafeMutablePointer(to: &inputCtx) { ctxPtr in
                        AudioConverterFillComplexBuffer(
                            converter,
                            aacDecoderInputProc,
                            ctxPtr,
                            &outFrameCount,
                            &outBufferList,
                            nil
                        )
                    }
                }
            }
        }

        if status != noErr && status != kMeshAudioNeedMoreData {
            _ = AudioConverterReset(converter)
            throw AACCodecError.decodeFailed(status)
        }

        return Int(outFrameCount)
    }
}
