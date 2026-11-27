import Foundation

public let protocolVersion = 1
public let bonjourServiceType = "_screenshare._tcp"

/// How the phone's screen is divided. `split` shows two windows, one per half of an unfolded
/// display; `span` shows one window across the whole unfolded display.
public enum Posture: String, Codable, Sendable {
    case single, split, span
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

    public init(id: Int, pixelWidth: Int, pixelHeight: Int, pointWidth: Double, pointHeight: Double, maxFPS: Int) {
        self.id = id
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.pointWidth = pointWidth
        self.pointHeight = pointHeight
        self.maxFPS = maxFPS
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

public enum MouseButton: String, Codable, Sendable {
    case left, right
}

public enum SpecialKey: String, Codable, Sendable {
    case returnKey, delete, tab, escape, left, right, up, down
}

/// Pointer positions are normalized to 0...1 across the pane's video, top-left origin.
/// Scroll deltas are finger travel in phone points, top-left origin (positive dy = finger moved down).
public enum InputKind: Codable, Equatable, Sendable {
    case pointerMove(x: Double, y: Double)
    case pointerDown(x: Double, y: Double, button: MouseButton)
    case pointerUp(x: Double, y: Double, button: MouseButton)
    case scroll(dx: Double, dy: Double)
    case text(String)
    case key(SpecialKey)
}

public struct InputEvent: Codable, Equatable, Sendable {
    public var paneID: Int
    public var kind: InputKind

    public init(paneID: Int, kind: InputKind) {
        self.paneID = paneID
        self.kind = kind
    }
}

public enum ControlMessage: Codable, Equatable, Sendable {
    /// Receiver → sender, first message on a connection.
    case hello(Hello)
    /// Receiver → sender, whenever the phone folds, unfolds or rotates.
    case layout(posture: Posture, panes: [PaneInfo])
    /// Sender → receiver.
    case streamStarted(paneID: Int, title: String)
    case streamStopped(paneID: Int)
    /// Receiver → sender.
    case input(InputEvent)
    case requestKeyframe(paneID: Int)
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
