import AppKit
import Darwin
import Foundation
import SQLite3

enum WhatsAppAccess {
    enum Failure: Error {
        case notFound, schemaChanged
    }

    struct Options: Decodable {
        var hidden: [Int64]? = nil
        var hideShort: Bool? = nil
        var groups: Bool? = nil
        var limit: Int? = nil
        var query: String? = nil
        var q: String? = nil
        var width: Int? = nil
        var person: String? = nil

        private enum CodingKeys: String, CodingKey {
            case hidden, groups, limit, query, q, width, person
            case hideShort = "hide_short"
        }
    }

    enum State: String, Encodable {
        case ready, notInstalled = "not_installed", loggedOut = "logged_out", appClosed = "app_closed"
        case schemaChanged = "schema_changed"
    }

    struct Status: Encodable {
        let access: String
        let state: State
        var error: String? = nil
    }

    struct ChatPage: Encodable {
        let chats: [Chat]
        let state: State
    }

    struct Chat: Encodable {
        let chat: Int64
        let name: String
        let group: Bool
        let people: [MessagesAccess.Person]
        let last: Double
        let unread: Int64
        let preview: String
    }

    struct Message: Encodable {
        let id: Int64
        let time: Double
        let from: String
        let person: String?
        let text: String
    }

    struct ReadPage: Encodable {
        let messages: [Message]
        let older: Int64?
        let state: State
    }

    struct SearchHit: Encodable {
        let chat: Int64
        let chatName: String
        let id: Int64
        let time: Double
        let from: String
        let person: String?
        let snippet: String
    }

    struct SearchPage: Encodable {
        let results: [SearchHit]
        let more: Bool
        let state: State
    }

    private struct Session {
        let id: Int64
        let jid: String
        let name: String
        let last: Double
        let unread: Int64

        var group: Bool { jid.hasSuffix("@g.us") }
        var regular: Bool { group || jid.hasSuffix("@s.whatsapp.net") || jid.hasSuffix("@lid") }
    }

    private struct Member {
        let jid: String
        let name: String
    }

    private struct Directory {
        var contacts: [String: String] = [:]
        var phonesByLID: [String: String] = [:]
        var lidNames: [String: String] = [:]
        var pushNames: [String: String] = [:]
        var members: [Int64: Member] = [:]
        var ids: [String: String] = [:]

        func identity(_ jid: String) -> String { phonesByLID[jid] ?? jid }

        func person(_ jid: String, fallback: String = "") -> MessagesAccess.Person {
            let key = identity(jid)
            let name = contacts[jid] ?? contacts[key] ?? lidNames[jid] ?? lidNames[key]
                ?? pushNames[jid] ?? pushNames[key] ?? displayName(fallback) ?? unknownName(key)
            return MessagesAccess.Person(id: ids[key] ?? "", name: name)
        }

        func sender(_ row: OpaquePointer?, session: Session) -> MessagesAccess.Person {
            if sqlite3_column_int(row, 3) != 0 { return MessagesAccess.Person(id: "me", name: "Me") }
            let member = members[sqlite3_column_int64(row, 6)]
            let from = normalizeJID(SQLiteCopy.text(row, 5))
            let jid = member?.jid ?? (session.group ? from : session.jid)
            let storedName = SQLiteCopy.text(row, 7)
            let fallback = session.group
                ? (displayName(member?.name ?? "") ?? displayName(storedName) ?? "")
                : (displayName(session.name) ?? displayName(storedName) ?? "")
            return person(jid, fallback: fallback)
        }
    }

    private static let prefix = "aiface-whatsapp."
    private static let bundleID = "net.whatsapp.WhatsApp"
    private static let expectedSessionColumns = [
        "Z_PK", "ZCONTACTJID", "ZPARTNERNAME", "ZLASTMESSAGEDATE", "ZUNREADCOUNT", "ZREMOVED",
    ]
    private static let expectedMessageColumns = [
        "Z_PK", "ZCHATSESSION", "ZISFROMME", "ZTEXT", "ZMESSAGEDATE", "ZFROMJID", "ZGROUPMEMBER", "ZPUSHNAME",
    ]
    private static let messageFields = """
        Z_PK, ZCHATSESSION, ZMESSAGEDATE, ZISFROMME, ZTEXT, ZFROMJID, ZGROUPMEMBER, ZPUSHNAME
        """
    private static let appleEpoch = Date(timeIntervalSinceReferenceDate: 0).timeIntervalSince1970

