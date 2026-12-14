// The 3D face on the board (the cube button in the panel header). While it is on, the board
// shows the 3D head all the time: the mood the AIs or the user pick (/view, the same as the menu
// bar) turns into the new expression smoothly, and between moods it lives on by itself
// (Face3DLife.swift). It is played like a video (VideoStreamController.face3dURL), so it has the
// same session, JPEG frames, lease and take-overs; Face3DSource renders the frames
// (Face3DRenderer, macOS 15+).
//
// On stays on, across launches: a video or the Streaming test window takes its place for a
// while and it comes back after them; it waits for an unplugged board. It goes off only when
// the user turns it off: the button, Stop, the campfire or the clock, or a swipe on the board
// (another screen picked there).
import Cocoa
import CoreMedia

enum Face3D {
    static let wantedKey = "face3dOn"
    static let frameRate = 30.0   // what the board draws at most; 15 while nothing moves quickly

    static var supported: Bool {
        if #available(macOS 15.0, *) { return true }
        return false
    }

    /// The user's choice, kept across launches.
    static var wanted: Bool {
        get { UserDefaults.standard.bool(forKey: wantedKey) }
        set { UserDefaults.standard.set(newValue, forKey: wantedKey) }
    }

    /// What to show, set by the menu bar controller from /view and /emotions (main thread).
    static var view = FaceView()
    static var appColorKey: String?
    static var emotion = ""
    static var moods: [String: [String: Any]] = [:]

    static func install() {
        VideoStreamController.customSource = { url in
            url == VideoStreamController.face3dURL ? Face3DSource() : nil
        }
    }

    static func turnOn() {
        wanted = true
        swipeCheckAt = nil
        start(Date.timeIntervalSinceReferenceDate)
    }

    static func turnOff() {
        wanted = false
        swipeCheckAt = nil
        let video = VideoStreamController.shared
        if video.isFace3D && video.state.active { video.stop() }
    }

    private static var ours = false            // our playback was the last one started
    private static var retryAt = 0.0
    private static var swipeCheckAt: Double?   // the stream left the board: a swipe, unless the board went away too

    /// Once a second with /view: brings the face back while it is on.
    static func keepUp(board: Bool, now: Double) {
        guard wanted, supported else { return }
        let video = VideoStreamController.shared
        if video.state.active {
            if !video.isFace3D { ours = false }   // a video took its place: back after it
            return
        }
        if ours {
            ours = false
            if case .finished(_, let end) = video.state {
                switch end {
                case .boardLeft: swipeCheckAt = now + 3   // the board's own swipe, or the cable
                case .failed: retryAt = now + 15
                case .busy, .takenOver: retryAt = now + 5
                case .stopped, .ended: retryAt = now + 1
                }
            }
        }
        if let at = swipeCheckAt {
            guard now >= at else { return }
            swipeCheckAt = nil
            if board {   // still plugged in: the user swiped to another screen
                wanted = false
                return
            }
        }
        guard board, now >= retryAt else { return }
        start(now)
    }

    private static func start(_ now: Double) {
        ours = true
        retryAt = now + 2
        VideoStreamController.shared.play(VideoStreamController.face3dURL)
    }
}

/// The 3D face's frames, as a VideoFrameSource: rendered on the main thread at 30 fps while
/// something moves quickly (a new expression, a blink, a glance, an action), 15 otherwise.
final class Face3DSource: VideoFrameSource {
    var onFrame: ((VideoFrame) -> Void)?
    var onEnd: ((URL) -> Void)?
    var onError: ((VideoPlayerError) -> Void)?
    var scaleMode: VideoScaleMode = .fit   // drawn at the board's size
    var isMuted = true
    var title: String? { L("3D face") }

    private var renderer: AnyObject?       // Face3DRenderer
    private var timer: Timer?
    private var paused = false
    private var stopped = false
    private let animator = FaceAnimator()
    private let life = Face3DLife(now: Date.timeIntervalSinceReferenceDate)
    private var lastPose = Pose()
    private var ticks = 0
    private var sequence: UInt64 = 0
    private let started = Date.timeIntervalSinceReferenceDate

    func prepare(_ url: URL, ready: @escaping () -> Void) {
        guard Face3D.supported else {
            onError?(.playbackFailed(L("The 3D face needs macOS 15 or later.")))
            return
        }
        ready()
    }

    func open(_ url: URL, autoPlay: Bool) {
        paused = !autoPlay
        guard #available(macOS 15.0, *) else { return }
        do {
            renderer = try MainActor.assumeIsolated {
                do { return try Face3DRenderer() }
                catch Face3DError.notDownloaded { return try Face3DRenderer(look: .round) }   // until the character is here
            }
        } catch {
            onError?(.playbackFailed(L("This Mac could not draw the 3D face.")))
            return
        }
        let t = Timer(timeInterval: 1 / Face3D.frameRate, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.004
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func pause() { paused = true }
    func resume() { paused = false }

    func stop() {
        stopped = true
        timer?.invalidate()
        timer = nil
        renderer = nil
    }

    private func tick() {
        guard #available(macOS 15.0, *), !paused, !stopped, var renderer = renderer as? Face3DRenderer else { return }
        if renderer.look != Face3DLook.current,   // another character picked in Settings (or downloaded)
           let other = try? MainActor.assumeIsolated({ try Face3DRenderer() }) {
            self.renderer = other
            renderer = other
        }
        let now = Date.timeIntervalSinceReferenceDate
        let view = AppRingColors.shared.applying(to: Face3D.view, for: Face3D.appColorKey)
        // The board's screen saver (clock, campfire, photos) has the 3D face asleep instead.
        let id = view.kind == "face" ? Face3D.emotion : "sleeping"
        if !id.isEmpty, let mood = Face3D.moods[id] {
            animator.show(id, frames: framesOf(mood))
            life.moodChanged(id, at: now)
        }
        animator.step(now)
        let pose = animator.pose
        let motion = life.step(now, pose: pose)
        let moving = pose.v != lastPose.v || pose.rgb != lastPose.rgb || pose.eyes != lastPose.eyes || pose.fx != lastPose.fx
        lastPose = pose
        ticks += 1
        guard motion.fast || moving || ticks % 2 == 0 || now - started < 1 else { return }
        MainActor.assumeIsolated {
            renderer.render(pose, motion: motion, view: view, now: now, mood: id) { [weak self] image in
                guard let self, !self.stopped, !self.paused, let image, let rgb565 = Face3DSource.rgb565(image) else { return }
                self.sequence &+= 1
                self.onFrame?(VideoFrame(image: image, rgb565: rgb565, presentationTime: CMTime(seconds: now, preferredTimescale: 600),
                                         scaleMode: .fit, sequence: self.sequence))
            }
        }
    }

    /// The board's pixel format: 240x240 RGB565, little-endian.
    static func rgb565(_ image: CGImage) -> Data? {
        let n = 240
        var bgra = [UInt8](repeating: 0, count: n * n * 4)
        guard let ctx = CGContext(data: &bgra, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
        var out = [UInt8](repeating: 0, count: n * n * 2)
        for i in 0..<(n * n) {
            let b = UInt16(bgra[i * 4]) >> 3, g = UInt16(bgra[i * 4 + 1]) >> 2, r = UInt16(bgra[i * 4 + 2]) >> 3
            let v = (r << 11) | (g << 5) | b
            out[i * 2] = UInt8(v & 255)
            out[i * 2 + 1] = UInt8(v >> 8)
        }
        return Data(out)
    }
}
