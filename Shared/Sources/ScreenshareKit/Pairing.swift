#if canImport(CryptoKit)
import CryptoKit
import Foundation

// Pairing: the phone shows a 6-digit code, the user types it on the Mac, and both sides turn it
// into the same TLS pre-shared key. The code itself never crosses the network. See Framing.swift
// for the whole handshake.

/// The 6-digit code the phone shows while it's open to pairing.
public enum PairingCode {
    public static let length = 6

    public static func random<G: RandomNumberGenerator>(using rng: inout G) -> String {
        let n = String(UInt32.random(in: 0..<1_000_000, using: &rng))
        return String(repeating: "0", count: length - n.count) + n
    }

    /// The digits the user meant, or nil. Spaces and dashes are ignored ("123 456", "123-456").
    public static func normalize(_ input: String) -> String? {
        let kept = input.filter { !$0.isWhitespace && $0 != "-" }
        guard kept.count == length, kept.allSatisfy({ ("0"..."9").contains($0) }) else { return nil }
        return kept
    }

    /// "123456" → "123 456", easier to read across a room.
    public static func display(_ code: String) -> String {
        guard code.count == length else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }
}

/// Key derivation and proofs. Only standard constructions: HKDF-SHA256 and HMAC-SHA256 from CryptoKit,
/// and the TLS exporter (RFC 5705) from the connection.
public enum PairingCrypto {
    public static let saltLength = 16
    public static let keyLength = 32
    /// TLS PSK identity of the one-time pairing key. Paired Macs use their Mac ID instead.
    public static let pairingIdentity = "pair"
    /// Label for the TLS exporter whose value the auth proof covers, so a proof only works on its own connection.
    public static let exporterLabel = "EXPORTER-screenshare-auth"
    private static let pairingInfo = Data("screenshare pairing key 1|".utf8)
    private static let proofInfo = Data("screenshare auth 1|".utf8)

    /// The one-time TLS PSK for a pairing: HKDF-SHA256(code, salt, info = label + phone ID).
    /// The salt is random per code and the phone advertises it; the code only ever exists on the two screens.
    public static func pairingKey(code: String, salt: Data, phoneID: String) -> Data {
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(code.utf8)),
                                         salt: salt, info: pairingInfo + Data(phoneID.utf8),
                                         outputByteCount: keyLength)
        return key.withUnsafeBytes { Data($0) }
    }

    public static func randomBytes<G: RandomNumberGenerator>(_ count: Int, using rng: inout G) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
    }

    public static func randomBytes(_ count: Int) -> Data {
        var rng = SystemRandomNumberGenerator()
        return randomBytes(count, using: &rng)
    }

    /// A long-term key for a newly paired Mac (256 random bits).
    public static func newKey() -> Data { randomBytes(keyLength) }

    /// A stable random ID for this device (not secret): 16 bytes as hex.
    public static func newID() -> String { Hex.encode(randomBytes(16)) }

    /// Proves the sender holds `key` on this exact connection (`exporter` is the connection's TLS exporter value).
    public static func proof(key: Data, exporter: Data, macID: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: proofInfo + exporter + Data(macID.utf8), using: SymmetricKey(data: key)))
    }

    public static func verify(_ proof: Data, key: Data, exporter: Data, macID: String) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: proofInfo + exporter + Data(macID.utf8),
                                               using: SymmetricKey(data: key))
    }
}

