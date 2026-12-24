import Foundation

// MARK: - WireProtocolError

/// Errors thrown while encoding, framing, or decoding MeshAudio wire packets.
public enum WireProtocolError: Error, Equatable, Sendable {
    case unknownPacketType(UInt8)
    case frameTooLarge(UInt32)
    case invalidAudioChunkHeader
    case invalidAudioChunkLength(expected: Int, actual: Int)
    case invalidPayload(String)
}

// MARK: - WirePacketType

/// Discriminator byte placed at offset 0 of every TCP wire frame.
public enum WirePacketType: UInt8, Codable, Sendable, Equatable {
    case audioChunk = 0x01
    case hello = 0x02
    case configUpdate = 0x03
    case clientStatus = 0x04
    case heartbeat = 0x05
    case encodedAudioChunk = 0x06
}

// MARK: - WireFrame

/// Raw framed TCP message: `[type: UInt8 (1B)][length: UInt32 BE (4B)][payload: length B]`.
public struct WireFrame: Equatable, Sendable {
    /// Fixed header size in bytes (1 byte type + 4 bytes big-endian length).
    public static let headerSize: Int = 5
    /// Default upper bound on payload size (1 MiB) to guard against OOM on corrupted streams.
    public static let maxFramePayloadSize: UInt32 = 1_048_576

    public let type: WirePacketType
    public let payload: Data

    public init(type: WirePacketType, payload: Data) {
        self.type = type
        self.payload = payload
    }

    /// Serializes this frame with its 5-byte header.
    public func encode(maxPayloadSize: UInt32 = WireFrame.maxFramePayloadSize) throws -> Data {
        let count = payload.count
        guard count <= Int(maxPayloadSize) else {
            throw WireProtocolError.frameTooLarge(UInt32(clamping: count))
        }
        var output = Data()
        output.reserveCapacity(WireFrame.headerSize + count)
        output.append(type.rawValue)
        output.appendBigEndian(UInt32(count))
        output.append(payload)
        return output
    }
}

// MARK: - AudioChunkPacket

/// Binary PCM audio packet transmitted inside a `.audioChunk` TCP frame.
///
/// Layout (big-endian header):
/// - `[0..<8]`: `seq: UInt64`
/// - `[8..<16]`: `serverPlayTimeNs: UInt64`
/// - `[16..<20]`: `frameCount: UInt32`
/// - `[20...]`: interleaved stereo Int16 PCM data (`frameCount * 4` bytes)
public struct AudioChunkPacket: Equatable, Sendable {
    public static let headerSize: Int = 20

    public let seq: UInt64
    public let serverPlayTimeNs: UInt64
    public let frameCount: UInt32
    public let pcmData: Data

    /// Creates a validated audio chunk packet.
    public init(
        seq: UInt64,
        serverPlayTimeNs: UInt64,
        frameCount: UInt32,
        pcmData: Data
    ) throws {
        let (expectedBytes, overflow) = Int(frameCount).multipliedReportingOverflow(
            by: AudioConstants.bytesPerFrame
        )
        guard !overflow, pcmData.count == expectedBytes else {
            throw WireProtocolError.invalidAudioChunkLength(
                expected: overflow ? Int.max : expectedBytes,
                actual: pcmData.count
            )
        }
        self.seq = seq
        self.serverPlayTimeNs = serverPlayTimeNs
        self.frameCount = frameCount
        self.pcmData = pcmData
    }

    /// Creates a validated audio chunk packet, deriving `frameCount` from `pcmData.count`.
    public init(
        seq: UInt64,
        serverPlayTimeNs: UInt64,
        pcmData: Data
    ) throws {
        guard pcmData.count % AudioConstants.bytesPerFrame == 0 else {
            let aligned = (pcmData.count / AudioConstants.bytesPerFrame) * AudioConstants.bytesPerFrame
            throw WireProtocolError.invalidAudioChunkLength(expected: aligned, actual: pcmData.count)
        }
        let frames = pcmData.count / AudioConstants.bytesPerFrame
        guard frames <= Int(UInt32.max) else {
            throw WireProtocolError.frameTooLarge(UInt32.max)
        }
        try self.init(
            seq: seq,
            serverPlayTimeNs: serverPlayTimeNs,
            frameCount: UInt32(frames),
            pcmData: pcmData
        )
    }

