import ScreenshareKit
import SwiftUI
import UIKit

/// Shows one pane's video and turns touches into Mac input:
/// tap = click, drag = click-drag, long press = right click, two-finger drag = scroll,
/// pinch = zoom in on the phone (two-finger double tap resets).
final class PaneTouchView: UIView {
    var onInput: ((InputKind) -> Void)?

    private let content = UIView()
    private var videoLayer: CALayer?
    /// Show the video turned a quarter turn clockwise (a landscape window on the folded cover
    /// screen: turn the phone so its top points left). Touches map back through the rotation.
    var sideways = false {
        didSet {
            guard sideways != oldValue else { return }
            zoom = 1
            offset = .zero
            setNeedsLayout()
        }
    }
    private var zoom: CGFloat = 1
    private var offset = CGPoint.zero
    private var lastPinchCenter = CGPoint.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        isMultipleTouchEnabled = true
        addSubview(content)

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(longPressed))
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged))
        drag.maximumNumberOfTouches = 1
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled))
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2
        scroll.allowedScrollTypesMask = .all // trackpad and mouse wheel on iPad-style pointers
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched))
        let resetZoom = UITapGestureRecognizer(target: self, action: #selector(resetZoomTapped))
        resetZoom.numberOfTouchesRequired = 2
        resetZoom.numberOfTapsRequired = 2
        [tap, longPress, drag, scroll, pinch, resetZoom].forEach(addGestureRecognizer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func attach(_ layer: CALayer) {
        guard layer !== videoLayer else { return }
        videoLayer?.removeFromSuperlayer()
        content.layer.addSublayer(layer)
        videoLayer = layer
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        content.transform = .identity
        if sideways {
            // The content keeps the window's landscape shape; the rotation stands it in the view.
            content.bounds = CGRect(x: 0, y: 0, width: bounds.height, height: bounds.width)
            content.center = CGPoint(x: bounds.midX, y: bounds.midY)
        } else {
            content.frame = bounds
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer?.frame = content.bounds
        CATransaction.commit()
        clampOffset()
        applyZoom()
    }

    // MARK: - Gestures

    /// Normalized 0...1 position in the video, accounting for zoom.
    private func position(_ g: UIGestureRecognizer) -> (Double, Double) {
        position(g.location(in: content))
    }

    private func position(_ p: CGPoint) -> (Double, Double) {
        let b = content.bounds
        guard b.width > 0, b.height > 0 else { return (0, 0) }
        return (Double(min(max(p.x / b.width, 0), 1)), Double(min(max(p.y / b.height, 0), 1)))
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        let (x, y) = position(g)
        onInput?(.pointerDown(x: x, y: y, button: .left))
        onInput?(.pointerUp(x: x, y: y, button: .left))
    }

    @objc private func longPressed(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began else { return }
        let (x, y) = position(g)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        onInput?(.pointerDown(x: x, y: y, button: .right))
        onInput?(.pointerUp(x: x, y: y, button: .right))
    }

    @objc private func dragged(_ g: UIPanGestureRecognizer) {
        let (x, y) = position(g)
        switch g.state {
        case .began:
            // Press where the finger first touched, not where the pan was recognized.
            let t = g.translation(in: content)
            let start = g.location(in: content)
            let (sx, sy) = position(CGPoint(x: start.x - t.x, y: start.y - t.y))
            onInput?(.pointerDown(x: sx, y: sy, button: .left))
            onInput?(.pointerMove(x: x, y: y))
        case .changed:
            onInput?(.pointerMove(x: x, y: y))
        case .ended, .cancelled, .failed:
            onInput?(.pointerUp(x: x, y: y, button: .left))
        default:
            break
        }
    }

    @objc private func scrolled(_ g: UIPanGestureRecognizer) {
        guard g.state == .changed else { return }
        // Finger travel in the window's own terms: measuring in `content` undoes the local zoom
        // and the sideways rotation. The position tells the Mac which part of the window to scroll.
        let t = g.translation(in: content)
        g.setTranslation(.zero, in: content)
        let (x, y) = position(g)
        onInput?(.scroll(dx: Double(t.x), dy: Double(t.y), x: x, y: y))
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        guard !sideways else { return } // Zoom is for the upright view only.
        let center = g.location(in: self)
        switch g.state {
        case .began:
            lastPinchCenter = center
        case .changed:
            let newZoom = min(max(zoom * g.scale, 1), 4)
            g.scale = 1
            // Keep the point under the fingers fixed, and follow the fingers as they move.
            offset.x = center.x - (lastPinchCenter.x - offset.x) * (newZoom / zoom)
            offset.y = center.y - (lastPinchCenter.y - offset.y) * (newZoom / zoom)
            zoom = newZoom
            lastPinchCenter = center
            clampOffset()
            applyZoom()
        default:
            break
        }
    }

    @objc private func resetZoomTapped() {
        zoom = 1
        offset = .zero
        UIView.animate(withDuration: 0.2) { self.applyZoom() }
    }

    // MARK: - Zoom

    private func clampOffset() {
        guard !sideways else { offset = .zero; return }
        offset.x = min(0, max(bounds.width * (1 - zoom), offset.x))
        offset.y = min(0, max(bounds.height * (1 - zoom), offset.y))
    }

    /// Shows content point p at offset + zoom * p. UIView transforms pivot on the center, hence the correction.
    private func applyZoom() {
        if sideways {
            content.transform = CGAffineTransform(rotationAngle: .pi / 2)
            return
        }
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        content.transform = CGAffineTransform(translationX: offset.x + c.x * (zoom - 1), y: offset.y + c.y * (zoom - 1))
            .scaledBy(x: zoom, y: zoom)
    }
}

struct PaneVideo: UIViewRepresentable {
    let renderer: PaneRenderer
    var sideways = false
    let onInput: (InputKind) -> Void

    func makeUIView(context: Context) -> PaneTouchView {
        let view = PaneTouchView()
        view.attach(renderer.layer)
        view.onInput = onInput
        view.sideways = sideways
        return view
    }

    func updateUIView(_ view: PaneTouchView, context: Context) {
        view.attach(renderer.layer)
        view.onInput = onInput
        view.sideways = sideways
    }
}

/// The window a SwiftUI view is in, kept up to date by `KeyCatcher`. On a phone with two screens
/// the app moves between windows' screens, so screen facts (keyboard position, refresh rate) are
/// read from this window rather than from global app state.
final class WindowBox {
    weak var window: UIWindow?
}

/// Invisible view that owns the software keyboard and forwards typing to the Mac.
final class KeyCatcherView: UIView, UIKeyInput {
    var onInput: ((InputKind) -> Void)?
    var windowBox: WindowBox?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        windowBox?.window = window
    }

    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var keyboardType: UIKeyboardType = .asciiCapable
    var inlinePredictionType: UITextInlinePredictionType = .no

    override init(frame: CGRect) {
        super.init(frame: frame)
        // No shortcuts bar (undo / redo / paste) on top of the keyboard. On a large screen it's
        // otherwise an empty strip above the keys, which leaves a gap under the app row.
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
        inputAssistantItem.allowsHidingShortcuts = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func insertText(_ text: String) {
        switch text {
        case "\n": onInput?(.key(.returnKey))
        case "\t": onInput?(.key(.tab))
        // The Mac keeps at most this much of one event, and drops a phone that sends an oversized packet.
        default: onInput?(.text(String(text.prefix(InputSanitizer.maxTextLength))))
        }
    }

    func deleteBackward() {
        onInput?(.key(.delete))
    }

    // Arrow keys and Escape from a hardware keyboard.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            let special: SpecialKey?
            switch key.keyCode {
            case .keyboardLeftArrow: special = .left
            case .keyboardRightArrow: special = .right
            case .keyboardUpArrow: special = .up
            case .keyboardDownArrow: special = .down
            case .keyboardEscape: special = .escape
            default: special = nil
            }
            if let special {
                onInput?(.key(special))
                handled = true
            }
        }
        if !handled { super.pressesBegan(presses, with: event) }
    }
}

struct KeyCatcher: UIViewRepresentable {
    @Binding var isActive: Bool
    /// Filled with the window this view is in.
    var windowBox: WindowBox?
    let onInput: (InputKind) -> Void

    func makeUIView(context: Context) -> KeyCatcherView {
        let view = KeyCatcherView()
        view.onInput = onInput
        view.windowBox = windowBox
        return view
    }

    func updateUIView(_ view: KeyCatcherView, context: Context) {
        view.onInput = onInput
        view.windowBox = windowBox
        windowBox?.window = view.window
        DispatchQueue.main.async {
            if isActive, !view.isFirstResponder {
                if !view.becomeFirstResponder() { isActive = false }
            } else if !isActive, view.isFirstResponder {
                view.resignFirstResponder()
            }
        }
    }
}
