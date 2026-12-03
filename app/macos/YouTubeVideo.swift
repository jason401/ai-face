// The resolver and decoder run as separate tools. A bounded pipe carries decoded frames,
// and the existing video renderer and board session handle them like frames from a local file.
import AppKit
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import QuartzCore

enum YouTubeLink {
    /// One video's link, also without "https://" (as copied from some address bars) or from
    /// YouTube Music and the privacy-enhanced embed host.
    static func canonicalURL(_ text: String) -> URL? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // An address-bar selection can contain only the watch query.
        if text.hasPrefix("v=") { text = "www.youtube.com/watch?" + text }
        if text.hasPrefix("?v=") { text = "www.youtube.com/watch" + text }
        if text.hasPrefix("watch?v=") { text = "www.youtube.com/" + text }
        if !text.contains("://") { text = "https://" + text }
        guard let input = URLComponents(string: text), ["https", "http"].contains(input.scheme?.lowercased() ?? ""),
              input.user == nil, input.password == nil,
              input.port == nil, let host = input.host?.lowercased() else { return nil }
        let path = input.path.split(separator: "/")
        let id: String?
        switch host {
        case "youtu.be":
            id = path.count == 1 ? String(path[0]) : nil
        case "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com":
            if input.path == "/watch" {
                id = input.queryItems?.first(where: { $0.name == "v" })?.value
            } else if path.count == 2, ["shorts", "live", "embed", "v"].contains(String(path[0])) {
                id = String(path[1])
            } else {
                id = nil
            }
        case "youtube-nocookie.com", "www.youtube-nocookie.com":
            id = path.count == 2 && path[0] == "embed" ? String(path[1]) : nil
        default:
            return nil
        }
        guard let id, id.utf8.count == 11, id.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }) else { return nil }
        return URL(string: "https://www.youtube.com/watch?v=\(id)")
    }

    static func pastedURL(url: String?, text: String?) -> String? {
        for value in [url, text].compactMap({ $0 }) {
            guard let canonical = canonicalURL(value) else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            // Keep the full text visible, including browser query parameters, when available.
            let fragment = ["v=", "?v=", "watch?v="].contains { trimmed.hasPrefix($0) }
            return fragment ? canonical.absoluteString : trimmed
        }
        return nil
    }
}

/// A wrapping editor with a Paste Link action for browser URL and plain-text pasteboard items.
final class YouTubeLinkEditor: NSTextView {
    var submit: (() -> Void)?

    override func paste(_ sender: Any?) {
        if !pasteLink() { super.paste(sender) }
    }

    override func insertNewline(_ sender: Any?) { submit?() }

    @objc func pasteButton(_ sender: Any?) {
        if pasteLink() {
            window?.makeFirstResponder(self)
        } else {
            NSSound.beep()
        }
    }

    private func pasteLink() -> Bool {
        let board = NSPasteboard.general
        guard let link = YouTubeLink.pastedURL(url: board.string(forType: .URL), text: board.string(forType: .string))
        else { return false }
        selectAll(nil)
        insertText(link, replacementRange: selectedRange())
        return true
    }
}

struct YouTubeVideoTools {
    let resolver: URL
    let decoder: URL
    let runtime: String
    /// yt-dlp's own cache (YouTube's player code and its solved challenges), so a start does not
    /// download and solve them again each time.
    var cache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/AI Face/yt-dlp")

    static func installed() -> YouTubeVideoTools? {
        let homeBin = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path
        func executable(_ name: String) -> URL? {
            let path = ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":").map(String.init) ?? []
            for folder in ["/opt/homebrew/bin", "/usr/local/bin", homeBin] + path where folder.hasPrefix("/") {
                let url = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(name)
                if FileManager.default.isExecutableFile(atPath: url.path) { return url }
            }
            return nil
        }
        guard let resolver = executable("yt-dlp"), let decoder = executable("ffmpeg") else { return nil }
        for name in ["deno", "node"] {
            if let runtime = executable(name) {
                return YouTubeVideoTools(resolver: resolver, decoder: decoder, runtime: "\(name):\(runtime.path)")
            }
        }
        return nil
    }
}

private struct YouTubeAvailability: Decodable {
    let live_status: String?
}

