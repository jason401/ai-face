// The panel under the menu bar face: the face, timer, keep awake, video, shared folders, Settings and Quit
// in one place (it replaced the old menu).
// - Peek: resting the pointer on the face for 0.15 s shows it without taking the keyboard
//   from the app you are typing in; it hides when the pointer leaves. Every button works here too.
// - Pinned: clicking the face, or anywhere in a peek, pins it. It stays until the face is clicked
//   again, Esc is pressed or something outside is clicked. Tab, Esc, ⌘, and ⌘Q work.
// - Drag: while a folder is dragged anywhere, a small panel with the drop zone slides in.
//
// The face's 12 fps timer calls `tick`, which looks at the pointer (NSEvent.mouseLocation) and at the
// system drag pasteboard. As in Cats in Menubar, a tracking area on the face starts a 30 Hz check while
// the pointer is on the face or a peek is open, so opening and closing respond quickly. Only while pinned, mouse-button monitors notice clicks outside (mouse
// buttons only, never keys, so no extra permission); they are removed as soon as the panel closes.
import Cocoa
import SwiftUI
import UniformTypeIdentifiers

final class ShelfPanel: NSPanel {
    var onMouseDown: (() -> Void)?
    var onEscape: (() -> Void)?
    var onCommand: ((String) -> Bool)?
    override var canBecomeKey: Bool { return true }   // switches and buttons work without activating the app

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown { onMouseDown?() }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53 { onEscape?(); return true }
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let key = event.charactersIgnoringModifiers?.lowercased(), onCommand?(key) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onEscape?() } else { super.keyDown(with: event) }
    }

    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

/// What the panel buttons do; the menu bar controller does it.
protocol FacePanelActions: AnyObject {
    func panelMode(_ mode: String)
    func panelTimer(_ seconds: Int)
    func panelAwake(_ minutes: Int)
    func panelResumeAwake()
    func panelTranscribe()
    func panelOpenTranscript()
    func panelOpenTranscriptFolder()
    func panelChooseVideo()
    func panelVideoPlayPause()
    func panelVideoStop()
    func panelVideoMuted(_ muted: Bool)
    func panelVideoFill(_ fill: Bool)
    func panelToggleYoungilCloseUp()
    func panelInstall()
    func panelQuit()
    func panelFaces() -> NSViewController?
}

/// Only the preview observes frame changes, so playback does not redraw the entire panel.
final class PanelVideoPreview: ObservableObject {
    @Published private(set) var image: CGImage?

    func update(_ image: CGImage?) {
        if self.image !== image { self.image = image }
    }
}

/// Everything the panel shows. The controller sets it only when a value changes.
final class PanelModel: ObservableObject {
    enum Page { case main, faces }
    @Published var compact = false          // opened by a folder drag: only the drop zone and the folders
    @Published var page = Page.main
    @Published var title = "AI Face"
    @Published var detail = ""
    @Published var extra = ""               // what runs, counting down: "⏱18:20  ☀1:16" (or the board)
    @Published var recText = ""             // how long the transcription has run, shown in red
    @Published var kind = "face"
    @Published var timerOn = false
    @Published var timerSeconds = 0         // the running timer's length: its button is lit
    @Published var timerTip = ""
    @Published var customTimer = false
    @Published var customMinutes = "15"
    @Published var customError = false
    @Published var awakeSupported = false
    @Published var awakeReady = false
    @Published var awakeOn = false
    @Published var awakeLines: [String] = []
    @Published var awakePausedMinutes = 0
    @Published var transcribeSupported = false
    @Published var transcribeOn = false
    @Published var transcribeStopping = false
    @Published var transcribeHasTranscript = false
    @Published var transcribeLine = ""
    @Published var transcribeFailed = false
    @Published var transcribeWarning = ""
    // The video on the board (VideoStreamController): it plays on while the panel is closed.
    @Published var videoName = ""           // the file's name, once one was chosen
    @Published var videoLine = ""           // "Playing", "Paused", "Finished"…
    @Published var videoActive = false      // starting, playing or paused: Stop works
    @Published var videoFace3D = false      // the 3D face (Face3D.swift), played as a video
    @Published var youngilAvailable = false // Youngil 2D character is active (full-body / close-up toggle)
    @Published var youngilCloseUp = false   // true: upper-body close-up, false: full body
    @Published var videoCanPlay = false     // ▶ resumes, starts a paused start, or plays the file again
    @Published var videoCanPause = false
    @Published var videoMuted = true
    @Published var videoFill = false
    @Published var videoError = ""          // why it ended, and what to do (orange)
    let videoPreview = PanelVideoPreview()
    @Published var updateProgress: UpdateProgress?   // the install that runs or failed, drawn as Settings' bar
    @Published var updateOffer = false   // a new version can be installed now (after a failure: retried)
    @Published var updateNext = ""       // its short hash
    /// Drawn by the 12 fps timer directly, so the face moving does not redraw the whole panel.
    let face = NSImageView()
    var picker: NSViewController?

