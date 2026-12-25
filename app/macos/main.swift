// AI Face.app: starts the Python server (core/run_server.py), shows the face in the menu
// bar (even with no ESP32 plugged in) and owns the settings window.
//
// The Python server is the source of truth: /emotions (every mood's frames), /view (what
// the face shows now), /status, and POST /api for changes. Build: "Build AI Face.command".
import Cocoa

final class AppDelegate: NSObject, NSApplicationDelegate {
    var server: Process?
    var status: StatusController?
    let settings = SettingsWindowController()
    var background = false
    var logPath = ""
    private var received = Data()

    func applicationDidFinishLaunching(_ notification: Notification) {
        background = CommandLine.arguments.contains("--background") || launchedAtLogin()
        NSApp.mainMenu = AppDelegate.editMenu()
        LoginItem.refresh()
        let root = Bundle.main.resourceURL!.path
        let script = (root as NSString).appendingPathComponent("core/run_server.py")
        guard FileManager.default.fileExists(atPath: script) else {
            fail(L("The bundled AI Face server is missing. Rebuild the app."))
            return
        }
        Face3D.install()
        let face = StatusController()
        face.openSettings = { [weak self] in self?.settings.show() }
        status = face

        try? FileManager.default.createDirectory(at: Deployment.support, withIntermediateDirectories: true)
        _ = AppRingColors.shared   // make the Mac's current colors available before the board connects
        logPath = Deployment.support.appendingPathComponent("app-launch.log").path
        FileManager.default.createFile(atPath: logPath, contents: nil, attributes: nil)
        let output = Pipe()
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = ["-B", script]
        task.currentDirectoryURL = URL(fileURLWithPath: root)
        // The server and the MCP server speak the language the app picked (en / ko).
        var env = ProcessInfo.processInfo.environment
        for key in env.keys.filter({ $0.hasPrefix("PYTHON") || $0.hasPrefix("AIFACE_") }) { env.removeValue(forKey: key) }
        env["AIFACE_LANG"] = APP_LANGUAGE
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["AIFACE_APP_BUNDLE"] = Bundle.main.bundlePath
        env["AIFACE_REVISION"] = Bundle.main.object(forInfoDictionaryKey: "AISourceRevision") as? String ?? ""
        env["AIFACE_APP_PID"] = String(ProcessInfo.processInfo.processIdentifier)
        task.environment = env
        task.standardOutput = output
        task.standardError = FileHandle(forWritingAtPath: logPath) ?? FileHandle.nullDevice
        // First line: the server's address; second line: the token for POST requests.
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            DispatchQueue.main.async { self?.serverOutput(data, handle: handle) }
        }
        task.terminationHandler = { [weak self] finished in
            let code = finished.terminationStatus
            DispatchQueue.main.async { self?.serverEnded(code) }
        }
        do {
            try task.run()
        } catch {
            fail(L("Could not start Python: ") + error.localizedDescription)
            return
        }
        server = task
    }

    /// Started by macOS as a login item: the "open application" event says so ('prdt' = 'lgit').
    private func launchedAtLogin() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let prop = event.paramDescriptor(forKeyword: AEKeyword(0x7072_6474)) else { return false }
        return prop.enumCodeValue == OSType(0x6C67_6974)
    }

    private func serverOutput(_ data: Data, handle: FileHandle) {
        if API.shared.ready { return }
        received.append(data)
        guard let text = String(data: received, encoding: .utf8) else { return }
        let lines = text.components(separatedBy: "\n")
        guard lines.count >= 3 else { return }   // two complete lines
        let address = lines[0].trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: address + "/"), url.host == "127.0.0.1", url.scheme == "http" else { return }
        API.shared.base = url
        API.shared.token = lines[1].trimmingCharacters(in: .whitespaces)
        handle.readabilityHandler = nil
        syncTranscriptFolder()
        status?.start()
        // Mirroring needs the server (its AI calls go through it); nothing runs while the role is Off.
        DispatchQueue.main.async { MirrorController.shared.start() }
        Deployment.acknowledge { [weak self] in
            guard let self else { return }
            if !self.background { self.settings.show() }
        }
    }

    /// AIs read transcripts where the Listener writes them (SettingsStore.syncTranscriptFolder).
    private func syncTranscriptFolder() {
        API.shared.getJSON("transcripts/status") { json in
            if let s = json as? [String: Any] { SettingsStore.syncTranscriptFolder(s) }
        }
    }

    /// A menu bar app shows no menus, but ⌘V, ⌘C, ⌘X, ⌘A and ⌘Z in text fields (the YouTube
    /// link, Settings) reach the field only through the main menu's Edit items.
    static func editMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let item = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        item.submenu = edit
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "AI Face", action: nil, keyEquivalent: ""))   // the app menu's place
        menu.addItem(item)
        return menu
    }

    private func serverEnded(_ code: Int32) {
        if code != 0 {
            let details = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
            fail(details.isEmpty ? L("The AI Face server stopped.") : details)
            return
        }
        NSApp.terminate(nil)
    }

    private func fail(_ message: String) {
        let alert = NSAlert()
        alert.messageText = L("AI Face could not start")
        alert.informativeText = String(message.suffix(3000))
        alert.addButton(withTitle: L("OK"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
        NSApp.terminate(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        settings.show()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        return Deployment.shouldTerminate(sender)
    }

    func applicationWillTerminate(_ notification: Notification) {
        Youngil2D.stream.shutdown()
        VideoStreamController.shared.shutdown()   // the board back before the server goes
        MirrorController.shared.shutdown()
        if let task = server, task.isRunning {
            task.terminationHandler = nil
            task.terminate()
            task.waitUntilExit() // Release serial port and complete keep-awake cleanup before replacement.
        }
    }
}

// iCloud placeholders need an explicit Foundation download request on some macOS versions.
// Worker-only helper; limit it to the app's History namespace.
if let index = CommandLine.arguments.firstIndex(of: "--history-download") {
    let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/AI Face/history/v1/devices")
        .resolvingSymlinksInPath().path + "/"
    for path in CommandLine.arguments.dropFirst(index + 1) {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard url.resolvingSymlinksInPath().path.hasPrefix(root) else { continue }
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
    }
    exit(0)
}

// Developer check using the same signed parent and bundled Python as the app.
// No server, settings mutation or history upload is started.
if CommandLine.arguments.contains("--history-icloud-probe") {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    task.arguments = ["-B", "-m", "aiface.history_sync", "--probe"]
    task.currentDirectoryURL = Bundle.main.resourceURL?.appendingPathComponent("core")
    do {
        try task.run()
        task.waitUntilExit()
        exit(task.terminationStatus)
    } catch {
        fputs("Could not run History access probe.\n", stderr)
        exit(1)
    }
}

// `AIFace --calendar ...`: answer one calendar question for the server and exit (no menu bar app).
if let i = CommandLine.arguments.firstIndex(of: "--calendar") {
    exit(CalendarCLI.run(Array(CommandLine.arguments[(i + 1)...])))
}
// `AIFace --mail ...`: the same for reading mail (Mail.swift).
if let i = CommandLine.arguments.firstIndex(of: "--mail") {
    exit(MailCLI.run(Array(CommandLine.arguments[(i + 1)...])))
}
// AIFace --messages: answer a read-only Messages request and exit.
if let i = CommandLine.arguments.firstIndex(of: "--messages") {
    exit(MessagesCLI.run(Array(CommandLine.arguments[(i + 1)...])))
}
if let i = CommandLine.arguments.firstIndex(of: "--whatsapp") {
    exit(WhatsAppCLI.run(Array(CommandLine.arguments[(i + 1)...])))
}
// `AIFace --kakao status|chats|read|search`: read KakaoTalk through accessibility and exit (Kakao.swift).
if let i = CommandLine.arguments.firstIndex(of: "--kakao") {
    exit(KakaoCLI.run(Array(CommandLine.arguments[(i + 1)...])))
}
// `AIFace --pdf FILE FIRST LAST`: a PDF's page text for the shared folders (Folders.swift).
if let i = CommandLine.arguments.firstIndex(of: "--pdf") {
    exit(FolderCLI.run(Array(CommandLine.arguments[(i + 1)...])))
}

if !NSRunningApplication.runningApplications(withBundleIdentifier: "local.aiface")
    .filter({ $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }).isEmpty {
    fputs("Another AI Face app is already running.\n", stderr)
    exit(1)
}
let app = NSApplication.shared
Youngil2D.install()
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
