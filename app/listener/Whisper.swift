// The speech server the Listener runs while it transcribes: the model stays loaded, and each utterance
// goes over 127.0.0.1 as an in-memory WAV to the same /inference API.
//   whisper: whisper.cpp's whisper-server. Without --convert it reads the upload from memory and
//            writes nothing.
//   cohere:  CrispASR's server with Cohere Transcribe 2. It decodes each upload from a temporary file
//            and deletes it right after; CRISPASR_SCRATCH_DIR puts that file in the server's own folder,
//            which the Listener empties after every utterance.
// Either runs in an empty folder of its own, which the Listener removes when it stops.
import Foundation

/// Which model writes the transcript (AI Face → Settings → AI → Transcribe → Model).
enum Engine: String, CaseIterable {
    case whisper, cohere

    var name: String { self == .whisper ? "Whisper" : "Cohere Transcribe 2" }
}

struct Spoken {
    let text: String
    let words: [Word]
    let language: String
}

enum WhisperError: Error, CustomStringConvertible {
    case notInstalled(Engine), noModel(Engine), notStarting(Engine, String), failed(Engine, String)
    var description: String {
        switch self {
        case .notInstalled(.whisper): return "whisper.cpp is not installed (brew install whisper-cpp)."
        case .notInstalled(.cohere): return "CrispASR is not installed: run Set up Transcription with Cohere Transcribe 2 chosen."
        case .noModel(let e): return "No \(e.name) model in \(Whisper.modelFolder.path)."
        case .notStarting(let e, let s): return "\(e == .whisper ? "whisper-server" : "CrispASR") did not start: \(s)"
        case .failed(let e, let s): return "\(e.name) failed: \(s)"
        }
    }
}

