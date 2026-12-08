// What KakaoTalk's rows say, from the parts the accessibility tree shows (no AX calls here, so
// the tests run without KakaoTalk). Ported from kakaotalk-ax (MIT, Copyright (c) 2026 HyunSeob
// Lee): src/macos_rows.rs, ax_core.rs ax_row and macos_ax_logic.rs room-row labels, measured on
// KakaoTalk Mac 26.10.0 in Korean. This Mac mini runs it in English (checked 2026-12-08: the
// room list's "Profile" button, "2:25 PM" / "Yesterday" / "Dec 6" times and a "Count Label" with
// the member count), so every fixed label is matched in both languages. English labels kax never
// measured (file, edited, unread, separators, notices) are best guesses and only add matches.
//
// Transcript row shapes (kax): someone else's first message of a group is the profile button,
// the name text and the body; the group's last row carries the time ("오후 10:48, 안읽음 5");
// the user's own messages and follow-ups have no profile and no name; a date separator is one
// button described with the date; a system notice is one centered text area; a file is a
// "파일" group with name, expiry and size; an edited message has a separate "수정됨" text; a long
// message shows its first 500 UTF-16 units and "…".
import Foundation

struct KakaoPart: Equatable {
    var role = ""
    var value = ""
    var desc = ""
    var title = ""
    var help = ""
    var ident = ""

    init(role: String, value: String = "", desc: String = "", title: String = "", help: String = "", ident: String = "") {
        self.role = role; self.value = value; self.desc = desc; self.title = title; self.help = help; self.ident = ident
    }

    init(json: [String: Any]) {
        role = json["role"] as? String ?? ""
        value = json["AXValue"] as? String ?? ""
        desc = json["AXDescription"] as? String ?? ""
        title = json["AXTitle"] as? String ?? ""
        help = json["AXHelp"] as? String ?? ""
        ident = json["AXIdentifier"] as? String ?? ""
    }
}

/// One transcript row as read: its parts in order, and the layout facts the reader measured
/// where the sender rule needs them (nil: not measured).
struct KakaoRawRow {
    var index: Int
    var parts: [KakaoPart]
    var ownSide: Bool? = nil
    var centered: Bool? = nil

    /// Parts that say something (the row and cell containers left out).
    var content: [KakaoPart] { parts.filter { $0.role != "AXRow" && $0.role != "AXCell" } }
}

enum KakaoLabels {
    static let profile: Set<String> = ["프로필", "Profile"]
    static let file: Set<String> = ["파일", "File"]
    static let edited: Set<String> = ["수정됨", "Edited"]
    static let unreadPrefixes = ["안읽음 ", "Unread "]
    static let composer: Set<String> = ["메시지 입력", "Message", "Type a message", "Enter a message"]
    static let chatsPane: Set<String> = ["채팅", "Chats"]
    static let selfBadge = "badge me"
    static let roomTypes: [(String, String)] = [
        ("오픈채팅", "open_chat"), ("팀채팅", "team_chat"), ("나와의 채팅", "self_chat"),
        ("Open Chat", "open_chat"), ("OpenChat", "open_chat"), ("Team Chat", "team_chat"),
        ("Chat with Me", "self_chat"), ("My Chatroom", "self_chat"),
    ]
    static let expiryPrefixes = ["유효기간:", "Expiry:", "Expires:", "Valid until:"]
    static let sizePrefixes = ["용량:", "Size:"]
}

enum KakaoRows {
    // MARK: Labels