    /// Encodes the packet header and PCM payload into raw bytes (without the outer TCP frame header).
    public func encode() -> Data {
        var data = Data()
        data.reserveCapacity(AudioChunkPacket.headerSize + pcmData.count)
        data.appendBigEndian(seq)
        data.appendBigEndian(serverPlayTimeNs)
        data.appendBigEndian(frameCount)
        data.append(pcmData)
        return data
    }

    /// Decodes and validates an `AudioChunkPacket` from a `.audioChunk` frame payload.
    public static func decode(_ data: Data) throws -> AudioChunkPacket {
        guard data.count >= AudioChunkPacket.headerSize else {
            throw WireProtocolError.invalidAudioChunkHeader
        }
        let seq = data.readBigEndianUInt64(at: 0)
        let serverPlayTimeNs = data.readBigEndianUInt64(at: 8)
        let frameCount = data.readBigEndianUInt32(at: 16)

        let pcmByteCount = data.count - AudioChunkPacket.headerSize
        let (expectedBytes, overflow) = Int(frameCount).multipliedReportingOverflow(
            by: AudioConstants.bytesPerFrame
        )
        guard !overflow, pcmByteCount == expectedBytes else {
            throw WireProtocolError.invalidAudioChunkLength(
                expected: overflow ? Int.max : expectedBytes,
                actual: pcmByteCount
            )
        }

        let payloadStart = data.startIndex + AudioChunkPacket.headerSize
        let pcmData = Data(data[payloadStart..<data.endIndex])

        return try AudioChunkPacket(
            seq: seq,
            serverPlayTimeNs: serverPlayTimeNs,
            frameCount: frameCount,
            pcmData: pcmData
        )
    }
}

// MARK: - EncodedAudioChunkPacket

/// Binary compressed/batched audio packet transmitted inside an `.encodedAudioChunk` TCP frame.
///
/// Layout (big-endian):
/// - `[0..<8]`: `seq: UInt64`
/// - `[8..<16]`: `serverPlayTimeNs: UInt64` (exact server play time of frame 0 of this batch)
/// - `[16]`: `codecWireID: UInt8` (`0` = `.pcm16`, `1` = `.aac256`)
/// - `[17]`: `reserved: UInt8` (`0`)
/// - `[18..<20]`: `packetCount: UInt16` (`1...64`)
/// - `[20..<24]`: `sampleRate: UInt32` (e.g. `48_000`)
/// - `[24..<28]`: `frameCount: UInt32` (total PCM frames represented by this batch)
/// - `[28 ..< 28 + packetCount * 2]`: `packetSizes: [UInt16]` (big-endian byte length of each packet)
/// - `[28 + packetCount * 2 ...]`: concatenated `payloadData` (`sum(packetSizes)` bytes)
public struct EncodedAudioChunkPacket: Equatable, Sendable {
    public static let fixedHeaderSize: Int = 28
    public static let maxPacketCount: Int = 64

    public let seq: UInt64
    public let serverPlayTimeNs: UInt64
    public let codec: AudioCodecMode
    public let sampleRate: UInt32
    public let frameCount: UInt32
    public let packetSizes: [UInt16]
    public let payloadData: Data

