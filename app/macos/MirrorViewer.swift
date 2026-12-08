// The viewing Mac's side of mirroring (role View): finds the sharing Mac on the tailnet
// (MirrorLink client), shows each of its KakaoTalk windows as a window here (decoded H.264 in an
// AVSampleBufferDisplayLayer), sends clicks, scrolling and finished text back, and keeps
// mirror-state.json current so the AIs' KakaoTalk calls on this Mac go to the sharing Mac.
//
// Korean (and any other input method) is composed here: the windows are NSTextInputClients, the
// syllable being composed shows in a small bubble, and only finished text goes to the sharing Mac,
// so its own input source never matters. Keys that are not text (Return, arrows, ⌘C…) go as keys.
// The windows open from the menu bar panel (Open) or a notification; while the link is lost or
// KakaoTalk is not ready they keep the last picture, dimmed, with one line saying why.
import AppKit
import AVFoundation
import UserNotifications

final class MirrorViewerSession: NSObject {
    private(set) var config: MirrorConfig
    private let client = MirrorClient()
    private var windows: [UInt32: MirrorRemoteWindow] = [:]
    private var remote: [MirrorWindow] = []
    private var placeholder: MirrorRemoteWindow?
    private var shown = false
    private var running = false
    private(set) var linked = false
    private var peer: Tailscale.Peer?
    private var allowedAIs: [String] = []
    private(set) var kakaoState = ""
    private var unread: [String: Int]?      // nil until the first count after linking
    private var timer: Timer?
    private var anchor: CGPoint?            // where the remote main window's top-left corner is shown here
    private let formats = Locked<[UInt32: CMVideoFormatDescription]>([:])
    private let keyAsked = Locked<[UInt32: Date]>([:])
    private let device = Host.current().localizedName ?? ProcessInfo.processInfo.hostName

