import Foundation
import SQLCipher

struct DatabaseError: Error, LocalizedError {
    let code: Int32
    let detail: String

    var errorDescription: String? {
        switch code & 0xFF {
        case SQLITE_BUSY, SQLITE_LOCKED:
            "The library is busy with another task. Wait a moment, then try again."
        case SQLITE_CORRUPT, SQLITE_NOTADB:
            "The library file is damaged and can’t be read. Move it aside, then add your folders again."
        case SQLITE_FULL:
            "This Mac’s disk is full. Free up some space, then try again."
        case SQLITE_READONLY, SQLITE_CANTOPEN, SQLITE_PERM:
            "The library file can’t be opened or changed. Check that you can write to its folder."
        default:
            "The library couldn’t complete that. Quit and reopen Comfy Output Org, then try again."
        }
    }
}

enum SQLValue: Sendable {
    case int(Int64), double(Double), text(String), data(Data), null

    init(_ value: String?) { self = value.map(SQLValue.text) ?? .null }
}

/// A row that is only valid inside the query closure.
struct SQLRow {
    fileprivate let statement: OpaquePointer

    func int(_ i: Int32) -> Int64 { sqlite3_column_int64(statement, i) }
    func double(_ i: Int32) -> Double { sqlite3_column_double(statement, i) }
    func bool(_ i: Int32) -> Bool { sqlite3_column_int(statement, i) != 0 }
    func isNull(_ i: Int32) -> Bool { sqlite3_column_type(statement, i) == SQLITE_NULL }
    func optInt(_ i: Int32) -> Int64? { isNull(i) ? nil : int(i) }
    func optDouble(_ i: Int32) -> Double? { isNull(i) ? nil : double(i) }
    func data(_ i: Int32) -> Data? {
        guard !isNull(i) else { return nil }
        return sqlite3_column_blob(statement, i).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, i))) } ?? Data()
    }
    func text(_ i: Int32) -> String? {
        guard let pointer = sqlite3_column_text(statement, i) else { return nil }
        return String(cString: pointer)
    }
}

/// Thin wrapper over the SQLite C API. Not Sendable: it lives inside the `LibraryDatabase` actor.
final class SQLiteConnection {
    private let handle: OpaquePointer
    private var statements: [String: OpaquePointer] = [:]
    private var isClosed = false
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// `key` opens an encrypted library, see `LibrarySeal.database`.
    init(path: String, create: Bool = false, key: String? = nil) throws {
        var pointer: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX | (create ? SQLITE_OPEN_CREATE : 0)
        let code = sqlite3_open_v2(path, &pointer, flags, nil)
        guard code == SQLITE_OK, let pointer else {
            let detail = pointer.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close_v2(pointer)
            throw DatabaseError(code: code, detail: detail)
        }
        handle = pointer
        sqlite3_busy_timeout(handle, 5000)
        if let key {  // before anything else, or SQLCipher takes the file for a damaged one
            try execute("PRAGMA key = \"\(key)\"")
            try execute("PRAGMA cipher_compatibility = 4")
        }
        try execute("PRAGMA journal_mode = WAL")
        try execute("PRAGMA foreign_keys = ON")
        try execute("PRAGMA temp_store = MEMORY")  // sorting must not spill prompts into a temporary file
    }

    deinit { close() }

    /// Lets go of the file right away. Nothing can be read or written afterwards.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        statements.values.forEach { sqlite3_finalize($0) }
        statements = [:]
        sqlite3_close_v2(handle)
    }

    /// Runs one or more statements without parameters.
    func execute(_ sql: String) throws {
        try check(sqlite3_exec(handle, sql, nil, nil, nil))
    }

    func run(_ sql: String, _ values: [SQLValue] = []) throws {
        _ = try query(sql, values) { _ in }
    }

    func query<T>(_ sql: String, _ values: [SQLValue] = [], _ map: (SQLRow) throws -> T) throws -> [T] {
        let statement = try prepare(sql)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .int(let v): try check(sqlite3_bind_int64(statement, index, v))
            case .double(let v): try check(sqlite3_bind_double(statement, index, v))
            case .text(let v): try check(sqlite3_bind_text(statement, index, v, -1, Self.transient))
            case .data(let v): try check(v.withUnsafeBytes { sqlite3_bind_blob64(statement, index, $0.baseAddress, UInt64($0.count), Self.transient) })
            case .null: try check(sqlite3_bind_null(statement, index))
            }
        }
        var rows: [T] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return rows }
            guard code == SQLITE_ROW else { throw error(code) }
            rows.append(try map(SQLRow(statement: statement)))
        }
    }

    func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        if let cached = statements[sql] { return cached }
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v3(handle, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &statement, nil))
        guard let statement else { throw DatabaseError(code: SQLITE_MISUSE, detail: "empty statement") }
        statements[sql] = statement
        return statement
    }

    private func check(_ code: Int32) throws {
        if code != SQLITE_OK { throw error(code) }
    }

    private func error(_ code: Int32) -> DatabaseError {
        DatabaseError(code: code, detail: String(cString: sqlite3_errmsg(handle)))
    }
}
