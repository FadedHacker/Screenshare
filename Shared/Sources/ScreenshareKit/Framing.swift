import Foundation

// Wire format (protocol 8): [u32 big-endian length of everything after it][u8 type][payload].
// Control messages are JSON; video is binary so frames aren't inflated.
//
// Transport
// ---------
// The phone (receiver) listens and advertises `_screenshare._tcp` over Bonjour. Its TXT record is
// `PhoneAdvert`: `id` (stable random phone ID, hex), `v` (protocolVersion) and, only while it's open
// to pairing, `pp=1`. The Mac (sender) connects.
//
// Every connection is TLS 1.2 with a pre-shared key, cipher suite
// TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256 only, no session tickets. The pin fails closed:
// parameters can't be built without it, and a handshake that negotiates any other suite is closed
// before it's used. There is no plaintext mode. The phone's listener holds one PSK per paired Mac
// (identity = Mac ID, key = that Mac's 256-bit long-term key) plus, only while it's open to pairing,
// the public pairing PSK (identity "pair", key = SHA-256("screenshare public pairing psk 5")). That
// one is known to everyone, so it authenticates nothing; pairing is authenticated inside the app
// protocol, below. `exporter` is the connection's 32-byte TLS exporter value (RFC 5705, label
// "EXPORTER-screenshare-auth"), the same on both ends of one TLS session and on no other.
//
// Pairing (first connect): numeric comparison, as in Bluetooth Secure Simple Pairing
//  1. The Mac connects with the public pairing PSK. Each side makes an ephemeral X25519 key pair
//     and a 32-byte random nonce.
//  2. Mac → phone: `pairStart(macID, macName, commitment)`, commitment = SHA-256("screenshare commit 5|" ‖ pubM ‖ nM).
//  3. Phone → Mac: `pairKey(phoneID, phoneName, pubP, nP)`. The Mac checks phoneID is the phone the user picked.
//  4. Mac → phone: `pairReveal(pubM, nM)`. The phone checks it against the commitment.
//  5. Both compute T = SHA-256 over length-prefixed ("screenshare pairing 5", exporter, macID, phoneID,
//     commitment, pubM, nM, pubP, nP), and show SAS = first 8 bytes of SHA-256("screenshare sas 5|" ‖ T)
//     mod 10^6 as 6 digits, on BOTH screens, with Match / Doesn't match.
//     The commitment fixes the Mac's values before it sees the phone's, and the phone sends its
//     values before it sees the Mac's, so a man in the middle can't steer either code: they agree
//     by chance with probability 10^-6, once per session, with both users watching.
//  6. When its user taps Match, each side sends `pairConfirm(tag)`, tag = HMAC-SHA256(K_c,
//     "confirm|" ‖ role ‖ T) with role "mac"/"phone" and K_c = HKDF-SHA256(X25519 secret, salt: T,
//     info: "screenshare confirm 5|" ‖ macID ‖ "|" ‖ phoneID). Doesn't match sends `pairReject`.
//  7. A side is done only when its own user tapped Match AND the peer's tag checked out. Only then
//     does it derive the long-term key = HKDF-SHA256(X25519 secret, salt: T,
//     info: "screenshare pairing key 5|" ‖ macID ‖ "|" ‖ phoneID), 32 bytes, and store it in the Keychain.
//  8. The Mac closes the pairing connection and reconnects with the long-term key (below). Nothing
//     on a pairing connection is ever trusted: no input, no streams, no `hello`.
// Any unexpected, repeated or bad message, a wrong commitment or tag, Doesn't match on either side,
// or 60 s passing ends the session (one attempt per session; send `pairReject`, close). Both sides
// count failed sessions: 3, then a lockout of 30 s, doubling up to 1 h (the phone for all Macs; the
// Mac per phone ID, plus 6 across all phone IDs, since the ID is only an unauthenticated advert).
// The phone runs one pairing session at a time. The advert's `id` must be 32 lowercase hex digits.
// Until a peer is authenticated, a packet longer than 64 KB closes the connection.
//
// Every later connect:
//  1. The Mac connects with PSK (longTermKey, macID). The key has full entropy, so TLS-PSK is fine here.
//  2. Mac → phone: `auth(macID, macName, proof)`, proof = HMAC-SHA256(key: longTermKey,
//     "screenshare auth 1|" ‖ exporter ‖ macID).
//  3. Phone → Mac: `hello`, then the session (layout, input, video ↔ streamStarted/Stopped).
//
// Switching windows from the phone (protocol 6):
//  - Mac → phone: `windowList([SharedWindow])` after `hello` and whenever the windows, or which one
//    is on which pane, change; `appIcon(appID, png)` once per app per connection (PNG, 96 px square,
//    at most 64 KB). The phone cleans names and titles and keeps at most 64 windows and 64 icons.
//  - Phone → Mac: `requestWindowList` when the switcher comes on screen; `showWindow(paneID,
//    windowID)` to put a listed window on a pane. The Mac resizes it for the pane, restarts that
//    pane's stream, and brings the window's app to the front so typing goes to it. An ID that isn't
//    in the Mac's current list, or a pane the phone doesn't have, is ignored.
//
// Opening apps from the phone (protocol 7):
//  - Phone → Mac: `requestApps`. Mac → phone: `appIcon`s for apps the phone hasn't got yet, then
//    `appCatalog([LaunchableApp])`: the apps in the Mac's Applications folders, sorted by name (at
//    most 400; the phone cleans names and drops repeats).
//  - Phone → Mac: `launchApp(paneID, appID)`. Only an appID from the catalog the Mac sent is opened.
//    The Mac opens (or reopens) the app, waits up to 10 s for one of its windows, shows it on the
//    pane and brings it to the front, then sends a fresh `windowList`.
//
// Closing from the phone (protocol 8), phone → Mac:
//  - `closeWindow(windowID)`: presses the window's close button (an ID not in the Mac's current
//    list is ignored). `quitApp(appID)`: asks the app to quit, as ⌘Q would (only an app with a
//    window in the list). Either way the app may ask to save first. A pane that was showing a
//    closed window gets another window of the same app, or the first one not on another pane.
//
// Before `auth` checks out the phone ignores video and accepts nothing else (`ReceiverGate`); before
// the TLS handshake with a long-term key the Mac accepts nothing at all (`SenderGate`): no input is
// injected and no window is streamed. Either side forgetting the other removes its key, so the next
// handshake fails.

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
/// The largest packet a peer may send before it's authenticated (and the Mac's limit for
/// everything the phone sends, which is only ever control messages). Keeps a stranger from making
/// either side buffer 32 MB per connection.
public let maxUnauthenticatedPacketSize = 64 << 10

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
    /// Longer packets throw `tooLarge` as soon as their length is read. At most `maxPacketSize`.
    public var limit: Int

    public init(limit: Int = maxPacketSize) {
        self.limit = min(limit, maxPacketSize)
    }

    public mutating func append(_ data: Data) throws -> [Packet] {
        buffer.append(data)
        var packets: [Packet] = []
        while buffer.count >= 4 {
            let start = buffer.startIndex
            let length = Int(buffer[start]) << 24 | Int(buffer[start + 1]) << 16 | Int(buffer[start + 2]) << 8 | Int(buffer[start + 3])
            guard length <= min(limit, maxPacketSize) else { throw FramingError.tooLarge(length) }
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
