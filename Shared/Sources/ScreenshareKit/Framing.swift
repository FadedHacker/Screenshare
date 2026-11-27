import Foundation

// Wire format: [u32 big-endian length of everything after it][u8 type][payload].
// Control messages are JSON; video is binary so frames aren't inflated.

private enum PacketType: UInt8 {
    case control = 1
    case videoFormat = 2
    case videoFrame = 3
}

public enum FramingError: Error, Equatable {
    case unknownType(UInt8)
    case truncated
    case tooLarge(Int)
    case badValue
}

public let maxPacketSize = 32 << 20

public enum PacketCoder {
    public static func encode(_ packet: Packet) throws -> Data {
        var body = ByteWriter()
        switch packet {
        case .control(let message):
            body.u8(PacketType.control.rawValue)
            body.bytes(try JSONEncoder().encode(message))
        case .videoFormat(let format):
            body.u8(PacketType.videoFormat.rawValue)
            body.u8(try checked(format.paneID))
            body.u8(format.codec.rawValue)
            body.u16(try checked(format.width))
            body.u16(try checked(format.height))
            body.u8(try checked(format.parameterSets.count))
            for set in format.parameterSets {
                body.u16(try checked(set.count))
                body.bytes(set)
            }
        case .videoFrame(let frame):
            body.u8(PacketType.videoFrame.rawValue)
            body.u8(try checked(frame.paneID))
            body.u8(frame.isKeyframe ? 1 : 0)
            body.u64(frame.timestampMicros)
            body.bytes(frame.data)
        }
        guard body.data.count <= maxPacketSize else { throw FramingError.tooLarge(body.data.count) }
        var out = ByteWriter()
        out.u32(UInt32(body.data.count))
        out.bytes(body.data)
        return out.data
    }

    /// Values that come from a peer (pane IDs, sizes) can be out of range; throw instead of trapping.
    private static func checked<T: FixedWidthInteger>(_ value: Int) throws -> T {
        guard let v = T(exactly: value) else { throw FramingError.badValue }
        return v
    }

    static func decodeBody(_ body: Data) throws -> Packet {
        var r = ByteReader(body)
        let raw = try r.u8()
        guard let type = PacketType(rawValue: raw) else { throw FramingError.unknownType(raw) }
        switch type {
        case .control:
            return .control(try JSONDecoder().decode(ControlMessage.self, from: r.rest()))
        case .videoFormat:
            let pane = Int(try r.u8())
            guard let codec = VideoCodec(rawValue: try r.u8()) else { throw FramingError.badValue }
            let width = Int(try r.u16())
            let height = Int(try r.u16())
            let count = Int(try r.u8())
            var sets: [Data] = []
            for _ in 0..<count {
                sets.append(try r.bytes(Int(try r.u16())))
            }
            return .videoFormat(VideoFormat(paneID: pane, codec: codec, width: width, height: height, parameterSets: sets))
        case .videoFrame:
            let pane = Int(try r.u8())
            let key = try r.u8() != 0
            let ts = try r.u64()
            return .videoFrame(VideoFrame(paneID: pane, isKeyframe: key, timestampMicros: ts, data: r.rest()))
        }
    }
}

/// Splits a byte stream back into packets. Feed it whatever the socket delivers.
public struct PacketReader {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ data: Data) throws -> [Packet] {
        buffer.append(data)
        var packets: [Packet] = []
        while buffer.count >= 4 {
            let start = buffer.startIndex
            let length = Int(buffer[start]) << 24 | Int(buffer[start + 1]) << 16 | Int(buffer[start + 2]) << 8 | Int(buffer[start + 3])
            guard length <= maxPacketSize else { throw FramingError.tooLarge(length) }
            guard buffer.count >= 4 + length else { break }
            let body = buffer.subdata(in: (start + 4)..<(start + 4 + length))
            buffer.removeSubrange(start..<(start + 4 + length))
            packets.append(try PacketCoder.decodeBody(body))
        }
        // Re-base so indices start at zero again and the buffer doesn't keep old storage.
        if buffer.startIndex != 0 { buffer = Data(buffer) }
        return packets
    }
}

struct ByteWriter {
    var data = Data()
    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    mutating func bytes(_ d: Data) { data.append(d) }
}

struct ByteReader {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        self.offset = data.startIndex
    }

    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, offset + count <= data.endIndex else { throw FramingError.truncated }
        defer { offset += count }
        return data.subdata(in: offset..<(offset + count))
    }

    mutating func u8() throws -> UInt8 { try bytes(1).first! }
    mutating func u16() throws -> UInt16 { UInt16(try uint(2)) }
    mutating func u64() throws -> UInt64 { try uint(8) }

    mutating func rest() -> Data {
        defer { offset = data.endIndex }
        return data.subdata(in: offset..<data.endIndex)
    }

    private mutating func uint(_ size: Int) throws -> UInt64 {
        try bytes(size).reduce(0) { $0 << 8 | UInt64($1) }
    }
}
