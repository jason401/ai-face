// Headless checks of app/macos/VideoPlayer.swift + StreamEncoder.swift (tests/test_stream_app.py):
//   check <out dir> [unsupported.mov]
// Generates real H.264 MP4/MOV fixtures (landscape 24fps, rotated portrait 90/270/180, anamorphic
// PAR, 60fps, audio-only, corrupt) via AVAssetWriter, plays them without any window or screen
// capture, verifies Fit/Fill orientation/proportions/black padding/circle bounds in both CGImage
// and RGB565, verifies 24fps duplicate skipping & 30fps cap, pause/resume/re-render, error
// recovery, and observer/timer cleanup, and writes StreamEncoder JPEGs to <out dir>.
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation

let boardSize = StreamEncoder.n
let args = Array(CommandLine.arguments.dropFirst())
let outDir = URL(fileURLWithPath: args.first ?? NSTemporaryDirectory(), isDirectory: true)
let unsupportedCodecPath = args.count > 1 ? args[1] : nil
let workDir = outDir.appendingPathComponent("fixtures", isDirectory: true)
try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

func fail(_ message: String) -> Never {
    fputs("FAIL: \(message)\n", stderr)
    exit(1)
}

func check(_ condition: Bool, _ message: String) {
    if !condition { fail(message) }
}

// MARK: - Pixel reading helpers (both CGImage and RGB565)

struct RGB: Equatable, CustomStringConvertible {
    let r: Int, g: Int, b: Int
    var description: String { "(\(r),\(g),\(b))" }
}

func rgbaPixels(of image: CGImage) -> [UInt8] {
    let w = image.width, h = image.height
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8,
                              bytesPerRow: w * 4, space: space,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
        fail("could not create CGContext for image readback")
    }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return buf
}

func cgPixel(_ rgba: [UInt8], x: Int, y: Int) -> RGB {
    let i = (y * boardSize + x) * 4
    return RGB(r: Int(rgba[i]), g: Int(rgba[i + 1]), b: Int(rgba[i + 2]))
}

func rgb565Pixel(_ data: Data, x: Int, y: Int) -> RGB {
    let i = (y * boardSize + x) * 2
    let v = Int(data[i]) | (Int(data[i + 1]) << 8)
    return RGB(r: (v >> 11) * 255 / 31, g: ((v >> 5) & 63) * 255 / 63, b: (v & 31) * 255 / 31)
}

enum ColorName: String {
    case red, green, blue, yellow, black
}

func matches(_ c: RGB, _ expected: ColorName) -> Bool {
    switch expected {
    case .red:    return c.r > 180 && c.g < 70 && c.b < 70
    case .green:  return c.r < 70 && c.g > 180 && c.b < 70
    case .blue:   return c.r < 70 && c.g < 70 && c.b > 180
    case .yellow: return c.r > 180 && c.g > 180 && c.b < 70
    case .black:  return c.r < 15 && c.g < 15 && c.b < 15
    }
}

func assertPixel(_ frame: VideoFrame, x: Int, y: Int, is expected: ColorName, label: String) {
    let rgba = rgbaPixels(of: frame.image)
    let c1 = cgPixel(rgba, x: x, y: y)
    let c2 = rgb565Pixel(frame.rgb565, x: x, y: y)
    check(matches(c1, expected), "\(label): CGImage at (\(x),\(y)) was \(c1), expected \(expected)")
    check(matches(c2, expected), "\(label): RGB565 at (\(x),\(y)) was \(c2), expected \(expected)")
}

func nonBlackBounds(of frame: VideoFrame) -> (minX: Int, maxX: Int, minY: Int, maxY: Int, maxRadius: Double) {
    let rgba = rgbaPixels(of: frame.image)
    var minX = boardSize, maxX = -1, minY = boardSize, maxY = -1
    var maxRadius = 0.0
    for y in 0..<boardSize {
        for x in 0..<boardSize {
            let p = cgPixel(rgba, x: x, y: y)
            if p.r > 20 || p.g > 20 || p.b > 20 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
                let r = hypot(Double(x) + 0.5 - 120.0, Double(y) + 0.5 - 120.0)
                if r > maxRadius { maxRadius = r }
            }
        }
    }
    return (minX, maxX, minY, maxY, maxRadius)
}

// MARK: - Fixture generators (AVAssetWriter)

