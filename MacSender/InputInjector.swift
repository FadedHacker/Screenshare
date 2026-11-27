import AppKit
import CoreGraphics
import ScreenshareKit

/// Turns phone touches into Mac mouse and keyboard events on one window.
/// Posting events needs Accessibility permission. Note: this moves the real cursor.
final class InputInjector {
    private let source = CGEventSource(stateID: .hidSystemState)
    private var buttonDown: MouseButton?
    private var lastDown: (time: Date, point: CGPoint, count: Int)?
    /// Window frame captured at pointer-down and reused for the rest of the gesture.
    private var gestureFrame: CGRect?
    /// Window frame for trackpad moves, refreshed now and then in case the window moved.
    private var trackFrame: (frame: CGRect, at: Date)?
    private var crop: CGRect?

    /// Cursor travel per phone point of finger travel, relative to the window's size on the phone.
    private static let trackpadSpeed = 1.6

    /// `crop` is the part of the window being captured, in window points, when the pane is in fill
    /// mode; nil means the whole window, aspect-fit into the video.
    func handle(_ kind: InputKind, window: WindowControl, pane: PaneInfo, crop: CGRect?) {
        let paneSize = CGSize(width: pane.pixelWidth, height: pane.pixelHeight)
        self.crop = crop
        switch kind {
        case .pointerDown(let x, let y, let button):
            window.raise()
            gestureFrame = window.frame
            guard let p = point(x, y, paneSize) else { return }
            buttonDown = button
            let count = clickCount(at: p)
            post(button == .left ? .leftMouseDown : .rightMouseDown, at: p, button: button, clicks: count)

        case .pointerMove(let x, let y):
            guard let p = point(x, y, paneSize) else { return }
            switch buttonDown {
            case .left: post(.leftMouseDragged, at: p, button: .left, clicks: lastDown?.count ?? 1)
            case .right: post(.rightMouseDragged, at: p, button: .right, clicks: 1)
            case nil: post(.mouseMoved, at: p, button: .left, clicks: 0)
            }

        case .pointerUp(let x, let y, let button):
            guard let p = point(x, y, paneSize) else { return }
            post(button == .left ? .leftMouseUp : .rightMouseUp, at: p, button: button, clicks: lastDown?.count ?? 1)
            buttonDown = nil
            gestureFrame = nil

        case .scroll(let dx, let dy):
            // Content follows the finger, like natural scrolling on a trackpad.
            CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                    wheel1: Int32(dy.rounded()), wheel2: Int32(dx.rounded()), wheel3: 0)?
                .post(tap: .cghidEventTap)

        case .pointerDelta(let dx, let dy):
            guard let frame = currentTrackFrame(window) else { return }
            var cursor = CGEvent(source: nil)?.location ?? CGPoint(x: frame.midX, y: frame.midY)
            if !frame.contains(cursor) { cursor = CGPoint(x: frame.midX, y: frame.midY) }
            let k = Self.trackpadSpeed * Double(frame.width) / max(1, pane.pointWidth)
            let p = CGPoint(x: min(max(cursor.x + dx * k, frame.minX), frame.maxX - 1),
                            y: min(max(cursor.y + dy * k, frame.minY), frame.maxY - 1))
            switch buttonDown {
            case .left: post(.leftMouseDragged, at: p, button: .left, clicks: lastDown?.count ?? 1)
            case .right: post(.rightMouseDragged, at: p, button: .right, clicks: 1)
            case nil: post(.mouseMoved, at: p, button: .left, clicks: 0)
            }

        case .button(let button, let down):
            guard let frame = currentTrackFrame(window) else { return }
            var p = CGEvent(source: nil)?.location ?? CGPoint(x: frame.midX, y: frame.midY)
            if !frame.contains(p) { p = CGPoint(x: frame.midX, y: frame.midY) }
            if down {
                window.raise()
                buttonDown = button
                post(button == .left ? .leftMouseDown : .rightMouseDown, at: p, button: button, clicks: clickCount(at: p))
            } else {
                post(button == .left ? .leftMouseUp : .rightMouseUp, at: p, button: button, clicks: lastDown?.count ?? 1)
                buttonDown = nil
            }

        case .keyPress(let key, let modifiers):
            guard let code = Self.keyCodes[key] else { return }
            bringToFront(window)
            var flags = CGEventFlags()
            for modifier in modifiers {
                switch modifier {
                case .shift: flags.insert(.maskShift)
                case .control: flags.insert(.maskControl)
                case .option: flags.insert(.maskAlternate)
                case .command: flags.insert(.maskCommand)
                }
            }
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
                event?.flags = flags
                event?.post(tap: .cghidEventTap)
            }

