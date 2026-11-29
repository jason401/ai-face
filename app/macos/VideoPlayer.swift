// Local video player for the round 240x240 board: opens local MP4/MOV files with
// AVPlayer + AVPlayerItemVideoOutput (no window, no screen capture), extracts the latest
// decoded frame at up to 30 fps without duplicates, applies track orientation and pixel
// aspect ratio, and renders a 240x240 CGImage + little-endian RGB565 frame for StreamEncoder.
import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation

/// How a rectangular video frame fits onto the 240x240 circular board.
enum VideoScaleMode: String, Equatable, CaseIterable {
    /// Scales the video so all four corners fit inside the 240 px circle, with black padding.
    case fit
    /// Scales the video from its center to fill the 240x240 frame, cropping edges.
    case fill
}

/// Errors reported while validating or playing a local video file.
enum VideoPlayerError: LocalizedError, Equatable {
    case unsupportedSource
    case fileNotFound
    case fileUnreadable
    case noVideoTrack
    case unsupportedCodec
    case playbackFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedSource:
            return "Only local video files are supported."
        case .fileNotFound:
            return "The video file could not be found."
        case .fileUnreadable:
            return "The video file could not be opened."
        case .noVideoTrack:
            return "This file does not contain a playable video track."
        case .unsupportedCodec:
            return "This video codec is not supported by macOS."
        case .playbackFailed(let detail):
            return detail.isEmpty ? "Video playback failed." : detail
        }
    }
}

/// Lifecycle state of `LocalVideoPlayer`.
enum VideoPlayerState: Equatable {
    case idle
    case loading(URL)
    case playing(URL)
    case paused(URL)
    case ended(URL)
    case failed(URL?, VideoPlayerError)
}

/// One rendered 240x240 board frame, ready for `StreamEncoder.next(_:image:)` and previews.
struct VideoFrame {
    let image: CGImage
    let rgb565: Data
    let presentationTime: CMTime
    let scaleMode: VideoScaleMode
    let sequence: UInt64

    /// Tuple matching `ScreenLens.picture()` and `StreamTest` call sites.
    var picture: (image: CGImage, rgb565: Data) { (image, rgb565) }
}

/// Oriented presentation geometry of a video track (pixel aspect ratio + preferredTransform).
struct VideoTrackGeometry: Equatable {
    /// Unrotated presentation size (after applying pixel aspect ratio, before preferredTransform).
    let sourceSize: CGSize
    /// Track transform in top-left-origin (QuickTime / CoreVideo) coordinates.
    let preferredTransform: CGAffineTransform
    /// Oriented axis-aligned display bounding size after applying `preferredTransform`.
    let displaySize: CGSize
    /// Distance from center to the farthest corner of the transformed frame.
    let circumradius: CGFloat
    /// Perpendicular distance from center to the nearest edge of the transformed frame.
    let inradius: CGFloat

    init(sourceSize: CGSize, preferredTransform: CGAffineTransform) {
        self.sourceSize = sourceSize
        self.preferredTransform = preferredTransform
        let transformed = CGRect(origin: .zero, size: sourceSize).applying(preferredTransform)
        self.displaySize = CGSize(width: abs(transformed.width), height: abs(transformed.height))

        let hw = sourceSize.width / 2
        let hh = sourceSize.height / 2
        let ux = preferredTransform.a * hw
        let uy = preferredTransform.b * hw
        let vx = preferredTransform.c * hh
        let vy = preferredTransform.d * hh
        let uLen = hypot(ux, uy)
        let vLen = hypot(vx, vy)
        let quarterArea = abs(ux * vy - uy * vx)
        self.circumradius = max(hypot(ux + vx, uy + vy), hypot(ux - vx, uy - vy))
        if uLen > 0, vLen > 0, quarterArea > 0 {
            self.inradius = min(quarterArea / vLen, quarterArea / uLen)
        } else {
            self.inradius = 0
        }
    }

