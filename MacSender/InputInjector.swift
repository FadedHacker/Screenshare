import AppKit
import Carbon
import CoreGraphics
import ScreenshareKit

/// Turns phone touches into Mac mouse and keyboard events on one window.
/// Posting events needs Accessibility permission. Note: this moves the real cursor.
/// Used on the main thread only.
final class InputInjector {
    private let source = CGEventSource(stateID: .hidSystemState)
    /// Buttons pressed on the Mac and not yet released; `releaseAll()` lets go of them.
    private var held = HeldButtons()
    private var lastDown: (time: Date, point: CGPoint, count: Int)?
    /// Window frame captured at pointer-down and reused for the rest of the gesture.
    private var gestureFrame: CGRect?
    /// Window frame, refreshed now and then in case the window moved.
    private var cachedFrame: (frame: CGRect, at: Date)?
    private var crop: CGRect?
    /// Where the last pointer event on this pane landed, in global coordinates.
    private var lastPoint: CGPoint?
    /// The point the current scroll gesture scrolls at, and when its last event came.
    private var scrollAnchor: (point: CGPoint, at: Date)?
    /// Events wait here while a just-raised window comes to the front, so the first click doesn't
    /// land on the window that was covering it.
    private var pending: [() -> Void] = []
    private var isHolding = false

    /// Cursor travel per phone point of finger travel, relative to the window's size on the phone.
    private static let trackpadSpeed = 1.6
    /// How long to wait after raising a window before sending it events.
    private static let raiseDelay: TimeInterval = 0.1
    /// A pause this long between scroll events starts a new scroll gesture.
    private static let scrollGap: TimeInterval = 0.35

    /// `crop` is the part of the window being captured, in window points, when the pane is in fill
    /// mode; nil means the whole window, aspect-fit into the video.
    func handle(_ kind: InputKind, window: WindowControl, pane: PaneInfo, crop: CGRect?) {
        guard let kind = InputSanitizer.sanitize(kind) else { return }
        let paneSize = CGSize(width: pane.pixelWidth, height: pane.pixelHeight)
        self.crop = crop
        switch kind {
        case .pointerDown(let x, let y, let button):
            raiseFirst(window)
            gestureFrame = window.frame
            guard let p = point(x, y, paneSize) else { return }
            if held.contains(button) { post(upType(button), at: p, button: button, clicks: 1) }
            held.press(button)
            lastPoint = p
            let count = clickCount(at: p)
            post(downType(button), at: p, button: button, clicks: count)

        case .pointerMove(let x, let y):
            guard let p = point(x, y, paneSize) else { return }
            lastPoint = p
            postMove(to: p)

        case .pointerUp(let x, let y, let button):
            guard let p = point(x, y, paneSize) else { return }
            lastPoint = p
            post(upType(button), at: p, button: button, clicks: lastDown?.count ?? 1)
            held.release(button)
            if held.isEmpty { gestureFrame = nil }

        case .scroll(let dx, let dy, let x, let y):
            scroll(dx: dx, dy: dy, at: x.flatMap { x in y.map { (x, $0) } }, window: window, paneSize: paneSize)

        case .pointerDelta(let dx, let dy):
            guard let frame = visibleFrame(window) else { return }
            var cursor = cursorLocation ?? CGPoint(x: frame.midX, y: frame.midY)
            if !frame.contains(cursor) { cursor = CGPoint(x: frame.midX, y: frame.midY) }
            let k = Self.trackpadSpeed * Double(frame.width) / max(1, pane.pointWidth)
            let p = CGPoint(x: min(max(cursor.x + dx * k, frame.minX), frame.maxX - 1),
                            y: min(max(cursor.y + dy * k, frame.minY), frame.maxY - 1))
            lastPoint = p
            postMove(to: p)

        case .button(let button, let down):
            guard let frame = visibleFrame(window) else { return }
            var p = cursorLocation ?? CGPoint(x: frame.midX, y: frame.midY)
            if !frame.contains(p) { p = CGPoint(x: frame.midX, y: frame.midY) }
            lastPoint = p
            if down {
                raiseFirst(window)
                if held.contains(button) { post(upType(button), at: p, button: button, clicks: 1) }
                held.press(button)
                post(downType(button), at: p, button: button, clicks: clickCount(at: p))
            } else {
                post(upType(button), at: p, button: button, clicks: lastDown?.count ?? 1)
                held.release(button)
            }

        case .keyPress(let key, let modifiers):
            guard let code = keyCode(for: key) else { return }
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
            let source = self.source
            emit {
                for down in [true, false] {
                    let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
                    event?.flags = flags
                    event?.post(tap: .cghidEventTap)
                }
            }

        case .text(let text):
            bringToFront(window)
            let source = self.source
            emit {
                for chunk in text.utf16.chunked(20) {
                    for down in [true, false] {
                        let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                        event?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                        event?.post(tap: .cghidEventTap)
                    }
                }
            }

        case .key(let key):
            bringToFront(window)
            let source = self.source
            emit {
                for down in [true, false] {
                    CGEvent(keyboardEventSource: source, virtualKey: Self.keyCode(key), keyDown: down)?.post(tap: .cghidEventTap)
                }
            }
        }
    }

