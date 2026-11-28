import Foundation

/// Bump when the wire format changes. 3: `scroll` can carry the finger position.
/// 4: TLS-PSK on every connection, pairing with a code, and the `auth`/`paired` messages.
/// 5: pairing by numeric comparison (X25519, commit-reveal, a 6-digit code shown on both screens) and
/// the `pair*` messages; `paired` and `Auth.pairing` are gone (see Framing.swift).
/// 6: switching windows from the phone: `windowList`, `appIcon`, `requestWindowList`, `showWindow`.
/// 7: opening apps from the phone: `requestApps`, `appCatalog`, `launchApp`.
/// 8: closing from the phone: `closeWindow`, `quitApp`.
public let protocolVersion = 8
public let bonjourServiceType = "_screenshare._tcp"

/// How the phone's screen is divided. `split` shows two windows, one per half of an unfolded
/// display; `span` shows one window across the whole unfolded display; `laptop` shows one window
/// on the top half and a keyboard and trackpad on the bottom half.
public enum Posture: String, Codable, Sendable {
    case single, split, span, laptop
}

/// One area of the phone that shows one Mac window. Sizes are what the phone will draw at
/// 1:1, so the sender captures and encodes at exactly this resolution.
public struct PaneInfo: Codable, Hashable, Sendable {
    public var id: Int
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var pointWidth: Double
    public var pointHeight: Double
    public var maxFPS: Int
    /// Fill the pane completely: if the window can't take the pane's exact shape, crop its edges
    /// instead of showing bars.
    public var fill: Bool

    public init(id: Int, pixelWidth: Int, pixelHeight: Int, pointWidth: Double, pointHeight: Double, maxFPS: Int, fill: Bool = false) {
        self.id = id
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.pointWidth = pointWidth
        self.pointHeight = pointHeight
        self.maxFPS = maxFPS
        self.fill = fill
    }
}

public struct Hello: Codable, Equatable, Sendable {
    public var protocolVersion: Int
    public var deviceName: String
    public var posture: Posture
    public var panes: [PaneInfo]

    public init(protocolVersion: Int = ScreenshareKit.protocolVersion, deviceName: String, posture: Posture, panes: [PaneInfo]) {
        self.protocolVersion = protocolVersion
        self.deviceName = deviceName
        self.posture = posture
        self.panes = panes
    }
}

public enum MouseButton: String, Codable, Hashable, CaseIterable, Sendable {
    case left, right
}

public enum SpecialKey: String, Codable, Sendable {
    case returnKey, delete, tab, escape, left, right, up, down
}

public enum KeyModifier: String, Codable, CaseIterable, Sendable {
    case shift, control, option, command
}

/// Physical keys on the on-screen laptop keyboard, named by their unshifted character on a US
/// layout. Senders map these to their own key codes.
public enum KeyNames {
    public static let named = ["space", "return", "delete", "tab", "escape", "left", "right", "up", "down"]
    public static let characters = Array("abcdefghijklmnopqrstuvwxyz0123456789`-=[]\\;',./").map(String.init)
}

/// Pointer positions are normalized to 0...1 across the pane's video, top-left origin.
/// Scroll deltas are finger travel in phone points, top-left origin (positive dy = finger moved down).
/// A scroll's optional `x`/`y` is where the fingers are (normalized like pointer positions); without
/// it, the sender scrolls wherever its cursor is in the window (the laptop trackpad).
public enum InputKind: Codable, Equatable, Sendable {
    case pointerMove(x: Double, y: Double)
    case pointerDown(x: Double, y: Double, button: MouseButton)
    case pointerUp(x: Double, y: Double, button: MouseButton)
    case scroll(dx: Double, dy: Double, x: Double? = nil, y: Double? = nil)
    case text(String)
    case key(SpecialKey)
    /// A key with modifiers held, e.g. ⌘C. `key` is one of `KeyNames`.
    case keyPress(key: String, modifiers: [KeyModifier])
    /// Trackpad: move the cursor relative to where it is, in phone points.
    case pointerDelta(dx: Double, dy: Double)
    /// Trackpad: press or release a button wherever the cursor is.
    case button(MouseButton, down: Bool)
}

public struct InputEvent: Codable, Equatable, Sendable {
    public var paneID: Int
    public var kind: InputKind

    public init(paneID: Int, kind: InputKind) {
        self.paneID = paneID
        self.kind = kind
    }
}

/// Sender → receiver, the first message on a connection to a paired phone: which Mac this is, and
/// proof that it holds its long-term key on this exact connection (see `PairingCrypto.proof`).
public struct Auth: Codable, Equatable, Sendable {
    public var macID: String
    public var macName: String
    public var proof: Data

    public init(macID: String, macName: String, proof: Data) {
        self.macID = macID
        self.macName = macName
        self.proof = proof
    }
}

/// Sender → receiver, the first message on a pairing connection: the Mac commits to its X25519
/// public key and nonce (`PairingCrypto.commitment`) before it sees the phone's.
public struct PairStart: Codable, Equatable, Sendable {
    public var macID: String
    public var macName: String
    public var commitment: Data

    public init(macID: String, macName: String, commitment: Data) {
        self.macID = macID
        self.macName = macName
        self.commitment = commitment
    }
}

/// Receiver → sender, answering `pairStart`: the phone's X25519 public key and nonce.
public struct PairKey: Codable, Equatable, Sendable {
    public var phoneID: String
    public var phoneName: String
    public var publicKey: Data
    public var nonce: Data

