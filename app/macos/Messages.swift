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

    private static var database: URL? {
        #if AIFACE_TESTS
        if let path = ProcessInfo.processInfo.environment["AIFACE_MESSAGES_DB"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        #endif
        // Foundation's home directory can be redirected by CFFIXED_USER_HOME.
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: home), isDirectory: true)
            .appendingPathComponent("Library/Messages/chat.db")
    }

    private static func probe(_ database: URL, copied: Bool) throws {
        let uri = database.absoluteString + (copied ? "?mode=ro" : "?mode=ro&readonly_shm=1")
        var db: OpaquePointer?
        let opened = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        defer { sqlite3_close(db) }
        guard opened == SQLITE_OK else { throw SQLiteFailure(code: opened) }

        let timeout = sqlite3_busy_timeout(db, 2_000)
        guard timeout == SQLITE_OK else { throw SQLiteFailure(code: timeout) }
        let queryOnly = sqlite3_exec(db, "PRAGMA query_only=1", nil, nil, nil)
        guard queryOnly == SQLITE_OK else { throw SQLiteFailure(code: sqlite3_extended_errcode(db)) }

        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, "SELECT 1 FROM message LIMIT 1", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard prepared == SQLITE_OK else { throw SQLiteFailure(code: sqlite3_extended_errcode(db)) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW || result == SQLITE_DONE else {
            throw SQLiteFailure(code: sqlite3_extended_errcode(db))
        }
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

    private static func probeCopy(of database: URL) throws {
        // A live WAL can be reset or checkpointed during the copy. Discard a copy if either
        // durable file changed. SQLite rebuilds the WAL index in the private directory.
        let files = ["", "-wal", "-shm"].map { URL(fileURLWithPath: database.path + $0) }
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
        guard try files.prefix(2).map(stamp) == Array(before.prefix(2)) else { throw CopyFailure.changed }
        try probe(folder.appendingPathComponent(database.lastPathComponent), copied: true)
    }

    static func status() -> [String: String] {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let macos = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        func result(_ access: String, opened: String = "direct") -> [String: String] {
            ["access": access, "macos": macos, "opened": opened]
        }

        guard let source = database else { return ["error": "db_error"] }
        do {
            guard try stamp(source) != nil else { return result("missing") }
            do {
                try probe(source, copied: false)
                return result("allowed")
            } catch let failure as SQLiteFailure
                where [SQLITE_READONLY, SQLITE_CANTOPEN, SQLITE_IOERR].contains(failure.primaryCode) {
                try probeCopy(of: source)
                return result("allowed", opened: "copy")
            }
        } catch let failure as SQLiteFailure {
            switch failure.primaryCode {
            case SQLITE_PERM, SQLITE_AUTH, SQLITE_CANTOPEN, SQLITE_READONLY:
                return result("denied")
            case SQLITE_BUSY, SQLITE_LOCKED:
                return ["error": "db_busy"]
            default:
                return ["error": "db_error"]
            }
        } catch CopyFailure.changed {
            return ["error": "db_busy"]
        } catch CopyFailure.notRegular {
            return result("denied")
        } catch {
            let failure = error as NSError
            if failure.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(failure.code) {
                return result("denied")
            }
            return ["error": "db_error"]
        }
    }
}

enum MessagesCLI {
    static func run(_ args: [String]) -> Int32 {
        let result = args == ["status"] ? MessagesAccess.status() : ["error": "usage"]
        guard let data = try? JSONSerialization.data(withJSONObject: result) else { return 1 }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0a]))
        return 0
    }
}
