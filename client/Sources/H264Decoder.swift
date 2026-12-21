import Foundation
import AVFoundation
import CoreMedia
import VideoToolbox

/// Feeds H.264 access units to an AVSampleBufferDisplayLayer, which decodes and
/// presents them in hardware. Cheaper than decoding to UIImage and far cheaper
/// than the motion-JPEG path this replaced.
final class H264Decoder {

    let layer = AVSampleBufferDisplayLayer()

    private var formatDescription: CMVideoFormatDescription?
    private var sawKeyframe = false

    init() {
        layer.videoGravity = .resizeAspect
        // Present as soon as frames arrive; there is no playback clock to sync
        // to and any buffering here is latency the user feels directly.
        layer.controlTimebase = nil
    }

    /// payload: [UInt16 spsLen][sps][UInt16 ppsLen][pps]
    func setParameterSets(_ payload: Data) {
        let spsLen = Int(payload.u16(0))
        guard payload.count >= 2 + spsLen + 2 else { return }
        let ppsLen = Int(payload.u16(2 + spsLen))
        guard payload.count >= 2 + spsLen + 2 + ppsLen else { return }

        let sps = [UInt8](payload.subdata(
            in: (payload.startIndex + 2)..<(payload.startIndex + 2 + spsLen)))
        let pps = [UInt8](payload.subdata(
            in: (payload.startIndex + 4 + spsLen)..<(payload.startIndex + 4 + spsLen + ppsLen)))

        var format: CMVideoFormatDescription?
        let status = sps.withUnsafeBufferPointer { spsBuf in
            pps.withUnsafeBufferPointer { ppsBuf -> OSStatus in
                let pointers = [spsBuf.baseAddress!, ppsBuf.baseAddress!]
                let sizes = [spsLen, ppsLen]
                return pointers.withUnsafeBufferPointer { ptrBuf in
                    sizes.withUnsafeBufferPointer { sizeBuf in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: ptrBuf.baseAddress!,
                            parameterSetSizes: sizeBuf.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &format)
                    }
                }
            }
        }

        guard status == noErr, let format else { return }
        formatDescription = format
        sawKeyframe = false
        flush()
    }

    /// payload: [UInt8 isKeyframe][AVCC NAL units]
    func decode(_ payload: Data) {
        guard let formatDescription, payload.count > 1 else { return }

        let isKeyframe = payload.u8(0) == 1
        // Delta frames reference a keyframe we may not have; feeding them to the
        // decoder before one arrives produces corruption rather than an error.
        if !sawKeyframe {
            guard isKeyframe else { return }
            sawKeyframe = true
        }

        let nalData = payload.subdata(in: (payload.startIndex + 1)..<payload.endIndex)

        var blockBuffer: CMBlockBuffer?
        let bytes = UnsafeMutableRawPointer.allocate(
            byteCount: nalData.count, alignment: 1)
        nalData.copyBytes(to: bytes.assumingMemoryBound(to: UInt8.self),
                          count: nalData.count)

        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: bytes,
            blockLength: nalData.count,
            blockAllocator: kCFAllocatorDefault,   // takes ownership of `bytes`
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: nalData.count,
            flags: 0,
            blockBufferOut: &blockBuffer)

        guard status == noErr, let blockBuffer else {
            bytes.deallocate()
            return
        }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = nalData.count
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer)

        guard status == noErr, let sampleBuffer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0),
                                     to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }

        // A failed renderer stays failed until flushed; without this a single
        // bad frame freezes the picture permanently.
        if layer.sampleBufferRenderer.status == .failed {
            layer.sampleBufferRenderer.flush()
            sawKeyframe = false
        }
        layer.sampleBufferRenderer.enqueue(sampleBuffer)
    }

    func flush() {
        layer.sampleBufferRenderer.flush()
    }

    func reset() {
        formatDescription = nil
        sawKeyframe = false
        layer.sampleBufferRenderer.flush()
    }
}
