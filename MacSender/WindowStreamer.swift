import CoreMedia
import Foundation
import ScreenCaptureKit
import ScreenshareKit

/// Captures one window at a pane's exact pixel size and feeds it to an encoder.
/// All mutable state lives on `queue` (the capture queue); `start`, `stop`, `updateCrop` and
/// `crop` may be called from any thread. A `stop()` that comes while `start()` is still waiting
/// for ScreenCaptureKit wins: the capture is torn down as soon as it has started.
final class WindowStreamer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let pane: PaneInfo
    let window: SCWindow
    let fps: Int
    /// Part of the window to capture, in window points (fill mode); nil captures all of it.
    var crop: CGRect? { queue.sync { _crop } }
    private var _crop: CGRect?
    private var lifecycle = StreamLifecycle()

    /// Called on the capture queue.
    var onPacket: ((Packet) -> Void)?
    /// Asked before each encode; return true to skip the frame (network backed up).
    var isCongested: () -> Bool = { false }
    var onStop: ((Error?) -> Void)?

    private let queue = DispatchQueue(label: "capture.pane", qos: .userInteractive)
    // Debug log (when on): the last frame geometry logged, and when the frame was last saved.
    private var loggedFrameInfo = ""
    private var lastSnapshot = Date.distantPast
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
        self._crop = crop
    }

    func start() async throws {
        guard queue.sync(execute: { lifecycle.beginStart() }) else { return }
        guard let encoder = VideoEncoder(paneID: pane.id, width: pane.pixelWidth, height: pane.pixelHeight, fps: fps) else {
            throw NSError(domain: "Screenshare", code: 1, userInfo: [NSLocalizedDescriptionKey: "No hardware video encoder available"])
        }
        // VideoToolbox calls back on its own thread; hop to `queue`, where the state lives.
        encoder.onOutput = { [weak self] format, frame in
            guard let self else { return }
            self.queue.async {
                guard !self.lifecycle.isStopped else { return }
                if let format { self.onPacket?(.videoFormat(format)) }
                self.onPacket?(.videoFrame(frame))
            }
        }

        let config = SCStreamConfiguration()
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
        let filter = SCContentFilter(desktopIndependentWindow: window)
        // The crop is worked out from the window's frame as Accessibility reports it; keep it
        // inside the window as ScreenCaptureKit sees it, or the part past the edge shows as black.
        if let crop = queue.sync(execute: { _crop }) {
            let bounds = CGRect(origin: .zero, size: filter.contentRect.size)
            let inside = bounds.isEmpty ? crop : crop.intersection(bounds)
            config.sourceRect = inside.isEmpty ? crop : inside
        }
        DebugLog.log("capture start \(DebugLog.describe(pane)) window \(window.windowID): SCK content \(DebugLog.describe(filter.contentRect)) scale \(filter.pointPixelScale), sourceRect \(config.sourceRect.isNull ? "none" : DebugLog.describe(config.sourceRect))")
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        // Publish the stream before starting it, so a stop() during startCapture() can reach it.
        let stillWanted = queue.sync { () -> Bool in
            guard !lifecycle.isStopped else { return false }
            self.config = config
            self.encoder = encoder
            self.stream = stream
            return true
        }
        guard stillWanted else { return }
        do {
            try await stream.startCapture()
        } catch {
            // A stop() during startCapture() can make it fail; that's not an error worth showing.
            if queue.sync(execute: { lifecycle.isStopped }) { return }
            throw error
        }
        let running = queue.sync { () -> Bool in
            guard lifecycle.finishStart() else { return false }
            startRefineTimer()
            return true
        }
        // stop() ran while the capture was starting: it has started now, so stop it here.
        if !running { try? await stream.stopCapture() }
    }

    func stop() {
        let stream = queue.sync { () -> SCStream? in
            lifecycle.stop()
            refineTimer?.cancel()
            refineTimer = nil
            encoder = nil
            lastBuffer = nil
            onPacket = nil
            let stream = self.stream
            self.stream = nil
            return stream
        }
        Task { try? await stream?.stopCapture() }
    }

    /// The window changed size: capture a new part of it.
    func updateCrop(_ crop: CGRect?) {
        queue.async {
            self._crop = crop
            self.config.sourceRect = crop ?? .null
            DebugLog.log("pane \(self.pane.id) crop moved to \(DebugLog.describe(crop))")
            self.stream?.updateConfiguration(self.config) { _ in }
        }
    }

    func requestKeyframe() {
        queue.async {
            guard !self.lifecycle.isStopped else { return }
            self.wantKeyframe = true
            // Static windows produce no new frames, so re-send the last one.
            if let buffer = self.lastBuffer { self.encode(buffer) }
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !lifecycle.isStopped, type == .screen, sampleBuffer.isValid, isComplete(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastBuffer = pixelBuffer
        lastFrameAt = Date()
        if DebugLog.isOn { debugFrame(sampleBuffer, pixelBuffer) }
        refined = false
        encode(pixelBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async {
            if !self.lifecycle.isStopped { self.onStop?(error) }
        }
    }

    // MARK: - Private

    /// Logs where the window sits in the frame whenever that changes, and saves the frame now and then.
    private func debugFrame(_ sample: CMSampleBuffer, _ buffer: CVPixelBuffer) {
        if let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first {
            let rect = (info[.contentRect] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
            let text = "pane \(pane.id) frame \(CVPixelBufferGetWidth(buffer))x\(CVPixelBufferGetHeight(buffer)): window drawn at \(DebugLog.describe(rect))"
                + ", contentScale \(info[.contentScale] ?? "?"), scaleFactor \(info[.scaleFactor] ?? "?")"
            if text != loggedFrameInfo {
                loggedFrameInfo = text
                DebugLog.log(text)
            }
        }
        if lastFrameAt.timeIntervalSince(lastSnapshot) >= DebugLog.snapshotInterval {
            lastSnapshot = lastFrameAt
            DebugLog.snapshot(buffer, pane: pane.id)
        }
    }

    private func encode(_ buffer: CVPixelBuffer) {
        guard !lifecycle.isStopped else { return }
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