func writeQuadrantVideo(to url: URL,
                        fileType: AVFileType,
                        width: Int,
                        height: Int,
                        fps: Int32,
                        frameCount: Int,
                        transform: CGAffineTransform = .identity,
                        pixelAspectRatio: (Int, Int)? = nil) {
    try? FileManager.default.removeItem(at: url)
    let writer = try! AVAssetWriter(outputURL: url, fileType: fileType)
    var settings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height
    ]
    if let par = pixelAspectRatio {
        settings[AVVideoPixelAspectRatioKey] = [
            AVVideoPixelAspectRatioHorizontalSpacingKey: par.0,
            AVVideoPixelAspectRatioVerticalSpacingKey: par.1
        ]
    }
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    input.expectsMediaDataInRealTime = false
    input.transform = transform

    let attrs: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height
    ]
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attrs)
    writer.add(input)
    check(writer.startWriting(), "startWriting failed for \(url.lastPathComponent): \(String(describing: writer.error))")
    writer.startSession(atSourceTime: .zero)

    for index in 0..<frameCount {
        while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
        var pbOpt: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pbOpt)
        check(status == kCVReturnSuccess && pbOpt != nil, "pixel buffer pool failed")
        let pb = pbOpt!
        CVPixelBufferLockBaseAddress(pb, [])
        let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pb)
        // Vary quadrant intensity by >= 8 per frame (1+ LSB in RGB565) so real motion triggers
        // StreamEncoder's JPEG path while keeping each quadrant's color unambiguous.
        let hi = UInt8(255 - (index % 6) * 10)
        let stripeX = width / 4 + (index * (width / 2)) / max(1, frameCount)
        for y in 0..<height {
            let row = base + y * stride
            let top = y < height / 2
            for x in 0..<width {
                let left = x < width / 2
                let b: UInt8, g: UInt8, r: UInt8
                if abs(x - stripeX) <= 3 && abs(y - height / 2) <= 12 {
                    (r, g, b) = (255, 255, 255)
                } else if top && left {
                    (r, g, b) = (hi, 0, 0)       // top-left: RED
                } else if top && !left {
                    (r, g, b) = (0, hi, 0)       // top-right: GREEN
                } else if !top && left {
                    (r, g, b) = (0, 0, hi)       // bottom-left: BLUE
                } else {
                    (r, g, b) = (hi, hi, 0)      // bottom-right: YELLOW
                }
                row[x * 4] = b
                row[x * 4 + 1] = g
                row[x * 4 + 2] = r
                row[x * 4 + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        let pts = CMTime(value: CMTimeValue(index), timescale: fps)
        check(adaptor.append(pb, withPresentationTime: pts), "append frame \(index) failed")
    }
    input.markAsFinished()
    let sem = DispatchSemaphore(value: 0)
    writer.finishWriting { sem.signal() }
    sem.wait()
    check(writer.status == .completed, "finishWriting failed for \(url.lastPathComponent): \(String(describing: writer.error))")
}

func writeAudioOnlyMP4(to url: URL) {
    try? FileManager.default.removeItem(at: url)
    let writer = try! AVAssetWriter(outputURL: url, fileType: .mp4)
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 44100,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: 64000
    ]
    let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
    input.expectsMediaDataInRealTime = false
    writer.add(input)
    check(writer.startWriting(), "audio startWriting failed")
    writer.startSession(atSourceTime: .zero)

    var asbd = AudioStreamBasicDescription(
        mSampleRate: 44100,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 2,
        mFramesPerPacket: 1,
        mBytesPerFrame: 2,
        mChannelsPerFrame: 1,
        mBitsPerChannel: 16,
        mReserved: 0
    )
    var formatDesc: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                                   magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &formatDesc)
    let samples = 22050
    let pcm = [Int16](repeating: 0, count: samples)
    var blockBuf: CMBlockBuffer?
    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: samples * 2,
                                       blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                       dataLength: samples * 2, flags: 0, blockBufferOut: &blockBuf)
    pcm.withUnsafeBytes { raw in
        _ = CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: blockBuf!,
                                          offsetIntoDestination: 0, dataLength: samples * 2)
    }
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 44100),
                                    presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
    var sampleBuf: CMSampleBuffer?
    CMSampleBufferCreate(allocator: nil, dataBuffer: blockBuf, dataReady: true, makeDataReadyCallback: nil,
                         refcon: nil, formatDescription: formatDesc, sampleCount: samples,
                         sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                         sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sampleBuf)
    while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
    check(input.append(sampleBuf!), "audio append failed")
    input.markAsFinished()
    let sem = DispatchSemaphore(value: 0)
    writer.finishWriting { sem.signal() }
    sem.wait()
    check(writer.status == .completed, "audio finishWriting failed: \(String(describing: writer.error))")
}

