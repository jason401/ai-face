// The viewing Mac's side of mirroring (role View): finds the sharing Mac on the tailnet
// (MirrorLink client), shows each of its KakaoTalk windows as a window here (decoded H.264 in an
// AVSampleBufferDisplayLayer), sends clicks, scrolling and finished text back, and keeps
// mirror-state.json current so the AIs' KakaoTalk calls on this Mac go to the sharing Mac.
import AppKit

final class MirrorViewerSession {
    private(set) var config: MirrorConfig

    init(config: MirrorConfig) { self.config = config }

    func start() {
        MirrorStateFile.write(["role": "view", "connected": false])
    }

    func update(_ new: MirrorConfig) { config = new }

    func stop() {}

    /// Show the sharing Mac's KakaoTalk main window here.
    func openMain() {}
}
