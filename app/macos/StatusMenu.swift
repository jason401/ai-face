// The menu bar face. Click it (or rest the pointer on it) for the panel with everything
// (FacePanel.swift); right-click opens the classic short menu: a bigger face on top, quick
// actions, Settings…, Quit.
import Cocoa
import UniformTypeIdentifiers

/// Top of the menu: a bigger animated face (click it to pick a face), the mood name, who
/// chose it, and two small buttons on the right: campfire and clock.
final class MenuHeader: NSView {
    let face = NSImageView(frame: NSRect(x: 14, y: 10, width: 64, height: 64))
    let faceButton = NSButton(frame: NSRect(x: 14, y: 10, width: 64, height: 64))
    let fireButton = MenuHeader.symbolButton("flame", L("Light the campfire"), y: 44)
    let clockButton = MenuHeader.symbolButton("clock", L("Show the clock"), y: 12)
    let title = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    let extra = NSTextField(labelWithString: "")

    static func symbolButton(_ symbol: String, _ tip: String, y: CGFloat) -> NSButton {
        let b = NSButton(frame: NSRect(x: 214, y: y, width: 28, height: 28))
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        b.bezelStyle = .recessed
        b.showsBorderOnlyWhileMouseInside = true
        b.toolTip = tip
        return b
    }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 252, height: 84))
        face.imageScaling = .scaleProportionallyUpOrDown
        addSubview(face)
        faceButton.isTransparent = true   // the face itself is the button
        faceButton.toolTip = L("Choose a face")
        for b in [faceButton, fireButton, clockButton] { addSubview(b) }
        title.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        detail.font = NSFont.systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        extra.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        extra.textColor = .secondaryLabelColor
        title.frame = NSRect(x: 88, y: 50, width: 120, height: 20)
        detail.frame = NSRect(x: 88, y: 31, width: 120, height: 16)
        extra.frame = NSRect(x: 88, y: 13, width: 120, height: 16)
        for label in [title, detail, extra] {
            label.lineBreakMode = .byTruncatingTail
            addSubview(label)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("not used")
    }
}

final class StatusController: NSObject, NSMenuDelegate, FacePanelActions {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let animator = FaceAnimator()
    let fire = Campfire()
    var view = FaceView()
    var name = L("Starting…")
    var board = false
    var moods: [String: [String: Any]] = [:]
    var moodList: [[String: Any]] = []
    var recent: [String] = []            // moods picked by hand, newest first (menu "Recent")
    // Keep awake (lid closed), from /view: available on this Mac, set up, on, turned on here, seconds left
    var awakeSupported = false
    var awakeReady = false
    var awakeOurs = false
    var awakeEnd = 0.0
    var awakeLeases: [[String: Any]] = []   // who asks for it: label, left (s), job
    var awakePaused = 0                     // s left of the user's pause of automatic requests
    var updateAvailable = false             // a new version waits for "Install new version" (or failed: retry)
    var updateNext = ""                     // its short hash
    var folders: [SharedFolder] = []        // shared folders, for the menu (refreshed every 15 s)
    private var folderPolls = 0
    private let folderAdder = SettingsStore()
    private lazy var panel: FacePanel = {
        let panel = FacePanel(store: folderAdder)
        panel.actions = self
        panel.openSettings = { [weak self] in self?.openSettings?() }
        panel.willShow = { [weak self] in self?.syncPanel(Date.timeIntervalSinceReferenceDate) }
        panel.statusWindow = { [weak self] in self?.item.button?.window }
        if let button = item.button { panel.watch(button) }
        panel.highlight = { [weak self] on in   // after the button's own click tracking
            DispatchQueue.main.async { self?.item.button?.highlight(on) }
        }
        folderAdder.foldersChanged = { [weak self] notice in   // the menu's list, and errors the panel does not show
            self?.loadFolders()
            if !notice.isEmpty && !panel.visible { self?.showNotice(notice) }
        }
        return panel
    }()
    private var heatSent = false
    private var confirming = false           // a calendar confirmation window is open
    private var answered: Set<String> = []
    var openSettings: (() -> Void)?
    private var icons: [String: NSImage] = [:]