    init() {
        face.imageScaling = .scaleProportionallyUpOrDown
    }

    func set<T: Equatable>(_ key: ReferenceWritableKeyPath<PanelModel, T>, _ value: T) {
        if self[keyPath: key] != value { self[keyPath: key] = value }
    }
}

private struct PanelSize: PreferenceKey {
    static var defaultValue = CGSize.zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) { value = nextValue() }
}

final class FacePanel: NSObject {
    static let hoverKey = "folderShelfOnHover"   // the old name, so the setting carries over
    static var showOnHover: Bool {
        if API.preview { return true }
        return UserDefaults.standard.object(forKey: hoverKey) as? Bool ?? true
    }
    static let width: CGFloat = 268   // the face grid (5 columns) fits inside the 12 pt margins

    enum Reason { case peek, pinned, drag }

    let store: SettingsStore
    let model = PanelModel()
    weak var actions: FacePanelActions?
    var openSettings: (() -> Void)?
    var willShow: (() -> Void)?                 // fill the model before the size is measured
    var onVisibilityChange: ((Bool) -> Void)?   // start/stop 30 fps popover avatar refresh while open
    var statusWindow: (() -> NSWindow?)?        // clicks on the face itself are the face's own
    var highlight: ((Bool) -> Void)?
    private var panel: ShelfPanel?
    private var reason: Reason?
    private var dragCount = NSPasteboard(name: .drag).changeCount   // the drag pasteboard while no button is down
    private var dragChecked = -1
    private var dragHasFolder = false
    private var hoverSince = 0.0
    private var hoverArmed = true               // after closing, the pointer leaves the face before a new peek
    private var outsideSince = 0.0
    private var dropUntil = 0.0                 // stay a moment after a drop
    private var face = NSRect.zero
    private var monitors: [Any] = []
    private var fastTimer: Timer?
    static let openDelay = 0.15                 // resting this long opens a peek; passing over the face does not
    static let closeDelay = 0.35                // away from the face and the peek this long closes it

    init(store: SettingsStore) {
        self.store = store
        super.init()
    }

    var visible: Bool { return panel?.isVisible ?? false }
    var pinned: Bool { return reason == .pinned }

    /// Called about 12 times a second with the face's frame on screen.
    func tick(face: NSRect, now: Double) {
        self.face = face
        let mouse = NSEvent.mouseLocation
        if fastTimer == nil && face.insetBy(dx: -2, dy: -2).contains(mouse) { startFast() }   // missed the tracking area
        let down = NSEvent.pressedMouseButtons & 1 != 0
        let drag = NSPasteboard(name: .drag)
        if !down { dragCount = drag.changeCount }

        // A folder is being dragged: a new drag pasteboard while the button is down.
        if down && drag.changeCount != dragCount {
            if dragChecked != drag.changeCount {
                dragChecked = drag.changeCount
                dragHasFolder = FacePanel.folders(in: drag)
            }
            if dragHasFolder && store.folderOn && reason != .drag && reason != .pinned { show(.drag) }
            return
        }

        let onFace = face.insetBy(dx: -2, dy: -2).contains(mouse)
        if !onFace { hoverArmed = true }
        guard let p = panel, visible else {
            // Resting on the face (not pressing it) for a moment.
            if FacePanel.showOnHover && hoverArmed && !down && face.contains(mouse) && NSApp.modalWindow == nil {
                if hoverSince == 0 { hoverSince = now }
                if now - hoverSince >= FacePanel.openDelay { show(.peek) }
            } else {
                hoverSince = 0
            }
            return
        }
        if reason == .pinned { outsideSince = 0; return }
        let inside = onFace || p.frame.insetBy(dx: -12, dy: -12).contains(mouse)
        if inside || now < dropUntil || store.folderDropping || NSApp.modalWindow != nil {
            outsideSince = 0
        } else if outsideSince == 0 {
            outsideSince = now
        } else if now - outsideSince >= (reason == .drag ? 0.3 : FacePanel.closeDelay) {
            hide()
        }
        if reason == .drag && !down && inside { reason = .peek }   // dropped here: stay while pointed at
    }

