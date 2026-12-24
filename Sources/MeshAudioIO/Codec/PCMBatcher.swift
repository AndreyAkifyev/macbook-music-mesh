import Foundation
import MeshCore

/// Thread-safe stateful PCM audio chunk batcher for `AudioCodecMode.pcm16` (Lossless) mode.
///
/// Combines small 10 ms (480-frame) capture chunks into larger fixed-size wire batches to reduce
/// TCP packet rate and Wi-Fi overhead while preserving sample-accurate `serverPlayTimeNs` timestamps:
/// - `1920` frames = 40 ms/batch (25 packets/s) for Music / Weak Wi-Fi modes.
/// - `960` frames = 20 ms/batch (50 packets/s) for Video low-latency mode.
///
/// Thread safety: protected by an internal `NSLock`. Safe to call from capture/network worker
/// threads; do NOT call from CoreAudio real-time render callbacks.
public final class PCMBatcher: @unchecked Sendable {
    public static let defaultFramesPerBatch: Int = 1920
    /// Maximum frames that fit inside a single `WireFrame` `AudioChunkPacket` payload (1 MiB cap).
    public static let maxFramesPerBatch: Int =
        (Int(WireFrame.maxFramePayloadSize) - AudioChunkPacket.headerSize) / AudioConstants.bytesPerFrame
    private static let maxTimelineJumpNs: UInt64 = 50_000_000 // 50 ms discontinuity threshold

    private let lock = NSLock()
    private var framesPerBatch: Int

    // Staging buffer of interleaved stereo Int16 PCM bytes (`AudioConstants.bytesPerFrame` per frame).
    private var stagingBytes: [UInt8] = []
    private var readOffset: Int = 0

    // Sample-accurate timeline anchored to the first frame of the current continuous segment.
    private var anchorPlayTimeNs: UInt64?
    private var totalInputFramesSinceAnchor: UInt64 = 0
    private var totalOutputFramesSinceAnchor: UInt64 = 0
    private var nextBatchSeq: UInt64 = 0

    /// Creates a PCM batcher grouping incoming chunks into `framesPerBatch`-frame `AudioChunkPacket`s.
    ///
    /// - Parameter framesPerBatch: Number of stereo 48 kHz PCM frames per emitted batch
    ///   (`1920` = 40 ms for Music/WeakWiFi, `960` = 20 ms for Video). Clamped to `1...maxFramesPerBatch`.
    public init(framesPerBatch: Int = PCMBatcher.defaultFramesPerBatch) {
        let safeFrames = Self.clampFramesPerBatch(framesPerBatch)
        self.framesPerBatch = safeFrames
        let initialReserveBytes = min(safeFrames * AudioConstants.bytesPerFrame * 2, 65_536)
        self.stagingBytes.reserveCapacity(initialReserveBytes)
    }

    private static func clampFramesPerBatch(_ frames: Int) -> Int {
        min(max(1, frames), maxFramesPerBatch)
    }

    /// Current target batch size in stereo PCM frames.
    public var currentFramesPerBatch: Int {
        lock.lock()
        defer { lock.unlock() }
        return framesPerBatch
    }

