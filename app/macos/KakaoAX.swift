// Accessibility (AX) calls into KakaoTalk, never on the app's main thread: AIFace --kakao runs
// them in a process of its own (Kakao.swift), and KakaoState probes on its own serial queue.
// Every call has three limits, as in kakaotalk-ax (MIT, Copyright (c) 2026 HyunSeob Lee,
// src/macos_live.rs ReadCtx): AXUIElementSetMessagingTimeout per request, a stall timeout that
// restarts whenever a row finishes, and a hard deadline for the whole command; plus caps on the
// nodes visited and the text read. A KakaoTalk that hangs, quits or changes its windows midway
// ends the command with a reason code, never a wrong answer.
import AppKit
import ApplicationServices

struct KakaoError: Error, Equatable {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

enum KakaoApp {
    static let bundleID = "com.kakao.KakaoTalkMac"

    static var url: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) }
    static var installed: Bool { url != nil }
    static var running: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { !$0.isTerminated }
    }
    static var version: String? {
        guard let url else { return nil }
        return Bundle(url: url)?.infoDictionary?["CFBundleShortVersionString"] as? String
    }

    /// The login session's screen is locked (the lock screen or the screen saver with a password).
    static var screenLocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
        return (session["CGSSessionScreenIsLocked"] as? Bool) ?? ((session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false)
    }

    static var trusted: Bool { AXIsProcessTrusted() }
}

final class KakaoAX {
    static let maxNodes = 100_000
    static let maxText = 16 * 1024 * 1024

    let pid: pid_t
    let app: AXUIElement
    private let stall: TimeInterval
    private let hardDeadline: Date
    private var stallDeadline: Date
    private(set) var nodes = 0
    private(set) var textBytes = 0

