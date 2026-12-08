// The sharing Mac's side of mirroring (role Share): finds KakaoTalk's windows, captures each with
// ScreenCaptureKit, encodes H.264 (MirrorEncoder) and sends it to the viewing Mac over MirrorLink;
// puts the viewer's clicks and typing into KakaoTalk only (MirrorInput); answers the viewing Mac's
// AI calls through this Mac's own server, with this Mac's AI settings. Watches KakaoState and
// stops capturing while KakaoTalk is not ready (locked, quit, logged out...).
import AppKit

final class MirrorHost {
    private(set) var config: MirrorConfig

    init(config: MirrorConfig) { self.config = config }

    func start() {
        KakaoState.shared.start("mirror")
        MirrorStateFile.write(["role": "share", "viewers": 0])
    }

    func update(_ new: MirrorConfig) { config = new }

    func stop() {
        KakaoState.shared.stop("mirror")
    }
}
