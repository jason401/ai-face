// KakaoTalk for the AIs, read only, through the accessibility tree: `AIFace --kakao status|chats|
// read|search|rooms` prints JSON and exits (core/aiface/kakao_access.py runs it with a time limit,
// so a KakaoTalk that hangs never stops the app). The way of reading follows kakaotalk-ax (MIT,
// Copyright (c) 2026 HyunSeob Lee, src/macos_live.rs): the main window's room table for the room
// list, an open chat window's transcript table for its messages. Nothing here sends, deletes or
// marks anything read. The one thing that changes KakaoTalk's screen is opening a closed room,
// and only when the caller says the user allowed it (open_closed) and the mirror is not in use;
// the room is closed again afterwards. KakaoTalk's local database is never touched.
import AppKit
import ApplicationServices

enum KakaoReader {
    /// Where KakaoTalk stands, cheapest checks first; "ready" means the main window answers.
    /// A running KakaoTalk whose windows are all closed gets its main window back without being
    /// brought forward (as clicking its Dock icon would, but in the background).
    static func state(reopen: Bool = true) -> (String, KakaoAX?) {
        guard KakaoApp.installed else { return ("kakao_not_installed", nil) }
        guard let running = KakaoApp.running else { return ("kakao_not_running", nil) }
        if KakaoApp.screenLocked { return ("kakao_locked", nil) }
        guard KakaoApp.trusted else { return ("kakao_no_permission", nil) }
        let ax = KakaoAX(pid: running.processIdentifier)
        do {
            var windows = try ax.windows()
            if windows.isEmpty && reopen, let url = KakaoApp.url {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = false
                config.addsToRecentItems = false
                NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
                for _ in 0..<20 where windows.isEmpty {
                    Thread.sleep(forTimeInterval: 0.1)
                    windows = try ax.windows()
                }
            }
            if try ax.mainWindow() != nil { return ("ready", ax) }
            if windows.isEmpty { return ("kakao_no_window", ax) }
            // No main window but another one: the login window has a password field.
            for w in windows where try ax.descendants(w, depth: 6, limit: 300).contains(where: {
                (try? ax.string($0, "AXSubrole")) == "AXSecureTextField" }) {
                return ("kakao_logged_out", ax)
            }
            return ("kakao_no_window", ax)
        } catch let e as KakaoError {
            return (e.reason == "kakao_changed" ? "kakao_unresponsive" : e.reason, nil)
        } catch {
            return ("kakao_unresponsive", nil)
        }
    }

    /// The main window on its chats list. Switching from another tab presses the chats button
    /// (allowed only when the caller may change the screen).
    static func chatsWindow(_ ax: KakaoAX, mayChange: Bool) throws -> AXUIElement {
        guard let main = try ax.mainWindow() else { throw KakaoError("kakao_no_window") }
        if try ax.hasModal(main) { throw KakaoError("kakao_modal") }
        func onChats() throws -> Bool {
            try ax.elements(main).contains { try ax.string($0, "AXRole") == "AXStaticText"
                && KakaoLabels.chatsPane.contains(try ax.string($0, "AXValue")) }
        }
        if try onChats() { return main }
        guard mayChange else { throw KakaoError("kakao_other_tab") }
        guard let button = try ax.elements(main).first(where: { try ax.string($0, "AXIdentifier") == "chatrooms" }) else {
            throw KakaoError("kakao_unreadable")
        }
        try ax.perform(button, "AXPress")
        for _ in 0..<15 {
            Thread.sleep(forTimeInterval: 0.1)
            if try onChats() { return main }
        }
        throw KakaoError("kakao_other_tab")
    }

    static func roomTable(_ ax: KakaoAX, _ main: AXUIElement) throws -> AXUIElement {
        let tables = try ax.descendants(main, depth: 6, limit: 400).filter { try ax.string($0, "AXRole") == "AXTable" }
        guard tables.count == 1 else { throw KakaoError("kakao_unreadable") }
        return tables[0]
    }

    struct Room {
        let row: Int
        let name: String        // as listed, with a type prefix like "팀채팅, "
        let title: String       // as the chat window is titled
        let type: String?
        let members: Int?
        let unread: Int?
        let time: String?
        let preview: String?
        let isSelf: Bool
        let element: AXUIElement

