// The four settings tabs (General · Appearance · AI · History) and the board details window, built from the cards in SettingsKit.swift.
import Cocoa
import SwiftUI
import UniformTypeIdentifiers

// MARK: - General: shared App → Updates → Permissions → Folders → About layout

struct GeneralTab: View {
    @ObservedObject var store: SettingsStore

    var body: some View {
        SettingsPage {
            SettingsCard(title: L("App")) {
                SettingsRow(title: L("Open at login")) {
                    SettingsSwitch(title: L("Open at login"), isOn: Binding(get: { store.loginItem }, set: { store.setLogin($0) }))
                        .help(L("The face appears in the menu bar as soon as you log in."))
                }
                Divider()
                SettingsRow(title: L("Panel on hover")) {
                    SettingsSwitch(title: L("Show on hover over the face"), isOn: $store.folderShelfHover)
                        .help(L("Resting the pointer on the menu bar face shows its panel (face, timer, keep awake, shared folders). Off: only a click opens it. While you drag a folder it appears by itself: drop it there to share it."))
                }
            }
            SettingsCard(title: L("Updates")) {
                SettingsRow(title: L("Check automatically")) {
                    SettingsSwitch(title: L("Check for updates automatically"), isOn: Binding(get: { store.autoUpdate }, set: { store.setAutoUpdate($0) }))
                        .help(L("Check for updates automatically"))
                }
                Divider()
                SettingsRow(title: L("Channel")) {
                    SettingsMenu(options: [(L("Stable"), "stable"), (L("Beta (main, for testing)"), "main")],
                                 selection: Binding(get: { store.updateChannel }, set: { store.setUpdateChannel($0) }))
                        .disabled(store.updateRunning)
                        .help(L("Stable gets versions that were published after testing. Beta follows main, where new changes arrive first; it may be broken. Going back to Stable updates once stable catches up with the version you run."))
                }
                Divider()
                if let progress = store.updateProgress {
                    UpdateProgressBar(progress: progress)
                        .padding(.horizontal, 10).padding(.vertical, 8)
                }
                if store.updateProgress == nil || !store.updateRunning {
                    SettingsRow(title: L("New version")) {
                        if store.updateAvailable {
                            Button(action: { store.installUpdate() }) {
                                Text(L("Update Now")).lineLimit(1).foregroundStyle(.white)
                                    .frame(maxWidth: .infinity, minHeight: 24)
                                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.accentColor))
                            }.buttonStyle(.plain).disabled(store.updateRunning)
                        } else {
                            SettingsAction(title: L("Check Now")) { store.checkUpdate() }
                                .disabled(store.updateRunning)
                        }
                    }
                }
                SettingsNote(text: (store.updateChannel == "main" ? L("Beta: changes may not be tested yet.") + "\n" : "")
                             + store.updateText, lines: 5)
                    .textSelection(.enabled)
                    .help(L("AI Face looks for a new version of the chosen channel on GitHub at startup and every 3 hours, but installs it only when you click Update now (here or in the menu). It then tests and builds it in its own source folder and restarts. Your development folder is never changed. Existing Python and Command Line Tools are required."))
            }
            PermissionsCard(store: store, permissions: Permissions.shared)
            SettingsCard(title: L("Folders")) {
                SettingsRow(title: L("Open")) {
                    SettingsAction(title: L("App data")) { store.openDataFolder() }
                        .help(L("Settings, photos, history, the update copy and backups"))
                    SettingsAction(title: L("App")) { store.revealApp() }
                        .help(Bundle.main.bundlePath)
                }
            }
            SettingsCard(title: L("About")) {
                SettingsRow(title: L("Version")) {
                    Text(store.version).foregroundStyle(.secondary).textSelection(.enabled)
                        .help(store.versionDetail)
                }
                Divider()
                SettingsRow(title: L("Licenses")) {
                    SettingsAction(title: L("Show")) {
                        if let url = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .disabled(Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md") == nil)
                }
            }
        }
        .environment(\.settingsLabelWidth, 118)
    }
}

/// Every macOS permission AI Face uses, in one place (the same card as Cats in Menubar's). The rows
/// in the AI tab stay; AI Face never turns a permission off itself, so Settings… opens the System
/// Settings page where it is switched on or off.
struct PermissionsCard: View {
    @ObservedObject var store: SettingsStore
    @ObservedObject var permissions: Permissions