/// A single HTTPS video format. Only the resolver can supply a decoder input URL.
private struct YouTubeFormat: Decodable {
    let url: String
    let title: String?
    let width: Int
    let height: Int
    let duration: Double?
    let live_status: String?
    let http_headers: [String: String]?
    let `protocol`: String?

    enum Transport { case https, hls }

    var transport: Transport? {
        switch `protocol` {
        case nil, "https": return .https
        case "m3u8", "m3u8_native": return .hls
        default: return nil
        }
    }

    var valid: Bool {
        guard let media = URLComponents(string: url), media.scheme == "https",
              media.user == nil, media.password == nil, media.port == nil,
              let host = media.host?.lowercased(), host == "googlevideo.com" || host.hasSuffix(".googlevideo.com")
        else { return false }
        guard (1...16384).contains(width), (1...16384).contains(height), let transport else { return false }
        return isLive ? transport == .hls : live_status == "not_live" || live_status == "was_live"
    }

    var isLive: Bool { live_status == "is_live" }

    var outputSize: (width: Int, height: Int) {
        let scale = min(1, 480 / Double(max(width, height)))
        return (max(1, Int((Double(width) * scale).rounded())),
                max(1, Int((Double(height) * scale).rounded())))
    }

    var headers: String {
        (http_headers ?? [:]).compactMap { key, value in
            guard ["user-agent", "referer", "origin"].contains(key.lowercased()),
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            return "\(key): \(value)\r\n"
        }.joined()
    }
}

/// Read and drain stderr separately from raw video. Only known error categories escape this
/// object. Some tool messages contain signed URLs, so their original text stays in memory.
private final class YouTubeToolReport {
    private let drained = DispatchGroup()
    private let lock = NSLock()
    private var message: String?

    func collect(_ input: FileHandle) {
        drained.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { self.drained.leave() }
            var tail = Data()
            while let chunk = try? input.read(upToCount: 4096), !chunk.isEmpty {
                tail.append(chunk)
                let text = String(decoding: tail, as: UTF8.self).lowercased()
                let category: String?
                if text.contains("sign in to confirm") || text.contains("login required") {
                    category = "YouTube requires sign-in for direct playback of this video."
                } else if ["403", "401"].contains(where: { text.contains("http error " + $0) || text.contains("server returned " + $0) }) {
                    category = "YouTube denied access to this video stream."
                } else if text.contains("http error 429") || text.contains("server returned 429") {
                    category = "YouTube is temporarily limiting video requests. Try again later."
                } else if text.contains("timed out") || text.contains("connection refused") || text.contains("failed to resolve hostname") {
                    category = "Could not connect to YouTube."
                } else {
                    category = nil
                }
                if let category {
                    self.lock.withLock { self.message = category }
                }
                tail = Data(tail.suffix(128))
            }
        }
    }

    func failure(afterExit: Bool) -> String? {
        if afterExit { _ = drained.wait(timeout: .now() + 0.25) }
        return lock.withLock { message.map(L) }
    }
}

/// Main-thread controls; blocking pipe reads and rendering stay on separate queues.
/// `prepare` finds the stream before the controller takes the board; `open` then only starts
/// the decoder. A decoder that breaks off mid-video (a long pause can outlive the signed media
/// URL) is replaced once per stretch of progress: the link is resolved again and decoding
/// goes on from the current frame.
final class YouTubeVideoPlayer: VideoFrameSource {
    var onFrame: ((VideoFrame) -> Void)?
    var onEnd: ((URL) -> Void)?
    var onError: ((VideoPlayerError) -> Void)?
    private(set) var title: String?
    var isMuted = true  // This source decodes video only; the controller preserves the local sound setting.
    var scaleMode = VideoScaleMode.fit {
        didSet { if paused && oldValue != scaleMode { renderCurrent() } }
    }