        var group: Bool { (members ?? 0) > 0 && !isSelf }

        func json(open: Bool) -> [String: Any] {
            ["name": title, "type": type ?? NSNull(), "group": group, "members": members ?? NSNull(),
             "unread": unread ?? 0, "time": time ?? NSNull(), "preview": preview ?? NSNull(), "open": open, "self": isSelf]
        }
    }

    static func room(_ ax: KakaoAX, row: AXUIElement, index: Int) throws -> Room? {
        let raw = try ax.readRow(row, index: index)
        let statics = raw.parts.filter { $0.role == "AXStaticText" }
        guard let name = statics.first?.value, !name.isEmpty else { return nil }
        let facts = KakaoRows.roomFacts(labels: statics)
        let preview = raw.parts.first { $0.role == "AXTextArea" }?.value
        let badge = raw.parts.contains { $0.role == "AXImage" && $0.desc == KakaoLabels.selfBadge }
        let (type, title) = KakaoRows.splitRoomType(name)
        let isSelf = badge || (type == "self_chat" && facts.members == nil)
        let cell = try ax.elements(row).first { try ax.string($0, "AXRole") == "AXCell" } ?? row
        return Room(row: index, name: name, title: title, type: type, members: facts.members, unread: facts.unread,
                    time: facts.time, preview: preview, isSelf: isSelf, element: cell)
    }

    /// The first `limit` rooms of the list, newest activity first.
    static func rooms(_ ax: KakaoAX, limit: Int, mayChange: Bool = false) throws -> (rooms: [Room], total: Int) {
        let main = try chatsWindow(ax, mayChange: mayChange)
        let table = try roomTable(ax, main)
        let total = ax.rowCount(table) ?? 0
        let count = min(max(limit, 0), total, 1000)
        var out: [Room] = []
        for (i, row) in try ax.rows(table, start: 0, count: count).enumerated() {
            if let r = try room(ax, row: row, index: i) { out.append(r) }
            ax.progress()
        }
        return (out, total)
    }

    // MARK: Transcript

    struct Transcript {
        let title: String
        let messages: [[String: Any]]
        let total: Int
    }

    static func chatWindow(_ ax: KakaoAX, title: String) throws -> AXUIElement? {
        let found = try ax.chatWindows().filter { $0.title == title }
        if found.count > 1 { throw KakaoError("kakao_room_ambiguous") }
        return found.first?.window
    }

    static func transcriptTable(_ ax: KakaoAX, _ window: AXUIElement) throws -> AXUIElement {
        if try ax.hasModal(window) { throw KakaoError("kakao_modal") }
        let tables = try ax.descendants(window, depth: 10, limit: 2000).filter { try ax.string($0, "AXRole") == "AXTable" }
        guard tables.count == 1 else { throw KakaoError("kakao_unreadable") }
        return tables[0]
    }

    /// The newest `limit` rows of an open room, with the bubble positions the sender rule needs.
    static func read(_ ax: KakaoAX, window: AXUIElement, title: String, limit: Int) throws -> Transcript {
        let table = try transcriptTable(ax, window)
        let total = ax.rowCount(table) ?? 0
        let start = max(0, total - limit)
        let tableFrame = try ax.frame(table)
        var ctx = KakaoRows.SenderContext()
        var raws: [KakaoRawRow] = []
        for (offset, element) in try ax.rows(table, start: start, count: total - start).enumerated() {
            var raw = try ax.readRow(element, index: start + offset)
            let shape = KakaoRows.shape(raw)
            let need = ctx.need(shape)
            if need != .none, let t = tableFrame, let el = try ax.messageElement(element), let f = try ax.frame(el) {
                if need == .centered || need == .both {
                    raw.centered = KakaoRows.centeredLayout(tableX: t.minX, tableW: t.width, x: f.minX, w: f.width)
                }
                if need == .ownSide || (need == .both && raw.centered == false) {
                    raw.ownSide = KakaoRows.ownSideLayout(tableX: t.minX, tableW: t.width, x: f.minX, w: f.width)
                }
            }
            ctx.push(shape, centered: raw.centered)
            raws.append(raw)
            ax.progress()
        }
        // Rows may have been added while reading: then the window changed under us.
        if let after = ax.rowCount(table), after < total { throw KakaoError("kakao_changed") }
        return Transcript(title: title, messages: KakaoRows.messages(raws), total: total)
    }