    private static var source: URL? {
        #if AIFACE_TESTS
        guard let path = ProcessInfo.processInfo.environment["AIFACE_WHATSAPP_DIR"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
        #else
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: home), isDirectory: true)
            .appendingPathComponent("Library/Group Containers/group.net.whatsapp.WhatsApp.shared", isDirectory: true)
        #endif
    }

    private static var running: Bool {
        #if AIFACE_TESTS
        return ProcessInfo.processInfo.environment["AIFACE_WHATSAPP_RUNNING"] == "1"
        #else
        return !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
        #endif
    }

    private static var installed: Bool {
        #if AIFACE_TESTS
        return running || ProcessInfo.processInfo.environment["AIFACE_WHATSAPP_INSTALLED"] == "1"
        #else
        return running || NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
        #endif
    }

    static func errorName(_ error: Error) -> String {
        switch error {
        case Failure.notFound: return "not_found"
        case Failure.schemaChanged: return "schema_changed"
        default:
            let name = SQLiteCopy.errorName(error)
            if name == "db_error" {
                if let failure = error as? SQLiteCopy.SQLiteFailure,
                   [SQLITE_ERROR, SQLITE_CORRUPT, SQLITE_NOTADB].contains(failure.primaryCode) {
                    return "schema_changed"
                }
                return "db_busy"
            }
            return name
        }
    }

    private static func withDatabase<T>(_ read: (OpaquePointer?, Directory, State) throws -> T) throws -> T {
        SQLiteCopy.removeLeftoverCopies(prefix: prefix)
        guard let source else { throw SQLiteCopy.SourceFailure.missing }
        let main = source.appendingPathComponent("ChatStorage.sqlite")
        guard try SQLiteCopy.stamp(main) != nil else { throw SQLiteCopy.SourceFailure.missing }
        let optional = try ["ContactsV2.sqlite", "LID.sqlite"].map { source.appendingPathComponent($0) }
            .filter { try SQLiteCopy.stamp($0) != nil }

        return try SQLiteCopy.withSnapshots([main] + optional, prefix: prefix, copySharedMemory: true) { copies in
            #if AIFACE_TESTS
            if ProcessInfo.processInfo.environment["AIFACE_WHATSAPP_HOLD_COPY"] == "1" {
                FileHandle.standardError.write(Data("copied\n".utf8))
                Thread.sleep(forTimeInterval: 30)
            }
            #endif
            return try SQLiteCopy.withConnection(to: copies[0], mode: .readOnlyCopy) { db in
                _ = try hasColumns(db, "ZWACHATSESSION", expectedSessionColumns)
                _ = try hasColumns(db, "ZWAMESSAGE", expectedMessageColumns)
                var directory = Directory()
                for copy in copies.dropFirst() {
                    try SQLiteCopy.withConnection(to: copy, mode: .readOnlyCopy) { auxiliary in
                        switch copy.lastPathComponent {
                        case "ContactsV2.sqlite": try loadContacts(auxiliary, into: &directory)
                        case "LID.sqlite": try loadLIDs(auxiliary, into: &directory)
                        default: break
                        }
                    }
                }
                try loadLIDs(db, into: &directory)
                try loadNames(db, into: &directory)
                let hasSession = try SQLiteCopy.withStatement(db, """
                    SELECT 1 FROM ZWACHATSESSION WHERE Z_PK > 0 AND COALESCE(ZCONTACTJID, '') != '' LIMIT 1
                    """, SQLiteCopy.nextRow)
                let state: State = !hasSession ? .loggedOut : running ? .ready : .appClosed
                return try read(db, directory, state)
            }
        }
    }

    static func status() -> Status {
        do {
            return try withDatabase { _, _, state in Status(access: "allowed", state: state) }
        } catch {
            let name = errorName(error)
            switch name {
            case "missing": return Status(access: "missing", state: installed ? .loggedOut : .notInstalled)
            case "no_access": return Status(access: "denied", state: running ? .ready : .appClosed, error: name)
            case "schema_changed": return Status(access: "allowed", state: .schemaChanged, error: name)
            default: return Status(access: "error", state: running ? .ready : .appClosed, error: name)
            }
        }
    }

    private static func hasColumns(
        _ db: OpaquePointer?, _ table: String, _ needed: [String], optional: Bool = false
    ) throws -> Bool {
        let columns = try SQLiteCopy.withStatement(db, "PRAGMA table_info(\(table))") { row in
            var names = Set<String>()
            while try SQLiteCopy.nextRow(row) { names.insert(SQLiteCopy.text(row, 1).uppercased()) }
            return names
        }
        if optional && columns.isEmpty { return false }
        guard columns.isSuperset(of: needed) else { throw Failure.schemaChanged }
        return true
    }

    private static func loadContacts(_ db: OpaquePointer?, into directory: inout Directory) throws {
        let columns = ["ZFULLNAME", "ZGIVENNAME", "ZWHATSAPPID", "ZLID", "ZPHONENUMBER"]
        guard try hasColumns(db, "ZWAADDRESSBOOKCONTACT", columns, optional: true) else { return }
        try SQLiteCopy.withStatement(db, "SELECT \(columns.joined(separator: ",")) FROM ZWAADDRESSBOOKCONTACT") { row in
            while try SQLiteCopy.nextRow(row) {
                guard let name = displayName(SQLiteCopy.text(row, 0)) ?? displayName(SQLiteCopy.text(row, 1)) else { continue }
                for key in [phoneJID(SQLiteCopy.text(row, 4)), lidJID(SQLiteCopy.text(row, 3)),
                            phoneJID(SQLiteCopy.text(row, 2))] where !key.isEmpty {
                    directory.contacts[key] = name
                }
            }
        }
    }

    private static func loadLIDs(_ db: OpaquePointer?, into directory: inout Directory) throws {
        if try hasColumns(db, "ZWAPHONENUMBERLIDPAIR", ["ZLID", "ZPHONENUMBER"], optional: true) {
            try SQLiteCopy.withStatement(db, "SELECT ZLID, ZPHONENUMBER FROM ZWAPHONENUMBERLIDPAIR") { row in
                while try SQLiteCopy.nextRow(row) {
                    let lid = lidJID(SQLiteCopy.text(row, 0)), phone = phoneJID(SQLiteCopy.text(row, 1))
                    if !lid.isEmpty, !phone.isEmpty { directory.phonesByLID[lid] = phone }
                }
            }
        }
        if try hasColumns(db, "ZWALIDPROPERTIES", ["ZLID", "ZDISPLAYNAME"], optional: true) {
            try SQLiteCopy.withStatement(db, "SELECT ZLID, ZDISPLAYNAME FROM ZWALIDPROPERTIES") { row in
                while try SQLiteCopy.nextRow(row) {
                    let lid = lidJID(SQLiteCopy.text(row, 0))
                    if !lid.isEmpty, let name = displayName(SQLiteCopy.text(row, 1)) {
                        directory.lidNames[lid] = name
                        directory.lidNames[directory.identity(lid)] = name
                    }
                }
            }
        }
    }

    private static func loadNames(_ db: OpaquePointer?, into directory: inout Directory) throws {
        for (lid, phone) in directory.phonesByLID {
            if directory.contacts[phone] == nil { directory.contacts[phone] = directory.contacts[lid] }
            if directory.lidNames[phone] == nil { directory.lidNames[phone] = directory.lidNames[lid] }
        }
        if try hasColumns(db, "ZWAPROFILEPUSHNAME", ["ZJID", "ZPUSHNAME"], optional: true) {
            try SQLiteCopy.withStatement(db, "SELECT ZJID, ZPUSHNAME FROM ZWAPROFILEPUSHNAME") { row in
                while try SQLiteCopy.nextRow(row) {
                    let jid = normalizeJID(SQLiteCopy.text(row, 0))
                    if !jid.isEmpty, let name = displayName(SQLiteCopy.text(row, 1)) {
                        directory.pushNames[jid] = name
                        directory.pushNames[directory.identity(jid)] = name
                    }
                }
            }
        }
        if try hasColumns(db, "ZWAGROUPMEMBER", ["Z_PK", "ZMEMBERJID", "ZCONTACTNAME", "ZFIRSTNAME"], optional: true) {
            try SQLiteCopy.withStatement(db, """
                SELECT Z_PK, ZMEMBERJID, ZCONTACTNAME, ZFIRSTNAME FROM ZWAGROUPMEMBER WHERE Z_PK > 0 ORDER BY Z_PK
                """) { row in
                while try SQLiteCopy.nextRow(row) {
                    let id = sqlite3_column_int64(row, 0), jid = normalizeJID(SQLiteCopy.text(row, 1))
                    guard !jid.isEmpty else { continue }
                    let name = displayName(SQLiteCopy.text(row, 2)) ?? displayName(SQLiteCopy.text(row, 3)) ?? ""
                    directory.members[id] = Member(jid: jid, name: name)
                    let key = directory.identity(jid)
                    // Group member and chat primary keys are from different tables.
                    if directory.ids[key] == nil { directory.ids[key] = "wp\(UInt64(id) * 2 + 1)" }
                }
            }
        }
    }

    private static func normalizeJID(_ address: String) -> String {
        let parts = address.lowercased().trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "@")
        guard parts.count == 2, let user = parts[0].split(separator: ":").first else { return "" }
        return "\(user)@\(parts[1] == "c.us" ? "s.whatsapp.net" : String(parts[1]))"
    }

    private static func phoneJID(_ address: String) -> String {
        if address.contains("@") { return normalizeJID(address) }
        let digits = address.filter(\.isASCII).filter(\.isNumber)
        return digits.isEmpty ? "" : "\(digits)@s.whatsapp.net"
    }

    private static func lidJID(_ address: String) -> String {
        if address.contains("@") { return normalizeJID(address) }
        let lid = address.trimmingCharacters(in: .whitespacesAndNewlines)
        return !lid.isEmpty && lid.allSatisfy(\.isNumber) ? "\(lid)@lid" : ""
    }

    private static func unknownName(_ jid: String) -> String {
        let number = jid.split(separator: "@").first ?? ""
        guard jid.hasSuffix("@s.whatsapp.net"), number.count > 4, number.allSatisfy(\.isNumber) else {
            return "unknown number"
        }
        return "unknown number (…\(number.suffix(4)))"
    }

    private static let jidPattern = try! NSRegularExpression(
        pattern: #"(?i)[\p{L}\p{N}_.:+-]+@(?:s\.whatsapp\.net|c\.us|g\.us|lid|broadcast|newsletter|hosted(?:\.lid)?)(?![\p{L}\p{N}_-])"#)
    private static let storedMetadata = try! NSRegularExpression(pattern: #"^\+?[A-Za-z0-9+/]{12,}={1,2}$"#)

    private static func sanitized(_ text: String) -> String {
        let visible = String(String.UnicodeScalarView(text.unicodeScalars.filter {
            $0.properties.generalCategory != .format
        }))
        let withoutJIDs = jidPattern.stringByReplacingMatches(
            in: visible, range: NSRange(visible.startIndex..., in: visible), withTemplate: "[대화 ID]")
        return MessagesAccess.redacted(withoutJIDs)
    }

    private static func displayName(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // Some macOS builds store encoded metadata in ZPUSHNAME / ZFIRSTNAME.
        guard storedMetadata.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) == nil else {
            return nil
        }
        let name = sanitized(trimmed).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard name.contains(where: \.isLetter), !name.contains("[대화 ID]"),
              !name.contains("[이메일]"), !name.contains("[전화번호]") else { return nil }
        return String(name.prefix(120))
    }

    private static func sessions(
        _ db: OpaquePointer?, directory: inout Directory, options: Options
    ) throws -> [Session] {
        let hidden = Set(options.hidden ?? [])
        return try SQLiteCopy.withStatement(db, """
            SELECT Z_PK, ZCONTACTJID, ZPARTNERNAME, ZLASTMESSAGEDATE, ZUNREADCOUNT
            FROM ZWACHATSESSION WHERE Z_PK > 0 AND COALESCE(ZREMOVED, 0) = 0
            ORDER BY ZLASTMESSAGEDATE DESC, Z_PK DESC
            """) { row in
            var result: [Session] = []
            while try SQLiteCopy.nextRow(row) {
                let id = sqlite3_column_int64(row, 0)
                let jid = normalizeJID(SQLiteCopy.text(row, 1))
                let session = Session(id: id, jid: jid, name: SQLiteCopy.text(row, 2),
                                      last: sqlite3_column_double(row, 3), unread: sqlite3_column_int64(row, 4))
                guard session.regular, !hidden.contains(id), options.groups != false || !session.group else { continue }
                if !session.group {
                    let key = directory.identity(jid)
                    let local = key.split(separator: "@").first ?? ""
                    if options.hideShort == true, key.hasSuffix("@s.whatsapp.net"), (5...6).contains(local.count),
                       local.allSatisfy(\.isNumber) { continue }
                    directory.ids[key] = "wp\(UInt64(id) * 2)"
                }
                result.append(session)
            }
            return result
        }
    }

    private static func participants(_ db: OpaquePointer?, session: Session, directory: Directory) throws -> [MessagesAccess.Person] {
        if !session.group { return [directory.person(session.jid, fallback: session.name)] }
        return try SQLiteCopy.withStatement(db, """
            SELECT ZGROUPMEMBER, ZFROMJID, ZPUSHNAME FROM ZWAMESSAGE
            WHERE ZCHATSESSION = ?1 AND COALESCE(ZISFROMME, 0) = 0
            GROUP BY ZGROUPMEMBER, ZFROMJID ORDER BY MAX(ZMESSAGEDATE) DESC LIMIT 100
            """) { row in
            try SQLiteCopy.check(sqlite3_bind_int64(row, 1, session.id))
            var result: [MessagesAccess.Person] = [], seen = Set<String>()
            while try SQLiteCopy.nextRow(row) {
                let member = directory.members[sqlite3_column_int64(row, 0)]
                let jid = member?.jid ?? normalizeJID(SQLiteCopy.text(row, 1))
                guard !jid.isEmpty, jid != session.jid, seen.insert(directory.identity(jid)).inserted else { continue }
                result.append(directory.person(jid, fallback: displayName(member?.name ?? "") ?? SQLiteCopy.text(row, 2)))
            }
            return result
        }
    }

    private static func chatName(_ session: Session, directory: Directory) -> String {
        if session.group { return displayName(session.name) ?? "Group chat" }
        return directory.person(session.jid, fallback: session.name).name
    }

    private static func preview(_ db: OpaquePointer?, chat: Int64) throws -> String {
        try SQLiteCopy.withStatement(db, """
            SELECT ZTEXT FROM ZWAMESSAGE WHERE ZCHATSESSION = ?1
            ORDER BY ZMESSAGEDATE DESC, Z_PK DESC LIMIT 1
            """) { row in
            try SQLiteCopy.check(sqlite3_bind_int64(row, 1, chat))
            guard try SQLiteCopy.nextRow(row) else { return "" }
            return String(sanitized(SQLiteCopy.text(row, 0)).prefix(8_000))
        }
    }

    static func chats(days: Int, options: Options) throws -> ChatPage {
        try withDatabase { db, directory, state in
            var directory = directory
            let sessions = try sessions(db, directory: &directory, options: options)
            let limit = min(options.limit ?? 300, 300)
            let start = Date().timeIntervalSinceReferenceDate - Double(days) * 86_400
            let query = options.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var chats: [Chat] = []
            for session in sessions where session.last.isFinite && session.last >= start {
                if chats.count >= limit { break }
                let name = chatName(session, directory: directory)
                let people = try participants(db, session: session, directory: directory)
                guard query.isEmpty || MessagesAccess.visibleMatch(name, query) != nil
                        || people.contains(where: { MessagesAccess.visibleMatch($0.name, query) != nil }) else { continue }
                chats.append(Chat(chat: session.id, name: name, group: session.group, people: people,
                                  last: session.last + appleEpoch, unread: max(0, session.unread),
                                  preview: try preview(db, chat: session.id)))
            }
            return ChatPage(chats: chats, state: state)
        }
    }

    static func read(chat: Int64, limit: Int, before: Int64?, options: Options) throws -> ReadPage {
        try withDatabase { db, directory, state in
            var directory = directory
            let sessions = try sessions(db, directory: &directory, options: options)
            guard let session = sessions.first(where: { $0.id == chat }) else { throw Failure.notFound }
            let cutoff = try before.map { id in
                try SQLiteCopy.withStatement(db, """
                    SELECT ZMESSAGEDATE FROM ZWAMESSAGE WHERE Z_PK = ?1 AND ZCHATSESSION = ?2
                    """) { row in
                    try SQLiteCopy.check(sqlite3_bind_int64(row, 1, id))
                    try SQLiteCopy.check(sqlite3_bind_int64(row, 2, chat))
                    guard try SQLiteCopy.nextRow(row), sqlite3_column_type(row, 0) != SQLITE_NULL else {
                        throw Failure.notFound
                    }
                    return sqlite3_column_double(row, 0)
                }
            }
            return try SQLiteCopy.withStatement(db, """
                SELECT \(messageFields) FROM ZWAMESSAGE
                WHERE ZCHATSESSION = ?1 AND Z_PK > 0 AND ZMESSAGEDATE IS NOT NULL
                  AND (?2 IS NULL OR (ZMESSAGEDATE, Z_PK) < (?2, ?3))
                ORDER BY ZMESSAGEDATE DESC, Z_PK DESC LIMIT ?4
                """) { row in
                try SQLiteCopy.check(sqlite3_bind_int64(row, 1, chat))
                if let cutoff, let before {
                    try SQLiteCopy.check(sqlite3_bind_double(row, 2, cutoff))
                    try SQLiteCopy.check(sqlite3_bind_int64(row, 3, before))
                }
                try SQLiteCopy.check(sqlite3_bind_int(row, 4, Int32(limit + 1)))
                var messages: [Message] = []
                var older: Int64?
                while try SQLiteCopy.nextRow(row) {
                    if messages.count == limit {
                        older = messages.last?.id
                        break
                    }
                    let time = sqlite3_column_double(row, 2)
                    guard time.isFinite else { continue }
                    let sender = directory.sender(row, session: session)
                    messages.append(Message(id: sqlite3_column_int64(row, 0), time: time + appleEpoch,
                                            from: sender.name, person: externalID(sender),
                                            text: String(sanitized(SQLiteCopy.text(row, 4)).prefix(8_000))))
                }
                return ReadPage(messages: messages.reversed(), older: older, state: state)
            }
        }
    }

    private static func externalID(_ person: MessagesAccess.Person) -> String? {
        person.id == "me" || person.id.isEmpty ? nil : person.id
    }

    static func search(days: Int, query: String, options: Options) throws -> SearchPage {
        try withDatabase { db, directory, state in
            var directory = directory
            let sessions = try sessions(db, directory: &directory, options: options)
            let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
            let limit = min(options.limit ?? 30, 200)
            let width = min(max(options.width ?? 160, 40), 2_000)
            let filter = options.person?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let personID = filter.lowercased()
            let byPersonID = personID.range(of: #"^wp[0-9]+$"#, options: .regularExpression) != nil
            func matchesPerson(_ person: MessagesAccess.Person) -> Bool {
                if filter.isEmpty { return true }
                if byPersonID || personID == "me" { return person.id == personID }
                return MessagesAccess.visibleMatch(person.name, filter) != nil
            }
            if !filter.isEmpty, personID != "me" {
                var known = false
                for session in sessions {
                    if try participants(db, session: session, directory: directory).contains(where: matchesPerson) {
                        known = true
                        break
                    }
                }
                guard known else { throw Failure.notFound }
            }
            let now = Date().timeIntervalSinceReferenceDate
            return try SQLiteCopy.withStatement(db, """
                SELECT \(messageFields) FROM ZWAMESSAGE
                WHERE Z_PK > 0 AND ZMESSAGEDATE BETWEEN ?1 AND ?2 AND COALESCE(ZTEXT, '') != ''
                ORDER BY ZMESSAGEDATE DESC, Z_PK DESC
                """) { row in
                try SQLiteCopy.check(sqlite3_bind_double(row, 1, now - Double(days) * 86_400))
                try SQLiteCopy.check(sqlite3_bind_double(row, 2, now))
                var results: [SearchHit] = []
                guard limit > 0 else { return SearchPage(results: [], more: false, state: state) }
                while try SQLiteCopy.nextRow(row) {
                    let chat = sqlite3_column_int64(row, 1)
                    guard let session = byID[chat] else { continue }
                    let sender = directory.sender(row, session: session)
                    guard matchesPerson(sender) || (!session.group && personID != "me" && !filter.isEmpty
                        && matchesPerson(directory.person(session.jid, fallback: session.name))) else { continue }
                    let raw = SQLiteCopy.text(row, 4).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    guard raw.range(of: query, options: .caseInsensitive, locale: .current) != nil else { continue }
                    let text = sanitized(raw)
                    guard let match = MessagesAccess.visibleMatch(text, query) else { continue }
                    if results.count == limit { return SearchPage(results: results, more: true, state: state) }
                    results.append(SearchHit(chat: chat, chatName: chatName(session, directory: directory),
                                             id: sqlite3_column_int64(row, 0),
                                             time: sqlite3_column_double(row, 2) + appleEpoch, from: sender.name,
                                             person: externalID(sender), snippet: MessagesAccess.snippet(text, around: match, width: max(width, query.count))))
                }
                return SearchPage(results: results, more: false, state: state)
            }
        }
    }
}

enum WhatsAppCLI {
    static func run(_ args: [String]) -> Int32 {
        if args == ["status"] { return output(WhatsAppAccess.status()) }
        guard let command = args.first, ["chats", "read", "search"].contains(command), args.count >= 2 else {
            return output(["error": "usage"])
        }
        let read = command == "read" ? readArguments(Array(args.dropFirst())) : nil
        let days = args.count == 2 ? Int(args[1]) : nil
        guard read != nil || (command != "read" && days.map { (1...60).contains($0) } == true) else {
            return output(["error": "usage"])
        }
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let options = input.isEmpty ? WhatsAppAccess.Options()
            : try? JSONDecoder().decode(WhatsAppAccess.Options.self, from: input)
        guard let options, (options.limit ?? 0) >= 0 else { return output(["error": "usage"]) }
        do {
            if let read {
                return try output(WhatsAppAccess.read(chat: read.chat, limit: read.limit, before: read.before, options: options))
            }
            guard let days else { return output(["error": "usage"]) }
            if command == "chats" { return try output(WhatsAppAccess.chats(days: days, options: options)) }
            guard let query = options.q?.split(whereSeparator: \.isWhitespace).joined(separator: " "),
                  (2...200).contains(query.count), options.person?.trimmingCharacters(in: .whitespacesAndNewlines) != ""
            else { return output(["error": "usage"]) }
            return try output(WhatsAppAccess.search(days: days, query: query, options: options))
        } catch {
            return output(["error": WhatsAppAccess.errorName(error)])
        }
    }

    private static func readArguments(_ args: [String]) -> (chat: Int64, limit: Int, before: Int64?)? {
        guard let first = args.first else { return nil }
        var id = first.lowercased()[...]
        if id.hasPrefix("#") { id = id.dropFirst() }
        if id.hasPrefix("w") { id = id.dropFirst() }
        guard let chat = Int64(id), chat > 0 else { return nil }
        var flags = args.dropFirst().makeIterator()
        var limit: Int?, before: Int64?
        while let flag = flags.next() {
            guard let value = flags.next(), let number = Int64(value), number > 0 else { return nil }
            switch flag {
            case "--limit" where limit == nil: limit = Int(min(number, 200))
            case "--before" where before == nil: before = number
            default: return nil
            }
        }
        return (chat, limit ?? 50, before)
    }

    private static func output<T: Encodable>(_ result: T) -> Int32 {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        guard let data = try? encoder.encode(result) else { return 1 }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0a]))
        return 0
    }
}
