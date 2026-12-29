// Plays a local video on the board: LocalVideoPlayer's frames (VideoPlayer.swift) go through
// StreamEncoder (JPEG or raw, StreamEncoder.swift) to /stream/frame, in a named streaming
// session of its own (docs/STREAMING_API.md, "The flow"). The Streaming test window keeps
// streaming without a session and, being the user's, always takes the board over.
//
// Everything here runs on the main thread except the encoding (encodeQueue) and the player's
// decoding and rendering (its own queue), so neither holds up the menu bar. Each playback is a
// generation; every late callback, frame reply or start reply of an earlier one is dropped, and
// starts and stops go to the server one after the other, so a stop of an old session never
// lands after the start of a new one.
import CoreGraphics
import Foundation
import QuartzCore

/// The streaming requests the video controller makes; `done(ok, reply)` on the main thread, as
/// API.post and API.postBytes.
protocol VideoStreamTransport: AnyObject {
    func start(app: String, lease: Double, done: @escaping (Bool, [String: Any]) -> Void)
    /// "stream/frame", "stream/keepalive" or "stream/stop" with X-Stream-Session: `session`.
    func send(_ path: String, session: String, body: Data, contentType: String,
              done: @escaping (Bool, [String: Any]) -> Void)
    /// "stream/stop" while the app quits: waits at most `timeout` (no run loop turns after).
    func stopNow(session: String, timeout: TimeInterval)
}

/// The real server (API.shared).
final class APIVideoStreamTransport: VideoStreamTransport {
    static let timeout: TimeInterval = 5   // a frame's reply takes ~0.1 s; the server gives up on the board after 1.9 s

    func start(app: String, lease: Double, done: @escaping (Bool, [String: Any]) -> Void) {
        API.shared.post("stream/start", ["app": app, "lease": lease], timeout: Self.timeout, done: done)
    }

    func send(_ path: String, session: String, body: Data, contentType: String,
              done: @escaping (Bool, [String: Any]) -> Void) {
        API.shared.postBytes(path, body, contentType: contentType, timeout: Self.timeout,
                             headers: ["X-Stream-Session": session], done: done)
    }

    func stopNow(session: String, timeout: TimeInterval) {
        API.shared.postWaiting("stream/stop", timeout: timeout, headers: ["X-Stream-Session": session])
    }
}

/// What the controller needs of a player (LocalVideoPlayer; a fake in the checks). Callbacks
/// may come on any queue.
protocol VideoFrameSource: AnyObject {
    var onFrame: ((VideoFrame) -> Void)? { get set }
    var onEnd: ((URL) -> Void)? { get set }
    var onError: ((VideoPlayerError) -> Void)? { get set }
    var scaleMode: VideoScaleMode { get set }
    var isMuted: Bool { get set }
    var title: String? { get }
    /// Gets ready to open `url` before the board is taken (a YouTube link is resolved first, so
    /// the board is not held while that runs); `ready` on the main thread, failures to onError.
    func prepare(_ url: URL, ready: @escaping () -> Void)
    func open(_ url: URL, autoPlay: Bool)
    func pause()
    func resume()
    func stop()
}

extension VideoFrameSource {
    var title: String? { nil }
    func prepare(_ url: URL, ready: @escaping () -> Void) { ready() }
}

extension LocalVideoPlayer: VideoFrameSource {}

/// Why a playback ended.
enum VideoStreamEnd: Equatable {
    case stopped            // Stop, another file, the app quitting
    case ended              // the end of the file
    case boardLeft          // a swipe, the board unplugged, or the lease ran out
    case busy(String)       // another stream had the board at the start (busy_by)
    case takenOver(String)  // another stream took the board (e.g. the Streaming test window)
    case failed(String)     // the player or a request failed; the message is for the user
}

enum VideoStreamState: Equatable {
    case idle
    case starting(URL)
    case playing(URL)
    case paused(URL)
    case finished(URL?, VideoStreamEnd)