    /// Lets go of every button still held, e.g. when the stream stops mid-drag. Without this the
    /// Mac thinks the button is still down after a disconnect or a layout change.
    func releaseAll() {
        flush()
        let buttons = held.releaseAll()
        gestureFrame = nil
        scrollAnchor = nil
        guard !buttons.isEmpty else { return }
        let p = cursorLocation ?? lastPoint ?? .zero
        for button in buttons { post(upType(button), at: p, button: button, clicks: 1) }
    }

    // MARK: - Private

    /// Scrolls the shared window, not whatever is under the Mac's cursor: at the fingers' position
    /// when the phone sends one, else at the cursor if it's on the window, else the last point
    /// touched on this pane, else the window's center. The cursor is moved there when a scroll
    /// gesture starts, because macOS sends scroll events to the window under the cursor.
    private func scroll(dx: Double, dy: Double, at position: (Double, Double)?, window: WindowControl, paneSize: CGSize) {
        let now = Date()
        let anchor: CGPoint
        if let current = scrollAnchor, now.timeIntervalSince(current.at) < Self.scrollGap {
            anchor = current.point
        } else {
            guard let frame = cachedWindowFrame(window, maxAge: 0) else { return }
            let visible = visibleRect(frame)
            let center = CGPoint(x: visible.midX, y: visible.midY)
            if let (x, y) = position {
                anchor = map(x, y, paneSize, frame: frame)
            } else if let cursor = cursorLocation, visible.contains(cursor) {
                anchor = cursor
            } else if let last = lastPoint, visible.contains(last) {
                anchor = last
            } else {
                anchor = center
            }
            raiseFirst(window)
            if held.isEmpty, cursorLocation.map({ hypot($0.x - anchor.x, $0.y - anchor.y) > 1 }) ?? true {
                post(.mouseMoved, at: anchor, button: .left, clicks: 0)
            }
        }
        scrollAnchor = (anchor, now)
        lastPoint = anchor
        // Content follows the finger, like natural scrolling on a trackpad.
        let source = self.source
        let wheel1 = InputSanitizer.int32(dy)
        let wheel2 = InputSanitizer.int32(dx)
        emit {
            guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                      wheel1: wheel1, wheel2: wheel2, wheel3: 0) else { return }
            event.location = anchor
            event.post(tap: .cghidEventTap)
        }
    }

    private func postMove(to p: CGPoint) {
        switch held.dragging {
        case .left: post(.leftMouseDragged, at: p, button: .left, clicks: lastDown?.count ?? 1)
        case .right: post(.rightMouseDragged, at: p, button: .right, clicks: 1)
        case nil: post(.mouseMoved, at: p, button: .left, clicks: 0)
        }
    }

    private func downType(_ button: MouseButton) -> CGEventType { button == .left ? .leftMouseDown : .rightMouseDown }
    private func upType(_ button: MouseButton) -> CGEventType { button == .left ? .leftMouseUp : .rightMouseUp }

    private var cursorLocation: CGPoint? { CGEvent(source: nil)?.location }

    /// Maps a normalized pane position to a global screen point, using the gesture's window frame.
    private func point(_ x: Double, _ y: Double, _ paneSize: CGSize) -> CGPoint? {
        guard let frame = gestureFrame else { return nil }
        return map(x, y, paneSize, frame: frame)
    }

    /// Without a crop, the window sits aspect-fit inside the video, so letterbox bars are skipped.
    private func map(_ x: Double, _ y: Double, _ paneSize: CGSize, frame: CGRect) -> CGPoint {
        if let crop {
            return CGPoint(x: frame.minX + crop.minX + min(max(x, 0), 1) * crop.width,
                           y: frame.minY + crop.minY + min(max(y, 0), 1) * crop.height)
        }
        let fit = StreamTuning.aspectFitRect(content: (Double(frame.width), Double(frame.height)),
                                             in: (Double(paneSize.width), Double(paneSize.height)))
        guard fit.width > 0, fit.height > 0 else { return CGPoint(x: frame.midX, y: frame.midY) }
        let u = (x * Double(paneSize.width) - fit.x) / fit.width
        let v = (y * Double(paneSize.height) - fit.y) / fit.height
        let cu = min(max(u, 0), 1)
        let cv = min(max(v, 0), 1)
        return CGPoint(x: frame.minX + cu * frame.width, y: frame.minY + cv * frame.height)
    }

    private func cachedWindowFrame(_ window: WindowControl, maxAge: TimeInterval = 0.5) -> CGRect? {
        if let cached = cachedFrame, Date().timeIntervalSince(cached.at) < maxAge { return cached.frame }
        guard let frame = window.frame else { return nil }
        cachedFrame = (frame, Date())
        return frame
    }

    private func visibleFrame(_ window: WindowControl) -> CGRect? {
        cachedWindowFrame(window).map(visibleRect)
    }

    /// The part of the window that's on the phone.
    private func visibleRect(_ frame: CGRect) -> CGRect {
        guard let crop else { return frame }
        return crop.offsetBy(dx: frame.minX, dy: frame.minY)
    }

    /// Raises the window if it isn't in front yet, and holds the events that follow for a moment
    /// so they reach it rather than the window that was covering it.
    private func raiseFirst(_ window: WindowControl) {
        guard !window.isFrontmost else { return }
        window.raise()
        guard !isHolding else { return }
        isHolding = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.raiseDelay) { [weak self] in self?.flush() }
    }

    /// Typing goes to the frontmost app, so make sure that's the shared window's app.
    private func bringToFront(_ window: WindowControl) {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != window.pid { raiseFirst(window) }
    }

    private func emit(_ work: @escaping () -> Void) {
        if isHolding { pending.append(work) } else { work() }
    }

    private func flush() {
        isHolding = false
        let work = pending
        pending = []
        work.forEach { $0() }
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
        let source = self.source
        emit {
            let cgButton: CGMouseButton = button == .left ? .left : .right
            guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: cgButton) else { return }
            if clicks > 0 { event.setIntegerValueField(.mouseEventClickState, value: Int64(clicks)) }
            event.post(tap: .cghidEventTap)
        }
    }

    // MARK: - Keyboard layout

    private var layoutCache: (id: String, codes: [String: CGKeyCode])?

    /// The key code that types `key` on the Mac's current keyboard layout (so ⌘Z is ⌘Z on AZERTY
    /// too), falling back to the ANSI position for keys the layout doesn't have unshifted.
    private func keyCode(for key: String) -> CGKeyCode? {
        if KeyNames.characters.contains(key), let code = currentLayoutCodes()[key] { return code }
        return Self.keyCodes[key]
    }

    private func currentLayoutCodes() -> [String: CGKeyCode] {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let idPointer = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return [:] }
        let id = Unmanaged<CFString>.fromOpaque(idPointer).takeUnretainedValue() as String
        if let cache = layoutCache, cache.id == id { return cache.codes }
        let codes = Self.characterCodes(for: source)
        layoutCache = (id, codes)
        return codes
    }

    /// Unshifted character → key code for every key of a layout.
    private static func characterCodes(for source: TISInputSource) -> [String: CGKeyCode] {
        guard let dataPointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return [:] }
        let data = Unmanaged<CFData>.fromOpaque(dataPointer).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return [:] }
        var codes: [String: CGKeyCode] = [:]
        bytes.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { layout in
            for code in 0..<128 {
                var deadKeys: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                            OptionBits(1 << kUCKeyTranslateNoDeadKeysBit), &deadKeys, chars.count, &length, &chars)
                guard status == noErr, length > 0 else { continue }
                let character = String(utf16CodeUnits: chars, count: length).lowercased()
                if codes[character] == nil { codes[character] = CGKeyCode(code) }
            }
        }
        return codes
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
    /// Mac virtual key codes (ANSI positions) for `KeyNames`; the fallback when the current layout
    /// has no key for a character.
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