    /// Resolves display dimensions using track `naturalSize`, `preferredTransform`, and optional
    /// `CMVideoFormatDescription` pixel aspect ratio metadata without double-scaling.
    static func resolve(naturalSize: CGSize,
                        preferredTransform: CGAffineTransform,
                        formatDescriptions: [CMFormatDescription]) -> VideoTrackGeometry? {
        var resolved = naturalSize
        if let desc = formatDescriptions.first {
            let encoded = CMVideoFormatDescriptionGetDimensions(desc)
            let encodedSize = CGSize(width: CGFloat(encoded.width), height: CGFloat(encoded.height))
            let presentation = CMVideoFormatDescriptionGetPresentationDimensions(
                desc,
                usePixelAspectRatio: true,
                useCleanAperture: false
            )
            if resolved.width <= 0 || resolved.height <= 0 {
                resolved = (presentation.width > 0 && presentation.height > 0) ? presentation : encodedSize
            } else if abs(resolved.width - encodedSize.width) < 0.5,
                      abs(resolved.height - encodedSize.height) < 0.5,
                      presentation.width > 0,
                      presentation.height > 0 {
                // Track naturalSize matched raw encoded pixels, so apply format PAR once.
                resolved = presentation
            }
        }
        guard resolved.width > 0, resolved.height > 0 else { return nil }
        let geometry = VideoTrackGeometry(sourceSize: resolved, preferredTransform: preferredTransform)
        guard geometry.displaySize.width > 0, geometry.displaySize.height > 0,
              geometry.circumradius > 0, geometry.inradius > 0 else { return nil }
        return geometry
    }

    /// Target rectangle inside a square `canvasSize x canvasSize` frame for an axis-aligned size.
    /// - `.fit`: inscribes all four corners inside the circle of diameter `canvasSize`.
    /// - `.fill`: scales from the center to cover the entire circular board.
    static func destinationRect(displaySize: CGSize,
                                scaleMode: VideoScaleMode,
                                canvasSize: CGFloat = CGFloat(StreamEncoder.n)) -> CGRect {
        guard displaySize.width > 0, displaySize.height > 0, canvasSize > 0 else { return .zero }
        let scale: CGFloat
        switch scaleMode {
        case .fit:
            scale = canvasSize / hypot(displaySize.width, displaySize.height)
        case .fill:
            scale = max(canvasSize / displaySize.width, canvasSize / displaySize.height)
        }
        let width = displaySize.width * scale
        let height = displaySize.height * scale
        return CGRect(x: (canvasSize - width) / 2, y: (canvasSize - height) / 2, width: width, height: height)
    }

    /// Uniform scale applied to the oriented frame so `.fit` keeps all four corners inside the
    /// `canvasSize`-diameter circle and `.fill` covers the entire circle even for oblique rotations.
    func scale(for scaleMode: VideoScaleMode,
               canvasSize: CGFloat = CGFloat(StreamEncoder.n)) -> CGFloat {
        guard canvasSize > 0 else { return 0 }
        let radius = canvasSize / 2
        switch scaleMode {
        case .fit:
            guard circumradius > 0 else { return 0 }
            return radius / circumradius
        case .fill:
            guard inradius > 0 else { return 0 }
            return radius / inradius
        }
    }

    func destinationRect(for scaleMode: VideoScaleMode,
                         canvasSize: CGFloat = CGFloat(StreamEncoder.n)) -> CGRect {
        let s = scale(for: scaleMode, canvasSize: canvasSize)
        guard s > 0, displaySize.width > 0, displaySize.height > 0 else { return .zero }
        let width = displaySize.width * s
        let height = displaySize.height * s
        return CGRect(x: (canvasSize - width) / 2, y: (canvasSize - height) / 2, width: width, height: height)
    }
}

