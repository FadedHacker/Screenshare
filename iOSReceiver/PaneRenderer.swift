import AVFoundation
import CoreMedia
import ScreenshareKit
import UIKit

/// Decodes and shows one pane's video. AVSampleBufferDisplayLayer decodes in hardware and draws
/// at the screen's refresh rate; since the stream is already at the pane's pixel size, it shows 1:1.
/// Everything except `init` runs on the network queue.
final class PaneRenderer: @unchecked Sendable {
    let id: Int
    let layer = AVSampleBufferDisplayLayer()
    /// Called on the network queue when the decoder needs a fresh keyframe.
    var onNeedKeyframe: (() -> Void)?

    private var format: CMVideoFormatDescription?
    private var currentFormat: VideoFormat?
    private var waitingForKeyframe = true
    private var lastKeyframeRequest = Date.distantPast

    init(id: Int) {
        self.id = id
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
    }

    func setFormat(_ new: VideoFormat) {
        guard new != currentFormat else { return }
        if let currentFormat, currentFormat.width != new.width || currentFormat.height != new.height {
            layer.sampleBufferRenderer.flush()
        }
        currentFormat = new
        format = Self.makeDescription(new)
    }

    func enqueue(_ frame: VideoFrame) {
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            waitingForKeyframe = true
        }
        if waitingForKeyframe && !frame.isKeyframe {
            requestKeyframe()
            return
        }
        guard let format, let sample = Self.makeSample(frame.data, format: format) else { return }
        renderer.enqueue(sample)
        if frame.isKeyframe { waitingForKeyframe = false }
    }

    func clear() {
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        format = nil
        currentFormat = nil
        waitingForKeyframe = true
    }

    private func requestKeyframe() {
        let now = Date()
        guard now.timeIntervalSince(lastKeyframeRequest) > 0.5 else { return }
        lastKeyframeRequest = now
        onNeedKeyframe?()
    }

    // MARK: - CoreMedia

    private static func makeDescription(_ f: VideoFormat) -> CMVideoFormatDescription? {
        guard !f.parameterSets.isEmpty else { return nil }
        let buffers = f.parameterSets.map { data -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, data.count))
            data.copyBytes(to: p, count: data.count)
            return p
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers = buffers.map { UnsafePointer($0) }
        let sizes = f.parameterSets.map(\.count)

        var desc: CMFormatDescription?
        let status: OSStatus
        switch f.codec {
        case .hevc:
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &desc)
        case .h264:
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &desc)
        }
        return status == noErr ? desc : nil
    }

    private static func makeSample(_ data: Data, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        guard !data.isEmpty else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: data.count, flags: 0, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let copied = data.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count)
        }
        guard copied == noErr else { return nil }

        var sample: CMSampleBuffer?
        var size = data.count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return nil }

        // No clock to sync to: show each frame as soon as it's decoded.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}