    private static let timeRE = try! NSRegularExpression(
        pattern: #"^(?:(?:오전|오후|AM|PM)\s*)?\d{1,2}:\d{2}(?:\s*(?:AM|PM))?$"#, options: [.caseInsensitive])
    private static let koreanDateRE = try! NSRegularExpression(pattern: #"^(\d{4})년 (\d{1,2})월 (\d{1,2})일 \S+요일$"#)
    private static let englishDateRE = try! NSRegularExpression(
        pattern: #"^(?:[A-Z][a-z]+,\s+)?([A-Z][a-z]+)\s+(\d{1,2}),\s+(\d{4})$"#)
    private static let dottedRE = try! NSRegularExpression(pattern: #"(\d{4})\.\s*(\d{1,2})\.\s*(\d{1,2})\.?"#)
    private static let months = ["January", "February", "March", "April", "May", "June", "July", "August",
                                 "September", "October", "November", "December"]

    private static func whole(_ re: NSRegularExpression, _ s: String) -> [String]? {
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
    }

    static func isTime(_ s: String) -> Bool { whole(timeRE, s.trimmingCharacters(in: .whitespaces)) != nil }

    /// "오후 10:48" from a time label, also when the unread count follows ("오후 10:48, 안읽음 5").
    static func labelTime(_ label: String) -> String? {
        let first = label.components(separatedBy: ", ").first?.trimmingCharacters(in: .whitespaces) ?? ""
        return isTime(first) ? first : nil
    }

    /// 5 from "안읽음 5", "Unread 5" or "오후 10:48, 안읽음 5".
    static func labelUnread(_ label: String) -> Int? {
        for piece in label.components(separatedBy: ", ") {
            let p = piece.trimmingCharacters(in: .whitespaces)
            for prefix in KakaoLabels.unreadPrefixes where p.hasPrefix(prefix) {
                return Int(p.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }

    private static func iso(_ y: String, _ m: Int, _ d: Int) -> String? {
        guard (1...12).contains(m), (1...31).contains(d), y.count == 4 else { return nil }
        return String(format: "%@-%02d-%02d", y, m, d)
    }

    /// "2026-11-23" from "2026년 11월 23일 월요일" or "Monday, November 23, 2026".
    static func separatorDate(_ label: String) -> String? {
        if let c = whole(koreanDateRE, label), let m = Int(c[2]), let d = Int(c[3]) { return iso(c[1], m, d) }
        if let c = whole(englishDateRE, label), let mi = months.firstIndex(of: c[1]), let d = Int(c[2]) {
            return iso(c[3], mi + 1, d)
        }
        return nil
    }

    static func dottedDate(_ s: String) -> String? {
        let ns = s as NSString
        guard let m = dottedRE.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)),
              let mo = Int(ns.substring(with: m.range(at: 2))), let d = Int(ns.substring(with: m.range(at: 3))) else { return nil }
        return iso(ns.substring(with: m.range(at: 1)), mo, d)
    }

    /// Kinds of centered system notices by their fixed wording: (type, phrase, suffix after the
    /// person's name). Order matters: the first match wins.
    private static let systemPatterns: [(String, String, String?)] = [
        ("notice", "공지가 등록되었습니다", nil),
        ("deleted", "삭제되었습니다", nil),
        ("hidden", "가렸습니다", nil),
        ("kick", "님을 내보냈습니다", "님을 내보냈습니다"),
        ("leave", "님이 나갔습니다", "님이 나갔습니다"),
        ("leave", "나갔습니다", nil),
        ("join", "님이 들어왔습니다", "님이 들어왔습니다"),
        ("invite", "초대했습니다", nil),
        ("role", "님이 부방장이 되었습니다", "님이 부방장이 되었습니다"),
        ("role", "님이 방장이 되었습니다", "님이 방장이 되었습니다"),
        ("role", "되었습니다", nil),
        ("deleted", "This message has been deleted", nil),
        ("leave", " left this chatroom", " left this chatroom"),
        ("leave", " has left", " has left"),
        ("join", " joined this chatroom", " joined this chatroom"),
        ("join", " has joined", " has joined"),
        ("invite", " invited ", nil),
    ]

    static func systemNotice(_ text: String) -> (String, String?)? {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for (kind, phrase, suffix) in systemPatterns where line.contains(phrase) {
            var target: String? = nil
            if let suffix, let r = line.range(of: suffix) {
                var head = line[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
                for actor in ["방장이 ", "부방장이 ", "관리자가 ", "팀장이 "] where head.hasPrefix(actor) {
                    head = String(head.dropFirst(actor.count)).trimmingCharacters(in: .whitespaces)
                }
                if !head.isEmpty && head.utf8.count <= 200 { target = head }
            }
            return (kind, target)
        }
        return nil
    }

    // MARK: Layout

    /// The user's own bubbles end 12–18 pt from the transcript's right edge; others' start after
    /// the 60 pt avatar column.
    static func ownSideLayout(tableX: Double, tableW: Double, x: Double, w: Double) -> Bool {
        let rightGap = (tableX + tableW) - (x + w)
        return rightGap <= 24 && x - tableX > 64
    }

    /// A system notice sits in the middle of the transcript.
    static func centeredLayout(tableX: Double, tableW: Double, x: Double, w: Double) -> Bool {
        abs((x + w / 2) - (tableX + tableW / 2)) <= 12
    }

    // MARK: Row shape

    struct Shape: Equatable {
        var empty = false, separator = false, profile = false, hasTime = false, noticeWording = false
    }

    enum LayoutNeed { case none, ownSide, centered, both }

    /// The sender name: the static text right after the profile button. User-controlled (a name
    /// may read "수정됨" or "12:30"), so it is never parsed as a time, edited mark or count.
    static func nameSlot(_ c: [KakaoPart]) -> Int? {
        guard let i = c.firstIndex(where: { $0.role == "AXButton" && KakaoLabels.profile.contains($0.desc) }),
              i + 1 < c.count, c[i + 1].role == "AXStaticText" else { return nil }
        return i + 1
    }

    /// A file's name: the first static text after the file group (also user-controlled).
    static func fileNameSlot(_ c: [KakaoPart]) -> Int? {
        guard let g = c.firstIndex(where: { $0.role == "AXGroup" && KakaoLabels.file.contains($0.desc) }) else { return nil }
        return c[(g + 1)...].firstIndex { $0.role == "AXStaticText" }
    }

    /// Static texts other than the name and a file name: where times, "수정됨" and counts are.
    static func metaStatics(_ c: [KakaoPart]) -> [String] {
        let skip = [nameSlot(c), fileNameSlot(c)]
        return c.enumerated().filter { $0.element.role == "AXStaticText" && !skip.contains($0.offset) }.map { $0.element.value }
    }

    static func shape(_ row: KakaoRawRow) -> Shape {
        let c = row.content
        var s = Shape()
        s.empty = c.isEmpty
        s.profile = c.contains { $0.role == "AXButton" && KakaoLabels.profile.contains($0.desc) }
        s.hasTime = metaStatics(c).contains { $0.split(separator: "\n").contains { labelTime(String($0)) != nil } }
        s.separator = c.count == 1 && c[0].role == "AXButton" && separatorDate(c[0].desc) != nil
        s.noticeWording = !s.profile && !s.hasTime && c.count == 1 && c[0].role == "AXTextArea"
            && systemNotice(c[0].value) != nil
        return s
    }

    /// The running context of the sender rule while walking rows in order.
    struct SenderContext {
        private enum Last { case message(endedGroup: Bool), brk }
        private var last: Last? = nil

        func need(_ s: Shape) -> LayoutNeed {
            if s.empty || s.separator { return .none }
            switch (s.noticeWording, startsGroup(s)) {
            case (true, true): return .both
            case (true, false): return .centered
            case (false, true): return .ownSide
            case (false, false): return .none
            }
        }

        /// A name-less message row here starts a group: after a row that ended its group with a
        /// time, a separator, a notice, or at the start of what was read.
        func startsGroup(_ s: Shape) -> Bool {
            if s.empty || s.separator || s.profile { return false }
            if case .message(endedGroup: false)? = last { return false }
            return true
        }

        mutating func push(_ s: Shape, centered: Bool?) {
            if s.empty { return }
            last = (s.separator || (s.noticeWording && centered == true)) ? .brk : .message(endedGroup: s.hasTime)
        }
    }

    // MARK: Messages

    /// The visible size KakaoTalk cuts a message to (UTF-16 units) and the most an emoji kept
    /// whole may run over.
    static let cutUnits = 500
    static let cutOverrun = 32

    /// One message row as JSON-ready facts. Neighbouring rows fill sender context afterwards.
    static func item(_ row: KakaoRawRow) -> [String: Any] {
        let c = row.content
        let s = shape(row)
        var bodies: [String] = [], links: [String] = []
        for p in c {
            if p.role == "AXTextArea", !p.value.isEmpty { bodies.append(p.value) }
            if p.role == "AXLink" {
                let l = [p.value, p.title].first { !$0.isEmpty }
                if let l { links.append(l) }
            }
        }
        let images = bodies.isEmpty ? c.filter { $0.role == "AXImage" } : []
        var out: [String: Any] = ["row": row.index]
        out["kind"] = !bodies.isEmpty ? "text" : !images.isEmpty ? "attachment" : "unclassified"
        out["text"] = bodies.isEmpty ? NSNull() : bodies.joined(separator: "\n") as Any
        if !images.isEmpty {
            out["attachments"] = images.map { [$0.desc, $0.title].first { !$0.isEmpty } ?? "image" }
        }
        if !links.isEmpty { out["links"] = links }

        let name = nameSlot(c)
        let sender = name.map { c[$0].value.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        out["sender"] = sender ?? NSNull() as Any
        let statics = metaStatics(c)
        let times = statics.flatMap { $0.split(separator: "\n").map(String.init) }.compactMap(labelTime)
        out["time"] = times.count == 1 ? times[0] as Any : NSNull()
        out["unread"] = statics.lazy.compactMap(labelUnread).first.map { $0 as Any } ?? NSNull()
        out["edited"] = statics.contains { KakaoLabels.edited.contains($0.trimmingCharacters(in: .whitespaces)) }
        out["truncated"] = c.contains { p in
            guard p.role == "AXTextArea", p.value.hasSuffix("…") else { return false }
            let units = p.value.dropLast().utf16.count
            return (cutUnits..<(cutUnits + cutOverrun)).contains(units)
        }

        if s.separator {
            out["kind"] = "date_separator"
            out["dateText"] = c[0].desc
            out["date"] = separatorDate(c[0].desc) ?? NSNull() as Any
            return out
        }
        if s.noticeWording && row.centered == true, let notice = systemNotice(c[0].value) {
            out["kind"] = "system"
            out["systemType"] = notice.0
            out["target"] = notice.1 ?? NSNull() as Any
            return out
        }
        if let g = c.firstIndex(where: { $0.role == "AXGroup" && KakaoLabels.file.contains($0.desc) }) {
            let rest = c[(g + 1)...]
            let fileName = rest.first { $0.role == "AXStaticText" }.map { $0.value.trimmingCharacters(in: .whitespaces) }
                .flatMap { n in n.isEmpty || (KakaoLabels.expiryPrefixes + KakaoLabels.sizePrefixes).contains { n.hasPrefix($0) } ? nil : n }
            let size = rest.lazy.compactMap { p -> String? in
                let v = p.value.trimmingCharacters(in: .whitespaces)
                return KakaoLabels.sizePrefixes.first { v.hasPrefix($0) }.map { v.dropFirst($0.count).trimmingCharacters(in: .whitespaces) }
            }.first
            let expires = rest.lazy.compactMap { p -> String? in
                let v = p.value.trimmingCharacters(in: .whitespaces)
                guard let prefix = KakaoLabels.expiryPrefixes.first(where: { v.hasPrefix($0) }) else { return nil }
                return dottedDate(String(v.dropFirst(prefix.count)))
            }.first
            out["kind"] = "file"
            out["file"] = ["name": fileName ?? NSNull() as Any, "size": size ?? NSNull() as Any, "expires": expires ?? NSNull() as Any]
        }
        return out
    }

    /// All rows as messages, in transcript order, with the facts that need neighbours: the date
    /// from the latest separator above, isSelf, the group's sender (`from`) and how it was known.
    static func messages(_ rows: [KakaoRawRow]) -> [[String: Any]] {
        var items = rows.map(item)
        var date: (String, String?)? = nil
        var ctx = SenderContext()
        var prev: (isSelf: Bool?, from: Any)? = nil
        var group: [Int] = []
        func flush(_ time: Any) {
            for i in group { items[i]["groupTime"] = time }
            group.removeAll()
        }
        for (i, row) in rows.enumerated() {
            let s = shape(row)
            let starts = ctx.startsGroup(s)
            ctx.push(s, centered: row.centered)
            if s.empty { items[i]["empty"] = true }
            if s.separator {
                date = (items[i]["dateText"] as? String ?? "", items[i]["date"] as? String)
            } else if let d = date {
                items[i]["dateText"] = d.0
                items[i]["date"] = d.1 ?? NSNull() as Any
            }
            let kind = items[i]["kind"] as? String
            if s.empty || kind == "date_separator" || kind == "system" {
                if !s.empty { flush(NSNull()); prev = nil }
                continue
            }
            let sender = items[i]["sender"] ?? NSNull()
            var isSelf: Bool? = nil
            var from: Any = NSNull()
            var source: Any = NSNull()
            if s.profile {
                isSelf = false; from = sender; source = "row"
            } else if starts {
                switch row.ownSide {
                case true?: isSelf = true; source = "self_layout"
                case false?: isSelf = false; source = "not_own_layout"
                case nil: break
                }
            } else if let p = prev {
                isSelf = p.isSelf; from = p.from; source = "inherited"
            }
            items[i]["isSelf"] = isSelf.map { $0 as Any } ?? NSNull()
            items[i]["from"] = from
            items[i]["senderSource"] = source
            if s.profile || starts { flush(NSNull()) }
            group.append(i)
            if s.hasTime { flush(items[i]["time"] ?? NSNull()) }
            prev = (isSelf, from)
        }
        flush(NSNull())
        return items.filter { $0["empty"] == nil }
    }

    // MARK: Room list

    /// Splits a known room-type prefix ("팀채팅, A") off a room-list name: (type, title).
    static func splitRoomType(_ name: String) -> (String?, String) {
        for (label, kind) in KakaoLabels.roomTypes where name.hasPrefix(label + ", ") {
            let rest = String(name.dropFirst(label.count + 2))
            if !rest.isEmpty { return (kind, rest) }
        }
        return (nil, name)
    }

    /// "오후 1:42", "어제", "11월 3일", "2025. 11. 3.", "2:25 PM", "Yesterday", "Dec 6", "12/6/25".
    static func looksLikeRoomTime(_ t: String) -> Bool {
        if isTime(t) || ["어제", "Yesterday"].contains(t) { return true }
        let monthDay = try! NSRegularExpression(pattern: #"^(?:[A-Z][a-z]{2,8}\.? \d{1,2}(?:, \d{4})?|\d{1,2}월 \d{1,2}일)$"#)
        if whole(monthDay, t) != nil { return true }
        let digits = t.contains { $0.isNumber }
        return digits && t.allSatisfy { $0.isNumber || ". /-".contains($0) }
    }

    /// The facts of one room-list cell from its static texts (the first is the name, never
    /// interpreted) and their identifiers: member count, unread count and last activity.
    static func roomFacts(labels: [KakaoPart]) -> (members: Int?, unread: Int?, time: String?) {
        var members: Int? = nil, unread: Int? = nil, time: String? = nil
        for p in labels.dropFirst() {
            let v = p.value.trimmingCharacters(in: .whitespaces)
            if let n = labelUnread(v) { unread = n; continue }
            let id = p.ident.lowercased()
            if id.contains("unread") || id.contains("badge") { if let n = Int(v.replacingOccurrences(of: ",", with: "")) { unread = n }; continue }
            if v.hasSuffix("명"), let n = Int(v.dropLast().replacingOccurrences(of: ",", with: "")) { members = n; continue }
            if p.ident == "Count Label", let n = Int(v.replacingOccurrences(of: ",", with: "")) { members = n; continue }
            let first = v.components(separatedBy: ", ").first ?? v
            if looksLikeRoomTime(first) { time = first }
        }
        return (members, unread, time)
    }
}