    private static let fps: Int32 = 30
    private let tools: YouTubeVideoTools?
    private let reader = DispatchQueue(label: "AIFace.YouTube.read", qos: .userInitiated)
    private let renderingQueue = DispatchQueue(label: "AIFace.YouTube.render", qos: .userInitiated)
    private let renderer = VideoFrameRenderer()
    private var resolution: Process?
    private var decoder: Process?
    private var decoderReport: YouTubeToolReport?
    private var decodingFormat: YouTubeFormat?
    private var output: FileHandle?
    private var pool: CVPixelBufferPool?
    private var timer: Timer?
    private var url: URL?
    private var format: YouTubeFormat?          // resolved for `url`, not decoding yet
    private var duration: Double?               // seconds, when the resolver gave them
    private var width = 0, height = 0
    private var paused = false, reading = false, rendering = false, atEnd = false
    private var nextFrame: CVPixelBuffer?
    private var currentFrame: CVPixelBuffer?
    private var frameIndex: Int64 = 0           // frames shown: the next one's index in the video
    private var decoded = 0                     // frames from the current decoder, for its replacement
    private var retriedBeforeFirstFrame = false
    private var clock: CFTimeInterval?          // host time of frame 0 at the current pace
    private var run: UInt64 = 0                 // bumped by stop(): late renders of an earlier run are dropped
    private var sequence: UInt64 = 0

    init(tools: YouTubeVideoTools? = YouTubeVideoTools.installed()) {
        self.tools = tools
    }

    func prepare(_ url: URL, ready: @escaping () -> Void) {
        stop()
        guard let link = YouTubeLink.canonicalURL(url.absoluteString) else {
            fail(L("Enter a link to a single YouTube video."))
            return
        }
        guard tools != nil else {
            fail(L("Install the YouTube playback tools in Terminal: brew install yt-dlp ffmpeg deno"))
            return
        }
        self.url = link
        resolve(link) { [weak self] format in
            self?.format = format
            self?.title = format.title
            ready()
        }
    }

    func open(_ url: URL, autoPlay: Bool) {
        guard let link = YouTubeLink.canonicalURL(url.absoluteString), link == self.url,
              let format, decoder == nil else {
            prepare(url) { [weak self] in self?.open(url, autoPlay: autoPlay) }
            return
        }
        self.format = nil
        paused = !autoPlay
        decode(format, from: 0)
    }

    func pause() {
        paused = true
        clock = nil
        timer?.invalidate()
        timer = nil
    }

    func resume() {
        paused = false
        clock = nil   // go on from the frame shown, not from where the clock would be
        startTimer()
        prefetch()
    }

    func stop() {
        pause()
        endDecoder()
        if let resolution, resolution.isRunning { Self.end(resolution) }
        resolution = nil
        url = nil
        format = nil
        duration = nil
        title = nil
        rendering = false
        atEnd = false
        nextFrame = nil
        currentFrame = nil
        frameIndex = 0
        retriedBeforeFirstFrame = false
        run &+= 1
        sequence = 0
    }

