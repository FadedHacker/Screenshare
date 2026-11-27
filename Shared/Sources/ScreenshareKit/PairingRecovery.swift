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

/// The Mac's pairing bookkeeping: failed-pairing lockouts, per phone ID (from the phone's Bonjour
/// advert, never its name) and for the whole Mac, and which saved pairings aren't confirmed yet.
///
/// The phone ID comes from an unauthenticated advert, so a fake phone can pick a new one for every
/// try. The per-ID limiter only keeps one phone from blocking another; the `global` limiter is what
/// bounds a fake: every failure counts toward it, whatever ID it used.
public struct MacPairingLedger: Codable, Equatable, Sendable {
    /// Failures before the whole Mac pauses pairing. Higher than the per-ID 3 so one phone's
    /// lockout doesn't also stop the user pairing a different phone right away.
    public static let globalAttempts = 6
    /// At most this many per-ID limiters are kept (and saved), so rotating IDs can't grow storage.
    public static let maxTrackedPhones = 16

    public private(set) var limiters: [String: PairingRateLimiter] = [:]
    /// Every failed pairing on this Mac, whichever phone ID it was for: 6 tries, then 30 s doubling to 1 h.
    public private(set) var global = PairingRateLimiter(attempts: MacPairingLedger.globalAttempts)
    /// Phones saved after pairing whose first connection with the new key hasn't succeeded yet.
    public private(set) var provisional: Set<String> = []

    public init() {}

    private enum CodingKeys: String, CodingKey { case limiters, global, provisional }

    /// A ledger saved before the global limiter existed loads with a fresh one (its per-ID lockouts are kept).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        limiters = try c.decode([String: PairingRateLimiter].self, forKey: .limiters)
        provisional = try c.decode(Set<String>.self, forKey: .provisional)
        global = try c.decodeIfPresent(PairingRateLimiter.self, forKey: .global)
            ?? PairingRateLimiter(attempts: Self.globalAttempts)
    }

    /// Why pairing with a phone has to wait, and for how long.
    public struct Wait: Equatable, Sendable {
        public var seconds: TimeInterval
        /// True when the whole Mac is paused (too many failures overall), not just this phone.
        public var isGlobal: Bool

        public init(seconds: TimeInterval, isGlobal: Bool) {
            self.seconds = seconds
            self.isGlobal = isGlobal
        }
    }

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

    /// The per-ID lockout only (see `wait(for:now:)` for what pairing actually has to wait for).
    public func remaining(for phoneID: String, now: Date = Date()) -> TimeInterval {
        limiters[phoneID]?.remaining(now: now) ?? 0
    }

    /// How long pairing with this phone has to wait: the longer of its own lockout and the Mac's.
    public func wait(for phoneID: String?, now: Date = Date()) -> Wait {
        let own = phoneID.map { remaining(for: $0, now: now) } ?? 0
        let all = global.remaining(now: now)
        return all > 0 && all >= own ? Wait(seconds: all, isGlobal: true) : Wait(seconds: own, isGlobal: false)
    }

    public func isProvisional(_ phoneID: String) -> Bool { provisional.contains(phoneID) }

    public mutating func attemptEnded(phoneID: String, _ outcome: Outcome, now: Date = Date()) {
        switch outcome {
        case .paired:
            // Only both users tapping Match gets here, so the Mac's count starts over too. A lockout
            // carried over from an evicted phone (see `prune`) still runs to its end.
            limiters[phoneID] = nil
            let carried = global.isLockedOut(now: now) ? global.lockedUntil : nil
            global.reset()
            if let carried { global.extendLockout(until: carried, now: now) }
            provisional.insert(phoneID)
        case .failed:
            limiters[phoneID, default: PairingRateLimiter()].recordFailure(now: now)
            global.recordFailure(now: now)
        case .unreached:
            break
        }
        prune(now: now)
    }

    /// Bounds `limiters`: drops entries that aren't locked out and haven't failed for
    /// `maximumLockout` (1 h), then, above `maxTrackedPhones`, evicts the oldest: unlocked ones first
    /// (by last failure), then the lockouts that end soonest. Evicting a phone that's still locked
    /// out moves its lockout onto `global`, so eviction never ends a lockout early.
    mutating func prune(now: Date) {
        limiters = limiters.filter { _, limiter in
            limiter.isLockedOut(now: now)
                || (limiter.lastFailure ?? .distantPast) > now.addingTimeInterval(-limiter.maximumLockout)
        }
        guard limiters.count > Self.maxTrackedPhones else { return }
        let order = limiters.sorted { a, b in
            let lockedA = a.value.isLockedOut(now: now), lockedB = b.value.isLockedOut(now: now)
            if lockedA != lockedB { return !lockedA }
            let keyA = lockedA ? a.value.lockedUntil : a.value.lastFailure
            let keyB = lockedB ? b.value.lockedUntil : b.value.lastFailure
            if keyA != keyB { return (keyA ?? .distantPast) < (keyB ?? .distantPast) }
            return a.key < b.key
        }
        for (id, limiter) in order.prefix(limiters.count - Self.maxTrackedPhones) {
            if let until = limiter.lockedUntil, limiter.isLockedOut(now: now) {
                global.extendLockout(until: until, now: now)
            }
            limiters[id] = nil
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
        copy.global = global.clamped(now: now)
        copy.prune(now: now)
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