    private let menu = NSMenu()
    private let header = MenuHeader()
    private let headerItem = NSMenuItem()
    private var menuOpen = false
    private var updateProgress: UpdateProgress?
    private let updateProgressItem = NSMenuItem()
    private var polling = false
    private var drawTimer: Timer?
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
        menu.delegate = self
        menu.autoenablesItems = false
        // No item.menu: a click opens the panel; the menu is lent to the item only for a right-click.
        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.setAccessibilityLabel("AI Face")
        headerItem.view = header
        header.faceButton.target = self
        header.faceButton.action = #selector(showPicker)
        header.fireButton.target = self
        header.fireButton.action = #selector(campfire)
        header.clockButton.target = self
        header.clockButton.action = #selector(clock)
        rebuildMenu()
        // .common: keep animating while the menu is open (event tracking run loop mode).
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
                self.moodList = list
                self.icons = [:]
                self.loadRecent()
                self.rebuildMenu()
                self.applyEmotion(self.pendingEmotion)
            }
        }
        if menuOpen || panel.visible {
            API.shared.getJSON("update") { [weak self] json in
                guard let self = self, let data = json as? [String: Any] else { return }
                self.updateProgress = (data["progress"] as? [String: Any]).flatMap(UpdateProgress.init)
                self.updateProgressItem.isHidden = self.updateProgress == nil
            }
        }
        if folderPolls % 15 == 0 { loadFolders() }
        folderPolls += 1
        API.shared.getJSON("view") { [weak self] json in
            guard let self = self else { return }
            self.polling = false
            if let v = json as? [String: Any] { self.apply(v) }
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

    func awakeText(_ now: Double) -> String? {
        guard view.awake else { return nil }
        guard awakeEnd > now else { return L("☀ Awake") }
        let left = Int((awakeEnd - now).rounded(.up))
        return String(format: L("☀ Awake · %ld:%02ld left"), left / 3600, left % 3600 / 60)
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
        let key = id + (view.mono ? "|mono" : "") + "|\(side)"
        if let cached = icons[key] { return cached }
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

    func apply(_ v: [String: Any]) {
        fire.setWeather((v["weather"] as? [String: Any]) ?? [:])
        let kind = (v["kind"] as? String) ?? "face"
        if kind == "fire" && view.kind != "fire" { fire.warmUp() }   // flames already up
        view.kind = kind
        view.owner = (v["owner"] as? String) ?? "user"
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
        if !lastChange.isEmpty && change != lastChange {
            bounceStart = now
            bounceShake = StatusController.SHAKE_MOODS.contains(emotion)
            if view.owner == "user" { loadRecent() }
        }
        lastChange = change
        name = (v["name"] as? String) ?? ""
        board = (v["board"] as? Bool) ?? false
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
        switch owner {
        case "claude": return L("Chosen by Claude")
        case "gpt": return L("Chosen by GPT")
        case "illuminati": return L("Chosen by AI Illuminati")
        default: return L("Chosen by you")
        }
    }

    // MARK: - Drawing

    @objc func tick() {
        let now = Date.timeIntervalSinceReferenceDate
        animator.step(now)
        if view.kind == "fire" { fire.step() }
        let side = NSStatusBar.system.thickness
        let face = renderFace(side: side, inset: 2, view: view, pose: animator.pose, fire: fire, now: now,
                              offset: bounce(now))
        item.button?.image = Transcriber.shared.capturing ? Self.recDot(face) : face
        if menuOpen {
            updateHeader(now)
            if let summary = updateSummary { updateProgressItem.title = summary }
        }
        if let face = item.button?.window?.frame, API.shared.ready {
            panel.tick(face: face, menuOpen: menuOpen, now: now)
        }
        if panel.visible { syncPanel(now) }
    }

    /// The panel's model: set only what changed, so SwiftUI redraws little (the face is drawn directly).
    private func syncPanel(_ now: Double) {
        let m = panel.model
        let video = VideoStreamController.shared
        if !video.state.active {
            m.face.image = renderFace(side: 56, inset: 1, view: view, pose: animator.pose, fire: fire, now: now,
                                      offset: bounce(now))
        }
        m.set(\.title, name.isEmpty ? "AI Face" : name)
        m.set(\.detail, view.kind == "face" ? ownerName(view.owner) : (board ? L("Showing on the board") : L("Showing in the menu bar")))
        let transcriber = Transcriber.shared
        let rec = transcriber.capturing && transcriber.since > 0 ? Date().timeIntervalSince1970 - transcriber.since : -1
        m.set(\.recText, rec >= 0 ? clockText(Int(rec)) : "")
        let running = [shortTimerText(now), shortAwakeText(now)].compactMap { $0 }.joined(separator: "  ")
        m.set(\.extra, !running.isEmpty || rec >= 0 ? running : (board ? L("● Board connected") : L("○ No board")))
        m.set(\.kind, view.kind)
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
        m.set(\.updateInstall, installTitle ?? "")
        m.set(\.updateSummary, updateSummary ?? "")
    }

    /// Read the current playback when the panel reopens, as well as on its visible ticks.
    private func syncVideo(_ m: PanelModel, _ video: VideoStreamController) {
        let state = video.state
        m.videoPreview.update(video.previewImage)
        m.set(\.videoName, video.displayName)
        m.set(\.videoActive, state.active)
        m.set(\.videoYouTube, video.isYouTube)
        m.set(\.videoMonitor, video.isMonitor)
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
            line = video.previewImage == nil ? L("Starting…") : video.isMonitor ? L("Showing") : L("Playing")
            canPause = true
        case .paused:
            line = L("Paused")
            canPlay = true
        case .finished(let url, let end):
            canPlay = url != nil
            switch end {
            case .stopped, .ended:
                break
            case .boardLeft:
                error = video.isMonitor ? L("The board stopped showing the monitor.")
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

    /// The face with a small red dot while AI Face Listener transcribes (macOS's orange microphone dot
    /// shows too; this one says it is ours).
    static func recDot(_ face: NSImage?) -> NSImage? {
        guard let face = face else { return nil }
        let size = face.size
        return NSImage(size: size, flipped: false) { rect in
            face.draw(in: rect)
            let d = max(5, size.width * 0.28)
            let dot = NSRect(x: size.width - d, y: size.height - d, width: d, height: d)
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: dot).fill()
            return true
        }
    }

    /// Left click: the panel. Right-click (or control-click): the classic menu.
    @objc func clicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            panel.hide()
            item.menu = menu
            item.button?.performClick(nil)   // opens the menu and returns when it closes
            item.menu = nil
            return
        }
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

    private func updateHeader(_ now: Double) {
        header.face.image = renderFace(side: 64, inset: 1, view: view, pose: animator.pose, fire: fire, now: now,
                                       offset: bounce(now))
        header.title.stringValue = name.isEmpty ? "AI Face" : name
        header.detail.stringValue = view.kind == "face" ? ownerName(view.owner) : (board ? L("Showing on the board") : L("Showing in the menu bar"))
        header.extra.stringValue = timerText(now) ?? awakeText(now) ?? (board ? L("● Board connected") : L("○ No board"))
        header.fireButton.state = view.kind == "fire" ? .on : .off
        header.clockButton.state = view.kind == "clock" ? .on : .off
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === self.menu { rebuildMenu() }
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        menuOpen = true
        updateHeader(Date.timeIntervalSinceReferenceDate)
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === self.menu { menuOpen = false }
    }

    private func add(_ menu: NSMenu, _ title: String, _ action: Selector?, key: String = "", object: Any? = nil) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        it.target = self
        it.representedObject = object
        menu.addItem(it)
        return it
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        menu.addItem(headerItem)
        menu.addItem(.separator())

        if view.timerEnd > 0 {
            _ = add(menu, L("Cancel timer"), #selector(cancelTimer))
        }
        let timer = add(menu, L("Timer"), nil)
        let timerMenu = NSMenu()
        timerMenu.autoenablesItems = false
        for minutes in [5, 25, 50] {
            _ = add(timerMenu, minutesText(minutes), #selector(startTimer(_:)), object: minutes)
        }
        timerMenu.addItem(.separator())
        _ = add(timerMenu, L("Custom…"), #selector(customTimer))
        timer.submenu = timerMenu
        if awakeSupported {
            // Short: the state only when it is on; the explanation is in Settings → AI → Keep awake.
            let now = Date.timeIntervalSinceReferenceDate
            let title = view.awake ? (awakeText(now) ?? L("Keep awake")) : L("Keep awake")
            let item = add(menu, title, nil)
            let sub = NSMenu()
            sub.autoenablesItems = false
            if awakeReady {
                for minutes in [60, 120, 240] {
                    _ = add(sub, minutesText(minutes), #selector(startAwake(_:)), object: minutes)
                }
                if !awakeLeases.isEmpty {
                    sub.addItem(.separator())
                    for lease in awakeLeases {   // who keeps it awake, and for how long
                        let label = (lease["label"] as? String) ?? ""
                        let left = (lease["left"] as? NSNumber)?.intValue ?? 0
                        let job = (lease["job"] as? Bool) ?? false
                        let line = add(sub, job ? String(format: L("%@ · while it runs"), label)
                                                : String(format: L("%@ · %ld min"), label, (left + 59) / 60), nil)
                        line.isEnabled = false
                    }
                }
                if view.awake {
                    sub.addItem(.separator())
                    _ = add(sub, L("Turn off all"), #selector(stopAwake))
                }
                if awakePaused > 0 {
                    sub.addItem(.separator())
                    let line = add(sub, String(format: L("Automatic keep awake paused · %ld min"), (awakePaused + 59) / 60), nil)
                    line.isEnabled = false
                    _ = add(sub, L("Resume automatic keep awake"), #selector(resumeAwake))
                }
            } else {
                _ = add(sub, L("Set up…"), #selector(setUpAwake))
            }
            item.submenu = sub
        }

        let shared = add(menu, L("Shared folders"), nil)
        let sharedMenu = NSMenu()
        sharedMenu.autoenablesItems = false
        for folder in folders {
            let it = add(sharedMenu, folder.name, folder.missing ? nil : #selector(toggleFolder(_:)), object: folder.id)
            it.state = folder.on && !folder.missing ? .on : .off
            it.isEnabled = !folder.missing
            it.toolTip = folder.missing ? L("Not found: moved or deleted?") : folder.shortPath
        }
        if !folders.isEmpty { sharedMenu.addItem(.separator()) }
        _ = add(sharedMenu, L("Add folder…"), #selector(addFolder))
        _ = add(sharedMenu, L("Manage folders…"), #selector(settings))
        shared.submenu = sharedMenu

        menu.addItem(.separator())
        updateProgressItem.isEnabled = false
        updateProgressItem.isHidden = updateProgress == nil
        updateProgressItem.title = updateSummary ?? ""
        menu.addItem(updateProgressItem)
        if let title = installTitle {   // like AI Illuminati: found by itself, installed only from here or Settings
            _ = add(menu, title, #selector(installUpdate))
        }
        if updateProgress != nil || installTitle != nil { menu.addItem(.separator()) }   // its own block above Settings
        _ = add(menu, L("Settings…"), #selector(settings), key: ",")
        _ = add(menu, L("Quit AI Face"), #selector(quit), key: "q")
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

    /// Clicking the big face in the menu: close the menu and open the panel at the face picker.
    @objc func showPicker() {
        menu.cancelTracking()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.panel.show(.pinned)
            self.panel.pickFaces()
        }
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

    /// The board as a monitor, on or off (VirtualMonitor.swift); it replaces a video that plays.
    func panelMonitor() {
        let video = VideoStreamController.shared
        if video.isMonitor && video.state.active {
            video.stop()
        } else {
            video.play(VideoStreamController.monitorURL)
        }
        syncPanel(Date.timeIntervalSinceReferenceDate)
    }

    func panelArrangeMonitor(_ placement: VirtualMonitor.Placement) {
        guard let message = VirtualMonitor.arrange(placement) else { return }
        panel.hide()
        let alert = NSAlert()
        alert.messageText = L("Arrange the AI Face board")
        alert.informativeText = message
        alert.addButton(withTitle: L("Displays Settings…"))
        alert.addButton(withTitle: L("Close"))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { VirtualMonitor.openDisplaySettings() }
    }

    func panelDisplaySettings() {
        panel.hide()
        VirtualMonitor.openDisplaySettings()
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

    @objc func startTimer(_ sender: NSMenuItem) {
        let minutes = (sender.representedObject as? Int) ?? 25
        API.shared.call("timer", ["seconds": minutes * 60]) { [weak self] ok, reply in self?.report(ok, reply) }
    }

    @objc func customTimer() {
        let alert = NSAlert()
        alert.messageText = L("Timer")
        alert.informativeText = L("How many minutes? (1–1440)")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        field.stringValue = "15"
        alert.accessoryView = field
        alert.addButton(withTitle: L("Start"))
        alert.addButton(withTitle: L("Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard let minutes = Double(text), minutes > 0, minutes <= 1440 else {
            report(false, ["message": L("Enter 1 to 1440 minutes.")])
            return
        }
        API.shared.call("timer", ["seconds": Int((minutes * 60).rounded())]) { [weak self] ok, reply in self?.report(ok, reply) }
    }

    @objc func cancelTimer() {
        API.shared.call("timer", ["seconds": 0]) { [weak self] ok, reply in self?.report(ok, reply) }
    }

    @objc func campfire() {
        menu.cancelTracking()
        panelMode("FIRE")
    }

    @objc func clock() {
        menu.cancelTracking()
        panelMode("CLOCK")
    }

    @objc func startAwake(_ sender: NSMenuItem) {
        let minutes = (sender.representedObject as? Int) ?? 60
        API.shared.call("awake", ["minutes": minutes]) { [weak self] ok, reply in self?.report(ok, reply) }
    }

    @objc func stopAwake() {
        API.shared.call("awake", ["minutes": 0]) { [weak self] ok, reply in self?.report(ok, reply) }
    }

    @objc func resumeAwake() {
        API.shared.call("awake_resume") { [weak self] ok, reply in self?.report(ok, reply) }
    }

    @objc func setUpAwake() {
        API.shared.call("awake_setup") { [weak self] ok, reply in self?.report(ok, reply) }
    }

    /// "Update · Build · 1 min 12 s elapsed", as in AI Illuminati's panel.
    private var updateSummary: String? { updateProgress.map { L("Update") + " " + $0.summary(at: Date()) } }

    /// "Install new version (a1b2c3d)": offered while no install runs, and again after one failed (a retry).
    private var installTitle: String? {
        guard updateAvailable, updateProgress?.failed ?? true else { return nil }
        return L("Install new version") + (updateNext.isEmpty ? "" : " (\(updateNext))")
    }

    @objc func installUpdate() {
        updateAvailable = false
        API.shared.call("update_install")
    }

    @objc func toggleFolder(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let folder = folders.first(where: { $0.id == id }) else { return }
        API.shared.post("folders", ["op": "on", "id": id, "on": !folder.on]) { [weak self] _, _ in self?.loadFolders() }
    }

    @objc func addFolder() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = L("Share")
        panel.message = L("Choose folders the AIs may read.")
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        // The same steps as the settings window (it asks before a big folder).
        self.panel.store.addFolders(panel.urls)
    }

    private func showNotice(_ text: String) {
        let alert = NSAlert()
        alert.messageText = L("Shared folders")
        alert.informativeText = text
        alert.addButton(withTitle: L("OK"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc func settings() {
        openSettings?()
    }

    @objc func quit() {
        NSApp.terminate(nil)
    }
}