    private static func end(_ process: Process) {
        process.terminate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    private func endDecoder() {
        if let decoder, decoder.isRunning { Self.end(decoder) }
        decoder = nil
        decoderReport = nil
        decodingFormat = nil
        output = nil
        pool = nil
        reading = false
    }

    private func launch(_ executable: URL, _ arguments: [String],
                        report: YouTubeToolReport) throws -> (Process, FileHandle) {
        let pipe = Pipe(), process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        report.collect(stderr.fileHandleForReading)
        return (process, pipe.fileHandleForReading)
    }

    /// Runs yt-dlp for one playable format of `link`; `found` on the main thread, failures to onError.
    private func resolve(_ link: URL, preferHLS: Bool = false, found: @escaping (YouTubeFormat) -> Void) {
        guard let tools else { return }
        let https = "bv[protocol=https][height<=480][vcodec^=avc1]/bv[protocol=https][height<=480]/b[protocol=https][height<=480]"
        let hls = "bv*[protocol^=m3u8][height<=480][vcodec^=avc1]/bv*[protocol^=m3u8][height<=480]/bv*[protocol^=m3u8][height<=720]"
        let selection = (preferHLS ? [hls, https] : [https, hls]).joined(separator: "/")
        let args = ["--ignore-config", "--no-plugin-dirs", "--cache-dir", tools.cache.path, "--no-playlist", "--no-live-from-start",
                    "--no-js-runtimes", "--js-runtimes", tools.runtime, "--socket-timeout", "8",
                    "--retries", "1", "--extractor-retries", "1", "--ignore-no-formats-error", "--dump-single-json",
                    "-f", selection,
                    "--", link.absoluteString]
        do {
            let report = YouTubeToolReport()
            let (process, output) = try launch(tools.resolver, args, report: report)
            resolution = process
            reader.async { [weak self] in
                let data = try? output.readToEnd()
                process.waitUntilExit()
                let diagnostic = report.failure(afterExit: true)
                let format = data.flatMap { try? JSONDecoder().decode(YouTubeFormat.self, from: $0) }
                let liveStatus = format?.live_status ?? data.flatMap {
                    (try? JSONDecoder().decode(YouTubeAvailability.self, from: $0))?.live_status
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.resolution === process else { return }
                    self.resolution = nil
                    if process.terminationStatus == 0, let format, format.valid {
                        found(format)
                    } else if liveStatus == "is_live", !preferHLS {
                        self.resolve(link, preferHLS: true, found: found)
                    } else if liveStatus == "is_live" {
                        self.fail(L("YouTube did not provide a playable live video format."))
                    } else if liveStatus == "is_upcoming" {
                        self.fail(L("This YouTube livestream has not started yet."))
                    } else if liveStatus == "post_live" {
                        self.fail(L("YouTube is still processing the recording of this livestream."))
                    } else {
                        self.fail(diagnostic ?? L("Could not find a playable YouTube stream. Check the link or update yt-dlp."))
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self, weak process] in
                guard let self, let process, self.resolution === process else { return }
                self.fail(L("Finding the YouTube video took too long."))
            }
        } catch {
            fail(L("Could not start yt-dlp."))
        }
    }

    /// Starts FFmpeg on `format` at `position` seconds (0, or where a broken decoder stopped).
    private func decode(_ format: YouTubeFormat, from position: Double) {
        guard let tools else { return }
        (width, height) = format.outputSize
        duration = format.isLive ? nil : format.duration
        let hls = format.transport == .hls
        var args = ["-nostdin", "-loglevel", "error", "-rw_timeout", "15000000",
                    "-protocol_whitelist", hls ? "https,tls,tcp,crypto" : "https,tls,tcp",
                    "-reconnect", "1", "-reconnect_on_network_error", "1", "-reconnect_delay_max", "3"]
        if hls { args += ["-f", "hls"] }
        else { args += ["-xerror"] }
        let headers = format.headers
        if !headers.isEmpty { args += ["-headers", headers] }
        if position > 0 && !format.isLive { args += ["-ss", String(format: "%.3f", position)] }
        args += ["-threads", "1", "-i", format.url, "-map", "0:v:0", "-an", "-sn", "-dn",
                 "-vf", "fps=\(Self.fps),scale=\(width):\(height),setsar=1", "-pix_fmt", "bgra",
                 "-flush_packets", "1", "-f", "rawvideo", "pipe:1"]
        var pool: CVPixelBufferPool?
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
        guard let pool else {
            fail(L("AI Face could not allocate a frame buffer for YouTube playback."))
            return
        }
        do {
            let report = YouTubeToolReport()
            let (process, output) = try launch(tools.decoder, args, report: report)
            decoder = process
            self.output = output
            decoderReport = report
            decodingFormat = format
            self.pool = pool
            decoded = 0
            prefetch()
            startTimer()
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self, weak process] in
                guard let self, let process, self.decoder === process, self.decoded == 0, !self.atEnd else { return }
                self.replaceDecoder(diagnostic: L("The YouTube stream took too long to send a video frame."))
            }
        } catch {
            fail(L("Could not start FFmpeg."))
        }
    }