final class Whisper {
    /// Models and glossary.txt (AIFACE_LISTENER_SUPPORT: another folder, for tests).
    static let support = ProcessInfo.processInfo.environment["AIFACE_LISTENER_SUPPORT"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/AI Face/Listener")
    static let modelFolder = support.appendingPathComponent("models")
    /// Best first (turbo: large-v3 with a 4-layer decoder, multilingual, much faster).
    static let models = ["ggml-large-v3-turbo-q5_0.bin", "ggml-large-v3-turbo-q8_0.bin", "ggml-large-v3-turbo.bin",
                         "ggml-large-v3.bin", "ggml-medium.bin", "ggml-small.bin"]
    static let vadModel = "ggml-silero-v5.1.2.bin"
    /// Cohere Transcribe 2 (2B) in GGUF for CrispASR; Q8_0 is the build its converter recommends.
    static let cohereModels = ["cohere-transcribe-2-q8_0.gguf", "cohere-transcribe-2-q6_k.gguf",
                               "cohere-transcribe-2-q5_k.gguf", "cohere-transcribe-2-q4_k.gguf"]
    /// CrispASR's release, unpacked by Set up Transcription (its binary loads libc2pa_c.dylib beside it).
    static let crispFolder = support.appendingPathComponent("crispasr")

    static func server(_ engine: Engine = .whisper) -> URL? {
        let env = ProcessInfo.processInfo.environment
        let paths: [String]
        switch engine {
        case .whisper:
            paths = (env["AIFACE_WHISPER_SERVER"].map { [$0] } ?? [])
                + ["/opt/homebrew/bin/whisper-server", "/usr/local/bin/whisper-server"]
        case .cohere:
            paths = (env["AIFACE_CRISPASR"].map { [$0] } ?? []) + [crispFolder.appendingPathComponent("crispasr").path]
        }
        for p in paths where FileManager.default.isExecutableFile(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        return nil
    }

    static func model(_ engine: Engine = .whisper) -> URL? {
        for name in engine == .whisper ? models : cohereModels {
            let u = modelFolder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    let engine: Engine
    private var process: Process?
    private var work: URL?
    private var port = 0

    init(engine: Engine = .whisper) {
        self.engine = engine
    }

    func start() throws {
        guard let exe = Self.server(engine) else { throw WhisperError.notInstalled(engine) }
        guard let model = Self.model(engine) else { throw WhisperError.noModel(engine) }
        port = Self.freePort()
        Self.reapOrphans()
        Self.removeOldWork()
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("aiface-whisper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        self.work = work
        let p = Process()
        // Through a small sh that ends the server when the Listener is gone, also after a crash
        // (macOS does not end children with their parent; a crashed Listener used to leave
        // whisper-server running with its model loaded).
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        var args = ["-m", model.path, "--host", "127.0.0.1", "--port", String(port), "-t", "4"]
        switch engine {
        case .whisper:
            let vad = Self.modelFolder.appendingPathComponent(Self.vadModel)
            if FileManager.default.fileExists(atPath: vad.path) { args += ["--vad", "-vm", vad.path] }
        case .cohere:
            // The Listener's segmenter already cut the speech out; no downloads (no -m auto, no LID model).
            args = ["--server", "--backend", "cohere_v2"] + args
            var env = ProcessInfo.processInfo.environment
            env["CRISPASR_SCRATCH_DIR"] = work.path
            p.environment = env
        }
        p.arguments = ["-c", Self.guardScript, "aiface-whisper", String(getpid()), exe.path] + args
        p.currentDirectoryURL = work
        p.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        p.standardError = errors
        try p.run()
        process = p
        let deadline = Date().addingTimeInterval(90)
        while Date() < deadline {
            if !p.isRunning {
                let tail = String(data: errors.fileHandleForReading.availableData, encoding: .utf8) ?? ""
                throw WhisperError.notStarting(engine, String(tail.suffix(300)))
            }
            if ping() {
                // Keep reading its log so the pipe never fills and blocks it.
                errors.fileHandleForReading.readabilityHandler = { h in _ = h.availableData }
                return
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        stop()
        throw WhisperError.notStarting(engine, "no answer in 90 s")
    }

    /// sh -c SCRIPT name LISTENER_PID SERVER ARGS…: runs the server, and ends it when the Listener
    /// exits or when sh is asked to stop; sh itself ends when the server does.
    static let guardScript = """
        owner="$1"; shift
        "$@" &
        server=$!
        trap 'kill "$server" 2>/dev/null; wait "$server"; exit 0' TERM INT HUP
        while kill -0 "$owner" 2>/dev/null && kill -0 "$server" 2>/dev/null; do sleep 1; done
        kill "$server" 2>/dev/null
        wait "$server"
        """

    /// Speech servers on our models whose parent is gone (left by an older Listener that crashed).
    static func orphans(ps: String, models: String) -> [Int32] {
        var out: [Int32] = []
        for line in ps.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, let pid = Int32(parts[0]), parts[1] == "1" else { continue }
            let command = String(parts[2])
            let server = command.contains("whisper-server") || command.contains("crispasr --server")
            if server && command.contains(models) && !command.hasPrefix("/bin/sh") {
                out.append(pid)
            }
        }
        return out
    }

    static func reapOrphans() {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axo", "pid=,ppid=,command="]
        let pipe = Pipe()
        ps.standardOutput = pipe
        ps.standardError = FileHandle.nullDevice
        guard (try? ps.run()) != nil else { return }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        for pid in orphans(ps: String(decoding: data, as: UTF8.self), models: modelFolder.path) { kill(pid, SIGTERM) }
    }

    /// Server folders a crashed Listener left (CrispASR may have been decoding an utterance there).
    /// AI Face runs one Listener at a time, and its orphaned server was just ended.
    static func removeOldWork() {
        let tmp = FileManager.default.temporaryDirectory
        for f in (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? []
            where f.lastPathComponent.hasPrefix("aiface-whisper-") {
            try? FileManager.default.removeItem(at: f)
        }
    }

    func stop() {
        if let p = process, p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
        process = nil
        if let w = work { try? FileManager.default.removeItem(at: w) }
        work = nil
    }

    /// The server is still running (it can crash, e.g. out of memory).
    var alive: Bool { process?.isRunning ?? false }

    /// After a crash: start it again on a new port.
    func restart() throws {
        stop()
        try start()
    }

    /// The folder the server runs in (empty unless something wrote audio there; the tests check).
    var workFolder: URL? { work }

    /// Transcribes one utterance (blocking; call it off the main thread). Cohere Transcribe 2 takes no
    /// prompt, so the glossary is Whisper's only; "auto" leaves the language to the model.
    func transcribe(_ samples: [Float], language: String, prompt: String) throws -> Spoken {
        defer { if engine == .cohere { sweep() } }
        var spoken = try request(samples, language: language, prompt: prompt)
        if engine == .cohere && language == "auto" {
            // On a short line its own language guess can go wrong ("네." came back as "で。"): the
            // Listener offers only Korean and English, so another script is asked again in the language
            // of the last lines.
            if Self.otherScript(spoken.text) {
                spoken = try request(samples, language: lastLanguage, prompt: prompt)
            }
            if let l = Self.script(spoken.text) { lastLanguage = l }
        }
        return spoken
    }

    /// The language of the last Cohere lines (before any: this Mac's first language, if Korean).
    private var lastLanguage = Locale.preferredLanguages.first?.hasPrefix("ko") == true ? "ko" : "en"

    /// "ko" for text with Hangul, "en" for Latin letters only, nil for neither.
    static func script(_ text: String) -> String? {
        let scalars = text.unicodeScalars
        if scalars.contains(where: isHangul) { return "ko" }
        if scalars.contains(where: { isLatin($0) && $0.properties.isAlphabetic }) { return "en" }
        return nil
    }

    /// Letters that are neither Hangul nor Latin (kana, CJK, Cyrillic, …).
    static func otherScript(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.isAlphabetic && !isHangul($0) && !isLatin($0) }
    }

    private static func isHangul(_ c: Unicode.Scalar) -> Bool {
        (0xAC00...0xD7A3).contains(c.value) || (0x1100...0x11FF).contains(c.value) || (0x3130...0x318F).contains(c.value)
    }

    private static func isLatin(_ c: Unicode.Scalar) -> Bool {
        c.value < 0x250 || (0x1E00...0x1EFF).contains(c.value)
    }

    /// CrispASR's tokens ("▁" starts a word) as words, each as sure as its least sure token.
    static func words(tokens: [[String: Any]]) -> [Word] {
        var words: [Word] = []
        for t in tokens {
            let piece = ((t["text"] as? String) ?? "").replacingOccurrences(of: "\u{2581}", with: " ")
            // A lone "▁" is only the space before the next piece: its confidence is not the word's.
            let p = piece.trimmingCharacters(in: .whitespaces).isEmpty ? 1 : (t["confidence"] as? Double) ?? 1
            if let last = words.last, !piece.hasPrefix(" ") {
                words[words.count - 1] = Word(text: last.text + piece, probability: min(last.probability, p))
            } else {
                words.append(Word(text: piece, probability: p))
            }
        }
        return words
    }

    private func request(_ samples: [Float], language: String, prompt: String) throws -> Spoken {
        let boundary = "aiface-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"u.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(Transcript.wav(samples))
        body.append(Data("\r\n".utf8))
        field("language", language)
        field("response_format", "verbose_json")
        field("temperature", "0.0")
        if engine == .whisper {
            field("temperature_inc", "0.2")
            if !prompt.isEmpty { field("prompt", prompt) }
        }
        body.append(Data("--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/inference")!, timeoutInterval: 120)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let (data, status) = Self.send(req)
        guard status == 200, let data = data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WhisperError.failed(engine, "HTTP \(status)")
        }
        if let e = json["error"] as? String { throw WhisperError.failed(engine, e) }
        var text = ""
        var words: [Word] = []
        for seg in (json["segments"] as? [[String: Any]]) ?? [] {
            // A segment Whisper itself thinks is not speech, and is not sure of, is left out.
            let noSpeech = (seg["no_speech_prob"] as? Double) ?? 0
            let logprob = (seg["avg_logprob"] as? Double) ?? 0
            if noSpeech > 0.6 && logprob < -0.7 { continue }
            let piece = (seg["text"] as? String) ?? ""
            // CrispASR's segments start without a space, and carry tokens instead of words.
            text += engine == .cohere && !text.isEmpty && !piece.hasPrefix(" ") ? " " + piece : piece
            for w in (seg["words"] as? [[String: Any]]) ?? [] {
                words.append(Word(text: (w["word"] as? String) ?? "", probability: (w["probability"] as? Double) ?? 1))
            }
            if seg["words"] == nil, let tokens = seg["tokens"] as? [[String: Any]] { words += Self.words(tokens: tokens) }
        }
        if (json["segments"] as? [[String: Any]]) == nil { text = (json["text"] as? String) ?? "" }
        return Spoken(text: text, words: words, language: (json["language"] as? String) ?? language)
    }

    /// CrispASR deletes each upload's temporary file itself; this also removes one a failed request left.
    private func sweep() {
        guard let w = work, let left = try? FileManager.default.contentsOfDirectory(at: w, includingPropertiesForKeys: nil) else { return }
        for f in left { try? FileManager.default.removeItem(at: f) }
    }

    private func ping() -> Bool {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!, timeoutInterval: 1)
        req.httpMethod = "GET"
        return Self.send(req).1 != 0
    }

    private static func send(_ req: URLRequest) -> (Data?, Int) {
        let done = DispatchSemaphore(value: 0)
        var result: (Data?, Int) = (nil, 0)
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            result = (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
            done.signal()
        }.resume()
        done.wait()
        return result
    }

    private static func freePort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}