/// Renders a decoded `CVPixelBuffer` into a 240x240 sRGB `CGImage` and little-endian RGB565 `Data`.
final class VideoFrameRenderer {
    static let boardSize = StreamEncoder.n
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let canvasRect = CGRect(x: 0, y: 0, width: boardSize, height: boardSize)
    private static let blackCanvas = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1))
        .cropped(to: canvasRect)

    private let context: CIContext

    init() {
        context = CIContext(options: [
            .workingColorSpace: VideoFrameRenderer.colorSpace,
            .outputColorSpace: VideoFrameRenderer.colorSpace,
            .highQualityDownsample: true,
            .cacheIntermediates: false
        ])
    }

    func render(pixelBuffer: CVPixelBuffer,
                geometry: VideoTrackGeometry?,
                scaleMode: VideoScaleMode,
                presentationTime: CMTime,
                sequence: UInt64) -> VideoFrame? {
        let raw = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = raw.extent
        guard extent.width > 0, extent.height > 0 else { return nil }

        let activeGeometry = geometry ?? VideoTrackGeometry(sourceSize: extent.size, preferredTransform: .identity)
        let sourceSize = (activeGeometry.sourceSize.width > 0 && activeGeometry.sourceSize.height > 0)
            ? activeGeometry.sourceSize
            : extent.size
        let renderGeometry = (sourceSize == activeGeometry.sourceSize)
            ? activeGeometry
            : VideoTrackGeometry(sourceSize: sourceSize, preferredTransform: activeGeometry.preferredTransform)

        // 1. Normalize pixel buffer to [0, sourceSize.width] x [0, sourceSize.height] (CI y-up).
        let toSource = CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y)
            .concatenating(CGAffineTransform(scaleX: sourceSize.width / extent.width,
                                             y: sourceSize.height / extent.height))

        // 2. Convert QuickTime's y-down preferredTransform into CoreImage's y-up coordinates
        //    and normalize its output bounding box to origin (0, 0).
        let transformedDown = CGRect(origin: .zero, size: sourceSize).applying(renderGeometry.preferredTransform)
        let outWidth = abs(transformedDown.width)
        let outHeight = abs(transformedDown.height)
        guard outWidth > 0, outHeight > 0 else { return nil }

        let normDown = renderGeometry.preferredTransform.concatenating(
            CGAffineTransform(translationX: -transformedDown.minX, y: -transformedDown.minY)
        )
        let flipIn = CGAffineTransform(scaleX: 1, y: -1)
            .concatenating(CGAffineTransform(translationX: 0, y: sourceSize.height))
        let flipOut = CGAffineTransform(scaleX: 1, y: -1)
            .concatenating(CGAffineTransform(translationX: 0, y: outHeight))
        let orientUp = flipIn.concatenating(normDown).concatenating(flipOut)

        // 3. Scale and center into the 240x240 canvas using exact circumradius/inradius scaling.
        let canvas = CGFloat(VideoFrameRenderer.boardSize)
        let scale = renderGeometry.scale(for: scaleMode, canvasSize: canvas)
        let dest = renderGeometry.destinationRect(for: scaleMode, canvasSize: canvas)
        guard scale > 0, dest.width > 0, dest.height > 0 else { return nil }
        let placeUp = CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: dest.minX, y: dest.minY))

        let total = toSource.concatenating(orientUp).concatenating(placeUp)
        // Clamp source edges before resampling when axis-aligned or in Fill mode so borders never
        // darken on the 240px circular edge; keep oblique Fit unclamped so corners stay pure black.
        let isAxisAligned = abs(total.a) < 1e-6 || abs(total.b) < 1e-6
        let clampEdges = isAxisAligned || scaleMode == .fill
        let source = clampEdges ? raw.clampedToExtent() : raw
        let cropRect = (scaleMode == .fill) ? VideoFrameRenderer.canvasRect : dest
        let transformed = source.transformed(by: total).cropped(to: cropRect)
        let composited = transformed.composited(over: VideoFrameRenderer.blackCanvas)

        let n = VideoFrameRenderer.boardSize
        var rgba = [UInt8](repeating: 0, count: n * n * 4)
        rgba.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            context.render(composited,
                           toBitmap: base,
                           rowBytes: n * 4,
                           bounds: VideoFrameRenderer.canvasRect,
                           format: .RGBA8,
                           colorSpace: VideoFrameRenderer.colorSpace)
        }

        let rgbaData = Data(rgba)
        guard let provider = CGDataProvider(data: rgbaData as CFData),
              let cgImage = CGImage(width: n,
                                    height: n,
                                    bitsPerComponent: 8,
                                    bitsPerPixel: 32,
                                    bytesPerRow: n * 4,
                                    space: VideoFrameRenderer.colorSpace,
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                    provider: provider,
                                    decode: nil,
                                    shouldInterpolate: false,
                                    intent: .defaultIntent) else { return nil }

        let rgb565 = VideoFrameRenderer.rgb565(fromRGBA: rgba, pixelCount: n * n)
        return VideoFrame(image: cgImage,
                          rgb565: rgb565,
                          presentationTime: presentationTime,
                          scaleMode: scaleMode,
                          sequence: sequence)
    }

    /// Converts top-down RGBA8 bytes to the board's little-endian RGB565 payload.
    static func rgb565(fromRGBA rgba: [UInt8], pixelCount: Int) -> Data {
        var out = [UInt8](repeating: 0, count: pixelCount * 2)
        rgba.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for i in 0..<pixelCount {
                    let base = i * 4
                    let r = UInt16(src[base]) >> 3
                    let g = UInt16(src[base + 1]) >> 2
                    let b = UInt16(src[base + 2]) >> 3
                    let v = (r << 11) | (g << 5) | b
                    dst[i * 2] = UInt8(v & 0xFF)
                    dst[i * 2 + 1] = UInt8(v >> 8)
                }
            }
        }
        return Data(out)
    }
}

