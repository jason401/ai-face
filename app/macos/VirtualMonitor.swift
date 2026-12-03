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

    enum Placement: CaseIterable {
        case left, right, above, below

        var title: String {
            switch self {
            case .left: return L("Left of Main Display")
            case .right: return L("Right of Main Display")
            case .above: return L("Above Main Display")
            case .below: return L("Below Main Display")
            }
        }

        func origin(main: CGRect, board: CGSize, avoiding others: [CGRect]) -> CGPoint? {
            let verticalEdge = self == .left || self == .right
            let first = verticalEdge ? main.minY : main.minX
            let length = verticalEdge ? main.height : main.width
            let side = verticalEdge ? board.height : board.width
            let last = max(first, first + length - side)
            let center = (first + last) / 2
            let boundaries = others.flatMap { screen in
                verticalEdge ? [screen.minY - side, screen.maxY] : [screen.minX - side, screen.maxX]
            }
            let offsets = ([center, first, last] + boundaries)
                .filter { (first...last).contains($0) }
                .sorted { abs($0 - center) < abs($1 - center) }
            for offset in offsets {
                let origin: CGPoint
                switch self {
                case .left: origin = CGPoint(x: main.minX - board.width, y: offset)
                case .right: origin = CGPoint(x: main.maxX, y: offset)
                case .above: origin = CGPoint(x: offset, y: main.minY - board.height)
                case .below: origin = CGPoint(x: offset, y: main.maxY)
                }
                let bounds = CGRect(origin: origin, size: board)
                if !others.contains(where: { $0.intersects(bounds) && !$0.intersection(bounds).isEmpty }) {
                    return origin
                }
            }
            return nil
        }
    }

    private static weak var source: VirtualMonitorSource?

    /// The controller plays VideoStreamController.monitorURL with this source.
    static func install() {
        VideoStreamController.customSource = { url in
            guard url == VideoStreamController.monitorURL else { return nil }
            let monitor = VirtualMonitorSource()
            source = monitor
            return monitor
        }
    }

    /// Move only the board and leave enough room to reach it from the main display.
    static func arrange(_ placement: Placement) -> String? {
        guard let id = source?.displayID, CGDisplayIsOnline(id) != 0 else {
            return L("The board monitor is not online. Keep monitor mode running and try again.")
        }
        let main = CGMainDisplayID()
        guard id != main, CGDisplayIsInMirrorSet(id) == 0 else {
            return L("Set the board to Extended Display in Displays Settings before arranging it here.")
        }
        let others = NSScreen.screens.compactMap { screen -> CGRect? in
            guard let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
                  displayID != id, displayID != main else { return nil }
            return CGDisplayBounds(displayID)
        }
        guard let origin = placement.origin(main: CGDisplayBounds(main), board: CGDisplayBounds(id).size, avoiding: others)
        else { return L("There is no room for the board on this edge. Pick another edge or open Displays Settings.") }
        let failed = L("macOS could not move the board monitor. Try arranging it in Displays Settings.")
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return failed }
        guard CGConfigureDisplayOrigin(config, id, Int32(origin.x), Int32(origin.y)) == .success else {
            CGCancelDisplayConfiguration(config)
            return failed
        }
        return CGCompleteDisplayConfiguration(config, .forSession) == .success ? nil : failed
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
    fileprivate var displayID: CGDirectDisplayID? { display?.displayID }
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
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, _ in
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                guard let screen = content?.displays.first(where: { $0.displayID == id }) else {
                    if Date() < deadline {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                            self?.capture(id, until: deadline)
                        }
                    } else if !CGPreflightScreenCaptureAccess() {
                        self.onError?(.playbackFailed(ScreenLens.permissionText))
                    } else {
                        let message = CGDisplayIsOnline(id) == 0 ? L("The virtual monitor did not come online.")
                            : L("The board monitor is online, but macOS could not capture it.")
                        self.onError?(.playbackFailed(message))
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