    /// Opens a closed room from the room list the way kakaotalk-ax does: the cell's context
    /// menu and its one "openChatRoom:" item. Returns the new window.
    static func open(_ ax: KakaoAX, room: Room) throws -> AXUIElement {
        guard ax.actions(room.element).contains("AXShowMenu") else { throw KakaoError("kakao_unreadable") }
        if try ax.elements(room.element).contains(where: { try ax.string($0, "AXRole") == "AXMenu" }) {
            throw KakaoError("kakao_busy")   // the user has a menu open there
        }
        try ax.perform(room.element, "AXShowMenu")
        var item: AXUIElement? = nil
        var menu: AXUIElement? = nil
        for _ in 0..<30 where item == nil {
            for m in try ax.elements(room.element) where try ax.string(m, "AXRole") == "AXMenu" {
                menu = m
                let items = try ax.elements(m).filter {
                    try ax.string($0, "AXIdentifier") == "openChatRoom:" && (try ax.bool($0, "AXEnabled")) == true
                }
                if items.count == 1 { item = items[0] }
            }
            if item == nil { Thread.sleep(forTimeInterval: 0.03) }
        }
        guard let item else {
            if let menu { try? ax.perform(menu, "AXCancel") }
            throw KakaoError("kakao_unreadable")
        }
        try ax.perform(item, "AXPress")
        for _ in 0..<40 {
            Thread.sleep(forTimeInterval: 0.05)
            if let w = try chatWindow(ax, title: room.title) { return w }
        }
        throw KakaoError("kakao_unreadable")
    }

    /// Closes a window this command opened, unless its message field holds text (a draft is
    /// never thrown away).
    static func close(_ ax: KakaoAX, window: AXUIElement) -> Bool {
        guard let fields = try? ax.descendants(window, depth: 10, limit: 2000) else { return false }
        for f in fields where (try? ax.string(f, "AXRole")) == "AXTextArea" {
            if let d = try? ax.string(f, "AXDescription"), KakaoLabels.composer.contains(d),
               let v = try? ax.string(f, "AXValue"), !v.isEmpty { return false }
        }
        guard let button = try? ax.attr(window, "AXCloseButton"), CFGetTypeID(button) == AXUIElementGetTypeID() else { return false }
        return (try? ax.perform(button as! AXUIElement, "AXPress")) != nil
    }
}

enum KakaoCLI {
    static func run(_ args: [String]) -> Int32 {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let options = ((try? JSONSerialization.jsonObject(with: input)) as? [String: Any]) ?? [:]
        let result: [String: Any]
        switch args.first ?? "" {
        case "status": result = status()
        case "chats", "rooms": result = chats(options)
        case "read": result = read(options)
        case "search": result = search(options)
        default: result = ["error": "unknown_command"]
        }
        let data = (try? JSONSerialization.data(withJSONObject: result)) ?? Data("{\"error\":\"encode\"}".utf8)
        FileHandle.standardOutput.write(data)
        return result["error"] == nil ? 0 : 1
    }

    private static func number(_ v: Any?, _ fallback: Int, _ low: Int, _ high: Int) -> Int {
        min(high, max(low, (v as? NSNumber)?.intValue ?? fallback))
    }

    private static func failure(_ e: Error) -> [String: Any] {
        ["error": (e as? KakaoError)?.reason ?? "kakao_unreadable", "version": KakaoApp.version ?? NSNull()]
    }

    /// No room names: any AI with the token may ask this.
    static func status() -> [String: Any] {
        let (found, ax) = KakaoReader.state(reopen: false)
        // A running KakaoTalk with every window closed is still readable: a read brings the main
        // window back in the background.
        let state = found == "kakao_no_window" && ((try? ax?.windows().isEmpty) ?? false) ? "ready" : found
        var out: [String: Any] = ["state": state, "version": KakaoApp.version ?? NSNull(),
                                  "trusted": KakaoApp.trusted, "locked": KakaoApp.screenLocked]
        if found == "kakao_no_window" && state == "ready" { out["window"] = "closed" }
        if state == "ready", let ax, let windows = try? ax.chatWindows() { out["open_rooms"] = windows.count }
        return out
    }