    /// Creates a validated encoded audio chunk batch packet.
    public init(
        seq: UInt64,
        serverPlayTimeNs: UInt64,
        codec: AudioCodecMode,
        sampleRate: UInt32 = UInt32(AudioConstants.sampleRate),
        frameCount: UInt32,
        packetSizes: [UInt16],
        payloadData: Data
    ) throws {
        guard !packetSizes.isEmpty, packetSizes.count <= Self.maxPacketCount else {
            throw WireProtocolError.invalidPayload(
                "EncodedAudioChunkPacket packetCount must be in 1...\(Self.maxPacketCount), got \(packetSizes.count)"
            )
        }
        guard sampleRate > 0 else {
            throw WireProtocolError.invalidPayload("EncodedAudioChunkPacket sampleRate must be > 0")
        }
        guard frameCount > 0 else {
            throw WireProtocolError.invalidPayload("EncodedAudioChunkPacket frameCount must be > 0")
        }

        var expectedPayloadBytes: Int = 0
        for size in packetSizes {
            guard size > 0 else {
                throw WireProtocolError.invalidPayload(
                    "EncodedAudioChunkPacket packetSize must be > 0"
                )
            }
            let (nextSum, overflow) = expectedPayloadBytes.addingReportingOverflow(Int(size))
            guard !overflow else {
                throw WireProtocolError.invalidAudioChunkLength(
                    expected: Int.max,
                    actual: payloadData.count
                )
            }
            expectedPayloadBytes = nextSum
        }

        guard payloadData.count == expectedPayloadBytes else {
            throw WireProtocolError.invalidAudioChunkLength(
                expected: expectedPayloadBytes,
                actual: payloadData.count
            )
        }

        self.seq = seq
        self.serverPlayTimeNs = serverPlayTimeNs
        self.codec = codec
        self.sampleRate = sampleRate
        self.frameCount = frameCount
        self.packetSizes = packetSizes
        self.payloadData = payloadData
    }

    /// Encodes header, packet size table, and payload bytes (without outer 5-byte TCP frame header).
    public func encode() -> Data {
        let sizeTableBytes = packetSizes.count * 2
        var data = Data()
        data.reserveCapacity(Self.fixedHeaderSize + sizeTableBytes + payloadData.count)
        data.appendBigEndian(seq)
        data.appendBigEndian(serverPlayTimeNs)
        data.append(codec.wireID)
        data.append(0) // reserved
        data.appendBigEndian(UInt16(packetSizes.count))
        data.appendBigEndian(sampleRate)
        data.appendBigEndian(frameCount)
        for size in packetSizes {
            data.appendBigEndian(size)
        }
        data.append(payloadData)
        return data
    }

    /// Decodes and validates an `EncodedAudioChunkPacket` from an `.encodedAudioChunk` frame payload.
    public static func decode(_ data: Data) throws -> EncodedAudioChunkPacket {
        guard data.count >= Self.fixedHeaderSize else {
            throw WireProtocolError.invalidAudioChunkHeader
        }

        let seq = data.readBigEndianUInt64(at: 0)
        let serverPlayTimeNs = data.readBigEndianUInt64(at: 8)
        let codecWireID = data[data.startIndex + 16]
        // byte 17 is reserved
        let packetCount = Int(data.readBigEndianUInt16(at: 18))
        let sampleRate = data.readBigEndianUInt32(at: 20)
        let frameCount = data.readBigEndianUInt32(at: 24)

        guard let codec = AudioCodecMode(wireID: codecWireID) else {
            throw WireProtocolError.invalidPayload(
                "Unknown EncodedAudioChunkPacket codec wireID: \(codecWireID)"
            )
        }
        guard packetCount >= 1, packetCount <= Self.maxPacketCount else {
            throw WireProtocolError.invalidPayload(
                "EncodedAudioChunkPacket packetCount must be in 1...\(Self.maxPacketCount), got \(packetCount)"
            )
        }
        guard sampleRate > 0 else {
            throw WireProtocolError.invalidPayload("EncodedAudioChunkPacket sampleRate must be > 0")
        }
        guard frameCount > 0 else {
            throw WireProtocolError.invalidPayload("EncodedAudioChunkPacket frameCount must be > 0")
        }

        let sizeTableBytes = packetCount * 2
        let payloadOffset = Self.fixedHeaderSize + sizeTableBytes
        guard data.count >= payloadOffset else {
            throw WireProtocolError.invalidAudioChunkHeader
        }

        var packetSizes: [UInt16] = []
        packetSizes.reserveCapacity(packetCount)
        var expectedPayloadBytes: Int = 0

        for i in 0..<packetCount {
            let packetSize = data.readBigEndianUInt16(at: Self.fixedHeaderSize + i * 2)
            guard packetSize > 0 else {
                throw WireProtocolError.invalidPayload(
                    "EncodedAudioChunkPacket packetSize must be > 0"
                )
            }
            let (nextSum, overflow) = expectedPayloadBytes.addingReportingOverflow(Int(packetSize))
            guard !overflow else {
                throw WireProtocolError.invalidAudioChunkLength(
                    expected: Int.max,
                    actual: data.count - payloadOffset
                )
            }
            expectedPayloadBytes = nextSum
            packetSizes.append(packetSize)
        }

        let actualPayloadBytes = data.count - payloadOffset
        guard actualPayloadBytes == expectedPayloadBytes else {
            throw WireProtocolError.invalidAudioChunkLength(
                expected: expectedPayloadBytes,
                actual: actualPayloadBytes
            )
        }

        let payloadStart = data.startIndex + payloadOffset
        let payloadData = Data(data[payloadStart..<data.endIndex])

        return try EncodedAudioChunkPacket(
            seq: seq,
            serverPlayTimeNs: serverPlayTimeNs,
            codec: codec,
            sampleRate: sampleRate,
            frameCount: frameCount,
            packetSizes: packetSizes,
            payloadData: payloadData
        )
    }
}

