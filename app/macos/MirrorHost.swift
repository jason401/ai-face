// The sharing Mac's side of mirroring (role Share): finds KakaoTalk's windows, captures each with
// ScreenCaptureKit, encodes H.264 (MirrorEncoder) and sends it to the viewing Mac over MirrorLink;
// puts the viewer's clicks and typing into KakaoTalk only (MirrorInput); answers the viewing Mac's
// AI calls through this Mac's own server, with this Mac's AI settings. Watches KakaoState and
// stops capturing while KakaoTalk is not ready (locked, quit, logged out...).
//
// Capture runs only while a viewing Mac is linked and KakaoTalk is ready. Windows are found with
// SCShareableContent every second, sooner after an accessibility notification or an input (a menu
// opening). While someone views, KakaoTalk's windows sit on a virtual display of their own ("AI
// Face Mirroring", HiDPI) when this macOS makes one: nothing else covers them there, and a Mac
// mini without a monitor still has a screen to draw them on. They go back to the main display
// when the last viewer has been gone a minute, and macOS moves them back by itself if AI Face ends.
import AppKit
import IOKit.pwr_mgt
import ScreenCaptureKit

/// One of KakaoTalk's windows as the viewing Mac gets it.
struct MirrorWindow: Equatable {
    var id: UInt32
    var title: String
    var kind: String        // main, chat, menu
    var frame: CGRect       // global points, top-left origin
    var z: Int              // 0 = frontmost
    var focused: Bool

    var json: [String: Any] {
        ["id": id, "title": title, "kind": kind, "x": Int(frame.minX.rounded()), "y": Int(frame.minY.rounded()),
         "w": Int(frame.width.rounded()), "h": Int(frame.height.rounded()), "z": z, "focused": focused]
    }
}

final class MirrorHost {
    private(set) var config: MirrorConfig
    private let server = MirrorServer()
    private let capture = MirrorCapture()
    private let input = MirrorInput()
    private let unread = KakaoUnread()
    private let display = MirrorDisplay()
    private final class Viewer {
        let connection: MirrorConnection
        var waiting = Set<UInt32>()   // windows whose video waits for a keyframe (the link was full)
        init(_ c: MirrorConnection) { connection = c }
    }
    private let viewers = Locked<[ObjectIdentifier: Viewer]>([:])
    private let hello = Locked<[String: Any]>([:])
    private let kakaoPID = Locked<pid_t>(0)
    private let capturing = Locked(false)
    private let keyAsked = Locked<[UInt32: Date]>([:])
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var timer: Timer?
    private var lastInput: Date?
    private var lastWrite = Date.distantPast
    private var assertion: IOPMAssertionID = 0
    private var releaseDisplay: DispatchWorkItem?
    private var running = false
    private let device = Host.current().localizedName ?? ProcessInfo.processInfo.hostName

