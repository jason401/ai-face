// The viewing Mac's clicks, scrolling, keys and finished text, put into KakaoTalk on the sharing
// Mac and nowhere else (docs/MIRRORING.md, "Rules"). Right before every event: KakaoTalk must be
// the frontmost app (it is brought forward first when it is not), the target window must be one
// of KakaoTalk's, the point must be inside it with no other app's window on top, and keys and text
// go only when that very window has KakaoTalk's focus, so typing never lands in another room.
// Anything else is dropped. Text goes in whole: into the focused text field through accessibility
// when it takes it (a Korean input method on this Mac cannot change it then), otherwise as
// keyboard events carrying the text (CGEventKeyboardSetUnicodeString). Runs on its own queue;
// accessibility calls have short time limits, so a KakaoTalk that hangs only drops events.
import AppKit
import ApplicationServices

final class MirrorInput {
    struct Target: Equatable {
        var frame: CGRect       // global, top-left origin (as CGEvent and SCWindow use)
        var kind: String        // main, chat, menu
        var title: String
    }

    /// The host is sharing with a viewer and KakaoTalk is ready; checked again right before each
    /// event, so events queued before the role was turned off or the Mac locked are dropped.
    let enabled = Locked(false)
    /// The frontmost app's pid, kept by the host from NSWorkspace's notifications.
    let frontmost = Locked<pid_t>(0)
    /// KakaoTalk's windows as last sent, by window id.
    let targets = Locked<[UInt32: Target]>([:])
    /// An event went in (any queue).
    var onUsed: ((String) -> Void)?
    /// Main thread: brings KakaoTalk forward.
    var activate: ((pid_t) -> Void)?

    private struct AXFailure: Error { let code: Int32 }
    private let queue = DispatchQueue(label: "local.aiface.mirror-input")
    private let source = CGEventSource(stateID: .hidSystemState)
    private var buttonDown: (id: UInt32, button: String)?

    func handle(_ input: [String: Any], pid: pid_t) {
        queue.async { self.apply(input, pid: pid) }
    }

    // MARK: Rules (pure, tested in tools/tests/mirror_check)

    /// The login session's screen is locked (the same check as KakaoApp.screenLocked).
    static var screenLocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
        return (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
    }

    static let modifiers: [String: CGEventFlags] = ["cmd": .maskCommand, "shift": .maskShift, "opt": .maskAlternate, "ctrl": .maskControl]

    /// Keys that would leave KakaoTalk or change the Mac rather than KakaoTalk: quit, hide,
    /// minimize, app switching, Spotlight, force quit, the function keys; ⌘W on the main window.
    static func blocked(key: Int, mods: Set<String>, kind: String) -> Bool {
        guard (0...127).contains(key) else { return true }
        let cmd = mods.contains("cmd")
        if cmd && [12, 4, 46, 48, 49, 50].contains(key) { return true }      // Q H M Tab Space `
        if cmd && mods.contains("opt") && key == 53 { return true }          // force quit
        if cmd && key == 13 && kind == "main" { return true }                // closing the main window
        if [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90, 160, 131, 177, 179].contains(key) {
            return true                                                       // F1…F20, Mission Control, Launchpad
        }
        return false
    }

    /// A point in the window (points from its top-left corner) on the screen; nil when outside.
    static func point(_ input: [String: Any], in frame: CGRect, clamp: Bool = false) -> CGPoint? {
        guard let x = (input["x"] as? NSNumber)?.doubleValue, let y = (input["y"] as? NSNumber)?.doubleValue,
              x.isFinite, y.isFinite else { return nil }
        var p = CGPoint(x: frame.minX + x, y: frame.minY + y)
        if clamp {
            p.x = min(max(p.x, frame.minX + 1), frame.maxX - 1)
            p.y = min(max(p.y, frame.minY + 1), frame.maxY - 1)
        }
        return frame.insetBy(dx: -0.5, dy: -0.5).contains(p) ? p : nil
    }

    static func flags(_ mods: Set<String>) -> CGEventFlags {
        mods.reduce(CGEventFlags()) { $0.union(modifiers[$1] ?? []) }
    }