/// Writes a MOV containing both a video track and an audio track, then clears the `track_enabled`
/// flag in the video track's `tkhd` box so only the audio track remains enabled.
func writeDisabledVideoWithAudioMOV(to url: URL) {
    try? FileManager.default.removeItem(at: url)
    let writer = try! AVAssetWriter(outputURL: url, fileType: .mov)
    let vSettings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: 160,
        AVVideoHeightKey: 160
    ]
    let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
    vInput.expectsMediaDataInRealTime = false
    let pbAttrs: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        kCVPixelBufferWidthKey as String: 160,
        kCVPixelBufferHeightKey as String: 160
    ]
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vInput, sourcePixelBufferAttributes: pbAttrs)
    let aSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 44100,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: 64000
    ]
    let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
    aInput.expectsMediaDataInRealTime = false
    writer.add(vInput)
    writer.add(aInput)
    check(writer.startWriting(), "disabled-video startWriting failed")
    writer.startSession(atSourceTime: .zero)

    for index in 0..<12 {
        while !vInput.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
        var pbOpt: CVPixelBuffer?
        _ = CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pbOpt)
        let pb = pbOpt!
        CVPixelBufferLockBaseAddress(pb, [])
        memset(CVPixelBufferGetBaseAddress(pb)!, 128, CVPixelBufferGetBytesPerRow(pb) * 160)
        CVPixelBufferUnlockBaseAddress(pb, [])
        check(adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 24)),
              "disabled-video frame append failed")
    }
    vInput.markAsFinished()

    var asbd = AudioStreamBasicDescription(
        mSampleRate: 44100, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
        mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0
    )
    var formatDesc: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                                   magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &formatDesc)
    let samples = 22050
    let pcm = [Int16](repeating: 0, count: samples)
    var blockBuf: CMBlockBuffer?
    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: samples * 2,
                                       blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                       dataLength: samples * 2, flags: 0, blockBufferOut: &blockBuf)
    pcm.withUnsafeBytes { raw in
        _ = CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: blockBuf!,
                                          offsetIntoDestination: 0, dataLength: samples * 2)
    }
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 44100),
                                    presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
    var sampleBuf: CMSampleBuffer?
    CMSampleBufferCreate(allocator: nil, dataBuffer: blockBuf, dataReady: true, makeDataReadyCallback: nil,
                         refcon: nil, formatDescription: formatDesc, sampleCount: samples,
                         sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                         sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sampleBuf)
    while !aInput.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
    check(aInput.append(sampleBuf!), "disabled-video audio append failed")
    aInput.markAsFinished()

    let sem = DispatchSemaphore(value: 0)
    writer.finishWriting { sem.signal() }
    sem.wait()
    check(writer.status == .completed, "disabled-video finishWriting failed: \(String(describing: writer.error))")

    // Clear track_enabled (bit 0 of the 24-bit flags field) in the first tkhd (video track).
    var bytes = [UInt8](try! Data(contentsOf: url))
    let tag: [UInt8] = [0x74, 0x6B, 0x68, 0x64] // "tkhd"
    var patched = false
    for i in 4..<(bytes.count - 12) {
        if bytes[i] == tag[0] && bytes[i + 1] == tag[1] && bytes[i + 2] == tag[2] && bytes[i + 3] == tag[3] {
            bytes[i + 7] &= ~0x01
            patched = true
            break
        }
    }
    check(patched, "could not locate tkhd box to disable video track")
    try! Data(bytes).write(to: url)

    // Confirm AVFoundation parses the patched MOV with a disabled video track and enabled audio track.
    let verifySem = DispatchSemaphore(value: 0)
    var verified = false
    Task {
        let asset = AVURLAsset(url: url)
        if let vTracks = try? await asset.loadTracks(withMediaType: .video),
           let aTracks = try? await asset.loadTracks(withMediaType: .audio),
           vTracks.count == 1, aTracks.count == 1,
           let vEnabled = try? await vTracks[0].load(.isEnabled),
           let aEnabled = try? await aTracks[0].load(.isEnabled) {
            verified = (!vEnabled && aEnabled)
        }
        verifySem.signal()
    }
    verifySem.wait()
    check(verified, "patched MOV must have disabled video track and enabled audio track")
}

// MARK: - Playback helper

struct PlayResult {
    let frames: [VideoFrame]
    let ended: Bool
    let error: VideoPlayerError?
}

func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while !condition() {
        if Date() >= deadline { return false }
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
    }
    return true
}

func playToEnd(_ player: LocalVideoPlayer,
               url: URL,
               mode: VideoScaleMode,
               timeout: TimeInterval = 8.0) -> PlayResult {
    let lock = NSLock()
    var frames: [VideoFrame] = []
    var ended = false
    var error: VideoPlayerError?
    var finished = false

    player.scaleMode = mode
    player.onFrame = { frame in
        lock.withLock { frames.append(frame) }
    }
    player.onEnd = { endedURL in
        guard endedURL == url else { return }
        lock.withLock {
            ended = true
            finished = true
        }
    }
    player.onError = { err in
        lock.withLock {
            error = err
            finished = true
        }
    }

    player.open(url)
    let ok = waitUntil(timeout) { lock.withLock { finished } }
    check(ok, "timed out waiting for \(url.lastPathComponent) (state=\(player.state), frames=\(lock.withLock { frames.count }))")
    return lock.withLock { PlayResult(frames: frames, ended: ended, error: error) }
}

// MARK: - 1. Pure geometry checks