    init(config: MirrorConfig) { self.config = config }

    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !running else { return }
        running = true
        KakaoState.shared.start("mirror")
        let center = NotificationCenter.default
        observers.append((center, center.addObserver(forName: KakaoState.changed, object: nil, queue: .main) { [weak self] _ in self?.kakaoChanged() }))
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append((workspace, workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.input.frontmost.set(app?.processIdentifier ?? 0)
            self?.capture.refreshSoon()
        }))
        input.frontmost.set(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
        input.activate = { pid in   // main thread: no AX here (MirrorInput sets AXFrontmost on its own queue)
            NSRunningApplication(processIdentifier: pid)?.activate(options: [])
        }
        input.onUsed = { [weak self] type in DispatchQueue.main.async { self?.used(type) } }
        capture.frontmost = { [weak self] in self?.input.frontmost.get ?? 0 }
        capture.onWindows = { [weak self] list in self?.windowsChanged(list) }
        capture.onVideo = { [weak self] id, packet, key in self?.broadcast(id, packet, key) }
        capture.onProblem = { [weak self] text in self?.problem(text) }
        capture.place = { [weak self] windows in self?.display.place(windows) ?? false }
        unread.onChange = { [weak self] payload in self?.each { $0.send(.unread, json: payload) } }
        server.onProblem = { [weak self] text in self?.problem(text) }
        server.onHello = { [weak self] c, _ in self?.helloFrom(c) }
        server.onMessage = { [weak self] c, kind, object, _ in self?.message(c, kind, object) }
        server.onClosed = { [weak self] c in
            guard let self else { return }
            if self.viewers.update({ $0.removeValue(forKey: ObjectIdentifier(c)) }) != nil {
                DispatchQueue.main.async { self.viewersChanged() }
            }
        }
        kakaoChanged()
        server.start()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.writeState() }
        writeState()
    }

    func update(_ new: MirrorConfig) {
        config = new
        holdDisplay()
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard running else { return }
        running = false
        for (center, o) in observers { center.removeObserver(o) }
        observers.removeAll()
        timer?.invalidate()
        timer = nil
        server.stop()
        viewers.set([:])
        capturing.set(false)
        input.enabled.set(false)
        capture.stop()
        unread.stop()
        releaseDisplay?.cancel()
        display.release()
        setStatus { $0.virtualDisplay = false }
        holdDisplay()
        KakaoState.shared.stop("mirror")
        MirrorStateFile.remove()
    }

    private func setStatus(_ change: (inout MirrorStatus) -> Void) {
        var s = MirrorController.shared.status
        change(&s)
        MirrorController.shared.status = s
    }

    private func problem(_ text: String) { setStatus { $0.message = text } }

    private func each(_ body: (MirrorConnection) -> Void) {
        for v in viewers.get.values { body(v.connection) }
    }

    // MARK: KakaoTalk and the viewers

    private func kakaoChanged() {
        let state = KakaoState.shared
        kakaoPID.set(KakaoApp.running?.processIdentifier ?? 0)
        hello.set(["state": state.value.code, "version": state.version ?? NSNull()])
        each { $0.send(.state, json: ["state": state.value.code, "version": state.version ?? NSNull()]) }
        updateCapture()
    }

    /// Server queue: a viewing Mac (or the other Mac's AI server) linked.
    private func helloFrom(_ c: MirrorConnection) {
        var h = hello.get
        h["v"] = MirrorWire.version
        h["role"] = "share"
        h["device"] = device
        h["apps"] = ["kakao"]
        h["allowed_ais"] = Self.allowedAIs()
        let state = h["state"] ?? "kakao_off"
        h["state"] = state
        c.send(.hello, json: h)
        guard c.role == .view else { return }
        viewers.update { $0[ObjectIdentifier(c)] = Viewer(c) }
        DispatchQueue.main.async { self.viewersChanged() }
    }

    /// Server queue.
    private func message(_ c: MirrorConnection, _ kind: MirrorKind, _ o: [String: Any]) {
        switch kind {
        case .keyframeRequest:
            let id = (o["id"] as? NSNumber)?.uint32Value ?? 0
            DispatchQueue.main.async { self.keyframe(for: c, id: id) }
        case .input:
            guard c.role == .view, capturing.get else { return }
            input.handle(o, pid: kakaoPID.get)
        case .aiCall:
            aiCall(c, o)
        default:
            break
        }
    }

    private func viewersChanged() {
        guard running else { return }
        let list = viewers.get.values.map { $0.connection }
        setStatus {
            $0.connected = !list.isEmpty
            $0.device = list.map { $0.device }.sorted().joined(separator: ", ")
        }
        if list.isEmpty { unread.stop() } else { unread.start() }
        updateCapture()
        holdDisplay()
        writeState()
    }

    private func updateCapture() {
        let want = running && !viewers.get.isEmpty && KakaoState.shared.value == .ready
        capturing.set(want)
        input.enabled.set(want)
        if want {
            releaseDisplay?.cancel()
            releaseDisplay = nil
            if !display.active {
                display.create { [weak self] ok in
                    guard let self else { return }
                    if ok && !self.capturing.get { self.display.release() }   // nobody views any more
                    self.setStatus { $0.virtualDisplay = ok && self.capturing.get }
                    self.capture.refreshSoon()
                }
            }
            capture.start()
        } else {
            capture.stop()
            // The windows stay where they are for a minute: a viewer that reconnects finds them in place.
            if display.active, releaseDisplay == nil {
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.capturing.get else { return }
                    self.releaseDisplay = nil
                    self.display.release()
                    self.setStatus { $0.virtualDisplay = false }
                }
                releaseDisplay = work
                DispatchQueue.main.asyncAfter(deadline: .now() + (viewers.get.isEmpty ? 60 : 300), execute: work)
            }
        }
        if display.bounds == nil { setStatus { $0.virtualDisplay = false } }
    }

    private func windowsChanged(_ list: [MirrorWindow]) {
        input.targets.set(Dictionary(uniqueKeysWithValues: list.map {
            ($0.id, MirrorInput.Target(frame: $0.frame, kind: $0.kind, title: $0.title))
        }))
        each { $0.send(.windows, json: ["windows": list.map(\.json)]) }
    }

    /// id 0: everything again (a new link): state, windows, unread and a keyframe of every window.
    private func keyframe(for c: MirrorConnection, id: UInt32) {
        if id == 0 {
            c.send(.state, json: ["state": KakaoState.shared.value.code, "version": KakaoState.shared.version ?? NSNull()])
            c.send(.windows, json: ["windows": capture.windows.map(\.json)])
            if let u = unread.last { c.send(.unread, json: u) }
            viewers.update { $0[ObjectIdentifier(c)]?.waiting.removeAll() }
        }
        capture.requestKeyframe(id == 0 ? nil : id)
    }

    /// Video to every viewer; a viewer whose link is full skips frames of that window until a
    /// keyframe can go (asked for once the link drained).
    private func broadcast(_ id: UInt32, _ packet: Data, _ key: Bool) {
        var ask = false
        viewers.update { all in
            for v in all.values {
                let queued = v.connection.queued
                if v.waiting.contains(id) {
                    if key && queued < 2 << 20 {
                        v.connection.send(.video, payload: packet)
                        v.waiting.remove(id)
                    } else if queued < 1 << 20 {
                        ask = true
                    }
                } else if queued > (key ? 12 << 20 : 4 << 20) {
                    v.waiting.insert(id)
                } else {
                    v.connection.send(.video, payload: packet)
                }
            }
        }
        guard ask else { return }
        let now = Date()
        let due = keyAsked.update { asked -> Bool in
            if let t = asked[id], now.timeIntervalSince(t) < 0.5 { return false }
            asked[id] = now
            return true
        }
        if due { DispatchQueue.main.async { self.capture.requestKeyframe(id) } }
    }

    private func used(_ type: String) {
        lastInput = Date()
        if Date().timeIntervalSince(lastWrite) > 1 { writeState() }
        if type != "scroll" { capture.refreshSoon(0.15) }
    }

    /// No display sleep while someone views (when the user wants that).
    private func holdDisplay() {
        let want = running && config.keepDisplayOn && !viewers.get.isEmpty
        if want && assertion == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "AI Face mirroring: a viewing Mac is connected" as CFString, &assertion)
        } else if !want && assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
        }
    }

    private func writeState() {
        guard running else { return }
        lastWrite = Date()
        var fields: [String: Any] = ["role": "share", "viewers": viewers.get.count]
        if let t = lastInput { fields["last_input"] = t.timeIntervalSince1970 }
        MirrorStateFile.write(fields)
    }

    // MARK: AI calls

    /// The AIs this Mac lets read KakaoTalk: all of them while kakao.on (which app may use which tool is
    /// that app's own rule; settings.json kakao.apps only feeds the old limits of connections.py).
    static func allowedAIs() -> [String] {
        guard let data = try? Data(contentsOf: MirrorConfig.settingsURL),
              let all = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let kakao = all["kakao"] as? [String: Any], kakao["on"] as? Bool == true else { return [] }
        return ["claude", "gpt", "illuminati"]
    }

    /// The server route of an AI's KakaoTalk tool (docs/MIRRORING.md), nil for an unknown tool.
    static func route(tool: String, agent: String, args: [String: Any]) -> String? {
        func value(_ k: String) -> String? {
            switch args[k] {
            case let s as String: return String(s.prefix(500))
            case let n as NSNumber: return n.stringValue
            default: return nil
            }
        }
        var items = [URLQueryItem(name: "agent", value: agent)]
        let path: String
        switch tool {
        case "status": path = "kakao/ai_status"
        case "chats":
            path = "kakao/chats"
            items.append(URLQueryItem(name: "limit", value: value("limit")))
            if args["unread"] as? Bool == true || value("unread") == "1" { items.append(URLQueryItem(name: "unread", value: "1")) }
        case "read":
            path = "kakao/read"
            items += [URLQueryItem(name: "room", value: value("room")), URLQueryItem(name: "limit", value: value("limit"))]
        case "search":
            path = "kakao/search"
            items += [URLQueryItem(name: "q", value: value("q")), URLQueryItem(name: "limit", value: value("limit"))]
        default: return nil
        }
        var c = URLComponents()
        c.path = path
        c.queryItems = items.filter { $0.value != nil }
        // parse_qs reads "+" as a space.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.string
    }

    /// Through this Mac's own server, so this Mac's settings decide (kakao_access.py).
    private func aiCall(_ c: MirrorConnection, _ o: [String: Any]) {
        let id = o["id"] ?? 0
        let agent = String((o["agent"] as? String ?? "").prefix(20))
        let args = o["args"] as? [String: Any] ?? [:]
        let reply: (Int, String) -> Void = { status, text in
            var out: [String: Any] = ["id": id, "status": status]
            out[status == 200 ? "text" : "message"] = String(text.prefix(60_000))
            c.send(.aiResult, json: out)
        }
        guard let tool = o["tool"] as? String, let path = Self.route(tool: tool, agent: agent, args: args) else {
            reply(400, L("Unknown KakaoTalk tool.")); return
        }
        DispatchQueue.main.async {
            guard let url = API.shared.url(path) else { reply(400, L("AI Face is still starting. Try again in a moment.")); return }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 75)
            request.setValue(API.shared.token, forHTTPHeaderField: "X-ESP-Token")
            request.setValue("1", forHTTPHeaderField: "X-AIFace-Mirror")   // the viewing Mac checked its caller
            URLSession.shared.dataTask(with: request) { data, response, _ in
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                let body = data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
                if code == 200 {
                    reply(200, body["text"] as? String ?? "")
                } else {
                    reply(code == 403 ? 403 : 400, body["message"] as? String ?? L("The sharing Mac could not read KakaoTalk."))
                }
            }.resume()
        }
    }
}

