import Foundation

/// Mouse buttons the sender has pressed on the Mac and not released yet. When a stream stops
/// mid-drag (disconnect, layout change, phone locked), everything still held must be released, or
/// the Mac keeps thinking the button is down.
public struct HeldButtons: Equatable, Sendable {
    public private(set) var held: Set<MouseButton> = []

    public init() {}

    public var isEmpty: Bool { held.isEmpty }
    public func contains(_ button: MouseButton) -> Bool { held.contains(button) }

    /// The button a pointer move drags with: left wins if both are down.
    public var dragging: MouseButton? {
        if held.contains(.left) { return .left }
        if held.contains(.right) { return .right }
        return nil
    }

    public mutating func press(_ button: MouseButton) { held.insert(button) }

    /// Returns true if the button was held.
    @discardableResult
    public mutating func release(_ button: MouseButton) -> Bool { held.remove(button) != nil }

    /// Forgets every held button and returns them (left first), so the caller can post a release for each.
    public mutating func releaseAll() -> [MouseButton] {
        let all = MouseButton.allCases.filter { held.contains($0) }
        held = []
        return all
    }
}

/// Everything from the network is untrusted: anything that speaks the protocol can send it.
/// These keep bad values (NaN, infinities, huge numbers, odd pane IDs) away from code that traps.
public enum InputSanitizer {
    /// Largest scroll or trackpad step accepted in one event, in phone points.
    public static let maxDelta = 5_000.0
    /// Longest text accepted in one event.
    public static let maxTextLength = 1_000
    /// Pane IDs the receiver can use.
    public static let paneIDs = 0...1
    public static let maxPixels = 8_192
    public static let fpsRange = 1...240

    /// Returns the event with positions clamped to 0...1 and deltas to ±`maxDelta`, or nil if it
    /// can't be made safe (a non-finite position, an unknown key).
    public static func sanitize(_ kind: InputKind) -> InputKind? {
        switch kind {
        case .pointerMove(let x, let y):
            guard let x = unit(x), let y = unit(y) else { return nil }
            return .pointerMove(x: x, y: y)
        case .pointerDown(let x, let y, let button):
            guard let x = unit(x), let y = unit(y) else { return nil }
            return .pointerDown(x: x, y: y, button: button)
        case .pointerUp(let x, let y, let button):
            guard let x = unit(x), let y = unit(y) else { return nil }
            return .pointerUp(x: x, y: y, button: button)
        case .scroll(let dx, let dy, let x, let y):
            guard let dx = delta(dx), let dy = delta(dy) else { return nil }
            if let x, let y {
                guard let x = unit(x), let y = unit(y) else { return .scroll(dx: dx, dy: dy) }
                return .scroll(dx: dx, dy: dy, x: x, y: y)
            }
            return .scroll(dx: dx, dy: dy)
        case .pointerDelta(let dx, let dy):
            guard let dx = delta(dx), let dy = delta(dy) else { return nil }
            return .pointerDelta(dx: dx, dy: dy)
        case .text(let text):
            guard !text.isEmpty else { return nil }
            return .text(String(text.prefix(maxTextLength)))
        case .keyPress(let key, let modifiers):
            guard KeyNames.named.contains(key) || KeyNames.characters.contains(key) else { return nil }
            return .keyPress(key: key, modifiers: Array(Set(modifiers)).sorted { $0.rawValue < $1.rawValue })
        case .key, .button:
            return kind
        }
    }

    /// Returns the panes with usable values only: known IDs, no duplicates, sane sizes and frame rates.
    public static func validPanes(_ panes: [PaneInfo]) -> [PaneInfo] {
        var seen = Set<Int>()
        return panes.filter { p in
            guard paneIDs.contains(p.id), !seen.contains(p.id),
                  (2...maxPixels).contains(p.pixelWidth), (2...maxPixels).contains(p.pixelHeight),
                  p.pointWidth.isFinite, p.pointHeight.isFinite, p.pointWidth > 0, p.pointHeight > 0,
                  fpsRange.contains(p.maxFPS) else { return false }
            seen.insert(p.id)
            return true
        }
    }

    /// Rounds and clamps a value for an Int32 event field without trapping.
    public static func int32(_ value: Double) -> Int32 {
        guard value.isFinite else { return 0 }
        return Int32(max(Double(Int32.min), min(Double(Int32.max), value.rounded())))
    }

    private static func unit(_ v: Double) -> Double? {
        guard v.isFinite else { return nil }
        return min(max(v, 0), 1)
    }

    private static func delta(_ v: Double) -> Double? {
        guard v.isFinite else { return nil }
        return min(max(v, -maxDelta), maxDelta)
    }
}
