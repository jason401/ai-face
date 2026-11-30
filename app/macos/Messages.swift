import Contacts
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
        // The private copy opens read-write: a WAL database whose -wal is gone (Messages closed it
        // cleanly) cannot be opened read-only. query_only still refuses every write.
        let uri = database.absoluteString + (copied ? "" : "?mode=ro&readonly_shm=1")
        let flags = (copied ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY) | SQLITE_OPEN_URI
        var db: OpaquePointer?
        let opened = sqlite3_open_v2(uri, &db, flags, nil)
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
        let template = temporaryFolder.appendingPathComponent("\(copyPrefix)\(getpid()).XXXXXX")
        var path = template.path.utf8CString
        let folder = try path.withUnsafeMutableBufferPointer { buffer -> URL in
            guard let created = mkdtemp(buffer.baseAddress!) else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            return URL(fileURLWithPath: String(cString: created), isDirectory: true)
        }
        // The copy is outside the folder macOS protects, and SQLite refuses to read a file removed
        // while open (SQLITE_IOERR_VNODE). So it goes when the read ends, also when the app server
        // stops a read that takes too long (SIGTERM first), and a reader killed outright leaves a
        // folder the next run removes.
        let stop = removingOnSignal(folder)
        defer {
            try? fm.removeItem(at: folder)
            stop()
        }

        // An APFS clone takes no time and no space whatever the size of the history; copyfile
        // falls back to copying the bytes where cloning is not possible.
        let flags = copyfile_flags_t(COPYFILE_CLONE | COPYFILE_EXCL | COPYFILE_NOFOLLOW)
        for (source, metadata) in zip(files, before) where metadata != nil {
            let destination = folder.appendingPathComponent(source.lastPathComponent)
            if copyfile(source.path, destination.path, nil, flags) != 0 {
                let code = errno
                if code == ENOENT || code == ENOTDIR { throw CopyFailure.changed }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            guard try stamp(destination) != nil, chmod(destination.path, 0o600) == 0 else {
                throw CopyFailure.changed
            }
        }
        guard try files.map(stamp) == before else { throw CopyFailure.changed }
        #if AIFACE_TESTS
        if ProcessInfo.processInfo.environment["AIFACE_MESSAGES_HOLD_COPY"] == "1" {
            FileHandle.standardError.write(Data("copied\n".utf8))
            Thread.sleep(forTimeInterval: 30)
        }
        #endif
        return try withConnection(to: folder.appendingPathComponent(database.lastPathComponent),
                                  copied: true, read)
    }

    /// Until the returned function is called, SIGTERM, SIGINT and SIGHUP remove folder and exit.
    private static func removingOnSignal(_ folder: URL) -> () -> Void {
        let sources = [SIGTERM, SIGINT, SIGHUP].map { number -> DispatchSourceSignal in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler {
                try? FileManager.default.removeItem(at: folder)
                _exit(128 + number)
            }
            source.resume()
            return source
        }
        return {
            for (number, source) in zip([SIGTERM, SIGINT, SIGHUP], sources) {
                source.cancel()
                signal(number, SIG_DFL)
            }
        }
    }

    private static let copyPrefix = "aiface-messages."

    private static var temporaryFolder: URL {
        #if AIFACE_TESTS
        // Foundation ignores TMPDIR; the tests keep their copies in a folder they watch.
        if let path = ProcessInfo.processInfo.environment["TMPDIR"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        #endif
        return FileManager.default.temporaryDirectory
    }

    /// Copy folders left by a reader that was killed outright. A folder is named after the process
    /// reading it, so the folder of a live one is kept.
    private static func removeLeftoverCopies() {
        let fm = FileManager.default
        let temporary = temporaryFolder
        guard let names = try? fm.contentsOfDirectory(atPath: temporary.path) else { return }
        for name in names where name.hasPrefix(copyPrefix) {
            let parts = name.dropFirst(copyPrefix.count).split(separator: ".")
            if parts.count == 2, let pid = pid_t(parts[0]),
               pid == getpid() || kill(pid, 0) == 0 || errno == EPERM { continue }
            try? fm.removeItem(at: temporary.appendingPathComponent(name))
        }
    }

    private static func readDatabase<T>(_ read: (OpaquePointer?) throws -> T) throws -> (T, String) {
        guard let source = database else { throw SQLiteFailure(code: SQLITE_ERROR) }
        removeLeftoverCopies()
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

    private enum ContactsStatus: String, Decodable {
        case allowed, denied
        case notDetermined = "not_determined"
    }

    private struct ContactCard: Decodable {
        let name: String
        let phones: [String]
        let emails: [String]
    }

    #if AIFACE_TESTS
    private struct ContactsFixture: Decodable {
        let status: ContactsStatus
        let cards: [ContactCard]?
    }

    private static let contactsFixture: ContactsFixture? = {
        guard let path = ProcessInfo.processInfo.environment["AIFACE_MESSAGES_CONTACTS"],
              !path.isEmpty, let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONDecoder().decode(ContactsFixture.self, from: data)
    }()
    #endif

    private static var contactsStatus: ContactsStatus {
        #if AIFACE_TESTS
        return contactsFixture?.status ?? .notDetermined
        #else
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized: return .allowed
        case .notDetermined: return .notDetermined
        default: return .denied
        }
        #endif
    }

    static func requestContacts(_ done: @escaping (Bool) -> Void) {
        #if AIFACE_TESTS
        DispatchQueue.main.async { done(contactsStatus == .allowed) }
        #else
        let store = CNContactStore()
        store.requestAccess(for: .contacts) { granted, _ in
            DispatchQueue.main.async { done(granted) }
        }
        #endif
    }

    private static func contactCards() -> [ContactCard] {
        guard contactsStatus == .allowed else { return [] }
        #if AIFACE_TESTS
        return contactsFixture?.cards ?? []
        #else
        let request = CNContactFetchRequest(keysToFetch: [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
        ])
        request.sortOrder = .userDefault
        let formatter = CNContactFormatter()
        formatter.style = .fullName
        var cards: [ContactCard] = []
        do {
            try CNContactStore().enumerateContacts(with: request) { contact, _ in
                cards.append(ContactCard(name: formatter.string(from: contact) ?? "",
                                         phones: contact.phoneNumbers.map { $0.value.stringValue },
                                         emails: contact.emailAddresses.map { $0.value as String }))
            }
            return cards
        } catch {
            return []
        }
        #endif
    }

    static func status() -> [String: String] {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let macos = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        let contacts = contactsStatus.rawValue
        func result(_ access: String, opened: String = "direct") -> [String: String] {
            ["access": access, "macos": macos, "opened": opened, "contacts": contacts]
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
            case let name: return ["error": name, "contacts": contacts]
            }
        }
    }

    struct ChatOptions: Decodable {
        var hidden: [Int64]? = nil
        var hideShort: Bool? = nil
        var groups: Bool? = nil
        var limit: Int? = nil
        var query: String? = nil

        private enum CodingKeys: String, CodingKey {
            case hidden, groups, limit, query
            case hideShort = "hide_short"
        }
    }

    struct Person: Encodable {
        let id: String
        let name: String
    }

    struct People {
        fileprivate let byHandle: [Int64: Person]
        fileprivate let handlesByID: [String: [Int64]]
        fileprivate let shortCodes: [Int64: String]

        func person(handle: Int64?, isFromMe: Bool = false, showShort: Bool = false) -> Person? {
            if isFromMe { return Person(id: "me", name: "나") }
            guard let handle, let person = byHandle[handle] else { return nil }
            if showShort, let code = shortCodes[handle] {
                return Person(id: person.id, name: "서비스 문자 (\(code))")
            }
            return person
        }

        func handles(for personID: String) -> [Int64]? {
            handlesByID[personID]
        }

        // Every person whose label contains the name, with the same matching as a chat query.
        func handles(named name: String) -> [Int64] {
            Set(byHandle.values.filter { $0.name.localizedCaseInsensitiveContains(name) }.map(\.id))
                .flatMap { handlesByID[$0] ?? [] }.sorted()
        }
    }

    private struct PhoneNumber {
        let digits: String
        let hasCountryCode: Bool

        var suffix: String { String(digits.suffix(10)) }

        init?(_ address: String) {
            let visible = address.unicodeScalars.filter { $0.properties.generalCategory != .format }
            let address = String(String.UnicodeScalarView(visible)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !address.contains(where: \.isLetter), !address.contains("@") else { return nil }
            let digits = address.compactMap { character -> String? in
                guard let digit = character.wholeNumberValue, (0...9).contains(digit) else { return nil }
                return String(digit)
            }.joined()
            guard !digits.isEmpty else { return nil }
            // A separate 00 prefix is unambiguous. Digits such as the 001 carrier prefix are not.
            let hasInternationalPrefix = address.hasPrefix("00") && address.dropFirst(2).first?.isWhitespace == true
            self.hasCountryCode = address.hasPrefix("+") || hasInternationalPrefix
            self.digits = hasInternationalPrefix ? String(digits.dropFirst(2)) : digits
        }
    }

    private struct ContactMatches {
        private var emails: [String: Int] = [:]
        private var international: [String: Int] = [:]
        private var internationalSuffix: [String: Int] = [:]
        private var localSuffix: [String: Int] = [:]

        init(_ cards: [ContactCard]) {
            for (index, card) in cards.enumerated() {
                for address in card.emails {
                    let email = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    emails[email] = emails[email] ?? index
                }
                for address in card.phones {
                    guard let phone = PhoneNumber(address) else { continue }
                    if phone.hasCountryCode {
                        international[phone.digits] = international[phone.digits] ?? index
                        internationalSuffix[phone.suffix] = internationalSuffix[phone.suffix] ?? index
                    } else {
                        localSuffix[phone.suffix] = localSuffix[phone.suffix] ?? index
                    }
                }
            }
        }

        func card(for address: String) -> Int? {
            if address.contains("@") {
                return emails[address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
            }
            guard let phone = PhoneNumber(address) else { return nil }
            let first = phone.hasCountryCode ? international[phone.digits] : internationalSuffix[phone.suffix]
            return [first, localSuffix[phone.suffix]].compactMap { $0 }.min()
        }
    }

    static func people(in db: OpaquePointer?) throws -> People {
        let handles: [(Int64, String)] = try withStatement(db, "SELECT ROWID, id FROM handle ORDER BY ROWID") { statement in
            var handles: [(Int64, String)] = []
            while try nextRow(statement) {
                handles.append((sqlite3_column_int64(statement, 0), text(statement, 1)))
            }
            return handles
        }
        let cards = contactCards()
        let matches = ContactMatches(cards)
        var byHandle: [Int64: Person] = [:]
        var handlesByID: [String: [Int64]] = [:]
        var shortCodes: [Int64: String] = [:]
        var cardHandles: [Int: [Int64]] = [:]
        var cardOrder: [Int] = []

        for (handle, address) in handles {
            let short = (5...6).contains(address.utf8.count) && address.utf8.allSatisfy { 48...57 ~= $0 }
            if short { shortCodes[handle] = address }
            if !short, let card = matches.card(for: address) {
                if cardHandles[card] == nil { cardOrder.append(card) }
                cardHandles[card, default: []].append(handle)
            } else {
                let id = "p\(handle)"
                byHandle[handle] = Person(id: id, name: unknownPersonName(address))
                handlesByID[id] = [handle]
            }
        }

        // Handles are visited in ROWID order. A card's first handle fixes its ID and name suffix
        // across date ranges, hidden chats, and searches.
        var nameCounts: [String: Int] = [:]
        var usedNames = Set<String>()
        for card in cardOrder {
            guard let handles = cardHandles[card], let first = handles.first else { continue }
            let formatted = redacted(cards[card].name, guid: "").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = formatted.isEmpty ? "이름 없는 연락처" : formatted
            var number = nameCounts[name, default: 0] + 1
            var label = number == 1 ? name : "\(name) (\(number))"
            while !usedNames.insert(label).inserted {
                number += 1
                label = "\(name) (\(number))"
            }
            nameCounts[name] = number
            let person = Person(id: "p\(first)", name: label)
            for handle in handles { byHandle[handle] = person }
            handlesByID[person.id] = handles
        }
        return People(byHandle: byHandle, handlesByID: handlesByID, shortCodes: shortCodes)
    }

    #if AIFACE_TESTS
    static func fixturePeople() throws -> People {
        try readDatabase(people(in:)).0
    }
    #endif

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

    private static func field(_ name: String, in columns: Set<String>, alias: String) -> String {
        columns.contains(name.lowercased()) ? "\(alias).\(name)" : "NULL"
    }

    private static func appleSeconds(_ date: String) -> String {
        "CASE WHEN \(date) > 1000000000000 THEN \(date) / 1000000000 ELSE COALESCE(\(date), 0) END"
    }

    private static func appleNanos(_ date: String) -> String {
        "CASE WHEN \(date) > 1000000000000 THEN \(date) % 1000000000 ELSE 0 END"
    }

    private static func unixTime(_ statement: OpaquePointer?, seconds: Int32, nanos: Int32) -> Double {
        sqlite3_column_double(statement, seconds) + 978_307_200
            + sqlite3_column_double(statement, nanos) / 1_000_000_000
    }

    // Only the initial attributed string and its backing NSString are needed here.
    // The parser stops at the end of that NSString, before any attribute dictionaries.
    private struct Typedstream {
        let bytes: Data
        let littleEndian: Bool
        var offset = 13

        init?(_ bytes: Data) {
            guard bytes.starts(with: [4, 11]) else { return nil }
            switch String(decoding: bytes.dropFirst(2).prefix(11), as: UTF8.self) {
            case "streamtyped": littleEndian = true
            case "typedstream": littleEndian = false
            default: return nil
            }
            self.bytes = bytes
        }

        mutating func take(_ count: Int) -> Data? {
            guard count <= bytes.count - offset else { return nil }
            defer { offset += count }
            return bytes[offset..<(offset + count)]
        }

        mutating func byte() -> UInt8? { take(1)?.first }

        mutating func integer() -> Int? {
            guard let tag = byte() else { return nil }
            if tag < 0x80 || tag >= 0x92 { return Int(tag) }
            let width: Int
            switch tag {
            case 0x81: width = 2
            case 0x82: width = 4
            default: return nil
            }
            guard let value = take(width) else { return nil }
            return (littleEndian ? Array(value.reversed()) : Array(value)).reduce(0) { ($0 << 8) | Int($1) }
        }

        mutating func string() -> String? {
            guard let length = integer(), let value = take(length) else { return nil }
            return String(data: value, encoding: .utf8)
        }

        mutating func className() -> String? {
            var name: String?
            while let tag = byte() {
                // The class list ends with nil or a previously encountered class reference.
                if tag == 0x85 || tag >= 0x92 { return name }
                guard tag == 0x84, byte() == 0x84, let literal = string(), integer() != nil else { return nil }
                if name == nil { name = literal }
            }
            return nil
        }

        mutating func body() -> String? {
            guard integer() != nil, byte() == 0x84, string() == "@", byte() == 0x84,
                  let root = className(), root == "NSAttributedString" || root == "NSMutableAttributedString",
                  let type = byte(), type == 0x92 || (type == 0x84 && string() == "@"),
                  byte() == 0x84, let backing = className(), backing == "NSString" || backing == "NSMutableString",
                  byte() == 0x84, string() == "+", let body = string(), byte() == 0x86 else { return nil }
            return body
        }
    }

    #if AIFACE_TESTS
    static func fixtureTypedstreamBody(_ data: Data) -> String? {
        var stream = Typedstream(data)
        return stream?.body()
    }

    static func fixtureRedacted(_ value: String) -> String { redacted(value, guid: "") }
    #endif

    private struct MessageContent {
        let text: String
        let undecoded: Bool
    }

    // Keep this order in sync with content(_:at:guid:attachments:).
    private static func contentFields(_ columns: Set<String>, alias: String) -> String {
        ["text", "attributedBody", "associated_message_type", "item_type", "date_retracted", "date_edited", "guid"]
            .map { field($0, in: columns, alias: alias) }.joined(separator: ", ")
    }

    private static func isTapback(_ columns: Set<String>, alias: String) -> String {
        "COALESCE(\(field("associated_message_type", in: columns, alias: alias)) BETWEEN 2000 AND 3006, 0)"
    }

    private static func reactionText(_ type: Int32) -> String {
        let emoji = ["❤️", "👍", "👎", "😂", "‼️", "❓"]
        let removed = type >= 3000
        let index = Int(type - (removed ? 3000 : 2000))
        let action = removed ? "removed reaction" : "reacted"
        return emoji.indices.contains(index) ? "[\(action) \(emoji[index])]" : "[\(action)]"
    }

    private static func attachmentQuery(_ db: OpaquePointer?) throws -> String? {
        let attachment = try columns(db, table: "attachment")
        let join = try columns(db, table: "message_attachment_join")
        guard !attachment.isEmpty, join.isSuperset(of: ["message_id", "attachment_id"]) else { return nil }
        return """
            SELECT \(field("transfer_name", in: attachment, alias: "a")), \(field("mime_type", in: attachment, alias: "a"))
            FROM attachment AS a
            WHERE a.ROWID IN (SELECT attachment_id FROM message_attachment_join WHERE message_id = ?)
            ORDER BY a.ROWID
            """
    }

    private static func attachments(_ db: OpaquePointer?, query: String, message: Int64) throws -> [String] {
        try withStatement(db, query) { statement in
            try check(sqlite3_bind_int64(statement, 1, message))
            var result: [String] = []
            while try nextRow(statement) {
                let name = text(statement, 0).split(whereSeparator: { $0 == "/" || $0 == "\\" }).last
                let mime = text(statement, 1)
                let validMIME = mime.range(of: #"\A[\w.+-]+/[\w.+-]+\z"#, options: .regularExpression) != nil
                result.append("[attachment: \(name.map(String.init) ?? "unknown") (\(validMIME ? mime : "unknown")), not opened]")
            }
            return result
        }
    }

    private static func content(
        _ statement: OpaquePointer?, at start: Int32, guid: String, maxLength: Int = 8_000,
        attachments: () throws -> [String]
    ) rethrows -> MessageContent {
        if sqlite3_column_int64(statement, start + 4) != 0 {
            return MessageContent(text: "[unsent]", undecoded: false)
        }
        if sqlite3_column_int64(statement, start + 3) != 0 {
            return MessageContent(text: "[group event]", undecoded: false)
        }
        let kind = sqlite3_column_int(statement, start + 2)
        if (2000...3006).contains(kind) {
            return MessageContent(text: reactionText(kind), undecoded: false)
        }

        let decoded = self.body(statement, at: start)
        var body = decoded.text
        if sqlite3_column_int64(statement, start + 5) != 0 {
            body = body.isEmpty ? "[edited]" : "[edited] \(body)"
        }
        let metadata = try attachments()
        let lines = body.isEmpty ? metadata : [body] + metadata
        let sanitized = redacted(lines.joined(separator: "\n"), guid: guid, messageGUID: text(statement, start + 6))
        return MessageContent(text: String(sanitized.prefix(maxLength)), undecoded: decoded.undecoded)
    }

    // The stored body before markers, attachment lines and redaction.
    private static func body(_ statement: OpaquePointer?, at start: Int32) -> MessageContent {
        var body = text(statement, start)
        var undecoded = false
        if body.isEmpty, sqlite3_column_type(statement, start + 1) != SQLITE_NULL {
            let bytes = sqlite3_column_blob(statement, start + 1)
            let count = Int(sqlite3_column_bytes(statement, start + 1))
            let data = bytes.map { Data(bytes: $0, count: count) } ?? Data()
            var stream = Typedstream(data)
            if stream != nil, let decoded = AIFaceUnarchiveMessageBody(data) ?? stream?.body() {
                body = decoded
            } else {
                body = "(text could not be decoded)"
                undecoded = true
            }
        }
        return MessageContent(text: body.replacingOccurrences(of: "\u{FFFC}", with: ""), undecoded: undecoded)
    }

    private static let freeTextRedactions: [(NSRegularExpression, String)] = [
        (try! NSRegularExpression(pattern: #"(?i)(?:imessage|sms|rcs|any);[+-];[^\s<>,"]+"#), "[대화 ID]"),
        (try! NSRegularExpression(
            pattern: #"(?:"(?:[^"\\\r\n]|\\.){0,64}"|[\p{L}\p{M}\p{N}.!#$%&'*+/=?^_\x60{|}~\-]{1,64})@"#
                + #"(?:\[[^\]\s]+\]|[\p{L}\p{M}\p{N}](?:[\p{L}\p{M}\p{N}.\-]*[\p{L}\p{M}\p{N}])?)"#
        ), "[이메일]"),
    ]

    private static let phoneNumber = try! NSRegularExpression(
        pattern: #"(?:\+[\p{Zs}\t]*\(?|\()?\p{Nd}(?:[\p{Zs}\t().\p{Pd}]*\p{Nd}){6,}"#)
    private static let digitGroup = try! NSRegularExpression(pattern: #"\p{Nd}+"#)

    /// Phone numbers become [전화번호]; dates, times, year ranges and amounts that only look like
    /// one (2026-12-05, 10.30-11.30, 2025-2026, 1500000원) stay readable.
    private static func redactedPhones(_ value: String) -> String {
        let text = value as NSString
        var result = ""
        var last = 0
        for match in phoneNumber.matches(in: value, range: NSRange(location: 0, length: text.length)) {
            let range = match.range
            result += text.substring(with: NSRange(location: last, length: range.location - last))
            let before = range.location > 0 ? text.substring(with: NSRange(location: range.location - 1, length: 1)) : ""
            result += phoneOrKept(text.substring(with: range), before: before,
                                  after: text.substring(from: NSMaxRange(range)))
            last = NSMaxRange(range)
        }
        return result + text.substring(from: last)
    }

    private static func phoneOrKept(_ candidate: String, before: String, after: String) -> String {
        let text = candidate as NSString
        let ranges = digitGroup.matches(in: candidate, range: NSRange(location: 0, length: text.length)).map(\.range)
        let groups = ranges.map { text.substring(with: $0) }
        func number(_ digits: String) -> Int {
            digits.reduce(0) { $0 * 10 + ($1.wholeNumberValue ?? 0) }
        }
        func year(_ digits: String) -> Bool { digits.count == 4 && (1900...2099).contains(number(digits)) }
        func month(_ digits: String) -> Bool { digits.count <= 2 && (1...12).contains(number(digits)) }
        func day(_ digits: String) -> Bool { digits.count <= 2 && (1...31).contains(number(digits)) }

        guard candidate.first?.isNumber == true else { return "[전화번호]" }   // starts with + or (
        if groups.count >= 3 {
            let (a, b, c) = (groups[0], groups[1], groups[2])
            if (year(a) && month(b) && day(c)) || (day(a) && day(b) && (month(a) || month(b)) && year(c)) {
                // A date, maybe followed by something else in the same run: look at the rest again.
                let cut = NSMaxRange(ranges[2])
                return text.substring(to: cut) + redactedPhones(text.substring(from: cut))
            }
        }
        if groups.count == 1 {
            let digits = groups[0]
            let compactDate = digits.count == 8 && year(String(digits.prefix(4)))
                && month(String(digits.dropFirst(4).prefix(2))) && day(String(digits.suffix(2)))
            let unit = after.drop(while: { $0 == " " }).lowercased()
            let amount = ["$", "₩", "€", "£", "¥", "#"].contains(before)
                || ["원", "만", "억", "달러", "won", "krw", "usd", "%", "개", "건", "명"].contains(where: unit.hasPrefix)
            // A run of 7–8 digits stays hidden unless it reads as a date or an amount.
            if digits.count <= 8 && (compactDate || amount) { return candidate }
        } else if groups.allSatisfy({ $0.count <= 2 }) {
            return candidate                                    // times and short dates: 10.30-11.30
        } else if groups.count == 2 && year(groups[0]) && year(groups[1]) {
            return candidate                                    // a year range: 2025-2026
        }
        return "[전화번호]"
    }

    private static func redacted(_ value: String, guid: String, messageGUID: String = "") -> String {
        var result = value
        if !guid.isEmpty { result = result.replacingOccurrences(of: guid, with: "[대화 ID]") }
        if !messageGUID.isEmpty { result = result.replacingOccurrences(of: messageGUID, with: "[메시지 ID]") }
        for (pattern, replacement) in freeTextRedactions {
            result = pattern.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result),
                                                      withTemplate: replacement)
        }
        return redactedPhones(result)
    }

    private static func unknownPersonName(_ address: String) -> String {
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

    private static func chatName(_ name: String, group: Bool, short: Bool, people: [Person]) -> String {
        guard short || name.isEmpty else { return name }
        let names = people.map(\.name).joined(separator: ", ")
        return names.isEmpty ? (group ? "그룹 대화" : "이름 없는 대화") : names
    }

    private static func matchingChat(_ chat: Chat, query: String) -> Chat? {
        var chat = chat
        chat.name = chatName(chat.name, group: chat.group, short: chat.short, people: chat.people)
        if query.isEmpty || chat.name.localizedCaseInsensitiveContains(query)
            || chat.people.contains(where: { $0.name.localizedCaseInsensitiveContains(query) }) {
            return chat
        }
        return nil
    }

    struct ReadOptions: Decodable {
        var hidden: [Int64]? = nil
        var hideShort: Bool? = nil
        var groups: Bool? = nil

        private enum CodingKeys: String, CodingKey {
            case hidden, groups
            case hideShort = "hide_short"
        }
    }

    struct Message: Encodable {
        let id: Int64
        let time: Double
        let from: String
        let person: String?
        let text: String
        let service: String

        private enum CodingKeys: String, CodingKey { case id, time, from, person, text, service }

        func encode(to encoder: Encoder) throws {
            var result = encoder.container(keyedBy: CodingKeys.self)
            try result.encode(id, forKey: .id)
            try result.encode(time, forKey: .time)
            try result.encode(from, forKey: .from)
            try result.encode(person, forKey: .person)
            try result.encode(text, forKey: .text)
            try result.encode(service, forKey: .service)
        }
    }

    struct MessagePage: Encodable {
        let messages: [Message]
        let older: Int64?
        let undecoded: Int
    }

    private enum ReadFailure: Error { case notFound }

    static func read(
        chat id: Int64, before: Int64?, limit: Int, includeTapbacks: Bool, options: ReadOptions
    ) throws -> MessagePage {
        guard options.hidden?.contains(id) != true else { throw ReadFailure.notFound }
        let (page, _) = try readDatabase { db in
            try check(sqlite3_exec(db, "BEGIN", nil, nil, nil))
            let chat = try columns(db, table: "chat")
            let message = try columns(db, table: "message")
            guard !chat.isEmpty, message.contains("date") else { throw SQLiteFailure(code: SQLITE_ERROR) }
            let style = field("style", in: chat, alias: "c")
            let directParticipant = options.hideShort == false ? """
                CASE WHEN \(style) IS NOT 43 THEN (
                    SELECT MIN(h.ROWID) FROM handle AS h
                    WHERE h.ROWID IN (SELECT handle_id FROM chat_handle_join WHERE chat_id = c.ROWID)
                    HAVING COUNT(*) = 1
                ) END
                """ : "NULL"
            let (guid, service, directHandle) = try withStatement(db, """
                SELECT \(field("guid", in: chat, alias: "c")), \(field("service_name", in: chat, alias: "c")),
                    \(directParticipant)
                FROM chat AS c WHERE c.ROWID = ?
                """) { statement in
                try check(sqlite3_bind_int64(statement, 1, id))
                guard try nextRow(statement) else { throw ReadFailure.notFound }
                let handle = sqlite3_column_type(statement, 2) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 2)
                return (text(statement, 0), text(statement, 1), handle)
            }
            if let before {
                try withStatement(db, """
                    SELECT 1 FROM chat_message_join AS j JOIN message AS m ON m.ROWID = j.message_id
                    WHERE j.chat_id = ? AND j.message_id = ?
                    """) { statement in
                    try check(sqlite3_bind_int64(statement, 1, id))
                    try check(sqlite3_bind_int64(statement, 2, before))
                    guard try nextRow(statement) else { throw ReadFailure.notFound }
                }
            }

            let people = try self.people(in: db)
            // The chat list's choices, so a chat left out of it cannot be read by its ID. Python sends
            // both; without hide_short a short-code chat stays readable with its number hidden.
            let listed = try searchChat(db, id: id, columns: chat, people: people, options: SearchOptions(
                q: "", hideShort: options.hideShort ?? false, groups: options.groups))
            guard listed.shown else { throw ReadFailure.notFound }
            let attachmentSQL = try attachmentQuery(db)
            // Resolve the cursor to its date in this same snapshot. ROWID alone can
            // differ from chronological order when history is imported or synced.
            let sql = """
                WITH candidates AS (
                    SELECT m.ROWID AS id, \(appleSeconds("m.date")) AS seconds, \(appleNanos("m.date")) AS nanos,
                        \(isTapback(message, alias: "m")) AS reaction
                    FROM message AS m WHERE m.ROWID IN (
                        SELECT message_id FROM chat_message_join WHERE chat_id = ?1
                    )
                ),
                page AS (
                    SELECT id, seconds, nanos FROM candidates
                    WHERE (?3 OR reaction = 0)
                      AND (?2 IS NULL OR (seconds, nanos, id) <
                          (SELECT seconds, nanos, id FROM candidates WHERE id = ?2))
                    ORDER BY seconds DESC, nanos DESC, id DESC LIMIT ?4
                )
                SELECT p.id, p.seconds, p.nanos, \(field("service", in: message, alias: "m")),
                    \(field("is_from_me", in: message, alias: "m")), \(field("handle_id", in: message, alias: "m")),
                    \(contentFields(message, alias: "m"))
                FROM page AS p JOIN message AS m ON m.ROWID = p.id
                ORDER BY p.seconds DESC, p.nanos DESC, p.id DESC
                """
            return try withStatement(db, sql) { statement in
                try check(sqlite3_bind_int64(statement, 1, id))
                if let before { try check(sqlite3_bind_int64(statement, 2, before)) }
                try check(sqlite3_bind_int(statement, 3, includeTapbacks ? 1 : 0))
                try check(sqlite3_bind_int(statement, 4, Int32(limit + 1)))
                var rows: [Message] = []
                var older: Int64?
                var undecoded = 0
                while try nextRow(statement) {
                    if rows.count == limit {
                        older = rows.last?.id
                        break
                    }
                    let row = sqlite3_column_int64(statement, 0)
                    let fromMe = sqlite3_column_int(statement, 4) != 0
                    let handle = sqlite3_column_type(statement, 5) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 5)
                    let sender = people.person(handle: handle, isFromMe: fromMe,
                                               showShort: directHandle != nil && handle == directHandle)
                    let body = try content(statement, at: 6, guid: guid) {
                        guard let attachmentSQL else { return [] }
                        return try attachments(db, query: attachmentSQL, message: row)
                    }
                    if body.undecoded { undecoded += 1 }
                    rows.append(Message(id: row, time: unixTime(statement, seconds: 1, nanos: 2),
                                        from: sender?.name ?? "알 수 없는 발신자",
                                        person: fromMe ? nil : sender?.id, text: body.text,
                                        service: serviceName(text(statement, 3), service)))
                }
                return MessagePage(messages: rows.reversed(), older: older, undecoded: undecoded)
            }
        }
        return page
    }

    static func chats(days: Int, options: ChatOptions) throws -> [Chat] {
        let query = (options.query ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = max(0, min(options.limit ?? 300, 300))
        let (chats, _) = try readDatabase { db in
            // Keep both the handle index and the chat roster in the same read snapshot.
            try check(sqlite3_exec(db, "BEGIN", nil, nil, nil))
            let message = try columns(db, table: "message")
            let chat = try columns(db, table: "chat")
            guard message.contains("date"), !chat.isEmpty else {
                throw SQLiteFailure(code: SQLITE_ERROR)
            }
            guard limit > 0 else { return [Chat]() }
            let people = try self.people(in: db)
            let style = chat.contains("style") ? "c.style" : "NULL"
            let displayName = chat.contains("display_name") ? "c.display_name" : "NULL"
            let guid = chat.contains("guid") ? "c.guid" : "NULL"
            let chatService = chat.contains("service_name") ? "c.service_name" : "NULL"
            let messageService = message.contains("service") ? "m.service" : "NULL"
            let attachmentSQL = try attachmentQuery(db)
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
                        \(appleSeconds("m.date")) AS seconds, \(appleNanos("m.date")) AS nanos,
                        \(isTapback(message, alias: "m")) AS reaction
                    FROM message AS m JOIN chat_message_join AS j ON j.message_id = m.ROWID
                    WHERE ((m.date <= 1000000000000 AND m.date BETWEEN ?1 AND ?2)
                        OR (m.date > 1000000000000 AND m.date BETWEEN ?3 AND ?4))
                      AND j.chat_id NOT IN (SELECT value FROM json_each(?5))
                ),
                ranked AS (
                    SELECT *, ROW_NUMBER() OVER (PARTITION BY chat_id
                        ORDER BY seconds DESC, nanos DESC, message_id DESC) AS rank,
                        FIRST_VALUE(CASE WHEN reaction = 0 THEN message_id END) OVER (PARTITION BY chat_id
                        ORDER BY reaction, seconds DESC, nanos DESC, message_id DESC) AS preview_id
                    FROM recent
                ),
                latest AS (
                    SELECT chat_id, message_id, preview_id, seconds, nanos FROM ranked WHERE rank = 1
                ),
                roster AS (
                    SELECT DISTINCT j.chat_id, h.ROWID AS handle_id, h.id AS address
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
                        \(unread) AS unread
                    FROM selected AS s JOIN chat AS c ON c.ROWID = s.chat_id
                    JOIN message AS m ON m.ROWID = s.message_id
                )
                SELECT d.chat_id, d.name, d.is_group, d.chat_service, d.message_service, d.seconds,
                    d.nanos, d.unread, d.is_short, d.guid, r.handle_id, d.preview_id,
                    \(contentFields(message, alias: "p"))
                FROM details AS d LEFT JOIN roster AS r ON r.chat_id = d.chat_id
                LEFT JOIN message AS p ON p.ROWID = d.preview_id
                ORDER BY d.seconds DESC, d.nanos DESC, d.chat_id DESC, r.handle_id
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
                // A name can only be matched after resolving the roster in Swift.
                try check(sqlite3_bind_int(statement, 8, query.isEmpty ? Int32(limit) : -1))

                var chats: [Chat] = []
                var current: Chat?
                var seenPeople = Set<String>()
                while try nextRow(statement) {
                    let id = sqlite3_column_int64(statement, 0)
                    let short = sqlite3_column_int(statement, 8) != 0
                    if current?.chat != id {
                        if let current, let match = matchingChat(current, query: query) {
                            chats.append(match)
                            if chats.count == limit { return chats }
                        }
                        let guid = text(statement, 9)
                        let last = unixTime(statement, seconds: 5, nanos: 6)
                        let preview = try content(statement, at: 12, guid: guid) {
                            guard let attachmentSQL, sqlite3_column_type(statement, 11) != SQLITE_NULL else { return [] }
                            return try attachments(db, query: attachmentSQL, message: sqlite3_column_int64(statement, 11))
                        }
                        current = Chat(
                            chat: id, name: redacted(text(statement, 1), guid: guid)
                                .trimmingCharacters(in: .whitespacesAndNewlines),
                            group: sqlite3_column_int(statement, 2) != 0,
                            service: serviceName(text(statement, 4), text(statement, 3)), last: last,
                            unread: sqlite3_column_int64(statement, 7), people: [], short: short,
                            preview: preview.text
                        )
                        seenPeople.removeAll(keepingCapacity: true)
                    }
                    if sqlite3_column_type(statement, 10) != SQLITE_NULL,
                       let person = people.person(handle: sqlite3_column_int64(statement, 10), showShort: short),
                       seenPeople.insert(person.id).inserted {
                        current?.people.append(person)
                    }
                }
                if let current, let match = matchingChat(current, query: query) {
                    chats.append(match)
                }
                return chats
            }
        }
        return chats
    }

    struct SearchOptions: Decodable {
        var q: String
        var hidden: [Int64]? = nil
        var hideShort: Bool? = nil
        var groups: Bool? = nil
        var chat: Int64? = nil
        var person: String? = nil
        var limit: Int? = nil
        // Snippet width; the Python side asks for more so it can hide codes before cutting.
        var width: Int? = nil

        private enum CodingKeys: String, CodingKey {
            case q, hidden, groups, chat, person, limit, width
            case hideShort = "hide_short"
        }
    }

    struct SearchHit: Encodable {
        let chat: Int64
        let chatName: String
        let id: Int64
        let time: Double
        let from: String
        let person: String?
        let snippet: String

        private enum CodingKeys: String, CodingKey {
            case chat, id, time, from, person, snippet
            case chatName = "chat_name"
        }

        func encode(to encoder: Encoder) throws {
            var result = encoder.container(keyedBy: CodingKeys.self)
            try result.encode(chat, forKey: .chat)
            try result.encode(chatName, forKey: .chatName)
            try result.encode(id, forKey: .id)
            try result.encode(time, forKey: .time)
            try result.encode(from, forKey: .from)
            try result.encode(person, forKey: .person)
            try result.encode(snippet, forKey: .snippet)
        }
    }

    struct SearchPage: Encodable {
        let results: [SearchHit]
        let more: Bool
        let undecoded: Int
    }

    private struct SearchChat {
        let name: String
        let guid: String
        let shown: Bool
        let shortHandle: Int64?
    }

    private static func searchChat(
        _ db: OpaquePointer?, id: Int64, columns chat: Set<String>, people: People, options: SearchOptions
    ) throws -> SearchChat {
        let (guid, name, style) = try withStatement(db, """
            SELECT \(field("guid", in: chat, alias: "c")), \(field("display_name", in: chat, alias: "c")),
                \(field("style", in: chat, alias: "c"))
            FROM chat AS c WHERE c.ROWID = ?
            """) { statement -> (String, String, Int64?) in
            try check(sqlite3_bind_int64(statement, 1, id))
            guard try nextRow(statement) else { return ("", "", nil) }
            let style = sqlite3_column_type(statement, 2) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 2)
            return (text(statement, 0), text(statement, 1), style)
        }
        let roster = try withStatement(db, """
            SELECT h.ROWID, h.id FROM chat_handle_join AS j JOIN handle AS h ON h.ROWID = j.handle_id
            WHERE j.chat_id = ? ORDER BY h.ROWID
            """) { statement -> [(Int64, String)] in
            try check(sqlite3_bind_int64(statement, 1, id))
            var roster: [(Int64, String)] = []
            while try nextRow(statement) {
                roster.append((sqlite3_column_int64(statement, 0), text(statement, 1)))
            }
            return roster
        }
        // The same classification as the chat list.
        let group = style == 43 || (style != 45 && roster.count > 1)
        let short = !group && roster.count == 1
            && (5...6).contains(roster[0].1.utf8.count) && roster[0].1.utf8.allSatisfy { 48...57 ~= $0 }
        var members: [Person] = []
        for (handle, _) in roster {
            if let person = people.person(handle: handle, showShort: short),
               !members.contains(where: { $0.id == person.id }) {
                members.append(person)
            }
        }
        let title = redacted(name, guid: guid).trimmingCharacters(in: .whitespacesAndNewlines)
        return SearchChat(name: chatName(title, group: group, short: short, people: members), guid: guid,
                          shown: !(group && options.groups == false) && !(short && options.hideShort != false),
                          shortHandle: short ? roster[0].0 : nil)
    }

    private static func matchRange(_ value: String, _ query: String) -> Range<String.Index>? {
        // The same comparison as localizedCaseInsensitiveContains.
        value.range(of: query, options: .caseInsensitive, locale: .current)
    }

    private static let placeholders = ["[대화 ID]", "[메시지 ID]", "[이메일]", "[전화번호]"]

    // The first match in shown text that touches no placeholder, so "이메일" cannot test
    // whether a hidden address contained it.
    private static func visibleMatch(_ value: String, _ query: String) -> Range<String.Index>? {
        var masked: [Range<String.Index>] = []
        for placeholder in placeholders {
            var from = value.startIndex
            while let found = value.range(of: placeholder, range: from..<value.endIndex) {
                masked.append(found)
                from = found.upperBound
            }
        }
        var from = value.startIndex
        while let found = value.range(of: query, options: .caseInsensitive, range: from..<value.endIndex,
                                      locale: .current) {
            if !masked.contains(where: { $0.overlaps(found) }) { return found }
            from = value.index(after: found.lowerBound)
        }
        return nil
    }

    private static func snippet(_ value: String, around match: Range<String.Index>, width: Int = 160) -> String {
        let matched = value.distance(from: match.lowerBound, to: match.upperBound)
        var start = match.lowerBound
        var end = match.upperBound
        if matched >= width {
            end = value.index(start, offsetBy: width)
        } else {
            let spare = width - matched
            let before = value.distance(from: value.startIndex, to: start)
            let after = value.distance(from: end, to: value.endIndex)
            let takeBefore = min(before, max(spare / 2, spare - after))
            start = value.index(start, offsetBy: -takeBefore)
            end = value.index(end, offsetBy: min(after, spare - takeBefore))
        }
        let line = value[start..<end].components(separatedBy: .newlines).joined(separator: " ")
        return (start > value.startIndex ? "…" : "") + line + (end < value.endIndex ? "…" : "")
    }

    static func search(days: Int, options: SearchOptions) throws -> SearchPage {
        let query = options.q.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = min(options.limit ?? 200, 200)
        let width = max(160, min(options.width ?? 160, 2_000))
        if let chat = options.chat, options.hidden?.contains(chat) == true { throw ReadFailure.notFound }
        let (page, _) = try readDatabase { db -> SearchPage in
            try check(sqlite3_exec(db, "BEGIN", nil, nil, nil))
            let message = try columns(db, table: "message")
            let chat = try columns(db, table: "chat")
            guard message.contains("date"), !chat.isEmpty else { throw SQLiteFailure(code: SQLITE_ERROR) }
            if let id = options.chat {
                try withStatement(db, "SELECT 1 FROM chat WHERE ROWID = ?") { statement in
                    try check(sqlite3_bind_int64(statement, 1, id))
                    guard try nextRow(statement) else { throw ReadFailure.notFound }
                }
            }
            let people = try self.people(in: db)

            // A person is "me", an ID from an earlier answer, or a name resolved here so that
            // names never have to be turned into handles outside Swift.
            var fromMe = false
            var handles: [Int64]?
            if let person = options.person?.trimmingCharacters(in: .whitespacesAndNewlines) {
                if person == "me" {
                    fromMe = true
                } else if person.range(of: #"\Ap[0-9]+\z"#, options: .regularExpression) != nil {
                    guard let found = people.handles(for: person) else { throw ReadFailure.notFound }
                    handles = found
                } else {
                    let found = people.handles(named: person)
                    guard !found.isEmpty else { throw ReadFailure.notFound }
                    handles = found
                }
            }
            guard limit > 0 else { return SearchPage(results: [], more: false, undecoded: 0) }

            // SQLite's LIKE folds ASCII case only, so it can only narrow ASCII queries safely.
            // Rows without a text value still need their attributedBody decoded, and U+FFFC is
            // dropped here as the decoder drops it.
            let like = query.unicodeScalars.allSatisfy { $0.isASCII }
                ? "%" + query.replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") + "%"
                : nil
            let handle = field("handle_id", in: message, alias: "m")
            let stored = field("text", in: message, alias: "m")
            let sql = """
                SELECT m.ROWID, j.chat_id, \(appleSeconds("m.date")) AS seconds, \(appleNanos("m.date")) AS nanos,
                    \(field("is_from_me", in: message, alias: "m")), \(handle),
                    \(contentFields(message, alias: "m"))
                FROM message AS m JOIN chat_message_join AS j ON j.message_id = m.ROWID
                WHERE ((m.date <= 1000000000000 AND m.date BETWEEN ?1 AND ?2)
                    OR (m.date > 1000000000000 AND m.date BETWEEN ?3 AND ?4))
                  AND j.chat_id NOT IN (SELECT value FROM json_each(?5))
                  AND (?6 IS NULL OR j.chat_id = ?6)
                  AND NOT \(isTapback(message, alias: "m"))
                  AND COALESCE(\(field("item_type", in: message, alias: "m")), 0) = 0
                  AND COALESCE(\(field("date_retracted", in: message, alias: "m")), 0) = 0
                  AND (NOT ?7 OR \(field("is_from_me", in: message, alias: "m")) = 1)
                  AND (?8 IS NULL OR \(handle) IN (SELECT value FROM json_each(?8))
                      OR j.chat_id IN (SELECT chat_id FROM chat_handle_join
                                       WHERE handle_id IN (SELECT value FROM json_each(?8))))
                  AND (?9 IS NULL OR COALESCE(\(stored), '') = ''
                      OR REPLACE(\(stored), char(65532), '') LIKE ?9 ESCAPE '\\')
                ORDER BY seconds DESC, nanos DESC, m.ROWID DESC, j.chat_id
                """
            let now = Date().timeIntervalSinceReferenceDate
            let start = now - Double(days) * 86_400
            let encoder = JSONEncoder()
            let hidden = String(decoding: try encoder.encode(options.hidden ?? []), as: UTF8.self)
            let personHandles = try handles.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            return try withStatement(db, sql) { statement in
                try check(sqlite3_bind_double(statement, 1, start))
                try check(sqlite3_bind_double(statement, 2, now))
                try check(sqlite3_bind_double(statement, 3, start * 1_000_000_000))
                try check(sqlite3_bind_double(statement, 4, now * 1_000_000_000))
                try check(sqlite3_bind_text(statement, 5, hidden, -1, transient))
                if let chat = options.chat { try check(sqlite3_bind_int64(statement, 6, chat)) }
                try check(sqlite3_bind_int(statement, 7, fromMe ? 1 : 0))
                if let personHandles { try check(sqlite3_bind_text(statement, 8, personHandles, -1, transient)) }
                if let like { try check(sqlite3_bind_text(statement, 9, like, -1, transient)) }

                var results: [SearchHit] = []
                var chats: [Int64: SearchChat] = [:]
                var undecoded = 0
                while try nextRow(statement) {
                    let chatID = sqlite3_column_int64(statement, 1)
                    let info = try chats[chatID] ?? searchChat(db, id: chatID, columns: chat, people: people,
                                                               options: options)
                    chats[chatID] = info
                    guard info.shown else { continue }
                    let raw = self.body(statement, at: 6)
                    if raw.undecoded {
                        undecoded += 1
                        continue
                    }
                    // Match the stored body first so most rows skip redaction, then match again
                    // on the text that would be shown so a hidden number or address never matches.
                    guard matchRange(raw.text, query) != nil else { continue }
                    let shown = try content(statement, at: 6, guid: info.guid, maxLength: .max) { [] }
                    guard let match = visibleMatch(shown.text, query) else { continue }
                    if results.count == limit {
                        return SearchPage(results: results, more: true, undecoded: undecoded)
                    }
                    let fromMe = sqlite3_column_int(statement, 4) != 0
                    let handle = sqlite3_column_type(statement, 5) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 5)
                    let sender = people.person(handle: handle, isFromMe: fromMe,
                                               showShort: handle != nil && handle == info.shortHandle)
                    results.append(SearchHit(
                        chat: chatID, chatName: info.name, id: sqlite3_column_int64(statement, 0),
                        time: unixTime(statement, seconds: 2, nanos: 3), from: sender?.name ?? "알 수 없는 발신자",
                        person: fromMe ? nil : sender?.id, snippet: snippet(shown.text, around: match, width: width)
                    ))
                }
                return SearchPage(results: results, more: false, undecoded: undecoded)
            }
        }
        return page
    }

    static func chatError(_ error: Error) -> [String: String] {
        if case ReadFailure.notFound = error { return ["error": "not_found"] }
        return ["error": errorName(error)]
    }
}