    var url: URL? {
        switch self {
        case .idle: return nil
        case .starting(let u), .playing(let u), .paused(let u): return u
        case .finished(let u, _): return u
        }
    }

    var active: Bool {
        switch self {
        case .starting, .playing, .paused: return true
        case .idle, .finished: return false
        }
    }
}

/// Plays one video at a time on the board. Main thread only.
final class VideoStreamController {
    static let shared = VideoStreamController()
    static let app = "AI Face Video"   // not stream.USER_APP: that name belongs to the Streaming test window
    static let lease: Double = 5       // the board comes back this long after the app stops answering
    static let maxResends = 2          // a held frame lost or refused while paused goes again this often
    /// The 3D face (Face3D.swift): played like a video, with the source below.
    static let face3dURL = URL(string: "aiface-face3d:board")!
    /// Sources for links that are neither files nor YouTube; set once at launch.
    static var customSource: ((URL) -> VideoFrameSource?)?

    private let appName: String
    var onFrameReply: (([String:Any]) -> Void)?
    var onStateChange: ((VideoStreamState) -> Void)?
    private(set) var state: VideoStreamState = .idle
    var isYouTube: Bool { state.url.map { !$0.isFileURL && $0 != VideoStreamController.face3dURL } ?? false }
    var isFace3D: Bool { state.url == VideoStreamController.face3dURL }
    var displayName: String {
        title ?? (isYouTube ? "YouTube" : state.url?.lastPathComponent ?? "")
    }
    /// The source's title, kept after the playback ends (for Play again) until another video.
    private(set) var title: String?
    /// Whether this stream's board takes JPEG. A raw-only board (older firmware, or no memory for
    /// JPEG this stream) still plays, but only at the few frames per second raw pictures allow:
    /// not a 30 fps target.
    private(set) var jpeg = false
    private(set) var scaleMode: VideoScaleMode = .fit
    /// The sound plays on the Mac (the board has no speaker); muted until the user turns it on.
    private(set) var muted = true
    /// The last frame accepted by the board, sampled by the panel when it is visible.
    private(set) var previewImage: CGImage?
    /// Diagnostics: frames the board took, and pending requests superseded before
    /// sending. For a live rig the latter can be replaced before any drawing.
    private(set) var framesSent = 0, framesDropped = 0
    /// The server's words for the last end, when it gave any (e.g. "X is streaming to the board.").
    private(set) var message: String?
    /// Board measurement (AIFACE_VIDEO_STATS=1, docs/STREAMING_V3.md): at Stop or the end of the
    /// file the board's JPEG counters (/stream/stats) are read before the stop and logged with
    /// this playback's own counts. The last line, also for the checks; `lastStatsRead` only when
    /// the board answered with its frames and dropped counts.
    private(set) var lastStats: String?
    private(set) var lastStatsRead = false

    private let transport: VideoStreamTransport
    private let makeSource: (URL) -> VideoFrameSource
    private let keepaliveAfter: TimeInterval
    private let tick: TimeInterval
    private let logStats: Bool
    private var jpegSent = 0                    // of framesSent, the JPEG ones (the board counts only these)
    private var playedTime: CFTimeInterval = 0  // time in .playing, for the board's frames per second
    private var playingSince: CFTimeInterval?
    private var lastAck: CFTimeInterval?        // ACK gaps while playing, to spot stalls
    private var maxAckGap: CFTimeInterval = 0
    private var longAckGaps: [CFTimeInterval] = []   // played seconds at each gap over 100 ms
    private let encodeQueue = DispatchQueue(label: "AIFace.VideoStream.encode", qos: .userInitiated)

    private var generation: UInt64 = 0
    private var session: String?
    private var source: VideoFrameSource?
    private var encoder: StreamEncoder?     // this playback's; used only on encodeQueue
    private typealias Picture = (image: CGImage, rgb565: Data?)
    private var pending: (() -> Picture?)?  // only materialize the newest frame when ready to send
    private var held: Picture?              // the frame last sent: the board shows it while paused
    private var inFlight: UInt64?           // the one frame or keepalive request out now
    private var requestSeq: UInt64 = 0
    private var lastRequest: CFTimeInterval = 0
    private var timer: Timer?
    private var keepaliveFailures = 0
    private var resends = 0
    /// Pause was pressed while starting: the playback begins paused.
    private(set) var startPaused = false
    private var controlInFlight = 0         // starts and stops not answered yet
    private var afterControl: (() -> Void)? // the newest requested video or mode, once the board is free