    /// Number of stereo PCM frames currently staged waiting to complete the next batch.
    public var bufferedFrameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stagedFrameCountLocked
    }

    /// Updates the target batch size in stereo PCM frames (e.g. `1920` <-> `960`).
    ///
    /// If lowered while enough frames are already staged, any ready batches are flushed cleanly
    /// on the next `append(chunk:)` (or immediately via `flush()`), preventing orphaned or
    /// oversized packets.
    public func setFramesPerBatch(_ frames: Int) {
        let safeFrames = Self.clampFramesPerBatch(frames)
        lock.lock()
        framesPerBatch = safeFrames
        lock.unlock()
    }

    /// Appends an incoming `AudioChunkPacket` and returns zero or more completed batched
    /// `AudioChunkPacket`s with exact `serverPlayTimeNs` timestamps of each batch's first frame.
    ///
    /// If a timestamp discontinuity `> 50 ms` is detected (e.g. live `LatencyMode` switch),
    /// any currently staged frames from the previous timeline are flushed immediately as a clean
    /// packet and the batcher re-anchors to the incoming chunk's `serverPlayTimeNs`.
    public func append(chunk: AudioChunkPacket) -> [AudioChunkPacket] {
        let (expectedBytes, overflow) = Int(chunk.frameCount).multipliedReportingOverflow(
            by: AudioConstants.bytesPerFrame
        )
        guard chunk.frameCount > 0,
              !overflow,
              chunk.pcmData.count == expectedBytes else {
            return []
        }

        lock.lock()
        defer { lock.unlock() }

        var emitted: [AudioChunkPacket] = []

        // 1. If `setFramesPerBatch` lowered the batch size while frames were already staged,
        //    emit any ready batches from the prior timeline immediately.
        flushReadyBatchesLocked(into: &emitted)

        // 2. Establish or verify timeline continuity against the incoming chunk.
        if stagedFrameCountLocked == 0 {
            // No frames are currently staged; anchor directly to this chunk's exact timestamp
            // so long-running hardware crystal drift never accumulates to a discontinuity jump.
            anchorPlayTimeNs = chunk.serverPlayTimeNs
            totalInputFramesSinceAnchor = 0
            totalOutputFramesSinceAnchor = 0
        } else if let anchor = anchorPlayTimeNs {
            let expectedNs = addingNsSaturating(anchor, framesToNs(totalInputFramesSinceAnchor))
            let driftNs = MonotonicClock.signedDiff(chunk.serverPlayTimeNs, expectedNs)
            if driftNs.magnitude > Self.maxTimelineJumpNs {
                // Flush any remaining partial frames from the old timeline so nothing mixes across
                // a latency jump, then re-anchor cleanly while preserving monotonic `seq`.
                if let tail = flushRemainderLocked() {
                    emitted.append(tail)
                }
                anchorPlayTimeNs = chunk.serverPlayTimeNs
                totalInputFramesSinceAnchor = 0
                totalOutputFramesSinceAnchor = 0
            }
        } else {
            anchorPlayTimeNs = chunk.serverPlayTimeNs
            totalInputFramesSinceAnchor = 0
            totalOutputFramesSinceAnchor = 0
        }

        // 3. Stage incoming PCM bytes and emit all newly completed batches.
        chunk.pcmData.withUnsafeBytes { rawBuf in
            stagingBytes.append(contentsOf: rawBuf)
        }
        totalInputFramesSinceAnchor &+= UInt64(chunk.frameCount)

        flushReadyBatchesLocked(into: &emitted)
        compactStagingLocked()

        return emitted
    }

    /// Flushes any currently staged frames as a single `AudioChunkPacket` (if non-empty)
    /// and clears the staging buffer while preserving sequence continuity.
    public func flush() -> AudioChunkPacket? {
        lock.lock()
        defer { lock.unlock() }
        let packet = flushRemainderLocked()
        anchorPlayTimeNs = nil
        totalInputFramesSinceAnchor = 0
        totalOutputFramesSinceAnchor = 0
        return packet
    }

    /// Resets all staged PCM data, timeline anchors, and sequence numbering.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        stagingBytes.removeAll(keepingCapacity: true)
        readOffset = 0
        anchorPlayTimeNs = nil
        totalInputFramesSinceAnchor = 0
        totalOutputFramesSinceAnchor = 0
        nextBatchSeq = 0
    }

    // MARK: - Internal Helpers

    private var stagedFrameCountLocked: Int {
        (stagingBytes.count - readOffset) / AudioConstants.bytesPerFrame
    }

    private func flushReadyBatchesLocked(into emitted: inout [AudioChunkPacket]) {
        while stagedFrameCountLocked >= framesPerBatch {
            if let packet = emitFramesLocked(count: framesPerBatch) {
                emitted.append(packet)
            } else {
                break
            }
        }
    }

    private func flushRemainderLocked() -> AudioChunkPacket? {
        let remainingFrames = stagedFrameCountLocked
        guard remainingFrames > 0 else {
            stagingBytes.removeAll(keepingCapacity: true)
            readOffset = 0
            return nil
        }
        let packet = emitFramesLocked(count: remainingFrames)
        stagingBytes.removeAll(keepingCapacity: true)
        readOffset = 0
        return packet
    }

    private func emitFramesLocked(count frameCount: Int) -> AudioChunkPacket? {
        guard frameCount > 0, let anchor = anchorPlayTimeNs else { return nil }
        let byteCount = frameCount * AudioConstants.bytesPerFrame
        guard readOffset + byteCount <= stagingBytes.count else { return nil }

        let playTimeNs = addingNsSaturating(anchor, framesToNs(totalOutputFramesSinceAnchor))
        let pcmData = Data(stagingBytes[readOffset..<(readOffset + byteCount)])

        readOffset += byteCount
        totalOutputFramesSinceAnchor &+= UInt64(frameCount)

        let seq = nextBatchSeq
        nextBatchSeq &+= 1

        return try? AudioChunkPacket(
            seq: seq,
            serverPlayTimeNs: playTimeNs,
            frameCount: UInt32(frameCount),
            pcmData: pcmData
        )
    }

    private func compactStagingLocked() {
        if readOffset == stagingBytes.count {
            stagingBytes.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= 16_384 && readOffset * 2 >= stagingBytes.count {
            stagingBytes.removeFirst(readOffset)
            readOffset = 0
        }
    }

    @inline(__always)
    private func addingNsSaturating(_ base: UInt64, _ delta: UInt64) -> UInt64 {
        let (sum, overflow) = base.addingReportingOverflow(delta)
        return overflow ? UInt64.max : sum
    }

    @inline(__always)
    private func framesToNs(_ frames: UInt64) -> UInt64 {
        MonotonicClock.scale(
            frames,
            numer: 1_000_000_000,
            denom: UInt32(AudioConstants.sampleRate)
        )
    }
}