public enum Hex {
    public static func encode(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    public static func decode(_ string: String) -> Data? {
        guard string.count % 2 == 0 else { return nil }
        var out = Data(capacity: string.count / 2)
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            guard let byte = UInt8(string[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }
}

/// Limits wrong pairing codes: a few tries per code, then a lockout that doubles each time
/// (30 s, 1 min, 2 min, … up to an hour). Only a successful pairing resets it.
public struct PairingRateLimiter: Equatable, Sendable {
    public let attemptsPerCode: Int
    public let initialLockout: TimeInterval
    public let maximumLockout: TimeInterval
    public private(set) var failures = 0
    public private(set) var lockouts = 0
    public private(set) var lockedUntil: Date?

    public init(attemptsPerCode: Int = 3, initialLockout: TimeInterval = 30, maximumLockout: TimeInterval = 3600) {
        self.attemptsPerCode = attemptsPerCode
        self.initialLockout = initialLockout
        self.maximumLockout = maximumLockout
    }

    public func isLockedOut(now: Date = Date()) -> Bool { lockedUntil.map { now < $0 } ?? false }

    /// Seconds left in the lockout (0 when there is none).
    public func remaining(now: Date = Date()) -> TimeInterval {
        max(0, lockedUntil.map { $0.timeIntervalSince(now) } ?? 0)
    }

    /// Records a wrong code. Returns true when the code's tries are used up: a lockout starts and
    /// the code must be thrown away. Attempts during a lockout only extend nothing and return true.
    @discardableResult
    public mutating func recordFailure(now: Date = Date()) -> Bool {
        if isLockedOut(now: now) { return true }
        failures += 1
        guard failures >= attemptsPerCode else { return false }
        failures = 0
        lockedUntil = now.addingTimeInterval(min(maximumLockout, initialLockout * pow(2, Double(min(lockouts, 30)))))
        lockouts += 1
        return true
    }

    public mutating func reset() {
        failures = 0
        lockouts = 0
        lockedUntil = nil
    }
}

/// The phone's side of pairing: whether it's open to a new Mac, with which code, and the lockout
/// after wrong codes. A code lasts `lifetime`, or until it's used or guessed wrong too often.
public struct PairingWindow: Equatable, Sendable {
    public struct Offer: Equatable, Sendable {
        public let code: String
        public let salt: Data
        public let expires: Date
    }

    public enum State: Equatable, Sendable {
        case closed
        case open(Offer)
        case lockedOut(until: Date)
    }

    public static let lifetime: TimeInterval = 300

    public private(set) var state: State = .closed
    public private(set) var limiter: PairingRateLimiter

    public init(limiter: PairingRateLimiter = PairingRateLimiter()) {
        self.limiter = limiter
    }

    public var offer: Offer? {
        if case .open(let offer) = state { return offer }
        return nil
    }

    /// Opens to pairing with a fresh code, or keeps the current one. During a lockout it stays
    /// locked. Returns true if the state changed.
    @discardableResult
    public mutating func open<G: RandomNumberGenerator>(now: Date = Date(), using rng: inout G) -> Bool {
        let old = state
        if let until = limiter.lockedUntil, limiter.isLockedOut(now: now) {
            state = .lockedOut(until: until)
        } else if let offer, offer.expires > now {
            return false
        } else {
            state = .open(Offer(code: PairingCode.random(using: &rng),
                                salt: PairingCrypto.randomBytes(PairingCrypto.saltLength, using: &rng),
                                expires: now.addingTimeInterval(Self.lifetime)))
        }
        return state != old
    }

    @discardableResult
    public mutating func open(now: Date = Date()) -> Bool {
        var rng = SystemRandomNumberGenerator()
        return open(now: now, using: &rng)
    }

    @discardableResult
    public mutating func close() -> Bool {
        guard state != .closed else { return false }
        if case .lockedOut = state { return false } // a lockout outlasts closing and reopening
        state = .closed
        return true
    }

    /// A Mac failed the TLS handshake with the pairing key: a wrong code. Returns true if the state
    /// changed (the code was thrown away and a lockout started).
    @discardableResult
    public mutating func wrongCode(now: Date = Date()) -> Bool {
        guard case .open = state else { return false }
        guard limiter.recordFailure(now: now), let until = limiter.lockedUntil else { return false }
        state = .lockedOut(until: until)
        return true
    }

    /// A Mac paired: the code is used up, and the wrong-code count starts over.
    public mutating func paired() {
        state = .closed
        limiter.reset()
    }

    /// Expires an old code and ends a finished lockout; if `wanted`, opens with a fresh code.
    /// Returns true if the state changed.
    @discardableResult
    public mutating func tick<G: RandomNumberGenerator>(now: Date = Date(), wanted: Bool, using rng: inout G) -> Bool {
        let old = state
        switch state {
        case .closed:
            break
        case .open(let offer):
            if offer.expires <= now { state = .closed }
        case .lockedOut(let until):
            if now >= until { state = .closed }
        }
        if wanted, state == .closed { open(now: now, using: &rng) }
        return state != old
    }

    @discardableResult
    public mutating func tick(now: Date = Date(), wanted: Bool) -> Bool {
        var rng = SystemRandomNumberGenerator()
        return tick(now: now, wanted: wanted, using: &rng)
    }

    /// When `tick` next has something to do.
    public var nextDeadline: Date? {
        switch state {
        case .closed: return nil
        case .open(let offer): return offer.expires
        case .lockedOut(let until): return until
        }
    }
}

/// What the phone puts in its Bonjour TXT record: its ID, the wire version, and the salt of the
/// current pairing code while it's open to pairing (never the code).
public struct PhoneAdvert: Equatable, Sendable {
    public var phoneID: String
    public var protocolVersion: Int
    public var pairingSalt: Data?

    public init(phoneID: String, protocolVersion: Int = ScreenshareKit.protocolVersion, pairingSalt: Data? = nil) {
        self.phoneID = phoneID
        self.protocolVersion = protocolVersion
        self.pairingSalt = pairingSalt
    }

    public var txt: [String: String] {
        var txt = ["id": phoneID, "v": String(protocolVersion)]
        if let pairingSalt { txt["ps"] = Hex.encode(pairingSalt) }
        return txt
    }

    /// Nil for a phone that doesn't advertise an ID (protocol 3 and older).
    public init?(txt: [String: String]) {
        guard let id = txt["id"], !id.isEmpty, id.count <= 64 else { return nil }
        phoneID = id
        protocolVersion = txt["v"].flatMap { Int($0) } ?? 0
        if let salt = txt["ps"] {
            guard let data = Hex.decode(salt), data.count == PairingCrypto.saltLength else { return nil }
            pairingSalt = data
        } else {
            pairingSalt = nil
        }
    }
}

/// A device this one is paired with: the phone's or Mac's ID, the name it last had, and the long-term key.
public struct PairedPeer: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var key: Data

    public init(id: String, name: String, key: Data) {
        self.id = id
        self.name = name
        self.key = key
    }
}

/// Where paired devices are kept (the Keychain in the apps; memory in tests).
public protocol PairingStore: AnyObject {
    /// This device's own stable ID, made on first use.
    func localID() -> String
    func peers() -> [PairedPeer]
    func save(_ peer: PairedPeer)
    func remove(id: String)
}

extension PairingStore {
    public func peer(id: String) -> PairedPeer? { peers().first { $0.id == id } }
}

public final class MemoryPairingStore: PairingStore {
    private var id: String?
    private var stored: [String: PairedPeer] = [:]

    public init() {}

    public func localID() -> String {
        if let id { return id }
        let new = PairingCrypto.newID()
        id = new
        return new
    }

    public func peers() -> [PairedPeer] { stored.values.sorted { $0.name < $1.name } }
    public func save(_ peer: PairedPeer) { stored[peer.id] = peer }
    public func remove(id: String) { stored[id] = nil }
}

// MARK: - Connection gates

/// The Mac's view of one connection. TLS-PSK already proved the phone holds the key; on a pairing
/// connection the Mac still needs the long-term key before anything else is allowed.
public struct SenderGate: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case handshaking, awaitingKey, authenticated
    }