    /// A tracking area on the menu bar face: the pointer arriving starts the quick check at once.
    func watch(_ button: NSView) {
        button.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                              owner: self, userInfo: nil))
    }

    @objc func mouseEntered(with event: NSEvent) { startFast() }
    @objc func mouseExited(with event: NSEvent) {}

    private func startFast() {
        guard fastTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.fastTick() }
        timer.tolerance = 0.01
        RunLoop.main.add(timer, forMode: .common)
        fastTimer = timer
    }

    /// 30 times a second, only while it matters: on the face, or a peek that may close.
    private func fastTick() {
        let onFace = face.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation)
        let peeking = visible && reason != .pinned
        guard onFace || peeking, face != .zero else {
            fastTimer?.invalidate()
            fastTimer = nil
            return
        }
        tick(face: face, now: Date.timeIntervalSinceReferenceDate)
    }

    static func folders(in pasteboard: NSPasteboard) -> Bool {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.contains { url in
            var dir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && dir.boolValue
                && !url.pathExtension.lowercased().hasSuffix("app")
        }
    }

    /// A click on the menu bar face: open it pinned, pin a peek, or close it.
    func toggle() {
        // A file or folder chooser is open: bring it forward instead of a second panel over it.
        if let modal = NSApp.modalWindow { modal.makeKeyAndOrderFront(nil); return }
        if reason == .pinned { hide() } else { show(.pinned) }
    }

    func show(_ why: Reason) {
        let wasVisible = visible
        reason = why
        outsideSince = 0
        hoverSince = 0
        model.set(\.compact, why == .drag)
        if !wasVisible {
            store.loadFolders()
            willShow?()
        }
        let p = panel ?? makePanel()
        panel = p
        place(p)
        if !p.isVisible || p.alphaValue < 1 {
            if !p.isVisible { p.alphaValue = 0 }
            p.orderFrontRegardless()   // a peek does not take the keyboard
            NSAnimationContext.runAnimationGroup { $0.duration = 0.08; p.animator().alphaValue = 1 }
        }
        if why == .pinned {
            p.makeKey()
            watchClicks()
        }
        if why == .pinned || wasVisible { highlight?(why == .pinned) }
        if !wasVisible { onVisibilityChange?(true) }
    }

    /// A click inside a peek (or the drag panel) pins it; the click itself still reaches its button.
    private func pinFromInside() {
        guard visible, reason != .pinned else { return }
        reason = .pinned
        outsideSince = 0
        watchClicks()
        highlight?(true)
    }

    func hide() {
        stopWatching()
        onVisibilityChange?(false)
        if reason == .pinned { highlight?(false) }
        if face.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation) { hoverArmed = false }
        reason = nil
        outsideSince = 0
        guard let p = panel, p.isVisible else { reset(); return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.08; p.animator().alphaValue = 0 }) {
            if self.reason == nil {
                p.orderOut(nil)
                self.reset()
            }
        }
    }

    private func reset() {
        model.set(\.page, .main)
        model.picker = nil
        model.set(\.customTimer, false)
        model.set(\.customError, false)
    }

    private func watchClicks() {
        guard monitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in self?.clickedOutside() }) {
            monitors.append(m)
        }
        if let m = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            if let self = self, event.window !== self.panel, event.window !== self.statusWindow?() { self.clickedOutside() }
            return event
        }) {
            monitors.append(m)
        }
    }

    private func stopWatching() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors = []
    }

    private func clickedOutside() {
        // An alert or a folder chooser of this app is open, or a drop is still arriving: stay.
        if NSApp.modalWindow != nil || store.folderDropping { return }
        hide()
    }

    /// After a drop the panel stays a little, to show the new folder.
    func dropped() {
        dropUntil = Date.timeIntervalSinceReferenceDate + 2
    }

    private func place(_ p: ShelfPanel) {
        p.contentView?.layoutSubtreeIfNeeded()
        let size = p.contentView?.fittingSize ?? NSSize(width: FacePanel.width, height: 200)
        let screen = NSScreen.screens.first { $0.frame.contains(face.origin) }?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        var x = face.midX - size.width / 2
        x = max(screen.minX + 8, min(x, screen.maxX - size.width - 8))
        p.setFrame(NSRect(x: x, y: face.minY - 6 - size.height, width: size.width, height: size.height), display: true)
    }

    private func makePanel() -> ShelfPanel {
        let p = ShelfPanel(contentRect: NSRect(x: 0, y: 0, width: FacePanel.width, height: 200),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.level = .popUpMenu
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.onMouseDown = { [weak self] in self?.pinFromInside() }
        p.onEscape = { [weak self] in self?.hide() }
        p.onCommand = { [weak self] key in
            guard let self = self else { return false }
            switch key {
            case ",": self.settings(); return true
            case "q": self.actions?.panelQuit(); return true
            case "w": self.hide(); return true
            default: return false
            }
        }
        p.setAccessibilityLabel("AI Face")
        let effect = NSVisualEffectView()
        effect.material = .menu
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 10
        effect.layer?.masksToBounds = true
        let host = NSHostingView(rootView: FacePanelView(model: model, store: store, panel: self))
        host.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            host.topAnchor.constraint(equalTo: effect.topAnchor),
            host.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        p.contentView = effect
        return p
    }

    /// The content changed size: keep the top edge under the face.
    func resize() {
        guard let p = panel, p.isVisible, let size = p.contentView?.fittingSize, size != p.frame.size else { return }
        let top = p.frame.maxY
        p.setFrame(NSRect(x: p.frame.minX, y: top - size.height, width: size.width, height: size.height), display: true)
    }

    func pickFaces() {
        guard let picker = actions?.panelFaces() else { return }
        _ = picker.view   // builds the grid and its size
        pinFromInside()
        model.picker = picker
        model.set(\.page, .faces)
    }

    func backToMain() {
        model.set(\.page, .main)
        model.picker = nil
    }

    func add() {
        hide()
        store.chooseFolders()
    }

    /// The video chooser opens separately so any current video can keep playing.
    func chooseVideo() {
        hide()
        actions?.panelChooseVideo()
    }

    func settings() {
        hide()
        openSettings?()
    }
}

