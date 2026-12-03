// The resolver and decoder run as separate tools. A bounded pipe carries decoded frames,
// and the existing video renderer and board session handle them like frames from a local file.
import CoreMedia
import CoreVideo
import Darwin
import Foundation

enum YouTubeLink {
    static func canonicalURL(_ text: String) -> URL? {
        guard let input = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              input.scheme?.lowercased() == "https", input.user == nil, input.password == nil,
              input.port == nil, let host = input.host?.lowercased() else { return nil }
        let path = input.path.split(separator: "/")
        let id: String?
        switch host {
        case "youtu.be":
            id = path.count == 1 ? String(path[0]) : nil
        case "youtube.com", "www.youtube.com", "m.youtube.com":
            if input.path == "/watch" {
                id = input.queryItems?.first(where: { $0.name == "v" })?.value
            } else if path.count == 2, ["shorts", "live", "embed"].contains(String(path[0])) {
                id = String(path[1])
            } else {
                id = nil
            }
        default:
            return nil
        }
        guard let id, id.utf8.count == 11, id.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }) else { return nil }
        return URL(string: "https://www.youtube.com/watch?v=\(id)")
    }
}

struct YouTubeVideoTools {
    let resolver: URL
    let decoder: URL
    let runtime: String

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

/// A single HTTPS video format. Only the resolver can supply a decoder input URL.
private struct YouTubeFormat: Decodable {
    let url: String
    let title: String?
    let width: Int
    let height: Int
    let live_status: String?
    let http_headers: [String: String]?

    var valid: Bool {
        guard let media = URLComponents(string: url), media.scheme == "https",
              media.user == nil, media.password == nil, media.port == nil,
              let host = media.host?.lowercased(), host == "googlevideo.com" || host.hasSuffix(".googlevideo.com")
        else { return false }
        return (1...16384).contains(width) && (1...16384).contains(height)
    }

    var onDemand: Bool {
        live_status == "not_live" || live_status == "was_live"
    }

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

/// Main-thread controls; blocking pipe reads and rendering stay on separate queues.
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
    private var output: FileHandle?
    private var timer: Timer?
    private var url: URL?
    private var width = 0, height = 0
    private var paused = false, reading = false, rendering = false, atEnd = false
    private var nextFrame: CVPixelBuffer?
    private var currentFrame: CVPixelBuffer?
    private var frameIndex: Int64 = 0
    private var sequence: UInt64 = 0

    init(tools: YouTubeVideoTools? = YouTubeVideoTools.installed()) {
        self.tools = tools
    }

    func open(_ url: URL, autoPlay: Bool) {
        stop()
        guard let link = YouTubeLink.canonicalURL(url.absoluteString) else {
            fail(L("Enter a link to a single YouTube video."))
            return
        }
        guard let tools else {
            fail(L("Install the YouTube playback tools in Terminal: brew install yt-dlp ffmpeg deno"))
            return
        }
        self.url = link
        paused = !autoPlay
        let args = ["--ignore-config", "--no-plugin-dirs", "--no-cache-dir", "--no-playlist",
                    "--no-js-runtimes", "--js-runtimes", tools.runtime, "--socket-timeout", "8",
                    "--retries", "1", "--extractor-retries", "1", "--dump-single-json",
                    "-f", "bv[protocol=https][height<=480][vcodec^=avc1]/bv[protocol=https][height<=480]/b[protocol=https][height<=480]",
                    "--", link.absoluteString]
        do {
            let (process, output) = try launch(tools.resolver, args)
            resolution = process
            reader.async { [weak self] in
                let data = try? output.readToEnd()
                process.waitUntilExit()
                let format = data.flatMap { try? JSONDecoder().decode(YouTubeFormat.self, from: $0) }
                DispatchQueue.main.async { [weak self] in self?.resolved(process, format) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self, weak process] in
                guard let self, let process, self.resolution === process else { return }
                self.fail(L("Finding the YouTube video took too long."))
            }
        } catch {
            fail(L("Could not start yt-dlp."))
        }
    }

    func pause() {
        paused = true
        timer?.invalidate()
        timer = nil
    }

    func resume() {
        paused = false
        startTimer()
        prefetch()
    }

