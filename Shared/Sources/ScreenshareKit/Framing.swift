import Foundation

// Wire format (protocol 4): [u32 big-endian length of everything after it][u8 type][payload].
// Control messages are JSON; video is binary so frames aren't inflated.
//
// Transport and handshake
// -----------------------
// The phone (receiver) listens and advertises `_screenshare._tcp` over Bonjour. Its TXT record is
// `PhoneAdvert`: `id` (stable random phone ID, hex), `v` (protocolVersion) and, only while it's open
// to pairing, `ps` (the 16-byte salt of the current pairing code, hex). The Mac (sender) connects.
//
// Every connection is TLS 1.2 with a pre-shared key, cipher suite
// TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256, no session tickets. There is no plaintext mode, so a
// device without a key can't get past the handshake. The phone's listener holds one PSK per paired
// Mac (identity = Mac ID, key = that Mac's 32-byte long-term key) plus, while it's open to pairing,
// the pairing PSK (identity "pair").
//
// Pairing (first connect):
//  1. The phone shows a random 6-digit code and advertises a fresh random salt. The code is never sent.
//  2. The user types the code on the Mac. Both sides compute
//     pairingKey = HKDF-SHA256(ikm: code, salt: salt, info: "screenshare pairing key 1|" + phoneID), 32 bytes.
//  3. The Mac connects with PSK (pairingKey, "pair"). A wrong code fails the TLS handshake; the phone
//     counts it (3 per code, then the code is dropped and a lockout starts: 30 s, doubling, up to 1 h).
//  4. Mac → phone: `auth(macID, macName, pairing: true, proof)`, with
//     proof = HMAC-SHA256(key: pairingKey, "screenshare auth 1|" + exporter + macID), where exporter is
//     the connection's 32-byte TLS exporter value (RFC 5705, label "EXPORTER-screenshare-auth").
//  5. Phone → Mac: `paired(phoneID, phoneName, key)` with a new random 32-byte long-term key. Both store
//     it in the Keychain. The phone closes pairing (the code is used up) and sends `hello` on the same
//     connection; later connects use the long-term key.
//
// Every later connect:
//  1. The Mac connects with PSK (longTermKey, macID).
//  2. Mac → phone: `auth(macID, macName, pairing: false, proof)` with the same proof, keyed by longTermKey.
//  3. Phone → Mac: `hello`, then the session as before (layout, input, video ↔ streamStarted/Stopped).
//
// Before `auth` checks out the phone ignores video and accepts nothing else; before the TLS handshake
// and (on a pairing connection) `paired`, the Mac accepts nothing at all — no input is injected and no
// window is streamed. Either side forgetting the other removes its key, so the next handshake fails.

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