    public enum Verdict: Equatable, Sendable {
        /// Handle the message.
        case accept
        /// Pairing finished: save this phone, then carry on.
        case store(PairedPeer)
        /// Not allowed: close the connection.
        case close
    }

    public let phoneID: String
    public let isPairing: Bool
    public private(set) var phase: Phase = .handshaking

    public init(phoneID: String, isPairing: Bool) {
        self.phoneID = phoneID
        self.isPairing = isPairing
    }

    public var isAuthenticated: Bool { phase == .authenticated }

    /// The TLS handshake finished.
    public mutating func tlsReady() {
        guard phase == .handshaking else { return }
        phase = isPairing ? .awaitingKey : .authenticated
    }

    public mutating func receive(_ message: ControlMessage) -> Verdict {
        switch phase {
        case .handshaking:
            return .close
        case .awaitingKey:
            guard case .paired(let id, let name, let key) = message, id == phoneID,
                  key.count == PairingCrypto.keyLength, let name = DeviceNaming.clean(name) else { return .close }
            phase = .authenticated
            return .store(PairedPeer(id: id, name: name, key: key))
        case .authenticated:
            switch message {
            case .hello, .layout, .input, .requestKeyframe: return .accept
            case .paired, .auth, .streamStarted, .streamStopped: return .close
            }
        }
    }
}

/// The phone's view of one connection. Nothing but `auth` is allowed until the Mac proves which
/// key it holds; video is shown only once it has.
public struct ReceiverGate: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case handshaking, awaitingAuth
        case authenticated(macID: String)
    }

    public enum Verdict: Equatable, Sendable {
        case accept
        /// A known Mac proved its key.
        case known(PairedPeer)
        /// A new Mac proved it has the pairing code: give it a long-term key.
        case newPairing(macID: String, macName: String)
        case close
    }

    public private(set) var phase: Phase = .handshaking

    public init() {}

    public var macID: String? {
        if case .authenticated(let id) = phase { return id }
        return nil
    }

    public mutating func tlsReady() {
        if phase == .handshaking { phase = .awaitingAuth }
    }

    /// `exporter` is this connection's TLS exporter value; `pairingKey` is set while the phone is open to pairing.
    public mutating func receive(_ message: ControlMessage, exporter: Data?, pairingKey: Data?,
                                 known: [PairedPeer]) -> Verdict {
        switch phase {
        case .handshaking:
            return .close
        case .awaitingAuth:
            guard case .auth(let auth) = message, let exporter, Hex.decode(auth.macID)?.count == 16 else { return .close }
            if auth.pairing {
                guard let pairingKey, let name = DeviceNaming.clean(auth.macName),
                      PairingCrypto.verify(auth.proof, key: pairingKey, exporter: exporter, macID: auth.macID)
                else { return .close }
                phase = .authenticated(macID: auth.macID)
                return .newPairing(macID: auth.macID, macName: name)
            }
            guard var peer = known.first(where: { $0.id == auth.macID }),
                  PairingCrypto.verify(auth.proof, key: peer.key, exporter: exporter, macID: auth.macID)
            else { return .close }
            phase = .authenticated(macID: auth.macID)
            if let name = DeviceNaming.clean(auth.macName) { peer.name = name }
            return .known(peer)
        case .authenticated:
            switch message {
            case .streamStarted, .streamStopped: return .accept
            case .hello, .layout, .input, .requestKeyframe, .auth, .paired: return .close
            }
        }
    }
}
#endif
