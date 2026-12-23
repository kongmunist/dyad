import Foundation
import CSQLite
import Darwin
import CryptoKit

public struct StorageError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// One connection, owned exclusively by the writer queue. No network work on ingress.
public final class Database {
    private var db: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]
    private var contexts: [String: Int64] = [:]
    private var sessionID: Int64 = 0
    public let path: String
    public let device: DeviceIdentity
    /// Schema 3 adds device identity: a `meta` key/value table naming the recording device, and
    /// `device_uuid`/`device_name` on each `sessions` row. Schema 4 adds nullable scroll columns
    /// (`scroll_dx`, `scroll_dy`, `scroll_phase`, `momentum_phase`) to `mouse_events`.
    /// Schema 5 adds compact, versioned IMU sample blocks in `imu_chunks`.
    /// Schema 6 supports verified lossless archival blocks, with retry watermarks.
    public static let schemaVersion: Int64 = 6
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(path: String, session: String, device: DeviceIdentity = .current()) throws {
        self.path = path; self.device = device
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            let error = StorageError("Cannot open database: \(String(cString: sqlite3_errmsg(db)))")
            sqlite3_close(db); db = nil
            throw error
        }
        do {
            chmod(path, 0o600)
            sqlite3_busy_timeout(db, 3000)
            let version = try scalar("PRAGMA user_version")
            guard (0...Database.schemaVersion).contains(version) else { throw StorageError("Unsupported schema version \(version)") }
            if version == 0 {
                // Enable incremental auto-vacuum on brand-new monthly databases before table creation so
                // archive_worker can reclaim freed pages without full-DB VACUUM locks.
                try exec("PRAGMA auto_vacuum=INCREMENTAL;")
            }
            try exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON; PRAGMA cache_size=-2048; PRAGMA wal_autocheckpoint=1000;")
            try exec("""
                CREATE TABLE IF NOT EXISTS sessions(id INTEGER PRIMARY KEY, uuid TEXT NOT NULL UNIQUE);
                CREATE TABLE IF NOT EXISTS contexts(id INTEGER PRIMARY KEY, digest BLOB NOT NULL UNIQUE, json TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS events(
                    id INTEGER PRIMARY KEY,
                    session_id INTEGER NOT NULL REFERENCES sessions(id),
                    seq INTEGER NOT NULL,
                    epoch_ms INTEGER NOT NULL,
                    continuous_ns INTEGER NOT NULL,
                    kind INTEGER NOT NULL,
                    pid INTEGER,
                    context_id INTEGER REFERENCES contexts(id),
                    detail TEXT,
                    key_code INTEGER,
                    flags INTEGER,
                    is_repeat INTEGER,
                    source_ns INTEGER,
                    UNIQUE(session_id, seq)
                );
                CREATE INDEX IF NOT EXISTS events_time ON events(epoch_ms);
                CREATE INDEX IF NOT EXISTS events_listening_time ON events(epoch_ms) WHERE kind=15;
                CREATE TABLE IF NOT EXISTS mouse_events(
                    event_id INTEGER PRIMARY KEY REFERENCES events(id),
                    x REAL NOT NULL, y REAL NOT NULL, event_type INTEGER NOT NULL,
                    button INTEGER, click_count INTEGER, observations INTEGER NOT NULL
                );
                """)
            try migrateSchema()
            try run("INSERT OR IGNORE INTO sessions(uuid,device_uuid,device_name) VALUES (?,?,?)",
                    [.text(session), .text(device.uuid), .text(device.name)])
            sessionID = try scalar("SELECT id FROM sessions WHERE uuid=?", [.text(session)])
        } catch { close(); throw error }
    }
    deinit { close() }
    /// Idempotent migrations. A file already owned by another device is refused, so a synced
    /// folder can never be appended to by the wrong Mac.
    private func migrateSchema() throws {
        try exec("BEGIN IMMEDIATE")
        do {
            try exec("CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
            try exec("""
                CREATE TABLE IF NOT EXISTS imu_chunks(
                    event_id INTEGER PRIMARY KEY REFERENCES events(id),
                    encoding INTEGER NOT NULL, sample_count INTEGER NOT NULL, samples BLOB NOT NULL
                );
                """)
            let columns = try columnNames("sessions")
            try exec("""
                CREATE TABLE IF NOT EXISTS archive_blocks(
                    id INTEGER PRIMARY KEY, group_name TEXT NOT NULL,
                    first_id INTEGER NOT NULL,last_id INTEGER NOT NULL,
                    first_ms INTEGER NOT NULL,last_ms INTEGER NOT NULL,
                    row_count INTEGER NOT NULL,raw_size INTEGER NOT NULL,
                    codec TEXT NOT NULL,sha256 BLOB NOT NULL,payload BLOB NOT NULL,
                    UNIQUE(group_name,first_id));
                CREATE INDEX IF NOT EXISTS archive_blocks_time ON archive_blocks(group_name,first_ms,last_ms);
                CREATE TABLE IF NOT EXISTS archive_watermarks(
                    session_id INTEGER PRIMARY KEY REFERENCES sessions(id),seq INTEGER NOT NULL);
                CREATE TABLE IF NOT EXISTS archive_maintenance(key TEXT PRIMARY KEY,value TEXT NOT NULL);
                """)
            for column in ["device_uuid", "device_name"] where !columns.contains(column) {
                try exec("ALTER TABLE sessions ADD COLUMN \(column) TEXT")
            }
            let mouseColumns = try columnNames("mouse_events")
            for column in ["scroll_dx", "scroll_dy", "scroll_phase", "momentum_phase"] where !mouseColumns.contains(column) {
                try exec("ALTER TABLE mouse_events ADD COLUMN \(column) INTEGER")
            }
            if let owner = try text("SELECT value FROM meta WHERE key='device_uuid'"), owner != device.uuid {
                throw StorageError("\((path as NSString).lastPathComponent) belongs to device \(owner), not this Mac (\(device.uuid)). Do not record into another Mac's synced files.")
            }
            let values: [(String, String?)] = [("device_uuid", device.uuid), ("device_name", device.name),
                                               ("computer_name", device.computerName), ("local_host_name", device.localHostName)]
            for (key, value) in values {
                if let value { try run("INSERT OR IGNORE INTO meta(key,value) VALUES (?,?)", [.text(key), .text(value)]) }
            }
            try exec("PRAGMA user_version=\(Database.schemaVersion)")
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK"); throw error
        }
    }
    private func columnNames(_ table: String) throws -> Set<String> {
        var columns = Set<String>()
        let info = try prepare("PRAGMA table_info(\(table))", [])
        while sqlite3_step(info) == SQLITE_ROW { columns.insert(String(cString: sqlite3_column_text(info, 1))) }
        sqlite3_reset(info)
        return columns
    }
    private func text(_ sql: String) throws -> String? {
        let statement = try prepare(sql, [])
        defer { sqlite3_reset(statement) }
        let code = sqlite3_step(statement)
        if code == SQLITE_DONE { return nil }
        try check(code, expected: SQLITE_ROW)
        guard let pointer = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: pointer)
    }
    public func close() {
        statements.values.forEach { sqlite3_finalize($0) }
        statements.removeAll()
        if let db { sqlite3_close_v2(db) }
        db = nil
    }
    public func append(_ records: [Record]) throws {
        guard !records.isEmpty else { return }
        try exec("BEGIN IMMEDIATE")
        do {
            for record in records {
                var context: Int64?
                if record.kind == .context, let json = record.payload {
                    if let cached = contexts[json] { context = cached }
                    else {
                        let digest = Data(SHA256.hash(data: Data(json.utf8)))
                        try run("INSERT OR IGNORE INTO contexts(digest,json) VALUES (?,?)", [.blob(digest), .text(json)])
                        context = try scalar("SELECT id FROM contexts WHERE digest=?", [.blob(digest)])
                        if contexts.count >= 256 { contexts.removeAll(keepingCapacity: true) }
                        contexts[json] = context
                    }
                }
                try run("""
                    INSERT OR IGNORE INTO events(session_id,seq,epoch_ms,continuous_ns,kind,pid,context_id,detail,key_code,flags,is_repeat,source_ns)
                    SELECT ?,?,?,?,?,?,?,?,?,?,?,?
                    WHERE NOT EXISTS(SELECT 1 FROM archive_watermarks WHERE session_id=? AND seq>=?)
                    """, [.integer(sessionID), .integer(record.sequence), .integer(record.stamp.epochMS),
                          .integer(record.stamp.continuousNS), .integer(record.kind.rawValue),
                          .optional(record.pid.map(Int64.init)), .optional(context),
                          record.kind == .context ? .null : record.payload.map(Value.text) ?? .null,
                          .optional(record.keyCode), .optional(record.flags),
                          .optional(record.isRepeat.map { $0 ? 1 : 0 }), .optional(record.sourceNS),
                          .integer(sessionID), .integer(record.sequence)])
                if let mouse = record.mouse {
                    try run("""
                        INSERT OR IGNORE INTO mouse_events(event_id,x,y,event_type,button,click_count,observations,
                            scroll_dx,scroll_dy,scroll_phase,momentum_phase)
                        SELECT id,?,?,?,?,?,?,?,?,?,? FROM events WHERE session_id=? AND seq=?
                        """, [.real(mouse.x), .real(mouse.y), .integer(mouse.eventType),
                              .optional(mouse.button), .optional(mouse.clickCount), .integer(mouse.observations),
                              .optional(mouse.scroll?.dx), .optional(mouse.scroll?.dy),
                              .optional(mouse.scroll?.phase), .optional(mouse.scroll?.momentumPhase),
                              .integer(sessionID), .integer(record.sequence)])
                }
                if let imu = record.imu {
                    try run("""
                        INSERT OR IGNORE INTO imu_chunks(event_id,encoding,sample_count,samples)
                        SELECT id,1,?,? FROM events WHERE session_id=? AND seq=?
                        """, [.integer(Int64(imu.count)), .blob(imu.data),
                              .integer(sessionID), .integer(record.sequence)])
                }
            }
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            // IDs inserted by a rolled-back transaction are no longer valid.
            contexts.removeAll(keepingCapacity: true)
            throw error
        }
    }
    public func checkpoint() throws { try exec("PRAGMA wal_checkpoint(TRUNCATE)") }

    private enum Value {
        case integer(Int64), real(Double), text(String), blob(Data), null
        static func optional(_ value: Int64?) -> Value { value.map(Value.integer) ?? .null }
    }
    private func prepare(_ sql: String, _ values: [Value]) throws -> OpaquePointer {
        guard db != nil else { throw StorageError("Database closed") }
        let statement: OpaquePointer
        if let cached = statements[sql] { statement = cached }
        else {
            var pointer: OpaquePointer?
            try check(sqlite3_prepare_v2(db, sql, -1, &pointer, nil))
            guard let pointer else { throw StorageError("Empty SQL statement") }
            statement = pointer; statements[sql] = pointer
        }
        sqlite3_reset(statement); sqlite3_clear_bindings(statement)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .real(let number): try check(sqlite3_bind_double(statement, index, number))
            case .integer(let number): try check(sqlite3_bind_int64(statement, index, number))
            case .text(let string): try check(sqlite3_bind_text(statement, index, string, -1, transient))
            case .blob(let data):
                try data.withUnsafeBytes { bytes in
                    try check(sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(bytes.count), transient))
                }
            case .null: try check(sqlite3_bind_null(statement, index))
            }
        }
        return statement
    }
    private func run(_ sql: String, _ values: [Value] = []) throws {
        let statement = try prepare(sql, values)
        defer { sqlite3_reset(statement) }
        try check(sqlite3_step(statement), expected: SQLITE_DONE)
    }
    private func scalar(_ sql: String, _ values: [Value] = []) throws -> Int64 {
        let statement = try prepare(sql, values)
        defer { sqlite3_reset(statement) }
        try check(sqlite3_step(statement), expected: SQLITE_ROW)
        return sqlite3_column_int64(statement, 0)
    }
    private func exec(_ sql: String) throws { try check(sqlite3_exec(db, sql, nil, nil, nil)) }
    private func check(_ code: Int32, expected: Int32 = SQLITE_OK) throws {
        if code != expected { throw StorageError("SQLite \(code): \(String(cString: sqlite3_errmsg(db)))") }
    }
}