    public init(phoneID: String, phoneName: String, publicKey: Data, nonce: Data) {
        self.phoneID = phoneID
        self.phoneName = phoneName
        self.publicKey = publicKey
        self.nonce = nonce
    }
}

/// One Mac window the phone can switch to (see `ControlMessage.windowList`).
public struct SharedWindow: Codable, Hashable, Sendable {
    /// The sender's window ID (`CGWindowID` on the Mac).
    public var id: UInt32
    /// The app's name, e.g. "Safari".
    public var app: String
    /// Stable ID of the app (its bundle ID on the Mac). `appIcon` is keyed by it.
    public var appID: String
    public var title: String
    /// The pane this window is shown on right now, if any.
    public var pane: Int?

    public init(id: UInt32, app: String, appID: String, title: String, pane: Int? = nil) {
        self.id = id
        self.app = app
        self.appID = appID
        self.title = title
        self.pane = pane
    }
}

/// An app installed on the Mac that the phone can open (see `ControlMessage.appCatalog`).
public struct LaunchableApp: Codable, Hashable, Sendable {
    /// Its bundle ID; `appIcon` and `launchApp` use it.
    public var appID: String
    public var name: String

    public init(appID: String, name: String) {
        self.appID = appID
        self.name = name
    }
}

public enum ControlMessage: Codable, Equatable, Sendable {
    /// Sender → receiver, first message on a connection to a paired phone.
    case auth(Auth)
    /// Pairing (see `PairingSession`). Sender → receiver: commit, then reveal.
    case pairStart(PairStart)
    /// Receiver → sender.
    case pairKey(PairKey)
    /// Sender → receiver: the key and nonce the commitment was for.
    case pairReveal(publicKey: Data, nonce: Data)
    /// Either way: this side's user tapped Match (a key-confirmation tag).
    case pairConfirm(tag: Data)
    /// Either way: this side's user tapped Doesn't match, or a check failed. Pairing is over.
    case pairReject
    /// Receiver → sender, once the sender is authenticated.
    case hello(Hello)
    /// Receiver → sender, whenever the phone folds, unfolds or rotates.
    case layout(posture: Posture, panes: [PaneInfo])
    /// Sender → receiver.
    case streamStarted(paneID: Int, title: String)
    case streamStopped(paneID: Int)
    /// Receiver → sender.
    case input(InputEvent)
    case requestKeyframe(paneID: Int)
    /// Sender → receiver: the windows the phone can switch to, in a stable order. Sent after
    /// `hello` and whenever the list or which window is on which pane changes.
    case windowList([SharedWindow])
    /// Sender → receiver: a PNG of an app's icon (`WindowSwitcher.iconPixels` square), once per
    /// app per connection, before or after the first `windowList` that names it.
    case appIcon(appID: String, png: Data)
    /// Receiver → sender: send a fresh `windowList` now (the switcher came on screen).
    case requestWindowList
    /// Receiver → sender: show this window (an ID from `windowList`) on this pane, and bring it to
    /// the front so typing goes to it.
    case showWindow(paneID: Int, windowID: UInt32)
    /// Receiver → sender: send `appCatalog` (the user wants to open an app).
    case requestApps
    /// Sender → receiver: the apps installed on the Mac, sorted by name, with `appIcon`s for them.
    case appCatalog([LaunchableApp])
    /// Receiver → sender: open this app (an `appID` from `appCatalog`) and show its window on this pane.
    case launchApp(paneID: Int, appID: String)
    /// Receiver → sender: close this window (an ID from `windowList`), like its close button.
    case closeWindow(windowID: UInt32)
    /// Receiver → sender: quit this app (one with a window in `windowList`), like ⌘Q.
    case quitApp(appID: String)

    /// One of the pairing messages.
    public var isPairing: Bool {
        switch self {
        case .pairStart, .pairKey, .pairReveal, .pairConfirm, .pairReject: return true
        case .auth, .hello, .layout, .streamStarted, .streamStopped, .input, .requestKeyframe,
             .windowList, .appIcon, .requestWindowList, .showWindow, .requestApps, .appCatalog, .launchApp,
             .closeWindow, .quitApp: return false
        }
    }
}

public enum VideoCodec: UInt8, Sendable {
    case h264 = 1
    case hevc = 2
}

/// Parameter sets (SPS/PPS, plus VPS for HEVC) the decoder needs. Sent before every keyframe.
public struct VideoFormat: Equatable, Sendable {
    public var paneID: Int
    public var codec: VideoCodec
    public var width: Int
    public var height: Int
    public var parameterSets: [Data]

    public init(paneID: Int, codec: VideoCodec, width: Int, height: Int, parameterSets: [Data]) {
        self.paneID = paneID
        self.codec = codec
        self.width = width
        self.height = height
        self.parameterSets = parameterSets
    }
}

/// One encoded frame in AVCC/HVCC layout (NAL units with 4-byte big-endian length prefixes).
public struct VideoFrame: Equatable, Sendable {
    public var paneID: Int
    public var isKeyframe: Bool
    public var timestampMicros: UInt64
    public var data: Data

    public init(paneID: Int, isKeyframe: Bool, timestampMicros: UInt64, data: Data) {
        self.paneID = paneID
        self.isKeyframe = isKeyframe
        self.timestampMicros = timestampMicros
        self.data = data
    }
}

public enum Packet: Equatable, Sendable {
    case control(ControlMessage)
    case videoFormat(VideoFormat)
    case videoFrame(VideoFrame)
}
