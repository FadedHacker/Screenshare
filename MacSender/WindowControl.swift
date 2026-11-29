import AppKit
import ApplicationServices
import ScreenshareKit

/// The CGWindowID of an Accessibility window. Private, but long-standing and widely used (window
/// managers rely on it); without it a window can only be guessed from its frame.
@_silgen_name("_AXUIElementGetWindow")
private func axWindowID(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Moves and resizes another app's window through the Accessibility API, so it takes the shape of
/// the phone pane it's shown on. Needs Accessibility permission.
final class WindowControl {
    let pid: pid_t
    private let element: AXUIElement
    private var originalFrame: CGRect?

    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func requestTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// Finds the AX window with this window ID; failing that, the one whose frame best matches
    /// `frame` (global, top-left origin). Matching by ID matters: apps keep extra (hidden or
    /// same-sized) windows, and the frame on hand can be seconds old, so a guess can resize and
    /// measure the wrong window.
    init?(pid: pid_t, windowID: CGWindowID, frame: CGRect) {
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement], !windows.isEmpty else { return nil }
        let exact = windows.first { element in
            var id: CGWindowID = 0
            return axWindowID(element, &id) == .success && id == windowID
        }
        let best = exact ?? windows.min { a, b in
            Self.distance(Self.frame(of: a), frame) < Self.distance(Self.frame(of: b), frame)
        }
        guard let best else { return nil }
        self.pid = pid
        self.element = best
    }

    /// Current frame in global coordinates, top-left origin (the same space CGEvent uses).
    var frame: CGRect? { Self.frame(of: element) }

    /// Resizes the window to `size` points, shrunk to fit on its screen, and keeps it on screen.
    /// Returns the frame the app actually accepted; apps can enforce minimum sizes.
    @discardableResult
    func resize(to size: CGSize) -> CGRect? {
        guard let current = frame else { return nil }
        if originalFrame == nil { originalFrame = current }

        var target = size
        var origin = current.origin
        // The screen list can be empty for a moment while displays are reconfigured.
        if let screen = Self.screen(containing: current), let primary = NSScreen.screens.first {
            // Convert the visible frame to top-left coordinates.
            let primaryMaxY = primary.frame.maxY
            let visible = screen.visibleFrame
            let top = primaryMaxY - visible.maxY
            let fitted = StreamTuning.fit(width: size.width, height: size.height, within: visible.width, visible.height)
            target = CGSize(width: fitted.width, height: fitted.height)
            origin.x = min(max(origin.x, visible.minX), visible.maxX - target.width)
            origin.y = min(max(origin.y, top), top + visible.height - target.height)
        }
        set(kAXPositionAttribute, origin)
        set(kAXSizeAttribute, target)
        return frame
    }

    /// The screen a window (global, top-left origin) is mostly on.
    static func screen(containing frame: CGRect) -> NSScreen? {
        guard let primary = NSScreen.screens.first else { return nil }
        let center = CGPoint(x: frame.midX, y: primary.frame.maxY - frame.midY)
        return NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.main
    }

    /// Pixels per point of the screen the window is on (2 on Retina).
    static func backingScale(for frame: CGRect?) -> Double {
        guard let frame, let screen = screen(containing: frame) else { return Double(NSScreen.main?.backingScaleFactor ?? 2) }
        return Double(screen.backingScaleFactor)
    }

    /// True if this window is the focused window of the frontmost app, so a click lands on it.
    var isFrontmost: Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
        // swiftlint:disable:next force_cast
        return CFEqual(value as! AXUIElement, element)
    }

    func restore() {
        guard let originalFrame else { return }
        set(kAXSizeAttribute, originalFrame.size)
        set(kAXPositionAttribute, originalFrame.origin)
        self.originalFrame = nil
    }

    /// Presses the window's close button, as a click on it would. False if it has none.
    @discardableResult
    func close() -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXCloseButtonAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
        // swiftlint:disable:next force_cast
        return AXUIElementPerformAction(value as! AXUIElement, kAXPressAction as CFString) == .success
    }

    func raise() {
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        _ = NSRunningApplication(processIdentifier: pid)?.activate()
    }

    // MARK: - AX helpers

    private func set(_ attribute: String, _ point: CGPoint) {
        var p = point
        if let value = AXValueCreate(.cgPoint, &p) { AXUIElementSetAttributeValue(element, attribute as CFString, value) }
    }

    private func set(_ attribute: String, _ size: CGSize) {
        var s = size
        if let value = AXValueCreate(.cgSize, &s) { AXUIElementSetAttributeValue(element, attribute as CFString, value) }
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var posValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let posValue, let sizeValue else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        // swiftlint:disable:next force_cast
        AXValueGetValue(posValue as! AXValue, .cgPoint, &origin)
        // swiftlint:disable:next force_cast
        AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }

    private static func distance(_ a: CGRect?, _ b: CGRect) -> CGFloat {
        guard let a else { return .greatestFiniteMagnitude }
        return abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height)
    }
}