    /// `keepaliveAfter`: seconds without a request before a keepalive (well inside the lease).
    init(transport: VideoStreamTransport = APIVideoStreamTransport(),
         makeSource: @escaping (URL) -> VideoFrameSource = { url in
             if url.isFileURL { return LocalVideoPlayer() }
             return VideoStreamController.customSource?(url) ?? YouTubeVideoPlayer()
         },
         keepaliveAfter: TimeInterval = 1.5, tick: TimeInterval = 0.5,
         appName: String = VideoStreamController.app,
         logStats: Bool = ProcessInfo.processInfo.environment["AIFACE_VIDEO_STATS"] == "1") {
        self.appName = appName
        self.transport = transport
        self.makeSource = makeSource
        self.keepaliveAfter = keepaliveAfter
        self.tick = tick
        self.logStats = logStats
    }

    // MARK: - Controls

    /// Plays `url` on the board in a new session, replacing what plays now.
    func play(_ url: URL) {
        if state.url != url { title = nil }   // Play again keeps the title while the link resolves
        finish(.stopped)
        generation &+= 1
        let gen = generation
        startPaused = false
        framesSent = 0
        framesDropped = 0
        jpegSent = 0
        playedTime = 0
        maxAckGap = 0
        longAckGaps = []
        setState(.starting(url))

        // A player per playback: frames an earlier one still had on its queue carry its generation.
        let player = makeSource(url)
        player.onFrame = { [weak self] frame in
            DispatchQueue.main.async { self?.offer(gen) { (frame.image, frame.rgb565) } }
        }
        player.onEnd = { [weak self] _ in
            DispatchQueue.main.async { if self?.generation == gen { self?.finish(.ended) } }
        }
        player.onError = { [weak self] error in
            DispatchQueue.main.async {
                if self?.generation == gen {
                    self?.finish(.failed(VideoStreamController.text(for: error, remote: !url.isFileURL)))
                }
            }
        }
        player.scaleMode = scaleMode
        player.isMuted = muted
        source = player
        player.prepare(url) { [weak self, weak player] in
            guard let self, self.generation == gen else { return }
            self.title = player?.title ?? self.title
            self.whenControlIdle { [weak self] in
                guard let self, self.generation == gen else { return }
                self.controlInFlight += 1
                self.transport.start(app: self.appName, lease: VideoStreamController.lease) { [weak self] ok, reply in
                    self?.started(gen, url: url, ok: ok, reply: reply)
                }
            }
            if self.title != nil, case .starting = self.state { self.onStateChange?(self.state) }   // shows the title
        }
    }

    /// Stops the player and the frames; keepalives hold the board, which keeps the last frame.
    func pause() {
        switch state {
        case .playing(let url):
            source?.pause()
            resends = 0
            setState(.paused(url))
        case .starting:
            startPaused = true
        default:
            break
        }
    }

    /// Goes on from where it paused.
    func resume() {
        switch state {
        case .paused(let url):
            source?.resume()
            setState(.playing(url))
        case .starting:
            startPaused = false
        default:
            break
        }
    }

    /// Fit or Fill. While paused the player renders the held frame once more, and that one goes.
    func setScaleMode(_ mode: VideoScaleMode) {
        scaleMode = mode
        source?.scaleMode = mode
    }

    func setMuted(_ on: Bool) {
        muted = on
        source?.isMuted = on
    }

    /// Ends the playback and gives the board back (the screen from before streaming).
    func stop() { finish(.stopped) }