do {
    let fit169 = VideoTrackGeometry.destinationRect(displaySize: CGSize(width: 1920, height: 1080), scaleMode: .fit)
    check(abs(hypot(fit169.width / 2, fit169.height / 2) - 120.0) < 1e-6, "16:9 fit corner must touch r=120")
    check(abs(fit169.midX - 120.0) < 1e-6 && abs(fit169.midY - 120.0) < 1e-6, "16:9 fit centered")
    check(abs(fit169.width / fit169.height - 16.0 / 9.0) < 1e-6, "16:9 fit aspect")

    let fit11 = VideoTrackGeometry.destinationRect(displaySize: CGSize(width: 400, height: 400), scaleMode: .fit)
    check(abs(fit11.width - 240.0 / sqrt(2.0)) < 1e-6 && abs(fit11.height - 240.0 / sqrt(2.0)) < 1e-6, "1:1 fit inscribed square")

    let rot90NoTx = VideoTrackGeometry(sourceSize: CGSize(width: 320, height: 180),
                                       preferredTransform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0))
    check(abs(rot90NoTx.displaySize.width - 180) < 1e-6 && abs(rot90NoTx.displaySize.height - 320) < 1e-6, "90deg displaySize")
    let fitPortrait = rot90NoTx.destinationRect(for: .fit)
    check(abs(hypot(fitPortrait.width / 2, fitPortrait.height / 2) - 120.0) < 1e-6, "9:16 fit corner touches r=120")
    check(fitPortrait.height > fitPortrait.width, "9:16 portrait height > width")

    let fill169 = VideoTrackGeometry.destinationRect(displaySize: CGSize(width: 1920, height: 1080), scaleMode: .fill)
    check(abs(fill169.height - 240.0) < 1e-6 && fill169.width > 426.0, "16:9 fill covers 240x240")
    let fillPortrait = rot90NoTx.destinationRect(for: .fill)
    check(abs(fillPortrait.width - 240.0) < 1e-6 && fillPortrait.height > 426.0, "9:16 fill covers 240x240")

    let rot45Square = VideoTrackGeometry(sourceSize: CGSize(width: 200, height: 200),
                                         preferredTransform: CGAffineTransform(rotationAngle: .pi / 4))
    check(abs(rot45Square.circumradius - 100.0 * sqrt(2.0)) < 1e-6, "45deg square circumradius")
    check(abs(rot45Square.inradius - 100.0) < 1e-6, "45deg square inradius")
    check(abs(rot45Square.scale(for: .fit) - 120.0 / (100.0 * sqrt(2.0))) < 1e-6, "45deg square fit scale")
    check(abs(rot45Square.scale(for: .fill) - 1.2) < 1e-6, "45deg square fill scale covers circle")
}

// MARK: - 2. Generate test videos

let landscapeMP4 = workDir.appendingPathComponent("landscape_24fps.mp4")
let portraitRot90MOV = workDir.appendingPathComponent("portrait_rot90.mov")
let portraitRot270MOV = workDir.appendingPathComponent("portrait_rot270.mov")
let landscapeRot180MOV = workDir.appendingPathComponent("landscape_rot180.mov")
let squareRot45MOV = workDir.appendingPathComponent("square_rot45.mov")
let anamorphicMOV = workDir.appendingPathComponent("anamorphic_16x9.mov")
let fast60fpsMP4 = workDir.appendingPathComponent("fast_60fps.mp4")
let steady30fpsMP4 = workDir.appendingPathComponent("steady_30fps.mp4")
let audioOnlyMP4 = workDir.appendingPathComponent("audio_only.mp4")
let disabledVideoMOV = workDir.appendingPathComponent("disabled_video_audio.mov")
let corruptMP4 = workDir.appendingPathComponent("corrupt.mp4")

writeQuadrantVideo(to: landscapeMP4, fileType: .mp4, width: 320, height: 180, fps: 24, frameCount: 24)
writeQuadrantVideo(to: portraitRot90MOV, fileType: .mov, width: 320, height: 180, fps: 24, frameCount: 24,
                   transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 180, ty: 0))
writeQuadrantVideo(to: portraitRot270MOV, fileType: .mov, width: 320, height: 180, fps: 24, frameCount: 12,
                   transform: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 320))
writeQuadrantVideo(to: landscapeRot180MOV, fileType: .mov, width: 320, height: 180, fps: 24, frameCount: 12,
                   transform: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 320, ty: 180))
writeQuadrantVideo(to: squareRot45MOV, fileType: .mov, width: 200, height: 200, fps: 24, frameCount: 12,
                   transform: CGAffineTransform(rotationAngle: .pi / 4))
writeQuadrantVideo(to: anamorphicMOV, fileType: .mov, width: 180, height: 180, fps: 24, frameCount: 12,
                   pixelAspectRatio: (16, 9))
writeQuadrantVideo(to: fast60fpsMP4, fileType: .mp4, width: 320, height: 180, fps: 60, frameCount: 60)
writeQuadrantVideo(to: steady30fpsMP4, fileType: .mp4, width: 320, height: 180, fps: 30, frameCount: 300)
writeAudioOnlyMP4(to: audioOnlyMP4)
writeDisabledVideoWithAudioMOV(to: disabledVideoMOV)
try Data("this is not a video file".utf8).write(to: corruptMP4)

let player = LocalVideoPlayer()
let encoder = StreamEncoder()
var jpegsWritten = 0

// MARK: - 3. Landscape 24 fps MP4 — Fit (default) & 24fps duplicate check & StreamEncoder handoff