enum MessagesCLI {
    static func run(_ args: [String]) -> Int32 {
        if args == ["status"] { return output(MessagesAccess.status()) }
        if args.first == "read" { return read(Array(args.dropFirst())) }
        if args.first == "search" { return search(Array(args.dropFirst())) }
        return chats(args)
    }

    private static let usage = ["error": "usage"]

    private static func chats(_ args: [String]) -> Int32 {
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

    private static func read(_ args: [String]) -> Int32 {
        guard let first = args.first, let chat = Int64(first), chat > 0 else { return output(usage) }
        var flags = args.dropFirst().makeIterator()
        var before: Int64?
        var limit: Int?
        var tapbacks = false
        while let flag = flags.next() {
            switch flag {
            case "--before":
                guard before == nil, let value = flags.next(), let id = Int64(value), id > 0 else {
                    return output(usage)
                }
                before = id
            case "--limit":
                guard limit == nil, let value = flags.next(), let count = Int(value), count > 0 else {
                    return output(usage)
                }
                limit = min(count, 200)
            case "--include-tapbacks":
                guard !tapbacks else { return output(usage) }
                tapbacks = true
            default:
                return output(usage)
            }
        }
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let options = input.isEmpty ? MessagesAccess.ReadOptions()
            : try? JSONDecoder().decode(MessagesAccess.ReadOptions.self, from: input)
        guard let options else { return output(usage) }
        do {
            return try output(MessagesAccess.read(chat: chat, before: before, limit: limit ?? 50,
                                                  includeTapbacks: tapbacks, options: options))
        } catch {
            return output(MessagesAccess.chatError(error))
        }
    }

    // The query arrives only on stdin, never in argv where ps can see it.
    private static func search(_ args: [String]) -> Int32 {
        guard args.count == 1, let days = Int(args[0]), (1...60).contains(days) else { return output(usage) }
        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard let options = try? JSONDecoder().decode(MessagesAccess.SearchOptions.self, from: input),
              (2...200).contains(options.q.trimmingCharacters(in: .whitespacesAndNewlines).count),
              (options.limit ?? 0) >= 0, (options.chat ?? 1) > 0,
              options.person.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) != false
        else { return output(usage) }
        do {
            return try output(MessagesAccess.search(days: days, options: options))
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
