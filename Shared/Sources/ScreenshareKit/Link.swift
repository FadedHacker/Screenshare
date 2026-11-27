import Foundation

/// Which connection attempt is current, and how far it got. Each attempt gets a new token, so a
/// late callback from an older connection (a `.closed` that arrives after the user reconnected)
/// can be told apart and ignored. Also owns the connect deadline, so a peer that never answers
/// can't leave the UI on "Connecting…".
public struct LinkState: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case connecting(peer: String, deadline: Date)
        case connected(peer: String, deviceName: String)
    }

    /// How long a connect may take, up to the receiver's hello.
    public static let connectTimeout: TimeInterval = 10

    public private(set) var phase: Phase = .idle
    /// Token of the current attempt; 0 when there is none.
    public private(set) var current = 0
    private var lastToken = 0

    public init() {}

    public var isConnecting: Bool {
        if case .connecting = phase { return true }
        return false
    }

    /// The peer being connected to, or connected.
    public var peer: String? {
        switch phase {
        case .idle: return nil
        case .connecting(let peer, _), .connected(let peer, _): return peer
        }
    }

    public var deviceName: String? {
        if case .connected(_, let name) = phase { return name }
        return nil
    }

    public func isCurrent(_ token: Int) -> Bool { token != 0 && token == current }

    /// Starts a new attempt and returns its token. Any older attempt stops being current.
    public mutating func begin(peer: String, now: Date = Date(), timeout: TimeInterval = connectTimeout) -> Int {
        lastToken += 1
        current = lastToken
        phase = .connecting(peer: peer, deadline: now.addingTimeInterval(timeout))
        return current
    }

    /// The peer said hello. Returns false (and changes nothing) for a stale token.
    @discardableResult
    public mutating func established(_ token: Int, deviceName: String) -> Bool {
        guard isCurrent(token), let peer else { return false }
        phase = .connected(peer: peer, deviceName: deviceName)
        return true
    }

    /// The connection with `token` closed. Returns true only if it was the current one.
    @discardableResult
    public mutating func closed(_ token: Int) -> Bool {
        guard isCurrent(token) else { return false }
        reset()
        return true
    }

    /// Returns true, and goes idle, if the current attempt is still connecting past its deadline.
    public mutating func timedOut(_ token: Int, now: Date = Date()) -> Bool {
        guard isCurrent(token), case .connecting(_, let deadline) = phase, now >= deadline else { return false }
        reset()
        return true
    }

    /// User disconnect or cancel: nothing is current any more.
    public mutating func reset() {
        current = 0
        phase = .idle
    }
}

/// Exponential backoff for retries (reconnecting, restarting a failed listener).
public struct Backoff: Equatable, Sendable {
    public let initial: TimeInterval
    public let maximum: TimeInterval
    public private(set) var attempts = 0

    public init(initial: TimeInterval = 1, maximum: TimeInterval = 30) {
        self.initial = initial
        self.maximum = maximum
    }

    /// The delay before the next try: initial, 2x, 4x, … capped at `maximum`.
    public mutating func next() -> TimeInterval {
        let delay = min(maximum, initial * pow(2, Double(min(attempts, 30))))
        attempts += 1
        return delay
    }

    public mutating func reset() { attempts = 0 }
}

public enum ProtocolCompatibility: Equatable, Sendable {
    case compatible
    /// The peer is older than us: it needs updating.
    case peerTooOld(Int)
    /// The peer is newer than us: we need updating.
    case peerTooNew(Int)

    public static func check(peer: Int, ours: Int = protocolVersion) -> ProtocolCompatibility {
        if peer < ours { return .peerTooOld(peer) }
        if peer > ours { return .peerTooNew(peer) }
        return .compatible
    }
}