/// Windowless, screen-capture-free local video player driven by `AVPlayer` and
/// `AVPlayerItemVideoOutput`. All playback control, frame polling, and 240x240 rendering run
/// on a dedicated background serial queue so UI/menu bar input is never blocked.
final class LocalVideoPlayer: @unchecked Sendable {
    static let boardSize = StreamEncoder.n
    static let maxFrameRate: Double = 30
    static let minFrameInterval = CMTime(value: 1, timescale: Int32(LocalVideoPlayer.maxFrameRate))
    /// Polls of the video output per second: twice the frame rate, so every 30 fps frame is
    /// seen whatever the timer's phase. Polling at the frame rate itself skipped up to 1 frame
    /// in 6 (25 fps) when a play or resume started the timer near frame boundaries.
    static let pollRate = 2 * LocalVideoPlayer.maxFrameRate
    static let supportedExtensions: Set<String> = ["mp4", "mov"]

    /// Called on the player's background serial queue for each newly rendered frame (and once
    /// when `scaleMode` changes while paused).
    var onFrame: ((VideoFrame) -> Void)? {
        get { callbackLock.withLock { _onFrame } }
        set { callbackLock.withLock { _onFrame = newValue } }
    }
    var onStateChange: ((VideoPlayerState) -> Void)? {
        get { callbackLock.withLock { _onStateChange } }
        set { callbackLock.withLock { _onStateChange = newValue } }
    }
    var onEnd: ((URL) -> Void)? {
        get { callbackLock.withLock { _onEnd } }
        set { callbackLock.withLock { _onEnd = newValue } }
    }
    var onError: ((VideoPlayerError) -> Void)? {
        get { callbackLock.withLock { _onError } }
        set { callbackLock.withLock { _onError = newValue } }
    }

    var scaleMode: VideoScaleMode {
        get { snapshotLock.withLock { _scaleMode } }
        set {
            snapshotLock.withLock { _scaleMode = newValue }
            queue.async { [weak self] in self?.applyScaleModeLocked(newValue) }
        }
    }

