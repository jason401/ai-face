// The sharing Mac's video (docs/MIRRORING.md, "Wire"): each KakaoTalk window's frames encoded as
// H.264 with VideoToolbox, in real time, without frame reordering (each frame can be shown as soon
// as it arrives), and the `video` frame both sides read: 4-byte window id, 1-byte flags (1 keyframe,
// 2 parameter sets), then AVCC NAL units with 4-byte lengths. A frame with flag 2 starts with the
// SPS and PPS as NAL units of their own, so the viewing Mac needs nothing else to decode it.
// Unchanged frames never get here: the capture passes only frames whose content changed.
import CoreMedia
import Foundation
import VideoToolbox

final class MirrorEncoder {
    let width: Int32, height: Int32
    /// Called on VideoToolbox's thread: AVCC NAL units (with SPS/PPS first on a keyframe).
    var onFrame: ((Data, Bool) -> Void)?
    private var session: VTCompressionSession?
    private let forceKey = Locked(true)

    /// nil when VideoToolbox could not make a session for this size.
    init?(width: Int, height: Int, fps: Int = 30) {
        self.width = Int32(width & ~1)
        self.height = Int32(height & ~1)
        guard self.width >= 16, self.height >= 16 else { return nil }
        var made: VTCompressionSession?
        let spec = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true] as CFDictionary
        guard VTCompressionSessionCreate(allocator: nil, width: self.width, height: self.height, codecType: kCMVideoCodecType_H264,
                                         encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                         outputCallback: nil, refcon: nil, compressionSessionOut: &made) == noErr,
              let session = made else { return nil }
        self.session = session
        // Text on flat colors: a modest rate is sharp once the picture stops changing.
        let bits = min(max(width * height * 3, 1_000_000), 12_000_000)
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_AverageBitRate: bits,
            kVTCompressionPropertyKey_DataRateLimits: [bits / 8 * 2, 1] as CFArray,   // bytes per second, peaks of 2x
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 30,
            kVTCompressionPropertyKey_MaxFrameDelayCount: 0,
        ]
        for (k, v) in props { VTSessionSetProperty(session, key: k, value: v as CFTypeRef) }
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    deinit { invalidate() }

    /// The next frame is a keyframe (a new viewer, a decoder that lost its place).
    func requestKeyframe() { forceKey.set(true) }

    func encode(_ pixels: CVPixelBuffer, time: CMTime) {
        guard let session else { return }
        let key = forceKey.update { k -> Bool in defer { k = false }; return k }
        let options = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixels, presentationTimeStamp: time, duration: .invalid,
                                                     frameProperties: options, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self, status == noErr, let sample, let (data, keyframe) = MirrorVideo.avcc(sample) else {
                self?.requestKeyframe()
                return
            }
            self.onFrame?(data, keyframe)
        }
        if status != noErr { forceKey.set(true) }
    }

    func invalidate() {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        self.session = nil
    }
}

/// The `video` frame's payload, in and out.
enum MirrorVideo {
    static let keyframe: UInt8 = 1
    static let parameterSets: UInt8 = 2

    static func packet(id: UInt32, keyframe: Bool, avcc: Data) -> Data {
        var be = id.bigEndian
        var out = Data(bytes: &be, count: 4)
        out.append(keyframe ? Self.keyframe | Self.parameterSets : 0)
        out.append(avcc)
        return out
    }

    static func parse(_ payload: Data) -> (id: UInt32, flags: UInt8, avcc: Data)? {
        guard payload.count > 5 else { return nil }
        let b = [UInt8](payload.prefix(5))
        let id = UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
        return (id, b[4], Data(payload.dropFirst(5)))
    }

    /// An encoded sample as AVCC NAL units, the parameter sets first on a keyframe.
    static func avcc(_ sample: CMSampleBuffer) -> (Data, Bool)? {
        guard let block = CMSampleBufferGetDataBuffer(sample), let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let keyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        var out = Data()
        var headerLength: Int32 = 4
        if keyframe {
            var count = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                                     parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                                     nalUnitHeaderLengthOut: &headerLength) == noErr else { return nil }
            for i in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &pointer,
                                                                         parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                         nalUnitHeaderLengthOut: nil) == noErr, let pointer else { return nil }
                var be = UInt32(size).bigEndian
                out.append(Data(bytes: &be, count: 4))
                out.append(pointer, count: size)
            }
        }
        guard headerLength == 4 else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        var body = Data(count: length)
        let rc = body.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
        guard rc == noErr else { return nil }
        out.append(body)
        return (out, keyframe)
    }

    /// The NAL units of an AVCC stream (nil when a length runs past the end).
    static func units(_ avcc: Data) -> [Data]? {
        var out: [Data] = []
        var i = avcc.startIndex
        while i < avcc.endIndex {
            guard avcc.endIndex - i >= 4 else { return nil }
            let n = Int(avcc[i]) << 24 | Int(avcc[i + 1]) << 16 | Int(avcc[i + 2]) << 8 | Int(avcc[i + 3])
            guard n > 0, avcc.endIndex - (i + 4) >= n else { return nil }
            out.append(Data(avcc[(i + 4)..<(i + 4 + n)]))
            i += 4 + n
        }
        return out
    }

    /// Splits a frame into its parameter sets (when present) and a sample to decode with `format`
    /// (the new one when it had parameter sets, else the one before).
    static func sample(_ avcc: Data, format: CMVideoFormatDescription?) -> (CMSampleBuffer, CMVideoFormatDescription)? {
        guard let nals = units(avcc) else { return nil }
        var sps: Data?, pps: Data?
        var body = Data()
        for nal in nals {
            switch nal.first.map({ $0 & 0x1F }) {
            case 7: sps = nal
            case 8: pps = nal
            default:
                var be = UInt32(nal.count).bigEndian
                body.append(Data(bytes: &be, count: 4))
                body.append(nal)
            }
        }
        var description = format
        if let sps, let pps {
            var made: CMFormatDescription?
            let rc = sps.withUnsafeBytes { s in
                pps.withUnsafeBytes { p -> OSStatus in
                    let pointers = [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!]
                    let sizes = [sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2,
                                                                               parameterSetPointers: pointers, parameterSetSizes: sizes,
                                                                               nalUnitHeaderLength: 4, formatDescriptionOut: &made)
                }
            }
            if rc == noErr { description = made }
        }
        guard let description, !body.isEmpty else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: body.count, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: body.count, flags: 0,
                                                 blockBufferOut: &block) == noErr, let block else { return nil }
        let copied = body.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: body.count) }
        guard copied == noErr else { return nil }
        var sample: CMSampleBuffer?
        var size = body.count
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: description, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return nil }
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(list) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return (sample, description)
    }
}
