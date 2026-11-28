import Foundation
import Darwin
import SQLite3

/// SQLite only sees a private, disposable snapshot. Open source files using filesystem reads alone.
final class Catalog {
    private var db: OpaquePointer?
    private let scratch: URL
    let hasWAL: Bool

    private struct Stamp: Equatable {
        let dev: Int32, inode: UInt64, length: Int64, seconds: Int, nanos: Int, change: Int, changeNanos: Int
        init(_ s: stat) {
            dev = s.st_dev; inode = s.st_ino; length = s.st_size
            seconds = s.st_mtimespec.tv_sec; nanos = s.st_mtimespec.tv_nsec
            change = s.st_ctimespec.tv_sec; changeNanos = s.st_ctimespec.tv_nsec
        }
    }

    init(_ url: URL) throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("CPM-snapshot-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        scratch = dir
        let dest = dir.appendingPathComponent("catalog.sqlite")
        func stamp(_ p: URL) throws -> Stamp? {
            guard LocalFiles.safe(p) else { throw ScanIssue.unsafe }
            guard let s = LocalFiles.statAt(p.path) else {
                if errno == ENOENT { return nil }
                throw ScanIssue.unreadable
            }
            guard s.st_mode & S_IFMT == S_IFREG, s.st_size <= 1_073_741_824 else { throw ScanIssue.oversized }
            return Stamp(s)
        }
        do {
            let wal = URL(fileURLWithPath: url.path + "-wal")
            let journal = URL(fileURLWithPath: url.path + "-journal")
            let files = [url, wal, journal]
            let before = try files.map(stamp)
            guard before[0] != nil, (before[2]?.length ?? 0) == 0 else { throw ScanIssue.changing }
            hasWAL = (before[1]?.length ?? 0) > 0
            for (src, dst) in [(url, dest), (wal, URL(fileURLWithPath: dest.path + "-wal"))] {
                if src == wal && !hasWAL { continue }
                // APFS clones require no duplicate data blocks. Other local volumes use a bounded copy.
                if clonefile(src.path, dst.path, UInt32(CLONE_NOFOLLOW)) != 0 {
                    try fm.copyItem(at: src, to: dst)
                }
                guard let copy = LocalFiles.statAt(dst.path), copy.st_mode & S_IFMT == S_IFREG,
                      copy.st_nlink == 1, chmod(dst.path, 0o600) == 0 else { throw ScanIssue.unsafe }
            }
            guard before == (try files.map(stamp)) else { throw ScanIssue.changing }
            // Recovery may create sidecars beside the private copy, including for empty WALs.
            guard sqlite3_open_v2(dest.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else { throw ScanIssue.unreadable }
            guard sqlite3_exec(db, "PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY; PRAGMA query_only=ON;", nil, nil, nil) == SQLITE_OK else { throw ScanIssue.schema }
        } catch {
            if db != nil { sqlite3_close(db); db = nil }
            try? fm.removeItem(at: dir)
            throw error
        }
    }

    deinit { sqlite3_close(db); try? FileManager.default.removeItem(at: scratch) }

    func rows(_ sql: String, parameter: String? = nil, limit: Int = 100_000,
              _ body: ([String?]) throws -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw ScanIssue.schema }
        defer { sqlite3_finalize(stmt) }
        if let parameter {
            sqlite3_bind_text(stmt, 1, parameter, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        var n = 0
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                guard n < limit else { throw ScanIssue.truncated }
                n += 1
                try body((0..<sqlite3_column_count(stmt)).map { index in
                    guard let text = sqlite3_column_text(stmt, index) else { return nil }
                    return String(cString: text)
                })
            case SQLITE_DONE: return
            default: throw ScanIssue.unreadable
            }
        }
    }

    func schema() throws -> [String: [String]] {
        var tables = [String: [String]]()
        try rows("SELECT name FROM pragma_table_list WHERE schema='main' AND type='table' AND name NOT LIKE 'sqlite_%'", limit: 2000) { row in
            guard let name = row[0] else { return }
            var columns = [String]()
            try rows("SELECT name FROM pragma_table_info(?)", parameter: name) { if let c = $0[0] { columns.append(c) } }
            tables[name] = columns
        }
        return tables
    }
}

