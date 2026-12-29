// Headless checks of app/macos/VideoStream.swift (tests/test_stream_app.py), without a server,
// board or video file: a fake transport that answers like core/aiface/board.py (sessions, 409
// busy_by, streaming: false after a swipe) and can hold any reply back, and a fake player.
// Checks that late replies, frames and stops of an earlier playback never reach a newer one,
// that only the newest frame goes and one at a time, that a long pause is held by keepalives
// with Fit/Fill sent once, and the recovery rules for lost, bad_jpeg and jpeg_off.
import CoreGraphics
import Foundation

func fail(_ message: String) -> Never {
    fputs("FAIL: \(message)\n", stderr)
    exit(1)
}

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fail(message) }
}

/// Turns the main run loop until `condition` holds (or fails after `timeout`).
func spin(until condition: () -> Bool, timeout: TimeInterval = 3, _ what: String) {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { fail("timed out waiting for \(what)") }
        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
    }
}

func spin(for seconds: TimeInterval) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
}

// MARK: - Fakes

final class FakeTransport: VideoStreamTransport {
    final class Request {
        let path: String, session: String?, body: Data, contentType: String
        let done: (Bool, [String: Any]) -> Void
        var answered = false
        init(_ path: String, _ session: String?, _ body: Data, _ contentType: String, _ done: @escaping (Bool, [String: Any]) -> Void) {
            self.path = path; self.session = session; self.body = body; self.contentType = contentType; self.done = done
        }
    }
    var log: [Request] = []
    var hold: Set<String> = []                       // paths whose replies wait for answer()
    var frameScript: [(Bool, [String: Any])] = []     // replies for the next frames, before the server's
    var formats = ["rgb565le", "jpeg"]
    var owner: (app: String, session: String?)?       // who streams on the "server"
    var stoppedNow: [String] = []
    private var sessions = 0

    func start(app: String, lease: Double, done: @escaping (Bool, [String: Any]) -> Void) {
        record(Request("stream/start", nil, Data(), "application/json", done))
    }

    func send(_ path: String, session: String, body: Data, contentType: String, done: @escaping (Bool, [String: Any]) -> Void) {
        record(Request(path, session, body, contentType, done))
    }

    func stopNow(session: String, timeout: TimeInterval) { stoppedNow.append(session) }

    private func record(_ r: Request) {
        log.append(r)
        if !hold.contains(r.path) { answer(r) }
    }

    /// The reply board.py would give now (or the next scripted frame reply), delivered later on main.
    func answer(_ r: Request, _ forced: (Bool, [String: Any])? = nil) {
        check(!r.answered, "a request answered twice")
        r.answered = true
        let reply = forced ?? serve(r)
        DispatchQueue.main.async { r.done(reply.0, reply.1) }
    }

    private func serve(_ r: Request) -> (Bool, [String: Any]) {
        switch r.path {
        case "stream/start":
            if let o = owner, o.app != VideoStreamController.app {
                return (false, ["streaming": false, "busy_by": o.app, "message": "\(o.app) is streaming to the board."])
            }
            sessions += 1
            let s = "S\(sessions)"
            owner = (VideoStreamController.app, s)
            return (true, ["streaming": true, "session": s, "formats": formats])
        case "stream/stop":
            guard let o = owner else { return (true, ["streaming": false]) }
            if o.session != r.session { return (false, ["streaming": false, "busy_by": o.app]) }
            owner = nil
            return (true, ["streaming": false])
        default:
            if r.path == "stream/frame" && !frameScript.isEmpty { return frameScript.removeFirst() }
            guard let o = owner else { return (true, ["streaming": false, "message": "The board left the stream screen."]) }
            if o.session != r.session {
                return (false, ["streaming": false, "busy_by": o.app, "message": "\(o.app) is streaming to the board."])
            }
            return (true, ["streaming": true, "bytes": r.body.count])
        }
    }

    var waiting: [Request] { log.filter { !$0.answered } }
    func requests(_ path: String) -> [Request] { log.filter { $0.path == path } }
}

final class FakeSource: VideoFrameSource {
    var onFrame: ((VideoFrame) -> Void)?
    var onEnd: ((URL) -> Void)?
    var onError: ((VideoPlayerError) -> Void)?
    var opened: (URL, Bool)?
    var isMuted = true
    var paused = false, stopped = false, resumed = 0
    var lastFrame: VideoFrame?
    private let queue = DispatchQueue(label: "fake player")
    var scaleMode: VideoScaleMode = .fit {
        didSet {   // as LocalVideoPlayer: a paused player renders its held frame once in the new mode
            if paused && oldValue != scaleMode, let f = lastFrame { emit(frame(f.sequence + 100, mode: scaleMode)) }
        }
    }

    func open(_ url: URL, autoPlay: Bool) { opened = (url, autoPlay); paused = !autoPlay }
    func pause() { paused = true }
    func resume() { paused = false; resumed += 1 }
    func stop() { stopped = true }

    /// A frame from the player's queue, as LocalVideoPlayer delivers them.
    func emit(_ f: VideoFrame) {
        lastFrame = f
        let callback = onFrame
        queue.async { callback?(f) }
    }
    func end(_ url: URL) { let cb = onEnd; queue.async { cb?(url) } }
}

/// A 240x240 frame of one color (noise-free; `seq` sets the color so each one differs).
func frame(_ seq: UInt64, mode: VideoScaleMode = .fit) -> VideoFrame {
    let n = StreamEncoder.n
    let r = UInt8(truncatingIfNeeded: seq &* 53), g = UInt8(truncatingIfNeeded: seq &* 97), b = UInt8(truncatingIfNeeded: seq &* 31)
    let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.setFillColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: n, height: n))
    let v = (UInt16(r) >> 3) << 11 | (UInt16(g) >> 2) << 5 | UInt16(b) >> 3
    var rgb = Data(count: n * n * 2)
    rgb.withUnsafeMutableBytes { p in
        for i in 0..<(n * n) { p[i * 2] = UInt8(v & 255); p[i * 2 + 1] = UInt8(v >> 8) }
    }
    return VideoFrame(image: ctx.makeImage()!, rgb565: rgb, presentationTime: .zero, scaleMode: mode, sequence: seq)
}

