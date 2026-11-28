#if canImport(CryptoKit)
import CryptoKit
import Foundation

// Pairing by numeric comparison (like Bluetooth Secure Simple Pairing): an X25519 exchange with a
// commit-reveal step, then the same 6-digit code on both screens for the user to compare. No secret
// is typed, so there is nothing to brute-force. See Framing.swift for the whole handshake.

/// Formatting of the 6-digit comparison code (the "short authentication string").
public enum PairingCode {
    public static let length = 6

    /// "123456" → "123 456", easier to read across a room.
    public static func display(_ code: String) -> String {
        guard code.count == length else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }

    /// "1 2 3 4 5 6", so VoiceOver reads the digits one by one.
    public static func spoken(_ code: String) -> String {
        code.map(String.init).joined(separator: " ")
    }
}

/// Key derivation, commitments and proofs. Only standard constructions from CryptoKit (X25519,
/// SHA-256, HKDF-SHA256, HMAC-SHA256) and the TLS exporter (RFC 5705) from the connection.
public enum PairingCrypto {
    public static let keyLength = 32
    public static let nonceLength = 32
    /// TLS PSK identity of a pairing connection. Paired Macs use their Mac ID instead.
    public static let pairingIdentity = "pair"
    /// The PSK of a pairing connection. It's public (everyone can compute it), so it authenticates
    /// nothing: it only lets one TLS-PSK listener take pairing connections too. Pairing is
    /// authenticated by the users comparing codes, and nothing on that connection is trusted after it.
    public static let publicPairingKey = Data(SHA256.hash(data: Data("screenshare public pairing psk 5".utf8)))
    /// Label for the TLS exporter value that proofs and the pairing transcript are bound to.
    public static let exporterLabel = "EXPORTER-screenshare-auth"
    private static let proofInfo = Data("screenshare auth 1|".utf8)

    public static func randomBytes<G: RandomNumberGenerator>(_ count: Int, using rng: inout G) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
    }

    public static func randomBytes(_ count: Int) -> Data {
        var rng = SystemRandomNumberGenerator()
        return randomBytes(count, using: &rng)
    }

    /// A random 256-bit key.
    public static func newKey() -> Data { randomBytes(keyLength) }

    /// A stable random ID for this device (not secret): 16 bytes as hex.
    public static func newID() -> String { Hex.encode(randomBytes(16)) }

    /// True for a device ID as `newID` makes them: exactly 32 lowercase hex digits (so one ID can't
    /// be spelled several ways, e.g. in upper case or with a "+").
    public static func isValidID(_ id: String) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// Proves the sender holds `key` on this exact connection (`exporter` is the connection's TLS exporter value).
    public static func proof(key: Data, exporter: Data, macID: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: proofInfo + exporter + Data(macID.utf8), using: SymmetricKey(data: key)))
    }

    public static func verify(_ proof: Data, key: Data, exporter: Data, macID: String) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: proofInfo + exporter + Data(macID.utf8),
                                               using: SymmetricKey(data: key))
    }

    // MARK: Pairing

    /// What the Mac sends first: SHA-256 over its public key and nonce. Fixes both before the Mac
    /// sees the phone's, so a man in the middle can't pick values that make the two codes equal.
    public static func commitment(publicKey: Data, nonce: Data) -> Data {
        Data(SHA256.hash(data: Data("screenshare commit 5|".utf8) + publicKey + nonce))
    }

    /// SHA-256 over everything both sides saw, each field length-prefixed.
    public static func transcriptHash(channelBinding: Data, macID: String, phoneID: String, commitment: Data,
                                      macKey: Data, macNonce: Data, phoneKey: Data, phoneNonce: Data) -> Data {
        var h = SHA256()
        for field in [Data("screenshare pairing 5".utf8), channelBinding, Data(macID.utf8), Data(phoneID.utf8),
                      commitment, macKey, macNonce, phoneKey, phoneNonce] {
            withUnsafeBytes(of: UInt32(field.count).bigEndian) { h.update(bufferPointer: $0) }
            h.update(data: field)
        }
        return Data(h.finalize())
    }

    /// The 6-digit code both screens show, from the transcript hash.
    public static func sas(transcript: Data) -> String {
        let digest = SHA256.hash(data: Data("screenshare sas 5|".utf8) + transcript)
        let n = digest.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 1_000_000
        let s = String(n)
        return String(repeating: "0", count: PairingCode.length - s.count) + s
    }

    /// The long-term key, from the X25519 secret, bound to the transcript and both device IDs.
    static func longTermKey(_ secret: SharedSecret, transcript: Data, macID: String, phoneID: String) -> Data {
        derive(secret, transcript: transcript, label: "screenshare pairing key 5", macID: macID, phoneID: phoneID)
    }

    /// Tag a side sends when its user taps Match. It also proves that side has the same X25519 secret.
    static func confirmTag(_ secret: SharedSecret, transcript: Data, macID: String, phoneID: String,
                           role: PairingSession.Role) -> Data {
        let key = derive(secret, transcript: transcript, label: "screenshare confirm 5", macID: macID, phoneID: phoneID)
        return Data(HMAC<SHA256>.authenticationCode(for: Data("confirm|\(role.rawValue)|".utf8) + transcript,
                                                    using: SymmetricKey(data: key)))
    }

    private static func derive(_ secret: SharedSecret, transcript: Data, label: String, macID: String, phoneID: String) -> Data {
        let info = Data("\(label)|\(macID)|\(phoneID)".utf8)
        return secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript, sharedInfo: info,
                                              outputByteCount: keyLength).withUnsafeBytes { Data($0) }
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

