import Foundation
import SQLite3

public enum DatabaseError: Error, CustomStringConvertible {
    case open(String)
    case prepare(String, sql: String)
    case step(String)

    public var description: String {
        switch self {
        case .open(let m): return "open: \(m)"
        case .prepare(let m, let sql): return "prepare: \(m) [\(sql.prefix(80))]"
        case .step(let m): return "step: \(m)"
        }
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// One result row. Values are Int64, Double, String, Data or nil.
public struct Row {
    fileprivate var values: [String: Any]

    public func string(_ key: String) -> String? { values[key] as? String }
    public func int(_ key: String) -> Int64? {
        if let v = values[key] as? Int64 { return v }
        if let v = values[key] as? Double { return Int64(v) }
        return nil
    }
    public func double(_ key: String) -> Double? {
        if let v = values[key] as? Double { return v }
        if let v = values[key] as? Int64 { return Double(v) }
        return nil
    }
    public func bool(_ key: String) -> Bool { (int(key) ?? 0) != 0 }
    public func date(_ key: String) -> Date? { double(key).map { Date(timeIntervalSince1970: $0) } }
}

/// Small thread-safe SQLite wrapper. The app and the Finder extension open the same file
/// in the shared app-group container; WAL mode and a busy timeout let both processes
/// read and write it. `transaction` uses BEGIN IMMEDIATE so that space reservations made
/// by the two processes never overlap.
public final class Database: @unchecked Sendable {
    private var handle: OpaquePointer?
    private let lock = NSRecursiveLock()

    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try open(path: url.path)
    }

    public init(inMemory: Void) throws {
        try open(path: ":memory:")
    }

    private func open(path: String) throws {
        var h: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &h, flags, nil) == SQLITE_OK else {
            let msg = h.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close_v2(h)
            throw DatabaseError.open(msg)
        }
        handle = h
        sqlite3_busy_timeout(h, 15_000)
        _ = try query("PRAGMA journal_mode=WAL")
        try execute("PRAGMA synchronous=NORMAL")
    }

    deinit { sqlite3_close_v2(handle) }

    public func executeScript(_ sql: String) throws {
        lock.lock(); defer { lock.unlock() }
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(handle, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw DatabaseError.step(msg)
        }
    }

    @discardableResult
    public func execute(_ sql: String, _ args: [Any?] = []) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        let stmt = try prepare(sql, args)
        defer { sqlite3_finalize(stmt) }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            if rc == SQLITE_ROW { continue }
            throw DatabaseError.step(String(cString: sqlite3_errmsg(handle)))
        }
        return Int(sqlite3_changes(handle))
    }

    public func query(_ sql: String, _ args: [Any?] = []) throws -> [Row] {
        lock.lock(); defer { lock.unlock() }
        let stmt = try prepare(sql, args)
        defer { sqlite3_finalize(stmt) }
        var rows: [Row] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw DatabaseError.step(String(cString: sqlite3_errmsg(handle))) }
            var values: [String: Any] = [:]
            for i in 0..<sqlite3_column_count(stmt) {
                let name = String(cString: sqlite3_column_name(stmt, i))
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER: values[name] = sqlite3_column_int64(stmt, i)
                case SQLITE_FLOAT: values[name] = sqlite3_column_double(stmt, i)
                case SQLITE_TEXT: values[name] = String(cString: sqlite3_column_text(stmt, i))
                case SQLITE_BLOB:
                    let n = Int(sqlite3_column_bytes(stmt, i))
                    if let p = sqlite3_column_blob(stmt, i) { values[name] = Data(bytes: p, count: n) }
                default: break
                }
            }
            rows.append(Row(values: values))
        }
        return rows
    }

    public func scalarInt(_ sql: String, _ args: [Any?] = []) throws -> Int64 {
        guard let row = try query(sql, args).first else { return 0 }
        return row.values.values.first.flatMap { ($0 as? Int64) ?? ($0 as? Double).map(Int64.init) } ?? 0
    }

    /// Runs `body` inside BEGIN IMMEDIATE ... COMMIT, rolling back on error. Nested calls join
    /// the outer transaction.
    public func transaction<T>(_ body: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        if sqlite3_get_autocommit(handle) == 0 { return try body() }
        try executeScript("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try executeScript("COMMIT")
            return result
        } catch {
            try? executeScript("ROLLBACK")
            throw error
        }
    }

    private func prepare(_ sql: String, _ args: [Any?]) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepare(String(cString: sqlite3_errmsg(handle)), sql: sql)
        }
        for (i, raw) in args.enumerated() {
            let idx = Int32(i + 1)
            switch Database.flatten(raw) {
            case nil: sqlite3_bind_null(stmt, idx)
            case let v as Int64: sqlite3_bind_int64(stmt, idx, v)
            case let v as Int: sqlite3_bind_int64(stmt, idx, Int64(v))
            case let v as Int32: sqlite3_bind_int64(stmt, idx, Int64(v))
            case let v as Bool: sqlite3_bind_int64(stmt, idx, v ? 1 : 0)
            case let v as Double: sqlite3_bind_double(stmt, idx, v)
            case let v as Date: sqlite3_bind_double(stmt, idx, v.timeIntervalSince1970)
            case let v as String: sqlite3_bind_text(stmt, idx, v, -1, SQLITE_TRANSIENT)
            case let v as Data:
                _ = v.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32(v.count), SQLITE_TRANSIENT) }
            case let v?:
                sqlite3_bind_text(stmt, idx, String(describing: v), -1, SQLITE_TRANSIENT)
            }
        }
        return stmt
    }

    /// Unwraps nested optionals (`Optional<Any>.some(Optional<Int64>.none)` → nil).
    private static func flatten(_ value: Any?) -> Any? {
        guard let value else { return nil }
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional {
            guard let child = mirror.children.first else { return nil }
            return flatten(child.value)
        }
        return value
    }
}
