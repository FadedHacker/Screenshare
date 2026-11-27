import Foundation

public enum StreamTuning {
    /// Bits per pixel per frame. Screen content is mostly static, so the encoder rarely spends it
    /// all, but bursts (scrolling) need the headroom to keep text crisp.
    public static let bitsPerPixel = 0.1
    public static let minBitrate = 4_000_000
    public static let maxBitrate = 60_000_000

    public static func bitrate(pixelWidth: Int, pixelHeight: Int, fps: Int) -> Int {
        let raw = Double(pixelWidth * pixelHeight * fps) * bitsPerPixel
        return min(maxBitrate, max(minBitrate, Int(raw)))
    }

    /// The size, in Mac points, to make a window so that, drawn at the Mac screen's `hostScale`
    /// (backingScaleFactor), it has exactly the pane's pixel size. Then the capture is 1:1 and text
    /// stays sharp instead of being upscaled. `textScale` above 1 makes the window smaller, so its
    /// text shows bigger on the phone (at the cost of some upscaling).
    public static func windowSize(for pane: PaneInfo, textScale: Double, hostScale: Double) -> (width: Double, height: Double) {
        let scale = textScale.isFinite ? max(0.25, textScale) : 1
        let host = hostScale.isFinite && hostScale > 0 ? hostScale : 2
        return ((Double(pane.pixelWidth) / host / scale).rounded(), (Double(pane.pixelHeight) / host / scale).rounded())
    }

    /// Shrinks a size to fit inside `limit`, keeping its aspect ratio.
    public static func fit(width: Double, height: Double, within limitWidth: Double, _ limitHeight: Double) -> (width: Double, height: Double) {
        guard width > 0, height > 0 else { return (width, height) }
        let s = min(1, limitWidth / width, limitHeight / height)
        return ((width * s).rounded(.down), (height * s).rounded(.down))
    }

    /// The largest centered rect with `aspect` (width / height) that fits inside the content. Used to
    /// crop a window that couldn't take the pane's exact shape, so it still fills the pane.
    public static func centerCrop(content: (width: Double, height: Double), aspect: Double) -> (x: Double, y: Double, width: Double, height: Double) {
        guard content.width > 0, content.height > 0, aspect > 0 else { return (0, 0, content.width, content.height) }
        if content.width / content.height > aspect {
            let w = content.height * aspect
            return ((content.width - w) / 2, 0, w, content.height)
        }
        let h = content.width / aspect
        return (0, (content.height - h) / 2, content.width, h)
    }

    /// Where content of the given aspect sits when aspect-fit and centered in a container.
    public static func aspectFitRect(content: (width: Double, height: Double), in container: (width: Double, height: Double)) -> (x: Double, y: Double, width: Double, height: Double) {
        guard content.width > 0, content.height > 0 else { return (0, 0, container.width, container.height) }
        let s = min(container.width / content.width, container.height / content.height)
        let w = content.width * s
        let h = content.height * s
        return ((container.width - w) / 2, (container.height - h) / 2, w, h)
    }
}