// MARK: - The pairing state machine

/// One pairing attempt between a Mac (the initiator) and a phone (the responder):
///
///     Mac → phone   pairStart(macID, macName, commitment = H(pubMac ‖ nonceMac))
///     phone → Mac   pairKey(phoneID, phoneName, pubPhone, noncePhone)
///     Mac → phone   pairReveal(pubMac, nonceMac)        the phone checks the commitment
///     both          show SAS = 6 digits of H(transcript); the users compare
///     each side     pairConfirm(tag) when its user taps Match, or pairReject
///
/// It's done only when this side's user tapped Match *and* the peer's tag checked out; only then
/// is the long-term key derived. Any unexpected, repeated or bad message ends it for good (one
/// attempt per session), and so does Doesn't match on either side.
public struct PairingSession {
    public enum Role: String, Sendable {
        /// The Mac: commits first.
        case mac
        /// The phone.
        case phone
    }

    public enum Failure: Error, Equatable, Sendable {
        /// Out of order, repeated, malformed, or not a pairing message.
        case unexpectedMessage
        /// The phone isn't the one the Mac meant to pair with.
        case wrongPeer
        /// The Mac's reveal doesn't match its commitment.
        case badCommitment
        /// A public key that isn't usable.
        case badKey
        /// The peer's Match tag is wrong: its secret differs, so someone is in the middle.
        case badConfirmation
        /// This side's user tapped Doesn't match (or cancelled).
        case rejectedHere
        /// The other side said the codes don't match, or gave up.
        case rejectedByPeer
    }

    public enum Phase: Equatable, Sendable {
        /// Mac: sent `pairStart`, waiting for the phone's key.
        case awaitingKey
        /// Phone: waiting for `pairStart`.
        case awaitingStart
        /// Phone: sent its key, waiting for the reveal.
        case awaitingReveal
        /// Both screens show `sas`. `confirmedHere`: this side's user tapped Match.
        case comparing(sas: String, confirmedHere: Bool)
        /// Both users confirmed: store this.
        case paired(PairedPeer)
        case failed(Failure)
    }

    /// How long a pairing may take, including the users comparing codes.
    public static let timeout: TimeInterval = 60

    public let role: Role
    public private(set) var phase: Phase
    /// The other device's name, once it's known.
    public private(set) var peerName: String?

    private let privateKey: Curve25519.KeyAgreement.PrivateKey
    private let nonce: Data
    private let localName: String
    private let channelBinding: Data
    private var macID: String?
    private var phoneID: String?
    private var commitment: Data?
    private var secret: SharedSecret?
    private var transcript: Data?
    private var peerConfirmed = false

    /// The Mac's side. `phoneID` is the phone the user picked (from its advert); `channelBinding`
    /// is the pairing connection's TLS exporter value.
    public init(macID: String, macName: String, phoneID: String, channelBinding: Data,
                privateKey: Curve25519.KeyAgreement.PrivateKey = .init(), nonce: Data = PairingCrypto.randomBytes(PairingCrypto.nonceLength)) {
        role = .mac
        phase = .awaitingKey
        self.macID = macID
        self.phoneID = phoneID
        localName = macName
        self.channelBinding = channelBinding
        self.privateKey = privateKey
        self.nonce = nonce
        commitment = PairingCrypto.commitment(publicKey: privateKey.publicKey.rawRepresentation, nonce: nonce)
    }