// MARK: - TCPFrameParser

/// Incremental stateful parser that reconstructs complete `WireFrame` values from arbitrary
/// fragmented or coalesced TCP byte streams.
public struct TCPFrameParser: Sendable {
    public let maxFramePayloadSize: UInt32

    private var buffer = Data()
    private var readOffset: Int = 0

    public init(maxFramePayloadSize: UInt32 = WireFrame.maxFramePayloadSize) {
        self.maxFramePayloadSize = maxFramePayloadSize
    }

    /// Number of unparsed bytes currently buffered waiting for completion.
    public var bufferedByteCount: Int {
        buffer.count - readOffset
    }

    /// Clears all buffered bytes.
    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
        readOffset = 0
    }

    /// Appends newly received TCP bytes and extracts all complete frames available.
    ///
    /// Throws `WireProtocolError.unknownPacketType` or `WireProtocolError.frameTooLarge`
    /// if a malformed frame header is encountered (and resets the internal buffer).
    public mutating func append(_ data: Data) throws -> [WireFrame] {
        if !data.isEmpty {
            buffer.append(data)
        }

        var frames: [WireFrame] = []

        while (buffer.count - readOffset) >= WireFrame.headerSize {
            let rawType = buffer[buffer.startIndex + readOffset]
            guard let packetType = WirePacketType(rawValue: rawType) else {
                reset()
                throw WireProtocolError.unknownPacketType(rawType)
            }

            let length = buffer.readBigEndianUInt32(at: readOffset + 1)
            guard length <= maxFramePayloadSize else {
                reset()
                throw WireProtocolError.frameTooLarge(length)
            }

            let (totalFrameSize, overflow) = WireFrame.headerSize.addingReportingOverflow(Int(length))
            guard !overflow else {
                reset()
                throw WireProtocolError.frameTooLarge(length)
            }
            guard (buffer.count - readOffset) >= totalFrameSize else {
                break
            }

            let payloadStart = buffer.startIndex + readOffset + WireFrame.headerSize
            let payloadEnd = payloadStart + Int(length)
            let payload = Data(buffer[payloadStart..<payloadEnd])

            frames.append(WireFrame(type: packetType, payload: payload))
            readOffset += totalFrameSize
        }

        compactBufferIfNeeded()
        return frames
    }

    private mutating func compactBufferIfNeeded() {
        if readOffset == buffer.count {
            let keepCapacity = buffer.count <= 65_536
            buffer.removeAll(keepingCapacity: keepCapacity)
            readOffset = 0
        } else if readOffset >= 4096 && readOffset * 2 >= buffer.count {
            let remainingStart = buffer.startIndex + readOffset
            buffer = Data(buffer[remainingStart..<buffer.endIndex])
            readOffset = 0
        }
    }
}

// MARK: - WireMessage & WireCodec