// MARK: - Views

private struct FaceImage: NSViewRepresentable {
    let view: NSImageView
    func makeNSView(context: Context) -> NSImageView { return view }
    func updateNSView(_ nsView: NSImageView, context: Context) {}
}

private struct VideoPreview: View {
    @ObservedObject var preview: PanelVideoPreview

    var body: some View {
        ZStack {
            Circle().fill(.black)
            if let image = preview.image {
                Image(decorative: image, scale: 1).resizable().clipShape(Circle())
            } else {
                Image(systemName: "film").foregroundStyle(.secondary)
            }
        }
        .overlay { Circle().strokeBorder(Color(red: 1, green: 0.8, blue: 0.38), lineWidth: 2) }
    }
}

private struct PickerHost: NSViewControllerRepresentable {
    let controller: NSViewController
    func makeNSViewController(context: Context) -> NSViewController { return controller }
    func updateNSViewController(_ controller: NSViewController, context: Context) {}
}

struct FacePanelView: View {
    @ObservedObject var model: PanelModel
    @ObservedObject var store: SettingsStore
    let panel: FacePanel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.compact {
                FolderShelfView(store: store, panel: panel, compact: true)
            } else if model.page == .faces, let picker = model.picker {
                faces(picker)
            } else {
                main
            }
        }
        .font(.system(size: 12))
        .controlSize(.small)
        .padding(12)
        .frame(width: FacePanel.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { g in Color.clear.preference(key: PanelSize.self, value: g.size) })
        .onPreferenceChange(PanelSize.self) { _ in DispatchQueue.main.async { panel.resize() } }
        .onDrop(of: [UTType.fileURL], isTargeted: $store.folderDropping) { providers in
            panel.dropped()
            return droppedURLs(providers) { store.addFolders($0) }
        }
    }

    private var main: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if !model.videoError.isEmpty { videoError }
            Divider()
            VStack(alignment: .leading, spacing: 6) {   // one block of one-line rows, no dividers between
                timer
                if model.awakeSupported && model.awakeReady {   // not set up: Settings → AI → Keep awake
                    awake
                }
                if model.transcribeSupported {   // macOS 14.2+ (the system audio tap)
                    transcribe
                }
            }
            MirrorPanelCard(panel: panel)   // only on a Mac set to view mirroring
            if store.folderOn {   // AI access to shared folders turned off in Settings: nothing to drop here
                Divider()
                FolderShelfView(store: store, panel: panel, compact: false)
            }
            Divider()
            if model.updateProgress != nil || model.updateOffer {
                update
            }
            footer
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button { panel.pickFaces() } label: {
                Group {
                    if model.videoActive {
                        VideoPreview(preview: model.videoPreview)
                    } else {
                        FaceImage(view: model.face)
                    }
                }
                .frame(width: 56, height: 56)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(L("Choose a face"))
            .accessibilityLabel(L("Choose a face"))
            VStack(alignment: .leading, spacing: 2) {
                if model.videoActive {
                    videoTitle
                    videoControls
                } else {
                    Text(model.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Text(model.detail).foregroundStyle(.secondary).lineLimit(1)
                }
                status.font(.system(size: 12).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.85)
                    .help([model.recText, model.extra].filter { !$0.isEmpty }.joined(separator: "  "))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: 4) {
                HStack(spacing: 4) {
                    modeButton("flame", L("Light the campfire"), on: !model.videoActive && model.kind == "fire") {
                        panel.actions?.panelMode("FIRE")
                    }
                    modeButton("film", L("Choose a video…"), on: model.videoActive && !model.videoFace3D) {
                        panel.chooseVideo()
                    }
                    .contextMenu {
                        if !model.videoActive && model.videoCanPlay {
                            Button(L("Play again")) { panel.actions?.panelVideoPlayPause() }
                        }
                        Menu(L("Video framing")) { videoFraming }
                    }
                }
                HStack(spacing: 4) {
                    modeButton("clock", L("Show the clock"), on: !model.videoActive && model.kind == "clock") {
                        panel.actions?.panelMode("CLOCK")
                    }
                    let closeUpOn = model.youngilAvailable && model.youngilCloseUp
                    let closeUpTip = !model.youngilAvailable
                        ? L("To change framing, choose Youngil in Appearance and turn off 3D face.")
                        : (closeUpOn ? L("Switch to full body") : L("Switch to upper-body close-up"))
                    modeButton(closeUpOn ? "person.crop.circle" : "figure.stand", closeUpTip, on: closeUpOn) {
                        panel.actions?.panelToggleYoungilCloseUp()
                    }
                    .disabled(!model.youngilAvailable)
                    .opacity(model.youngilAvailable ? 1 : 0.4)
                }
            }
            .fixedSize()
        }
    }

    /// What runs, in one line: the transcription in red first, then the timer and keep awake.
    private var status: Text {
        let rec = model.recText.isEmpty ? Text("")
            : Text("● " + model.recText + (model.extra.isEmpty ? "" : "  ")).foregroundColor(.red)
        return rec + Text(model.extra).foregroundColor(.secondary)
    }

    private func modeButton(_ symbol: String, _ tip: String, on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 26, height: 26)
                .background(Circle().fill(on ? Color.accentColor.opacity(0.3) : Color.primary.opacity(0.07)))
        }
        .buttonStyle(.plain)
        .help(tip)
        .accessibilityLabel(tip)
    }

    // Timer, Keep awake and Transcribe are one line each: the name, then four equal cells in the same
    // columns. The details (who keeps it awake, "Transcript saved") are the name's tooltip; what is
    // running counts down in the header.
    private static let labelWidth: CGFloat = 72
    private static let cellWidth = (FacePanel.width - 24 - labelWidth - 4 * 4) / 4   // 39 pt

    private func row<Cells: View>(_ title: String, tip: String, @ViewBuilder cells: () -> Cells) -> some View {
        HStack(spacing: 4) {
            Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.85)
                .frame(width: Self.labelWidth, alignment: .leading)
                .contentShape(Rectangle())
                .help(tip)
            cells()
        }
    }

    private func cell<Content: View>(_ help: String, cells: Int = 1, width: CGFloat? = nil,
                                     on: Bool = false, tint: Color? = nil,
                                     _ action: @escaping () -> Void, @ViewBuilder label: () -> Content) -> some View {
        let fill = on ? Color.accentColor.opacity(0.35) : tint.map { $0.opacity(0.2) } ?? Color.primary.opacity(0.07)
        return Button(action: action) {
            label().font(.system(size: 11).monospacedDigit()).lineLimit(1)
                .foregroundStyle(tint ?? Color.primary)
                .frame(width: width ?? (Self.cellWidth * CGFloat(cells) + 4 * CGFloat(cells - 1)), height: 22)
                .background(RoundedRectangle(cornerRadius: 6).fill(fill))
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private var timer: some View {
        VStack(alignment: .leading, spacing: 6) {
            row(L("Timer"), tip: model.timerTip) {
                ForEach([5, 25, 50], id: \.self) { minutes in
                    cell(minutesText(minutes), on: model.timerSeconds == minutes * 60, {
                        model.customTimer = false
                        panel.actions?.panelTimer(minutes * 60)
                    }) { Text(shortMinutesText(minutes)) }
                }
                if model.timerOn {
                    cell(L("Cancel timer"), { panel.actions?.panelTimer(0) }) { Image(systemName: "xmark") }
                } else {
                    cell(L("Custom…"), on: model.customTimer, {
                        model.customError = false
                        model.customTimer.toggle()
                    }) { Image(systemName: "ellipsis") }
                }
            }
            if model.customTimer {
                CustomTimerRow(model: model) { panel.actions?.panelTimer($0) }
            }
        }
    }

    private var awake: some View {
        VStack(alignment: .leading, spacing: 6) {
            row(L("Keep awake"), tip: model.awakeLines.joined(separator: "\n")) {
                ForEach([60, 120, 240], id: \.self) { minutes in
                    cell(minutesText(minutes), { panel.actions?.panelAwake(minutes) }) { Text(shortMinutesText(minutes)) }
                }
                cell(L("Turn off all"), { panel.actions?.panelAwake(0) }) { Image(systemName: "xmark") }
                    .disabled(!model.awakeOn)   // kept in its place, dimmed, so the columns stay
            }
            // A button cannot hide in a tooltip.
            if model.awakePausedMinutes > 0 {
                Text(String(format: L("Automatic keep awake paused · %ld min"), model.awakePausedMinutes))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                Button(L("Resume automatic keep awake")) { panel.actions?.panelResumeAwake() }.buttonStyle(.link)
            }
        }
    }

    private var transcribe: some View {
        VStack(alignment: .leading, spacing: 6) {
            row(L("Transcribe"), tip: model.transcribeLine) {
                if model.transcribeOn {
                    cell(L("Stop transcribing"), cells: 2, tint: .red, { panel.actions?.panelTranscribe() }) {
                        Text("■ " + (model.recText.isEmpty ? "…" : model.recText))
                    }
                    .disabled(model.transcribeStopping)
                } else {
                    cell(L("Start transcribing…"), cells: 2, { panel.actions?.panelTranscribe() }) {
                        HStack(spacing: 4) {
                            Circle().fill(Color.red).frame(width: 7, height: 7)
                            Text(L("Start…"))
                        }
                    }
                }
                cell(L("Open transcript"), { panel.actions?.panelOpenTranscript() }) { Image(systemName: "doc.text") }
                    .disabled(!model.transcribeHasTranscript)
                cell(L("Open transcript folder"), { panel.actions?.panelOpenTranscriptFolder() }) { Image(systemName: "folder") }
            }
            // Errors stay as lines: a tooltip is easy to miss.
            if model.transcribeFailed {
                Text(model.transcribeLine).font(.system(size: 11)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !model.transcribeWarning.isEmpty {
                Text(model.transcribeWarning).font(.system(size: 11)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var videoTitle: some View {
        HStack(spacing: 0) {
            Text(model.videoLine).fontWeight(.semibold).minimumScaleFactor(0.8).layoutPriority(1)
            Text(" · " + model.videoName).truncationMode(.middle).minimumScaleFactor(0.85)
        }
        .font(.system(size: 11))
        .lineLimit(1)
        .help(model.videoLine + " · " + model.videoName)
    }

    private var videoControls: some View {
        HStack(spacing: 4) {
            if !model.videoFace3D {   // the 3D face is on until it is turned off: no pause, sound or framing
                cell(model.videoCanPause ? L("Pause") : L("Resume"), width: 20,
                     { panel.actions?.panelVideoPlayPause() }) {
                    Image(systemName: model.videoCanPause ? "pause.fill" : "play.fill")
                }
                .disabled(!model.videoCanPause && !model.videoCanPlay)
            }
            cell(model.videoFace3D ? L("Stop the 3D face") : L("Stop video"), width: 20, { panel.actions?.panelVideoStop() }) {
                Image(systemName: "stop.fill")
            }
            if !model.videoFace3D {
                videoSound
                videoFramingMenu
            }
        }
    }

    private var videoFramingMenu: some View {
        Menu {
            videoFraming
        } label: {
            Text((model.videoFill ? L("Fill") : L("Fit")) + " ⌄")
                .font(.system(size: 10))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 40, height: 22)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.07)))
        .help(L("Fit: the whole picture inside the circle. Fill: the circle filled, edges cut."))
        .accessibilityLabel(L("Video framing"))
        .accessibilityValue(model.videoFill ? L("Fill") : L("Fit"))
    }

    private var videoSound: some View {
        let muted = model.videoMuted
        let label = muted ? L("Sound off · click to play it on this Mac") : L("Sound on this Mac · click to mute")
        return cell(label, width: 20, on: !muted, { panel.actions?.panelVideoMuted(!muted) }) {
            Image(systemName: muted ? "speaker.slash" : "speaker.wave.2")
        }
    }

    private var videoFraming: some View {
        Picker(L("Video framing"), selection: Binding(get: { model.videoFill }, set: { panel.actions?.panelVideoFill($0) })) {
            Text(L("Fit")).tag(false)
            Text(L("Fill")).tag(true)
        }
        .pickerStyle(.inline)
    }

    private var videoError: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.videoError).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            if model.videoCanPlay {
                Button(L("Try again")) { panel.actions?.panelVideoPlayPause() }
                    .buttonStyle(.link)
            }
        }
        .font(.system(size: 11))
    }

    /// The update's own card right above Settings | Quit, as in Cats in Menubar, so those buttons never move:
    /// Settings' step bar while it installs, and the new version with a small Update pill (Retry after a failure).
    /// Only the pill takes the click; like every other button it works in a peek too.
    private var update: some View {
        let failed = model.updateProgress?.failed ?? false
        let offer = model.updateOffer && (model.updateProgress == nil || failed)
        return VStack(alignment: .leading, spacing: 8) {
            if let progress = model.updateProgress { UpdateProgressBar(progress: progress) }
            if offer {
                HStack(spacing: 8) {
                    Image(systemName: failed ? "exclamationmark.circle.fill" : "arrow.down.circle.fill")
                        .font(.system(size: 15)).foregroundStyle(failed ? Color.red : Color.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(failed ? L("Update failed") : L("New version"))
                            .font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        if !model.updateNext.isEmpty {
                            Text(model.updateNext).font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    Button { panel.actions?.panelInstall() } label: {
                        Text(failed ? L("Retry") : L("Update")).font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white).lineLimit(1)
                            .padding(.horizontal, 12).frame(height: 22)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor))
                            .contentShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help(L("Install new version"))
                    .accessibilityLabel(L("Install new version") + (model.updateNext.isEmpty ? "" : " (\(model.updateNext))"))
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08)))
    }

    private var footer: some View {
        // Settings | Quit, the same in every panel (AI Illuminati, Cats in Menubar): pills with icons.
        HStack(spacing: 4) {
            footerButton("gearshape", L("Settings"), help: L("Settings…")) { panel.settings() }
            footerButton("power", L("Quit"), help: L("Quit AI Face")) { panel.actions?.panelQuit() }
        }
    }

    private func footerButton(_ symbol: String, _ title: String, help: String,
                              _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 10, weight: .medium))
                Text(title).font(.system(size: 11)).lineLimit(1)
            }
            .foregroundStyle(Color.primary)
            .frame(maxWidth: .infinity).frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
            .contentShape(RoundedRectangle(cornerRadius: 6))   // the whole pill takes the click
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private func faces(_ picker: NSViewController) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { panel.backToMain() } label: {
                Label(L("Back"), systemImage: "chevron.left")
            }
            .buttonStyle(.link)
            PickerHost(controller: picker)
                .frame(width: picker.preferredContentSize.width, height: picker.preferredContentSize.height)
                .frame(maxWidth: .infinity)
        }
    }
}