let fileA = URL(fileURLWithPath: "/tmp/a.mp4"), fileB = URL(fileURLWithPath: "/tmp/b.mp4")

struct Rig {
    let transport = FakeTransport()
    var sources: [FakeSource] { box.sources }
    let box = SourceBox()
    let controller: VideoStreamController
    init(keepaliveAfter: TimeInterval = 10, tick: TimeInterval = 0.02, logStats: Bool = false) {
        let box = self.box
        controller = VideoStreamController(transport: transport, makeSource: { _ in box.make() },
                                           keepaliveAfter: keepaliveAfter, tick: tick, logStats: logStats)
    }
    var source: FakeSource { sources.last! }
    func playing(_ url: URL) -> Bool { controller.state == .playing(url) }
}

final class SourceBox {
    var sources: [FakeSource] = []
    func make() -> VideoFrameSource { let s = FakeSource(); sources.append(s); return s }
}

// MARK: - Checks

if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--youtube-smoke" {
    guard let link = YouTubeLink.canonicalURL(CommandLine.arguments[2]), var tools = YouTubeVideoTools.installed()
    else { fail("Public YouTube test needs a video link, yt-dlp, FFmpeg and Deno or Node") }
    tools.cache = URL(fileURLWithPath: CommandLine.arguments[3]).appendingPathComponent("yt-dlp")
    let transport = FakeTransport()
    let source = YouTubeVideoPlayer(tools: tools)
    let player = VideoStreamController(transport: transport, makeSource: { _ in source })
    player.play(link)
    let deadline = Date().addingTimeInterval(110)
    while (player.framesSent < 10 || source.audio?.scheduledFrames ?? 0 < 4800),
          player.state.active, Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    let sent = player.framesSent, state = player.state
    let audioFrames = source.audio?.scheduledFrames ?? 0
    player.stop()
    spin(for: 1.1)
    guard sent >= 10, audioFrames >= 4800 else {
        fail("Public YouTube playback: \(sent) video frames, \(audioFrames) PCM frames, \(state)")
    }
    print("Public YouTube video: OK (\(sent) frames acknowledged, \(audioFrames) PCM frames)")
    exit(0)
}