/// High-level typed representation of a decoded TCP wire frame.
public enum WireMessage: Equatable, Sendable {
    case audioChunk(AudioChunkPacket)
    case encodedAudioChunk(EncodedAudioChunkPacket)
    case hello(HelloMessage)
    case configUpdate(ConfigUpdateMessage)
    case clientStatus(ClientTelemetry)
    case heartbeat
}

/// Stateless helpers for encoding and decoding framed TCP messages.
public enum WireCodec {
    public static func encodeFrame(
        type: WirePacketType,
        payload: Data,
        maxPayloadSize: UInt32 = WireFrame.maxFramePayloadSize
    ) throws -> Data {
        try WireFrame(type: type, payload: payload).encode(maxPayloadSize: maxPayloadSize)
    }

    public static func encodeAudioChunk(_ packet: AudioChunkPacket) throws -> Data {
        try encodeFrame(type: .audioChunk, payload: packet.encode())
    }

    public static func decodeAudioChunk(_ payload: Data) throws -> AudioChunkPacket {
        try AudioChunkPacket.decode(payload)
    }

    public static func encodeEncodedAudioChunk(_ packet: EncodedAudioChunkPacket) throws -> Data {
        try encodeFrame(type: .encodedAudioChunk, payload: packet.encode())
    }

    public static func decodeEncodedAudioChunk(_ payload: Data) throws -> EncodedAudioChunkPacket {
        try EncodedAudioChunkPacket.decode(payload)
    }

    public static func encodeHello(_ message: HelloMessage) throws -> Data {
        let payload = try encodeJSON(message)
        return try encodeFrame(type: .hello, payload: payload)
    }

    public static func decodeHello(_ payload: Data) throws -> HelloMessage {
        try decodeJSON(HelloMessage.self, from: payload)
    }

    public static func encodeConfigUpdate(_ message: ConfigUpdateMessage) throws -> Data {
        let payload = try encodeJSON(message)
        return try encodeFrame(type: .configUpdate, payload: payload)
    }

    public static func decodeConfigUpdate(_ payload: Data) throws -> ConfigUpdateMessage {
        try decodeJSON(ConfigUpdateMessage.self, from: payload)
    }

    public static func encodeClientStatus(_ telemetry: ClientTelemetry) throws -> Data {
        let payload = try encodeJSON(telemetry)
        return try encodeFrame(type: .clientStatus, payload: payload)
    }

    public static func decodeClientStatus(_ payload: Data) throws -> ClientTelemetry {
        try decodeJSON(ClientTelemetry.self, from: payload)
    }

    public static func encodeHeartbeat() -> Data {
        // 5-byte frame with empty payload cannot fail.
        var data = Data()
        data.reserveCapacity(WireFrame.headerSize)
        data.append(WirePacketType.heartbeat.rawValue)
        data.appendBigEndian(UInt32(0))
        return data
    }

    public static func decodeHeartbeat(_ payload: Data) throws {
        guard payload.isEmpty else {
            throw WireProtocolError.invalidPayload(
                "Heartbeat payload must be empty, got \(payload.count) bytes"
            )
        }
    }

    /// Decodes any `WireFrame` into its strongly typed `WireMessage`.
    public static func decodeFrame(_ frame: WireFrame) throws -> WireMessage {
        switch frame.type {
        case .audioChunk:
            return .audioChunk(try decodeAudioChunk(frame.payload))
        case .encodedAudioChunk:
            return .encodedAudioChunk(try decodeEncodedAudioChunk(frame.payload))
        case .hello:
            return .hello(try decodeHello(frame.payload))
        case .configUpdate:
            return .configUpdate(try decodeConfigUpdate(frame.payload))
        case .clientStatus:
            return .clientStatus(try decodeClientStatus(frame.payload))
        case .heartbeat:
            try decodeHeartbeat(frame.payload)
            return .heartbeat
        }
    }

    private static func encodeJSON<T: Encodable>(_ value: T) throws -> Data {
        do {
            return try JSONEncoder().encode(value)
        } catch {
            throw WireProtocolError.invalidPayload(error.localizedDescription)
        }
    }

    private static func decodeJSON<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw WireProtocolError.invalidPayload(error.localizedDescription)
        }
    }
}

