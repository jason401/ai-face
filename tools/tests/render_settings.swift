import Cocoa
import SwiftUI

// Render settings tabs with fixture data to PNGs. No server, board, Calendar, Mail or Messages access.
@main struct SettingsPreview {
    static func main() throws {
        precondition(API.preview, "Render only with AIFACE_PREVIEW=1")
        guard let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] else {
            fatalError("Preview requires an isolated home")
        }
        precondition(FileManager.default.homeDirectoryForCurrentUser.path == home)
        UserDefaults.standard.register(defaults: [YoungilPreference.key: YoungilPreference.youngil])
        let key = FacePanel.hoverKey
        let before = UserDefaults.standard.object(forKey: key) as? Bool
        let probe = SettingsStore()
        probe.folderShelfHover = false
        precondition((UserDefaults.standard.object(forKey: key) as? Bool) == before,
                     "Preview must not persist fixture values")
        API.shared.base = URL(string: "http://127.0.0.1:1")
        API.shared.token = "preview-fixture"
        precondition(!API.shared.ready && API.shared.url("api") == nil,
                     "Preview must never contact the app server")
        let now = Date(timeIntervalSince1970: 100)
        let progress = UpdateProgress(["stage": "install", "started": 90,
            "waiting": true, "prepared": true, "retry_at": 110])!
        precondition(progress.stage == 3 && progress.summary(at: now).contains("10"))
        precondition(progress.summary(at: now.addingTimeInterval(3)).contains("7"))
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let output = URL(fileURLWithPath: CommandLine.arguments[1])
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let store = SettingsStore()
        store.version = "2.1.0 (3613ce9)"
        store.weatherLocation = ["name": "Example City", "timezone": "America/Los_Angeles"]
        store.weatherDetail = L("Current model estimate") + " · " + L("Rain") + " · 2026-11-04T18:00:00-08:00"
        store.loginItem = true
        store.awakeSupported = true
        store.awakeReady = true
        store.awakeCommand = true
        store.updateText = String(format: L("New version available (%@)"), "90a4d6e") + "\nNew build\n" + String(format: L("Last checked %@"), "Oct 28, 11:13")
        store.updateAvailable = true
        store.connections.append(AIConnection(id: "k6", app: "illuminati", name: "AI Illuminati",
                                              used: Date().timeIntervalSince1970 - 600, limits: [], limitsKept: false))
        store.saverType = "slideshow"
        store.claude = "on"; store.claudeCode = "on"; store.claudeCodeAvailable = true; store.codexAvailable = true
        store.hooks = "on"
        store.calAccess = "full"; store.calWriteClaude = true
        store.calendars = [CalendarItem(id: "1", title: "Home", account: "iCloud", shown: true, canWrite: true, write: true),
                           CalendarItem(id: "2", title: "Work", account: "Google", shown: true, canWrite: true),
                           CalendarItem(id: "3", title: "Holidays", account: "Subscribed", shown: false)]
        store.calChanges = [CalendarChange(n: 1, text: "Added “Coffee with Min” Oct 29 9:00", undone: false),
                            CalendarChange(n: 2, text: "Moved “Dentist” to Nov 2 15:00", undone: true)]
        store.mailAccess = "allowed"
        store.mailAccounts = [MailAccount(name: "iCloud", shown: true), MailAccount(name: "Gmail", shown: false)]
        store.messagesAccess = "allowed"; store.messagesContacts = "not_determined"; store.messagesGroups = false
        Permissions.shared.fixed = true
        Permissions.shared.screen = .allowed; Permissions.shared.microphone = .notAsked
        Permissions.shared.accessibility = .allowed
        store.messagesChats = [MessagesChat(id: "c12", name: "Min Kim", group: false, shown: true),
                               MessagesChat(id: "c7", name: "Unknown number (…1234)", group: false, shown: false),
                               MessagesChat(id: "c31", name: "Lab group, Min Kim, Alex Park and 3 more", group: true, shown: false),
                               MessagesChat(id: "c5", name: "Mom", group: false, shown: true)]
        store.messagesHidden = [7]
        store.messagesLast = "Read by Claude · 3 min ago"
        store.folders = [SharedFolder(id: "f1", name: "Papers", path: "/Users/example/Documents/Papers", last: "Read by Claude · 5 min ago"),
                         SharedFolder(id: "f2", name: "Lab data", path: "/Users/example/Documents/Lab data", on: false),
                         SharedFolder(id: "f3", name: "Old notes", path: "/Volumes/Backup/Old notes", missing: true)]
        store.transcriptCount = 4
        store.transcriptLast = "Read by Claude · 12 min ago"
        store.serverPath = "/Users/me/Library/Application Support/AI Face/ai_face_mcp.py"
        store.lightNight = true; store.lightOffSleeping = true; store.lightBright = 70; store.lightFrom = 23; store.lightTo = 7
        store.connected = true; store.port = "/dev/cu.usbmodem14101"; store.ports = ["/dev/cu.usbmodem14101"]
        store.photos = [1, 2, 3]; store.currentPhoto = 2
        store.library = (1...7).map { LibraryItem(name: "photo\($0).jpg", mtime: $0) }
        let base = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        func tl(_ n: Int, _ day: Double) -> [[String: Any]] {
            (0..<n).map { ["t": day + Double(30000 + $0 * 1700), "owner": $0 % 3 == 0 ? "claude" : $0 % 3 == 1 ? "gpt" : "other", "name": "Happy"] }
        }
        func counts(_ i: Int) -> [String: Any] { ["claude": (i * 7) % 11, "gpt": (i * 5) % 9, "other": (i * 3) % 5, "user": i % 4 == 0 ? 2 : 0] }
        let owners: [String: Any] = [
            "claude": ["count": 14, "top": [["name": "Focused", "count": 3], ["name": "Proud", "count": 3], ["name": "Thinking", "count": 3]],
                       "groups": ["work": 8, "joy": 5, "oops": 1]],
            "gpt": ["count": 11, "top": [["name": "Happy", "count": 3], ["name": "Talking", "count": 3]], "groups": ["joy": 6, "work": 4, "wonder": 1]],
            "other": ["count": 6, "top": [["name": "Curious", "count": 2]], "groups": ["wonder": 4, "joy": 2]]]
        let periods: [String: [String: Any]] = [
            "day": ["kind": "day", "total": 25, "owners": owners, "timeline": tl(18, base), "rows": []],
            "week": ["kind": "week", "total": 25, "owners": owners, "timeline": [], "rows": (0..<7).map { i -> [String: Any] in
                let day = Date(timeIntervalSince1970: base - Double((6 - i) * 86400))
                return ["day": SettingsStore.dayFormat.string(from: day), "timeline": tl(i * 3 % 8, day.timeIntervalSince1970)] }],
            "month": ["kind": "month", "total": 25, "owners": owners, "timeline": [], "rows": (1...31).map { i -> [String: Any] in
                var r = counts(i); r["day"] = String(format: "2026-10-%02d", i); return r }],
            "year": ["kind": "year", "total": 25, "owners": owners, "timeline": [], "rows": (1...12).map { i -> [String: Any] in
                var r = counts(i); r["day"] = String(format: "2026-%02d", i); return r }]]
        func history(_ kind: String) -> AnyView {
            store.historyKind = kind
            store.applyHistory(periods[kind] ?? [:])
            return AnyView(HistoryTab(store: store))
        }
        let weatherStore = SettingsStore()
        weatherStore.weatherLocation = store.weatherLocation
        weatherStore.weatherMode = "date"
        weatherStore.weatherHour = 20
        weatherStore.weatherDate = SettingsStore.weatherDateFormat.date(from: "2026-10-20")!
        weatherStore.weatherDetail = L("Historical reanalysis") + " · " + L("Rain") + " · 2026-10-20T20:00:00-07:00"
        let waitingStore = SettingsStore()
        waitingStore.updateProgress = progress
        waitingStore.updateText = L("Update prepared · waiting for active work to finish")
        // The bar draws with the real clock (TimelineView), so these start a little before now.
        let clock = Date().timeIntervalSince1970
        let building = UpdateProgress(["stage": "build", "started": NSNumber(value: clock - 72),
            "expected": ["build": NSNumber(value: 150)], "line": "Compiling FacePanel.swift (12/48)",
            "output_at": NSNumber(value: clock - 2)])!
        let testFailed = UpdateProgress(["stage": "test", "started": NSNumber(value: clock - 31),
            "stopped": NSNumber(value: clock), "failed": true, "line": "FAIL: test_updater.TestStable.test_swap",
            "output_at": NSNumber(value: clock)])!
        precondition(building != testFailed && building == UpdateProgress(["stage": "build", "started": NSNumber(value: clock - 72),
            "expected": ["build": NSNumber(value: 150)], "line": "Compiling FacePanel.swift (12/48)",
            "output_at": NSNumber(value: clock - 2)]), "The panel redraws only when the progress changes")
        func panelView(pinned: Bool, compact: Bool = false, awake: Bool = true, video: Bool = false, face3D: Bool = false,
                       progress: UpdateProgress? = nil, offer: Bool = true) -> AnyView {
            let panel = FacePanel(store: store)
            let m = panel.model
            m.compact = compact
            m.title = "Happy"; m.detail = L("Chosen by Claude")
            // Peek: everything running (25m lit, the red stop button). Pinned: idle, with the custom timer open.
            m.extra = pinned ? (awake ? "☀0:42" : L("● Board connected")) : (awake ? "⏱12:05  ☀0:42" : "⏱12:05")
            m.timerOn = !pinned; m.timerSeconds = pinned ? 0 : 1500; m.customTimer = pinned && !video
            m.timerTip = String(format: L("⏱ %ld:%02ld left"), 12, 5)
            m.transcribeSupported = true; m.transcribeOn = !pinned; m.recText = pinned ? "" : "03:12"
            m.transcribeHasTranscript = pinned
            m.awakeSupported = true; m.awakeReady = awake; m.awakeOn = awake
            m.awakeLines = [String(format: L("%@ · %ld min"), "Claude Code", 42)]
            m.updateProgress = progress; m.updateOffer = offer; m.updateNext = "a1b2c3d"
            m.youngilAvailable = !face3D; m.youngilCloseUp = !pinned
            m.face.image = NSImage(systemSymbolName: "face.smiling", accessibilityDescription: nil)
            if video {
                m.videoName = face3D ? L("3D face") : "Ocean.mp4"
                m.videoActive = true
                m.videoFace3D = face3D
                m.videoCanPause = true
                m.videoLine = face3D ? L("Showing") : L("Playing")
                let image = CGContext(data: nil, width: 240, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                image.setFillColor(red: 0.1, green: 0.5, blue: 0.64, alpha: 1)
                image.fill(CGRect(x: 0, y: 0, width: 240, height: 240))
                image.setFillColor(red: 0.4, green: 0.82, blue: 0.83, alpha: 1)
                image.fill(CGRect(x: 0, y: 144, width: 240, height: 96))
                m.videoPreview.update(image.makeImage())
            }
            return AnyView(FacePanelView(model: m, store: store, panel: panel).background(Color(nsColor: .windowBackgroundColor)))
        }
        let noAwakeStore = SettingsStore()
        noAwakeStore.awakeSupported = true
        noAwakeStore.awakeAIOn = false
        noAwakeStore.calOn = false; noAwakeStore.mailOn = false; noAwakeStore.messagesOn = false; noAwakeStore.folderOn = false; noAwakeStore.transcriptOn = false
        let noFDAStore = SettingsStore()
        noFDAStore.messagesAccess = "denied"; noFDAStore.messagesContacts = "denied"; noFDAStore.messagesOn = false
        // A chat's Read checkbox keeps hidden chats that are no longer among the recent ones.
        let hiddenProbe = SettingsStore()
        hiddenProbe.messagesHidden = [7, 99]
        hiddenProbe.messagesChats = [MessagesChat(id: "c12", name: "A", group: false, shown: true),
                                     MessagesChat(id: "c7", name: "B", group: false, shown: false)]
        hiddenProbe.setMessagesShown(hiddenProbe.messagesChats[0], false)
        hiddenProbe.setMessagesShown(hiddenProbe.messagesChats[1], true)
        precondition(hiddenProbe.messagesHidden == [99, 12] && hiddenProbe.messagesChats.map { $0.shown } == [false, true],
                     "Read checkboxes must edit the hidden ROWID list")
        let kakaoProbe = SettingsStore()
        kakaoProbe.kakaoGroups = false
        kakaoProbe.kakaoRooms = [KakaoRoom(name: "G", group: true, shown: false), KakaoRoom(name: "A", group: false, shown: true),
                                 KakaoRoom(name: "B", group: false, shown: false)]
        kakaoProbe.kakaoHidden = ["B", "Gone"]
        kakaoProbe.setKakaoNewRooms(false)
        precondition(kakaoProbe.kakaoShownList == ["G", "A"] && !kakaoProbe.kakaoNewRooms,
                     "Turning new rooms off must keep every listed room as it was")
        kakaoProbe.setKakaoAll(false)
        precondition(kakaoProbe.kakaoShownList == ["G"], "Turn all off must leave group rooms alone while groups are off")
        kakaoProbe.setKakaoAll(true)
        precondition(kakaoProbe.kakaoShownList == ["G", "A", "B"] && kakaoProbe.kakaoRooms.map { $0.shown } == [false, true, true],
                     "Turn all on must turn on every room the switches can change")
        kakaoProbe.setKakaoNewRooms(true)
        precondition(kakaoProbe.kakaoHidden == ["Gone"], "Turning new rooms on must keep the listed rooms and unlisted hidden names")
        kakaoProbe.setKakaoShown(kakaoProbe.kakaoRooms[1], false)
        kakaoProbe.kakaoRooms = []
        kakaoProbe.setKakaoNewRooms(false)
        precondition(!kakaoProbe.kakaoRoomOn("A") && kakaoProbe.kakaoRoomOn("B") && !kakaoProbe.kakaoRoomOn("Gone"),
                     "A room turned off must stay off in the other mode, also once it is no longer listed")
        precondition(SettingsStore.kakaoKey(" A \n  B ") == "A B", "Room names must be folded as kakao_access.py does")
        store.kakaoState = "ready"; store.kakaoVersion = "26.10.0"; store.kakaoOn = true; store.kakaoGroups = true
        store.kakaoRooms = [KakaoRoom(name: "Lab group", group: true, shown: true), KakaoRoom(name: "Mom", group: false, shown: true),
                            KakaoRoom(name: "Ad channel", group: false, shown: false)]
        store.kakaoHidden = ["Ad channel"]
        store.kakaoLast = "Read by Claude · 1 min ago"
        // Show all four registration instructions, a pasted entry awaiting use and apps with usage timestamps.
        store.claude = "on"; store.codex = "on"; store.codexAvailable = true
        store.claudeCode = "on"; store.claudeCodeAvailable = true
        store.illuminati = "on"; store.illuminatiAvailable = true
        store.calWrite = true
        let wallNow = Date().timeIntervalSince1970
        store.connections = [
            AIConnection(id: "k1", app: "claude", name: "Claude desktop", used: 0, limits: [], limitsKept: false),
            AIConnection(id: "k2", app: "codex", name: "Codex", used: 0, limits: ["mail"], limitsKept: false),
            AIConnection(id: "k3", app: "other", name: "Zed", used: wallNow - 7200,
                         limits: ["calendar", "mail", "messages"], limitsKept: true),
            AIConnection(id: "k4", app: "other", name: "Cursor", used: wallNow - 86400, limits: [], limitsKept: false),
            AIConnection(id: "k5", app: "other", name: "Other MCP client", used: 0, limits: [], limitsKept: false),
            AIConnection(id: "k6", app: "claude_code", name: "Claude Code", used: 0, limits: [], limitsKept: false),
            AIConnection(id: "k7", app: "illuminati", name: "AI Illuminati", used: 0, limits: [], limitsKept: false)]
        let forwardStore = SettingsStore()
        forwardStore.kakaoState = "forwarded"; forwardStore.kakaoPeer = "Mac mini"; forwardStore.kakaoPeerConnected = true
        forwardStore.kakaoPeerAIs = ["claude"]
        let offKakaoStore = SettingsStore()
        offKakaoStore.kakaoState = "kakao_not_installed"
        func mirrorView(_ role: MirrorConfig.Role) -> AnyView {
            let s = SettingsStore()
            var config = MirrorConfig()
            config.role = role
            s.mirrorConfig = config
            MirrorController.shared.status = role == .share
                ? MirrorStatus(connected: true, device: "MacBook Pro", virtualDisplay: true)
                : MirrorStatus(connected: true, device: "Mac mini", latencyMS: 18, peers: ["Mac mini"], remoteKakao: "ready", unread: 3)
            return AnyView(MirrorTab(store: s))
        }
        let sendStore = SettingsStore()
        sendStore.connections = store.connections
        sendStore.mailAccess = "allowed"; sendStore.mailAll = true; sendStore.mailSend = "send"
        sendStore.mailSendConnections = ["k1", "k7"]
        sendStore.mailAccounts = [MailAccount(name: "Stanford", shown: true, send: true), MailAccount(name: "Google", shown: true),
                                  MailAccount(name: "iCloud", shown: false)]
        sendStore.mailWritten = [MailWritten(id: "w1", at: wallNow - 600, mode: "send", app: "Claude desktop",
                                             to: ["alex@example.org"], subject: "Tuesday meeting"),
                                 MailWritten(id: "w2", at: wallNow - 7200, mode: "compose", app: "AI Illuminati",
                                             to: ["lab@example.edu"], subject: "Slides for Friday")]
        func aiDetail(_ section: AIDetailSection) -> AnyView {
            store.activeAIDetail = section
            return AnyView(AIDetailWindowView(store: store))
        }
        let views: [(String, () -> AnyView)] = [
            ("1general-waiting", { AnyView(GeneralTab(store: waitingStore)) }),
            ("1general", { AnyView(GeneralTab(store: store)) }), ("1appearance", { AnyView(AppearanceTab(store: store)) }), ("1appearance-noboard", { AnyView(SettingsPage { BoardCard(store: SettingsStore()) }) }),
            ("1weather-date", { AnyView(SettingsPage { CampfireWeatherCard(store: weatherStore) }) }),
            ("2ai", { store.activeAIDetail = .sharedFolders; return AnyView(AITab(store: store)) }),
            ("2ai-shelf", { AnyView(FolderShelfView(store: store, panel: FacePanel(store: store)).padding(12).frame(width: FacePanel.width).background(Color(nsColor: .windowBackgroundColor))) }),
            ("5panel-peek", { panelView(pinned: false) }), ("5panel-noawake", { panelView(pinned: false, awake: false) }), ("6ai-off", { AnyView(AITab(store: noAwakeStore)) }), ("5panel-pinned", { panelView(pinned: true) }), ("5panel-drag", { panelView(pinned: false, compact: true) }),
            ("5panel-video", { panelView(pinned: true, video: true) }),
            ("5panel-face3d", { panelView(pinned: true, video: true, face3D: true) }),
            ("5panel-updating", { panelView(pinned: true, progress: building, offer: false) }),
            ("5panel-update-failed", { panelView(pinned: true, progress: testFailed) }),
            ("2detail-folders", { aiDetail(.sharedFolders) }),
            ("2detail-calendar", { aiDetail(.calendar) }),
            ("2detail-mail", { aiDetail(.mail) }),
            ("2detail-mail-send", { sendStore.activeAIDetail = .mail; return AnyView(AIDetailWindowView(store: sendStore)) }),
            ("2detail-messages", { aiDetail(.messages) }),
            ("2detail-whatsapp", { aiDetail(.whatsApp) }),
            ("2detail-kakao", { aiDetail(.kakaoTalk) }),
            ("2detail-kakao-forwarded", { forwardStore.activeAIDetail = .kakaoTalk; return AnyView(AIDetailWindowView(store: forwardStore)) }),
            ("2detail-kakao-missing", { offKakaoStore.activeAIDetail = .kakaoTalk; return AnyView(AIDetailWindowView(store: offKakaoStore)) }),
            ("7mirror-off", { mirrorView(.off) }), ("7mirror-share", { mirrorView(.share) }), ("7mirror-view", { mirrorView(.view) }),
            ("2detail-messages-nofda", { noFDAStore.activeAIDetail = .messages; return AnyView(AIDetailWindowView(store: noFDAStore)) }),
            ("2detail-awake", { aiDetail(.keepAwake) }),
            ("2detail-transcribe", { UserDefaults.standard.set("whisper", forKey: Transcriber.engineKey); return aiDetail(.transcribe) }),
            ("2detail-transcribe-cohere", { UserDefaults.standard.set("cohere", forKey: Transcriber.engineKey); return aiDetail(.transcribe) }),
            ("3board", { AnyView(BoardDetails(store: store)) }),
            ("4history-day", { history("day") }), ("4history-week", { history("week") }),
            ("4history-month", { history("month") }), ("4history-year", { history("year") })]
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            for (name, make) in views {
                let view = make()
                let size = name.hasPrefix("2detail-")
                    ? SettingsWindowController.aiDetailSize
                    : NSSize(width: SettingsWindowController.size.width, height: name.hasPrefix("2ai-") ? 420 : 1000)
                let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: appearance)
                window.contentView = host
                host.frame = NSRect(origin: .zero, size: size)
                for _ in 0..<5 {
                    host.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                }
                let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let theme = appearance == .darkAqua ? "dark" : "light"
                try bitmap.representation(using: .png, properties: [:])!
                    .write(to: output.appendingPathComponent("\(APP_LANGUAGE)-\(theme)-\(name).png"))
                window.contentView = nil
            }
        }
        // The window's toolbar with all five tabs at the settings width: every tab must fit (no overflow).
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        for (title, symbol) in [(L("General"), "gearshape"), (L("Appearance"), "paintbrush"), (L("AI"), "sparkles"),
                                (L("Mirroring"), "rectangle.on.rectangle"), (L("History"), "chart.bar")] {
            let vc = NSViewController()
            vc.view = NSView(frame: NSRect(origin: .zero, size: NSSize(width: SettingsWindowController.size.width, height: 40)))
            let item = NSTabViewItem(viewController: vc)
            item.label = title
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            tabs.addTabViewItem(item)
        }
        let tabWindow = NSWindow(contentViewController: tabs)
        tabWindow.styleMask = [.titled, .closable]
        tabWindow.setContentSize(NSSize(width: SettingsWindowController.size.width, height: 40))
        tabWindow.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        tabWindow.orderFrontRegardless()
        for _ in 0..<5 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        if let frameView = tabWindow.contentView?.superview {
            let bitmap = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds)!
            frameView.cacheDisplay(in: frameView.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!
                .write(to: output.appendingPathComponent("\(APP_LANGUAGE)-0tabs.png"))
        }
        let visible = tabWindow.toolbar?.visibleItems?.count ?? -1
        print("\(APP_LANGUAGE) toolbar: \(visible) of \(tabWindow.toolbar?.items.count ?? -1) tab items visible")
        tabWindow.orderOut(nil)
        let previewData = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AI Face")
        precondition(!FileManager.default.fileExists(atPath: previewData.path),
                     "Preview must not create application data")
    }
}
