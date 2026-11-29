import Foundation

public enum LayoutPreference: String, Codable, CaseIterable, Sendable {
    case automatic, single, split, span, laptop
}

public struct PaneFrame: Equatable, Sendable {
    public var id: Int
    /// Position and size in the phone's points, top-left origin.
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(id: Int, x: Double, y: Double, width: Double, height: Double) {
        self.id = id
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct PaneLayout: Equatable, Sendable {
    public var posture: Posture
    public var frames: [PaneFrame]
    /// Where the on-screen keyboard and trackpad go in laptop posture.
    public var keyboard: PaneFrame?
    /// In laptop posture, the strip between the window and the keyboard with a button per Mac window.
    public var appBar: PaneFrame?

    public init(posture: Posture, frames: [PaneFrame], keyboard: PaneFrame? = nil, appBar: PaneFrame? = nil) {
        self.posture = posture
        self.frames = frames
        self.keyboard = keyboard
        self.appBar = appBar
    }

    /// The app bar's height: a share of the bottom half, within these bounds (points).
    public static let appBarShare = 0.13
    public static let appBarHeight = 36.0...52.0

    /// A display counts as unfolded when its short side is at least this many points and it is
    /// close to square. Folded phones and the cover screen are tall and narrow, so they never match.
    public static let unfoldedMinShortSide = 600.0
    public static let unfoldedAspect = 0.7...1.45

    public static func isUnfolded(width: Double, height: Double) -> Bool {
        guard width > 0, height > 0 else { return false }
        return min(width, height) >= unfoldedMinShortSide && unfoldedAspect.contains(width / height)
    }

    /// Splits the container into panes. `hingeWidth` is a gap in points left empty between the
    /// two halves (zero for a seamless fold).
    public static func make(width: Double, height: Double, preference: LayoutPreference, hingeWidth: Double = 0) -> PaneLayout {
        let unfolded = isUnfolded(width: width, height: height)
        let posture: Posture
        switch preference {
        case .automatic: posture = unfolded ? .split : .single
        case .single: posture = .single
        case .split: posture = .split
        case .span: posture = unfolded ? .span : .single
        // Laptop needs the big screen: on a folded phone's narrow cover screen, half of it is too
        // small for a window, so it shows one window full screen until the phone is opened again.
        case .laptop: posture = min(width, height) >= unfoldedMinShortSide ? .laptop : .single
        }

        let full = PaneFrame(id: 0, x: 0, y: 0, width: width, height: height)
        if posture == .laptop {
            // Like a half-open laptop: the window above the fold, keys below it. The app bar comes
            // out of the keyboard's half, so the window keeps its size.
            let half = (height - hingeWidth) / 2
            let bar = min(max(half * appBarShare, appBarHeight.lowerBound), appBarHeight.upperBound, half / 3)
            let bottom = half + hingeWidth
            return PaneLayout(posture: .laptop,
                              frames: [PaneFrame(id: 0, x: 0, y: 0, width: width, height: half)],
                              keyboard: PaneFrame(id: -1, x: 0, y: bottom + bar, width: width, height: half - bar),
                              appBar: PaneFrame(id: -2, x: 0, y: bottom, width: width, height: bar))
        }
        guard posture == .split else { return PaneLayout(posture: posture, frames: [full]) }

        // Split across the long side so each half keeps a usable shape.
        if width >= height {
            let half = (width - hingeWidth) / 2
            return PaneLayout(posture: .split, frames: [
                PaneFrame(id: 0, x: 0, y: 0, width: half, height: height),
                PaneFrame(id: 1, x: half + hingeWidth, y: 0, width: half, height: height),
            ])
        } else {
            let half = (height - hingeWidth) / 2
            return PaneLayout(posture: .split, frames: [
                PaneFrame(id: 0, x: 0, y: 0, width: width, height: half),
                PaneFrame(id: 1, x: 0, y: half + hingeWidth, width: width, height: half),
            ])
        }
    }

    /// While typing with the system keyboard (any layout but laptop): one window on top, no taller
    /// than the top half, and the app bar filling everything from under it down to the keyboard, so
    /// no space is left empty. `keyboardHeight` is how much of the bottom the keyboard covers; the
    /// window only gets shorter when the keyboard reaches past the bar's minimum height below the fold.
    public static func typing(width: Double, height: Double, keyboardHeight: Double, hingeWidth: Double = 0) -> PaneLayout {
        let keyboardTop = height - min(max(0, keyboardHeight.isFinite ? keyboardHeight : 0), height)
        let half = (height - hingeWidth) / 2
        let minBar = appBarHeight.lowerBound
        let paneHeight = max(2, min(half, keyboardTop - minBar - hingeWidth))
        let barY = paneHeight + hingeWidth
        return PaneLayout(posture: .laptop,
                          frames: [PaneFrame(id: 0, x: 0, y: 0, width: width, height: paneHeight)],
                          appBar: PaneFrame(id: -2, x: 0, y: barY, width: width, height: max(minBar, keyboardTop - barY)))
    }

    public func paneInfos(scale: Double, maxFPS: Int, fill: Bool = false) -> [PaneInfo] {
        frames.map { f in
            PaneInfo(
                id: f.id,
                pixelWidth: Self.evenPixels(f.width * scale),
                pixelHeight: Self.evenPixels(f.height * scale),
                pointWidth: f.width,
                pointHeight: f.height,
                maxFPS: maxFPS,
                fill: fill
            )
        }
    }

    /// Video encoders want even dimensions.
    static func evenPixels(_ value: Double) -> Int {
        max(2, Int(value.rounded(.down)) & ~1)
    }
}