    /// The phone's side.
    public init(phoneID: String, phoneName: String, channelBinding: Data,
                privateKey: Curve25519.KeyAgreement.PrivateKey = .init(), nonce: Data = PairingCrypto.randomBytes(PairingCrypto.nonceLength)) {
        role = .phone
        phase = .awaitingStart
        self.phoneID = phoneID
        localName = phoneName
        self.channelBinding = channelBinding
        self.privateKey = privateKey
        self.nonce = nonce
    }

    /// The Mac's first message.
    public var startMessage: ControlMessage? {
        guard role == .mac, phase == .awaitingKey, let macID, let commitment else { return nil }
        return .pairStart(PairStart(macID: macID, macName: localName, commitment: commitment))
    }

    public var sas: String? {
        if case .comparing(let sas, _) = phase { return sas }
        return nil
    }

    public var isFinished: Bool {
        switch phase {
        case .paired, .failed: return true
        default: return false
        }
    }

    public var failure: Failure? {
        if case .failed(let f) = phase { return f }
        return nil
    }

    /// Handles a message from the peer and returns what to send back. On a failure that's a
    /// `pairReject`, after which the connection should be closed.
    public mutating func receive(_ message: ControlMessage) -> [ControlMessage] {
        guard !isFinished else { return [] }
        if case .pairReject = message {
            phase = .failed(.rejectedByPeer)
            return []
        }
        switch (role, phase, message) {
        case (.phone, .awaitingStart, .pairStart(let start)):
            guard PairingCrypto.isValidID(start.macID), start.commitment.count == 32,
                  let name = DeviceNaming.clean(start.macName) else { return fail(.unexpectedMessage) }
            macID = start.macID
            peerName = name
            commitment = start.commitment
            phase = .awaitingReveal
            return [.pairKey(PairKey(phoneID: phoneID ?? "", phoneName: localName,
                                     publicKey: privateKey.publicKey.rawRepresentation, nonce: nonce))]

        case (.mac, .awaitingKey, .pairKey(let key)):
            guard key.phoneID == phoneID else { return fail(.wrongPeer) }
            guard let name = DeviceNaming.clean(key.phoneName), key.nonce.count == PairingCrypto.nonceLength
            else { return fail(.unexpectedMessage) }
            peerName = name
            guard agree(peerKey: key.publicKey, peerNonce: key.nonce) else { return fail(.badKey) }
            return [.pairReveal(publicKey: privateKey.publicKey.rawRepresentation, nonce: nonce)]

        case (.phone, .awaitingReveal, .pairReveal(let publicKey, let macNonce)):
            guard let commitment, macNonce.count == PairingCrypto.nonceLength,
                  PairingCrypto.commitment(publicKey: publicKey, nonce: macNonce) == commitment
            else { return fail(.badCommitment) }
            guard agree(peerKey: publicKey, peerNonce: macNonce) else { return fail(.badKey) }
            return []

        case (_, .comparing(_, let confirmedHere), .pairConfirm(let tag)):
            guard !peerConfirmed else { return fail(.unexpectedMessage) }
            guard let expected = self.tag(for: role == .mac ? .phone : .mac), Self.constantTimeEqual(tag, expected)
            else { return fail(.badConfirmation) }
            peerConfirmed = true
            if confirmedHere { finish() }
            return []

        default:
            return fail(.unexpectedMessage)
        }
    }

    /// This side's user tapped Match. Returns the tag to send.
    public mutating func confirm() -> [ControlMessage] {
        guard case .comparing(let sas, false) = phase, let tag = tag(for: role) else { return [] }
        phase = .comparing(sas: sas, confirmedHere: true)
        if peerConfirmed { finish() }
        return [.pairConfirm(tag: tag)]
    }

    /// This side's user tapped Doesn't match, or cancelled.
    public mutating func reject() -> [ControlMessage] {
        guard !isFinished else { return [] }
        phase = .failed(.rejectedHere)
        return [.pairReject]
    }

    /// The connection closed or the time ran out before pairing finished.
    public mutating func abandon() {
        if !isFinished { phase = .failed(.rejectedByPeer) }
    }