    /// Wait for the stream to release the board before changing its mode. A later video
    /// start must likewise wait for the mode reply, or the change could end the new stream.
    func stopForModeChange(_ change: @escaping (@escaping () -> Void) -> Void) {
        stop()
        whenControlIdle { [weak self] in
            guard let self else { return }
            self.controlInFlight += 1
            change { [weak self] in self?.controlDone() }
        }
    }

    /// The app quits: the stop goes now, waiting briefly, since no run loop turns after this.
    /// If it does not arrive the lease ends the stream after `lease` seconds.
    func shutdown() {
        let last = session
        session = nil
        finish(.stopped)
        if let last { transport.stopNow(session: last, timeout: 1) }
    }

    // MARK: - Session

    private func started(_ gen: UInt64, url: URL, ok: Bool, reply: [String: Any]) {
        defer { controlDone() }
        let granted = ok ? reply["session"] as? String : nil
        guard generation == gen, case .starting = state else {
            if let granted { sendStop(granted) }   // stopped or replaced meanwhile: give the board back
            return
        }
        guard let granted else {
            if let app = reply["busy_by"] as? String {
                finish(.busy(app), message: reply["message"] as? String)
            } else {
                let message = reply["message"] as? String ?? L("Could not reach the AI Face server.")
                finish(.failed(message))
            }
            return
        }
        session = granted
        message = nil
        jpeg = (reply["formats"] as? [String] ?? []).contains("jpeg")
        let encoder = StreamEncoder(), allowed = jpeg
        encodeQueue.async { encoder.reset(jpegAllowed: allowed, jpegOnly: true) }
        self.encoder = encoder
        keepaliveFailures = 0
        lastRequest = CACurrentMediaTime()
        let t = Timer(timeInterval: tick, repeats: true) { [weak self] _ in self?.keepalive() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        source?.open(url, autoPlay: !startPaused)
        setState(startPaused ? .paused(url) : .playing(url))
    }

    /// Ends the playback: player, timer and frames go; the session is stopped unless the server
    /// already ended it or gave it to another stream.
    private func finish(_ end: VideoStreamEnd, message: String? = nil) {
        guard state.active else { return }
        let url = state.url
        generation &+= 1
        timer?.invalidate()
        timer = nil
        if let player = source {
            player.onFrame = nil
            player.onEnd = nil
            player.onError = nil
            player.stop()
        }
        source = nil
        encoder = nil
        pending = nil
        held = nil
        previewImage = nil
        inFlight = nil
        startPaused = false
        switch end {
        case .stopped, .ended:
            if let session {
                if logStats { sendStatsAndStop(session, counts: counts()) } else { sendStop(session) }
            }
        case .failed:
            if let session { sendStop(session) }
        case .boardLeft, .busy, .takenOver:
            break   // the stream is no longer ours: a stop would be refused anyway
        }
        session = nil
        jpeg = false
        if case .failed(let text) = end { self.message = text } else { self.message = message }
        setState(.finished(url, end))
    }

    private func sendStop(_ session: String) {
        controlInFlight += 1
        transport.send("stream/stop", session: session, body: Data(), contentType: "application/octet-stream") { [weak self] _, _ in
            self?.controlDone()   // the reply needs nothing: an old session cannot stop a newer one
        }
    }

    /// The board's counters first, then the stop (which ends them), as one control step.
    private func sendStatsAndStop(_ session: String, counts: String) {
        controlInFlight += 1
        transport.send("stream/stats", session: session, body: Data(), contentType: "application/octet-stream") { [weak self] ok, reply in
            let n = { (key: String) in (reply[key] as? Int).map(String.init) ?? "?" }
            var line = "AI Face Video stats: board frames=\(n("frames")) dropped=\(n("dropped")) " +
                "rx/dec/lcd=\(n("rx_us"))/\(n("dec_us"))/\(n("lcd_us")) us; \(counts)"
            let read = ok && reply["frames"] is Int && reply["dropped"] is Int
            if !read { line += "; stats failed: \(reply["message"] as? String ?? "?")" }
            NSLog("%@", line)
            self?.lastStats = line
            self?.lastStatsRead = read
            self?.sendStop(session)
            self?.controlDone()
        }
    }

    private var played: CFTimeInterval {
        playedTime + (playingSince.map { CACurrentMediaTime() - $0 } ?? 0)
    }

    private func counts() -> String {
        let at = longAckGaps.prefix(20).map { String(format: "%.1f", $0) }.joined(separator: ",")
        return "acked=\(framesSent) jpeg=\(jpegSent) superseded=\(framesDropped) " +
            String(format: "played=%.2f s ack_gap_max=%.0f ms gaps_over_100ms=%d", played, maxAckGap * 1000, longAckGaps.count) +
            (at.isEmpty ? "" : " at \(at) s")
    }

    /// No start or stop waiting for its reply (the bench ends only after the board took the stop).
    var controlIdle: Bool { controlInFlight == 0 }

    private func whenControlIdle(_ next: @escaping () -> Void) {
        if controlInFlight == 0 { next() } else { afterControl = next }
    }

    private func controlDone() {
        controlInFlight -= 1
        if controlInFlight == 0, let next = afterControl {
            afterControl = nil
            next()
        }
    }

    // MARK: - Frames

    /// A main-thread rig can keep animating while the board is busy. Replacing this
    /// request costs no drawing; pump runs the latest one on the main thread at ACK.
    func offerImage(from sender: VideoFrameSource, render: @escaping () -> CGImage?) {
        guard sender === source else { return }
        offer(generation) { render().map { ($0, nil) } }
    }

    private func offer(_ gen: UInt64, render: @escaping () -> Picture?) {
        guard gen == generation, session != nil else { return }
        if pending != nil { framesDropped += 1 }
        pending = render
        resends = 0
        pump()
    }

    /// Sends the newest frame when nothing is out: encoded off the main thread, one at a time.
    private func pump() {
        guard let session, inFlight == nil, let render = pending, let encoder else { return }
        pending = nil
        guard let frame = render() else { return }
        requestSeq &+= 1
        let seq = requestSeq, gen = generation
        inFlight = seq
        encodeQueue.async { [weak self] in
            let body: (body: Data, contentType: String)?
            do {
                if let raw = frame.rgb565 { body = encoder.next(raw, image: { frame.image }) }
                else { body = try encoder.nextImage(frame.image) }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.generation == gen, self.inFlight == seq else { return }
                    self.finish(.failed(L("The video stopped with an error.")))
                }
                return
            }
            DispatchQueue.main.async {
                guard let self, self.generation == gen, self.inFlight == seq else { return }
                self.held = frame
                guard let body else {   // JPEG mode and nothing changed: the board shows it already
                    self.inFlight = nil
                    self.lastAck = nil   // a still picture is not a stall
                    self.pump()
                    return
                }
                self.lastRequest = CACurrentMediaTime()
                let isJPEG = body.contentType == "image/jpeg"
                self.transport.send("stream/frame", session: session, body: body.body, contentType: body.contentType) { [weak self] ok, reply in
                    self?.frameReplied(gen, seq, encoder: encoder, jpeg: isJPEG, ok: ok, reply: reply)
                }
            }
        }
    }