// MARK: Windows and capture

/// KakaoTalk's windows (SCShareableContent every second) and one ScreenCaptureKit stream each.
final class MirrorCapture {
    var onWindows: (([MirrorWindow]) -> Void)?          // main
    var onVideo: ((UInt32, Data, Bool) -> Void)?         // any queue
    var onProblem: ((String) -> Void)?                   // main
    var frontmost: () -> pid_t = { 0 }
    /// Main thread: puts the windows on the virtual display; true when one was moved.
    var place: (([MirrorWindow]) -> Bool)?
    private(set) var windows: [MirrorWindow] = []
    private var streams: [UInt32: MirrorWindowStream] = [:]
    private var timer: Timer?
    private var running = false
    private var refreshing = false
    private var again = false
    private var soon: DispatchWorkItem?
    private var mainFrame: CGRect?
    /// Frames of KakaoTalk's accessibility windows (nil: not known), and the windows found among them.
    private var axFrames: [CGRect]?
    private var real: Set<UInt32> = []
    private var axBusy = false
    private let axQueue = DispatchQueue(label: "local.aiface.mirror-ax")
    private var observer: AXObserver?
    private var observed: pid_t = 0
    private var problem = ""

    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !running else { return }
        running = true
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        refresh()
    }

    func stop() {
        guard running else { return }
        running = false
        timer?.invalidate()
        timer = nil
        soon?.cancel()
        for s in streams.values { s.stop() }
        streams.removeAll()
        unobserve()
    }

    func refreshSoon(_ delay: TimeInterval = 0.05) {
        guard running else { return }
        soon?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh() }
        soon = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func requestKeyframe(_ id: UInt32?) {
        if let id { streams[id]?.requestKeyframe() } else { streams.values.forEach { $0.requestKeyframe() } }
    }

    private func report(_ text: String) {
        guard text != problem else { return }
        problem = text
        onProblem?(text)
    }

    private func refresh() {
        guard running else { return }
        if refreshing { again = true; return }
        refreshing = true
        lookUpMain()
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshing = false
                guard self.running else { return }
                if let content {
                    self.report("")
                    self.apply(content.windows)
                } else if error != nil {
                    self.report(L("Screen Recording is not allowed: allow AI Face in System Settings → Privacy & Security."))
                }
                if self.again { self.again = false; self.refreshSoon() }
            }
        }
    }

    /// The main window's frame (its accessibility identifier tells it apart), every window's frame,
    /// and the observer that asks for a refresh when KakaoTalk opens, moves or closes a window.
    private func lookUpMain() {
        guard !axBusy, let pid = KakaoApp.running?.processIdentifier else { return }
        axBusy = true
        let attach = observed != pid
        axQueue.async { [weak self] in
            let ax = KakaoAX(pid: pid, perRequest: 0.5, stall: 2, total: 3)
            let frame = (try? ax.mainWindow()).flatMap { $0 }.flatMap { try? ax.frame($0) }
            // Every window's frame or none: a window left out would never be shown.
            let frames = (try? ax.windows()).flatMap { list -> [CGRect]? in
                let found = list.compactMap { try? ax.frame($0) }
                return found.count == list.count ? found : nil
            }
            var made: AXObserver?
            if attach, AXObserverCreate(pid, mirrorAXCallback, &made) == .success, let made {
                let app = ax.app
                for name in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXWindowMovedNotification,
                             kAXWindowResizedNotification, kAXMenuOpenedNotification, kAXMenuClosedNotification,
                             kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification, kAXUIElementDestroyedNotification] {
                    AXObserverAddNotification(made, app, name as CFString, nil)
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.axBusy = false
                self.mainFrame = frame
                self.axFrames = frames
                guard self.running, attach, let made else { return }
                self.unobserve()
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(made), .defaultMode)
                self.observer = made
                self.observed = pid
                MirrorCapture.current = self
            }
        }
    }

    private func unobserve() {
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode) }
        observer = nil
        observed = 0
        if MirrorCapture.current === self { MirrorCapture.current = nil }
    }

    static weak var current: MirrorCapture?

    private func apply(_ all: [SCWindow]) {
        let kakao = all.filter {
            $0.owningApplication?.bundleIdentifier == KakaoApp.bundleID && $0.isOnScreen && $0.frame.width >= 40 && $0.frame.height >= 20
        }
        real.formIntersection(kakao.map(\.windowID))
        let shown = kakao.filter { w in
            Self.shown(layer: w.windowLayer, title: w.title ?? "", frame: w.frame, known: real.contains(w.windowID), axFrames: axFrames) { real.insert(w.windowID) }
        }
        let order = Self.order()
        let pid = KakaoApp.running?.processIdentifier ?? -1
        var list: [MirrorWindow] = []
        var found: [UInt32: SCWindow] = [:]
        for w in shown.sorted(by: { (order[$0.windowID] ?? .max) < (order[$1.windowID] ?? .max) }).prefix(MirrorWire.maxWindows) {
            let title = w.title ?? ""
            let kind: String
            if w.windowLayer != 0 {
                kind = "menu"
            } else if let m = mainFrame {
                kind = Self.same(m, w.frame) ? "main" : "chat"
            } else {
                kind = ["카카오톡", "KakaoTalk"].contains(title) ? "main" : "chat"
            }
            list.append(MirrorWindow(id: w.windowID, title: String(title.prefix(200)), kind: kind, frame: w.frame, z: list.count, focused: false))
            found[w.windowID] = w
        }
        if frontmost() == pid, let i = list.firstIndex(where: { $0.kind != "menu" }) { list[i].focused = true }
        if place?(list) == true { refreshSoon(0.3) }
        if list != windows {
            windows = list
            onWindows?(list)
        }
        for (id, s) in streams where found[id] == nil {
            s.stop()
            streams[id] = nil
        }
        for (id, w) in found {
            let pixels = Self.pixels(for: w.frame)
            if let s = streams[id] {
                if s.pixels != pixels { s.resize(pixels) }
            } else {
                let s = MirrorWindowStream(window: w, pixels: pixels)
                s.onVideo = { [weak self] id, packet, key in self?.onVideo?(id, packet, key) }
                s.onStopped = { [weak self] id in
                    guard let self, self.streams[id] === s else { return }
                    self.streams[id] = nil
                    self.refreshSoon(0.5)
                }
                streams[id] = s
                s.start()
            }
        }
    }

    /// Menus and pop-ups (above the normal level) always; a normal window only when it is one of
    /// KakaoTalk's accessibility windows. While a window is captured, KakaoTalk opens a small window
    /// of its own ("Window", 66×20 pt, macOS 27) that is not one: it would show as a tiny mirror of
    /// the captured window. Once found, a window stays shown while it moves; when accessibility
    /// does not answer, everything but that small window is shown.
    static func shown(layer: Int, title: String, frame: CGRect, known: Bool, axFrames: [CGRect]?, found: () -> Void = {}) -> Bool {
        if layer != 0 || known { return true }
        guard let axFrames else { return !(title == "Window" && frame.width <= 100 && frame.height <= 40) }
        guard axFrames.contains(where: { same($0, frame) }) else { return false }
        found()
        return true
    }

    static func same(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 2 && abs(a.minY - b.minY) < 2 && abs(a.width - b.width) < 2 && abs(a.height - b.height) < 2
    }

    /// Front-to-back position of every window on screen.
    static func order() -> [CGWindowID: Int] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [:] }
        var out: [CGWindowID: Int] = [:]
        for (i, w) in list.enumerated() {
            if let n = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value { out[n] = i }
        }
        return out
    }

    /// The window's size in pixels of the display it is on, even, at most 4096 across.
    static func pixels(for frame: CGRect) -> CGSize {
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        CGGetDisplaysWithPoint(CGPoint(x: frame.midX, y: frame.midY), 1, &id, &count)
        var scale: CGFloat = 2
        if count > 0, let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 { scale = CGFloat(mode.pixelWidth) / CGFloat(mode.width) }
        scale = min(scale, 4096 / max(frame.width, frame.height, 1))
        func even(_ v: CGFloat) -> CGFloat { max(16, CGFloat(Int((v * scale).rounded()) & ~1)) }
        return CGSize(width: even(frame.width), height: even(frame.height))
    }
}