// MARK: - UDPClockPacket

/// Fixed 32-byte big-endian SNTP-style clock synchronization packet exchanged over UDP.
///
/// Layout:
/// - `[0..<4]`: `magic: UInt32` (`0x4D534843` = `"MSHC"`)
/// - `[4..<8]`: `seq: UInt32`
/// - `[8..<16]`: `t1ClientSendNs: UInt64`
/// - `[16..<24]`: `t2ServerRecvNs: UInt64`
/// - `[24..<32]`: `t3ServerSendNs: UInt64`
public struct UDPClockPacket: Equatable, Sendable {
    /// ASCII `"MSHC"` in big-endian (`0x4D534843`).
    public static let magicValue: UInt32 = 0x4D534843
    /// Exact serialized packet size in bytes.
    public static let packetSize: Int = 32

    public let magic: UInt32
    public let seq: UInt32
    public let t1ClientSendNs: UInt64
    public let t2ServerRecvNs: UInt64
    public let t3ServerSendNs: UInt64

    public init(
        magic: UInt32 = UDPClockPacket.magicValue,
        seq: UInt32,
        t1ClientSendNs: UInt64,
        t2ServerRecvNs: UInt64 = 0,
        t3ServerSendNs: UInt64 = 0
    ) {
        self.magic = magic
        self.seq = seq
        self.t1ClientSendNs = t1ClientSendNs
        self.t2ServerRecvNs = t2ServerRecvNs
        self.t3ServerSendNs = t3ServerSendNs
    }

    /// Encodes the packet into exactly 32 big-endian bytes.
    public func encode() -> Data {
        var data = Data()
        data.reserveCapacity(UDPClockPacket.packetSize)
        data.appendBigEndian(magic)
        data.appendBigEndian(seq)
        data.appendBigEndian(t1ClientSendNs)
        data.appendBigEndian(t2ServerRecvNs)
        data.appendBigEndian(t3ServerSendNs)
        return data
    }

    /// Decodes a 32-byte UDP clock packet, returning `nil` on invalid length or magic.
    public static func decode(_ data: Data) -> UDPClockPacket? {
        guard data.count == UDPClockPacket.packetSize else {
            return nil
        }
        let magic = data.readBigEndianUInt32(at: 0)
        guard magic == UDPClockPacket.magicValue else {
            return nil
        }
        let seq = data.readBigEndianUInt32(at: 4)
        let t1 = data.readBigEndianUInt64(at: 8)
        let t2 = data.readBigEndianUInt64(at: 16)
        let t3 = data.readBigEndianUInt64(at: 24)
        return UDPClockPacket(
            magic: magic,
            seq: seq,
            t1ClientSendNs: t1,
            t2ServerRecvNs: t2,
            t3ServerSendNs: t3
        )
    }
}

// MARK: - Big-Endian Data Helpers

private extension Data {
    mutating func appendBigEndian(_ value: UInt16) {
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    mutating func appendBigEndian(_ value: UInt32) {
        append(UInt8((value >> 24) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    mutating func appendBigEndian(_ value: UInt64) {
        append(UInt8((value >> 56) & 0xFF))
        append(UInt8((value >> 48) & 0xFF))
        append(UInt8((value >> 40) & 0xFF))
        append(UInt8((value >> 32) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    func readBigEndianUInt16(at offset: Int) -> UInt16 {
        let base = startIndex + offset
        let b0 = UInt16(self[base]) << 8
        let b1 = UInt16(self[base + 1])
        return b0 | b1
    }

    func readBigEndianUInt32(at offset: Int) -> UInt32 {
        let base = startIndex + offset
        let b0 = UInt32(self[base]) << 24
        let b1 = UInt32(self[base + 1]) << 16
        let b2 = UInt32(self[base + 2]) << 8
        let b3 = UInt32(self[base + 3])
        return b0 | b1 | b2 | b3
    }

    func readBigEndianUInt64(at offset: Int) -> UInt64 {
        let base = startIndex + offset
        var result: UInt64 = 0
        for i in 0..<8 {
            result = (result << 8) | UInt64(self[base + i])
        }
        return result
    }
}
