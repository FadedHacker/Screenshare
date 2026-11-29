import AppKit
import CoreImage
import ScreenshareKit

/// Optional diagnostics, turned on from the menu (Save Debug Info). Writes what the Mac does with
/// each layout and window to ~/Library/Logs/Screenshare/debug.log, and every few seconds a PNG of
/// the frame it's sending for each pane (pane-0.png, pane-1.png), so a layout problem can be checked
/// on the Mac without screenshots from the phone. Nothing is written while it's off.
enum DebugLog {
    static let defaultsKey = "debugLog"
    static var isOn: Bool { UserDefaults.standard.bool(forKey: defaultsKey) }

    static let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Screenshare", isDirectory: true)
    static var file: URL { folder.appendingPathComponent("debug.log") }

    /// How often each pane's frame is saved.
    static let snapshotInterval: TimeInterval = 2
    /// The log starts over (keeping one old copy) past this size.
    private static let maxBytes = 2_000_000
    private static let queue = DispatchQueue(label: "debug.log", qos: .utility)
    private static let context = CIContext()
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func log(_ message: @autoclosure () -> String) {
        guard isOn else { return }
        let text = message()
        let date = Date()
        queue.async { append("\(formatter.string(from: date)) \(text)\n") }
    }

    /// Saves the frame being sent for a pane (replacing the previous one).
    static func snapshot(_ buffer: CVPixelBuffer, pane: Int) {
        guard isOn else { return }
        queue.async {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("pane-\(pane).png")
            let image = CIImage(cvPixelBuffer: buffer)
            try? context.writePNGRepresentation(of: image, to: url, format: .RGBA8,
                                                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
    }

    static func describe(_ pane: PaneInfo) -> String {
        "pane \(pane.id): \(pane.pixelWidth)x\(pane.pixelHeight) px, \(fmt(pane.pointWidth))x\(fmt(pane.pointHeight)) pt"
            + (pane.fill ? ", fill" : "") + ", \(pane.maxFPS) fps"
    }

    static func describe(_ rect: CGRect?) -> String {
        guard let r = rect else { return "none" }
        return "(\(fmt(r.minX)), \(fmt(r.minY))) \(fmt(r.width))x\(fmt(r.height))"
    }

    static func fmt(_ value: Double) -> String { String(format: "%.1f", value) }
    static func fmt(_ value: CGFloat) -> String { fmt(Double(value)) }

    private static func append(_ line: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? Int, size > maxBytes {
            let old = folder.appendingPathComponent("debug.old.log")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: file, to: old)
        }
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: file)
        }
    }
}
