import Foundation

/// Start/stop bookkeeping for one capture stream, whose start is asynchronous. If `stop()` comes
/// while the start is still in flight, `finishStart()` says so, and the caller must tear the
/// just-started capture down instead of leaving it running with nobody to stop it.
/// Not thread-safe: keep it on one queue.
public struct StreamLifecycle: Equatable, Sendable {
    public enum State: Equatable, Sendable { case idle, starting, running, stopped }

    public private(set) var state: State = .idle

    public init() {}

    public var isStopped: Bool { state == .stopped }

    /// idle → starting. False if it was already started or stopped.
    public mutating func beginStart() -> Bool {
        guard state == .idle else { return false }
        state = .starting
        return true
    }

    /// starting → running. False if `stop()` ran in the meantime.
    public mutating func finishStart() -> Bool {
        guard state == .starting else { return false }
        state = .running
        return true
    }

    /// Any state → stopped, for good. Returns the state it was in.
    @discardableResult
    public mutating func stop() -> State {
        let old = state
        state = .stopped
        return old
    }
}