        case .text(let text):
            bringToFront(window)
            for chunk in text.utf16.chunked(20) {
                for down in [true, false] {
                    let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                    event?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                    event?.post(tap: .cghidEventTap)
                }
            }

        case .key(let key):
            bringToFront(window)
            for down in [true, false] {
                CGEvent(keyboardEventSource: source, virtualKey: Self.keyCode(key), keyDown: down)?.post(tap: .cghidEventTap)
            }
        }
    }

    // MARK: - Private

    /// Maps a normalized pane position to a global screen point. Without a crop, the window sits
    /// aspect-fit inside the video, so letterbox bars are skipped.
    private func point(_ x: Double, _ y: Double, _ paneSize: CGSize) -> CGPoint? {
        guard let frame = gestureFrame else { return nil }
        if let crop {
            return CGPoint(x: frame.minX + crop.minX + min(max(x, 0), 1) * crop.width,
                           y: frame.minY + crop.minY + min(max(y, 0), 1) * crop.height)
        }
        let fit = StreamTuning.aspectFitRect(content: (Double(frame.width), Double(frame.height)),
                                             in: (Double(paneSize.width), Double(paneSize.height)))
        let u = (x * Double(paneSize.width) - fit.x) / fit.width
        let v = (y * Double(paneSize.height) - fit.y) / fit.height
        let cu = min(max(u, 0), 1)
        let cv = min(max(v, 0), 1)
        return CGPoint(x: frame.minX + cu * frame.width, y: frame.minY + cv * frame.height)
    }

    private func currentTrackFrame(_ window: WindowControl) -> CGRect? {
        if let cached = trackFrame, Date().timeIntervalSince(cached.at) < 0.5 { return visibleRect(cached.frame) }
        guard let frame = window.frame else { return nil }
        trackFrame = (frame, Date())
        return visibleRect(frame)
    }

    /// The part of the window that's on the phone.
    private func visibleRect(_ frame: CGRect) -> CGRect {
        guard let crop else { return frame }
        return crop.offsetBy(dx: frame.minX, dy: frame.minY)
    }

    /// Typing goes to the frontmost app, so make sure that's the shared window's app.
    private func bringToFront(_ window: WindowControl) {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != window.pid { window.raise() }
    }

    private func clickCount(at p: CGPoint) -> Int {
        let now = Date()
        var count = 1
        if let last = lastDown, now.timeIntervalSince(last.time) < NSEvent.doubleClickInterval,
           hypot(last.point.x - p.x, last.point.y - p.y) < 12 {
            count = last.count + 1
        }
        lastDown = (now, p, count)
        return count
    }

    private func post(_ type: CGEventType, at p: CGPoint, button: MouseButton, clicks: Int) {
        let cgButton: CGMouseButton = button == .left ? .left : .right
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: cgButton) else { return }
        if clicks > 0 { event.setIntegerValueField(.mouseEventClickState, value: Int64(clicks)) }
        event.post(tap: .cghidEventTap)
    }

    private static func keyCode(_ key: SpecialKey) -> CGKeyCode {
        switch key {
        case .returnKey: return 36
        case .tab: return 48
        case .delete: return 51
        case .escape: return 53
        case .left: return 123
        case .right: return 124
        case .down: return 125
        case .up: return 126
        }
    }
}

extension InputInjector {
    /// Mac virtual key codes (ANSI layout) for `KeyNames`.
    static let keyCodes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
        "return": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43,
        "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50, "delete": 51,
        "escape": 53, "left": 123, "right": 124, "down": 125, "up": 126,
    ]
}

private extension String.UTF16View {
    func chunked(_ size: Int) -> [[UniChar]] {
        let all = Array(self)
        return stride(from: 0, to: all.count, by: size).map { Array(all[$0..<Swift.min($0 + size, all.count)]) }
    }
}
