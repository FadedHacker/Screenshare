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

    /// `paneSize` is the pane's pixel size, which is the video's size.
    func handle(_ kind: InputKind, window: WindowControl, paneSize: CGSize) {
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

        case .text(let text):
            for chunk in text.utf16.chunked(20) {
                for down in [true, false] {
                    let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                    event?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                    event?.post(tap: .cghidEventTap)
                }
            }

        case .key(let key):
            for down in [true, false] {
                CGEvent(keyboardEventSource: source, virtualKey: Self.keyCode(key), keyDown: down)?.post(tap: .cghidEventTap)
            }
        }
    }

    // MARK: - Private

    /// Maps a normalized pane position to a global screen point. The window sits aspect-fit
    /// inside the video, so letterbox bars are skipped.
    private func point(_ x: Double, _ y: Double, _ paneSize: CGSize) -> CGPoint? {
        guard let frame = gestureFrame else { return nil }
        let fit = StreamTuning.aspectFitRect(content: (Double(frame.width), Double(frame.height)),
                                             in: (Double(paneSize.width), Double(paneSize.height)))
        let u = (x * Double(paneSize.width) - fit.x) / fit.width
        let v = (y * Double(paneSize.height) - fit.y) / fit.height
        let cu = min(max(u, 0), 1)
        let cv = min(max(v, 0), 1)
        return CGPoint(x: frame.minX + cu * frame.width, y: frame.minY + cv * frame.height)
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

private extension String.UTF16View {
    func chunked(_ size: Int) -> [[UniChar]] {
        let all = Array(self)
        return stride(from: 0, to: all.count, by: size).map { Array(all[$0..<Swift.min($0 + size, all.count)]) }
    }
}