    private func frameReplied(_ gen: UInt64, _ seq: UInt64, encoder: StreamEncoder, jpeg isJPEG: Bool,
                              ok: Bool, reply: [String: Any]) {
        guard gen == generation, inFlight == seq else { return }   // an earlier playback's or request's
        inFlight = nil
        let streaming = reply["streaming"] as? Bool
        if let app = reply["busy_by"] as? String {
            finish(.takenOver(app), message: reply["message"] as? String)
        } else if ok && streaming != false {
            onFrameReply?(reply)
            let lost = (reply["lost"] as? Bool) == true
            if !lost && (reply["bytes"] as? Int ?? 0) > 0 {
                previewImage = held?.image
                framesSent += 1
                if isJPEG { jpegSent += 1 }
                if case .playing = state {
                    let now = CACurrentMediaTime()
                    if let last = lastAck {
                        maxAckGap = max(maxAckGap, now - last)
                        if now - last > 0.1 { longAckGaps.append(played) }
                    }
                    lastAck = now
                }
            }
            encodeQueue.async { encoder.taken(lost: lost) }   // lost: the next one goes whole
            if lost { resendIfPaused() }
            pump()
        } else if !ok && isJPEG && streaming == true,
                  let reason = reply["reason"] as? String, reason == "jpeg_off" || reason == "bad_jpeg" {
            encodeQueue.async { [weak self] in
                let before = encoder.jpegAllowed
                if reason == "jpeg_off" { encoder.refuseJPEG() } else { encoder.refused() }   // 3 in a row: raw
                let allowed = encoder.jpegAllowed
                DispatchQueue.main.async {
                    guard let self, self.generation == gen else { return }
                    self.jpeg = allowed
                    // Just gone raw while paused with nothing out: the held frame goes once more,
                    // raw, even when its resends are used up (a frame out now is encoded raw already).
                    if before && !allowed, case .paused = self.state, self.inFlight == nil, self.pending == nil,
                       let held = self.held {
                        self.pending = { held }
                        self.pump()
                    }
                }
            }
            resendIfPaused()
            pump()
        } else if streaming == false {
            finish(.boardLeft, message: reply["message"] as? String)   // swiped away, unplugged, or the lease ran out
        } else {
            finish(.failed(reply["message"] as? String ?? L("Could not reach the AI Face server.")))
        }
    }

