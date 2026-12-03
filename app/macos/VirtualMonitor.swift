// The board as a monitor: a 240x240 virtual display (VirtualDisplay.m) that macOS lists in System
// Settings → Displays next to the real ones. Whatever is on it is captured with ScreenCaptureKit and
// goes to the board through VideoStreamController like a video, so it has the same session, JPEG
// frames, lease and take-overs. The display goes away with the playback (Stop, a swipe, another
// video, the app quitting); macOS then moves its windows back to the other screens.
// Needs the Screen Recording permission.
import Cocoa
import CoreMedia
import ScreenCaptureKit

enum VirtualMonitor {
    static let pixels = 240
    static let frameRate: Int32 = 30            // what the board draws at most (docs/STREAMING_V3.md)
    static let onlineTimeout: TimeInterval = 5  // macOS brings a new display online in about a second

    /// The controller plays VideoStreamController.monitorURL with this source.
    static func install() {
        VideoStreamController.customSource = { url in
            url == VideoStreamController.monitorURL ? VirtualMonitorSource() : nil
        }
    }

    static func openDisplaySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Frames of the virtual display, as a VideoFrameSource. The display and the capture are made and
/// ended on the main thread; frames arrive on `queue`.
final class VirtualMonitorSource: NSObject, VideoFrameSource, SCStreamOutput, SCStreamDelegate {
    var scaleMode: VideoScaleMode = .fit   // the display is the board's size: nothing to fit
    var isMuted = true                     // no sound
    var title: String? { L("Virtual monitor") }

    private let lock = NSLock()
    private var _onFrame: ((VideoFrame) -> Void)?
    private var _onEnd: ((URL) -> Void)?
    private var _onError: ((VideoPlayerError) -> Void)?
    var onFrame: ((VideoFrame) -> Void)? {
        get { lock.withLock { _onFrame } }
        set { lock.withLock { _onFrame = newValue } }
    }
    var onEnd: ((URL) -> Void)? {
        get { lock.withLock { _onEnd } }
        set { lock.withLock { _onEnd = newValue } }
    }
    var onError: ((VideoPlayerError) -> Void)? {
        get { lock.withLock { _onError } }
        set { lock.withLock { _onError = newValue } }
    }

    private var display: AIFaceVirtualDisplay?
    private var stream: SCStream?
    private var stopped = false
    private let queue = DispatchQueue(label: "AIFace.VirtualMonitor")
    // Under `lock`: frames from a stream that is no longer ours are dropped; while paused the
    // newest frame is kept and goes out on resume (a still screen sends nothing new).
    private var active: SCStream?
    private var paused = false
    private var latest: VideoFrame?
    private var latestSent = true
    private var sequence: UInt64 = 0

    /// Asks for Screen Recording first: the board is not taken while it is missing.
    func prepare(_ url: URL, ready: @escaping () -> Void) {
        guard ScreenLens.permitted() else {
            onError?(.playbackFailed(ScreenLens.permissionText))
            return
        }
        ready()
    }

    func open(_ url: URL, autoPlay: Bool) {
        lock.withLock { paused = !autoPlay }
        guard let made = AIFaceVirtualDisplay(name: L("AI Face board"), pixels: UInt(VirtualMonitor.pixels),
                                              refreshRate: Double(VirtualMonitor.frameRate)) else {
            onError?(.playbackFailed(L("This macOS did not make the virtual monitor.")))
            return
        }
        display = made
        capture(made.displayID, until: Date().addingTimeInterval(VirtualMonitor.onlineTimeout))
    }

    /// Waits for the new display to show up in ScreenCaptureKit, then captures all of it.
    private func capture(_ id: CGDirectDisplayID, until deadline: Date) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, error in
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                guard let screen = content?.displays.first(where: { $0.displayID == id }) else {
                    if content == nil {
                        self.onError?(.playbackFailed(ScreenLens.permissionText))
                    } else if Date() >= deadline {
                        self.onError?(.playbackFailed(L("The virtual monitor did not come online.")))
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.capture(id, until: deadline) }
                    }
                    return
                }
                let c = SCStreamConfiguration()
                c.width = VirtualMonitor.pixels
                c.height = VirtualMonitor.pixels
                c.minimumFrameInterval = CMTime(value: 1, timescale: VirtualMonitor.frameRate)
                c.pixelFormat = kCVPixelFormatType_32BGRA
                c.colorSpaceName = CGColorSpace.sRGB
                c.showsCursor = true
                c.queueDepth = 3
                let s = SCStream(filter: SCContentFilter(display: screen, excludingWindows: []), configuration: c, delegate: self)
                do {
                    try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue)
                } catch {
                    self.onError?(.playbackFailed(error.localizedDescription))
                    return
                }
                self.lock.withLock { self.active = s }
                self.stream = s
                s.startCapture { [weak self] error in
                    guard let error else { return }
                    DispatchQueue.main.async {
                        guard let self, !self.stopped else { return }
                        self.onError?(.playbackFailed(error.localizedDescription))
                    }
                }
            }
        }
    }

    func pause() { lock.withLock { paused = true } }

    func resume() {
        let frame: VideoFrame? = lock.withLock {
            paused = false
            guard !latestSent, let latest else { return nil }
            latestSent = true
            return latest
        }
        if let frame { onFrame?(frame) }
    }

    func stop() {
        stopped = true
        lock.withLock {
            active = nil
            latest = nil
        }
        stream?.stopCapture { _ in }
        stream = nil
        display = nil   // macOS removes the display
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async {
            guard !self.stopped, self.lock.withLock({ self.active === stream }) else { return }
            self.onError?(.playbackFailed(error.localizedDescription))
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        // Only complete frames carry a picture; "idle" means nothing changed on screen.
        guard type == .screen, sampleBuffer.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = info.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixels = sampleBuffer.imageBuffer,
              let picture = Self.picture(pixels) else { return }
        let frame: VideoFrame? = lock.withLock {
            guard active === stream else { return nil }
            sequence &+= 1
            let frame = VideoFrame(image: picture.image, rgb565: picture.rgb565,
                                   presentationTime: sampleBuffer.presentationTimeStamp,
                                   scaleMode: scaleMode, sequence: sequence)
            latest = frame
            latestSent = !paused
            return paused ? nil : frame
        }
        if let frame { onFrame?(frame) }
    }

    /// A 240x240 BGRA capture as an image (for the preview and the JPEG encoder) and as RGB565.
    private static func picture(_ pixels: CVPixelBuffer) -> (image: CGImage, rgb565: Data)? {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { return nil }
        let n = VirtualMonitor.pixels, row = CVPixelBufferGetBytesPerRow(pixels)
        let w = min(CVPixelBufferGetWidth(pixels), n), h = min(CVPixelBufferGetHeight(pixels), n)
        var bgra = [UInt8](repeating: 0, count: n * n * 4)
        var out = [UInt8](repeating: 0, count: n * n * 2)
        bgra.withUnsafeMutableBytes { dst in
            for y in 0..<h { memcpy(dst.baseAddress! + y * n * 4, base + y * row, w * 4) }
        }
        for i in 0..<(n * n) {
            let b = UInt16(bgra[i * 4]) >> 3, g = UInt16(bgra[i * 4 + 1]) >> 2, r = UInt16(bgra[i * 4 + 2]) >> 3
            let v = (r << 11) | (g << 5) | b
            out[i * 2] = UInt8(v & 255)
            out[i * 2 + 1] = UInt8(v >> 8)
        }
        guard let provider = CGDataProvider(data: Data(bgra) as CFData),
              let image = CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: n * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        return (image, Data(out))
    }
}