private func mirrorAXCallback(_ observer: AXObserver, _ element: AXUIElement, _ name: CFString, _ refcon: UnsafeMutableRawPointer?) {
    MirrorCapture.current?.refreshSoon()
}

/// One window's stream: ScreenCaptureKit frames whose content changed, into its own encoder.
final class MirrorWindowStream: NSObject, SCStreamOutput, SCStreamDelegate {
    let id: UInt32
    private(set) var pixels: CGSize
    var onVideo: ((UInt32, Data, Bool) -> Void)?
    var onStopped: ((UInt32) -> Void)?     // main
    private let window: SCWindow
    private var stream: SCStream?
    private let queue: DispatchQueue
    private var encoder: MirrorEncoder?    // on `queue`
    private var last: CVPixelBuffer?       // on `queue`: the picture a keyframe is made of when nothing changes

    init(window: SCWindow, pixels: CGSize) {
        self.window = window
        self.id = window.windowID
        self.pixels = pixels
        queue = DispatchQueue(label: "local.aiface.mirror-window-\(window.windowID)")
    }

    private var configuration: SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = Int(pixels.width)
        c.height = Int(pixels.height)
        c.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.showsCursor = false
        c.queueDepth = 5
        if #available(macOS 14.0, *) { c.ignoreShadowsSingleWindow = true }
        return c
    }

    func start() {
        let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration, delegate: self)
        do { try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue) } catch { return }
        stream = s
        s.startCapture { [weak self] error in
            guard error != nil, let self else { return }
            DispatchQueue.main.async { self.onStopped?(self.id) }
        }
    }

    func resize(_ pixels: CGSize) {
        self.pixels = pixels
        stream?.updateConfiguration(configuration) { _ in }
    }

    func stop() {
        stream?.stopCapture { _ in }
        stream = nil
        queue.async {
            self.encoder?.invalidate()
            self.encoder = nil
            self.last = nil
        }
    }

    func requestKeyframe() {
        queue.async {
            guard let encoder = self.encoder else { return }
            encoder.requestKeyframe()
            if let last = self.last { encoder.encode(last, time: CMClockGetTime(CMClockGetHostTimeClock())) }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              (info[.status] as? Int).flatMap(SCFrameStatus.init) == .complete,
              let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        let w = CVPixelBufferGetWidth(pixels), h = CVPixelBufferGetHeight(pixels)
        // Window capture reports every frame complete; the dirty rects tell whether anything changed.
        let sameSize = encoder.map { $0.width == Int32(w & ~1) && $0.height == Int32(h & ~1) } ?? false
        if sameSize, let dirty = info[.dirtyRects] as? [Any], dirty.isEmpty {
            last = pixels
            return
        }
        if encoder == nil || encoder!.width != Int32(w & ~1) || encoder!.height != Int32(h & ~1) {
            encoder?.invalidate()
            encoder = MirrorEncoder(width: w, height: h)
            let id = self.id
            encoder?.onFrame = { [weak self] data, key in self?.onVideo?(id, MirrorVideo.packet(id: id, keyframe: key, avcc: data), key) }
        }
        last = pixels
        encoder?.encode(pixels, time: sample.presentationTimeStamp)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.onStopped?(self.id) }
    }
}