    init(config: MirrorConfig) { self.config = config }

    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !running else { return }
        running = true
        let device = self.device
        client.hello = { ["v": MirrorWire.version, "role": "view", "device": device, "apps": ["kakao"]] }
        client.onPeers = { [weak self] names in
            guard let self, self.running else { return }
            self.setStatus { $0.peers = names }
        }
        client.onProblem = { [weak self] text in
            guard let self, self.running else { return }
            self.setStatus { $0.message = text }
        }
        client.onLatency = { [weak self] ms in DispatchQueue.main.async { self?.setStatus { $0.latencyMS = ms } } }
        client.onLinked = { [weak self] c, peer, hello in
            let device = c.device
            DispatchQueue.main.async { self?.linked(peer, device: device, hello: hello) }
        }
        client.onLost = { [weak self] _ in
            self?.formats.set([:])
            DispatchQueue.main.async { self?.lost() }
        }
        client.onMessage = { [weak self] kind, object, payload in self?.message(kind, object, payload) }
        client.start(preferred: config.peer)
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.writeState() }
        if config.notify { MirrorNotifier.shared.attach(self) }
        writeState()
    }

    func update(_ new: MirrorConfig) {
        config = new
        client.prefer(new.peer)
        if new.notify { MirrorNotifier.shared.attach(self) }
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard running else { return }
        running = false
        timer?.invalidate()
        timer = nil
        client.stop()
        for w in windows.values { w.close() }
        windows.removeAll()
        placeholder?.close()
        placeholder = nil
        MirrorNotifier.shared.detach(self)
    }

    /// Show the sharing Mac's KakaoTalk main window here.
    func openMain() {
        guard running else { return }
        shown = true
        NSApp.activate(ignoringOtherApps: true)
        if remote.isEmpty {
            if placeholder == nil {
                placeholder = MirrorRemoteWindow(id: 0, kind: "main", session: self)
                placeholder?.update(MirrorWindow(id: 0, title: L("KakaoTalk"), kind: "main", frame: CGRect(x: 0, y: 0, width: 420, height: 640), z: 0, focused: true), subtitle: subtitle)
                placeholder?.center()
            }
            placeholder?.show(key: true)
            refreshDim()
            return
        }
        arrange()
        let main = remote.first { $0.kind == "main" }.flatMap { windows[$0.id] }
        for w in remote.reversed() where w.kind != "menu" { windows[w.id]?.show(key: false) }
        (main ?? remote.first(where: { $0.kind != "menu" }).flatMap { windows[$0.id] })?.show(key: true)
    }

    /// The main window was closed here: every mirrored window goes away until Open.
    func hideAll() {
        shown = false
        for w in windows.values { w.hide() }
        placeholder?.hide()
    }

    var canInput: Bool { linked && kakaoState == "ready" }

    private var subtitle: String { MirrorController.shared.status.device }

    private func setStatus(_ change: (inout MirrorStatus) -> Void) {
        var s = MirrorController.shared.status
        change(&s)
        MirrorController.shared.status = s
    }

    // MARK: Link

    private func linked(_ peer: Tailscale.Peer, device: String, hello: [String: Any]) {
        guard running else { return }
        linked = true
        self.peer = peer
        allowedAIs = (hello["allowed_ais"] as? [String]) ?? []
        kakaoState = hello["state"] as? String ?? ""
        unread = nil
        setStatus {
            $0.connected = true
            $0.device = device
            $0.remoteKakao = self.kakaoState
            $0.message = ""
        }
        refreshDim()
        writeState()
    }

    private func lost() {
        guard running else { return }
        linked = false
        setStatus {
            $0.connected = false
            $0.latencyMS = nil
        }
        refreshDim()
        writeState()
    }

    /// Client queue.
    private func message(_ kind: MirrorKind, _ o: [String: Any], _ payload: Data) {
        switch kind {
        case .video:
            video(payload)
        case .windows:
            let list = (o["windows"] as? [[String: Any]] ?? []).compactMap(Self.window)
            DispatchQueue.main.async { self.windowsChanged(list) }
        case .state:
            let state = o["state"] as? String ?? ""
            DispatchQueue.main.async {
                guard self.running else { return }
                self.kakaoState = state
                self.setStatus { $0.remoteKakao = state }
                self.refreshDim()
                self.writeState()
            }
        case .unread:
            DispatchQueue.main.async { self.unreadChanged(o) }
        default:
            break
        }
    }

    static func window(_ o: [String: Any]) -> MirrorWindow? {
        func n(_ k: String) -> Double? { (o[k] as? NSNumber)?.doubleValue }
        guard let id = (o["id"] as? NSNumber)?.uint32Value, id != 0, let x = n("x"), let y = n("y"), let w = n("w"), let h = n("h"),
              w >= 1, h >= 1, w <= 20_000, h <= 20_000 else { return nil }
        let kind = ["main", "chat", "menu"].contains(o["kind"] as? String ?? "") ? o["kind"] as! String : "chat"
        return MirrorWindow(id: id, title: String((o["title"] as? String ?? "").prefix(200)), kind: kind,
                            frame: CGRect(x: x, y: y, width: w, height: h), z: (o["z"] as? NSNumber)?.intValue ?? 0,
                            focused: o["focused"] as? Bool ?? false)
    }

    /// Client queue: one frame to its window's layer; a frame that cannot be decoded asks for a keyframe.
    private func video(_ payload: Data) {
        guard let (id, _, avcc) = MirrorVideo.parse(payload) else { return }
        guard let (sample, format) = MirrorVideo.sample(avcc, format: formats.get[id]) else {
            keyframe(id)
            return
        }
        formats.update { $0[id] = format }
        DispatchQueue.main.async {
            guard let w = self.windows[id] else { return }
            if !w.enqueue(sample) { self.keyframe(id) }
        }
    }

    func keyframe(_ id: UInt32) {
        let now = Date()
        let due = keyAsked.update { asked -> Bool in
            if let t = asked[id], now.timeIntervalSince(t) < 1 { return false }
            asked[id] = now
            return true
        }
        if due { client.send(.keyframeRequest, json: ["id": id]) }
    }

    func send(_ input: [String: Any]) {
        guard canInput else { return }
        client.send(.input, json: input)
    }

    private func windowsChanged(_ list: [MirrorWindow]) {
        guard running else { return }
        let ids = Set(list.map(\.id))
        for (id, w) in windows where !ids.contains(id) {
            w.close()
            windows[id] = nil
            formats.update { $0[id] = nil }
        }
        let main = list.first { $0.kind == "main" }
        if anchor == nil || main == nil { anchor = nil }
        remote = list
        for r in list {
            let w = windows[r.id] ?? {
                let made = MirrorRemoteWindow(id: r.id, kind: r.kind, session: self)
                windows[r.id] = made
                keyframe(r.id)
                return made
            }()
            w.update(r, subtitle: MirrorController.shared.status.device)
        }
        arrange()
        if shown {
            if let p = placeholder, !list.isEmpty {
                p.close()
                placeholder = nil
                openMain()
                return
            }
            for r in list.reversed() { windows[r.id]?.show(key: false) }
        }
        refreshDim()
    }

    /// New windows appear where they are on the sharing Mac, relative to its main window; menus
    /// over the window they belong to.
    private func arrange() {
        guard let screen = NSScreen.main?.visibleFrame else { return }
        let main = remote.first { $0.kind == "main" } ?? remote.first { $0.kind != "menu" }
        guard let main else { return }
        if anchor == nil {
            if let w = windows[main.id], w.placed, let top = w.contentTopLeft {
                anchor = top
            } else {
                anchor = CGPoint(x: screen.midX - main.frame.width / 2, y: screen.maxY - 40)
            }
        }
        guard let anchor else { return }
        for r in remote {
            guard let w = windows[r.id] else { continue }
            if r.kind == "menu" {
                let parent = remote.first { $0.kind != "menu" && $0.frame.contains(r.frame.origin) } ?? main
                if let pw = windows[parent.id], let top = pw.contentTopLeft {
                    w.place(CGPoint(x: top.x + r.frame.minX - parent.frame.minX, y: top.y - (r.frame.minY - parent.frame.minY)), force: true)
                }
            } else if !w.placed {
                w.place(CGPoint(x: anchor.x + r.frame.minX - main.frame.minX, y: anchor.y - (r.frame.minY - main.frame.minY)), force: false)
            }
        }
    }

    private func refreshDim() {
        let line: String?
        if !linked {
            line = MirrorController.shared.status.peers.isEmpty && placeholder != nil ? L("Searching…") : L("Link lost · reconnecting…")
        } else if kakaoState != "ready" {
            line = KakaoState.Value(reason: kakaoState).text
        } else {
            line = nil
        }
        for w in windows.values { w.dim(line) }
        placeholder?.dim(line ?? L("Waiting for KakaoTalk's windows…"))
    }

    // MARK: Unread and notifications

    private func unreadChanged(_ o: [String: Any]) {
        guard running else { return }
        let rooms = (o["rooms"] as? [[String: Any]] ?? []).compactMap { r -> (String, Int, String?)? in
            guard let name = r["name"] as? String, let n = (r["unread"] as? NSNumber)?.intValue else { return nil }
            return (name, n, r["preview"] as? String)
        }
        setStatus { $0.unread = (o["total"] as? NSNumber)?.intValue ?? 0 }
        let before = unread
        unread = Dictionary(rooms.map { ($0.0, $0.1) }, uniquingKeysWith: { a, _ in a })
        guard let before, config.notify else { return }
        let lookingAtIt = NSApp.isActive && windows.values.contains { $0.isKey }
        guard !lookingAtIt else { return }
        let fresh = rooms.filter { $0.1 > (before[$0.0] ?? 0) }
        for (name, count, preview) in fresh.prefix(3) {
            let body = config.notifyPreview ? (preview ?? "") : ""
            MirrorNotifier.shared.post(room: name, body: body.isEmpty ? String(format: L("%ld unread"), count) : body)
        }
    }

    private func writeState() {
        guard running else { return }
        var fields: [String: Any] = ["role": "view", "connected": linked, "allowed_ais": allowedAIs, "kakao_state": kakaoState]
        if linked, let peer { fields["peer"] = ["name": peer.name, "host": peer.host, "port": Int(MirrorWire.port)] }
        MirrorStateFile.write(fields)
    }
}

