import CoreMedia
import Foundation
import ScreenCaptureKit
import ScreenshareKit

/// Captures one window at a pane's exact pixel size and feeds it to an encoder.
final class WindowStreamer: NSObject, SCStreamOutput, SCStreamDelegate {
    let pane: PaneInfo
    let window: SCWindow
    let fps: Int
    /// Part of the window to capture, in window points (fill mode); nil captures all of it.
    private(set) var crop: CGRect?

    /// Called on the capture queue.
    var onPacket: ((Packet) -> Void)?
    /// Asked before each encode; return true to skip the frame (network backed up).
    var isCongested: () -> Bool = { false }
    var onStop: ((Error?) -> Void)?

    private let queue = DispatchQueue(label: "capture.pane", qos: .userInteractive)
    private var stream: SCStream?
    private var config = SCStreamConfiguration()
    private var encoder: VideoEncoder?
    private var lastBuffer: CVPixelBuffer?
    private var lastFrameAt = Date.distantPast
    private var refined = true
    private var wantKeyframe = true
    private var refineTimer: DispatchSourceTimer?

    /// After motion stops, the last frame is encoded once more so the encoder can sharpen it.
    private static let refineDelay: TimeInterval = 0.25

    init(window: SCWindow, pane: PaneInfo, fps: Int, crop: CGRect?) {
        self.window = window
        self.pane = pane
        self.fps = min(fps, pane.maxFPS)
        self.crop = crop
    }

    func start() async throws {
        guard let encoder = VideoEncoder(paneID: pane.id, width: pane.pixelWidth, height: pane.pixelHeight, fps: fps) else {
            throw NSError(domain: "Screenshare", code: 1, userInfo: [NSLocalizedDescriptionKey: "No hardware video encoder available"])
        }
        encoder.onOutput = { [weak self] format, frame in
            guard let self else { return }
            if let format { self.onPacket?(.videoFormat(format)) }
            self.onPacket?(.videoFrame(frame))
        }
        self.encoder = encoder

        config.width = pane.pixelWidth
        config.height = pane.pixelHeight
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.colorSpaceName = CGColorSpace.sRGB
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.captureResolution = .best
        config.showsCursor = true
        config.queueDepth = 5
        config.backgroundColor = .black
        if let crop { config.sourceRect = crop }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
        startRefineTimer()
    }

    func stop() {
        refineTimer?.cancel()
        refineTimer = nil
        let stream = self.stream
        self.stream = nil
        Task { try? await stream?.stopCapture() }
    }

    /// The window changed size: capture a new part of it.
    func updateCrop(_ crop: CGRect?) {
        self.crop = crop
        config.sourceRect = crop ?? .null
        stream?.updateConfiguration(config) { _ in }
    }

    func requestKeyframe() {
        queue.async {
            self.wantKeyframe = true
            // Static windows produce no new frames, so re-send the last one.
            if let buffer = self.lastBuffer { self.encode(buffer) }
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, isComplete(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastBuffer = pixelBuffer
        lastFrameAt = Date()
        refined = false
        encode(pixelBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStop?(error)
    }

    // MARK: - Private

    private func encode(_ buffer: CVPixelBuffer) {
        if isCongested() && !wantKeyframe { return }
        let key = wantKeyframe
        wantKeyframe = false
        encoder?.encode(buffer, time: CMClockGetTime(CMClockGetHostTimeClock()), keyframe: key)
    }

    private func startRefineTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler { [weak self] in
            guard let self, !self.refined, let buffer = self.lastBuffer,
                  Date().timeIntervalSince(self.lastFrameAt) > Self.refineDelay else { return }
            self.refined = true
            self.encode(buffer)
        }
        timer.resume()
        refineTimer = timer
    }

    private func isComplete(_ sample: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { return false }
        return status == .complete
    }
}