do {
    let res = playToEnd(player, url: landscapeMP4, mode: .fit)
    check(res.ended && res.error == nil, "landscape Fit failed: \(String(describing: res.error))")
    check(!player.hasActiveResources, "resources must be cleaned up after EOF")
    check(player.state == .ended(landscapeMP4), "state must be .ended after EOF")
    check(res.frames.count >= 10 && res.frames.count <= 24,
          "24fps 1s video emitted unexpected frame count \(res.frames.count) (expected 10...24, no duplicates)")

    for i in 1..<res.frames.count {
        let prev = res.frames[i - 1].presentationTime
        let curr = res.frames[i].presentationTime
        check(CMTimeCompare(curr, prev) > 0, "duplicate or non-monotonic PTS at frame \(i): \(prev.seconds) -> \(curr.seconds)")
    }

    let sample = res.frames[res.frames.count / 2]
    check(sample.image.width == boardSize && sample.image.height == boardSize, "output CGImage must be 240x240")
    check(sample.rgb565.count == boardSize * boardSize * 2, "output RGB565 must be 115200 bytes")
    check(sample.scaleMode == .fit, "scaleMode must be .fit")

    let b = nonBlackBounds(of: sample)
    let w = b.maxX - b.minX + 1
    let h = b.maxY - b.minY + 1
    check(abs(w - 209) <= 4 && abs(h - 118) <= 4, "landscape Fit bounds \(w)x\(h) expected ~209x118")
    check(b.maxRadius <= 120.2, "landscape Fit pixels must stay inside 240px circle (maxRadius=\(b.maxRadius))")

    // Black padding outside the inscribed rectangle on all four sides
    assertPixel(sample, x: 120, y: 15, is: .black, label: "landscape Fit top padding")
    assertPixel(sample, x: 120, y: 225, is: .black, label: "landscape Fit bottom padding")
    assertPixel(sample, x: 6, y: 120, is: .black, label: "landscape Fit left padding")
    assertPixel(sample, x: 234, y: 120, is: .black, label: "landscape Fit right padding")

    // Exact 4 quadrants inside the video rect (x in ~16..224, y in ~61..179)
    assertPixel(sample, x: 40, y: 80, is: .red, label: "landscape Fit top-left")
    assertPixel(sample, x: 200, y: 80, is: .green, label: "landscape Fit top-right")
    assertPixel(sample, x: 40, y: 160, is: .blue, label: "landscape Fit bottom-left")
    assertPixel(sample, x: 200, y: 160, is: .yellow, label: "landscape Fit bottom-right")

    // Verify seamless StreamEncoder integration (writes JPEGs checked by Python jpeg_info)
    encoder.reset(jpegAllowed: true)
    for f in res.frames {
        if let out = encoder.next(f.rgb565, image: { f.image }), out.contentType == "image/jpeg" {
            jpegsWritten += 1
            try out.body.write(to: outDir.appendingPathComponent(String(format: "video_%04d.jpg", jpegsWritten)))
        }
    }
    check(jpegsWritten > 0, "StreamEncoder should produce baseline JPEGs from video frames")
    print("landscape 24fps Fit: OK (\(res.frames.count) frames, bounds \(w)x\(h), maxR \(String(format: "%.2f", b.maxRadius)))")
}

// MARK: - 4. Landscape MP4 — Fill mode

do {
    let res = playToEnd(player, url: landscapeMP4, mode: .fill)
    check(res.ended && res.error == nil && !res.frames.isEmpty, "landscape Fill failed")
    check(!player.hasActiveResources, "resources must be cleaned up after Fill EOF")
    let sample = res.frames[res.frames.count / 2]
    check(sample.scaleMode == .fill, "scaleMode must be .fill")

    // All four corners of the 240x240 square are filled (no black bars)
    assertPixel(sample, x: 10, y: 10, is: .red, label: "landscape Fill top-left")
    assertPixel(sample, x: 230, y: 10, is: .green, label: "landscape Fill top-right")
    assertPixel(sample, x: 10, y: 230, is: .blue, label: "landscape Fill bottom-left")
    assertPixel(sample, x: 230, y: 230, is: .yellow, label: "landscape Fill bottom-right")
    print("landscape Fill: OK (\(res.frames.count) frames)")
}

// MARK: - 5. Rotated Portrait MOV (90° CW) — Fit & Fill