    // MARK: -

    private mutating func fail(_ failure: Failure) -> [ControlMessage] {
        phase = .failed(failure)
        return [.pairReject]
    }

    /// X25519 with the peer's key, then the transcript and SAS.
    private mutating func agree(peerKey: Data, peerNonce: Data) -> Bool {
        let ownKey = privateKey.publicKey.rawRepresentation
        guard peerKey != ownKey, let macID, let phoneID, let commitment,
              let peer = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerKey),
              let secret = try? privateKey.sharedSecretFromKeyAgreement(with: peer),
              secret.withUnsafeBytes({ $0.contains { $0 != 0 } }) else { return false }
        let mac = role == .mac ? (ownKey, nonce) : (peerKey, peerNonce)
        let phone = role == .mac ? (peerKey, peerNonce) : (ownKey, nonce)
        let transcript = PairingCrypto.transcriptHash(channelBinding: channelBinding, macID: macID, phoneID: phoneID,
                                                      commitment: commitment, macKey: mac.0, macNonce: mac.1,
                                                      phoneKey: phone.0, phoneNonce: phone.1)
        self.secret = secret
        self.transcript = transcript
        phase = .comparing(sas: PairingCrypto.sas(transcript: transcript), confirmedHere: false)
        return true
    }

    private func tag(for role: Role) -> Data? {
        guard let secret, let transcript, let macID, let phoneID else { return nil }
        return PairingCrypto.confirmTag(secret, transcript: transcript, macID: macID, phoneID: phoneID, role: role)
    }

    private mutating func finish() {
        guard let secret, let transcript, let macID, let phoneID, let peerName else { return }
        let key = PairingCrypto.longTermKey(secret, transcript: transcript, macID: macID, phoneID: phoneID)
        phase = .paired(PairedPeer(id: role == .mac ? phoneID : macID, name: peerName, key: key))
    }

    private static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

// MARK: - Rate limits

/// Limits failed pairings: a few tries, then a lockout that doubles each time (30 s, 1 min,
/// 2 min, … up to an hour). Only a successful pairing resets it. It's `Codable` so the apps can
/// keep it across relaunches (see `LockoutPersistence`).
public struct PairingRateLimiter: Codable, Equatable, Sendable {
    public let attempts: Int
    public let initialLockout: TimeInterval
    public let maximumLockout: TimeInterval
    public private(set) var failures = 0
    public private(set) var lockouts = 0
    public private(set) var lockedUntil: Date?
    /// When the last failure was recorded (nil in limiters saved before this existed). Used to
    /// evict the oldest entries first when a list of limiters is pruned.
    public private(set) var lastFailure: Date?

    public init(attempts: Int = 3, initialLockout: TimeInterval = 30, maximumLockout: TimeInterval = 3600) {
        self.attempts = attempts
        self.initialLockout = initialLockout
        self.maximumLockout = maximumLockout
    }

    public func isLockedOut(now: Date = Date()) -> Bool { lockedUntil.map { now < $0 } ?? false }

    /// Seconds left in the lockout (0 when there is none).
    public func remaining(now: Date = Date()) -> TimeInterval {
        max(0, lockedUntil.map { $0.timeIntervalSince(now) } ?? 0)
    }

    /// Records a failed pairing. Returns true when the tries are used up and a lockout starts.
    /// Failures during a lockout extend nothing and return true.
    @discardableResult
    public mutating func recordFailure(now: Date = Date()) -> Bool {
        lastFailure = now
        if isLockedOut(now: now) { return true }
        failures += 1
        guard failures >= attempts else { return false }
        failures = 0
        lockedUntil = now.addingTimeInterval(min(maximumLockout, initialLockout * pow(2, Double(min(lockouts, 30)))))
        lockouts += 1
        return true
    }

    public mutating func reset() {
        failures = 0
        lockouts = 0
        lockedUntil = nil
        lastFailure = nil
    }

    /// Locks out until at least `until` (never shortens a lockout, never past `maximumLockout` from now).
    public mutating func extendLockout(until: Date, now: Date = Date()) {
        let capped = min(until, now.addingTimeInterval(maximumLockout))
        guard capped > now, lockedUntil.map({ $0 < capped }) ?? true else { return }
        lockedUntil = capped
    }

