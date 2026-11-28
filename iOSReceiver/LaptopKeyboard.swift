import ScreenshareKit
import SwiftUI
import UIKit

/// The bottom half in laptop mode: a Mac keyboard (with ⌘, ⌥, ⌃ so shortcuts work) and a trackpad.
struct LaptopKeyboard: View {
    let onInput: (InputKind) -> Void

    /// Modifiers apply to the next key; tapping one twice locks it until tapped again.
    @State private var held: Set<KeyModifier> = []
    @State private var locked: Set<KeyModifier> = []
    @StateObject private var dictation = Dictation()

    var body: some View {
        GeometryReader { geo in
            let gutter = geo.size.width * 0.18
            VStack(spacing: 8) {
                keys
                    .frame(height: geo.size.height * 0.62)
                    .overlay(alignment: .top) { dictationBubble }
                HStack(spacing: 0) {
                    // Voice typing sits in the space left of the trackpad.
                    micButton
                        .frame(width: gutter)
                    Trackpad(onInput: onInput)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.08)))
                    Color.clear.frame(width: gutter)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 8)
        }
        .background(Color(white: 0.09))
        .onDisappear { dictation.cancel() }
    }

    // MARK: - Voice typing

    /// Tap to talk, tap again to type what was heard on the Mac.
    private var micButton: some View {
        let listening = dictation.isActive
        return Button {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            if listening { sendDictation() } else { Task { await dictation.start() } }
        } label: {
            Image(systemName: listening ? "waveform" : "mic.fill")
                .font(.system(size: 22, weight: .semibold))
                .symbolEffect(.variableColor.iterative, isActive: dictation.state == .listening)
                .foregroundStyle(listening ? Color.white : Color.white.opacity(0.85))
                .frame(width: 58, height: 58)
                .background(listening ? Color.red : Color(white: 0.2), in: Circle())
                .shadow(color: .black.opacity(0.5), radius: 0, y: 1)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityLabel(listening ? "Stop and type" : "Voice typing")
        .accessibilityHint(listening ? "Types what you said on your Mac." : "Talk, then tap again to type it on your Mac.")
    }

    /// What's being heard, with Cancel and Type; or why voice typing can't start.
    @ViewBuilder
    private var dictationBubble: some View {
        switch dictation.state {
        case .starting, .listening:
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "mic.fill").foregroundStyle(.red).padding(.top, 2)
                Text(dictation.transcript.isEmpty ? "Listening…" : dictation.transcript)
                    .font(.system(size: 16))
                    .foregroundStyle(dictation.transcript.isEmpty ? .secondary : .primary)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    dictation.cancel()
                } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 26)).foregroundStyle(.secondary)
                }
                .accessibilityLabel("Cancel voice typing")
                Button(action: sendDictation) {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 26)).foregroundStyle(Color.accentColor)
                }
                .disabled(dictation.transcript.isEmpty)
                .accessibilityLabel("Type it on the Mac")
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        case .unavailable(let reason):
            HStack(spacing: 10) {
                Image(systemName: "mic.slash.fill").foregroundStyle(.secondary)
                Text(reason).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                Button("OK") { dictation.dismissProblem() }
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 8)
        case .idle:
            EmptyView()
        }
    }

    /// Types what was heard into the Mac window, in pieces the Mac accepts.
    private func sendDictation() {
        let text = dictation.finish()
        guard !text.isEmpty else { return }
        var rest = Substring(text)
        while !rest.isEmpty {
            onInput(.text(String(rest.prefix(InputSanitizer.maxTextLength))))
            rest = rest.dropFirst(InputSanitizer.maxTextLength)
        }
    }

    private var keys: some View {
        GeometryReader { geo in
            let spacing: CGFloat = 4
            let rowHeight = (geo.size.height - spacing * CGFloat(Self.rows.count - 1)) / CGFloat(Self.rows.count)
            VStack(spacing: spacing) {
                ForEach(Self.rows.indices, id: \.self) { r in
                    let row = Self.rows[r]
                    let units = row.reduce(0) { $0 + $1.width }
                    let unit = (geo.size.width - spacing * CGFloat(row.count - 1)) / units
                    HStack(spacing: spacing) {
                        ForEach(row.indices, id: \.self) { i in
                            keyButton(row[i])
                                .frame(width: unit * row[i].width, height: rowHeight)
                        }
                    }
                }
            }
        }
    }

    private func keyButton(_ key: Key) -> some View {
        let isHeld = key.modifier.map { held.contains($0) } ?? false
        let isLocked = key.modifier.map { locked.contains($0) } ?? false
        let shifted = held.contains(.shift)
        return Button {
            press(key)
        } label: {
            Text(shifted ? key.shiftedLabel : key.label)
                .font(.system(size: key.label.count > 1 ? 12 : 17, weight: .regular))
                .minimumScaleFactor(0.6)
                .lineLimit(1)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottom) {
                    if isLocked { Capsule().frame(width: 10, height: 2).padding(.bottom, 4) }
                }
        }
        .buttonStyle(KeyStyle(highlighted: isHeld || isLocked))
    }

    private func press(_ key: Key) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.6)
        if let modifier = key.modifier {
            if locked.contains(modifier) {
                locked.remove(modifier)
                held.remove(modifier)
            } else if held.contains(modifier) {
                locked.insert(modifier)
            } else {
                held.insert(modifier)
            }
            return
        }
        guard let name = key.name else { return }
        let modifiers = KeyModifier.allCases.filter { held.contains($0) }
        onInput(.keyPress(key: name, modifiers: modifiers))
        held = locked
    }

    // MARK: - Layout

    private struct Key {
        var name: String?
        var modifier: KeyModifier?
        var label: String
        var shiftedLabel: String
        var width: CGFloat = 1

        static func char(_ c: String, _ shifted: String? = nil) -> Key {
            Key(name: c, label: c, shiftedLabel: shifted ?? c.uppercased())
        }

        static func named(_ name: String, _ label: String, width: CGFloat) -> Key {
            Key(name: name, label: label, shiftedLabel: label, width: width)
        }

        static func mod(_ m: KeyModifier, _ label: String, width: CGFloat) -> Key {
            Key(modifier: m, label: label, shiftedLabel: label, width: width)
        }
    }

    private static func chars(_ s: String) -> [Key] { s.map { .char(String($0)) } }

    // Escape sits where Caps Lock would be. Each row adds up to 14.5 units.
    private static let rows: [[Key]] = [
        [.char("`", "~"), .char("1", "!"), .char("2", "@"), .char("3", "#"), .char("4", "$"), .char("5", "%"),
         .char("6", "^"), .char("7", "&"), .char("8", "*"), .char("9", "("), .char("0", ")"), .char("-", "_"),
         .char("=", "+"), .named("delete", "⌫", width: 1.5)],
        [Key.named("tab", "tab", width: 1.5)] + chars("qwertyuiop") + [.char("[", "{"), .char("]", "}"), .char("\\", "|")],
        [Key.named("escape", "esc", width: 1.75)] + chars("asdfghjkl") + [.char(";", ":"), .char("'", "\""), .named("return", "return", width: 1.75)],
        [Key.mod(.shift, "⇧", width: 2.25)] + chars("zxcvbnm") + [.char(",", "<"), .char(".", ">"), .char("/", "?"), .mod(.shift, "⇧", width: 2.25)],
        [.mod(.control, "⌃", width: 1.25), .mod(.option, "⌥", width: 1.25), .mod(.command, "⌘", width: 1.5),
         .named("space", "", width: 5), .mod(.command, "⌘", width: 1.5),
         .named("left", "←", width: 1), .named("down", "↓", width: 1), .named("up", "↑", width: 1), .named("right", "→", width: 1)],
    ]
}

