// Starts and stops this Mac's part of mirroring from its settings: nothing while the role is Off
// (the default, so a Mac that never turns it on runs no mirroring or KakaoTalk code at all), the
// host on the sharing Mac (MirrorHost: windows, video, input, AI calls) and the viewer on the
// viewing Mac (MirrorViewer + MirrorLink client). Everything here runs on the main thread; capture,
// encoding, networking and KakaoTalk checks run on their own queues, and any of them failing stops
// only that part, never the app.
import AppKit

/// What the Mirroring tab and the menu bar panel show.
struct MirrorStatus: Equatable {
    var connected = false
    var device = ""             // the Mac at the other end
    var latencyMS: Int? = nil
    var peers: [String] = []    // viewing Mac: sharing Macs found on the tailnet
    var remoteKakao = ""        // viewing Mac: the sharing Mac's KakaoState code
    var unread = 0              // viewing Mac: unread messages on the sharing Mac
    var virtualDisplay = false  // sharing Mac: KakaoTalk sits on the virtual display
    var message = ""            // the latest problem, one line
}

final class MirrorController: ObservableObject {
    static let shared = MirrorController()
    static let statusChanged = Notification.Name("AIFaceMirrorStatusChanged")

    @Published private(set) var config = MirrorConfig()
    @Published var status = MirrorStatus() {
        didSet { if status != oldValue { NotificationCenter.default.post(name: Self.statusChanged, object: self) } }
    }
    private var started = false
    private var host: MirrorHost?
    private var viewer: MirrorViewerSession?

    /// At app launch: the saved role.
    func start() {
        guard !started, !API.preview else { return }
        started = true
        apply(MirrorConfig.load())
    }

    /// A new choice from the Mirroring tab (already saved by the server).
    func apply(_ new: MirrorConfig) {
        dispatchPrecondition(condition: .onQueue(.main))
        let old = config
        config = new
        let wantHost = new.role == .share && new.kakao
        let wantViewer = new.role == .view && new.kakao
        if !wantHost, host != nil { host?.stop(); host = nil }
        if !wantViewer, viewer != nil { viewer?.stop(); viewer = nil }
        if wantHost {
            if host == nil { host = MirrorHost(config: new); host?.start() } else if old != new { host?.update(new) }
        }
        if wantViewer {
            if viewer == nil { viewer = MirrorViewerSession(config: new); viewer?.start() } else if old != new { viewer?.update(new) }
        }
        if !wantHost && !wantViewer {
            status = MirrorStatus()
            MirrorStateFile.remove()
        }
    }

    /// At app quit: close connections, give windows back to the main display.
    func shutdown() {
        host?.stop(); host = nil
        viewer?.stop(); viewer = nil
        MirrorStateFile.remove()
    }

    /// The viewing Mac's panel: open the sharing Mac's KakaoTalk main window here.
    func openKakao() { viewer?.openMain() }
}