    static func chats(_ options: [String: Any]) -> [String: Any] {
        let (state, ax) = KakaoReader.state()
        guard state == "ready", let ax else { return ["error": state, "version": KakaoApp.version ?? NSNull()] }
        do {
            let open = Set(try ax.chatWindows().map { $0.title })
            let found = try KakaoReader.rooms(ax, limit: number(options["limit"], 30, 1, 1000),
                                              mayChange: options["may_change"] as? Bool == true)
            return ["rooms": found.rooms.map { $0.json(open: open.contains($0.title)) }, "total": found.total,
                    "version": KakaoApp.version ?? NSNull()]
        } catch { return failure(error) }
    }

    /// options: room (name, with or without a type prefix), limit, open_closed (the user allows
    /// opening closed rooms and the mirror is not in use).
    static func read(_ options: [String: Any]) -> [String: Any] {
        let requested = ((options["room"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !requested.isEmpty, requested.count <= 200 else { return ["error": "bad_room"] }
        let title = KakaoRows.splitRoomType(requested).1
        let limit = number(options["limit"], 50, 1, 200)
        let (state, ax) = KakaoReader.state()
        guard state == "ready", let ax else { return ["error": state, "version": KakaoApp.version ?? NSNull()] }
        do {
            if let window = try KakaoReader.chatWindow(ax, title: title) {
                let t = try KakaoReader.read(ax, window: window, title: title, limit: limit)
                return ["room": t.title, "messages": t.messages, "total": t.total, "opened": false]
            }
            guard options["open_closed"] as? Bool == true else { return ["error": "kakao_room_closed"] }
            let matches = try KakaoReader.rooms(ax, limit: 300, mayChange: true).rooms.filter { $0.title == title }
            guard matches.count == 1 else { return ["error": matches.isEmpty ? "kakao_room_not_found" : "kakao_room_ambiguous"] }
            let window = try KakaoReader.open(ax, room: matches[0])
            defer { _ = KakaoReader.close(ax, window: window) }
            Thread.sleep(forTimeInterval: 0.4)   // the transcript fills in after the window appears
            let t = try KakaoReader.read(ax, window: window, title: title, limit: limit)
            return ["room": t.title, "messages": t.messages, "total": t.total, "opened": true]
        } catch { return failure(error) }
    }

    /// Without typing into KakaoTalk's search field: room names and previews in the list, and
    /// the loaded messages of the rooms that are open.
    static func search(_ options: [String: Any]) -> [String: Any] {
        let query = ((options["q"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...200).contains(query.count) else { return ["error": "bad_query"] }
        let limit = number(options["limit"], 30, 1, 100)
        let (state, ax) = KakaoReader.state()
        guard state == "ready", let ax else { return ["error": state, "version": KakaoApp.version ?? NSNull()] }
        do {
            let windows = try ax.chatWindows()
            let open = Set(windows.map { $0.title })
            let list = try KakaoReader.rooms(ax, limit: number(options["rows"], 300, 1, 1000))
            let rooms = list.rooms.filter {
                $0.title.localizedCaseInsensitiveContains(query) || ($0.preview ?? "").localizedCaseInsensitiveContains(query)
            }.prefix(limit).map { $0.json(open: open.contains($0.title)) }
            var messages: [[String: Any]] = []
            for (title, window) in windows where messages.count < limit {
                guard let t = try? KakaoReader.read(ax, window: window, title: title, limit: 300) else { continue }
                for m in t.messages.reversed() where messages.count < limit {
                    if let text = m["text"] as? String, text.localizedCaseInsensitiveContains(query) {
                        var hit = m
                        hit["room"] = title
                        messages.append(hit)
                    }
                }
            }
            return ["rooms": Array(rooms), "messages": messages, "searched_rows": list.rooms.count, "total_rows": list.total]
        } catch { return failure(error) }
    }
}