    var isMuted: Bool {
        get { snapshotLock.withLock { _isMuted } }
        set {
            snapshotLock.withLock { _isMuted = newValue }
            queue.async { [weak self] in self?.player?.isMuted = newValue }
        }
    }

    var state: VideoPlayerState { snapshotLock.withLock { _state } }
    var currentURL: URL? { snapshotLock.withLock { _currentURL } }
    var latestFrame: VideoFrame? { snapshotLock.withLock { _latestFrame } }

    /// Diagnostic inspection for tests verifying cleanup on EOF, error, stop, and replacement.
    var hasActiveResources: Bool {
        syncOnQueue {
            timer != nil || !kvoObservers.isEmpty || !notificationObservers.isEmpty
                || player != nil || playerItem != nil || videoOutput != nil || loadTask != nil
        }
    }

    private let queue = DispatchQueue(label: "AIFace.LocalVideoPlayer", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let renderer = VideoFrameRenderer()
    private let snapshotLock = NSLock()
    private let callbackLock = NSLock()

    private var _scaleMode: VideoScaleMode = .fit
    private var _isMuted = true
    private var _state: VideoPlayerState = .idle
    private var _currentURL: URL?
    private var _latestFrame: VideoFrame?

    private var _onFrame: ((VideoFrame) -> Void)?
    private var _onStateChange: ((VideoPlayerState) -> Void)?
    private var _onEnd: ((URL) -> Void)?
    private var _onError: ((VideoPlayerError) -> Void)?

    // All properties below are accessed exclusively on `queue`.
    private var generation: UInt64 = 0
    private var frameSequence: UInt64 = 0
    private var wantsPlay = false
    private var activeScaleMode: VideoScaleMode = .fit
    private var loadTask: Task<Void, Never>?
    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?
    private var videoOutput: AVPlayerItemVideoOutput?
    private var timer: DispatchSourceTimer?
    private var kvoObservers: [NSKeyValueObservation] = []
    private var notificationObservers: [NSObjectProtocol] = []
    private var geometry: VideoTrackGeometry?
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastDisplayTime: CMTime?

    init() {
        queue.setSpecific(key: queueKey, value: 1)
    }

    private func syncOnQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return body()
        }
        return queue.sync(execute: body)
    }

    deinit {
        loadTask?.cancel()
        timer?.cancel()
        timer = nil
        kvoObservers.forEach { $0.invalidate() }
        kvoObservers.removeAll()
        notificationObservers.forEach { NotificationCenter.default.removeObserver($0) }
        notificationObservers.removeAll()
        if let item = playerItem, let output = videoOutput {
            item.remove(output)
        }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
    }

    /// Opens a local video file, replacing any active or failed playback cleanly.
    func open(_ url: URL, autoPlay: Bool = true) {
        let initialMode = scaleMode
        queue.async { [weak self] in
            self?.openLocked(url, autoPlay: autoPlay, scaleMode: initialMode)
        }
    }

    /// Pauses playback and stops frame polling while keeping the current position and last frame.
    func pause() {
        queue.async { [weak self] in
            guard let self else { return }
            self.wantsPlay = false
            self.stopTimerLocked()
            self.player?.pause()
            if case .playing(let url) = self.state {
                self.setStateLocked(.paused(url))
            }
        }
    }

    /// Resumes from the paused position.
    func resume() {
        queue.async { [weak self] in
            guard let self else { return }
            self.wantsPlay = true
            guard let player = self.player, let item = self.playerItem else { return }
            if case .paused(let url) = self.state, item.status == .readyToPlay {
                self.startPlaybackLocked(player: player, url: url)
            }
        }
    }

    /// Stops playback and releases timers, observers, output, and cached frames.
    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.generation &+= 1
            self.wantsPlay = false
            self.teardownLocked(clearLatestFrame: true)
            self.snapshotLock.withLock { self._currentURL = nil }
            self.setStateLocked(.idle)
        }
    }

    /// Re-renders the last decoded pixel buffer using the current `scaleMode`.
    @discardableResult
    func rerenderCurrentFrame() -> VideoFrame? {
        let mode = scaleMode
        return syncOnQueue {
            activeScaleMode = mode
            return rerenderHeldFrameLocked(notify: false)
        }
    }

    // MARK: - Private (queue-isolated)

    private func openLocked(_ url: URL, autoPlay: Bool, scaleMode: VideoScaleMode) {
        generation &+= 1
        let gen = generation
        wantsPlay = autoPlay
        activeScaleMode = scaleMode
        teardownLocked(clearLatestFrame: true)
        snapshotLock.withLock { _currentURL = url }

        if let validationError = LocalVideoPlayer.validateFileURL(url) {
            failLocked(gen, url: url, error: validationError)
            return
        }

        setStateLocked(.loading(url))
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        loadTask = Task { [weak self] in
            let result = await LocalVideoPlayer.loadValidatedAsset(asset)
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, self.generation == gen else { return }
                self.loadTask = nil
                switch result {
                case .failure(let error):
                    self.failLocked(gen, url: url, error: error)
                case .success(let geometry):
                    self.attachLoadedAssetLocked(gen, url: url, asset: asset, geometry: geometry)
                }
            }
        }
    }

    private static func validateFileURL(_ url: URL) -> VideoPlayerError? {
        guard url.isFileURL else { return .unsupportedSource }
        let path = url.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return .fileNotFound
        }
        guard FileManager.default.isReadableFile(atPath: path) else {
            return .fileUnreadable
        }
        return nil
    }

    private static func loadValidatedAsset(_ asset: AVURLAsset) async -> Result<VideoTrackGeometry, VideoPlayerError> {
        do {
            let (isReadable, isPlayable, duration) = try await asset.load(.isReadable, .isPlayable, .duration)
            guard isReadable else { return .failure(.fileUnreadable) }

            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard !tracks.isEmpty else { return .failure(.noVideoTrack) }

            var sawEnabledVideoTrack = false
            var sawPlayableTrack = false
            var selectedGeometry: VideoTrackGeometry?
            for track in tracks {
                let (isEnabled, trackPlayable, trackDecodable, naturalSize, preferredTransform, descriptions) =
                    try await track.load(.isEnabled, .isPlayable, .isDecodable, .naturalSize, .preferredTransform, .formatDescriptions)
                guard isEnabled else { continue }
                sawEnabledVideoTrack = true
                guard trackPlayable && trackDecodable else { continue }
                sawPlayableTrack = true
                if let geometry = VideoTrackGeometry.resolve(naturalSize: naturalSize,
                                                             preferredTransform: preferredTransform,
                                                             formatDescriptions: descriptions) {
                    selectedGeometry = geometry
                    break
                }
            }

            guard sawEnabledVideoTrack else { return .failure(.noVideoTrack) }
            guard isPlayable && sawPlayableTrack else { return .failure(.unsupportedCodec) }
            guard duration.isValid && duration.isNumeric && duration.seconds > 0 else {
                return .failure(.noVideoTrack)
            }
            guard let geometry = selectedGeometry else { return .failure(.fileUnreadable) }
            return .success(geometry)
        } catch {
            if Task.isCancelled { return .failure(.fileUnreadable) }
            let nsError = error as NSError
            if nsError.domain == AVFoundationErrorDomain {
                switch nsError.code {
                case AVError.fileFormatNotRecognized.rawValue, AVError.fileFailedToParse.rawValue:
                    return .failure(.fileUnreadable)
                case AVError.decoderNotFound.rawValue, AVError.decoderTemporarilyUnavailable.rawValue,
                     AVError.formatUnsupported.rawValue, AVError.contentIsProtected.rawValue:
                    return .failure(.unsupportedCodec)
                default:
                    break
                }
            }
            return .failure(.fileUnreadable)
        }
    }

    private func attachLoadedAssetLocked(_ gen: UInt64,
                                         url: URL,
                                         asset: AVURLAsset,
                                         geometry: VideoTrackGeometry) {
        guard generation == gen else { return }
        self.geometry = geometry

        let outputAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: outputAttributes)
        output.suppressesPlayerRendering = true

        let item = AVPlayerItem(asset: asset)
        item.add(output)

        let player = AVPlayer()
        player.isMuted = isMuted
        player.actionAtItemEnd = .pause
        player.automaticallyWaitsToMinimizeStalling = false

        self.videoOutput = output
        self.playerItem = item
        self.player = player

        let itemStatusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            let status = observed.status
            let errorMessage = observed.error?.localizedDescription ?? ""
            self?.queue.async { [weak self] in
                self?.handleItemStatusLocked(gen, url: url, status: status, errorMessage: errorMessage)
            }
        }
        let playerStatusObserver = player.observe(\.status, options: [.new]) { [weak self] observed, _ in
            let status = observed.status
            let errorMessage = observed.error?.localizedDescription ?? ""
            self?.queue.async { [weak self] in
                guard let self, self.generation == gen else { return }
                if status == .failed {
                    self.failLocked(gen, url: url, error: .playbackFailed(errorMessage))
                }
            }
        }
        kvoObservers = [itemStatusObserver, playerStatusObserver]

        let center = NotificationCenter.default
        let endToken = center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in
                self?.handleEndOfFileLocked(gen, url: url)
            }
        }
        let failToken = center.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: nil) { [weak self] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            let message = err?.localizedDescription ?? ""
            self?.queue.async { [weak self] in
                guard let self, self.generation == gen else { return }
                self.failLocked(gen, url: url, error: .playbackFailed(message))
            }
        }
        notificationObservers = [endToken, failToken]

        player.replaceCurrentItem(with: item)
    }

    private func handleItemStatusLocked(_ gen: UInt64,
                                        url: URL,
                                        status: AVPlayerItem.Status,
                                        errorMessage: String) {
        guard generation == gen, let player else { return }
        switch status {
        case .readyToPlay:
            guard case .loading = state else { return }
            if wantsPlay {
                startPlaybackLocked(player: player, url: url)
            } else {
                setStateLocked(.paused(url))
                pollFrameLocked(useItemCurrentTime: true)
            }
        case .failed:
            failLocked(gen, url: url, error: .playbackFailed(errorMessage))
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    private func startPlaybackLocked(player: AVPlayer, url: URL) {
        setStateLocked(.playing(url))
        player.play()
        startTimerLocked()
        pollFrameLocked(useItemCurrentTime: false)
    }

    private func startTimerLocked() {
        stopTimerLocked()
        let gen = generation
        let source = DispatchSource.makeTimerSource(queue: queue)
        let intervalNs = Int((1_000_000_000.0 / LocalVideoPlayer.pollRate).rounded())
        source.schedule(deadline: .now() + .nanoseconds(intervalNs),
                        repeating: .nanoseconds(intervalNs),
                        leeway: .milliseconds(2))
        source.setEventHandler { [weak self] in
            guard let self, self.generation == gen else { return }
            self.pollFrameLocked(useItemCurrentTime: false)
        }
        timer = source
        source.resume()
    }

    private func stopTimerLocked() {
        timer?.cancel()
        timer = nil
    }

    private func pollFrameLocked(useItemCurrentTime: Bool) {
        guard let output = videoOutput, let item = playerItem, item.status == .readyToPlay else { return }

        let queryTime: CMTime
        if useItemCurrentTime {
            queryTime = item.currentTime()
        } else {
            let hostTime = CMClockGetTime(CMClockGetHostTimeClock()).seconds
            let mapped = output.itemTime(forHostTime: hostTime)
            queryTime = (mapped.isValid && mapped.isNumeric) ? mapped : item.currentTime()
        }
        guard queryTime.isValid, queryTime.isNumeric, queryTime >= .zero else { return }
        guard output.hasNewPixelBuffer(forItemTime: queryTime) else { return }

        var displayTime = CMTime.invalid
        guard let pixelBuffer = output.copyPixelBuffer(forItemTime: queryTime,
                                                       itemTimeForDisplay: &displayTime) else {
            return
        }

        let effectiveTime = (displayTime.isValid && displayTime.isNumeric) ? displayTime : queryTime
        if let prev = lastDisplayTime {
            let delta = CMTimeSubtract(effectiveTime, prev)
            if CMTimeCompare(delta, .zero) <= 0 || CMTimeCompare(delta, LocalVideoPlayer.minFrameInterval) < 0 {
                return
            }
        }

        frameSequence &+= 1
        guard let frame = renderer.render(pixelBuffer: pixelBuffer,
                                          geometry: geometry,
                                          scaleMode: activeScaleMode,
                                          presentationTime: effectiveTime,
                                          sequence: frameSequence) else {
            return
        }

        lastPixelBuffer = pixelBuffer
        lastDisplayTime = effectiveTime
        snapshotLock.withLock { _latestFrame = frame }
        onFrame?(frame)
    }

    private func applyScaleModeLocked(_ newMode: VideoScaleMode) {
        guard newMode != activeScaleMode else { return }
        activeScaleMode = newMode
        switch state {
        case .paused:
            _ = rerenderHeldFrameLocked(notify: true)
        case .playing, .idle, .loading, .ended, .failed:
            break
        }
    }

    private func rerenderHeldFrameLocked(notify: Bool) -> VideoFrame? {
        guard let pixelBuffer = lastPixelBuffer else { return nil }
        let pts = lastDisplayTime ?? .zero
        frameSequence &+= 1
        guard let frame = renderer.render(pixelBuffer: pixelBuffer,
                                          geometry: geometry,
                                          scaleMode: activeScaleMode,
                                          presentationTime: pts,
                                          sequence: frameSequence) else {
            return nil
        }
        snapshotLock.withLock { _latestFrame = frame }
        if notify { onFrame?(frame) }
        return frame
    }

    private func handleEndOfFileLocked(_ gen: UInt64, url: URL) {
        guard generation == gen else { return }
        generation &+= 1
        pollFrameLocked(useItemCurrentTime: true)
        wantsPlay = false
        teardownLocked(clearLatestFrame: false)
        setStateLocked(.ended(url))
        onEnd?(url)
    }

    private func failLocked(_ gen: UInt64, url: URL?, error: VideoPlayerError) {
        guard generation == gen else { return }
        generation &+= 1
        wantsPlay = false
        teardownLocked(clearLatestFrame: true)
        setStateLocked(.failed(url, error))
        onError?(error)
    }

    private func teardownLocked(clearLatestFrame: Bool) {
        loadTask?.cancel()
        loadTask = nil
        stopTimerLocked()

        kvoObservers.forEach { $0.invalidate() }
        kvoObservers.removeAll()

        let center = NotificationCenter.default
        notificationObservers.forEach { center.removeObserver($0) }
        notificationObservers.removeAll()

        if let item = playerItem, let output = videoOutput {
            item.remove(output)
        }
        player?.pause()
        player?.replaceCurrentItem(with: nil)

        videoOutput = nil
        playerItem = nil
        player = nil
        geometry = nil
        lastPixelBuffer = nil
        lastDisplayTime = nil
        if clearLatestFrame {
            snapshotLock.withLock { _latestFrame = nil }
        }
    }

    private func setStateLocked(_ newState: VideoPlayerState) {
        let changed: Bool = snapshotLock.withLock {
            if _state == newState { return false }
            _state = newState
            return true
        }
        if changed { onStateChange?(newState) }
    }
}