private struct KeyStyle: ButtonStyle {
    let highlighted: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(highlighted ? Color.black : Color.white.opacity(0.92))
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(highlighted ? Color.white.opacity(0.85)
                          : Color(white: configuration.isPressed ? 0.38 : 0.2))
                    .shadow(color: .black.opacity(0.5), radius: 0, y: 1)
            )
    }
}

/// One finger moves the cursor, tap = click, two-finger tap = right click, two-finger drag =
/// scroll, and press-and-hold then move = click-drag.
private struct Trackpad: UIViewRepresentable {
    let onInput: (InputKind) -> Void

    func makeUIView(context: Context) -> TrackpadView {
        let view = TrackpadView()
        view.onInput = onInput
        return view
    }

    func updateUIView(_ view: TrackpadView, context: Context) {
        view.onInput = onInput
    }
}

final class TrackpadView: UIView {
    var onInput: ((InputKind) -> Void)?
    private var lastDragPoint = CGPoint.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0.16, alpha: 1)
        isMultipleTouchEnabled = true

        let move = UIPanGestureRecognizer(target: self, action: #selector(moved))
        move.maximumNumberOfTouches = 1
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        let rightTap = UITapGestureRecognizer(target: self, action: #selector(rightTapped))
        rightTap.numberOfTouchesRequired = 2
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled))
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2
        let drag = UILongPressGestureRecognizer(target: self, action: #selector(dragged))
        drag.minimumPressDuration = 0.3
        // No require(toFail:) between move and drag: that made every move wait for the hold to
        // fail. Whichever is recognized first wins; a still finger for 0.3 s starts a drag.
        [move, tap, rightTap, scroll, drag].forEach(addGestureRecognizer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func moved(_ g: UIPanGestureRecognizer) {
        guard g.state == .changed else { return }
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        onInput?(.pointerDelta(dx: Double(t.x), dy: Double(t.y)))
    }

    @objc private func tapped() {
        onInput?(.button(.left, down: true))
        onInput?(.button(.left, down: false))
    }

    @objc private func rightTapped() {
        onInput?(.button(.right, down: true))
        onInput?(.button(.right, down: false))
    }

    @objc private func scrolled(_ g: UIPanGestureRecognizer) {
        guard g.state == .changed else { return }
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        onInput?(.scroll(dx: Double(t.x), dy: Double(t.y)))
    }

    @objc private func dragged(_ g: UILongPressGestureRecognizer) {
        let p = g.location(in: self)
        switch g.state {
        case .began:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            lastDragPoint = p
            onInput?(.button(.left, down: true))
        case .changed:
            onInput?(.pointerDelta(dx: Double(p.x - lastDragPoint.x), dy: Double(p.y - lastDragPoint.y)))
            lastDragPoint = p
        case .ended, .cancelled, .failed:
            onInput?(.button(.left, down: false))
        default:
            break
        }
    }
}
