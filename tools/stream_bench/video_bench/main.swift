// Plays a local video on the board through the app's own code (VideoStream.swift, VideoPlayer.swift,
// StreamEncoder.swift: what the menu bar's Video row runs), without the menu bar, and prints the
// board's /stream/stats with the playback's counts at the end. docs/STREAMING_V3.md, "Local video".
//
//   xcrun swiftc -O -o /tmp/video_bench app/macos/{API,StreamEncoder,VideoPlayer,VideoStream,YouTubeVideo}.swift \
//       tools/stream_bench/video_bench/main.swift
//   /tmp/video_bench <file> [--seconds 62] [--fill] [--pause-at S --pause-for S]
//
// Talks to the running AI Face's server ($HOME/Library/Application Support/AI Face/controller.json):
// run it against a test copy started with another HOME, so the installed app keeps its data.
import Foundation

let args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> Double? {
    args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? Double(args[$0 + 1]) : nil }
}
guard let path = args.first, !path.hasPrefix("--") else {
    print("usage: video_bench <file> [--seconds 62] [--fill] [--pause-at S --pause-for S]")
    exit(2)
}
let seconds = option("--seconds") ?? 62
let pauseAt = option("--pause-at"), pauseFor = option("--pause-for") ?? 35

let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()   // $HOME, also when set for a test copy
let support = URL(fileURLWithPath: home)
    .appendingPathComponent("Library/Application Support/AI Face/controller.json")
guard let data = try? Data(contentsOf: support),
      let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let port = info["port"] as? Int, let token = info["token"] as? String else {
    print("no running AI Face server at \(support.path)")
    exit(1)
}
API.shared.base = URL(string: "http://127.0.0.1:\(port)/")
API.shared.token = token

let url = URL(fileURLWithPath: path)
let video = VideoStreamController(logStats: true)
if args.contains("--fill") { video.setScaleMode(.fill) }
let t0 = Date()
func stamp() -> String { String(format: "%6.2f s", Date().timeIntervalSince(t0)) }
video.onStateChange = { state in
    print("\(stamp())  \(state)")
    if case .finished = state {
        // The stats line comes with the stop's control step: end once the board answered the stop
        // too, so it is back on its own screen, and fail unless the counts were read.
        let until = Date().addingTimeInterval(5)
        func wait() {
            if let line = video.lastStats, video.controlIdle { print(line); exit(video.lastStatsRead ? 0 : 1) }
            if Date() > until { print(video.lastStats ?? "no stats line (no JPEG session?)"); print("stop not answered"); exit(1) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: wait)
        }
        wait()
    }
}
video.play(url)
var playEnd = seconds
if let pauseAt {
    playEnd += pauseFor
    DispatchQueue.main.asyncAfter(deadline: .now() + pauseAt) { video.pause() }
    DispatchQueue.main.asyncAfter(deadline: .now() + pauseAt + pauseFor) { video.resume() }
}
DispatchQueue.main.asyncAfter(deadline: .now() + playEnd) { if video.state.active { video.stop() } }
RunLoop.main.run()
