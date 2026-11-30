import Darwin
import Foundation
import SQLite3

enum MessagesAccess {
    private struct SQLiteFailure: Error {
        let code: Int32

        var primaryCode: Int32 { code & 0xff }
    }

    private enum CopyFailure: Error {
        case changed
        case notRegular
    }

    private enum SourceFailure: Error {
        case missing
    }

    private static var database: URL? {
        #if AIFACE_TESTS
        guard let path = ProcessInfo.processInfo.environment["AIFACE_MESSAGES_DB"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path)
        #else
        // Foundation's home directory can be redirected by CFFIXED_USER_HOME.
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: home), isDirectory: true)
            .appendingPathComponent("Library/Messages/chat.db")
        #endif
    }

    private static func withConnection<T>(
        to database: URL, copied: Bool, _ read: (OpaquePointer?) throws -> T
    ) throws -> T {
        let uri = database.absoluteString + (copied ? "?mode=ro" : "?mode=ro&readonly_shm=1")
        var db: OpaquePointer?
        let opened = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        defer { sqlite3_close(db) }
        guard opened == SQLITE_OK else { throw SQLiteFailure(code: opened) }

        let timeout = sqlite3_busy_timeout(db, 2_000)
        guard timeout == SQLITE_OK else { throw SQLiteFailure(code: timeout) }
        let queryOnly = sqlite3_exec(db, "PRAGMA query_only=1", nil, nil, nil)
        guard queryOnly == SQLITE_OK else { throw SQLiteFailure(code: sqlite3_extended_errcode(db)) }

        return try read(db)
    }

    private static func stamp(_ url: URL) throws -> [Int64]? {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            let code = errno
            if code == ENOENT || code == ENOTDIR { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw CopyFailure.notRegular }
        return [Int64(info.st_dev), Int64(bitPattern: info.st_ino), info.st_size,
                Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec),
                Int64(info.st_ctimespec.tv_sec), Int64(info.st_ctimespec.tv_nsec)]
    }

    private static func withCopy<T>(
        of database: URL, _ read: (OpaquePointer?) throws -> T
    ) throws -> T {
        // SQLite rebuilds the transient -shm index from the WAL in the private directory.
        // Discard the copy if the live DB or WAL changes during a reset or checkpoint.
        let files = [database, URL(fileURLWithPath: database.path + "-wal")]
        let before = try files.map(stamp)
        guard before[0] != nil else { throw CopyFailure.changed }

        let fm = FileManager.default
        let template = fm.temporaryDirectory.appendingPathComponent("aiface-messages.XXXXXX")
        var path = template.path.utf8CString
        let folder = try path.withUnsafeMutableBufferPointer { buffer -> URL in
            guard let created = mkdtemp(buffer.baseAddress!) else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            return URL(fileURLWithPath: String(cString: created), isDirectory: true)
        }
        defer { try? fm.removeItem(at: folder) }

        let flags = copyfile_flags_t(COPYFILE_DATA | COPYFILE_EXCL | COPYFILE_NOFOLLOW)
        for (source, metadata) in zip(files, before) where metadata != nil {
            let destination = folder.appendingPathComponent(source.lastPathComponent)
            if copyfile(source.path, destination.path, nil, flags) != 0 {
                let code = errno
                if code == ENOENT || code == ENOTDIR { throw CopyFailure.changed }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            guard try stamp(destination) != nil else { throw CopyFailure.changed }
        }
        guard try files.map(stamp) == before else { throw CopyFailure.changed }
        return try withConnection(to: folder.appendingPathComponent(database.lastPathComponent),
                                  copied: true, read)
    }

    private static func readDatabase<T>(_ read: (OpaquePointer?) throws -> T) throws -> (T, String) {
        guard let source = database else { throw SQLiteFailure(code: SQLITE_ERROR) }
        guard try stamp(source) != nil else { throw SourceFailure.missing }
        do {
            return (try withConnection(to: source, copied: false, read), "direct")
        } catch let failure as SQLiteFailure
            where [SQLITE_READONLY, SQLITE_CANTOPEN, SQLITE_IOERR].contains(failure.primaryCode) {
            return (try withCopy(of: source, read), "copy")
        }
    }

    private static func withStatement<T>(
        _ db: OpaquePointer?, _ sql: String, _ read: (OpaquePointer?) throws -> T
    ) throws -> T {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        try check(prepared)
        return try read(statement)
    }

    private static func check(_ code: Int32) throws {
        guard code == SQLITE_OK else { throw SQLiteFailure(code: code) }
    }

    private static func nextRow(_ statement: OpaquePointer?) throws -> Bool {
        let code = sqlite3_step(statement)
        switch code {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw SQLiteFailure(code: code)
        }
    }

    private static func text(_ statement: OpaquePointer?, _ column: Int32) -> String {
        guard let bytes = sqlite3_column_text(statement, column) else { return "" }
        let length = Int(sqlite3_column_bytes(statement, column))
        return String(decoding: UnsafeBufferPointer(start: bytes, count: length), as: UTF8.self)
    }

    private static func errorName(_ error: Error) -> String {
        switch error {
        case SourceFailure.missing: return "missing"
        case CopyFailure.changed: return "db_busy"
        case CopyFailure.notRegular: return "no_access"
        case let failure as SQLiteFailure:
            switch failure.primaryCode {
            case SQLITE_PERM, SQLITE_AUTH, SQLITE_CANTOPEN, SQLITE_READONLY: return "no_access"
            case SQLITE_BUSY, SQLITE_LOCKED: return "db_busy"
            default: return "db_error"
            }
        default:
            let failure = error as NSError
            if failure.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(failure.code) {
                return "no_access"
            }
            return "db_error"
        }
    }

    static func status() -> [String: String] {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let macos = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        func result(_ access: String, opened: String = "direct") -> [String: String] {
            ["access": access, "macos": macos, "opened": opened]
        }

        do {
            let (_, opened) = try readDatabase { db in
                try withStatement(db, "SELECT 1 FROM message LIMIT 1") { statement in
                    _ = try nextRow(statement)
                }
            }
            return result("allowed", opened: opened)
        } catch {
            switch errorName(error) {
            case "missing": return result("missing")
            case "no_access": return result("denied")
            case let name: return ["error": name]
            }
        }
    }

    struct ChatOptions: Decodable {
        var hidden: [Int64]? = nil
        var hideShort: Bool? = nil
        var groups: Bool? = nil
        var limit: Int? = nil

        private enum CodingKeys: String, CodingKey {
            case hidden, groups, limit
            case hideShort = "hide_short"
        }
    }

    struct Person: Encodable {
        let id: String
        let name: String
    }

    struct Chat: Encodable {
        let chat: Int64
        var name: String
        let group: Bool
        let service: String
        let last: Double
        let unread: Int64
        var people: [Person]
        let short: Bool
        let preview: String
    }

    private static func columns(_ db: OpaquePointer?, table: String) throws -> Set<String> {
        try withStatement(db, "PRAGMA table_info(\(table))") { statement in
            var result = Set<String>()
            while try nextRow(statement) {
                result.insert(text(statement, 1).lowercased())
            }
            return result
        }
    }

    private static let freeTextRedactions: [(NSRegularExpression, String)] = [
        (try! NSRegularExpression(pattern: #"(?i)(?:imessage|sms|rcs|any);[+-];[^\s<>,"]+"#), "[대화 ID]"),
        (try! NSRegularExpression(
            pattern: #"(?:"(?:[^"\\\r\n]|\\.){0,64}"|[\p{L}\p{M}\p{N}.!#$%&'*+/=?^_\x60{|}~\-]{1,64})@"#
                + #"(?:\[[^\]\s]+\]|[\p{L}\p{M}\p{N}](?:[\p{L}\p{M}\p{N}.\-]*[\p{L}\p{M}\p{N}])?)"#
        ), "[이메일]"),
        (try! NSRegularExpression(pattern: #"(?:\+[\p{Zs}\t]*\(?|\()?\p{Nd}(?:[\p{Zs}\t().\p{Pd}]*\p{Nd}){6,}"#), "[전화번호]"),
    ]

    private static func redacted(_ value: String, guid: String) -> String {
        var result = guid.isEmpty ? value : value.replacingOccurrences(of: guid, with: "[대화 ID]")
        for (pattern, replacement) in freeTextRedactions {
            result = pattern.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result),
                                                      withTemplate: replacement)
        }
        return result
    }

    private static func personName(_ address: String, short: Bool) -> String {
        if short { return "서비스 문자 (\(address))" }
        if let at = address.lastIndex(of: "@") {
            let domain = String(address[address.index(after: at)...])
            if address != "…@\(domain)",
               domain.range(of: #"\A[\p{L}\p{M}\p{Nd}.-]+\z"#, options: .regularExpression) != nil {
                return "모르는 이메일 (…@\(redacted(domain, guid: "")))"
            }
            return "모르는 이메일"
        }
        let digits = address.filter(\.isWholeNumber)
        return digits.count > 4 ? "모르는 번호 (…\(digits.suffix(4)))" : "모르는 번호"
    }

    private static func serviceName(_ values: String...) -> String {
        for value in values {
            switch value.lowercased() {
            case "imessage": return "iMessage"
            case "sms": return "SMS"
            case "rcs": return "RCS"
            default: continue
            }
        }
        return "iMessage"
    }

    static func chats(days: Int, options: ChatOptions) throws -> [Chat] {
        let (chats, _) = try readDatabase { db in
            let message = try columns(db, table: "message")
            let chat = try columns(db, table: "chat")
            guard message.contains("date"), !chat.isEmpty else {
                throw SQLiteFailure(code: SQLITE_ERROR)
            }
            let style = chat.contains("style") ? "c.style" : "NULL"
            let displayName = chat.contains("display_name") ? "c.display_name" : "NULL"
            let guid = chat.contains("guid") ? "c.guid" : "NULL"
            let chatService = chat.contains("service_name") ? "c.service_name" : "NULL"
            let messageService = message.contains("service") ? "m.service" : "NULL"
            let preview = message.contains("text") ? "m.text" : "NULL"
            let unread = message.isSuperset(of: ["is_from_me", "is_read"]) ? """
                (SELECT COUNT(*)
                 FROM chat_message_join AS j JOIN message AS u ON u.ROWID = j.message_id
                 WHERE j.chat_id = s.chat_id AND u.is_from_me = 0 AND u.is_read = 0)
                """ : "0"

            // Keep whole seconds and subsecond nanoseconds separate for sorting without losing precision.
            // The raw date ranges allow SQLite to use the message date index for either format.
            let sql = """
                WITH recent AS (
                    SELECT j.chat_id, m.ROWID AS message_id,
                        CASE WHEN m.date > 1000000000000 THEN m.date / 1000000000 ELSE m.date END AS seconds,
                        CASE WHEN m.date > 1000000000000 THEN m.date % 1000000000 ELSE 0 END AS nanos
                    FROM message AS m JOIN chat_message_join AS j ON j.message_id = m.ROWID
                    WHERE ((m.date <= 1000000000000 AND m.date BETWEEN ?1 AND ?2)
                        OR (m.date > 1000000000000 AND m.date BETWEEN ?3 AND ?4))
                      AND j.chat_id NOT IN (SELECT value FROM json_each(?5))
                ),
                ranked AS (
                    SELECT *, ROW_NUMBER() OVER (PARTITION BY chat_id
                        ORDER BY seconds DESC, nanos DESC, message_id DESC) AS rank
                    FROM recent
                ),
                latest AS (
                    SELECT chat_id, message_id, seconds, nanos FROM ranked WHERE rank = 1
                ),
                roster AS (
                    SELECT DISTINCT j.chat_id, h.ROWID AS person_id, h.id AS address
                    FROM latest AS l
                    JOIN chat_handle_join AS j ON j.chat_id = l.chat_id
                    JOIN handle AS h ON h.ROWID = j.handle_id
                ),
                roster_size AS (
                    SELECT chat_id, COUNT(*) AS size,
                        MAX(length(address) BETWEEN 5 AND 6 AND address NOT GLOB '*[^0-9]*') AS has_short
                    FROM roster GROUP BY chat_id
                ),
                classified AS (
                    SELECT l.*, CASE \(style)
                        WHEN 43 THEN 1 WHEN 45 THEN 0 ELSE COALESCE(r.size > 1, 0)
                        END AS is_group,
                        COALESCE(r.size = 1 AND r.has_short, 0) AS single_short
                    FROM latest AS l JOIN chat AS c ON c.ROWID = l.chat_id
                    LEFT JOIN roster_size AS r ON r.chat_id = l.chat_id
                ),
                selected AS (
                    SELECT *, (is_group = 0 AND single_short) AS is_short FROM classified
                    WHERE (?6 OR is_group = 0) AND (NOT ?7 OR is_group OR NOT single_short)
                    ORDER BY seconds DESC, nanos DESC, chat_id DESC LIMIT ?8
                ),
                details AS MATERIALIZED (
                    SELECT s.*, \(displayName) AS name, \(guid) AS guid,
                        \(chatService) AS chat_service, \(messageService) AS message_service,
                        \(unread) AS unread, \(preview) AS preview
                    FROM selected AS s JOIN chat AS c ON c.ROWID = s.chat_id
                    JOIN message AS m ON m.ROWID = s.message_id
                )
                SELECT d.chat_id, d.name, d.is_group, d.chat_service, d.message_service, d.seconds,
                    d.nanos, d.unread, d.is_short, d.preview, d.guid, r.person_id, r.address
                FROM details AS d LEFT JOIN roster AS r ON r.chat_id = d.chat_id
                ORDER BY d.seconds DESC, d.nanos DESC, d.chat_id DESC, r.person_id
                """
            let now = Date().timeIntervalSinceReferenceDate
            let start = now - Double(days) * 86_400
            let hidden = String(decoding: try JSONEncoder().encode(options.hidden ?? []), as: UTF8.self)
            return try withStatement(db, sql) { statement in
                try check(sqlite3_bind_double(statement, 1, start))
                try check(sqlite3_bind_double(statement, 2, now))
                try check(sqlite3_bind_double(statement, 3, start * 1_000_000_000))
                try check(sqlite3_bind_double(statement, 4, now * 1_000_000_000))
                try check(sqlite3_bind_text(statement, 5, hidden, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)))
                try check(sqlite3_bind_int(statement, 6, (options.groups ?? true) ? 1 : 0))
                try check(sqlite3_bind_int(statement, 7, (options.hideShort ?? true) ? 1 : 0))
                try check(sqlite3_bind_int(statement, 8, Int32(max(0, min(options.limit ?? 300, 300)))))

                var chats: [Chat] = []
                while try nextRow(statement) {
                    let id = sqlite3_column_int64(statement, 0)
                    let short = sqlite3_column_int(statement, 8) != 0
                    if chats.last?.chat != id {
                        let guid = text(statement, 10)
                        let last = sqlite3_column_double(statement, 5) + 978_307_200
                            + sqlite3_column_double(statement, 6) / 1_000_000_000
                        chats.append(Chat(
                            chat: id, name: redacted(text(statement, 1), guid: guid)
                                .trimmingCharacters(in: .whitespacesAndNewlines),
                            group: sqlite3_column_int(statement, 2) != 0,
                            service: serviceName(text(statement, 4), text(statement, 3)), last: last,
                            unread: sqlite3_column_int64(statement, 7), people: [], short: short,
                            preview: String(redacted(text(statement, 9), guid: guid).prefix(8_000))
                        ))
                    }
                    if sqlite3_column_type(statement, 11) != SQLITE_NULL {
                        let person = Person(id: "p\(sqlite3_column_int64(statement, 11))",
                                            name: personName(text(statement, 12), short: short))
                        chats[chats.count - 1].people.append(person)
                    }
                }
                for index in chats.indices where chats[index].short || chats[index].name.isEmpty {
                    let chat = chats[index]
                    let names = chat.people.map(\.name).joined(separator: ", ")
                    chats[index].name = names.isEmpty ? (chat.group ? "그룹 대화" : "이름 없는 대화") : names
                }
                return chats
            }
        }
        return chats
    }

    static func chatError(_ error: Error) -> [String: String] {
        ["error": errorName(error)]
    }
}

enum MessagesCLI {
    static func run(_ args: [String]) -> Int32 {
        if args == ["status"] { return output(MessagesAccess.status()) }
        let usage = ["error": "usage"]
        guard args.count == 2, args[0] == "chats", let days = Int(args[1]), days > 0 else {
            return output(usage)
        }
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let options = input.isEmpty ? MessagesAccess.ChatOptions()
            : try? JSONDecoder().decode(MessagesAccess.ChatOptions.self, from: input)
        guard let options, (options.limit ?? 300) >= 0 else { return output(usage) }
        do {
            return try output(MessagesAccess.chats(days: days, options: options))
        } catch {
            return output(MessagesAccess.chatError(error))
        }
    }

    private static func output<T: Encodable>(_ value: T) -> Int32 {
        guard let data = try? JSONEncoder().encode(value) else { return 1 }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0a]))
        return 0
    }
}