// MARK: Virtual display

/// "AI Face Mirroring": a HiDPI display that exists only in software, where KakaoTalk's windows
/// sit while someone views. Used only when macOS really gives it 2x pixels (sharp text on the
/// viewing Mac's Retina screen); otherwise the windows stay where they are.
final class MirrorDisplay {
    static let size = CGSize(width: 1680, height: 1050)   // points
    private var display: AIFaceVirtualDisplay?     // online at 2x
    private var pending: AIFaceVirtualDisplay?     // made, not online yet
    private let axQueue = DispatchQueue(label: "local.aiface.mirror-display")
    private var moving = false

    var active: Bool { display != nil || pending != nil }
    var bounds: CGRect? { display.map { CGDisplayBounds($0.displayID) } }

    /// Main thread. `done(true)` once the display is online at 2x (about a second later);
    /// `done(false)` and no display when this macOS cannot make one.
    func create(_ done: @escaping (Bool) -> Void) {
        guard display == nil, pending == nil, ProcessInfo.processInfo.environment["AIFACE_MIRROR_NO_DISPLAY"] == nil,
              let d = AIFaceVirtualDisplay(name: "AI Face Mirroring", width: UInt(Self.size.width), height: UInt(Self.size.height),
                                           refreshRate: 60, hiDPI: true) else { done(false); return }
        pending = d
        var tries = 0
        func check() {
            guard pending === d else { return }   // released meanwhile
            tries += 1
            if Self.online(d.displayID) {
                pending = nil
                if Self.hiDPI(d.displayID) { display = d; done(true) } else { done(false) }
            } else if tries < 30 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { check() }
            } else {
                pending = nil
                done(false)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { check() }
    }

    static func online(_ id: CGDirectDisplayID) -> Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &count)
        return ids.prefix(Int(count)).contains(id)
    }

    /// The largest mode with 2x pixels per point (macOS first picks a 1x one), at least 1280
    /// points across so KakaoTalk's windows fit.
    static func hiDPI(_ id: CGDirectDisplayID) -> Bool {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode],
              let mode = modes.filter({ $0.pixelWidth == $0.width * 2 && $0.isUsableForDesktopGUI() }).max(by: { $0.width < $1.width }),
              mode.width >= 1280 else { return false }
        if let m = CGDisplayCopyDisplayMode(id), m.width == mode.width, m.pixelWidth == mode.pixelWidth { return true }
        return CGDisplaySetDisplayMode(id, mode, nil) == .success
    }

    /// Windows outside the display are moved onto it, one after another from its top-left corner.
    func place(_ windows: [MirrorWindow]) -> Bool {
        guard let b = bounds, !moving, let pid = KakaoApp.running?.processIdentifier else { return false }
        let outside = windows.filter { $0.kind != "menu" && !b.intersects($0.frame) }
        guard !outside.isEmpty else { return false }
        moving = true
        axQueue.async {
            Self.move(pid: pid, frames: outside.map(\.frame), to: b)
            DispatchQueue.main.async { self.moving = false }
        }
        return true
    }

    /// Back to the main display, then the display goes.
    func release() {
        pending = nil
        guard let d = display else { return }
        let b = CGDisplayBounds(d.displayID)
        let home = CGDisplayBounds(CGMainDisplayID())
        if let pid = KakaoApp.running?.processIdentifier {
            let done = DispatchSemaphore(value: 0)
            axQueue.async {
                Self.move(pid: pid, inside: b, to: home)
                done.signal()
            }
            _ = done.wait(timeout: .now() + 2)
        }
        display = nil
    }

    private static func windows(_ pid: pid_t) -> [(AXUIElement, CGRect)] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let list = value as? [AXUIElement] else { return [] }
        return list.compactMap { w in
            var p: AnyObject?, s: AnyObject?
            guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &p) == .success,
                  AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &s) == .success else { return nil }
            var point = CGPoint.zero, size = CGSize.zero
            AXValueGetValue(p as! AXValue, .cgPoint, &point)
            AXValueGetValue(s as! AXValue, .cgSize, &size)
            return (w, CGRect(origin: point, size: size))
        }
    }

    private static func setOrigin(_ w: AXUIElement, _ origin: CGPoint) {
        var p = origin
        if let v = AXValueCreate(.cgPoint, &p) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v) }
    }

    private static func move(pid: pid_t, frames: [CGRect], to b: CGRect) {
        var step: CGFloat = 0
        for (w, f) in windows(pid) where frames.contains(where: { MirrorCapture.same($0, f) }) {
            setOrigin(w, CGPoint(x: min(b.minX + 40 + step, b.maxX - min(f.width, b.width - 80) - 40), y: b.minY + 40 + step / 2))
            step += f.width > 500 ? f.width + 20 : 40
            if step > b.width - 200 { step = 30 }
        }
    }

    private static func move(pid: pid_t, inside b: CGRect, to home: CGRect) {
        var step: CGFloat = 0
        for (w, f) in windows(pid) where b.intersects(f) {
            setOrigin(w, CGPoint(x: home.minX + 60 + step, y: home.minY + 60 + step))
            step += 30
        }
    }
}
