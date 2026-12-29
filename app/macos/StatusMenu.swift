// The menu bar face. Click it (or rest the pointer on it) for the panel with everything
// (FacePanel.swift). Right-click does nothing of its own, as in AI Illuminati and Cats in Menubar.
import Cocoa
import UniformTypeIdentifiers

final class StatusController: NSObject, FacePanelActions {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let animator = FaceAnimator()
    let fire = Campfire()
    var view = FaceView()
    private var appColorKey: String?
    private var resting = true
    var name = L("Starting…")
    var board = false
    var moods: [String: [String: Any]] = [:]
    var moodList: [[String: Any]] = []
    var recent: [String] = []            // moods picked by hand, newest first (picker "Recent")
    // Keep awake (lid closed), from /view: available on this Mac, set up, on, turned on here, seconds left
    var awakeSupported = false
    var awakeReady = false
    var awakeOurs = false
    var awakeEnd = 0.0
    var awakeLeases: [[String: Any]] = []   // who asks for it: label, left (s), job
    var awakePaused = 0                     // s left of the user's pause of automatic requests
    var updateAvailable = false             // a new version waits for "Install new version" (or failed: retry)
    var updateNext = ""                     // its short hash
    var folders: [SharedFolder] = []        // shared folders (refreshed every 15 s)
    private var folderPolls = 0
    private let folderAdder = SettingsStore()
    private lazy var panel: FacePanel = {
        let panel = FacePanel(store: folderAdder)
        panel.actions = self
        panel.openSettings = { [weak self] in self?.openSettings?() }
        panel.willShow = { [weak self] in self?.syncPanel(Date.timeIntervalSinceReferenceDate) }
        panel.onVisibilityChange = { [weak self] open in self?.setPanelFaceRate(open) }
        panel.statusWindow = { [weak self] in self?.item.button?.window }
        if let button = item.button { panel.watch(button) }
        panel.highlight = { [weak self] on in   // after the button's own click tracking
            DispatchQueue.main.async { self?.item.button?.highlight(on) }
        }
        folderAdder.foldersChanged = { [weak self] notice in   // the list, and errors the panel does not show
            self?.loadFolders()
            if !notice.isEmpty && !panel.visible { self?.showNotice(notice) }
        }
        return panel
    }()
    private var heatSent = false
    private var confirming = false           // a calendar confirmation window is open
    private var answered: Set<String> = []
    private var mailNoticed: Set<String> = []   // sends already shown as a notification
    private var mailNoticeStart = 0
    var openSettings: (() -> Void)?
    private var icons: [String: NSImage] = [:]

    private var updateProgress: UpdateProgress?
    private var polling = false
    private var drawTimer: Timer?
    private var panelFaceTimer: Timer?
    private var pollTimer: Timer?
    // The photo shown by a photo saver (or picked by hand): board photo id + file version.
    private var photoKey = ""
    private var photoLoading = ""
    // A little jump (or a shiver for upset moods) when the face changes.
    private var lastChange = ""
    private var bounceStart = 0.0
    private var bounceShake = false
    static let SHAKE_MOODS: Set<String> = ["angry", "furious", "annoyed", "disgusted", "jealous", "shocked",
                                          "terrified", "afraid", "cold", "cringe", "nervous", "sick", "dizzy"]