/// "Custom…" timer: minutes typed right in the panel (no separate window that would close it).
/// The sharing Mac's KakaoTalk on a Mac set to view mirroring: the link, the unread badge and Open.
/// Nothing at all on other Macs.
private struct MirrorPanelCard: View {
    @ObservedObject var mirror = MirrorController.shared
    let panel: FacePanel

    var body: some View {
        if mirror.config.role == .view && mirror.config.kakao {
            Divider()
            card
        }
    }

    private var line: String {
        let s = mirror.status
        guard s.connected else { return s.peers.isEmpty && !s.message.isEmpty ? s.message : L("Link lost · reconnecting…") }
        if s.remoteKakao != "ready" { return KakaoState.Value(reason: s.remoteKakao).text }
        return s.latencyMS.map { String(format: L("Connected · %ld ms"), $0) } ?? L("Connected")
    }

    private var card: some View {
        let s = mirror.status
        let ok = s.connected && s.remoteKakao == "ready"
        return HStack(spacing: 8) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "message.fill").font(.system(size: 18)).foregroundStyle(Color.yellow)
                    .frame(width: 28, height: 28)
                if s.unread > 0 {
                    Text(s.unread > 999 ? "999+" : "\(s.unread)")
                        .font(.system(size: 9, weight: .bold).monospacedDigit()).foregroundStyle(.white)
                        .padding(.horizontal, 4).frame(minWidth: 15, minHeight: 15)
                        .background(Capsule().fill(Color.red))
                        .offset(x: 6, y: -4)
                }
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(String(format: L("%@ KakaoTalk"), s.device.isEmpty ? L("Sharing Mac") : s.device))
                    .font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 4) {
                    Circle().fill(ok ? Color.green : (s.connected ? Color.orange : Color.secondary)).frame(width: 6, height: 6)
                    Text(line).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                MirrorController.shared.openKakao()
                panel.hide()
            } label: {
                Text(L("Open")).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                    .padding(.horizontal, 12).frame(height: 22)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08)))
                    .contentShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(L("Open the sharing Mac's KakaoTalk here"))
        }
    }
}