public final class MonthlyStore {
    public let directory: URL
    private let session: String
    private let device: DeviceIdentity
    private var month: String?
    private var database: Database?
    private var nextSpaceCheck = Date.distantPast
    private let formatter: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0); f.dateFormat = "yyyy-MM"
        return f
    }()
    public init(directory: URL, session: String = UUID().uuidString, device: DeviceIdentity = .current()) throws {
        self.directory = directory; self.session = session; self.device = device
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }
    public func append(_ records: [Record]) throws {
        if !records.isEmpty && Date() >= nextSpaceCheck {
            let attributes = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
            if let bytes = attributes[.systemFreeSize] as? NSNumber, bytes.int64Value < 256 * 1024 * 1024 {
                throw StorageError("Less than 256 MiB free; recording stopped. Archive logs or free space, then retry.")
            }
            nextSpaceCheck = Date().addingTimeInterval(30)
        }
        // Split at month boundaries, including backward wall-clock corrections.
        var start = 0
        while start < records.count {
            let key = monthKey(records[start])
            var end = start + 1
            while end < records.count && monthKey(records[end]) == key { end += 1 }
            if key != month {
                database?.close(); database = nil; month = nil
                database = try Database(path: directory.appendingPathComponent("\(key).sqlite").path, session: session, device: device)
                month = key
            }
            try database!.append(Array(records[start..<end]))
            start = end
        }
    }
    public func close() { database?.close(); database = nil; month = nil }
    private func monthKey(_ record: Record) -> String {
        formatter.string(from: Date(timeIntervalSince1970: Double(record.stamp.epochMS) / 1000))
    }
}
