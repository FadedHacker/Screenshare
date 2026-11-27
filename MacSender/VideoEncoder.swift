import CoreMedia
import Foundation
import ScreenshareKit
import VideoToolbox

/// Hardware HEVC encoder (H.264 if HEVC isn't available) tuned for sharp, low-latency screen content.
final class VideoEncoder {
    let paneID: Int
    let width: Int
    let height: Int
    private(set) var codec: VideoCodec = .hevc
    private var session: VTCompressionSession?

    /// Called on VideoToolbox's thread. The format is non-nil on keyframes.
    var onOutput: ((VideoFormat?, VideoFrame) -> Void)?

    init?(paneID: Int, width: Int, height: Int, fps: Int) {
        self.paneID = paneID
        self.width = width
        self.height = height
        if let session = Self.makeSession(codec: .hevc, width: width, height: height) {
            self.session = session
            codec = .hevc
        } else if let session = Self.makeSession(codec: .h264, width: width, height: height) {
            self.session = session
            codec = .h264
        } else {
            return nil
        }
        configure(session!, fps: fps)
    }

    deinit {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
    }

    func encode(_ pixelBuffer: CVPixelBuffer, time: CMTime, keyframe: Bool) {
        guard let session else { return }
        let props: CFDictionary? = keyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary : nil
        VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer, presentationTimeStamp: time, duration: .invalid,
                                        frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard status == noErr, let sample, let self else { return }
            self.emit(sample, time: time)
        }
    }

    // MARK: - Setup

    private static func makeSession(codec: VideoCodec, width: Int, height: Int) -> VTCompressionSession? {
        let type = codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: kCFBooleanTrue!] as CFDictionary
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: type,
                                                encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        return status == noErr ? session : nil
    }

    private func configure(_ session: VTCompressionSession, fps: Int) {
        let bitrate = StreamTuning.bitrate(pixelWidth: width, pixelHeight: height, fps: fps)
        func set(_ key: CFString, _ value: CFTypeRef) { VTSessionSetProperty(session, key: key, value: value) }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ProfileLevel, codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber)
        // Allow short bursts above average (scrolling), but cap each second.
        set(kVTCompressionPropertyKey_DataRateLimits, [bitrate * 2 / 8, 1] as CFArray)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
        // Keyframes come on request; the long interval is only a safety net.
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, (fps * 30) as CFNumber)
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    // MARK: - Output

    private func emit(_ sample: CMSampleBuffer, time: CMTime) {
        guard CMSampleBufferDataIsReady(sample), let block = CMSampleBufferGetDataBuffer(sample) else { return }

        var isKey = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
           let notSync = attachments.first?[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKey = !notSync
        }

        var format: VideoFormat?
        if isKey, let desc = CMSampleBufferGetFormatDescription(sample) {
            format = VideoFormat(paneID: paneID, codec: codec, width: width, height: height, parameterSets: parameterSets(desc))
        }

        let length = CMBlockBufferGetDataLength(block)
        guard length > 0 else { return }
        var data = Data(count: length)
        let copied = data.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
        }
        guard copied == noErr else { return }

        let micros = UInt64(max(0, CMTimeGetSeconds(time)) * 1_000_000)
        onOutput?(format, VideoFrame(paneID: paneID, isKeyframe: isKey, timestampMicros: micros, data: data))
    }

    private func parameterSets(_ desc: CMFormatDescription) -> [Data] {
        var count = 0
        let get: (Int, UnsafeMutablePointer<UnsafePointer<UInt8>?>?, UnsafeMutablePointer<Int>?, UnsafeMutablePointer<Int>?) -> OSStatus = { index, ptr, size, countOut in
            if self.codec == .hevc {
                return CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(desc, parameterSetIndex: index, parameterSetPointerOut: ptr,
                                                                         parameterSetSizeOut: size, parameterSetCountOut: countOut, nalUnitHeaderLengthOut: nil)
            }
            return CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, parameterSetIndex: index, parameterSetPointerOut: ptr,
                                                                     parameterSetSizeOut: size, parameterSetCountOut: countOut, nalUnitHeaderLengthOut: nil)
        }
        guard get(0, nil, nil, &count) == noErr else { return [] }
        var sets: [Data] = []
        for i in 0..<count {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            if get(i, &ptr, &size, nil) == noErr, let ptr {
                sets.append(Data(bytes: ptr, count: size))
            }
        }
        return sets
    }
}