    /// While paused the board must keep the held frame: one that broke on the line or was
    /// refused goes again (whole), a few times at most.
    private func resendIfPaused() {
        guard case .paused = state, pending == nil, let held, resends < VideoStreamController.maxResends else { return }
        resends += 1
        pending = { held }
    }

    // MARK: - Lease

    /// Renews the lease when nothing went for a while (paused, or a still picture in JPEG mode).
    private func keepalive() {
        guard let session, inFlight == nil, CACurrentMediaTime() - lastRequest >= keepaliveAfter else { return }
        requestSeq &+= 1
        let seq = requestSeq, gen = generation
        inFlight = seq
        lastRequest = CACurrentMediaTime()
        transport.send("stream/keepalive", session: session, body: Data(), contentType: "application/octet-stream") { [weak self] ok, reply in
            guard let self, gen == self.generation, self.inFlight == seq else { return }
            self.inFlight = nil
            let streaming = reply["streaming"] as? Bool
            if let app = reply["busy_by"] as? String {
                self.finish(.takenOver(app), message: reply["message"] as? String)
            } else if ok && streaming == true {
                self.keepaliveFailures = 0
                self.pump()
            } else if streaming == false {
                self.finish(.boardLeft, message: reply["message"] as? String)
            } else {
                self.keepaliveFailures += 1   // the server did not answer: the lease still runs a while
                if self.keepaliveFailures >= 3 {
                    self.finish(.failed(reply["message"] as? String ?? L("Could not reach the AI Face server.")))
                } else {
                    self.pump()
                }
            }
        }
    }

    /// The player's error in the app's language (the panel adds what to do next).
    static func text(for error: VideoPlayerError, remote: Bool) -> String {
        switch error {
        case .unsupportedSource, .fileNotFound, .fileUnreadable:
            return L("Could not open this video file.")
        case .noVideoTrack:
            return L("This file has no video to play.")
        case .unsupportedCodec:
            return L("macOS cannot play this video's format.")
        case .playbackFailed(let message):
            return remote && !message.isEmpty ? message : L("The video stopped with an error.")
        }
    }

    private func setState(_ new: VideoStreamState) {
        guard new != state else { return }
        if case .playing = new {
            if playingSince == nil { playingSince = CACurrentMediaTime() }
        } else if let since = playingSince {
            playedTime += CACurrentMediaTime() - since
            playingSince = nil
            lastAck = nil   // a pause is not a stall
        }
        state = new
        onStateChange?(new)
    }
}
