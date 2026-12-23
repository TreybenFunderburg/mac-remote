import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

/// Hardware H.264 encoder.
///
/// Replaces the original motion-JPEG path. MJPEG sent a complete image every
/// frame — measured at ~72 KB/frame and 10.7 Mbit/s for nothing but a moving
/// cursor. Inter-frame compression sends only what changed, so a near-static
/// screen costs a few KB and the saved bandwidth buys back resolution.
final class H264Encoder {

    /// AVCC-format NAL units (4-byte length prefixed), plus whether this is a
    /// keyframe. Parameter sets are delivered separately via `onParameterSets`.
    var onEncodedFrame: ((Data, Bool) -> Void)?
    var onParameterSets: ((Data, Data) -> Void)?

    private var session: VTCompressionSession?
    private var width: Int32 = 0
    private var height: Int32 = 0
    private var lastSPS: Data?
    private var lastPPS: Data?
    private var frameIndex: Int64 = 0
    /// Set by requestKeyframe; the next encoded frame carries the
    /// force-keyframe frame option (a session property does nothing).
    private var forceKeyframe = false
    private let keyLock = NSLock()

    func prepare(width: Int, height: Int, bitrate: Int, fps: Int) {
        teardown()
        self.width = Int32(width)
        self.height = Int32(height)

        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session)

        guard status == noErr, let session else { return }
        self.session = session

        func set(_ key: CFString, _ value: CFTypeRef) {
            VTSessionSetProperty(session, key: key, value: value)
        }

        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        // No B-frames: reordering buys compression at the cost of latency, and
        // latency is the entire point here.
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ProfileLevel,
            kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate))
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps))
        // Keyframe every ~4s. Frequent enough that a late joiner isn't stuck on
        // a grey screen, rare enough not to spike bandwidth constantly.
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: fps * 4))
        set(kVTCompressionPropertyKey_DataRateLimits,
            [NSNumber(value: bitrate / 8 * 2), NSNumber(value: 1)] as CFArray)

        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    func teardown() {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        session = nil
        lastSPS = nil
        lastPPS = nil
        frameIndex = 0
    }

    func encode(_ pixelBuffer: CVPixelBuffer) {
        guard let session else { return }

        let pts = CMTime(value: frameIndex, timescale: 600)
        frameIndex += 1
        keyLock.lock()
        let force = forceKeyframe
        forceKeyframe = false
        keyLock.unlock()
        let props: CFDictionary? = force
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil

        VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: props,
            infoFlagsOut: nil) { [weak self] status, _, sampleBuffer in
                guard status == noErr, let sampleBuffer else { return }
                self?.handleEncoded(sampleBuffer)
            }
    }

    /// Forces the next frame to be a keyframe — needed when a client joins
    /// mid-stream, since it can't decode anything until it sees one.
    func requestKeyframe() {
        keyLock.lock()
        forceKeyframe = true
        keyLock.unlock()
    }

    // MARK: - Output

    private func handleEncoded(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        let isKeyframe = Self.isKeyframe(sampleBuffer)

        if isKeyframe, let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            extractParameterSets(from: format)
        }

        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var length = 0
        var pointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block,
                                          atOffset: 0,
                                          lengthAtOffsetOut: nil,
                                          totalLengthOut: &length,
                                          dataPointerOut: &pointer) == noErr,
              let pointer else { return }

        onEncodedFrame?(Data(bytes: pointer, count: length), isKeyframe)
    }

    private func extractParameterSets(from format: CMFormatDescription) {
        var spsPtr: UnsafePointer<UInt8>?
        var spsSize = 0
        var ppsPtr: UnsafePointer<UInt8>?
        var ppsSize = 0
        var count = 0
        var nalLength: Int32 = 0

        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: 0,
                parameterSetPointerOut: &spsPtr,
                parameterSetSizeOut: &spsSize,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: &nalLength) == noErr,
              CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: 1,
                parameterSetPointerOut: &ppsPtr,
                parameterSetSizeOut: &ppsSize,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil) == noErr,
              let spsPtr, let ppsPtr else { return }

        let sps = Data(bytes: spsPtr, count: spsSize)
        let pps = Data(bytes: ppsPtr, count: ppsSize)

        // Only resend when they actually change — they're identical for the
        // life of a session unless resolution changes.
        guard sps != lastSPS || pps != lastPPS else { return }
        lastSPS = sps
        lastPPS = pps
        onParameterSets?(sps, pps)
    }

    private static func isKeyframe(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
                sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else { return true }
        // Absence of "not sync" means it is a sync sample.
        return !(first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
    }
}