    /// The app that would get a click at `p` (global, top-left): the window server's own hit test,
    /// through accessibility. Windows that let clicks through do not count: the Dock keeps a
    /// full-screen window above every app that the window list reports as opaque (2026-12-08).
    static func owner(at p: CGPoint) -> pid_t? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)
        var element: AXUIElement?
        guard p.x.isFinite, p.y.isFinite, AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &element) == .success,
              let element else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid > 0 else { return nil }
        return pid
    }

    // MARK: Events

    private func apply(_ input: [String: Any], pid: pid_t) {
        guard enabled.get, !Self.screenLocked, pid > 0, let id = (input["id"] as? NSNumber)?.uint32Value,
              let type = input["type"] as? String, let target = targets.get[id] else { return }
        switch type {
        case "click":
            let phase = input["phase"] as? String ?? "click"
            let holding = buttonDown?.id == id
            // Releasing the button KakaoTalk got pressed always goes, so it is never left held down.
            let release = phase == "up" && holding
            guard let p = Self.point(input, in: target.frame, clamp: phase != "down" && phase != "click" && holding),
                  release || ready(pid, target, at: p, raise: phase == "down" || phase == "click") else {
                return
            }
            mouse(input, phase: phase, id: id, at: p)
        case "scroll":
            guard let p = Self.point(input, in: target.frame), ready(pid, target, at: p, raise: false) else { return }
            scroll(input, at: p)
        case "key":
            guard let key = (input["key"] as? NSNumber)?.intValue else { return }
            let mods = Set(input["mods"] as? [String] ?? [])
            guard !Self.blocked(key: key, mods: mods, kind: target.kind), ready(pid, target, at: nil, raise: true),
                  focused(pid, target) else { return }
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key), keyDown: down) else { return }
                e.flags = Self.flags(mods)
                e.postToPid(pid)
            }
        case "text":
            guard let text = input["text"] as? String, !text.isEmpty, text.count <= 4000,
                  ready(pid, target, at: nil, raise: true), focused(pid, target) else { return }
            if !insert(text, pid: pid) { typeText(text, pid: pid) }
        case "close":
            guard target.kind == "chat", let w = window(pid, target) else { return }
            if let b = try? attr(w, kAXCloseButtonAttribute), CFGetTypeID(b) == AXUIElementGetTypeID() {
                AXUIElementPerformAction(b as! AXUIElement, kAXPressAction as CFString)
            }
        case "resize":
            guard target.kind != "menu", let w = (input["w"] as? NSNumber)?.doubleValue, let h = (input["h"] as? NSNumber)?.doubleValue,
                  w.isFinite, h.isFinite, let window = window(pid, target) else { return }
            var size = CGSize(width: min(max(w, 200), 4000), height: min(max(h, 200), 4000))
            if let value = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value) }
        default:
            return
        }
        onUsed?(type)
    }

    /// KakaoTalk frontmost (brought forward when `raise`), and at `p` KakaoTalk's own window.
    private func ready(_ pid: pid_t, _ target: Target, at p: CGPoint?, raise: Bool) -> Bool {
        if frontmost.get != pid {
            guard raise else { return false }
            if let w = window(pid, target) { AXUIElementPerformAction(w, kAXRaiseAction as CFString) }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.5)
            AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            DispatchQueue.main.async { self.activate?(pid) }
            for _ in 0..<25 where frontmost.get != pid { Thread.sleep(forTimeInterval: 0.02) }
            guard frontmost.get == pid else { return false }
        }
        guard let p else { return true }
        // The hit test can take a moment: the Mac may have locked or another app come forward meanwhile.
        return Self.owner(at: p) == pid && enabled.get && !Self.screenLocked && frontmost.get == pid
    }

    /// Keys and text only into the window they were typed for: it is raised first when another
    /// KakaoTalk window has the focus, and dropped when that did not work.
    private func focused(_ pid: pid_t, _ target: Target) -> Bool {
        if target.kind == "menu" { return true }   // an open menu takes the keys itself
        guard let w = window(pid, target) else { return false }
        let app = application(pid)
        func isFocused() -> Bool {
            guard let f = try? attr(app, kAXFocusedWindowAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() else { return false }
            return CFEqual(f, w)
        }
        if isFocused() { return true }
        AXUIElementPerformAction(w, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
        for _ in 0..<15 {
            Thread.sleep(forTimeInterval: 0.02)
            if isFocused() { return true }
        }
        return false
    }

    private func mouse(_ input: [String: Any], phase: String, id: UInt32, at p: CGPoint) {
        let right = input["button"] as? String == "right"
        let count = Int64(min(max((input["count"] as? NSNumber)?.intValue ?? 1, 1), 3))
        let button: CGMouseButton = right ? .right : .left
        let types: [CGEventType]
        switch phase {
        case "down": types = [right ? .rightMouseDown : .leftMouseDown]; buttonDown = (id, right ? "right" : "left")
        case "drag": types = [right ? .rightMouseDragged : .leftMouseDragged]
        case "up": types = [right ? .rightMouseUp : .leftMouseUp]; buttonDown = nil
        case "move": types = [.mouseMoved]
        default: types = [right ? .rightMouseDown : .leftMouseDown, right ? .rightMouseUp : .leftMouseUp]
        }
        for t in types {
            guard let e = CGEvent(mouseEventSource: source, mouseType: t, mouseCursorPosition: p, mouseButton: button) else { return }
            e.setIntegerValueField(.mouseEventClickState, value: count)
            e.post(tap: .cghidEventTap)
        }
    }

    private func scroll(_ input: [String: Any], at p: CGPoint) {
        let dx = Int32(min(max((input["dx"] as? NSNumber)?.doubleValue ?? 0, -2000), 2000))
        let dy = Int32(min(max((input["dy"] as? NSNumber)?.doubleValue ?? 0, -2000), 2000))
        guard dx != 0 || dy != 0 else { return }
        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left) {
            move.post(tap: .cghidEventTap)
        }
        guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return }
        e.location = p
        e.post(tap: .cghidEventTap)
    }

    /// Into KakaoTalk's focused text field, as if pasted: no input method on this Mac sees it.
    private func insert(_ text: String, pid: pid_t) -> Bool {
        let app = application(pid)
        guard let f = try? attr(app, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() else { return false }
        let field = f as! AXUIElement
        let role = (try? attr(field, kAXRoleAttribute)) as? String ?? ""
        guard ["AXTextArea", "AXTextField"].contains(role) else { return false }
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute as CFString, &settable) == .success, settable.boolValue else { return false }
        return AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString) == .success
    }

    /// As keyboard events carrying the text, 20 UTF-16 units each.
    private func typeText(_ text: String, pid: pid_t) {
        let units = Array(text.utf16)
        var i = 0
        while i < units.count {
            var end = min(i + 20, units.count)
            if end < units.count, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
            let chunk = Array(units[i..<end])
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { return }
                chunk.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: $0.baseAddress) }
                e.postToPid(pid)
            }
            i = end
        }
    }

    // MARK: Accessibility

    private func application(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        return app
    }

    private func attr(_ el: AXUIElement, _ name: String) throws -> AnyObject? {
        var v: AnyObject?
        let rc = AXUIElementCopyAttributeValue(el, name as CFString, &v)
        if rc != .success { throw AXFailure(code: rc.rawValue) }
        return v
    }

    /// KakaoTalk's accessibility window for a captured window: the same frame (and title).
    private func window(_ pid: pid_t, _ target: Target) -> AXUIElement? {
        guard let list = (try? attr(application(pid), kAXWindowsAttribute)) as? [AXUIElement] else { return nil }
        var best: AXUIElement?
        for w in list {
            guard let p = try? attr(w, kAXPositionAttribute), let s = try? attr(w, kAXSizeAttribute),
                  CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { continue }
            var point = CGPoint.zero, size = CGSize.zero
            AXValueGetValue(p as! AXValue, .cgPoint, &point)
            AXValueGetValue(s as! AXValue, .cgSize, &size)
            let f = CGRect(origin: point, size: size)
            guard abs(f.minX - target.frame.minX) < 2, abs(f.minY - target.frame.minY) < 2,
                  abs(f.width - target.frame.width) < 2, abs(f.height - target.frame.height) < 2 else { continue }
            if (try? attr(w, kAXTitleAttribute)) as? String == target.title { return w }
            best = best ?? w
        }
        return best
    }
}