    func stop() {
        pause()
        for process in [resolution, decoder].compactMap({ $0 }) where process.isRunning {
            process.terminate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        resolution = nil
        decoder = nil
        output = nil
        url = nil
        title = nil
        reading = false
        rendering = false
        atEnd = false
        nextFrame = nil
        currentFrame = nil
        frameIndex = 0
        sequence = 0
    }

    private func launch(_ executable: URL, _ arguments: [String]) throws -> (Process, FileHandle) {
        let pipe = Pipe(), process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        // Signed media URLs can appear in tool diagnostics. Keep them out of app logs and UI.
        process.standardError = FileHandle.nullDevice
        try process.run()
        return (process, pipe.fileHandleForReading)
    }

    private func resolved(_ process: Process, _ format: YouTubeFormat?) {
        guard resolution === process, let tools else { return }
        resolution = nil
        guard process.terminationStatus == 0, let format, format.valid else {
            fail(L("Could not find a playable YouTube stream. Check the link or update yt-dlp."))
            return
        }
        guard format.onDemand else {
            fail(L("YouTube playback needs a recorded video."))
            return
        }
        title = format.title
        (width, height) = format.outputSize
        var args = ["-nostdin", "-loglevel", "error", "-xerror", "-rw_timeout", "15000000",
                    "-protocol_whitelist", "https,tls,tcp", "-reconnect", "1",
                    "-reconnect_on_network_error", "1", "-reconnect_delay_max", "3"]
        let headers = format.headers
        if !headers.isEmpty { args += ["-headers", headers] }
        args += ["-i", format.url, "-map", "0:v:0", "-an", "-sn", "-dn",
                 "-vf", "fps=\(Self.fps),scale=\(width):\(height),setsar=1", "-pix_fmt", "bgra",
                 "-threads", "1", "-f", "rawvideo", "pipe:1"]
        do {
            (decoder, output) = try launch(tools.decoder, args)
            prefetch()
            startTimer()
        } catch {
            fail(L("Could not start FFmpeg."))
        }
    }

    private func startTimer() {
        guard !paused, timer == nil, decoder != nil else { return }
        let timer = Timer(timeInterval: 1 / Double(Self.fps), repeats: true) { [weak self] _ in
            self?.advance()
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func advance() {
        guard !rendering else { return }
        if let nextFrame {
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
        guard let decoder, let output, !reading, nextFrame == nil, !atEnd else { return }
        reading = true
        let width = self.width, height = self.height
        reader.async { [weak self] in
            let result = Result { try Self.readFrame(output, width: width, height: height) }
            if case .success(nil) = result { decoder.waitUntilExit() }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.decoder === decoder else { return }
                self.reading = false
                switch result {
                case .success(let frame?):
                    self.nextFrame = frame
                    if self.currentFrame == nil { self.advance() }
                case .success(nil) where decoder.terminationStatus == 0 && self.currentFrame != nil:
                    self.atEnd = true
                default:
                    self.fail(L("The YouTube video stream could not be decoded."))
                }
            }
        }
    }

    private static func readFrame(_ output: FileHandle, width: Int, height: Int) throws -> CVPixelBuffer? {
        let rowBytes = width * 4, count = height * rowBytes
        var data = Data()
        while data.count < count {
            guard let part = try output.read(upToCount: count - data.count), !part.isEmpty else {
                if data.isEmpty { return nil }
                throw CocoaError(.fileReadCorruptFile)
            }
            data.append(part)
        }
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                  nil, &pixelBuffer) == kCVReturnSuccess, let pixelBuffer,
              CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { throw CocoaError(.fileReadUnknown) }
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        data.withUnsafeBytes { bytes in
            guard let source = bytes.baseAddress else { return }
            for row in 0..<height {
                memcpy(base.advanced(by: row * stride), source.advanced(by: row * rowBytes), rowBytes)
            }
        }
        return pixelBuffer
    }

    private func renderCurrent() {
        guard let decoder, let currentFrame, !rendering else { return }
        rendering = true
        sequence += 1
        let mode = scaleMode, sequence = self.sequence
        let time = CMTime(value: frameIndex - 1, timescale: Self.fps)
        renderingQueue.async { [weak self, renderer] in
            let frame = renderer.render(pixelBuffer: currentFrame, geometry: nil, scaleMode: mode,
                                        presentationTime: time, sequence: sequence)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.decoder === decoder else { return }
                self.rendering = false
                if self.scaleMode != mode { self.renderCurrent(); return }
                guard let frame else {
                    self.fail(L("The YouTube video stream could not be decoded."))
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