do {
    let fitRes = playToEnd(player, url: portraitRot90MOV, mode: .fit)
    check(fitRes.ended && fitRes.error == nil && !fitRes.frames.isEmpty, "portrait 90CW Fit failed")
    check(!player.hasActiveResources, "resources must be cleaned up after portrait Fit EOF")
    let fitSample = fitRes.frames[fitRes.frames.count / 2]
    let b = nonBlackBounds(of: fitSample)
    let w = b.maxX - b.minX + 1
    let h = b.maxY - b.minY + 1
    check(abs(w - 118) <= 4 && abs(h - 209) <= 4, "portrait Fit bounds \(w)x\(h) expected ~118x209")
    check(b.maxRadius <= 120.2, "portrait Fit pixels must stay inside 240px circle (maxRadius=\(b.maxRadius))")

    // Black padding outside the inscribed portrait rectangle
    assertPixel(fitSample, x: 15, y: 120, is: .black, label: "portrait Fit left padding")
    assertPixel(fitSample, x: 225, y: 120, is: .black, label: "portrait Fit right padding")
    assertPixel(fitSample, x: 120, y: 6, is: .black, label: "portrait Fit top padding")
    assertPixel(fitSample, x: 120, y: 234, is: .black, label: "portrait Fit bottom padding")

    // 90° CW rotation maps: BL(blue)->TL, TL(red)->TR, BR(yellow)->BL, TR(green)->BR
    assertPixel(fitSample, x: 80, y: 40, is: .blue, label: "portrait 90CW Fit top-left")
    assertPixel(fitSample, x: 160, y: 40, is: .red, label: "portrait 90CW Fit top-right")
    assertPixel(fitSample, x: 80, y: 200, is: .yellow, label: "portrait 90CW Fit bottom-left")
    assertPixel(fitSample, x: 160, y: 200, is: .green, label: "portrait 90CW Fit bottom-right")

    let fillRes = playToEnd(player, url: portraitRot90MOV, mode: .fill)
    check(fillRes.ended && fillRes.error == nil && !fillRes.frames.isEmpty, "portrait 90CW Fill failed")
    let fillSample = fillRes.frames[fillRes.frames.count / 2]
    assertPixel(fillSample, x: 10, y: 10, is: .blue, label: "portrait 90CW Fill top-left")
    assertPixel(fillSample, x: 230, y: 10, is: .red, label: "portrait 90CW Fill top-right")
    assertPixel(fillSample, x: 10, y: 230, is: .yellow, label: "portrait 90CW Fill bottom-left")
    assertPixel(fillSample, x: 230, y: 230, is: .green, label: "portrait 90CW Fill bottom-right")
    print("portrait 90CW MOV Fit/Fill: OK (bounds \(w)x\(h), maxR \(String(format: "%.2f", b.maxRadius)))")
}

// MARK: - 6. Rotated 270° CW and 180° MOVs + Anamorphic PAR MOV

do {
    let r270 = playToEnd(player, url: portraitRot270MOV, mode: .fit)
    check(r270.ended && r270.error == nil && !r270.frames.isEmpty, "portrait 270CW failed")
    let s270 = r270.frames[r270.frames.count / 2]
    // 270° CW (90° CCW): TR(green)->TL, BR(yellow)->TR, TL(red)->BL, BL(blue)->BR
    assertPixel(s270, x: 80, y: 40, is: .green, label: "portrait 270CW top-left")
    assertPixel(s270, x: 160, y: 40, is: .yellow, label: "portrait 270CW top-right")
    assertPixel(s270, x: 80, y: 200, is: .red, label: "portrait 270CW bottom-left")
    assertPixel(s270, x: 160, y: 200, is: .blue, label: "portrait 270CW bottom-right")

    let r180 = playToEnd(player, url: landscapeRot180MOV, mode: .fit)
    check(r180.ended && r180.error == nil && !r180.frames.isEmpty, "landscape 180 failed")
    let s180 = r180.frames[r180.frames.count / 2]
    // 180°: BR(yellow)->TL, BL(blue)->TR, TR(green)->BL, TL(red)->BR
    assertPixel(s180, x: 40, y: 80, is: .yellow, label: "landscape 180 top-left")
    assertPixel(s180, x: 200, y: 80, is: .blue, label: "landscape 180 top-right")
    assertPixel(s180, x: 40, y: 160, is: .green, label: "landscape 180 bottom-left")
    assertPixel(s180, x: 200, y: 160, is: .red, label: "landscape 180 bottom-right")

    let parRes = playToEnd(player, url: anamorphicMOV, mode: .fit)
    check(parRes.ended && parRes.error == nil && !parRes.frames.isEmpty, "anamorphic PAR MOV failed")
    let parSample = parRes.frames[parRes.frames.count / 2]
    let pb = nonBlackBounds(of: parSample)
    let pw = pb.maxX - pb.minX + 1, ph = pb.maxY - pb.minY + 1
    check(abs(pw - 209) <= 5 && abs(ph - 118) <= 5, "anamorphic 16:9 PAR bounds \(pw)x\(ph) expected ~209x118")

    // 45° rotated square MOV: Fit keeps all 4 corners inside r<=120; Fill leaves zero black gaps inside the circle.
    let rot45Fit = playToEnd(player, url: squareRot45MOV, mode: .fit)
    check(rot45Fit.ended && rot45Fit.error == nil && !rot45Fit.frames.isEmpty, "45deg square Fit failed")
    let rot45FitSample = rot45Fit.frames[rot45Fit.frames.count / 2]
    let r45b = nonBlackBounds(of: rot45FitSample)
    check(r45b.maxRadius <= 120.2, "45deg square Fit must stay inside circle (maxR=\(r45b.maxRadius))")
    assertPixel(rot45FitSample, x: 10, y: 10, is: .black, label: "45deg Fit outer top-left black")
    assertPixel(rot45FitSample, x: 230, y: 230, is: .black, label: "45deg Fit outer bottom-right black")

    let rot45Fill = playToEnd(player, url: squareRot45MOV, mode: .fill)
    check(rot45Fill.ended && rot45Fill.error == nil && !rot45Fill.frames.isEmpty, "45deg square Fill failed")
    let rot45FillSample = rot45Fill.frames[rot45Fill.frames.count / 2]
    let rot45RGBA = rgbaPixels(of: rot45FillSample.image)
    var blackInsideCircle = 0
    for y in 0..<boardSize {
        for x in 0..<boardSize {
            let r = hypot(Double(x) + 0.5 - 120.0, Double(y) + 0.5 - 120.0)
            if r <= 118.0 {
                let p = cgPixel(rot45RGBA, x: x, y: y)
                if p.r < 15 && p.g < 15 && p.b < 15 {
                    blackInsideCircle += 1
                }
            }
        }
    }
    check(blackInsideCircle == 0, "45deg square Fill left \(blackInsideCircle) black pixels inside r<=118 circle")
    print("270CW / 180 / 45deg Fit+Fill / anamorphic PAR: OK (PAR bounds \(pw)x\(ph))")
}