    /// For a limiter loaded from storage: a lockout ends at most `maximumLockout` from now, so a
    /// clock that was set forward (or a tampered file) can't lock pairing out for good.
    public func clamped(now: Date = Date()) -> PairingRateLimiter {
        var copy = self
        if let until = lockedUntil {
            let latest = now.addingTimeInterval(maximumLockout)
            copy.lockedUntil = until > latest ? latest : until
        }
        if let last = lastFailure, last > now { copy.lastFailure = now }
        return copy
    }
}

/// The phone's side of pairing: whether it's open to a new Mac, and the lockout after failed
/// pairings. It stays open for `lifetime`, until a Mac pairs, or until too many pairings fail.
public struct PairingWindow: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case closed
        case open(until: Date)
        case lockedOut(until: Date)
    }

    public static let lifetime: TimeInterval = 300

    public private(set) var state: State = .closed
    public private(set) var limiter: PairingRateLimiter
    /// A Mac that has just paired but hasn't logged in with its new key yet. Pairing stays open
    /// until it does, so if it missed the last message and didn't save the key it can simply pair again.
    public private(set) var awaitingFirstLogin: String?

    public init(limiter: PairingRateLimiter = PairingRateLimiter()) {
        self.limiter = limiter
    }

    public var isOpen: Bool {
        if case .open = state { return true }
        return false
    }

    /// Opens to pairing, or keeps it open. During a lockout it stays locked. Returns true if the state changed.
    @discardableResult
    public mutating func open(now: Date = Date()) -> Bool {
        let old = state
        if let until = limiter.lockedUntil, limiter.isLockedOut(now: now) {
            state = .lockedOut(until: until)
        } else if case .open(let until) = state, until > now {
            return false
        } else {
            state = .open(until: now.addingTimeInterval(Self.lifetime))
        }
        return state != old
    }

    @discardableResult
    public mutating func close() -> Bool {
        guard state != .closed else { return false }
        if case .lockedOut = state { return false } // a lockout outlasts closing and reopening
        state = .closed
        return true
    }

    /// A pairing session ended without pairing (codes didn't match, a check failed, it was
    /// abandoned). Returns true if the state changed (a lockout started).
    @discardableResult
    public mutating func sessionFailed(now: Date = Date()) -> Bool {
        guard limiter.recordFailure(now: now), let until = limiter.lockedUntil,
              state != .lockedOut(until: until) else { return false }
        state = .lockedOut(until: until)
        return true
    }

    /// A Mac paired: the failure count starts over, and pairing stays open (for `lifetime`) until
    /// that Mac's first authenticated login (`macAuthenticated`). The two sides can't save the
    /// pairing atomically; this lets a Mac that didn't save it pair again without the user
    /// having to reopen pairing here.
    public mutating func paired(macID: String, now: Date = Date()) {
        limiter.reset()
        awaitingFirstLogin = macID
        state = .open(until: now.addingTimeInterval(Self.lifetime))
    }

    /// A paired Mac proved its key. If it's the one that just paired, the pairing is confirmed on
    /// both sides and pairing closes (unless the user still wants it open). Returns true if the state changed.
    @discardableResult
    public mutating func macAuthenticated(_ macID: String, wanted: Bool) -> Bool {
        guard awaitingFirstLogin == macID else { return false }
        awaitingFirstLogin = nil
        guard !wanted, isOpen else { return false }
        state = .closed
        return true
    }

    /// Closes an expired window and ends a finished lockout; if `wanted`, opens again.
    /// Returns true if the state changed.
    @discardableResult
    public mutating func tick(now: Date = Date(), wanted: Bool) -> Bool {
        let old = state
        switch state {
        case .closed:
            break
        case .open(let until), .lockedOut(let until):
            if now >= until {
                state = .closed
                awaitingFirstLogin = nil
            }
        }
        if wanted, state == .closed { open(now: now) }
        return state != old
    }

    /// When `tick` next has something to do.
    public var nextDeadline: Date? {
        switch state {
        case .closed: return nil
        case .open(let until), .lockedOut(let until): return until
        }
    }
}

/// What the phone puts in its Bonjour TXT record: its ID, the wire version, and whether it's
/// open to pairing.
public struct PhoneAdvert: Hashable, Sendable {
    public var phoneID: String
    public var protocolVersion: Int
    public var pairable: Bool