// MARK: Notifications

/// New KakaoTalk messages on the sharing Mac as notifications here; clicking one opens the mirror.
final class MirrorNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = MirrorNotifier()
    private weak var session: MirrorViewerSession?
    private var asked = false
    private var allowed = false

    func attach(_ s: MirrorViewerSession) {
        session = s
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    func detach(_ s: MirrorViewerSession) {
        guard session === s else { return }
        session = nil
    }

    func post(room: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        let send = {
            let content = UNMutableNotificationContent()
            content.title = room
            content.subtitle = L("KakaoTalk")
            content.body = body
            content.sound = .default
            content.threadIdentifier = "mirror." + room
            center.add(UNNotificationRequest(identifier: "mirror." + UUID().uuidString, content: content, trigger: nil))
        }
        if allowed { send(); return }
        guard !asked else { return }
        asked = true
        // Asked once, the first time there is something to say (the viewing Mac needs nothing else).
        center.requestAuthorization(options: [.alert, .sound]) { ok, _ in
            DispatchQueue.main.async {
                self.allowed = ok
                if ok { send() }
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        if #available(macOS 11.0, *) { done([.banner, .sound]) } else { done([.alert, .sound]) }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        DispatchQueue.main.async { self.session?.openMain() }
        done()
    }
}

// MARK: One window

/// One of the sharing Mac's KakaoTalk windows, here: a titled window (a borderless panel for
/// menus) whose content is the video and takes the clicks and typing.
final class MirrorRemoteWindow: NSObject, NSWindowDelegate {
    let id: UInt32
    let kind: String
    private(set) var remote = MirrorWindow(id: 0, title: "", kind: "chat", frame: .zero, z: 0, focused: false)
    private(set) var placed = false
    private let window: NSWindow
    private let screen: MirrorScreenView
    private weak var session: MirrorViewerSession?
    private var resizing = false

    init(id: UInt32, kind: String, session: MirrorViewerSession) {
        self.id = id
        self.kind = kind
        self.session = session
        screen = MirrorScreenView(frame: NSRect(x: 0, y: 0, width: 400, height: 600))
        if kind == "menu" {
            let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = .popUpMenu
            panel.hasShadow = true
            panel.becomesKeyOnlyIfNeeded = true
            window = panel
        } else {
            window = NSWindow(contentRect: screen.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
            window.collectionBehavior = [.managed, .fullScreenNone]
            window.tabbingMode = .disallowed
        }
        window.isReleasedWhenClosed = false
        window.contentView = screen
        super.init()
        window.delegate = self
        window.initialFirstResponder = screen
        screen.owner = self
    }

    var isKey: Bool { window.isKeyWindow }
    var viewer: MirrorViewerSession? { session }

    /// The content's top-left corner on the screen (AppKit coordinates), once placed.
    var contentTopLeft: CGPoint? {
        let r = window.contentRect(forFrameRect: window.frame)
        return CGPoint(x: r.minX, y: r.maxY)
    }

    func update(_ r: MirrorWindow, subtitle: String) {
        let sizeChanged = r.frame.size != remote.frame.size
        remote = r
        window.title = r.title.isEmpty ? L("KakaoTalk") : r.title
        if #available(macOS 11.0, *), kind != "menu" { window.subtitle = subtitle }
        screen.remoteSize = r.frame.size
        if sizeChanged && !resizing {
            let top = contentTopLeft
            window.setContentSize(r.frame.size)
            if placed, let top { place(top, force: true) }
        }
    }

    /// Puts the content's top-left corner at `top` (AppKit coordinates), kept on a screen.
    func place(_ top: CGPoint, force: Bool) {
        guard force || !placed else { return }
        placed = true
        let content = NSRect(x: top.x, y: top.y - remote.frame.height, width: remote.frame.width, height: remote.frame.height)
        var frame = window.frameRect(forContentRect: content)
        if kind != "menu", let screen = NSScreen.screens.first(where: { $0.visibleFrame.intersects(frame) }) ?? NSScreen.main {
            frame = window.constrainFrameRect(frame, to: screen)
        }
        window.setFrame(frame, display: true)
    }

    func center() { window.center(); placed = true }

    func show(key: Bool) {
        if key { window.makeKeyAndOrderFront(nil); window.makeFirstResponder(screen) } else { window.orderFront(nil) }
    }

    func hide() { window.orderOut(nil) }

    func close() {
        window.delegate = nil
        window.orderOut(nil)
        window.close()
    }

    func enqueue(_ sample: CMSampleBuffer) -> Bool { screen.enqueue(sample) }

    func dim(_ line: String?) { screen.dim(line) }

    func send(_ input: [String: Any]) {
        var o = input
        o["id"] = id
        session?.send(o)
    }

    var canInput: Bool { id != 0 && (session?.canInput ?? false) }

    // NSWindowDelegate

    /// A chat window closes on the sharing Mac (and then here); the main window only hides here.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if kind != "chat" { session?.hideAll() } else if canInput { send(["type": "close"]) } else { hide() }
        return false
    }

    func windowWillStartLiveResize(_ notification: Notification) { resizing = true }

    func windowDidEndLiveResize(_ notification: Notification) {
        resizing = false
        let size = window.contentRect(forFrameRect: window.frame).size
        send(["type": "resize", "w": Int(size.width.rounded()), "h": Int(size.height.rounded())])
    }
}

/// The video, a dim layer with one line, the syllable being composed, and the input.
final class MirrorScreenView: NSView, NSTextInputClient {
    weak var owner: MirrorRemoteWindow?
    var remoteSize = CGSize(width: 400, height: 600)
    private let video = AVSampleBufferDisplayLayer()
    private let shade = CALayer()
    private let line = NSTextField(labelWithString: "")
    private let bubble = NSTextField(labelWithString: "")
    private var marked = ""
    private var pendingDrag: [String: Any]?
    private var pendingScroll = CGPoint.zero
    private var scrollAt: CGPoint?
    private var flushTimer: Timer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        video.videoGravity = .resizeAspect
        layer?.addSublayer(video)
        shade.backgroundColor = NSColor.black.withAlphaComponent(0.5).cgColor
        shade.isHidden = true
        layer?.addSublayer(shade)
        line.font = .systemFont(ofSize: 13, weight: .semibold)
        line.textColor = .white
        line.alignment = .center
        line.isHidden = true
        line.maximumNumberOfLines = 2
        addSubview(line)
        bubble.font = .systemFont(ofSize: 15)
        bubble.drawsBackground = true
        bubble.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.9)
        bubble.textColor = .white
        bubble.isHidden = true
        addSubview(bubble)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.frame = bounds
        shade.frame = bounds
        CATransaction.commit()
        line.frame = NSRect(x: 12, y: bounds.midY - 20, width: bounds.width - 24, height: 40)
        layoutBubble()
    }

    private func layoutBubble() {
        bubble.sizeToFit()
        bubble.frame = NSRect(x: 12, y: bounds.height - bubble.frame.height - 12, width: bubble.frame.width + 8, height: bubble.frame.height)
    }

    func enqueue(_ sample: CMSampleBuffer) -> Bool {
        if video.status == .failed { video.flush(); return false }
        video.enqueue(sample)
        return video.status != .failed
    }

    func dim(_ text: String?) {
        shade.isHidden = text == nil
        line.isHidden = text == nil
        line.stringValue = text ?? ""
    }

    // MARK: Mouse

    private func remotePoint(_ event: NSEvent) -> (Int, Int) {
        let p = convert(event.locationInWindow, from: nil)
        let sx = remoteSize.width / max(bounds.width, 1), sy = remoteSize.height / max(bounds.height, 1)
        return (Int((p.x * sx).rounded()), Int((p.y * sy).rounded()))
    }

    private func click(_ event: NSEvent, phase: String, button: String) {
        guard let owner, owner.canInput else { return }
        commitMarked()
        flush()
        let (x, y) = remotePoint(event)
        var o: [String: Any] = ["type": "click", "phase": phase, "button": button, "x": x, "y": y, "count": max(1, event.clickCount)]
        if phase == "drag" {
            o["count"] = 1
            pendingDrag = o
            startFlushing()
            return
        }
        owner.send(o)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        click(event, phase: "down", button: "left")
    }
    override func mouseDragged(with event: NSEvent) { click(event, phase: "drag", button: "left") }
    override func mouseUp(with event: NSEvent) { click(event, phase: "up", button: "left") }
    override func rightMouseDown(with event: NSEvent) { click(event, phase: "down", button: "right") }
    override func rightMouseDragged(with event: NSEvent) { click(event, phase: "drag", button: "right") }
    override func rightMouseUp(with event: NSEvent) { click(event, phase: "up", button: "right") }

    override func scrollWheel(with event: NSEvent) {
        guard let owner, owner.canInput else { return }
        let k: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
        pendingScroll.x += event.scrollingDeltaX * k
        pendingScroll.y += event.scrollingDeltaY * k
        let (x, y) = remotePoint(event)
        scrollAt = CGPoint(x: x, y: y)
        startFlushing()
    }

    /// Drags and scrolling go at most 60 times a second.
    private func startFlushing() {
        guard flushTimer == nil else { return }
        flushTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.flush() }
    }

    private func flush() {
        if let d = pendingDrag { owner?.send(d); pendingDrag = nil }
        if let at = scrollAt, pendingScroll != .zero {
            owner?.send(["type": "scroll", "x": Int(at.x), "y": Int(at.y), "dx": Int(pendingScroll.x.rounded()), "dy": Int(pendingScroll.y.rounded())])
            pendingScroll = .zero
        }
        if pendingDrag == nil && pendingScroll == .zero {
            flushTimer?.invalidate()
            flushTimer = nil
        }
    }

    // MARK: Keys

    static func mods(_ flags: NSEvent.ModifierFlags) -> [String] {
        var out: [String] = []
        if flags.contains(.command) { out.append("cmd") }
        if flags.contains(.shift) { out.append("shift") }
        if flags.contains(.option) { out.append("opt") }
        if flags.contains(.control) { out.append("ctrl") }
        return out
    }

    private func sendKey(_ event: NSEvent) {
        guard let owner, owner.canInput else { return }
        owner.send(["type": "key", "key": Int(event.keyCode), "mods": Self.mods(event.modifierFlags)])
    }

    override func keyDown(with event: NSEvent) {
        guard let owner, owner.canInput else { return }
        if event.modifierFlags.contains(.command) { commitMarked(); sendKey(event); return }
        interpretKeyEvents([event])
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.isKeyWindow == true, window?.firstResponder === self,
              event.modifierFlags.contains(.command) else { return super.performKeyEquivalent(with: event) }
        if event.keyCode == 13, owner?.kind != "chat" {   // ⌘W on the main window: hide it here
            owner?.viewer?.hideAll()
            return true
        }
        commitMarked()
        sendKey(event)
        return true
    }

    private func commitMarked() {
        guard !marked.isEmpty else { return }
        let text = marked
        setMarked("")
        inputContext?.discardMarkedText()
        owner?.send(["type": "text", "text": text])
    }

    private func setMarked(_ text: String) {
        marked = text
        bubble.stringValue = text
        bubble.isHidden = text.isEmpty
        layoutBubble()
    }

    // MARK: NSTextInputClient

    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        setMarked("")
        guard !text.isEmpty, let owner, owner.canInput else { return }
        owner.send(["type": "text", "text": text])
    }

    override func doCommand(by selector: Selector) {
        // Return, Delete, arrows, Escape…: the key itself, as pressed.
        if let e = NSApp.currentEvent, e.type == .keyDown { sendKey(e) }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        setMarked((string as? NSAttributedString)?.string ?? (string as? String) ?? "")
    }

    func unmarkText() { commitMarked() }

    func selectedRange() -> NSRange { NSRange(location: (marked as NSString).length, length: 0) }

    func markedRange() -> NSRange {
        marked.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: 0, length: (marked as NSString).length)
    }

    func hasMarkedText() -> Bool { !marked.isEmpty }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let r = marked.isEmpty ? NSRect(x: 12, y: bounds.height - 30, width: 1, height: 20) : bubble.frame
        guard let window else { return .zero }
        return window.convertToScreen(convert(r, to: nil))
    }

    func characterIndex(for point: NSPoint) -> Int { 0 }
}