private struct CustomTimerRow: View {
    @ObservedObject var model: PanelModel
    let start: (Int) -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("How many minutes? (1–1440)")).font(.system(size: 11)).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                TextField("", text: $model.customMinutes)
                    .frame(width: 70)
                    .focused($focused)
                    .onSubmit(go)
                Button(L("Start"), action: go)
            }
            if model.customError {
                Text(L("Enter 1 to 1440 minutes.")).font(.system(size: 11)).foregroundStyle(.red)
            }
        }
        .onAppear { DispatchQueue.main.async { focused = true } }
    }

    private func go() {
        let text = model.customMinutes.trimmingCharacters(in: .whitespaces)
        guard let minutes = Double(text), minutes > 0, minutes <= 1440 else {
            model.customError = true
            return
        }
        model.customError = false
        model.customTimer = false
        start(Int((minutes * 60).rounded()))
    }
}

/// The shared folders: a drop zone and the list. Alone (small) while a folder is dragged.
struct FolderShelfView: View {
    @ObservedObject var store: SettingsStore
    let panel: FacePanel
    var compact = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("Shared folders")).font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(L("Read only")).font(.system(size: 10)).foregroundStyle(.secondary)
            }
            drop
            if !store.folders.isEmpty {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(store.folders) { folder in row(folder) }
                    }
                }
                .frame(height: min(compact ? 220 : 144, CGFloat(store.folders.count) * 36))
            }
            if !store.folderNotice.isEmpty {
                Text(store.folderNotice).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(L("Add folder…")) { panel.add() }
                Spacer()
                if compact { Button(L("Settings…")) { panel.settings() } }
            }
            .buttonStyle(.link).font(.system(size: 11))
        }
    }

    /// A big box while dragging (or when opened by a drag), one line otherwise.
    private var drop: some View {
        let big = compact || store.folderDropping
        let layout = big ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 6))
        return layout {
            Image(systemName: "folder.badge.plus").font(.system(size: big ? 18 : 13))
            Text(L("Drop folders here to share them with the AIs"))
                .font(.system(size: 11)).multilineTextAlignment(.center)
        }
        .foregroundStyle(store.folderDropping ? Color.accentColor : Color.secondary)
        .frame(maxWidth: .infinity, minHeight: big ? 64 : 30)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(store.folderDropping ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [5]))
            .foregroundStyle(store.folderDropping ? Color.accentColor : Color.secondary.opacity(0.5)))
    }

    func row(_ folder: SharedFolder) -> some View {
        HStack(spacing: 8) {
            if folder.missing {
                Image(systemName: "questionmark.folder").foregroundStyle(.secondary).frame(width: 16)
            } else {
                Image(nsImage: NSWorkspace.shared.icon(for: .folder)).resizable().frame(width: 16, height: 16)
            }
            nameLabel(folder.name, folder.missing ? L("Not found: moved or deleted?")
                      : (folder.last.isEmpty ? folder.shortPath : folder.last))
                .opacity(folder.on || folder.missing ? 1 : 0.5)
                .contentShape(Rectangle())
                .onTapGesture { if !folder.missing { NSWorkspace.shared.open(URL(fileURLWithPath: folder.path)) } }
                .help(L("Click to open in Finder"))
            if !folder.missing {
                Toggle(L("Share"), isOn: Binding(get: { folder.on }, set: { store.setFolderOn(folder, $0) }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                    .help(L("Off: paused, the AIs cannot read it until you turn it on again"))
                    .accessibilityLabel(String(format: "%@ · %@", L("Share"), folder.name))
            }
        }
        .frame(height: 36)
        .contextMenu {
            if !folder.missing {
                Button(L("Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder.path)]) }
            } else {
                Button(L("Locate…")) { panel.hide(); store.locateFolder(folder) }
            }
            Button(L("Stop sharing (the folder itself is not touched)")) { store.removeFolder(folder) }
        }
    }
}