// The browser-free source runs the two tools, paces their raw frames, and can redraw while paused.
do {
    let link = YouTubeLink.canonicalURL("  https://youtu.be/dQw4w9WgXcQ?list=ignored  ")!
    check(link.absoluteString == "https://www.youtube.com/watch?v=dQw4w9WgXcQ", "wrong canonical YouTube URL")
    check(YouTubeLink.canonicalURL("https://m.youtube.com/shorts/dQw4w9WgXcQ") == link, "Shorts URL rejected")
    for alike in ["youtu.be/dQw4w9WgXcQ", "www.youtube.com/watch?v=dQw4w9WgXcQ", "http://youtu.be/dQw4w9WgXcQ",
                  "https://music.youtube.com/watch?v=dQw4w9WgXcQ&si=x", "https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ"] {
        check(YouTubeLink.canonicalURL(alike) == link, "rejected a YouTube link: \(alike)")
    }
    for fragment in ["v=dQw4w9WgXcQ", "?v=dQw4w9WgXcQ", "watch?v=dQw4w9WgXcQ"] {
        check(YouTubeLink.canonicalURL(fragment) == link, "address fragment was not recovered")
    }
    let browserURL = "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=10"
    check(YouTubeLink.pastedURL(url: browserURL, text: "v=dQw4w9WgXcQ") == browserURL,
          "browser URL should be preferred and displayed in full")
    check(YouTubeLink.pastedURL(url: "https://example.com", text: "?v=dQw4w9WgXcQ") == link.absoluteString,
          "plain-text address fragment was not recovered")
    for invalid in ["https://www.youtube.com/playlist?list=abc", "https://youtube.com.example/watch?v=dQw4w9WgXcQ",
                    "https://account@www.youtube.com/watch?v=dQw4w9WgXcQ", "https://youtu.be/too-short",
                    "dQw4w9WgXcQ", "ftp://youtu.be/dQw4w9WgXcQ", "https://www.youtube-nocookie.com/watch?v=dQw4w9WgXcQ"] {
        check(YouTubeLink.canonicalURL(invalid) == nil, "accepted an invalid YouTube link")
    }

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    func tool(_ name: String, _ script: String) throws -> URL {
        let path = directory.appendingPathComponent(name)
        try ("#!/bin/sh\n" + script + "\n").write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        return path
    }
    let resolver = try tool("resolve", #"""
        printf '%s\n' '{"url":"https://r1.googlevideo.com/videoplayback?id=fixture","title":"Fixture","width":8,"height":4,"live_status":"not_live"}'
        """#)
    let decoder = try tool("decode", #"exec /bin/cat "$0.frames""#)
    let bytes = Data(Array(repeating: [UInt8(80), 120, 200, 255], count: 8 * 4 * 6).flatMap { $0 })
    try bytes.write(to: decoder.appendingPathExtension("frames"))
    let player = YouTubeVideoPlayer(tools: YouTubeVideoTools(resolver: resolver, decoder: decoder, runtime: "node:/unused"))
    var frames: [VideoFrame] = []
    var ended: URL?
    player.onFrame = { frames.append($0) }
    player.onEnd = { ended = $0 }
    player.onError = { fail("YouTube fixture: \($0)") }
    player.open(link, autoPlay: false)
    spin(until: { frames.count == 1 }, "initial YouTube still")
    check(player.title == "Fixture" && frames[0].scaleMode == .fit, "YouTube source metadata")
    player.scaleMode = .fill
    spin(until: { frames.count == 2 }, "paused YouTube framing")
    check(frames[0].presentationTime == frames[1].presentationTime && frames[1].scaleMode == .fill,
          "framing advanced the paused video")
    spin(for: 0.08)
    check(frames.count == 2 && ended == nil, "a paused YouTube video advanced")
    player.resume()
    spin(until: { ended != nil }, "end of YouTube video")
    check(ended == link && frames.count == 7 && frames.last?.presentationTime.value == 5,
          "the YouTube source lost or repeated frames")

    let transport = FakeTransport()
    let controller = VideoStreamController(transport: transport, makeSource: { _ in YouTubeVideoPlayer(tools: nil) })
    controller.play(link)
    spin(until: { !controller.state.active }, "failed start")
    let setup = L("Install the YouTube playback tools in Terminal: brew install yt-dlp ffmpeg deno")
    check(controller.state == .finished(link, .failed(setup)), "missing tools did not show the setup message")
    check(transport.log.isEmpty, "the board was taken for a link that could not play")

    let live = try tool("resolve-live", #"printf '%s\n' '{"live_status":"is_live"}'"#)
    let liveController = VideoStreamController(transport: transport, makeSource: { _ in
        YouTubeVideoPlayer(tools: YouTubeVideoTools(resolver: live, decoder: decoder, runtime: "node:/unused"))
    })
    liveController.play(link)
    spin(until: { !liveController.state.active }, "live stream rejected")
    let liveMessage = L("YouTube did not provide a playable live video format.")
    check(liveController.state == .finished(link, .failed(liveMessage)) && transport.log.isEmpty,
          "live metadata without a playable format should fail before taking the board")

    let liveHLS = try tool("resolve-live-hls", #"""
        printf '%s\n' "$@" > "$0.args"
        printf '%s\n' '{"url":"https://manifest.googlevideo.com/api/manifest/hls_playlist/fixture.m3u8","width":8,"height":4,"live_status":"is_live","protocol":"m3u8_native","acodec":"aac"}'
        """#)
    do {
        let realDecoder = CommandLine.arguments.count > 1 ? URL(fileURLWithPath: CommandLine.arguments[1]) : decoder
        let hlsPlayer = YouTubeVideoPlayer(tools: YouTubeVideoTools(resolver: liveHLS, decoder: realDecoder, runtime: "node:/unused"))
        var hlsFrames = 0
        hlsPlayer.onFrame = { _ in hlsFrames += 1 }
        hlsPlayer.onError = { fail("YouTube HLS fixture: \($0)") }
        hlsPlayer.open(link, autoPlay: true)
        spin(until: { hlsFrames >= 3 }, timeout: 10, "FFmpeg frames from a live HLS playlist")
        if CommandLine.arguments.count > 1 {
            spin(until: { (hlsPlayer.audio?.scheduledFrames ?? 0) > 4800 }, timeout: 10, "audio from the live HLS playlist")
            guard let audio = hlsPlayer.audio else { fail("the live playlist lost its audio output") }
            check(audio.isMuted && audio.isPlaying, "YouTube must start muted with the audio clock running")
            hlsPlayer.pause()
            hlsPlayer.isMuted = false
            check(!audio.isPlaying && !audio.isMuted, "unmuting must not resume a paused video")
            hlsPlayer.isMuted = true
            hlsPlayer.resume()
            spin(until: { audio.isPlaying }, "the audio clock after resume")
            check(audio.isMuted && hlsPlayer.audio === audio, "mute and resume restarted the decoder")
            hlsPlayer.stop()
            check(!audio.isPlaying && !FileManager.default.fileExists(atPath: audio.pipe.path),
                  "stopping must release the audio output")
            print("YouTube HLS over HTTPS: OK")
        } else {
            hlsPlayer.stop()
        }
    }

    // The link is resolved before the board is taken; the title stays after the end.
    let slow = try tool("resolve-slow", "sleep 0.3\nexec \"\(resolver.path)\"")
    let tools = YouTubeVideoTools(resolver: slow, decoder: decoder, runtime: "node:/unused")
    let resolving = VideoStreamController(transport: transport, makeSource: { _ in YouTubeVideoPlayer(tools: tools) })
    resolving.play(link)
    spin(for: 0.15)
    check(transport.log.isEmpty && resolving.displayName == "YouTube", "the board was taken while the link resolved")
    spin(until: { resolving.state == .playing(link) }, "YouTube start after resolving")
    check(transport.requests("stream/start").count == 1 && resolving.displayName == "Fixture", "YouTube title while playing")
    spin(until: { resolving.state == .finished(link, .ended) }, "YouTube end on the board")
    check(resolving.displayName == "Fixture" && transport.owner == nil, "the title went with the end")

    // A decoder that breaks off mid-video is replaced once: resolved again, on from the frame shown.
    let flaky = try tool("decode-flaky", #"""
        printf '%s\n' "$@" > "$0.args"
        if [ -e "$0.broke" ]; then exec /bin/cat "$0.rest"; fi
        : > "$0.broke"
        /bin/cat "$0.first"
        exit 1
        """#)
    let frameBytes = 8 * 4 * 4
    try bytes.prefix(frameBytes * 3).write(to: flaky.appendingPathExtension("first"))
    try bytes.prefix(frameBytes * 2).write(to: flaky.appendingPathExtension("rest"))
    let recovering = YouTubeVideoPlayer(tools: YouTubeVideoTools(resolver: resolver, decoder: flaky, runtime: "node:/unused"))
    var times: [Int64] = []
    var recovered: URL?
    recovering.onFrame = { times.append($0.presentationTime.value) }
    recovering.onEnd = { recovered = $0 }
    recovering.onError = { fail("YouTube recovery: \($0)") }
    recovering.open(link, autoPlay: true)
    spin(until: { recovered != nil }, "end after a replaced decoder")
    let args = (try? String(contentsOf: flaky.appendingPathExtension("args"), encoding: .utf8)) ?? ""
    check(times == [0, 1, 2, 3, 4] && args.contains("-ss\n0.100\n"), "replaced decoder: \(times) \(args)")

    let retry = try tool("decode-retry", #"""
        if [ -e "$0.tried" ]; then exec /bin/cat "$0.frames"; fi
        : > "$0.tried"
        exit 1
        """#)
    try bytes.write(to: retry.appendingPathExtension("frames"))
    let retrying = YouTubeVideoPlayer(tools: YouTubeVideoTools(resolver: resolver, decoder: retry, runtime: "node:/unused"))
    var retryFrames = 0
    var retryEnd: URL?
    retrying.onFrame = { _ in retryFrames += 1 }
    retrying.onEnd = { retryEnd = $0 }
    retrying.onError = { fail("YouTube first-frame recovery: \($0)") }
    retrying.open(link, autoPlay: true)
    spin(until: { retryEnd != nil }, "first-frame recovery")
    check(retryFrames == 6, "the refreshed link lost frames")

    // A decoder that cannot produce a first frame fails after one fresh media URL.
    let broken = try tool("decode-broken", #"""
        printf x >> "$0.tries"
        printf '%s\n' 'https://r1.googlevideo.com/video?private=never-display-this: Server returned 403 Forbidden' >&2
        exit 1
        """#)
    let failing = YouTubeVideoPlayer(tools: YouTubeVideoTools(resolver: resolver, decoder: broken, runtime: "node:/unused"))
    var failure: VideoPlayerError?
    failing.onError = { failure = $0 }
    failing.open(link, autoPlay: true)
    spin(until: { failure != nil }, "error from a decoder that never decodes")
    let tries = try String(contentsOf: broken.appendingPathExtension("tries"), encoding: .utf8)
    check(tries == "xx", "first-frame decoder failure should retry once")
    check(failure == .playbackFailed(L("YouTube denied access to this video stream.")), "URL-free FFmpeg diagnostic")

    // A failed HTTPS format should retry with an available HLS variant for the same recording.
    let fallbackResolver = try tool("resolve-fallback", #"""
        while [ "$#" -gt 0 ] && [ "$1" != "-f" ]; do shift; done
        case "$2" in
            'b[protocol^=m3u8]'*) printf '%s\n' '{"url":"https://manifest.googlevideo.com/fixture.m3u8","width":8,"height":4,"live_status":"not_live","protocol":"m3u8"}' ;;
            *) printf '%s\n' '{"url":"https://r1.googlevideo.com/fixture","width":8,"height":4,"live_status":"not_live","protocol":"https"}' ;;
        esac
        """#)
    let fallbackDecoder = try tool("decode-fallback", #"""
        while [ "$#" -gt 0 ] && [ "$1" != "-i" ]; do shift; done
        case "$2" in
            *.m3u8) exec /bin/cat "$0.frames" ;;
            *) exit 1 ;;
        esac
        """#)
    try bytes.write(to: fallbackDecoder.appendingPathExtension("frames"))
    let fallback = YouTubeVideoPlayer(tools: YouTubeVideoTools(resolver: fallbackResolver, decoder: fallbackDecoder, runtime: "node:/unused"))
    var fallbackFrames = 0
    var fallbackEnd: URL?
    fallback.onFrame = { _ in fallbackFrames += 1 }
    fallback.onEnd = { fallbackEnd = $0 }
    fallback.onError = { fail("recorded YouTube HLS fallback: \($0)") }
    fallback.open(link, autoPlay: true)
    spin(until: { fallbackEnd != nil }, "alternate HLS video format")
    check(fallbackFrames == 6, "recorded HLS fallback returned the wrong number of frames")

    // A direct audio URL can fail even when the corresponding HLS audio rendition is playable.
    let audioResolver = try tool("resolve-audio-fallback", #"""
        while [ "$#" -gt 0 ] && [ "$1" != "-f" ]; do shift; done
        case "$2" in
            'b[protocol^=m3u8]'*) printf '%s\n' '{"title":"HLS","width":8,"height":4,"live_status":"not_live","requested_formats":[{"url":"https://manifest.googlevideo.com/video.m3u8","protocol":"m3u8_native","acodec":"none"},{"url":"https://manifest.googlevideo.com/audio.m3u8","protocol":"m3u8_native","vcodec":"none"}]}' ;;
            *) printf '%s\n' '{"title":"HTTPS","width":8,"height":4,"live_status":"not_live","requested_formats":[{"url":"https://r1.googlevideo.com/video","protocol":"https","acodec":"none"},{"url":"https://r1.googlevideo.com/audio","protocol":"https","acodec":"opus"}]}' ;;
        esac
        """#)
    let audioDecoder = try tool("decode-audio-fallback", #"""
        case " $* " in
            *" -i https://manifest.googlevideo.com/audio.m3u8 "*" -map 1:a:0 "*)
                for output in "$@"; do :; done
                /bin/dd if=/dev/zero of="$output" bs=8192 count=4 2>/dev/null || exit 1
                exec /bin/cat "$0.frames"
                ;;
            *) exit 1 ;;
        esac
        """#)
    try bytes.write(to: audioDecoder.appendingPathExtension("frames"))
    let audioFallback = YouTubeVideoPlayer(tools: YouTubeVideoTools(resolver: audioResolver, decoder: audioDecoder,
                                                                   runtime: "node:/unused"))
    var audioFallbackFrames = 0
    var receivedFallbackAudio = false
    audioFallback.onFrame = { [weak audioFallback] _ in
        audioFallbackFrames += 1
        receivedFallbackAudio = receivedFallbackAudio || (audioFallback?.audio?.scheduledFrames ?? 0) > 0
    }
    audioFallback.onError = { fail("YouTube audio fallback: \($0)") }
    audioFallback.open(link, autoPlay: true)
    spin(until: { audioFallbackFrames >= 3 && receivedFallbackAudio }, "separate HLS audio rendition after direct input fails")
    audioFallback.stop()

    // A video stream shorter than the reported length: after one retry finds no more frames it ends,
    // not fails. The resolver gets its own cache folder.
    let longer = try tool("resolve-long", #"""
        printf '%s\n' "$@" > "$0.args"
        printf '%s\n' '{"url":"https://r1.googlevideo.com/videoplayback?id=fixture","width":8,"height":4,"duration":60,"live_status":"not_live"}'
        """#)
    let short = try tool("decode-short", #"""
        if [ -e "$0.done" ]; then exit 0; fi
        : > "$0.done"
        exec /bin/cat "$0.frames"
        """#)
    try bytes.prefix(frameBytes * 2).write(to: short.appendingPathExtension("frames"))
    var shortTools = YouTubeVideoTools(resolver: longer, decoder: short, runtime: "node:/unused")
    shortTools.cache = directory.appendingPathComponent("cache")
    let shorter = YouTubeVideoPlayer(tools: shortTools)
    var shortEnd: URL?
    shorter.onEnd = { shortEnd = $0 }
    shorter.onError = { fail("short YouTube stream: \($0)") }
    shorter.open(link, autoPlay: true)
    spin(until: { shortEnd != nil }, "end of a stream shorter than its length")
    let resolverArgs = (try? String(contentsOf: longer.appendingPathExtension("args"), encoding: .utf8)) ?? ""
    check(resolverArgs.contains("--cache-dir\n\(shortTools.cache.path)\n") && !resolverArgs.contains("--no-cache-dir"),
          "yt-dlp cache folder: \(resolverArgs)")
}

// A stalled board must not cause speculative drawing. At ACK only the last request
// runs, with the encoder already in raw mode if the board just refused JPEG.
do {
    let rig = Rig()
    rig.transport.hold = ["stream/frame"]
    rig.controller.play(fileA)
    spin(until: { rig.playing(fileA) }, "start live rig")
    let source = rig.source
    var draws: [UInt64] = []
    for k: UInt64 in 1...8 {
        rig.controller.offerImage(from: source) {
            check(Thread.isMainThread, "drawing off main")
            draws.append(k)
            return frame(k).image
        }
    }
    spin(until: { rig.transport.waiting.count == 1 }, "first image")
    check(draws == [1] && rig.transport.waiting[0].contentType == "image/jpeg", "rendered before ACK")
    rig.transport.answer(rig.transport.waiting[0], (false, ["reason": "jpeg_off", "streaming": true]))
    spin(until: { rig.transport.waiting.count == 1 }, "latest image")
    check(draws == [1,8] && rig.controller.framesDropped == 6, "obsolete draws")
    check(rig.transport.waiting[0].body == StreamEncoder.rgb565(frame(8).image), "wrong raw fallback")
    rig.controller.offerImage(from: source) { fail("rendered after stop") }
    rig.controller.stop()
    rig.transport.answer(rig.transport.waiting[0])
    rig.controller.play(fileB)
    spin(until: { rig.playing(fileB) }, "replace live rig")
    rig.controller.offerImage(from: source) { fail("accepted a stale source") }
    rig.controller.stop()
}

// Only the newest frame goes, one at a time, while a frame's reply is slow.
do {
    let rig = Rig()
    rig.transport.formats = ["rgb565le"]   // raw: each body is the frame itself
    rig.controller.play(fileA)
    spin(until: { rig.playing(fileA) }, "start")
    check(rig.transport.requests("stream/start").count == 1, "one start")
    check(rig.source.opened?.0 == fileA && rig.source.opened?.1 == true, "player opened, playing")
    check(!rig.controller.jpeg, "unexpected JPEG on a raw-only board")
    rig.transport.hold = ["stream/frame"]
    let first = frame(1)
    rig.source.emit(first)
    spin(until: { rig.transport.requests("stream/frame").count == 1 }, "first frame")
    check(rig.controller.previewImage == nil, "preview showed a frame before its reply")
    for k in 2...5 { rig.source.emit(frame(UInt64(k))) }
    spin(for: 0.1)
    check(rig.transport.requests("stream/frame").count == 1, "a second frame went while one was out")
    check(rig.transport.requests("stream/frame")[0].session == "S1", "frame without its session")
    rig.transport.answer(rig.transport.waiting[0])
    spin(until: { rig.transport.requests("stream/frame").count == 2 }, "next frame")
    check(rig.controller.previewImage === first.image, "an in-flight frame replaced the accepted preview")
    check(rig.transport.requests("stream/frame")[1].body == frame(5).rgb565, "not the newest frame after the slow one")
    check(rig.controller.framesDropped == 3, "dropped \(rig.controller.framesDropped), wanted 3")
    rig.transport.answer(rig.transport.waiting[0])
    spin(until: { rig.controller.framesSent == 2 }, "both counted")
    let lastPreview = rig.controller.previewImage
    check(lastPreview === rig.source.lastFrame?.image, "preview did not follow accepted frames")
    rig.controller.pause()
    check(rig.controller.previewImage === lastPreview, "pause cleared the preview")
    rig.controller.stop()
    check(rig.controller.previewImage == nil, "stop did not clear the preview")
}

// A slow frame reply, player frame and stop of the first playback do not reach the second.
do {
    let rig = Rig()
    rig.controller.play(fileA)
    spin(until: { rig.playing(fileA) }, "start A")
    let first = rig.source
    rig.transport.hold = ["stream/frame", "stream/stop"]
    first.emit(frame(1))
    spin(until: { rig.transport.requests("stream/frame").count == 1 }, "frame of A")
    let slowFrame = rig.transport.waiting[0]
    rig.controller.play(fileB)   // a new file: stop(S1), then start, in this order
    check(first.stopped && first.onFrame == nil, "the first player was not stopped")
    check(rig.transport.requests("stream/stop").map(\.session) == ["S1"], "stop of A")
    spin(for: 0.05)
    check(rig.transport.requests("stream/start").count == 1, "the new start went before the old stop was answered")
    rig.transport.hold = ["stream/frame"]
    rig.transport.answer(rig.transport.requests("stream/stop")[0])
    spin(until: { rig.playing(fileB) }, "start B")
    let order = rig.transport.log.map(\.path)
    check(order.lastIndex(of: "stream/stop")! < order.lastIndex(of: "stream/start")!, "start before the old stop")
    check(rig.sources.count == 2 && rig.source !== first, "a new player per playback")
    rig.transport.answer(slowFrame, (true, ["streaming": false, "bytes": 0]))   // A's frame answers at last
    first.emit(frame(9))                                                       // and A's player had one more
    spin(for: 0.1)
    check(rig.playing(fileB), "a late reply of A ended B: \(rig.controller.state)")
    check(rig.transport.requests("stream/frame").count == 1, "A's late frame went in B's session")
    rig.source.emit(frame(2))
    spin(until: { rig.transport.requests("stream/frame").count == 2 }, "frame of B")
    check(rig.transport.requests("stream/frame")[1].session == "S2", "B's frame without B's session")
    rig.transport.answer(rig.transport.waiting[0])
    spin(until: { rig.controller.framesSent == 1 }, "B's frame counted (A's never)")
    rig.controller.stop()
    spin(until: { rig.transport.owner == nil }, "board back after Stop")
}

// Stopping while the start is out: the session that comes back is stopped, no player opens.
do {
    let rig = Rig()
    rig.transport.hold = ["stream/start"]
    rig.controller.play(fileA)
    rig.controller.stop()
    check(rig.controller.state == .finished(fileA, .stopped), "not stopped")
    rig.transport.answer(rig.transport.waiting[0])
    spin(until: { rig.transport.requests("stream/stop").count == 1 }, "stop of the late session")
    check(rig.transport.requests("stream/stop")[0].session == "S1", "late session not stopped")
    check(rig.sources.count == 1 && rig.source.opened == nil && rig.source.stopped, "a player opened after Stop")
    spin(until: { rig.transport.owner == nil }, "board back")
}

// A mode switch waits for a late start to release the board. A new video waits for the switch.
do {
    let rig = Rig()
    rig.transport.hold = ["stream/start", "stream/stop"]
    rig.controller.play(fileA)
    var finishMode: (() -> Void)?
    rig.controller.stopForModeChange { done in finishMode = done }
    check(rig.controller.state == .finished(fileA, .stopped), "the mode switch was treated as a playback error")
    check(finishMode == nil, "the mode changed before the pending start answered")
    rig.transport.answer(rig.transport.waiting[0])
    spin(until: { rig.transport.requests("stream/stop").count == 1 }, "stop of the late session")
    check(finishMode == nil, "the mode changed before the stop answered")
    rig.transport.answer(rig.transport.waiting[0])
    spin(until: { finishMode != nil }, "mode change after the stop")
    rig.transport.hold = []
    rig.controller.play(fileB)
    check(rig.transport.requests("stream/start").count == 1, "the new start went before the mode reply")
    finishMode?()
    spin(until: { rig.playing(fileB) }, "start B after the mode change")
    rig.controller.stop()
    spin(until: { rig.controller.controlIdle }, "stop of B")
}

// Choosing another video supersedes a mode change that has not gone out yet.
do {
    let rig = Rig()
    rig.controller.play(fileA)
    spin(until: { rig.playing(fileA) }, "start A")
    rig.transport.hold = ["stream/stop"]
    rig.controller.stopForModeChange { _ in fail("a superseded mode change went out") }
    rig.controller.play(fileB)
    rig.transport.hold = []
    rig.transport.answer(rig.transport.waiting[0])
    spin(until: { rig.playing(fileB) }, "start B instead of changing mode")
    rig.controller.stop()
    spin(until: { rig.controller.controlIdle }, "stop of B")
}

// A swipe (or unplugging) ends the playback without a stop; the next one starts a new session.
do {
    let rig = Rig()
    rig.controller.play(fileA)
    spin(until: { rig.playing(fileA) }, "start")
    rig.transport.owner = nil   // the board left the stream screen
    rig.source.emit(frame(1))
    spin(until: { rig.controller.state == .finished(fileA, .boardLeft) }, "board left")
    check(rig.controller.message == "The board left the stream screen.", "swipe message: \(rig.controller.message ?? "nil")")
    check(rig.source.stopped, "player still running after a swipe")
    let count = rig.transport.log.count
    rig.source.emit(frame(2))
    spin(for: 0.1)
    check(rig.transport.log.count == count, "requests after the playback ended")
    check(rig.transport.requests("stream/stop").isEmpty, "a stop for a stream the board ended")
    rig.controller.play(fileA)
    spin(until: { rig.playing(fileA) }, "start again")
    check(rig.transport.requests("stream/start").count == 2 && rig.transport.owner?.session == "S2", "new session")
    check(rig.controller.framesSent == 0 && rig.controller.framesDropped == 0, "counts of the last playback carried over")
    rig.controller.stop()
}

// The Streaming test window takes over during a pause: the playback ends on the next keepalive
// (409 busy_by) without a stop, which could not stop the window anyway.
do {
    let rig = Rig(keepaliveAfter: 0.05)
    rig.controller.play(fileA)
    spin(until: { rig.playing(fileA) }, "start")
    rig.controller.pause()
    rig.transport.owner = ("AI Face", nil)
    spin(until: { rig.controller.state == .finished(fileA, .takenOver("AI Face")) }, "taken over")
    check(rig.transport.requests("stream/stop").isEmpty, "a stop after the window took over")
    check(rig.controller.message == "AI Face is streaming to the board.", "takeover message: \(rig.controller.message ?? "nil")")
    check(rig.source.stopped, "player still running")
    rig.controller.play(fileB)
    spin(until: { rig.controller.state == .finished(fileB, .busy("AI Face")) }, "busy while the window streams")
    check(rig.controller.message == "AI Face is streaming to the board.", "busy_by message: \(rig.controller.message ?? "nil")")
    check(rig.sources.count == 2 && rig.source.opened == nil && rig.source.stopped, "a player opened while busy")
    rig.transport.owner = nil   // the window stopped
    rig.controller.play(fileB)
    spin(until: { rig.playing(fileB) }, "start after the window stopped")
    rig.controller.stop()
}

// A pause longer than the lease: keepalives only, Fit/Fill sends the held frame once, Resume
// goes on with the same player.
do {
    let rig = Rig(keepaliveAfter: 0.05)
    rig.transport.formats = ["rgb565le"]
    rig.controller.play(fileA)
    spin(until: { rig.playing(fileA) }, "start")
    let player = rig.source
    player.emit(frame(1))
    spin(until: { rig.controller.framesSent == 1 }, "a frame")
    rig.controller.pause()
    check(player.paused && rig.controller.state == .paused(fileA), "not paused")
    let frames = rig.transport.requests("stream/frame").count
    spin(for: 0.6)   // the fake's lease would be long over without keepalives
    let keepalives = rig.transport.requests("stream/keepalive")
    check(keepalives.count >= 5, "only \(keepalives.count) keepalives in a long pause")
    check(keepalives.allSatisfy { $0.session == "S1" }, "keepalive without its session")
    check(rig.transport.requests("stream/frame").count == frames, "frames went while paused")
    rig.controller.setScaleMode(.fill)
    spin(until: { rig.transport.requests("stream/frame").count == frames + 1 }, "the held frame in Fill")
    spin(for: 0.2)
    check(rig.transport.requests("stream/frame").count == frames + 1, "Fill sent more than once")
    check(rig.controller.state == .paused(fileA), "Fill ended the pause")
    rig.controller.resume()
    check(player.resumed == 1 && rig.sources.count == 1 && rig.playing(fileA), "resume did not go on with the same player")
    // A held frame lost on the line while paused goes again, whole.
    rig.controller.pause()
    rig.transport.frameScript = [(true, ["streaming": true, "bytes": 0, "lost": true])]
    rig.controller.setScaleMode(.fit)
    spin(until: { rig.transport.requests("stream/frame").count == frames + 3 }, "the lost held frame again")
    let last2 = rig.transport.requests("stream/frame").suffix(2).map(\.body)
    check(last2[0] == last2[1], "the resend was not the held frame")
    rig.controller.stop()
    check(rig.transport.requests("stream/stop").last?.session == "S1", "stop with its session")
    let after = rig.transport.log.count
    spin(for: 0.2)
    check(rig.transport.log.count == after, "keepalives after Stop")
}

// JPEG: bad_jpeg once goes on, jpeg_off goes raw, lost goes on; the encoder runs off the main thread.
do {
    let rig = Rig()
    rig.controller.play(fileA)
    spin(until: { rig.playing(fileA) }, "start")
    check(rig.controller.jpeg, "did not negotiate JPEG")
    var k: UInt64 = 1
    func next() {
        let before = rig.transport.requests("stream/frame").count
        rig.source.emit(frame(k)); k += 1
        spin(until: { rig.transport.requests("stream/frame").count == before + 1 && rig.transport.waiting.isEmpty }, "frame \(k)")
        spin(for: 0.02)
    }
    for _ in 0..<3 { next() }
    check(rig.transport.requests("stream/frame").last?.contentType == "image/jpeg", "no JPEG while everything changes")
    rig.transport.frameScript = [(false, ["streaming": true, "reason": "bad_jpeg", "message": "bad"])]
    next()
    next()
    check(rig.playing(fileA) && rig.controller.jpeg, "one bad_jpeg ended JPEG or the playback")
    check(rig.transport.requests("stream/frame").last?.contentType == "image/jpeg", "JPEG stopped after one bad_jpeg")
    rig.transport.frameScript = [(true, ["streaming": true, "bytes": 0, "lost": true])]
    next()
    check(rig.playing(fileA), "a lost frame ended the playback")
    rig.transport.frameScript = [(false, ["streaming": true, "reason": "jpeg_off", "message": "no JPEG"])]
    next()
    spin(until: { !rig.controller.jpeg }, "jpeg_off seen")
    next()
    check(rig.transport.requests("stream/frame").last?.contentType == "application/octet-stream", "JPEG after jpeg_off")
    check(rig.playing(fileA) && !rig.controller.jpeg, "jpeg_off: raw, playing")
    rig.controller.stop()
}

// Three bad_jpeg in a row: raw from then on (StreamEncoder.maxRefused), the playback goes on.
do {
    let rig = Rig()
    rig.controller.play(fileA)
    spin(until: { rig.playing(fileA) }, "start")
    var k: UInt64 = 1, refusals = 0
    for _ in 0..<12 {
        let before = rig.transport.requests("stream/frame").count
        if rig.transport.requests("stream/frame").last?.contentType == "image/jpeg" && refusals < 3 {
            rig.transport.frameScript = [(false, ["streaming": true, "reason": "bad_jpeg"])]   // the next one is JPEG too
            refusals += 1
        }
        rig.source.emit(frame(k)); k += 1
        spin(until: { rig.transport.requests("stream/frame").count == before + 1 && rig.transport.waiting.isEmpty }, "frame (3 bad_jpeg loop)")
        spin(for: 0.02)
    }
    check(!rig.controller.jpeg && rig.playing(fileA), "three bad_jpeg did not go raw")
    rig.controller.stop()
}

// Paused in JPEG mode, Fit/Fill's frame refused three times: it goes raw then, once more.
do {
    let rig = Rig()
    rig.controller.play(fileA)
    spin(until: { rig.playing(fileA) }, "start")
    for k in UInt64(1)...3 {
        let before = rig.transport.requests("stream/frame").count
        rig.source.emit(frame(k))
        spin(until: { rig.transport.requests("stream/frame").count == before + 1 && rig.transport.waiting.isEmpty }, "frame \(k)")
        spin(for: 0.02)
    }
    check(rig.transport.requests("stream/frame").last?.contentType == "image/jpeg", "no JPEG before the pause")
    rig.controller.pause()
    let frames = rig.transport.requests("stream/frame").count
    rig.transport.frameScript = Array(repeating: (false, ["streaming": true, "reason": "bad_jpeg"]), count: 3)
    rig.controller.setScaleMode(.fill)
    spin(until: { rig.transport.requests("stream/frame").count == frames + 4 }, "the held frame raw after 3 bad_jpeg")
    spin(for: 0.2)
    let sent = rig.transport.requests("stream/frame").suffix(4).map(\.contentType)
    check(sent == ["image/jpeg", "image/jpeg", "image/jpeg", "application/octet-stream"], "paused fallback: \(sent)")
    check(rig.transport.requests("stream/frame").count == frames + 4, "the raw frame went more than once")
    check(!rig.controller.jpeg && rig.controller.state == .paused(fileA), "not raw, or the pause ended")
    rig.controller.stop()
}

// End of file and errors give the board back; a failed request too.
do {
    let rig = Rig()
    rig.controller.play(fileA)
    spin(until: { rig.playing(fileA) }, "start")
    rig.source.end(fileA)
    spin(until: { rig.controller.state == .finished(fileA, .ended) }, "EOF")
    check(rig.transport.requests("stream/stop").map(\.session) == ["S1"], "EOF did not stop the session")
    rig.controller.play(fileB)
    spin(until: { rig.playing(fileB) }, "start B")
    rig.transport.frameScript = [(false, ["message": "Could not connect to the server."])]
    rig.source.emit(frame(1))
    spin(until: { rig.controller.state == .finished(fileB, .failed("Could not connect to the server.")) }, "network error")
    check(rig.transport.requests("stream/stop").last?.session == "S2", "error did not stop the session")
    rig.controller.play(fileA)
    spin(until: { rig.playing(fileA) }, "start C")
    rig.controller.shutdown()   // the app quits
    check(rig.transport.stoppedNow == ["S3"] && rig.controller.state == .finished(fileA, .stopped), "quit did not stop at once")
    check(rig.transport.requests("stream/stop").last?.session != "S3", "quit stopped twice")
}

// AIFACE_VIDEO_STATS=1: the board's counters are read before the stop, at Stop and at the end of
// the file; a new playback waits for both. Off (the default above), no stats request goes.
// The first frame of a video goes as JPEG (StreamEncoder jpegOnly).
do {
    let rig = Rig(logStats: true)
    rig.transport.hold = ["stream/stats"]
    rig.controller.play(fileA)
    spin(until: { rig.playing(fileA) }, "start")
    rig.source.emit(frame(1))
    spin(until: { rig.controller.framesSent == 1 }, "frame")
    rig.controller.stop()
    check(rig.transport.requests("stream/stats").map(\.session) == ["S1"], "Stop did not read the stats")
    check(rig.transport.requests("stream/stop").isEmpty, "the stop went before the stats reply")
    rig.controller.play(fileB)
    spin(for: 0.05)
    check(rig.transport.requests("stream/start").count == 1, "a new start went before the stats and stop")
    rig.transport.answer(rig.transport.requests("stream/stats")[0],
                         (true, ["frames": 1, "dropped": 0, "rx_us": 10, "dec_us": 20, "lcd_us": 30]))
    spin(until: { rig.playing(fileB) }, "start B after the stop")
    check(rig.transport.log.map(\.path).suffix(3) == ["stream/stats", "stream/stop", "stream/start"], "order: \(rig.transport.log.map(\.path))")
    check(rig.controller.lastStats?.contains("board frames=1 dropped=0 rx/dec/lcd=10/20/30 us; acked=1 jpeg=1 ") == true,
          "stats line: \(rig.controller.lastStats ?? "none")")
    check(rig.controller.lastStatsRead, "the counts were read")
    rig.transport.hold = []
    rig.source.end(fileB)
    spin(until: { rig.controller.state == .finished(fileB, .ended) && rig.transport.requests("stream/stop").count == 2 }, "EOF")
    check(rig.transport.requests("stream/stats").map(\.session) == ["S1", "S2"], "EOF did not read the stats")
}
// A failed stats read is no measurement: the stop still goes, the line says so.
do {
    let rig = Rig(logStats: true)
    rig.transport.hold = ["stream/stats"]
    rig.controller.play(fileA)
    spin(until: { rig.playing(fileA) }, "start")
    rig.controller.stop()
    spin(until: { rig.transport.requests("stream/stats").count == 1 }, "stats")
    rig.transport.answer(rig.transport.requests("stream/stats")[0], (false, ["message": "no session"]))
    spin(until: { rig.transport.requests("stream/stop").count == 1 && rig.controller.controlIdle }, "stop after a failed stats read")
    check(!rig.controller.lastStatsRead, "a failed stats read counted as read")
    check(rig.controller.lastStats?.contains("stats failed: no session") == true, "stats line: \(rig.controller.lastStats ?? "none")")
}
do {
    let rig = Rig()
    rig.controller.play(fileA)
    spin(until: { rig.playing(fileA) }, "start")
    rig.controller.stop()
    spin(until: { rig.transport.requests("stream/stop").count == 1 }, "stop")
    check(rig.transport.requests("stream/stats").isEmpty, "stats read without AIFACE_VIDEO_STATS")
}

// The 3D face: the default factory takes customSource's source for its link, and the
// controller tells it apart from a YouTube link.
do {
    let box = SourceBox()
    VideoStreamController.customSource = { $0 == VideoStreamController.face3dURL ? box.make() : nil }
    defer { VideoStreamController.customSource = nil }
    let transport = FakeTransport()
    let controller = VideoStreamController(transport: transport, tick: 0.02)
    controller.play(VideoStreamController.face3dURL)
    spin(until: { controller.state == .playing(VideoStreamController.face3dURL) }, "3D face start")
    check(box.sources.count == 1 && controller.isFace3D && !controller.isYouTube, "the 3D face is not its own source")
    controller.stop()
    spin(until: { transport.requests("stream/stop").count == 1 }, "3D face stop")
    check(box.sources[0].stopped, "the 3D face source was not stopped")
    check(!controller.state.active, "the 3D face still active")
}

print("video stream: OK")