// MARK: - 7. 60 fps strict cap check (<= 30 fps emitted) + playing Fit->Fill no duplicate PTS

do {
    let fastRes = playToEnd(player, url: fast60fpsMP4, mode: .fit)
    check(fastRes.ended && fastRes.error == nil, "60fps video failed")
    check(fastRes.frames.count >= 15 && fastRes.frames.count <= 30,
          "60fps 1s video emitted \(fastRes.frames.count) frames, expected 15...30 (strict 30fps cap)")
    for i in 1..<fastRes.frames.count {
        let delta = CMTimeSubtract(fastRes.frames[i].presentationTime, fastRes.frames[i - 1].presentationTime)
        check(CMTimeCompare(delta, LocalVideoPlayer.minFrameInterval) >= 0,
              "60fps PTS step \(delta.seconds)s < 1/30s at frame \(i)")
    }

    // Switching scaleMode during active playback must not emit a duplicate-PTS frame, and
    // calling rerenderCurrentFrame() / reading hasActiveResources inside callbacks must not deadlock.
    let lock = NSLock()
    var liveFrames: [VideoFrame] = []
    var switched = false
    var callbackRerenderOK = false
    var callbackResourceCheckOK = false
    var ended = false

    player.scaleMode = .fit
    player.onError = { err in fail("unexpected error during live mode switch: \(err)") }
    player.onStateChange = { st in
        let active = player.hasActiveResources
        if case .ended = st {
            lock.withLock { callbackResourceCheckOK = !active }
        }
    }
    player.onFrame = { frame in
        var doSwitch = false
        lock.withLock {
            liveFrames.append(frame)
            if !switched && liveFrames.count == 5 {
                switched = true
                doSwitch = true
            }
        }
        if doSwitch {
            let rerendered = player.rerenderCurrentFrame()
            let active = player.hasActiveResources
            lock.withLock { callbackRerenderOK = (rerendered != nil && active) }
            player.scaleMode = .fill
        }
    }
    player.onEnd = { _ in lock.withLock { ended = true } }

    player.open(fast60fpsMP4)
    check(waitUntil(8) { lock.withLock { ended } }, "live mode switch playback timed out")
    player.onStateChange = nil
    let allLive = lock.withLock { liveFrames }
    check(allLive.count <= 30, "live mode switch emitted \(allLive.count) frames (> 30fps)")
    for i in 1..<allLive.count {
        let delta = CMTimeSubtract(allLive[i].presentationTime, allLive[i - 1].presentationTime)
        check(CMTimeCompare(delta, LocalVideoPlayer.minFrameInterval) >= 0,
              "live mode switch emitted duplicate/sub-30fps PTS \(delta.seconds)s at frame \(i)")
    }
    check(allLive.first?.scaleMode == .fit && allLive.last?.scaleMode == .fill,
          "live mode switch should transition from .fit to .fill")
    check(lock.withLock { callbackRerenderOK && callbackResourceCheckOK },
          "re-entrant callback rerenderCurrentFrame/hasActiveResources check failed")
    print("60fps strict 30fps cap + live mode switch + callback re-entrancy: OK (\(fastRes.frames.count) frames)")
}

// MARK: - 8. Pause / Resume + Fit↔Fill while paused

do {
    let lock = NSLock()
    var frames: [VideoFrame] = []
    var gotFirst = false
    var waitingForRerender = false
    var gotRerender = false
    var ended = false

    player.scaleMode = .fit
    player.onError = { err in fail("unexpected error during pause/resume: \(err)") }
    player.onEnd = { _ in lock.withLock { ended = true } }
    player.onFrame = { frame in
        lock.withLock {
            frames.append(frame)
            if !gotFirst {
                gotFirst = true
            } else if waitingForRerender && frame.scaleMode == .fill {
                waitingForRerender = false
                gotRerender = true
            }
        }
    }

    player.open(landscapeMP4)
    check(waitUntil(5) { lock.withLock { gotFirst } }, "timed out waiting for first frame")
    player.pause()
    _ = waitUntil(0.08) { false }
    let countAtPause = lock.withLock { frames.count }
    _ = waitUntil(0.25) { false }
    let countAfterWait = lock.withLock { frames.count }
    check(countAfterWait == countAtPause, "no frames should arrive while paused (\(countAtPause) -> \(countAfterWait))")

    lock.withLock { waitingForRerender = true }
    player.scaleMode = .fill
    check(waitUntil(2) { lock.withLock { gotRerender } }, "changing scaleMode while paused must re-render once")
    _ = waitUntil(0.15) { false }
    let countAfterRerender = lock.withLock { frames.count }
    check(countAfterRerender == countAfterWait + 1, "paused scaleMode change must emit exactly 1 frame")
    if let last = lock.withLock({ frames.last }) {
        assertPixel(last, x: 10, y: 10, is: .red, label: "paused Fill re-render corner")
    }

    player.resume()
    check(waitUntil(5) { lock.withLock { ended } }, "resumed playback should reach EOF")
    check(!player.hasActiveResources, "resources must be cleaned up after resumed EOF")
    print("pause/resume + paused Fit->Fill re-render: OK")
}

