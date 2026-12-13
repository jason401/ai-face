import Darwin
import Foundation
import SQLite3

enum SQLiteCopy {
    enum OpenMode {
        case direct, readOnlyCopy, writableCopy
    }

    struct SQLiteFailure: Error {
        let code: Int32

        var primaryCode: Int32 { code & 0xff }
    }

    enum CopyFailure: Error {
        case changed
        case notRegular
    }

    enum SourceFailure: Error {
        case missing
    }

    static func withConnection<T>(
        to database: URL, mode: OpenMode, _ read: (OpaquePointer?) throws -> T
    ) throws -> T {
        // Keep SQL writes disabled even when Messages needs a writable handle to its private copy.
        let options: String
        switch mode {
        case .direct:
            options = "?mode=ro&readonly_shm=1"
        case .readOnlyCopy:
            // The private snapshot is stable. When it has no WAL, SQLite can read it without
            // needing to initialize a new WAL or SHM for a cleanly closed database.
            let wal = URL(fileURLWithPath: database.path + "-wal")
            options = try stamp(wal) == nil ? "?immutable=1" : ""
        case .writableCopy:
            options = ""
        }
        let uri = database.absoluteString + options
        let flags = (mode == .writableCopy ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY) | SQLITE_OPEN_URI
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

    static func stamp(_ url: URL) throws -> [Int64]? {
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

    static func withSnapshots<T>(
        _ databases: [URL], prefix: String, copySharedMemory: Bool = false,
        _ read: ([URL]) throws -> T
    ) throws -> T {
        let files = databases.flatMap { database in
            [database, URL(fileURLWithPath: database.path + "-wal")]
        }
        let before = try files.map(stamp)
        guard stride(from: 0, to: files.count, by: 2).allSatisfy({ before[$0] != nil }) else {
            throw CopyFailure.changed
        }

        let fm = FileManager.default
        let template = temporaryFolder.appendingPathComponent("\(prefix)\(getpid()).XXXXXX")
        var path = template.path.utf8CString
        let folder = try path.withUnsafeMutableBufferPointer { buffer -> URL in
            guard let created = mkdtemp(buffer.baseAddress!) else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            return URL(fileURLWithPath: String(cString: created), isDirectory: true)
        }
        let stop = removingOnSignal(folder)
        defer {
            try? fm.removeItem(at: folder)
            stop()
        }

        let flags = copyfile_flags_t(COPYFILE_CLONE | COPYFILE_EXCL | COPYFILE_NOFOLLOW)
        func clone(_ source: URL) throws {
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
        for (source, metadata) in zip(files, before) where metadata != nil {
            try clone(source)
        }
        if copySharedMemory {
            for database in databases {
                let shm = URL(fileURLWithPath: database.path + "-shm")
                if try stamp(shm) != nil { try clone(shm) }
            }
        }
        // A changed database or WAL can pair a checkpoint with the wrong WAL generation.
        // The SHM is a volatile index and is unnecessary for validating the snapshot.
        guard try files.map(stamp) == before else { throw CopyFailure.changed }
        return try read(databases.map { folder.appendingPathComponent($0.lastPathComponent) })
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
    static func removeLeftoverCopies(prefix: String) {
        let fm = FileManager.default
        let temporary = temporaryFolder
        guard let names = try? fm.contentsOfDirectory(atPath: temporary.path) else { return }
        for name in names where name.hasPrefix(prefix) {
            let parts = name.dropFirst(prefix.count).split(separator: ".")
            if parts.count == 2, let pid = pid_t(parts[0]),
               pid == getpid() || kill(pid, 0) == 0 || errno == EPERM { continue }
            try? fm.removeItem(at: temporary.appendingPathComponent(name))
        }
    }

    static func withStatement<T>(
        _ db: OpaquePointer?, _ sql: String, _ read: (OpaquePointer?) throws -> T
    ) throws -> T {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        try check(prepared)
        return try read(statement)
    }

    static func check(_ code: Int32) throws {
        guard code == SQLITE_OK else { throw SQLiteFailure(code: code) }
    }

    static func nextRow(_ statement: OpaquePointer?) throws -> Bool {
        let code = sqlite3_step(statement)
        switch code {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw SQLiteFailure(code: code)
        }
    }

    static func text(_ statement: OpaquePointer?, _ column: Int32) -> String {
        guard let bytes = sqlite3_column_text(statement, column) else { return "" }
        let length = Int(sqlite3_column_bytes(statement, column))
        return String(decoding: UnsafeBufferPointer(start: bytes, count: length), as: UTF8.self)
    }

    static func errorName(_ error: Error) -> String {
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
}