    public init(phoneID: String, protocolVersion: Int = ScreenshareKit.protocolVersion, pairable: Bool = false) {
        self.phoneID = phoneID
        self.protocolVersion = protocolVersion
        self.pairable = pairable
    }

    public var txt: [String: String] {
        var txt = ["id": phoneID, "v": String(protocolVersion)]
        if pairable { txt["pp"] = "1" }
        return txt
    }

    /// Nil for a phone that doesn't advertise a valid ID (protocol 3 and older, or a malformed record).
    public init?(txt: [String: String]) {
        // Only IDs as `PairingCrypto.newID` makes them: anything else in the TXT record is a fake.
        guard let id = txt["id"], PairingCrypto.isValidID(id) else { return nil }
        phoneID = id
        protocolVersion = txt["v"].flatMap { Int($0) } ?? 0
        pairable = txt["pp"] == "1"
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

/// The Mac's view of a connection to a paired phone. TLS-PSK with the long-term key proves the
/// phone holds it, so nothing is accepted before the handshake, and only the session after it.
/// The phone's `hello` has to come first: it's sent only after the phone verified this Mac's
/// `auth`, so it's what confirms a just-paired (provisional) key, and nothing (no layout, input or
/// stream) is acted on before it.
/// (Pairing connections don't use this: everything on them goes to `PairingSession`.)
public struct SenderGate: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// `authenticated`: TLS finished with the long-term key. `established`: the phone's `hello` came.
        case handshaking, authenticated, established
    }

    public enum Verdict: Equatable, Sendable {
        /// Handle the message.
        case accept
        /// Not allowed: close the connection.
        case close
    }

    public let phoneID: String
    public private(set) var phase: Phase = .handshaking

    public init(phoneID: String) {
        self.phoneID = phoneID
    }

    public var isAuthenticated: Bool { phase != .handshaking }

    /// The TLS handshake finished.
    public mutating func tlsReady() {
        if phase == .handshaking { phase = .authenticated }
    }

    public mutating func receive(_ message: ControlMessage) -> Verdict {
        switch (phase, message) {
        case (.handshaking, _): return .close
        case (.authenticated, .hello):
            phase = .established
            return .accept
        case (.authenticated, _): return .close
        case (.established, .hello): return .close
        case (.established, _): break
        }
        switch message {
        case .layout, .input, .requestKeyframe, .requestWindowList, .showWindow, .requestApps, .launchApp,
             .closeWindow, .quitApp: return .accept
        case .hello: return .close
        case .auth, .pairStart, .pairKey, .pairReveal, .pairConfirm, .pairReject, .streamStarted, .streamStopped,
             .windowList, .appIcon, .appCatalog: return .close
        }
    }
}

/// The phone's view of one connection. Nothing but `auth` (a paired Mac) or, while the phone is
/// open to pairing, `pairStart` is allowed first; video is shown only once a paired Mac has proved its key.
public struct ReceiverGate: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case handshaking, awaitingAuth
        /// Handed to a `PairingSession`. This connection never becomes a session.
        case pairing
        case authenticated(macID: String)
    }

    public enum Verdict: Equatable, Sendable {
        case accept
        /// A known Mac proved its key.
        case known(PairedPeer)
        /// A Mac wants to pair: start a `PairingSession` with this message.
        case startPairing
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

    /// `exporter` is this connection's TLS exporter value; `pairingOpen` says the phone is open to pairing.
    public mutating func receive(_ message: ControlMessage, exporter: Data?, pairingOpen: Bool,
                                 known: [PairedPeer]) -> Verdict {
        switch phase {
        case .handshaking, .pairing:
            return .close
        case .awaitingAuth:
            guard let exporter else { return .close }
            switch message {
            case .pairStart:
                guard pairingOpen else { return .close }
                phase = .pairing
                return .startPairing
            case .auth(let auth):
                guard PairingCrypto.isValidID(auth.macID), var peer = known.first(where: { $0.id == auth.macID }),
                      PairingCrypto.verify(auth.proof, key: peer.key, exporter: exporter, macID: auth.macID)
                else { return .close }
                phase = .authenticated(macID: auth.macID)
                if let name = DeviceNaming.clean(auth.macName) { peer.name = name }
                return .known(peer)
            default:
                return .close
            }
        case .authenticated:
            switch message {
            case .streamStarted, .streamStopped, .windowList, .appIcon, .appCatalog: return .accept
            default: return .close
            }
        }
    }
}
#endif