// MARK: - 8b. Every 30 fps frame across resumes (each restarts the poll timer at a new phase)

do {
    // Polling at the frame rate itself skipped up to 1 frame in 6 for some phases (measured on
    // the board: 25-26 fps after a resume); at LocalVideoPlayer.pollRate no frame is skipped.
    let lock = NSLock()
    var pts: [Double] = []
    var ended = false
    player.onStateChange = nil
    player.onError = { err in fail("30fps resume check: \(err)") }
    player.onFrame = { frame in lock.withLock { pts.append(frame.presentationTime.seconds) } }
    player.onEnd = { _ in lock.withLock { ended = true } }
    player.scaleMode = .fit
    player.open(steady30fpsMP4)
    check(waitUntil(5) { lock.withLock { !pts.isEmpty } }, "30fps resume check: no first frame")
    for _ in 0..<10 {
        _ = waitUntil(0.6) { false }
        player.pause()
        _ = waitUntil(0.1) { false }
        player.resume()
    }
    check(waitUntil(15) { lock.withLock { ended } }, "30fps resume check: playback did not end")
    let all = lock.withLock { pts }
    let skips = zip(all, all.dropFirst()).filter { $1 - $0 > 1.5 / 30 }.count
    check(skips == 0, "30fps resume check: \(skips) skipped frames in \(all.count) (poll timer phase)")
    check(all.count >= 295, "30fps resume check: \(all.count) of 300 frames")
    print("30fps every frame across 10 resumes: OK (\(all.count) frames)")
}

// MARK: - 9. Error handling & recovery + file replacement cleanup

func expectError(_ url: URL, expected: VideoPlayerError, label: String) {
    let lock = NSLock()
    var got: VideoPlayerError?
    player.onFrame = nil
    player.onEnd = { _ in fail("\(label) should not reach EOF") }
    player.onError = { err in
        lock.withLock { got = err }
    }
    player.open(url)
    check(waitUntil(5) { lock.withLock { got != nil } }, "\(label): timed out waiting for error")
    let actual = lock.withLock { got }
    check(actual == expected, "\(label): expected \(expected), got \(String(describing: actual))")
    check(!player.hasActiveResources, "\(label): resources must be cleaned up after error")
}

expectError(URL(string: "https://example.com/movie.mp4")!, expected: .unsupportedSource, label: "https URL")
expectError(workDir.appendingPathComponent("does_not_exist.mp4"), expected: .fileNotFound, label: "missing file")
expectError(workDir, expected: .fileNotFound, label: "directory path")
expectError(corruptMP4, expected: .fileUnreadable, label: "corrupt file")
expectError(audioOnlyMP4, expected: .noVideoTrack, label: "audio-only MP4")
expectError(disabledVideoMOV, expected: .noVideoTrack, label: "disabled video + audio MOV")
if let badCodec = unsupportedCodecPath {
    expectError(URL(fileURLWithPath: badCodec), expected: .unsupportedCodec, label: "unsupported codec MOV")
}

// Recovery: opening a valid file on the exact same player after errors must succeed.
do {
    let recovered = playToEnd(player, url: landscapeMP4, mode: .fit)
    check(recovered.ended && recovered.error == nil && !recovered.frames.isEmpty, "recovery after errors failed")
    check(!player.hasActiveResources, "resources must be cleaned up after recovery EOF")
}

// Rapid file replacement: open file A then immediately replace with file B.
do {
    let lock = NSLock()
    var framesB: [VideoFrame] = []
    var endedURL: URL?

    player.scaleMode = .fit
    player.onError = { err in fail("file replacement should not error: \(err)") }
    player.onFrame = { frame in
        lock.withLock {
            if player.currentURL == portraitRot90MOV { framesB.append(frame) }
        }
    }
    player.onEnd = { url in
        lock.withLock { endedURL = url }
    }

    player.open(landscapeMP4)
    _ = waitUntil(0.05) { false }
    player.open(portraitRot90MOV)

    check(waitUntil(8) { lock.withLock { endedURL != nil } }, "replacement file did not reach EOF")
    check(lock.withLock { endedURL } == portraitRot90MOV, "only replacement file should signal EOF")
    let sampleB = lock.withLock { framesB.last }
    check(sampleB != nil, "replacement file should emit frames")
    assertPixel(sampleB!, x: 80, y: 40, is: .blue, label: "replacement portrait 90CW top-left")
    check(!player.hasActiveResources, "resources must be cleaned up after replacement EOF")
    print("error recovery & file replacement: OK")
}

print("video player: OK (\(jpegsWritten) JPEGs)")