    override init() {
        super.init()
        item.button?.toolTip = "AI Face"
        // No menu: a click opens the panel (left-click only, the button's default).
        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.setAccessibilityLabel("AI Face")
        // .common: keep animating during event tracking (a drag, a resize).
        let draw = Timer(timeInterval: 1.0 / 12, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        draw.tolerance = 0.02
        RunLoop.main.add(draw, forMode: .common)
        drawTimer = draw
        tick()
    }

    func start() {
        poll()
        let t = Timer(timeInterval: 1.0, target: self, selector: #selector(poll), userInfo: nil, repeats: true)
        t.tolerance = 0.2
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
    }

    // MARK: - Data from the server

    @objc func poll() {
        if polling || !API.shared.ready { return }
        polling = true
        if moods.isEmpty {
            API.shared.getJSON("emotions") { [weak self] json in
                guard let self = self, let list = json as? [[String: Any]] else { return }
                var map: [String: [String: Any]] = [:]
                for mood in list {
                    if let id = mood["id"] as? String { map[id] = mood }
                }
                self.moods = map
                Face3D.moods = map
                self.moodList = list
                self.icons = [:]
                self.loadRecent()
                self.applyEmotion(self.pendingEmotion)
            }
        }
        if panel.visible {
            API.shared.getJSON("update") { [weak self] json in
                guard let self = self, let data = json as? [String: Any] else { return }
                self.updateProgress = (data["progress"] as? [String: Any]).flatMap(UpdateProgress.init)
            }
        }
        if folderPolls % 15 == 0 { loadFolders() }
        folderPolls += 1
        let activity = Youngil2D.sampleActivity()
        let headers = ["X-Youngil-Idle": activity?.header ?? "off"]
        API.shared.getJSON("view", headers: headers) { [weak self] json in
            guard let self = self else { return }
            self.polling = false
            if let v = json as? [String: Any] { self.apply(v, activity: activity) }
        }
    }

    private var pendingEmotion = ""

    private func loadFolders() {
        API.shared.getJSON("folders/status") { [weak self] json in
            guard let self = self, let s = json as? [String: Any] else { return }
            self.folders = ((s["folders"] as? [[String: Any]]) ?? []).compactMap(SharedFolder.init)
            self.folderAdder.folderOn = (s["on"] as? Bool) ?? true   // the panel hides folders while off
            FolderBookmarks.relocateMoved(self.folders) { [weak self] in self?.loadFolders() }
        }
    }

    /// An AI wants to add / change / delete an event: the user allows or declines it here.
    private func confirmCalendar(_ ask: [String: Any]) {
        guard let id = ask["id"] as? String else { return }
        confirming = true
        answered.insert(id)
        let alert = NSAlert()
        alert.messageText = L("Calendar change")
        alert.informativeText = (ask["text"] as? String) ?? ""
        alert.addButton(withTitle: L("Allow"))
        alert.addButton(withTitle: L("Decline"))
        NSApp.activate(ignoringOtherApps: true)
        let allow = alert.runModal() == .alertFirstButtonReturn
        confirming = false
        API.shared.call("calendar_decide", ["id": id, "allow": allow]) { _, _ in }
    }

    /// "Ask me in AI Face" before an AI sends an email: the whole message, then Send or Don't send.
    private func confirmMail(_ ask: [String: Any]) {
        guard let id = ask["id"] as? String else { return }
        confirming = true
        answered.insert(id)
        let alert = NSAlert()
        alert.messageText = L("Send this email?")
        alert.informativeText = (ask["text"] as? String) ?? ""
        alert.addButton(withTitle: L("Send"))
        alert.addButton(withTitle: L("Don't send"))
        NSApp.activate(ignoringOtherApps: true)
        let allow = alert.runModal() == .alertFirstButtonReturn
        confirming = false
        API.shared.call("mail_decide", ["id": id, "allow": allow]) { _, _ in }
    }

    /// Keep awake must not cook a closed MacBook in a bag: off when it runs hot or in Low Power Mode.
    private func watchHeat() {
        guard awakeOurs else { heatSent = false; return }
        let state = ProcessInfo.processInfo.thermalState
        let reason = state == .serious || state == .critical ? "heat"
            : (ProcessInfo.processInfo.isLowPowerModeEnabled ? "low_power" : "")
        guard !reason.isEmpty, !heatSent else { return }
        heatSent = true
        API.shared.call("awake", ["minutes": 0, "reason": reason]) { [weak self] _, _ in
            self?.heatSent = false
            self?.poll()
        }
    }

    private func loadRecent() {
        API.shared.getJSON("recent") { [weak self] json in
            guard let self = self, let list = json as? [String] else { return }
            self.recent = list
        }
    }

    /// A still of the mood for the face picker: its most telling frame, like the preview sheet.
    private func icon(_ mood: [String: Any], side: CGFloat = 40) -> NSImage? {
        guard let id = mood["id"] as? String else { return nil }
        let key = id + (Youngil2D.enabled ? "|youngil" : "") + (view.mono ? "|mono" : "") + "|\(side)"
        if let cached = icons[key] { return cached }
        if Youngil2D.enabled, let image = Youngil2D.preview(side:side,id:id,mood:mood) {
            icons[key] = image
            return image
        }
        let frames = framesOf(mood)
        guard !frames.isEmpty else { return nil }
        func score(_ f: Frame) -> Int {
            return (f.v[F.fx] != 0 ? 2 : 0) + (f.v[F.eyes] != 0 ? 1 : 0) + (f.v[F.left] > 30 ? 1 : 0)
        }
        var best = frames[0]
        for f in frames where score(f) > score(best) { best = f }
        var still = FaceView()
        still.mono = view.mono
        let image = renderFace(side: side, inset: 1, view: still, pose: poseOf(best), fire: fire, now: 0)
        icons[key] = image
        return image
    }

    private func applyEmotion(_ id: String) {
        pendingEmotion = id
        guard !id.isEmpty, let mood = moods[id] else { return }
        animator.show(id, frames: framesOf(mood))
    }

    func apply(_ v: [String: Any], activity: YoungilActivity? = nil) {
        fire.setWeather((v["weather"] as? [String: Any]) ?? [:])
        let kind = (v["kind"] as? String) ?? "face"
        if kind == "fire" && view.kind != "fire" { fire.warmUp() }   // flames already up
        view.kind = kind
        resting = v["resting"] as? Bool == true
        view.owner = (v["owner"] as? String) ?? "user"
        appColorKey = v["app_color_key"] as? String
        if let e = v["emotion"] as? String, !e.isEmpty { applyEmotion(e) }
        let now = Date.timeIntervalSinceReferenceDate
        if let t = v["timer"] as? [String: Any] {
            view.timerEnd = now + ((t["left"] as? NSNumber)?.doubleValue ?? 0)
            view.timerTotal = max(1, (t["total"] as? NSNumber)?.doubleValue ?? 1)
            view.timerColor = TIMER_COLORS.firstIndex(of: (t["color"] as? String) ?? "blue") ?? 2
        } else {
            view.timerEnd = 0
        }
        view.mono = (v["mono"] as? Bool) ?? false
        if let asks = v["calendar_pending"] as? [[String: Any]], !confirming,
           let ask = asks.first(where: { !answered.contains(($0["id"] as? String) ?? "") }) {
            confirmCalendar(ask)
        }
        if let asks = v["mail_pending"] as? [[String: Any]], !confirming,
           let ask = asks.first(where: { !answered.contains(($0["id"] as? String) ?? "") }) {
            confirmMail(ask)
        }
        for sent in (v["mail_sent"] as? [[String: Any]]) ?? [] {
            guard let id = sent["id"] as? String, !mailNoticed.contains(id) else { continue }
            mailNoticed.insert(id)
            if mailNoticeStart == 0 { continue }   // sent before this app started: already told
            let app = (sent["app"] as? String) ?? "AI"
            let to = ((sent["to"] as? [String]) ?? []).joined(separator: ", ")
            MailNotifier.shared.post(title: String(format: L("%@ sent an email"), app),
                                     body: to + " · " + ((sent["subject"] as? String) ?? ""))
        }
        for done in (v["mail_organized"] as? [[String: Any]]) ?? [] {
            guard let id = done["id"] as? String, !mailNoticed.contains(id) else { continue }
            mailNoticed.insert(id)
            if mailNoticeStart == 0 { continue }   // before this app started: already told
            MailNotifier.shared.post(title: (done["title"] as? String) ?? "AI Face", body: (done["body"] as? String) ?? "")
        }
        mailNoticeStart = 1
        if let a = v["awake"] as? [String: Any] {
            awakeSupported = (a["supported"] as? Bool) ?? false
            awakeReady = (a["ready"] as? Bool) ?? false
            view.awake = (a["on"] as? Bool) ?? false
            awakeOurs = (a["ours"] as? Bool) ?? false
            awakeEnd = awakeOurs ? now + ((a["left"] as? NSNumber)?.doubleValue ?? 0) : 0
            awakeLeases = (a["leases"] as? [[String: Any]]) ?? []
            awakePaused = (a["paused"] as? NSNumber)?.intValue ?? 0
            watchHeat()
        }
        view.clockOnPhoto = (v["clock"] as? Bool) ?? false
        updateAvailable = (v["update_available"] as? Bool) ?? false
        updateNext = (v["update_next"] as? String) ?? ""
        if kind == "photo" {
            let id = (v["photo"] as? NSNumber)?.intValue ?? -1
            let version = (v["photo_v"] as? NSNumber)?.intValue ?? 0
            loadPhoto(id, key: "\(id)-\(version)")
        }
        let emotion = (v["emotion"] as? String) ?? ""
        let change = "\(kind)|\(emotion)|\(view.owner)"
        if !lastChange.isEmpty && change != lastChange && !(Youngil2D.enabled && resting) {
            bounceStart = now
            bounceShake = StatusController.SHAKE_MOODS.contains(emotion)
            if view.owner == "user" { loadRecent() }
        }
        lastChange = change
        name = (v["name"] as? String) ?? ""
        if Youngil2D.menuIcon && kind == "face" && resting { name = L("Youngil") }
        board = (v["board"] as? Bool) ?? false
        Face3D.view = view
        Face3D.appColorKey = appColorKey
        Face3D.emotion = pendingEmotion
        Face3D.keepUp(board: board, now: now)
        Youngil2D.update(v, now:now, activity:activity)
        item.button?.toolTip = "AI Face · \(name) · \(ownerName(view.owner))"
    }

    private func loadPhoto(_ id: Int, key: String) {
        guard id >= 0, key != photoKey, key != photoLoading else { return }
        photoLoading = key
        API.shared.get("photo/\(id)?v=\(key)", timeout: 10) { [weak self] data in
            guard let self = self else { return }
            self.photoLoading = ""
            guard let data = data, let text = String(data: data, encoding: .utf8),
                  let bytes = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let image = imageFromBoardPhoto(bytes) else { return }
            self.photoKey = key
            self.view.photo = image
        }
    }

    /// Offset for the change animation: a hop up, or a short shiver.
    private func bounce(_ now: Double) -> NSPoint {
        let t = now - bounceStart
        guard t >= 0 && t < 0.7 else { return .zero }
        let decay = 1 - t / 0.7
        if bounceShake { return NSPoint(x: 1.6 * sin(t * 55) * decay, y: 0) }
        return NSPoint(x: 0, y: -3 * abs(sin(t * Double.pi * 2.6)) * decay)
    }

    func ownerName(_ owner: String) -> String {
        if Youngil2D.enabled && resting && view.kind == "face" { return L("Free play") }
        switch owner {
        case "claude": return L("Chosen by Claude")
        case "gpt": return L("Chosen by GPT")
        case "other": return L("Chosen by another app")
        default: return L("Chosen by you")
        }
    }

    // MARK: - Drawing

    private var menuBarView: FaceView {
        AppRingColors.shared.applying(to: view, for: appColorKey)
    }

    @objc func tick() {
        let now = Date.timeIntervalSinceReferenceDate
        animator.step(now)
        if view.kind == "fire" { fire.step() }
        let side = NSStatusBar.system.thickness
        let face: NSImage
        if Youngil2D.menuIcon && view.kind == "face" {
            let pose = resting ? YoungilMenuIcon.restingPose(now: now) : animator.pose
            face = YoungilMenuIcon.image(side: side, view: menuBarView, pose: pose, now: now, offset: bounce(now))
        } else {
            face = renderFace(side: side, inset: 2, view: menuBarView, pose: animator.pose, fire: fire,
                              now: now, offset: bounce(now))
        }
        item.button?.image = Transcriber.shared.capturing ? withRecordingDot(face) : face
        if let face = item.button?.window?.frame, API.shared.ready {
            panel.tick(face: face, now: now)
        }
        if panel.visible { syncPanel(now) }
    }

    /// Run the popover's 56x56 Youngil preview at 30 fps only while the panel is open and Youngil is active.
    private func setPanelFaceRate(_ open: Bool) {
        Youngil2D.panelVisible = open && Youngil2D.enabled
        if open && Youngil2D.enabled {
            guard panelFaceTimer == nil else { return }
            let timer = Timer(timeInterval: 1.0 / 30, target: self, selector: #selector(tickPanelFace), userInfo: nil, repeats: true)
            timer.tolerance = 0.005
            RunLoop.main.add(timer, forMode: .common)
            panelFaceTimer = timer
            tickPanelFace()
        } else {
            panelFaceTimer?.invalidate()
            panelFaceTimer = nil
        }
    }

    @objc private func tickPanelFace() {
        guard panel.visible, Youngil2D.enabled, view.kind == "face" else { setPanelFaceRate(false); return }
        guard !VideoStreamController.shared.state.active else { return }
        if let character = Youngil2D.preview(side: 56) {
            panel.model.face.image = character
        }
    }

    /// The panel's model: set only what changed, so SwiftUI redraws little (the face is drawn directly).
    private func syncPanel(_ now: Double) {
        let m = panel.model
        let video = VideoStreamController.shared
        let youngilLive = Youngil2D.enabled && view.kind == "face"
        if youngilLive && panel.visible && panelFaceTimer == nil { setPanelFaceRate(true) }
        else if !Youngil2D.enabled && panelFaceTimer != nil { setPanelFaceRate(false) }
        if !video.state.active {
            if youngilLive && panelFaceTimer != nil {
                if m.face.image == nil, let character = Youngil2D.preview(side: 56) {
                    m.face.image = character
                }
            } else {
                let character = youngilLive ? Youngil2D.preview(side: 56) : nil
                m.face.image = character ?? renderFace(side: 56, inset: 1, view: menuBarView, pose: animator.pose, fire: fire, now: now,
                                          offset: bounce(now))
            }
        }
        m.set(\.title, name.isEmpty ? "AI Face" : name)
        m.set(\.detail, Youngil2D.error ?? (view.kind == "face" ? ownerName(view.owner) : (board ? L("Showing on the board") : L("Showing in the menu bar"))))
        let transcriber = Transcriber.shared
        let rec = transcriber.capturing && transcriber.since > 0 ? Date().timeIntervalSince1970 - transcriber.since : -1
        m.set(\.recText, rec >= 0 ? clockText(Int(rec)) : "")
        let running = [shortTimerText(now), shortAwakeText(now)].compactMap { $0 }.joined(separator: "  ")
        m.set(\.extra, !running.isEmpty || rec >= 0 ? running : (board ? L("● Board connected") : L("○ No board")))
        m.set(\.kind, view.kind)
        m.set(\.youngilAvailable, Youngil2D.enabled)
        m.set(\.youngilCloseUp, Youngil2D.closeUp)
        m.set(\.timerOn, view.timerEnd > 0)
        m.set(\.timerSeconds, view.timerEnd > 0 ? Int(view.timerTotal.rounded()) : 0)
        m.set(\.timerTip, timerText(now) ?? "")
        m.set(\.awakeSupported, awakeSupported)
        m.set(\.awakeReady, awakeReady)
        m.set(\.awakeOn, view.awake)
        m.set(\.awakeLines, awakeLeases.map { lease in   // who keeps it awake, and for how long
            let label = (lease["label"] as? String) ?? ""
            let left = (lease["left"] as? NSNumber)?.intValue ?? 0
            return (lease["job"] as? Bool) ?? false ? String(format: L("%@ · while it runs"), label)
                : String(format: L("%@ · %ld min"), label, (left + 59) / 60)
        })
        m.set(\.awakePausedMinutes, awakePaused > 0 ? (awakePaused + 59) / 60 : 0)
        m.set(\.transcribeSupported, transcriber.supported)
        m.set(\.transcribeOn, transcriber.on)
        m.set(\.transcribeStopping, transcriber.stopping)
        m.set(\.transcribeHasTranscript, !transcriber.folder.isEmpty)
        m.set(\.transcribeLine, transcriber.statusLine())
        m.set(\.transcribeFailed, transcriber.state == "error")
        m.set(\.transcribeWarning, transcriber.on ? transcriber.warning : "")
        syncVideo(m, video)
        m.set(\.updateProgress, updateProgress)
        m.set(\.updateOffer, installTitle != nil)
        m.set(\.updateNext, updateNext)
    }

    /// Read the current playback when the panel reopens, as well as on its visible ticks.
    private func syncVideo(_ m: PanelModel, _ video: VideoStreamController) {
        let state = video.state
        m.videoPreview.update(video.previewImage)
        m.set(\.videoName, video.displayName)
        m.set(\.videoActive, state.active)
        m.set(\.videoFace3D, video.isFace3D)
        m.set(\.videoMuted, video.muted)
        m.set(\.videoFill, video.scaleMode == .fill)
        var line = "", error = "", canPlay = false, canPause = false
        switch state {
        case .idle:
            break
        case .starting:
            line = video.startPaused ? L("Starting… (paused)") : L("Starting…")
            canPlay = video.startPaused
            canPause = !video.startPaused
        case .playing:
            line = video.previewImage == nil ? L("Starting…") : video.isFace3D ? L("Showing") : L("Playing")
            canPause = true
        case .paused:
            line = L("Paused")
            canPlay = true
        case .finished(let url, let end):
            if video.isFace3D && !Face3D.wanted { break }
            canPlay = url != nil && url != VideoStreamController.face3dURL   // controlled in Appearance
            switch end {
            case .stopped, .ended:
                break
            case .boardLeft:
                error = video.isFace3D ? L("The board stopped showing the 3D face.")
                    : L("Video playback on the board was interrupted.")
            case .busy(let app):
                error = (video.message ?? String(format: L("%@ is streaming to the board."), app))
                    + " " + L("Stop that stream before retrying.")
            case .takenOver(let app):
                error = video.message ?? String(format: L("%@ is streaming to the board."), app)
            case .failed(let text):
                error = text
            }
        }
        m.set(\.videoLine, line)
        m.set(\.videoError, error)
        m.set(\.videoCanPlay, canPlay)
        m.set(\.videoCanPause, canPause)
    }

    /// A click: the panel.
    @objc func clicked() {
        panel.toggle()
    }

    func timerText(_ now: Double) -> String? {
        guard view.timerEnd > 0 else { return nil }
        let left = Int((view.timerEnd - now).rounded(.up))
        if left <= 0 { return L("⏰ Time's up!") }
        let h = left / 3600, m = left % 3600 / 60, s = left % 60
        return h > 0 ? String(format: L("⏱ %ld:%02ld:%02ld left"), h, m, s) : String(format: L("⏱ %ld:%02ld left"), m, s)
    }

    /// The panel header's short forms: "⏱18:20", "☀1:16" (hours:minutes).
    func shortTimerText(_ now: Double) -> String? {
        guard view.timerEnd > 0 else { return nil }
        let left = Int((view.timerEnd - now).rounded(.up))
        return left <= 0 ? "⏰" : "⏱" + clockText(left)
    }

    func shortAwakeText(_ now: Double) -> String? {
        guard view.awake else { return nil }
        guard awakeEnd > now else { return "☀" }
        let left = Int((awakeEnd - now).rounded(.up))
        return String(format: "☀%ld:%02ld", left / 3600, left % 3600 / 60)
    }

    /// 3:12, 18:20, 1:02:03
    func clockText(_ seconds: Int) -> String {
        let h = seconds / 3600, m = seconds % 3600 / 60, s = seconds % 60
        return h > 0 ? String(format: "%ld:%02ld:%02ld", h, m, s) : String(format: "%02ld:%02ld", m, s)
    }

    /// Recent picks first, then every group, in the server's order.
    private func pickerSections() -> [(String, [[String: Any]])] {
        var sections: [(String, [[String: Any]])] = []
        let picks = recent.compactMap { moods[$0] }
        if !picks.isEmpty { sections.append((L("Recent"), picks)) }
        var order: [String] = []
        var byGroup: [String: [[String: Any]]] = [:]
        for mood in moodList {
            guard mood["id"] is String else { continue }
            let g = (mood["group"] as? String) ?? L("Other")
            if byGroup[g] == nil { order.append(g); byGroup[g] = [] }
            byGroup[g]?.append(mood)
        }
        for g in order { sections.append((g, byGroup[g] ?? [])) }
        return sections
    }

    func panelFaces() -> NSViewController? {
        guard !moodList.isEmpty else { return nil }
        return FacePicker(
            sections: pickerSections(), current: view.kind == "face" ? animator.emotion : "",
            icon: { [weak self] mood in self?.icon(mood) },
            choose: { [weak self] id in
                self?.panel.backToMain()
                API.shared.call("emotion", ["id": id]) { [weak self] ok, reply in self?.report(ok, reply) }
            },
            columns: 5, maxHeight: 340)
    }

    // MARK: - Panel buttons

    func panelMode(_ mode: String) {
        Youngil2D.stream.stop()
        Face3D.wanted = false   // another screen picked: the 3D face stays off
        VideoStreamController.shared.stopForModeChange { [weak self] done in
            API.shared.call("mode", ["mode": mode]) { ok, reply in
                done()
                self?.report(ok, reply)
            }
        }
        if panel.visible { syncPanel(Date.timeIntervalSinceReferenceDate) }
    }

    func panelTimer(_ seconds: Int) {
        API.shared.call("timer", ["seconds": seconds]) { [weak self] ok, reply in self?.report(ok, reply) }
    }

    func panelAwake(_ minutes: Int) {
        API.shared.call("awake", ["minutes": minutes]) { [weak self] ok, reply in self?.report(ok, reply) }
    }

    func panelResumeAwake() { resumeAwake() }

    func panelTranscribe() {
        if !Transcriber.shared.on { panel.hide() }   // starting asks first, in a window of its own
        Transcriber.shared.toggle()
    }

    func panelOpenTranscript() {
        panel.hide()
        Transcriber.shared.openTranscript()
    }

    func panelOpenTranscriptFolder() {
        panel.hide()
        Transcriber.shared.openTranscriptFolder()
    }

    /// Pick one MP4 or MOV file, leaving the current playback alone until a new source is confirmed.
    private func chooseLocalVideo() -> URL? {
        let open = NSOpenPanel()
        open.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie]
        open.allowsMultipleSelection = false
        open.canChooseDirectories = false
        open.canChooseFiles = true
        open.prompt = L("Play")
        open.message = L("Choose an MP4 or MOV video to play on the board.")
        return open.runModal() == .OK ? open.url : nil
    }

    func panelVideoPlayPause() {
        let video = VideoStreamController.shared
        switch video.state {
        case .playing: video.pause()
        case .paused: video.resume()
        case .starting: if video.startPaused { video.resume() } else { video.pause() }
        case .finished(let url?, _): video.play(url)   // the same video again, from the start
        default: break
        }
        syncPanel(Date.timeIntervalSinceReferenceDate)
    }

    func panelChooseVideo() {
        guard NSApp.modalWindow == nil else { return }   // one chooser at a time
        let alert = NSAlert()
        let prompt = L("Paste a YouTube link or choose a local video file.")
        alert.messageText = L("Choose a video")
        alert.informativeText = prompt
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 82))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 30, width: 320, height: 52))
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        let input = YouTubeLinkEditor(frame: NSRect(origin: .zero, size: scroll.contentSize))
        input.font = .systemFont(ofSize: NSFont.systemFontSize)
        input.textContainerInset = NSSize(width: 4, height: 4)
        input.isRichText = false
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.isAutomaticTextReplacementEnabled = false
        input.isVerticallyResizable = true
        input.isHorizontallyResizable = false
        input.textContainer?.widthTracksTextView = true
        input.autoresizingMask = .width
        input.setAccessibilityLabel(L("YouTube link"))
        scroll.documentView = input
        accessory.addSubview(scroll)
        let paste = NSButton(title: L("Paste Link"), target: input, action: #selector(YouTubeLinkEditor.pasteButton(_:)))
        paste.sizeToFit()
        paste.frame.origin = NSPoint(x: accessory.bounds.maxX - paste.frame.width, y: 0)
        accessory.addSubview(paste)
        alert.accessoryView = accessory
        let play = alert.addButton(withTitle: L("Play"))
        input.submit = { [weak play] in play?.performClick(nil) }
        alert.addButton(withTitle: L("Cancel")).keyEquivalent = "\u{1b}"   // Esc, whatever the title's language
        alert.addButton(withTitle: L("Local File…"))
        alert.window.initialFirstResponder = input
        NSApp.activate(ignoringOtherApps: true)
        while true {
            let url: URL
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                guard let link = YouTubeLink.canonicalURL(input.string) else {
                    alert.informativeText = L("Enter a link to a single YouTube video.")
                    continue
                }
                url = link
            case .alertThirdButtonReturn:
                guard let file = chooseLocalVideo() else {
                    alert.informativeText = prompt   // back to the link, without an earlier link's error
                    continue
                }
                url = file
            default:
                return
            }
            VideoStreamController.shared.play(url)
            panel.show(.pinned)
            return
        }
    }

    func panelVideoStop() {
        if VideoStreamController.shared.isFace3D { Face3D.turnOff() }
        VideoStreamController.shared.stop()
        syncPanel(Date.timeIntervalSinceReferenceDate)
    }

    func panelVideoMuted(_ muted: Bool) {
        VideoStreamController.shared.setMuted(muted)
        syncPanel(Date.timeIntervalSinceReferenceDate)
    }

    func panelVideoFill(_ fill: Bool) {
        VideoStreamController.shared.setScaleMode(fill ? .fill : .fit)
        syncPanel(Date.timeIntervalSinceReferenceDate)
    }

    /// Toggle Youngil between full-body and upper-body close-up on the board and panel.
    func panelToggleYoungilCloseUp() {
        guard Youngil2D.enabled else { return }
        Youngil2D.setCloseUp(!Youngil2D.closeUp)
        tickPanelFace()
        syncPanel(Date.timeIntervalSinceReferenceDate)
    }

    func panelInstall() {
        panel.hide()
        installUpdate()
    }

    func panelQuit() { quit() }

    private func report(_ ok: Bool, _ reply: [String: Any]) {
        if !ok {
            let alert = NSAlert()
            alert.messageText = "AI Face"
            alert.informativeText = (reply["message"] as? String) ?? L("That didn't work.")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
        poll()
    }

    func resumeAwake() {
        API.shared.call("awake_resume") { [weak self] ok, reply in self?.report(ok, reply) }
    }

    /// "Install new version (a1b2c3d)": offered while no install runs, and again after one failed (a retry).
    private var installTitle: String? {
        guard updateAvailable, updateProgress?.failed ?? true else { return nil }
        return L("Install new version") + (updateNext.isEmpty ? "" : " (\(updateNext))")
    }

    func installUpdate() {
        updateAvailable = false
        API.shared.call("update_install")
    }

    private func showNotice(_ text: String) {
        let alert = NSAlert()
        alert.messageText = L("Shared folders")
        alert.informativeText = text
        alert.addButton(withTitle: L("OK"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    func quit() {
        NSApp.terminate(nil)
    }
}
