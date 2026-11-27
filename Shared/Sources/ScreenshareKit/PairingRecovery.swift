#if canImport(CryptoKit)
import Foundation

// Recovering from a pairing that only one side saved, and keeping failed-pairing lockouts across
// relaunches. Pure logic; the apps keep it in UserDefaults (`LockoutPersistence`).
//
// The last Match can't be made atomic: whichever side's tag arrives last, the connection can drop
// before the other side hears it. So:
// - The Mac saves a new phone as *provisional*. Its first reconnect with the new key is the
//   confirmation: TLS-PSK succeeding proves the phone holds the same key, and the phone's `hello`
//   comes only after it verified this Mac's `auth`. If that handshake is refused instead, the
//   phone doesn't have the key, so the Mac deletes it and says to pair again.
// - A provisional key is never used for anything but that reconnect: `SenderGate` acts on nothing
//   before `hello`, and the Mac starts streams and takes input only after it. So the
//   authenticated reconnect itself is the confirmation; no separate message is needed.
// - The phone keeps pairing open after saving a new Mac until that Mac's first verified `auth`
//   (`PairingWindow.paired(macID:)`), so a Mac that missed the last tag can simply pair again.

/// The Mac's pairing bookkeeping, per phone ID (from the phone's Bonjour advert, never its name):
/// failed-pairing lockouts and which saved pairings aren't confirmed yet.
public struct MacPairingLedger: Codable, Equatable, Sendable {
    public private(set) var limiters: [String: PairingRateLimiter] = [:]
    /// Phones saved after pairing whose first connection with the new key hasn't succeeded yet.
    public private(set) var provisional: Set<String> = []

    public init() {}

    /// How a pairing attempt ended.
    public enum Outcome: Equatable, Sendable {
        /// Both sides confirmed; the key was saved (provisionally).
        case paired
        /// It reached the phone (the commit was sent) and then failed or was cancelled.
        case failed
        /// It never reached the phone: the connection or the TLS handshake failed before the
        /// commit was sent (e.g. the phone isn't open to pairing). Not counted.
        case unreached
    }

    /// What to do after the first connection with a provisional key.
    public enum Confirmation: Equatable, Sendable {
        /// Not provisional: nothing changes.
        case unchanged
        /// The phone logged in with the new key: the pairing is confirmed.
        case confirmed
        /// The phone refused the new key: it never saved it, so delete it here.
        case dropKey
    }

    public func limiter(for phoneID: String) -> PairingRateLimiter {
        limiters[phoneID] ?? PairingRateLimiter()
    }

    public func remaining(for phoneID: String, now: Date = Date()) -> TimeInterval {
        limiters[phoneID]?.remaining(now: now) ?? 0
    }

    public func isProvisional(_ phoneID: String) -> Bool { provisional.contains(phoneID) }

    public mutating func attemptEnded(phoneID: String, _ outcome: Outcome, now: Date = Date()) {
        switch outcome {
        case .paired:
            limiters[phoneID] = nil
            provisional.insert(phoneID)
        case .failed:
            limiters[phoneID, default: PairingRateLimiter()].recordFailure(now: now)
        case .unreached:
            break
        }
    }

    /// The phone's `hello` arrived on a connection with its saved key.
    public mutating func authenticated(phoneID: String) -> Confirmation {
        provisional.remove(phoneID) == nil ? .unchanged : .confirmed
    }

    /// The TLS handshake with the phone's saved key was refused (unknown identity or wrong key).
    public mutating func handshakeRefused(phoneID: String) -> Confirmation {
        provisional.remove(phoneID) == nil ? .unchanged : .dropKey
    }

    /// The user forgot the phone.
    public mutating func forget(phoneID: String) {
        limiters[phoneID] = nil
        provisional.remove(phoneID)
    }

    /// For a ledger loaded from storage: see `PairingRateLimiter.clamped`.
    public func clamped(now: Date = Date()) -> MacPairingLedger {
        var copy = self
        copy.limiters = limiters.mapValues { $0.clamped(now: now) }
        return copy
    }
}

/// Keeps lockout state in UserDefaults, so relaunching an app doesn't reset it.
public enum LockoutPersistence {
    public static let phoneLimiterKey = "pairingLimiter"
    public static let macLedgerKey = "pairingLedger"

    public static func save(_ limiter: PairingRateLimiter, to defaults: UserDefaults = .standard) {
        save(limiter, key: phoneLimiterKey, to: defaults)
    }

    public static func loadLimiter(from defaults: UserDefaults = .standard, now: Date = Date()) -> PairingRateLimiter {
        load(PairingRateLimiter.self, key: phoneLimiterKey, from: defaults)?.clamped(now: now) ?? PairingRateLimiter()
    }

    public static func save(_ ledger: MacPairingLedger, to defaults: UserDefaults = .standard) {
        save(ledger, key: macLedgerKey, to: defaults)
    }

    public static func loadLedger(from defaults: UserDefaults = .standard, now: Date = Date()) -> MacPairingLedger {
        load(MacPairingLedger.self, key: macLedgerKey, from: defaults)?.clamped(now: now) ?? MacPairingLedger()
    }

    private static func save<T: Encodable>(_ value: T, key: String, to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    private static func load<T: Decodable>(_ type: T.Type, key: String, from defaults: UserDefaults) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }
}
#endif