    var body: some View {
        SettingsCard(title: L("Permissions"), info: L("Use Settings… to turn each permission on or off in System Settings. Restart AI Face after changing Screen recording.")) {
            ForEach(Array(Permission.allCases.enumerated()), id: \.offset) { index, permission in
                if index > 0 { Divider() }
                row(permission)
            }
            Divider()
            SettingsRow(title: L("All permissions")) {
                SettingsAction(title: L("Open Privacy & Security")) { permissions.open(Permissions.everything) }
            }
        }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private func refresh() {
        guard !permissions.fixed else { return }
        permissions.refresh()
        store.loadPermissionStates()
    }

    private func row(_ permission: Permission) -> some View {
        let state = self.state(permission)
        let asks = permission.asks(state)
        return SettingsRow(title: permission.title, info: permission.info) {
            SettingsStatus(text: state.title, ok: state == .allowed)
            if busy(permission) {
                ProgressView().controlSize(.small).frame(width: 84)
            } else {
                SettingsAction(title: asks ? L("Allow…") : L("Settings…")) { act(permission, asks: asks) }
                    .frame(width: 84)
                    .help(permission.place())
            }
        }
    }

    private func state(_ permission: Permission) -> PermissionState {
        switch permission {
        case .screen: return permissions.screen
        case .accessibility: return permissions.accessibility
        case .systemAudio, .files: return .other(L("In Settings"))
        case .microphone: return permissions.microphone
        case .calendar: return .calendar(store.calAccess)
        case .mail: return .mail(store.mailAccess)
        case .fullDisk: return .fullDisk(store.messagesAccess)
        case .contacts: return .contacts(store.messagesContacts)
        }
    }

    private func busy(_ permission: Permission) -> Bool {
        (permission == .mail && store.mailAsking) || (permission == .contacts && store.messagesAsking)
    }

    /// Asking goes through the same paths as the AI tab, which also read the state again.
    private func act(_ permission: Permission, asks: Bool) {
        guard asks else { permissions.open(permission.pane()); return }
        switch permission {
        case .screen: permissions.askScreen()
        case .accessibility: permissions.askAccessibility()
        case .calendar: store.requestCalendarAccess()
        case .mail: store.requestMailAccess()
        case .contacts: store.requestMessagesContacts()
        case .systemAudio, .microphone, .files, .fullDisk: permissions.open(permission.pane())
        }
    }
}

/// Also drawn in the menu bar panel's update card (FacePanel.swift).
struct UpdateProgressBar: View {
    let progress: UpdateProgress

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let now = context.date
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top, spacing: 3) {
                    ForEach(0 ..< UpdateProgress.stages.count, id: \.self) { step in
                        VStack(alignment: .leading, spacing: 3) {
                            segment(step, now)
                            Text(UpdateProgress.names[step] + (step < progress.stage ? " ✓" : ""))
                                .font(.system(size: 10, weight: step == progress.stage ? .semibold : .regular))
                                .foregroundStyle(step == progress.stage ? Color.primary : Color.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                Text(progress.summary(at: now))
                    .font(.system(size: 11)).foregroundStyle(tint == .accentColor ? Color.primary : tint)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                if let output = output(now) {
                    Text(output).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)   // a long line must not squeeze the steps
                        .help(progress.line)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var tint: Color { progress.failed ? .red : progress.waiting ? .yellow : .accentColor }

    private func segment(_ step: Int, _ now: Date) -> some View {
        let current = step == progress.stage
        let fill: Double = step < progress.stage ? 1
            : current ? (progress.failed || progress.waiting ? 1 : progress.fraction(at: now) ?? 0.5) : 0
        // Without last time's duration the current segment pulses instead of pretending to know.
        let pulse = current && !progress.failed && !progress.waiting && progress.fraction(at: now) == nil
            && Int(now.timeIntervalSince1970) % 2 == 1
        return GeometryReader { box in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule().fill(current ? tint : Color.accentColor)
                    .frame(width: box.size.width * fill)
                    .opacity(pulse ? 0.45 : 1)
                    .animation(.easeInOut(duration: 0.9), value: pulse)
            }
        }
        .frame(height: 4)
    }

    private func output(_ now: Date) -> String? {
        let quiet = progress.quiet(at: now).map { String(format: L("no output for %@"), UpdateProgress.duration($0)) }
        guard !progress.line.isEmpty || quiet != nil else { return nil }
        return "› " + [progress.line, quiet].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

// MARK: - Appearance: the face, the campfire weather and the board (details in their own window)

struct AppearanceTab: View {
    @ObservedObject var store: SettingsStore
    @AppStorage(YoungilPreference.key) private var character = YoungilPreference.classic
    @AppStorage(YoungilPreference.closeUpKey) private var youngilCloseUp = false
    @AppStorage(Face3D.wantedKey) private var face3DOn = false

    func bind<T>(_ path: ReferenceWritableKeyPath<SettingsStore, T>) -> Binding<T> {
        return Binding(get: { store[keyPath: path] }, set: { store[keyPath: path] = $0; store.saveSaver() })
    }

    var body: some View {
        SettingsPage {
            SettingsCard(title: L("Face")) {
                SettingsRow(title: L("2D character")) {
                    SettingsMenu(options: [(L("Youngil"), YoungilPreference.youngil), (L("Classic"), YoungilPreference.classic)],
                                 selection: Binding(get: { character }, set: { value in
                                     guard !API.preview else { return }
                                     character = value
                                     Youngil2D.choice = value
                                     if !Youngil2D.enabled { Youngil2D.stream.stop() }
                                 }))
                }
                if character == YoungilPreference.youngil {
                    Divider()
                    SettingsRow(title: L("Framing")) {
                        SettingsMenu(options: [(L("Full body"), false), (L("Upper-body close-up"), true)],
                                     selection: Binding(get: { youngilCloseUp }, set: { Youngil2D.setCloseUp($0) }))
                            .disabled(Face3D.supported && face3DOn)
                            .help(L("Show Youngil full body or zoomed in on the head and upper body. You can also toggle this from the menu bar panel."))
                    }
                }
                Divider()
                SettingsRow(title: L("Colors")) {
                    Toggle(L("Monochrome"), isOn: Binding(get: { store.mono }, set: { store.setMono($0) }))
                        .toggleStyle(.checkbox)
                        .help(L("Draws the menu bar face in grays and shows who chose it by the ring pattern: you = solid, Claude = short dashes, GPT = six long arcs, other apps = dots. The board always stays in color."))
                }
                Divider()
                SettingsRow(title: L("Screen saver")) {
                    SettingsMenu(options: SAVER_TYPES.map { ($0.label, $0.value) }, selection: bind(\.saverType))
                }
                Divider()
                SettingsRow(title: L("Wait")) {
                    SettingsMenu(options: store.afterChoices.map { (minutesText($0), $0) }, selection: bind(\.saverAfter))
                        .disabled(store.saverType == "off")
                }
                Divider()
                SettingsRow(title: L("Clock design")) {
                    SettingsMenu(options: CLOCK_DESIGNS.enumerated().map { ($0.element, $0.offset) },
                                 selection: Binding(get: { store.clockStyle }, set: { store.setClockStyle($0) }))
                        .help(L("How the clock looks on the board (clock screen and clock screen saver). The menu bar keeps the simple clock."))
                }
                if Face3D.supported {
                    Divider()
                    SettingsRow(title: L("3D face")) {
                        Toggle(L("Show the 3D face on the board"), isOn: Binding(get: { face3DOn }, set: { on in
                            guard !API.preview else { return }
                            if on { Face3D.turnOn(board: store.connected) } else { Face3D.turnOff() }
                        }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                        .help(face3DOn ? L("Stop the 3D face") : L("Show the 3D face on the board"))
                        SettingsMenu(options: [(L("Round face"), "round"), (L("Youngil (monkey)"), "youngil"),
                                               (L("VRoid sample (VRM)"), "vroid"), (L("Seed-san (VRM)"), "seed")],
                                     selection: $store.face3dLook)
                            .help(L("Choose the 3D character for the board. A VRM character is downloaded once (about 11 MB) from its authors' repository."))
                        if let c = Face3DLook(rawValue: store.face3dLook)?.vrm {
                            Group {
                                switch VRMStore.state(c) {
                                case .downloading: Text(L("Downloading…"))
                                case .failed(let why): Text(String(format: L("Download failed: %@"), why)).foregroundStyle(.red)
                                case .idle: Text(VRMStore.ready(c) ? c.credit : "")
                                }
                            }
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                            .id(store.face3dDownloads)
                        }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: VRMStore.changed)) { _ in store.face3dDownloads += 1 }
                }
                if store.saverType == "photo" || store.saverType == "slideshow" {
                    Divider()
                    SettingsRow(title: L("Photos")) {
                        Toggle(L("Clock hands over photos"), isOn: bind(\.saverClock)).toggleStyle(.checkbox)
                    }
                }
                if store.saverType == "slideshow" {
                    Divider()
                    SettingsRow(title: L("Change every")) {
                        SettingsMenu(options: store.slideChoices.map { ($0.label, $0.value) }, selection: bind(\.saverSlide))
                    }
                }
                SettingsNote(text: store.saverHint, lines: 3)
                    .help(store.saverHint + " " + L("A new face from an AI or the end of a timer brings the face back."))
            }
            CampfireWeatherCard(store: store)
            BoardCard(store: store)
        }
    }
}

extension SettingsStore {
    var boardStatus: String {
        connected ? L("Connected") : (ports.isEmpty ? L("Not connected") : L("Connecting or error"))
    }

    func lightBinding<T>(_ path: ReferenceWritableKeyPath<SettingsStore, T>) -> Binding<T> {
        Binding(get: { self[keyPath: path] }, set: { self[keyPath: path] = $0; self.saveLight() })
    }
}

/// The board in short: whether it is there, how bright, and a button for everything else.
/// The board is often unplugged, so its controls wait (dimmed) until it connects.
struct BoardCard: View {
    @ObservedObject var store: SettingsStore

    var body: some View {
        SettingsCard(title: L("Board")) {
            SettingsRow(title: L("Status")) {
                SettingsStatus(text: store.boardStatus, ok: store.connected)
                if !store.connected && !store.ports.isEmpty {
                    SettingsAction(title: L("Reconnect")) { store.reconnect() }.fixedSize()
                }
            }
            Divider()
            SettingsRow(title: L("Brightness")) {
                SettingsMenu(options: stride(from: 10, through: 100, by: 10).map { ("\($0)%", $0) },
                             selection: store.lightBinding(\.lightBright))
                    .disabled(!store.connected)
            }
            Divider()
            SettingsRow(title: L("More")) {
                SettingsAction(title: L("Details…")) { store.openBoard?() }
                    .help(L("Screen light, photos on the board, the photo library and firmware"))
            }
            SettingsNote(text: store.connected ? L("Screen light, photos and firmware are in Details.")
                         : (store.message.isEmpty ? L("Plug in the board to change its settings.") : store.message), lines: 2)
        }
    }
}

// MARK: - AI: which apps show faces, compact AI access summary, and local tools

private struct AIFeatureRow: View {
    let title: String
    let subtitle: String
    var ok: Bool = false
    var switchTitle: String? = nil
    var isOn: Binding<Bool>? = nil
    var switchHelp: String? = nil
    var active: Bool = false
    let openDetails: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1)
                Text(subtitle).font(.system(size: 10))
                    .foregroundStyle(ok ? Color.green : Color.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let isOn = isOn {
                Toggle(switchTitle ?? title, isOn: isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .help(switchHelp ?? "")
            }
            Button(action: openDetails) {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(active ? Color.accentColor : Color.primary)
                    .frame(width: 28, height: 22)
                    .background(RoundedRectangle(cornerRadius: 5)
                        .fill(active ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.07)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("Details…"))
            .accessibilityLabel(title + " · " + L("Details…"))
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .frame(minHeight: 38)
    }
}

struct AITab: View {
    @ObservedObject var store: SettingsStore
    @ObservedObject var whatsApp = WhatsAppStore.shared

    func connectionText(_ status: String, used: TimeInterval, pending: String) -> String {
        switch status {
        case "on":
            guard used > 0 else { return pending }
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = APP_LOCALE
            let ago = formatter.localizedString(for: Date(timeIntervalSince1970: used), relativeTo: Date())
            return L("Connected") + " · " + ago
        case "other": return L("Connected to another location")
        case "error": return L("Cannot read its settings file")
        case "not_installed": return L("Not installed")
        default: return L("Not connected")
        }
    }

    func connectionRow(_ title: String, colorKey: String, status: String, connection: AIConnection?, pending: String,
                       button: String?, action: @escaping () -> Void) -> some View {
        let used = status == "on" ? (connection?.used ?? 0) : 0
        let text = connectionText(status, used: used, pending: pending)
        return HStack(spacing: 8) {
            AppColorButton(title: title, colorKey: colorKey)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1)
                Text(text).font(.system(size: 10))
                    .foregroundStyle(used > 0 ? Color.green : Color.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(text)
            if let button = button {
                SettingsAction(title: button, action: action).frame(width: 84)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .frame(minHeight: 38)
    }

    func appRow(_ title: String, _ status: String, _ target: String, nextStep: String, available: Bool = true) -> some View {
        let c = store.connection(target)
        return VStack(spacing: 0) {
            connectionRow(title, colorKey: target, status: available ? status : "not_installed", connection: c,
                          pending: String(format: L("Registered · %@"), nextStep),
                          button: available ? (status == "on" ? L("Disconnect") : L("Connect")) : nil) {
                store.setAI(target, on: status != "on")
            }
            if status == "on", let c = c, c.limitsKept { oldLimitsRow(c) }
        }
    }

    /// AI Face still keeps this app from what the per-AI switches of earlier versions did not allow.
    func oldLimitsRow(_ c: AIConnection) -> some View {
        SettingsRow(title: "") {
            Text(L("Old limits kept:") + " " + c.limits.map(AIConnection.featureName).joined(separator: ", "))
                .font(.system(size: 11)).foregroundStyle(.orange).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            SettingsAction(title: L("Lift")) { store.liftLimits(c) }.fixedSize()
        }
        .help(L("Before, AI Face allowed each AI per feature. This app's own tool settings could not be checked, so AI Face still blocks these for it. Lift them when you have set the tools in that app."))
    }

    private var foldersSummary: (String, Bool) {
        if !store.folderOn { return (L("Off"), false) }
        if store.folders.isEmpty { return (L("No folders"), false) }
        let active = store.folders.filter { $0.on }.count
        return (String(format: L("%d of %d on"), active, store.folders.count), active > 0)
    }

    private var calendarSummary: (String, Bool) {
        if store.calAccess != "full" { return (store.calAccessText, false) }
        if !store.calOn { return (L("Off"), false) }
        if store.calendars.isEmpty { return (L("Allowed"), true) }
        let shown = store.calendars.filter { $0.shown }.count
        return (String(format: L("%d of %d on"), shown, store.calendars.count), shown > 0)
    }

    private var mailSummary: (String, Bool) {
        if store.mailAccess != "allowed" { return (store.mailAccessText, false) }
        if !store.mailOn { return (L("Off"), false) }
        if store.mailAccounts.isEmpty { return (L("Allowed"), true) }
        let shown = store.mailAccounts.filter { $0.shown }.count
        return (String(format: L("%d of %d on"), shown, store.mailAccounts.count), shown > 0)
    }

    private var messagesSummary: (String, Bool) {
        if store.messagesAccess != "allowed" { return (store.messagesAccessText, false) }
        if !store.messagesOn { return (L("Off"), false) }
        if store.messagesChats.isEmpty { return (L("Allowed"), true) }
        let shown = store.messagesChats.filter { $0.shown }.count
        return (String(format: L("%d of %d chats"), shown, store.messagesChats.count), shown > 0)
    }

    private var kakaoSummary: (String, Bool) {
        if store.kakaoState == "forwarded" { return (store.kakaoStateText, store.kakaoPeerConnected) }
        if !store.kakaoOn { return (L("Off"), false) }
        if store.kakaoState != "ready" { return (store.kakaoStateText, false) }
        if store.kakaoRooms.isEmpty { return (L("Allowed"), true) }
        let shown = store.kakaoRooms.filter { $0.shown }.count
        return (String(format: L("%d of %d rooms"), shown, store.kakaoRooms.count), shown > 0)
    }

    private var awakeSummary: (String, Bool) {
        if !store.awakeReady { return (L("Not set up"), false) }
        if !store.awakeAIOn { return (L("Off"), false) }
        if store.awakeOn { return (store.awakeStatus, true) }
        return (L("Allowed"), true)
    }

    private var transcribeSummary: (String, Bool) {
        if !store.transcriptBlocked.isEmpty { return (L("Folder blocked"), false) }
        if !store.transcriptOn { return (L("Off"), false) }
        if store.transcriptMissing { return (L("Folder not found"), false) }
        if store.transcriptCount > 0 {
            let text = store.transcriptCount == 1
                ? L("1 transcript")
                : String(format: L("%ld transcripts"), store.transcriptCount)
            return (text, true)
        }
        let ready = Transcriber.shared.setUp || API.preview
        return ready ? (L("Allowed"), true) : (L("Not set up"), false)
    }

    var body: some View {
        let foldersInfo = foldersSummary
        let calInfo = calendarSummary
        let mailInfo = mailSummary
        let messagesInfo = messagesSummary
        let kakaoInfo = kakaoSummary
        let awakeInfo = awakeSummary
        let transcribeInfo = transcribeSummary

        SettingsPage {
            SettingsCard(title: L("Connected apps")) {
                appRow(L("Claude desktop"), store.claude, "claude", nextStep: L("reopen Claude"))
                Divider()
                appRow("Codex (GPT)", store.codex, "codex", nextStep: L("restart Codex"), available: store.codexAvailable)
                Divider()
                appRow("Claude Code", store.claudeCode, "claude_code", nextStep: L("start a new session"), available: store.claudeCodeAvailable)
                Divider()
                appRow("AI Illuminati", store.illuminati, "illuminati", nextStep: L("enable in AI Illuminati"), available: store.illuminatiAvailable)
                ForEach(store.connections.filter { $0.app == "other" }) { c in
                    Divider()
                    connectionRow(c.name, colorKey: c.id, status: "on", connection: c,
                                  pending: L("Not used yet · paste into the app’s MCP settings"), button: L("Disconnect")) {
                        store.forgetConnection(c)
                    }
                    if c.limitsKept { oldLimitsRow(c) }
                }
                Divider()
                SettingsRow(title: L("Other app")) {
                    SettingsAction(title: L("Connect another app…")) { store.connectOther() }.fixedSize()
                        .help(L("For an app that is not listed: makes a key just for it and shows what to paste into its MCP settings. Disconnect here stops it."))
                }
                SettingsNote(text: store.aiNotice.isEmpty ? L("Which AI may use which tool is set in each connected app. Disconnect stops that app from its next request.") : store.aiNotice, lines: 3)
                    .help(L("Click the color dot beside an app to change the color of Youngil’s cap or the Classic ring in the menu bar."))
            }

            SettingsCard(title: L("AI access")) {
                AIFeatureRow(
                    title: L("Shared folders"),
                    subtitle: foldersInfo.0,
                    ok: foldersInfo.1,
                    switchTitle: L("Shared folders") + " · " + L("AI access"),
                    isOn: Binding(get: { store.folderOn }, set: { store.setFolderAccess($0) }),
                    switchHelp: L("Off: no AI can read shared folders. Your choices below are kept for when you turn it back on."),
                    active: store.activeAIDetail == .sharedFolders
                ) { store.openAIDetail?(.sharedFolders) }
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 2)
                    .opacity(store.folderDropping ? 1 : 0))
                .onDrop(of: [UTType.fileURL], isTargeted: $store.folderDropping) { providers in
                    droppedURLs(providers) { store.addFolders($0) }
                }
                Divider()
                AIFeatureRow(
                    title: L("Calendar"),
                    subtitle: calInfo.0,
                    ok: calInfo.1,
                    switchTitle: L("Calendar") + " · " + L("AI access"),
                    isOn: Binding(get: { store.calOn }, set: { store.setCalendar(["on": $0]) }),
                    switchHelp: L("Off: no AI can read or change the calendar. Your choices below are kept for when you turn it back on."),
                    active: store.activeAIDetail == .calendar
                ) { store.openAIDetail?(.calendar) }
                Divider()
                AIFeatureRow(
                    title: L("Mail"),
                    subtitle: mailInfo.0,
                    ok: mailInfo.1,
                    switchTitle: L("Mail") + " · " + L("AI access"),
                    isOn: Binding(get: { store.mailOn }, set: { store.setMail(["on": $0]) }),
                    switchHelp: L("Off: no AI can read mail. Your choices below are kept for when you turn it back on."),
                    active: store.activeAIDetail == .mail
                ) { store.openAIDetail?(.mail) }
                Divider()
                AIFeatureRow(
                    title: L("Messages"),
                    subtitle: messagesInfo.0,
                    ok: messagesInfo.1,
                    switchTitle: L("Messages") + " · " + L("AI access"),
                    isOn: Binding(get: { store.messagesOn }, set: { store.setMessages(["on": $0]) }),
                    switchHelp: L("Off: no AI can read messages. Your choices below are kept for when you turn it back on."),
                    active: store.activeAIDetail == .messages
                ) { store.openAIDetail?(.messages) }
                Divider()
                AIFeatureRow(
                    title: L("KakaoTalk"),
                    subtitle: kakaoInfo.0,
                    ok: kakaoInfo.1,
                    switchTitle: L("KakaoTalk") + " · " + L("AI access"),
                    isOn: store.kakaoState == "forwarded" ? nil : Binding(get: { store.kakaoOn }, set: { store.setKakao(["on": $0]) }),
                    switchHelp: L("Off: no AI can read KakaoTalk. Your choices below are kept for when you turn it back on."),
                    active: store.activeAIDetail == .kakaoTalk
                ) { store.openAIDetail?(.kakaoTalk) }
                Divider()
                AIFeatureRow(
                    title: "WhatsApp",
                    subtitle: whatsApp.summary.0,
                    ok: whatsApp.summary.1,
                    switchTitle: "WhatsApp · " + L("AI access"),
                    isOn: Binding(get: { whatsApp.on }, set: { whatsApp.set(["on": $0]) }),
                    switchHelp: L("Off: no AI can read WhatsApp. Your choices below are kept for when you turn it back on."),
                    active: store.activeAIDetail == .whatsApp
                ) { store.openAIDetail?(.whatsApp) }
                if store.awakeSupported {
                    Divider()
                    AIFeatureRow(
                        title: L("Keep awake"),
                        subtitle: awakeInfo.0,
                        ok: awakeInfo.1,
                        switchTitle: L("Keep awake") + " · " + L("AI access"),
                        isOn: Binding(
                            get: { store.awakeReady && store.awakeAIOn },
                            set: { on in
                                if store.awakeReady { store.setAwakeAI(on) }
                                else { store.openAIDetail?(.keepAwake) }
                            }
                        ),
                        switchHelp: L("Off: no AI or Claude Code hook can keep the Mac awake. Manual keep awake from the menu and Terminal still works."),
                        active: store.activeAIDetail == .keepAwake
                    ) { store.openAIDetail?(.keepAwake) }
                }
                if Transcriber.shared.supported || API.preview {
                    Divider()
                    AIFeatureRow(
                        title: L("Transcribe"),
                        subtitle: transcribeInfo.0,
                        ok: transcribeInfo.1,
                        switchTitle: L("Transcribe") + " · " + L("AI access"),
                        isOn: Binding(get: { store.transcriptOn }, set: { store.setTranscripts(["on": $0]) }),
                        switchHelp: L("Off: no AI can read saved transcripts. Your choices below are kept for when you turn it back on."),
                        active: store.activeAIDetail == .transcribe
                    ) { store.openAIDetail?(.transcribe) }
                }
                SettingsNote(text: L("Turn AI access on or off here (the same for every connected app), or click ⋯ for item settings."), lines: 2)
            }
        }
        .onAppear { store.loadCalendar(); store.loadMail(); store.loadMessages(); whatsApp.load(); store.loadKakao(); store.loadFolders(); store.loadTranscripts() }
    }
}

// MARK: - Board details window: connection, screen light, photos, firmware

struct BoardDetails: View {
    // No @State: the Command Line Tools have no SwiftUI macro plugin, and the newest SDK
    // resolves @State to a macro. View state lives in the store instead.
    @ObservedObject var store: SettingsStore

    var hours: [(String, Int)] { (0..<24).map { (String(format: L("%d:00"), $0), $0) } }

    func lightBind<T>(_ path: ReferenceWritableKeyPath<SettingsStore, T>) -> Binding<T> {
        store.lightBinding(path)
    }

    var body: some View {
        SettingsPage {
            SettingsCard(title: L("Connection")) {
                SettingsRow(title: L("Status")) {
                    SettingsStatus(text: store.boardStatus, ok: store.connected)
                    if !store.connected && !store.ports.isEmpty {
                        SettingsAction(title: L("Reconnect")) { store.reconnect() }.fixedSize()
                    }
                }
                if store.connected {
                    Divider()
                    SettingsRow(title: L("Port")) {
                        Text(store.port).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    Divider()
                    SettingsRow(title: L("Touch")) {
                        SettingsStatus(text: store.touch > 0 ? L("Swipe left or right") : L("No touch panel"), ok: store.touch > 0)
                            .help(L("Swipe on the board to go face → campfire → clock → face (the other way swiping right)."))
                    }
                }
                Divider()
                SettingsRow(title: L("Streaming")) {
                    SettingsAction(title: L("Test…")) { store.openStream?() }
                        .help(L("Draw on this Mac and see it on the board as you move the mouse."))
                }
                if !store.message.isEmpty {
                    SettingsNote(text: store.message, lines: 3).textSelection(.enabled)
                }
            }

            SettingsCard(title: L("Screen light")) {
                SettingsRow(title: L("Brightness")) {
                    SettingsMenu(options: stride(from: 10, through: 100, by: 10).map { ("\($0)%", $0) },
                                 selection: lightBind(\.lightBright))
                }
                Divider()
                SettingsRow(title: L("Off when asleep")) {
                    SettingsSwitch(title: L("Off when asleep"), isOn: lightBind(\.lightOffSleeping))
                        .help(L("The screen goes dark while the sleeping face shows (screen saver)."))
                }
                Divider()
                SettingsRow(title: L("Off at night")) {
                    SettingsSwitch(title: L("Off at night"), isOn: lightBind(\.lightNight))
                }
                if store.lightNight {
                    Divider()
                    SettingsRow(title: L("Night")) {
                        SettingsMenu(options: hours, selection: lightBind(\.lightFrom))
                        Text("–").foregroundStyle(.secondary)
                        SettingsMenu(options: hours, selection: lightBind(\.lightTo))
                    }
                }
                SettingsNote(text: L("A touch lights a dark screen for 30 s; a timer alarm lights it too."), lines: 2)
                    .help(L("Needs the BLK wire on D0. The night hours use the board's clock, set by the Mac."))
            }
            .disabled(!store.connected)

            SettingsCard(title: L("Photos on the board") + "  \(store.photos.count)/10") {
                if !store.connected {
                    SettingsNote(text: L("They show up here when a board is connected."), lines: 2).padding(.top, 8)
                } else if store.photos.isEmpty {
                    SettingsNote(text: L("None yet. Click a photo in the library below to send it to the board."), lines: 2).padding(.top, 8)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(store.photos, id: \.self) { id in boardThumb(id) }
                        }
                        .padding(8)
                    }
                }
            }

            SettingsCard(title: L("Photo library") + "  " + String(format: L("%d photos"), store.library.count)) {
                SettingsRow(title: L("Add")) {
                    SettingsAction(title: L("Add photos…")) { store.choosePictures() }
                    SettingsAction(title: L("Show in Finder")) { store.openLibraryFolder() }
                }
                Divider()
                ZStack {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 60, maximum: 80), spacing: 8)], spacing: 8) {
                        ForEach(store.library) { item in libraryThumb(item) }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, minHeight: 80, alignment: .top)
                    if store.library.isEmpty || store.dropping {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [5]))
                            .foregroundStyle(store.dropping ? Color.accentColor : Color.secondary.opacity(0.5))
                            .overlay(Text(L("Drop pictures here")).foregroundStyle(.secondary))
                            .background(store.dropping ? Color.accentColor.opacity(0.08) : Color.clear)
                            .padding(8)
                    }
                }
                // Files from Finder, and pictures from the Photos app or a screenshot thumbnail.
                .onDrop(of: [UTType.fileURL, UTType.image, UTType.item], isTargeted: $store.dropping) { providers in
                    store.notice = L("Adding to the library…")
                    PictureDrop.receive(providers) { urls, folder in
                        store.addPictures(urls)   // reads the files right away
                        if let folder = folder { try? FileManager.default.removeItem(at: folder) }
                    }
                    return true
                }
                SettingsNote(text: store.notice.isEmpty ? L("Click a photo to show it on the board. Right-click to delete.") : store.notice, lines: 2)
            }

            SettingsCard(title: L("Firmware")) {
                SettingsRow(title: L("Update")) {
                    SettingsAction(title: L("Update firmware")) { store.updateFirmware() }
                        .disabled(store.ports.isEmpty || store.firmwareBusy || store.flashing)
                    if store.firmwareBusy || store.flashing {
                        ProgressView().controlSize(.small)
                    }
                }
                if !store.firmwareLog.isEmpty {
                    ScrollView {
                        Text(store.firmwareLog)
                            .font(.system(size: 10, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 120)
                    .padding(.horizontal, 10)
                }
                SettingsNote(text: L("Needs Arduino IDE 2. The first time takes 1–2 minutes."), lines: 2)
                    .help(L("Compiles firmware/ESP32_Display from the project and uploads it to the board. Needs Arduino IDE 2 in Applications; the first time takes 1–2 minutes."))
            }
        }
    }

    func boardThumb(_ id: Int) -> some View {
        Button { store.showBoardPhoto(id) } label: {
            ZStack {
                Color.black
                if let image = store.boardThumbs[id] {
                    Image(nsImage: image).resizable().scaledToFill()
                }
            }
            .frame(width: 48, height: 48)
            .clipShape(Circle())
            .overlay(Circle().stroke(id == store.currentPhoto ? Color.accentColor : Color.clear, lineWidth: 2.5))
        }
        .buttonStyle(.plain)
        .help(L("Show this photo"))
        .contextMenu {
            Button(L("Show on the board")) { store.showBoardPhoto(id) }
            Button(L("Delete from the board")) { store.deleteBoardPhoto(id) }
        }
    }

    func libraryThumb(_ item: LibraryItem) -> some View {
        Button { store.sendToBoard(item) } label: {
            ZStack {
                Color.black
                if let image = store.thumbs[item.id] {
                    Image(nsImage: image).resizable().scaledToFill()
                }
                if store.sending == item.id {
                    Color.black.opacity(0.5)
                    ProgressView().controlSize(.small)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(item.name)
        .contextMenu {
            Button(L("Show on the board")) { store.sendToBoard(item) }
            Button(L("Remove from the library")) { store.deleteFromLibrary(item) }
        }
    }
}

// MARK: - AI details window: roomy per-feature settings

func nameLabel(_ title: String, _ detail: String) -> some View {
    VStack(alignment: .leading, spacing: 0) {
        Text(title).lineLimit(1)
        if !detail.isEmpty { Text(detail).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
    }.frame(maxWidth: .infinity, alignment: .leading)
}

/// The file URLs in a drop, on the main thread.
func droppedURLs(_ providers: [NSItemProvider], _ done: @escaping ([URL]) -> Void) -> Bool {
    var urls: [URL] = []
    let group = DispatchGroup()
    for provider in providers {
        group.enter()
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            if let url = url { DispatchQueue.main.async { urls.append(url) } }
            group.leave()
        }
    }
    group.notify(queue: .main) { done(urls) }
    return true
}

func accessStatusRow(_ text: String, ok: Bool, busy: Bool = false, button: String?,
                             title: String = L("Access"), _ action: @escaping () -> Void) -> some View {
    SettingsRow(title: title) {
        SettingsStatus(text: text, ok: ok)
        if busy {
            ProgressView().controlSize(.small)
        } else if let button = button {
            SettingsAction(title: button, action: action).fixedSize()
        }
    }
}

struct AIDetailWindowView: View {
    @ObservedObject var store: SettingsStore

    var body: some View {
        Group {
            switch store.activeAIDetail ?? .sharedFolders {
            case .sharedFolders: SharedFoldersDetailView(store: store)
            case .calendar: CalendarDetailView(store: store)
            case .mail: MailDetailView(store: store)
            case .messages: MessagesDetailView(store: store)
            case .whatsApp: WhatsAppDetailView()
            case .kakaoTalk: KakaoDetailView(store: store)
            case .keepAwake: KeepAwakeDetailView(store: store)
            case .transcribe: TranscribeDetailView(store: store)
            }
        }
        .environment(\.settingsLabelWidth, 118)
        .frame(minWidth: 400, minHeight: 380)
    }
}

struct SharedFoldersDetailView: View {
    @ObservedObject var store: SettingsStore

    var body: some View {
        SettingsPage {
            SettingsCard(title: L("AI access")) {
                SettingsRow(title: L("AI access")) {
                    SettingsSwitch(title: L("AI access"), isOn: Binding(get: { store.folderOn }, set: { store.setFolderAccess($0) }))
                        .help(L("Off: no AI can read shared folders. Your choices below are kept for when you turn it back on."))
                }
                SettingsNote(text: L("Read only. Drop folders below. Hidden and secret files are never shown."), lines: 2)
                    .help(L("Folders you share here can be listed, searched and read from Claude desktop, Claude Code and Codex on this Mac, in the connected AI apps. Nothing is changed or deleted. Hidden files, keys and .env files are never shown, and paths cannot leave the folder. File text sent to an AI becomes part of that conversation."))
            }

            SettingsCard(title: L("Shared folders")) {
                if store.folders.isEmpty {
                    Text(L("No folders yet. Add one, or drop folders here."))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 64)
                        .padding(.horizontal, 10)
                } else {
                    ForEach(store.folders) { folder in
                        folderRow(folder)
                        Divider()
                    }
                }
                HStack {
                    SettingsAction(title: L("Add folder…")) { store.chooseFolders() }
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                if !store.folderNotice.isEmpty {
                    SettingsNote(text: store.folderNotice, lines: 3)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 2)
                .opacity(store.folderDropping ? 1 : 0))
            .onDrop(of: [UTType.fileURL], isTargeted: $store.folderDropping) { providers in
                droppedURLs(providers) { store.addFolders($0) }
            }
        }
    }

    private func folderRow(_ folder: SharedFolder) -> some View {
        HStack(spacing: 8) {
            if folder.missing {
                Image(systemName: "questionmark.folder").foregroundStyle(.secondary).frame(width: 18)
            } else {
                Image(nsImage: NSWorkspace.shared.icon(for: .folder)).resizable().frame(width: 18, height: 18)
            }
            nameLabel(folder.name, folder.missing ? L("Not found: moved or deleted?")
                      : (folder.last.isEmpty ? folder.shortPath : folder.last))
                .help(folder.path)
                .opacity(folder.on || folder.missing ? 1 : 0.5)
            if folder.missing {
                SettingsAction(title: L("Locate…")) { store.locateFolder(folder) }.frame(width: 80)
            } else {
                Toggle(L("Share"), isOn: Binding(get: { folder.on }, set: { store.setFolderOn(folder, $0) }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                    .help(L("Off: paused, the AIs cannot read it until you turn it on again"))
            }
            Button { store.removeFolder(folder) } label: {
                Image(systemName: "minus.circle").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(L("Stop sharing (the folder itself is not touched)"))
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .frame(minHeight: 40)
    }
}

struct CalendarDetailView: View {
    @ObservedObject var store: SettingsStore

    private var calendarButton: String? {
        let a = store.calAccess
        if a == "full" || a == "" || a == "unavailable" { return nil }
        return a == "notDetermined" ? L("Allow…") : L("Open System Settings")
    }

    var body: some View {
        SettingsPage {
            SettingsCard(title: L("AI access")) {
                accessStatusRow(store.calAccessText, ok: store.calAccess == "full", button: calendarButton) {
                    store.requestCalendarAccess()
                }
                Divider()
                SettingsRow(title: L("AI access")) {
                    SettingsSwitch(title: L("AI access"), isOn: Binding(get: { store.calOn }, set: { store.setCalendar(["on": $0]) }))
                        .help(L("Off: no AI can read or change the calendar. Your choices below are kept for when you turn it back on."))
                }
                if store.calOn {
                    Divider()
                    SettingsRow(title: L("Changes")) {
                        SettingsSwitch(title: L("AI may change events"), isOn: Binding(get: { store.calWrite }, set: { store.setCalendar(["write": $0]) }))
                            .help(L("On: AIs may add events, and change or delete events they added through AI Face. Off: the change tools are not offered at all."))
                    }
                    Divider()
                    SettingsRow(title: L("Details")) {
                        Toggle(L("Notes and attendees"), isOn: Binding(get: { store.calDetails }, set: { store.setCalendar(["details": $0]) }))
                            .toggleStyle(.checkbox)
                            .help(L("Include notes and attendees"))
                    }
                    Divider()
                    SettingsRow(title: L("Ask first")) {
                        SettingsSwitch(title: L("Ask me before every change"), isOn: Binding(get: { store.calConfirm }, set: { store.setCalendar(["confirm": $0]) }))
                            .help(L("Ask me before every change"))
                    }
                }
                SettingsNote(text: L("AIs change or delete only events they added. Every change can be undone."), lines: 3)
                    .help(L("Connected AI apps see the calendars you leave on: titles, times and places; notes and attendees only if you turn them on. After a change, quit that AI app (⌘Q) and open it again.")
                          + "\n\n" + L("AIs may add events to the calendars turned on here, and change or delete only events they added through AI Face; never anyone else's. With asking on, each change waits for your OK in a window. No invitations are sent."))
            }

            if store.calOn {
                SettingsCard(title: L("Calendars")) {
                    if store.calendars.isEmpty {
                        SettingsNote(text: L("No calendars available."), lines: 2).padding(.top, 8)
                    } else {
                        HStack(spacing: 0) {
                            Spacer()
                            Text(L("Read")).frame(width: 48)
                            Text(L("Change")).frame(width: 54)
                        }
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 4)
                        Divider()
                        ForEach(store.calendars) { cal in
                            HStack(spacing: 0) {
                                nameLabel(cal.title, cal.account)
                                Toggle(L("Read"), isOn: Binding(get: { cal.shown }, set: { store.setCalendarShown(cal.id, $0) }))
                                    .labelsHidden().frame(width: 48)
                                Group {
                                    if cal.canWrite {
                                        Toggle(L("Change"), isOn: Binding(get: { cal.write }, set: { store.setCalendarWritable(cal.id, $0) }))
                                            .labelsHidden()
                                    } else {
                                        Text("–").foregroundStyle(.tertiary)
                                    }
                                }.frame(width: 54)
                            }
                            .toggleStyle(.checkbox)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 36)
                            if cal.id != store.calendars.last?.id { Divider() }
                        }
                    }
                }
            }

            if !store.calChanges.isEmpty {
                SettingsCard(title: L("Recent changes")) {
                    ForEach(store.calChanges) { change in
                        HStack(spacing: 8) {
                            Text(change.text).font(.system(size: 11)).lineLimit(2)
                                .foregroundStyle(change.undone ? Color.secondary : Color.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .help(change.text)
                            if change.undone {
                                Text(L("Undone")).font(.system(size: 11)).foregroundStyle(.secondary)
                            } else {
                                SettingsAction(title: L("Undo")) { store.undoCalendarChange(change.n) }.frame(width: 64)
                            }
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .frame(minHeight: 40)
                        if change.id != store.calChanges.last?.id { Divider() }
                    }
                }
            }
        }
    }
}

struct MailDetailView: View {
    @ObservedObject var store: SettingsStore

    private var mailButton: String? {
        let a = store.mailAccess
        if a == "allowed" || a == "" || a == "unavailable" { return nil }
        return a == "denied" ? L("Open System Settings") : L("Allow…")
    }

    var body: some View {
        SettingsPage {
            SettingsCard(title: L("AI access")) {
                accessStatusRow(store.mailAccessText, ok: store.mailAccess == "allowed", busy: store.mailAsking,
                                button: mailButton) { store.requestMailAccess() }
                Divider()
                SettingsRow(title: L("AI access")) {
                    SettingsSwitch(title: L("AI access"), isOn: Binding(get: { store.mailOn }, set: { store.setMail(["on": $0]) }))
                        .help(L("Off: no AI can read mail. Your choices below are kept for when you turn it back on."))
                }
                if store.mailOn {
                    Divider()
                    SettingsRow(title: L("Links")) {
                        Toggle(L("Hide links and codes"), isOn: Binding(get: { store.mailHideLinks }, set: { store.setMail(["hide_links": $0]) }))
                            .toggleStyle(.checkbox)
                    }
                    Divider()
                    SettingsRow(title: L("Mailboxes")) {
                        Toggle(L("Read all mailboxes"), isOn: Binding(get: { store.mailAll }, set: { store.setMail(["all_mailboxes": $0]) }))
                            .toggleStyle(.checkbox)
                            .help(L("Off: only the inboxes. On: also Sent, Drafts, Archive, Junk, Trash and your folders. AIs still read the inbox unless they ask for another mailbox; the other mailboxes take longer to read."))
                    }
                }
                SettingsNote(text: L("Reading never moves, deletes or marks mail as read."), lines: 2)
                    .help(L("AI Face reads the Mail app's inboxes, and the other mailboxes when you turn that on. Reading never moves or deletes mail and does not mark it as read. Writing and organizing have their own switches below.")
                          + "\n\n" + L("Connected AI apps can read the accounts you leave on. With links and codes hidden, a link shows only its site and sign-in codes and passwords are left out. After a change, quit that AI app (⌘Q) and open it again."))
            }

            if store.mailOn {
                SettingsCard(title: L("Writing mail")) {
                    SettingsRow(title: L("AI may write")) {
                        Picker(L("AI may write"), selection: Binding(get: { store.mailSend }, set: { store.setMail(["send": $0]) })) {
                            Text(L("Off")).tag("off")
                            Text(L("Drafts only")).tag("compose")
                            Text(L("Send")).tag("send")
                        }.labelsHidden()
                    }
                    if store.mailSend == "send" {
                        Divider()
                        SettingsRow(title: L("Ask in AI Face")) {
                            SettingsSwitch(title: L("Ask in AI Face"), isOn: Binding(get: { store.mailSendConfirm }, set: { store.setMail(["send_confirm": $0]) }))
                                .help(L("Also asks you in AI Face before each send (45 s to answer). Your AI app should ask you first anyway; an app with a short tool time limit may give up while this waits."))
                        }
                        Divider()
                        HStack(spacing: 0) {
                            Text(L("Apps that may send")).frame(maxWidth: .infinity, alignment: .leading)
                            Text(L("Send")).font(.system(size: 10)).foregroundStyle(.secondary).frame(width: 48)
                        }
                        .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 2)
                        if store.connections.isEmpty {
                            SettingsNote(text: L("No connected apps yet."), lines: 1).padding(.bottom, 6)
                        }
                        ForEach(store.connections) { c in
                            HStack(spacing: 0) {
                                nameLabel(c.name, "")
                                Toggle(L("Send"), isOn: Binding(get: { store.mailSendConnections.contains(c.id) },
                                                                set: { store.setMailSendConnection(c.id, $0) }))
                                    .labelsHidden().toggleStyle(.checkbox).frame(width: 48)
                            }
                            .padding(.horizontal, 10)
                            .frame(minHeight: 28)
                        }
                    }
                    SettingsNote(text: store.mailSend == "send"
                                 ? L("Pick the accounts below. Your AI app asks before each send; AI Face allows 10 recipients, no bcc or attachments, 10 an hour.")
                                 : store.mailSend == "compose"
                                 ? L("Mail opens the email in a window; you press Send yourself.")
                                 : L("Off: AIs cannot write mail."), lines: 3)
                        .help(L("Drafts only: Mail opens the email in a compose window and nothing leaves until you press Send. Send: Mail sends at once, only from the accounts you tick under Send and only for the apps you tick here. Whether to ask you before each send is your AI app's rule; AI Face always keeps these limits: at most 10 recipients (to and cc), no bcc, no attachments, plain text, 10 emails an hour and 50 a day, and it checks what Mail is about to send. Every send shows a notification and is listed here."))
                    if !store.mailWritten.isEmpty {
                        Divider()
                        ForEach(store.mailWritten) { e in
                            nameLabel((e.mode == "send" ? "✉︎ " : "✎ ") + e.subject,
                                      e.app + " → " + e.to.joined(separator: ", ") + " · "
                                      + DateFormatter.localizedString(from: Date(timeIntervalSince1970: e.at), dateStyle: .short, timeStyle: .short))
                                .padding(.horizontal, 10).padding(.vertical, 3)
                        }
                    }
                }
            }

            if store.mailOn {
                SettingsCard(title: L("Organizing mail")) {
                    SettingsRow(title: L("AI may organize")) {
                        SettingsSwitch(title: L("AI may organize"), isOn: Binding(get: { store.mailOrganize }, set: { store.setMail(["organize": $0]) }))
                            .help(L("Lets the apps and accounts you tick mark mail read or flagged, move it to another mailbox or label, archive it, or move it to Trash. Never deletes for good."))
                    }
                    if store.mailOrganize {
                        Divider()
                        HStack(spacing: 0) {
                            Text(L("Apps that may organize")).frame(maxWidth: .infinity, alignment: .leading)
                            Text(L("Organize")).font(.system(size: 10)).foregroundStyle(.secondary).frame(width: 48)
                        }
                        .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 2)
                        if store.connections.isEmpty {
                            SettingsNote(text: L("No connected apps yet."), lines: 1).padding(.bottom, 6)
                        }
                        ForEach(store.connections) { c in
                            HStack(spacing: 0) {
                                nameLabel(c.name, "")
                                Toggle(L("Organize"), isOn: Binding(get: { store.mailOrganizeConnections.contains(c.id) },
                                                                    set: { store.setMailOrganizeConnection(c.id, $0) }))
                                    .labelsHidden().toggleStyle(.checkbox).frame(width: 48)
                            }
                            .padding(.horizontal, 10)
                            .frame(minHeight: 28)
                        }
                    }
                    SettingsNote(text: store.mailOrganize
                                 ? L("Pick the accounts below. Your AI app asks before each change; at most 20 emails at a time, 100 an hour. Undo below.")
                                 : L("Off: AIs cannot mark, move or trash mail."), lines: 3)
                        .help(L("AI Face always keeps these limits: only mail the AI listed, at most 20 emails a call, 100 an hour and 300 a day, Trash instead of deleting, every change logged with a notification and undoable here. Gmail: a label is added and the email leaves the inbox; archiving passes through Trash for a moment. Exchange keeps a copy of every email AI Face writes in Drafts; AI Face moves that copy to Deleted Items and lists it here too."))
                    if !store.mailOrganized.isEmpty {
                        Divider()
                        ForEach(store.mailOrganized) { e in
                            HStack(spacing: 6) {
                                nameLabel(mailOrganizedTitle(e),
                                          e.subjects.joined(separator: ", ") + " · "
                                          + DateFormatter.localizedString(from: Date(timeIntervalSince1970: e.at), dateStyle: .short, timeStyle: .short))
                                if e.undone {
                                    Text(L("Undone")).font(.system(size: 10)).foregroundStyle(.secondary).frame(width: 64)
                                } else if e.canUndo {
                                    SettingsAction(title: L("Undo")) { store.undoMailChange(e.id) }.frame(width: 64)
                                }
                            }
                            .padding(.horizontal, 10).padding(.vertical, 3)
                        }
                    }
                }
            }

            if store.mailOn {
                SettingsCard(title: L("Mail accounts")) {
                    if store.mailAccounts.isEmpty {
                        SettingsNote(text: L("Open Mail to see your accounts."), lines: 2).padding(.top, 8)
                    } else {
                        HStack(spacing: 0) {
                            Spacer()
                            Text(L("Read")).frame(width: 48)
                            if store.mailSend == "send" { Text(L("Send")).frame(width: 48) }
                            if store.mailOrganize { Text(L("Organize")).frame(width: 48) }
                        }
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 4)
                        Divider()
                        ForEach(store.mailAccounts) { acct in
                            HStack(spacing: 0) {
                                nameLabel(acct.name, "")
                                Toggle(L("Read"), isOn: Binding(get: { acct.shown }, set: { store.setMailShown(acct.name, $0) }))
                                    .labelsHidden().toggleStyle(.checkbox).frame(width: 48)
                                if store.mailSend == "send" {
                                    Toggle(L("Send"), isOn: Binding(get: { acct.send && acct.shown }, set: { store.setMailSendAccount(acct.name, $0) }))
                                        .labelsHidden().toggleStyle(.checkbox).frame(width: 48).disabled(!acct.shown)
                                }
                                if store.mailOrganize {
                                    Toggle(L("Organize"), isOn: Binding(get: { acct.organize && acct.shown }, set: { store.setMailOrganizeAccount(acct.name, $0) }))
                                        .labelsHidden().toggleStyle(.checkbox).frame(width: 48).disabled(!acct.shown)
                                }
                            }
                            .padding(.horizontal, 10)
                            .frame(minHeight: 32)
                            if acct.id != store.mailAccounts.last?.id { Divider() }
                        }
                    }
                }
            }
        }
    }
}

/// "Codex moved 3 emails to Trash" for a line of the organize log.
func mailOrganizedTitle(_ e: MailOrganized) -> String {
    switch e.op {
    case "mark": return String(format: L("%@ marked %d email(s)"), e.app, e.count)
    case "trash": return String(format: L("%@ moved %d email(s) to Trash"), e.app, e.count)
    case "cleanup": return String(format: L("Leftover draft copy moved to %@"), e.target)
    default: return String(format: L("%@ moved %d email(s) to %@"), e.app, e.count, e.target)
    }
}

struct MessagesDetailView: View {
    @ObservedObject var store: SettingsStore

    private var contactsButton: String? {
        switch store.messagesContacts {
        case "not_determined": return L("Allow…")
        case "denied": return L("Open System Settings")
        default: return nil
        }
    }

    var body: some View {
        SettingsPage {
            SettingsCard(title: L("AI access")) {
                accessStatusRow(store.messagesAccessText, ok: store.messagesAccess == "allowed",
                                button: store.messagesAccess == "denied" ? L("Open System Settings") : nil,
                                title: L("Full Disk Access")) { store.openFullDiskAccess() }
                    .help(L("macOS lets only you give Full Disk Access: System Settings → Privacy & Security → Full Disk Access → AI Face. AI Face checks again when you come back."))
                Divider()
                accessStatusRow(store.messagesContactsText, ok: store.messagesContacts == "allowed", busy: store.messagesAsking,
                                button: contactsButton, title: L("Contacts")) { store.requestMessagesContacts() }
                SettingsNote(text: L("Contacts only turn numbers into names. Phone numbers and email addresses never reach the AIs."), lines: 2)
                Divider()
                SettingsRow(title: L("AI access")) {
                    SettingsSwitch(title: L("AI access"), isOn: Binding(get: { store.messagesOn }, set: { store.setMessages(["on": $0]) }))
                        .help(L("Off: no AI can read messages. Your choices below are kept for when you turn it back on."))
                }
                if store.messagesOn {
                    Divider()
                    SettingsRow(title: L("Codes")) {
                        Toggle(L("Hide codes and links"), isOn: Binding(get: { store.messagesHideCodes }, set: { store.setMessages(["hide_codes": $0]) }))
                            .toggleStyle(.checkbox)
                            .help(L("Sign-in codes and passwords are left out, a link shows only its site, and texts from short-code senders (banks, sign-in codes) are skipped."))
                    }
                    Divider()
                    SettingsRow(title: L("Group chats")) {
                        Toggle(L("Include group chats"), isOn: Binding(get: { store.messagesGroups }, set: { store.setMessages(["show_groups": $0]) }))
                            .toggleStyle(.checkbox)
                    }
                    if !store.messagesLast.isEmpty {
                        Divider()
                        SettingsRow(title: L("Last read")) {
                            Text(store.messagesLast).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                SettingsNote(text: L("Full Disk Access applies to AI Face and everything it runs. Read only: never sends, deletes or marks messages read."), lines: 3)
                    .help(L("Connected AI apps can read the chats you leave on, as names, never numbers. AI Face reads the Messages history on this Mac and never sends, deletes or marks messages as read. After a change, quit that AI app (⌘Q) and open it again."))
            }

            if store.messagesOn && store.messagesAccess == "allowed" {
                SettingsCard(title: L("Recent chats")) {
                    if store.messagesChats.isEmpty {
                        SettingsNote(text: L("No chats in the last 60 days."), lines: 2).padding(.top, 8)
                    } else {
                        HStack(spacing: 0) {
                            Spacer()
                            Text(L("Read")).frame(width: 48)
                        }
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 4)
                        Divider()
                        ForEach(store.messagesChats) { chat in
                            let off = chat.group && !store.messagesGroups
                            HStack(spacing: 0) {
                                nameLabel(chat.name, chat.group ? L("Group chat") : "")
                                Toggle(L("Read"), isOn: Binding(get: { chat.shown }, set: { store.setMessagesShown(chat, $0) }))
                                    .labelsHidden().toggleStyle(.checkbox).frame(width: 48)
                                    .disabled(off)
                            }
                            .padding(.horizontal, 10)
                            .frame(minHeight: 32)
                            .help(off ? L("Group chats are off above.") : chat.name)
                            if chat.id != store.messagesChats.last?.id { Divider() }
                        }
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            store.loadMessages()
        }
    }
}

struct KakaoDetailView: View {
    @ObservedObject var store: SettingsStore
    @ObservedObject var permissions = Permissions.shared

    var body: some View {
        SettingsPage {
            if store.kakaoState == "forwarded" {
                // A Mac set to view mirroring reads nothing itself: the sharing Mac's settings decide.
                SettingsCard(title: L("AI access")) {
                    SettingsRow(title: L("KakaoTalk")) {
                        SettingsStatus(text: store.kakaoStateText, ok: store.kakaoPeerConnected)
                    }
                    if store.kakaoPeerConnected {
                        Divider()
                        SettingsRow(title: L("Can read")) {
                            Text(store.kakaoPeerAIs.isEmpty ? L("No AI")
                                 : store.kakaoPeerAIs.map { ["claude": "Claude", "gpt": "GPT", "other": L("Other app")][$0] ?? $0 }.joined(separator: ", "))
                                .foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    SettingsNote(text: L("This Mac views mirroring: the AIs' KakaoTalk reads go to the sharing Mac, and its settings decide."), lines: 3)
                }
            } else {
                SettingsCard(title: L("AI access")) {
                    if store.kakaoState == "kakao_not_installed" {
                        SettingsNote(text: L("KakaoTalk is not installed on this Mac."), lines: 2).padding(.top, 8)
                        Divider()
                    }
                    accessStatusRow(permissions.accessibility.title, ok: permissions.accessibility == .allowed,
                                    button: permissions.accessibility == .allowed ? nil : L("Allow…"),
                                    title: L("Accessibility")) { permissions.askAccessibility() }
                        .help(Permission.accessibility.info)
                    Divider()
                    SettingsRow(title: L("KakaoTalk")) {
                        SettingsStatus(text: store.kakaoStateText, ok: store.kakaoState == "ready")
                    }
                    Divider()
                    SettingsRow(title: L("AI access")) {
                        SettingsSwitch(title: L("AI access"), isOn: Binding(get: { store.kakaoOn }, set: { store.setKakao(["on": $0]) }))
                            .help(L("Off: no AI can read KakaoTalk. Your choices below are kept for when you turn it back on."))
                    }
                    if store.kakaoOn {
                        Divider()
                        SettingsRow(title: L("Codes")) {
                            Toggle(L("Hide codes and links"), isOn: Binding(get: { store.kakaoHideCodes }, set: { store.setKakao(["hide_codes": $0]) }))
                                .toggleStyle(.checkbox)
                                .help(L("Sign-in codes and passwords are left out and a link shows only its site."))
                        }
                        Divider()
                        SettingsRow(title: L("Group chats")) {
                            Toggle(L("Include group chats"), isOn: Binding(get: { store.kakaoGroups }, set: { store.setKakao(["show_groups": $0]) }))
                                .toggleStyle(.checkbox)
                        }
                        Divider()
                        SettingsRow(title: L("Closed rooms")) {
                            Toggle(L("AI may open closed rooms"), isOn: Binding(get: { store.kakaoOpenClosed }, set: { store.setKakao(["open_closed": $0]) }))
                                .toggleStyle(.checkbox)
                                .help(L("Off: AIs read only rooms whose window is open, plus the room list's previews. On: an AI may open a closed room to read it and closes it again; opening a room can mark its messages read."))
                        }
                        if !store.kakaoLast.isEmpty {
                            Divider()
                            SettingsRow(title: L("Last read")) {
                                Text(store.kakaoLast).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                    SettingsNote(text: L("Read only: never sends, deletes or marks messages read. Accessibility lets AI Face read KakaoTalk's screen."), lines: 3)
                        .help(L("Connected AI apps can read the rooms you leave on. AI Face reads what KakaoTalk shows through Accessibility; it never opens KakaoTalk's data files. After a change, quit that AI app (⌘Q) and open it again."))
                }

                if store.kakaoOn && store.kakaoState == "ready" {
                    SettingsCard(title: L("Rooms")) {
                        if store.kakaoRooms.isEmpty {
                            SettingsNote(text: L("Reading the room list…"), lines: 2).padding(.top, 8)
                        } else {
                            SettingsRow(title: L("New rooms"), info: L("On: a room that appears later can be read by the AIs until you turn it off below. Off: it stays closed to the AIs until you turn it on below.")) {
                                Toggle(L("Read by AIs"), isOn: Binding(get: { store.kakaoNewRooms }, set: { store.setKakaoNewRooms($0) }))
                                    .toggleStyle(.checkbox)
                            }
                            Divider()
                            HStack(spacing: 6) {
                                SettingsAction(title: L("Turn all on")) { store.setKakaoAll(true) }
                                SettingsAction(title: L("Turn all off")) { store.setKakaoAll(false) }
                            }
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .help(store.kakaoGroups ? "" : L("Group chats are off above, so they stay as they are."))
                            Divider()
                            HStack(spacing: 0) {
                                Spacer()
                                Text(L("Read")).frame(width: 48)
                            }
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                            .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 4)
                            Divider()
                            ForEach(store.kakaoRooms) { room in
                                let off = room.group && !store.kakaoGroups
                                HStack(spacing: 0) {
                                    nameLabel(room.name, room.group ? L("Group chat") : "")
                                    Toggle(L("Read"), isOn: Binding(get: { room.shown }, set: { store.setKakaoShown(room, $0) }))
                                        .labelsHidden().toggleStyle(.checkbox).frame(width: 48)
                                        .disabled(off)
                                }
                                .padding(.horizontal, 10)
                                .frame(minHeight: 32)
                                .help(off ? L("Group chats are off above.") : room.name)
                                if room.id != store.kakaoRooms.last?.id { Divider() }
                            }
                        }
                    }
                }
            }
        }
        .onAppear { if !permissions.fixed { permissions.refresh() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !permissions.fixed { permissions.refresh() }
            store.loadKakao()
        }
    }
}

struct KeepAwakeDetailView: View {
    @ObservedObject var store: SettingsStore

    var body: some View {
        SettingsPage {
            SettingsCard(title: L("Keep awake")) {
                accessStatusRow(store.awakeReady ? L("Allowed") : L("Not set up"), ok: store.awakeReady,
                                button: store.awakeReady ? L("Remove…") : L("Set up…"), title: L("Permission")) {
                    store.setUpAwake(remove: store.awakeReady)
                }
                .help(store.awakeReady ? L("Removes the permission and the awake command (in Terminal, with your Mac password).")
                      : L("Asks for your Mac password once, in Terminal, and allows only this one setting."))
                if store.awakeReady {
                    Divider()
                    SettingsRow(title: L("Status")) {
                        SettingsStatus(text: store.awakeStatus, ok: store.awakeOn)
                    }
                    Divider()
                    SettingsRow(title: L("Terminal command")) {
                        if store.awakeCommand {
                            SettingsStatus(text: L("Installed"), ok: true)
                        } else {
                            SettingsAction(title: L("Install…")) { store.setUpAwake() }.fixedSize()
                        }
                    }
                    .help(L("In Terminal, awake COMMAND keeps the Mac awake while COMMAND runs (for example: awake python train.py)."))
                }
                SettingsNote(text: store.awakeNotice.isEmpty
                             ? L("Lid closed, 1–4 hours from the menu. Turns off by itself.") : store.awakeNotice, lines: 3)
                    .help(L("Keeps the MacBook awake even with the lid closed, for 1, 2 or 4 hours (menu → Keep awake). It turns off at the end, at 20% battery, when the Mac gets hot, in Low Power Mode and when AI Face quits. Setting it up asks for your Mac password once, in Terminal, and allows only this one setting."))
            }

            if store.awakeReady {
                SettingsCard(title: L("AI access")) {
                    SettingsRow(title: L("AI access")) {
                        SettingsSwitch(title: L("AI access"), isOn: Binding(get: { store.awakeAIOn }, set: { store.setAwakeAI($0) }))
                            .help(L("Off: no AI or Claude Code hook can keep the Mac awake. Manual keep awake from the menu and Terminal still works."))
                    }
                    if store.awakeAIOn {
                        Divider()
                        SettingsRow(title: "Claude Code") {
                            Toggle(L("While it works"), isOn: Binding(get: { store.hooks == "on" },
                                                                      set: { store.setAI("claude_code_awake", on: $0) }))
                                .toggleStyle(.checkbox)
                                .help(L("Claude Code: keep the Mac awake while it works"))
                        }
                    }
                    SettingsNote(text: L("Manual keep awake (menu bar and Terminal) works even when AI access is off."), lines: 2)
                }
            }
        }
    }
}

struct TranscribeDetailView: View {
    @ObservedObject var store: SettingsStore
    @AppStorage(Transcriber.outputFolderKey) private var transcriptFolderPath = ""
    @AppStorage(Transcriber.engineKey) private var engine = "whisper"

    var body: some View {
        let folder = Transcriber.outputFolder(for: transcriptFolderPath)
        let cohere = engine == "cohere"
        let ready = Transcriber.isSetUp(cohere ? "cohere" : "whisper") || API.preview
        return SettingsPage {
            SettingsCard(title: L("AI access")) {
                SettingsRow(title: L("AI access")) {
                    SettingsSwitch(title: L("AI access"), isOn: Binding(get: { store.transcriptOn }, set: { store.setTranscripts(["on": $0]) }))
                        .help(L("Off: no AI can read saved transcripts. Your choices below are kept for when you turn it back on."))
                }
                if store.transcriptOn {
                    if !store.transcriptLast.isEmpty {
                        Divider()
                        SettingsRow(title: L("Last read")) {
                            Text(store.transcriptLast).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    if !store.transcriptBlocked.isEmpty {
                        SettingsNote(text: store.transcriptBlocked, lines: 3)
                    }
                }
                SettingsNote(text: L("Read only: AIs can list, search and read saved transcripts, but cannot start or control transcription."), lines: 3)
                    .help(L("Connected AI apps can read text transcripts saved in the folder below. AIs never start, stop or change transcription, and hidden or secret files are never shown. After a change, quit that AI app (⌘Q) and open it again."))
            }

            SettingsCard(title: L("Storage")) {
                SettingsRow(title: L("Save transcripts to")) {
                    Text((folder.path as NSString).abbreviatingWithTildeInPath)
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(folder.path)
                }
                Divider()
                SettingsRow(title: L("Folder")) {
                    SettingsAction(title: L("Open")) { Transcriber.shared.openTranscriptFolder() }
                    SettingsAction(title: L("Change…")) { chooseTranscriptFolder(current: folder) }
                    SettingsAction(title: L("Use Default")) {
                        transcriptFolderPath = ""
                        store.setTranscriptFolder("")
                    }
                    .disabled(transcriptFolderPath.isEmpty)
                }
                SettingsNote(text: L("The new folder applies to future transcripts and AI reading."), lines: 2)
            }

            SettingsCard(title: L("Setup & glossary")) {
                SettingsRow(title: L("Model")) {
                    SettingsMenu(options: [("Whisper large-v3-turbo", "whisper"), ("Cohere Transcribe 2", "cohere")],
                                 selection: $engine)
                }
                .help(L("Whisper: about 600 MB, uses the glossary. Cohere Transcribe 2: about 2.3 GB, better with Korean and English mixed in one sentence, no glossary. The choice applies from the next transcription."))
                Divider()
                accessStatusRow(ready ? L("Ready") : L("Not set up"), ok: ready,
                                button: ready ? nil : L("Set Up…"), title: L("Status")) {
                    Transcriber.shared.openSetup()
                }
                Divider()
                SettingsRow(title: L("Glossary")) {
                    Text(cohere ? L("Whisper only") : "glossary.txt").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(Transcriber.glossaryFile.path)
                    SettingsAction(title: L("Open")) { Transcriber.shared.openGlossary() }.fixedSize()
                }
                .help(L("Names and terms Whisper should spell right (one per line)."))
                SettingsNote(text: cohere
                    ? L("Runs locally on this Mac and keeps text only. Each utterance passes through a private temporary file that is deleted right away.")
                    : L("Runs locally on this Mac and keeps text only (no audio files)."), lines: 2)
            }
        }
    }

    private func chooseTranscriptFolder(current: URL) {
        let panel = NSOpenPanel()
        panel.message = L("Choose where new transcripts are saved.")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.fileExists(atPath: current.path)
            ? current : FileManager.default.homeDirectoryForCurrentUser
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let next = folder.path == Transcriber.defaultOutputFolder.path ? "" : folder.path
        transcriptFolderPath = next
        store.setTranscriptFolder(next)
    }
}

// MARK: - History: face changes by day, week, month or year

struct HistoryTab: View {
    @ObservedObject var store: SettingsStore
    @ObservedObject private var colors = AppRingColors.shared

    static let kinds = [(L("Day"), "day"), (L("Week"), "week"), (L("Month"), "month"), (L("Year"), "year")]

    var chartTitle: String {
        switch store.historyKind {
        case "week": return L("Time of day")
        case "month": return L("Changes per day")
        case "year": return L("Changes per month")
        default: return L("Timeline")
        }
    }

    var body: some View {
        SettingsPage {
            SettingsSegments(options: HistoryTab.kinds,
                             selection: Binding(get: { store.historyKind }, set: { store.setHistoryKind($0) }))
            HStack(spacing: 6) {
                Button { store.moveDay(-1) } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.borderless)
                Text(store.historyDayText).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Button { store.moveDay(1) } label: { Image(systemName: "chevron.right") }
                    .buttonStyle(.borderless).disabled(store.isToday)
                Spacer()
                if !store.isToday {
                    SettingsAction(title: L("Today")) { store.goToday() }.fixedSize()
                }
                Text(String(format: L("%@ changes"), compactCount(store.dayTotal))).foregroundStyle(.secondary)
                    .lineLimit(1).layoutPriority(1).help(store.dayTotal.formatted())
            }
            .padding(.horizontal, 2)
            SettingsCard(title: chartTitle) {
                Group {
                    switch store.historyKind {
                    case "week": WeekTimeline(rows: store.periodRows)
                    case "month": BarChart(rows: store.periodRows, apps: store.historyApps, labelEvery: 5)
                    case "year": BarChart(rows: store.periodRows, apps: store.historyApps)
                    default: TimelineStrip(events: store.timeline, day: store.periodBounds.0)
                    }
                }
                .padding(10)
            }
            SettingsCard(title: L("Who chose which faces")) { owners }
            SettingsCard(title: L("Saved history")) {
                SettingsRow(title: L("Delete")) {
                    SettingsAction(title: L("Delete this Mac’s history…")) { store.clearHistory() }
                }
                SettingsNote(text: L("Each face change is saved on this Mac: only the time, who chose it and the mood. No conversation text is saved."), lines: 3)
            }
            SettingsCard(title: L("iCloud Drive sync")) {
                SettingsRow(title: L("Sync history")) {
                    Toggle(L("Sync history"), isOn: Binding(
                        get: { store.historySyncOn }, set: { store.setHistorySync($0) }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                if store.historySyncOn {
                    SettingsRow(title: L("Status")) {
                        Text(store.historySyncText).font(.system(size: 11)).foregroundStyle(.secondary)
                        SettingsAction(title: L("Sync now")) { store.syncHistoryNow() }
                            .disabled(store.historySyncState == "syncing")
                    }
                    if store.historyDevices.count > 1 {
                        SettingsRow(title: L("Devices")) {
                            Picker(L("Devices"), selection: Binding(
                                get: { store.historyDevice }, set: { store.setHistoryDevice($0) })) {
                                Text(L("All devices")).tag("all")
                                Text(L("This Mac")).tag("local")
                                ForEach(Array(store.historyDevices.dropFirst().enumerated()), id: \.offset) { _, device in
                                    Text(device["name"] ?? "Mac").tag(device["id"] ?? "")
                                }
                            }.labelsHidden()
                        }
                    }
                }
                SettingsNote(text: L("When enabled, existing history is copied to iCloud Drive and history from your other Macs is shown together. Turning this off keeps all saved copies."), lines: 4)
            }
        }
    }

    /// One row per AI (and you): how many changes, their mix of emotion groups and top moods.
    var owners: some View {
        VStack(alignment: .leading, spacing: 0) {
            if store.dayTotal == 0 {
                Text(L("Nothing recorded in this period.")).font(.system(size: 11)).foregroundStyle(.secondary)
                    .padding(10)
            } else {
                ForEach(store.historyApps, id: \.self) { app in
                    let s = store.dayStats[app] ?? OwnerStats()
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Circle().fill(colors.historyColor(for: app)).frame(width: 7, height: 7)
                            Text(s.name).lineLimit(1).frame(width: 112, alignment: .leading).help(s.name)
                            CountText(count: s.count)
                            GroupBar(groups: s.groups, total: s.count)
                        }
                        Text(s.top.joined(separator: " · ")).font(.system(size: 10)).foregroundStyle(.secondary)
                            .lineLimit(1).padding(.leading, 13)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    Divider()
                }
                Legend(shown: Set(store.dayStats.values.flatMap { $0.groups.keys }))
                    .padding(10)
            }
        }
    }
}