    /// Twice the frame rate, as LocalVideoPlayer polls: a frame waits at most half a frame.
    private func startTimer() {
        guard !paused, timer == nil, decoder != nil || atEnd else { return }
        let timer = Timer(timeInterval: 1 / Double(Self.fps * 2), repeats: true) { [weak self] _ in
            self?.advance()
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Shows the next frame once it is due. A frame late from a busy main thread or a slow
    /// render is shown at the next tick, so the video catches up instead of drifting; after a
    /// stall over a second (the network, a replaced decoder) it goes on from there.
    private func advance() {
        guard !rendering else { return }
        if let nextFrame {
            let now = CACurrentMediaTime(), at = Double(frameIndex) / Double(Self.fps)
            if let clock, now - clock - at <= 1 {
                if clock + at > now { return }
            } else {
                clock = now - at
            }
            currentFrame = nextFrame
            self.nextFrame = nil
            frameIndex += 1
            renderCurrent()
            if !paused { prefetch() }
        } else if atEnd, let url, !paused {
            let callback = onEnd
            stop()
            callback?(url)
        }
    }

    private func prefetch() {
        guard let decoder, let output, let pool, !reading, nextFrame == nil, !atEnd else { return }
        reading = true
        let width = self.width, height = self.height, report = decoderReport
        reader.async { [weak self] in
            let result = Result { try Self.readFrame(output, pool: pool, width: width, height: height) }
            let diagnostic: String?
            switch result {
            case .success(nil):
                decoder.waitUntilExit()
                diagnostic = report?.failure(afterExit: true)
            case .failure:
                diagnostic = report?.failure(afterExit: false)
            case .success:
                diagnostic = nil
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.decoder === decoder else { return }
                self.reading = false
                switch result {
                case .success(let frame?):
                    self.decoded += 1
                    self.nextFrame = frame
                    if self.currentFrame == nil { self.advance() }
                case .success(nil) where decoder.terminationStatus == 0 && self.currentFrame != nil
                                        && (!self.endedEarly || self.decoded == 0):   // a replacement past the last frame
                    self.atEnd = true
                default:
                    self.replaceDecoder(diagnostic: diagnostic)
                }
            }
        }
    }

    /// FFmpeg stopped cleanly but well before the video's length: the connection was closed.
    private var endedEarly: Bool {
        guard let duration else { return false }
        return Double(frameIndex) / Double(Self.fps) < duration - 3
    }

    /// Refreshes the signed URL once before the first frame, then only when the decoder progressed.
    /// A mid-video retry resumes at the next frame.
    private func replaceDecoder(diagnostic: String?) {
        guard let url, let previous = decodingFormat else { return }
        if currentFrame == nil {
            guard !retriedBeforeFirstFrame else {
                fail(diagnostic ?? L("FFmpeg could not read the first frame of this YouTube video."))
                return
            }
            // A fresh URL or a different transport can recover a failing first request.
            retriedBeforeFirstFrame = true
        } else if decoded == 0 {
            fail(diagnostic ?? L("The YouTube stream stopped before another video frame arrived."))
            return
        }
        endDecoder()
        let position = Double(frameIndex) / Double(Self.fps)
        resolve(url, preferHLS: previous.isLive || previous.transport == .https) { [weak self] format in
            guard let self, self.url == url, self.decoder == nil else { return }
            if previous.isLive && !format.isLive && self.currentFrame != nil {
                self.atEnd = true
                self.startTimer()
            } else {
                self.decode(format, from: position)
            }
        }
    }

    /// One BGRA frame read straight into a pooled pixel buffer; nil at the end of the stream.
    private static func readFrame(_ output: FileHandle, pool: CVPixelBufferPool,
                                  width: Int, height: Int) throws -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer, CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { throw CocoaError(.fileReadUnknown) }
        let fd = output.fileDescriptor, rowBytes = width * 4
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        for row in 0..<height {
            let target = base.advanced(by: row * stride)
            var done = 0
            while done < rowBytes {
                let n = Darwin.read(fd, target.advanced(by: done), rowBytes - done)
                if n > 0 {
                    done += n
                } else if n == 0 {
                    if row == 0 && done == 0 { return nil }
                    throw CocoaError(.fileReadCorruptFile)
                } else if errno != EINTR {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        return pixelBuffer
    }

    private func renderCurrent() {
        guard let currentFrame, !rendering else { return }
        rendering = true
        sequence += 1
        let mode = scaleMode, sequence = self.sequence, run = self.run
        let time = CMTime(value: frameIndex - 1, timescale: Self.fps)
        renderingQueue.async { [weak self, renderer] in
            let frame = renderer.render(pixelBuffer: currentFrame, geometry: nil, scaleMode: mode,
                                        presentationTime: time, sequence: sequence)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.run == run else { return }
                self.rendering = false
                if self.scaleMode != mode { self.renderCurrent(); return }
                guard let frame else {
                    self.fail(L("AI Face could not render the decoded YouTube video frame."))
                    return
                }
                self.onFrame?(frame)
            }
        }
    }

    private func fail(_ message: String) {
        let callback = onError
        stop()
        callback?(.playbackFailed(message))
    }
}