    /// perRequest: seconds one AX request may take; stall: seconds without progress; total:
    /// the whole command.
    init(pid: pid_t, perRequest: Float = 2, stall: TimeInterval = 8, total: TimeInterval = 40) {
        self.pid = pid
        app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, perRequest)
        self.stall = stall
        hardDeadline = Date().addingTimeInterval(total)
        stallDeadline = Date().addingTimeInterval(stall)
    }

    var timeLeft: TimeInterval { min(hardDeadline, stallDeadline).timeIntervalSinceNow }

    func check() throws {
        let now = Date()
        if now >= hardDeadline { throw KakaoError("time_limit") }
        if now >= stallDeadline { throw KakaoError("kakao_unresponsive") }
        if nodes > Self.maxNodes || textBytes > Self.maxText { throw KakaoError("read_limit") }
    }

    /// A row (or another unit of work) finished: restart the stall timer.
    func progress() { stallDeadline = Date().addingTimeInterval(stall) }

    private func fail(_ rc: AXError, _ what: String) -> KakaoError {
        switch rc {
        case .cannotComplete: return KakaoError("kakao_unresponsive")
        case .apiDisabled: return KakaoError("kakao_no_permission")
        case .invalidUIElement: return KakaoError("kakao_changed")
        default: return KakaoError("ax_failed_\(what)_\(rc.rawValue)")
        }
    }

    // MARK: Attributes

    /// nil when the element has no such attribute or no value; throws on real failures.
    func attr(_ el: AXUIElement, _ name: String, optional: Bool = true) throws -> AnyObject? {
        try check()
        var value: AnyObject?
        let rc = AXUIElementCopyAttributeValue(el, name as CFString, &value)
        switch rc {
        case .success: return value
        case .attributeUnsupported, .noValue, .notImplemented: return nil
        case .failure where optional: return nil
        default: throw fail(rc, name)
        }
    }

    func string(_ el: AXUIElement, _ name: String) throws -> String {
        let v = try attr(el, name)
        if let s = v as? String { textBytes += s.utf8.count; return s }
        if let a = v as? NSAttributedString { textBytes += a.string.utf8.count; return a.string }
        return ""
    }

    func elements(_ el: AXUIElement, _ name: String = "AXChildren") throws -> [AXUIElement] {
        guard let v = try attr(el, name), CFGetTypeID(v) == CFArrayGetTypeID() else { return [] }
        return (v as? [AnyObject] ?? []).compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }

    func bool(_ el: AXUIElement, _ name: String) throws -> Bool? { (try attr(el, name) as? NSNumber)?.boolValue }
    func int(_ el: AXUIElement, _ name: String) throws -> Int? { (try attr(el, name) as? NSNumber)?.intValue }

    func frame(_ el: AXUIElement) throws -> CGRect? {
        if let v = try attr(el, "AXFrame"), CFGetTypeID(v) == AXValueGetTypeID() {
            var r = CGRect.zero
            if AXValueGetValue(v as! AXValue, .cgRect, &r) { return r }
        }
        guard let p = try attr(el, "AXPosition"), let s = try attr(el, "AXSize"),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    /// Several attributes in one request: an off-screen transcript row costs ~5 ms per round
    /// trip (KakaoTalk builds its cell view for every request), so everything comes at once.
    func batch(_ el: AXUIElement, _ names: [String]) throws -> [String: AnyObject] {
        try check()
        var values: CFArray?
        let rc = AXUIElementCopyMultipleAttributeValues(el, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values)
        guard rc == .success, let list = values as? [AnyObject], list.count == names.count else { throw fail(rc, "batch") }
        var out: [String: AnyObject] = [:]
        for (name, v) in zip(names, list) {
            if CFGetTypeID(v) == CFNullGetTypeID() { continue }
            if CFGetTypeID(v) == AXValueGetTypeID() && AXValueGetType(v as! AXValue) == .axError {
                var err = AXError.success
                AXValueGetValue(v as! AXValue, .axError, &err)
                if [.attributeUnsupported, .noValue, .notImplemented, .failure].contains(err) { continue }
                throw fail(err, name)
            }
            out[name] = v
        }
        return out
    }

    func actions(_ el: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(el, &names) == .success else { return [] }
        return names as? [String] ?? []
    }

    func perform(_ el: AXUIElement, _ action: String) throws {
        try check()
        let rc = AXUIElementPerformAction(el, action as CFString)
        if rc != .success { throw fail(rc, action) }
    }

    func setValue(_ el: AXUIElement, _ name: String, _ value: AnyObject) throws {
        try check()
        let rc = AXUIElementSetAttributeValue(el, name as CFString, value)
        if rc != .success { throw fail(rc, name) }
    }

    // MARK: Windows

    func windows() throws -> [AXUIElement] { try elements(app, "AXWindows") }

    func isMain(_ w: AXUIElement) throws -> Bool { try string(w, "AXIdentifier") == "Main Window" }

    func mainWindow() throws -> AXUIElement? {
        let found = try windows().filter { try isMain($0) }
        if found.count > 1 { throw KakaoError("main_window_not_unique") }
        return found.first
    }

    /// Chat windows by title (every window but the main one, without sheets of their own).
    func chatWindows() throws -> [(title: String, window: AXUIElement)] {
        try windows().compactMap { w in
            if try isMain(w) { return nil }
            let title = try string(w, "AXTitle")
            return title.isEmpty ? nil : (title, w)
        }
    }

    /// Descendants of `root` breadth first, stopping at tables (their rows are read on demand)
    /// and at popovers; at most `limit` nodes, at most `depth` levels.
    func descendants(_ root: AXUIElement, depth: Int = 12, limit: Int = 4000) throws -> [AXUIElement] {
        var out: [AXUIElement] = []
        var level = [root]
        for _ in 0..<depth {
            var next: [AXUIElement] = []
            for el in level {
                nodes += 1
                for child in try elements(el) {
                    out.append(child)
                    if out.count >= limit { return out }
                    let role = try string(child, "AXRole")
                    if role != "AXTable" && role != "AXOutline" && role != "AXPopover" && role != "AXRow" { next.append(child) }
                }
            }
            if next.isEmpty { break }
            level = next
        }
        return out
    }

    /// The window's own sheets or dialogs: KakaoTalk shows a notice that blocks the window.
    func hasModal(_ window: AXUIElement) throws -> Bool { !(try elements(window, "AXSheets")).isEmpty }

    // MARK: Tables and rows

    func rowCount(_ table: AXUIElement) -> Int? {
        var count: CFIndex = 0
        return AXUIElementGetAttributeValueCount(table, "AXRows" as CFString, &count) == .success ? max(0, count) : nil
    }

    func rows(_ table: AXUIElement, start: Int, count: Int) throws -> [AXUIElement] {
        try check()
        guard count > 0 else { return [] }
        var values: CFArray?
        let rc = AXUIElementCopyAttributeValues(table, "AXRows" as CFString, start, count, &values)
        guard rc == .success, let list = values as? [AnyObject], list.count == count else { throw KakaoError("rows_unavailable") }
        return list.map { $0 as! AXUIElement }
    }

    func visibleRows(_ table: AXUIElement) throws -> [AXUIElement]? {
        guard let v = try attr(table, "AXVisibleRows"), CFGetTypeID(v) == CFArrayGetTypeID() else { return nil }
        return (v as? [AnyObject] ?? []).map { $0 as! AXUIElement }
    }

    private static let rowNames = ["AXRole", "AXTitle", "AXDescription", "AXHelp", "AXChildren", "AXValue", "AXIdentifier"]

    /// One row's parts in order, depth first, one batched request per node (kax walk_row).
    func readRow(_ row: AXUIElement, index: Int) throws -> KakaoRawRow {
        var parts: [KakaoPart] = []
        var seen = Set<CFHashCode>()
        try walk(row, depth: 0, seen: &seen, parts: &parts)
        return KakaoRawRow(index: index, parts: parts)
    }

    private func walk(_ el: AXUIElement, depth: Int, seen: inout Set<CFHashCode>, parts: inout [KakaoPart]) throws {
        guard seen.insert(CFHash(el)).inserted else { return }
        nodes += 1
        if depth > 16 { throw KakaoError("tree_too_deep") }
        let a = try batch(el, Self.rowNames)
        func text(_ k: String) -> String {
            let s = (a[k] as? String) ?? (a[k] as? NSAttributedString)?.string ?? ""
            textBytes += s.utf8.count
            return s
        }
        let role = text("AXRole")
        if role.isEmpty { throw KakaoError("role_unavailable") }
        let desc = text("AXDescription")
        if role == "AXTextArea" && KakaoLabels.composer.contains(desc) { throw KakaoError("composer_inside_transcript") }
        let part = KakaoPart(role: role, value: role == "AXRow" || role == "AXCell" ? "" : text("AXValue"),
                             desc: desc, title: text("AXTitle"), help: text("AXHelp"), ident: text("AXIdentifier"))
        if !part.value.isEmpty || !part.desc.isEmpty || !part.title.isEmpty || !part.help.isEmpty
            || role == "AXImage" || role == "AXLink" {
            parts.append(part)
        }
        if role == "AXTextArea" { return }
        for child in (a["AXChildren"] as? [AnyObject] ?? []) where CFGetTypeID(child) == AXUIElementGetTypeID() {
            try walk(child as! AXUIElement, depth: depth + 1, seen: &seen, parts: &parts)
        }
    }

    /// The element carrying a row's message (body, image, file group or a described button,
    /// never the profile button), for the bubble's position.
    func messageElement(_ row: AXUIElement) throws -> AXUIElement? {
        for cell in try elements(row) {
            for child in try elements(cell) {
                let role = try string(child, "AXRole")
                let desc = try string(child, "AXDescription")
                switch role {
                case "AXTextArea", "AXImage": return child
                case "AXGroup" where KakaoLabels.file.contains(desc): return child
                case "AXButton" where !desc.isEmpty && !KakaoLabels.profile.contains(desc): return child
                default: continue
                }
            }
        }
        return nil
    }
}
