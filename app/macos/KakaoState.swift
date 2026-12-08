// Where KakaoTalk stands on this Mac, for the mirroring host and the Mirroring tab: not installed,
// not running, locked, no permission, logged out, no window, not answering, or ready. It runs only
// while something needs it (start/stop), learns about launches, quits and the lock screen from
// macOS notifications instead of polling, and does its accessibility check on a queue of its own,
// so a KakaoTalk that hangs never reaches the main thread. AIFACE_KAKAO_FAKE_STATE=<value> fixes
// the state for tests and previews. (The AIs' reads do not use this: AIFace --kakao checks for
// itself in its own process.)
import AppKit

final class KakaoState {
    static let shared = KakaoState()
    static let changed = Notification.Name("AIFaceKakaoStateChanged")

    enum Value: String, CaseIterable {
        case off, notInstalled, notRunning, locked, noPermission, loggedOut, noWindow, unresponsive, ready

        /// KakaoReader.state()'s reason codes.
        init(reason: String) {
            switch reason {
            case "ready": self = .ready
            case "kakao_not_installed": self = .notInstalled
            case "kakao_not_running": self = .notRunning
            case "kakao_locked": self = .locked
            case "kakao_no_permission": self = .noPermission
            case "kakao_logged_out": self = .loggedOut
            case "kakao_no_window": self = .noWindow
            default: self = .unresponsive
            }
        }

        /// The error code an AI gets for it (kakao_access.py uses the same codes).
        var code: String {
            switch self {
            case .off: return "kakao_off"
            case .notInstalled: return "kakao_not_installed"
            case .notRunning: return "kakao_not_running"
            case .locked: return "kakao_locked"
            case .noPermission: return "kakao_no_permission"
            case .loggedOut: return "kakao_logged_out"
            case .noWindow: return "kakao_no_window"
            case .unresponsive: return "kakao_unresponsive"
            case .ready: return "ready"
            }
        }

        /// One line for the settings and the viewing Mac's window.
        var text: String {
            switch self {
            case .off: return L("Off")
            case .notInstalled: return L("KakaoTalk is not installed")
            case .notRunning: return L("KakaoTalk is not running")
            case .locked: return L("The Mac is locked")
            case .noPermission: return L("No Accessibility permission")
            case .loggedOut: return L("KakaoTalk is logged out")
            case .noWindow: return L("KakaoTalk's window is closed")
            case .unresponsive: return L("KakaoTalk is not responding")
            case .ready: return L("Running")
            }
        }
    }

    private(set) var value: Value = .off   // read on the main thread
    private(set) var version: String? = nil
    private let queue = DispatchQueue(label: "local.aiface.kakao-state")
    private var users = Set<String>()
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var timer: Timer?
    private var ticks = 0
    private var checking = false
    private var again = false

    static var fake: Value? {
        ProcessInfo.processInfo.environment["AIFACE_KAKAO_FAKE_STATE"].flatMap { Value(rawValue: $0) }
    }

    /// `user` needs the state from now on (e.g. "mirror"); the first user starts watching.
    func start(_ user: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        let first = users.isEmpty
        users.insert(user)
        guard first else { return }
        if let fake = Self.fake { set(fake, version: "fake"); return }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append((workspace, workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if app?.bundleIdentifier == KakaoApp.bundleID { self?.check(after: name == NSWorkspace.didLaunchApplicationNotification ? 2 : 0) }
            }))
        }
        for name in [NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification] {
            observers.append((workspace, workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.check() }))
        }
        let distributed = DistributedNotificationCenter.default()
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            observers.append((distributed, distributed.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                self?.check(after: name.hasSuffix("Unlocked") ? 0.5 : 0)
            }))
        }
        // Logging out of KakaoTalk or closing its window sends no notification: a light check
        // every 30 s while running, every 10 s while it does not answer.
        ticks = 0
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.ticks += 1
            if self.value == .unresponsive || self.ticks % 3 == 0 { self.check() }
        }
        check()
    }

    /// `user` no longer needs it; the last one stops everything.
    func stop(_ user: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        users.remove(user)
        guard users.isEmpty else { return }
        for (center, o) in observers { center.removeObserver(o) }
        observers.removeAll()
        timer?.invalidate()
        timer = nil
        set(.off, version: nil)
    }

    var watching: Bool { !users.isEmpty }

    /// Check again now (or after a pause): on the state queue, one check at a time.
    func check(after delay: TimeInterval = 0) {
        guard watching, Self.fake == nil else { return }
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.check() }
            return
        }
        if checking { again = true; return }
        checking = true
        queue.async { [weak self] in
            // The same order as AIFace --kakao; the window is never reopened from here.
            let (reason, _) = KakaoReader.state(reopen: false)
            let version = KakaoApp.version
            DispatchQueue.main.async {
                guard let self else { return }
                self.checking = false
                if self.watching { self.set(Value(reason: reason), version: version) }
                if self.again { self.again = false; self.check() }
            }
        }
    }

    private func set(_ v: Value, version: String?) {
        self.version = version
        guard v != value else { return }
        value = v
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
}
