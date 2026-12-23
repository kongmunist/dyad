import Foundation
import CSQLite
import Darwin

public struct WisprImportReport: Codable {
    public let status: String
    public let scanned: Int
    public let changed: Int
    public let elapsedMS: Int64
}

/// A compact, durable copy of Wispr's dictation history. The source is opened read-only,
/// including its live WAL. Re-scanning scalar fields catches edits and late transcription
/// results without reading audio/screenshots or making duplicate hourly snapshots.
public enum WisprArchive {
    public static var defaultSource: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Wispr Flow/flow.sqlite")
    }
    // Explicit allowlist: never copy audio, screenshots, AX trees or surrounding textbox contents.
    private static let fields = ["transcriptEntityId", "timestamp", "asrText", "formattedText",
        "editedText", "pastedText", "serverFinalizedText", "status", "app", "url", "duration",
        "speechDuration", "numWords", "numWordsCorrected", "numDictionaryReplacements",
        "language", "detectedLanguage", "timezoneOffsetMinutes", "appVersion", "platform",
        "transcriptOrigin", "conversationId", "transcriptCommand", "editedTextStatus"]

    public static func sync(source: URL = defaultSource, destination: URL,
                            device: DeviceIdentity, timeBudget: TimeInterval = 10,
                            fullScan: Bool = false) throws -> WisprImportReport {
        let started = DispatchTime.now().uptimeNanoseconds
        func report(_ status: String, _ scanned: Int = 0, _ changed: Int = 0) -> WisprImportReport {
            WisprImportReport(status: status, scanned: scanned, changed: changed,
                elapsedMS: Int64((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000))
        }
        guard FileManager.default.fileExists(atPath: source.path) else { return report("source_missing") }
        let deadline = Deadline(started: started, seconds: max(0, timeBudget))
        let input = try Connection(source, readOnly: true, deadline: deadline)
        let tableInfo = try input.tableColumns("History")
        let available = Set(tableInfo.map(\.name))
        guard available.contains("transcriptEntityId"), available.contains("timestamp") else {
            throw StorageError("Wispr history schema is unsupported (missing ID or timestamp)")
        }
        let columns = fields.filter(available.contains)
        // Also reject BLOB storage if a future Wispr schema changes an allowlisted field's type.
        let selection = columns.map { "CASE WHEN typeof(\"\($0)\")='blob' THEN NULL ELSE \"\($0)\" END" }.joined(separator: ",")
        let blobNames: Set<String> = ["audio", "screenshot", "builtInAudio"]
        let firstBlobCid = tableInfo.filter { blobNames.contains($0.name) }.map(\.cid).min()
        let cidByName = Dictionary(uniqueKeysWithValues: tableInfo.map { ($0.name, $0.cid) })
        let preBlobColumns = firstBlobCid.map { cut in columns.filter { (cidByName[$0] ?? Int.max) < cut } } ?? []
        let hasPostBlobColumns = firstBlobCid.map { cut in columns.contains { (cidByName[$0] ?? -1) > cut } } ?? false

        try input.exec("BEGIN")

        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let output = try Connection(destination, readOnly: false, deadline: deadline)
        chmod(destination.path, 0o600)
        let schema = try output.integer("PRAGMA user_version")
        guard (0...1).contains(schema) else { throw StorageError("Unsupported Wispr archive schema \(schema)") }
        try output.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; BEGIN IMMEDIATE")
        do {
            try output.exec("""
                CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS history(
                    transcript_id TEXT PRIMARY KEY NOT NULL,
                    source_timestamp TEXT, epoch_ms INTEGER, num_words INTEGER,
                    duration_s REAL, speech_duration_s REAL, payload TEXT NOT NULL,
                    first_imported_ms INTEGER NOT NULL, updated_ms INTEGER NOT NULL
                );
                CREATE INDEX IF NOT EXISTS history_time ON history(epoch_ms);
                """)
            let recordedOwner = try output.strings("SELECT value FROM meta WHERE key='device_uuid'").first
            guard recordedOwner == nil || recordedOwner == device.uuid else {
                throw StorageError("Wispr archive belongs to another device")
            }
            let meta = try output.prepare("INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value")
            defer { sqlite3_finalize(meta) }
            func setMeta(_ key: String, _ value: String) throws {
                sqlite3_reset(meta); sqlite3_clear_bindings(meta)
                try output.bind(meta, [key, value]); _ = try output.step(meta)
            }
            try setMeta("device_uuid", device.uuid)
            try setMeta("device_name", device.name)
            try setMeta("source_path", source.path)
            let insert = try output.prepare("""
                INSERT INTO history VALUES(?,?,?,?,?,?,?,?,?)
                ON CONFLICT(transcript_id) DO UPDATE SET
                    source_timestamp=excluded.source_timestamp, epoch_ms=excluded.epoch_ms,
                    num_words=excluded.num_words, duration_s=excluded.duration_s,
                    speech_duration_s=excluded.speech_duration_s, payload=excluded.payload,
                    updated_ms=excluded.updated_ms
                WHERE history.payload <> excluded.payload
                """)
            defer { sqlite3_finalize(insert) }
            let previous = try output.prepare("SELECT payload, epoch_ms FROM history WHERE transcript_id=?")
            defer { sqlite3_finalize(previous) }
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            let recentCutoffMS = now - 7 * 86_400_000
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let whole = ISO8601DateFormatter()
            let cursorFormat = DateFormatter()
            cursorFormat.calendar = Calendar(identifier: .gregorian)
            cursorFormat.locale = Locale(identifier: "en_US_POSIX")
            cursorFormat.timeZone = TimeZone(secondsFromGMT: 0)
            cursorFormat.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS '+00:00'"

            func parseDate(_ raw: String) -> Date? {
                var iso = raw
                if let space = iso.firstIndex(of: " ") { iso.replaceSubrange(space...space, with: "T") }
                iso = iso.replacingOccurrences(of: " ", with: "")
                return fractional.date(from: iso) ?? whole.date(from: iso)
            }
            func lookbackTimestamp(from raw: String, seconds: TimeInterval = 3600) -> String {
                guard let date = parseDate(raw) else { return raw }
                return cursorFormat.string(from: date.addingTimeInterval(-seconds))
            }

            var scanned = 0, changed = 0
            var maxSeenTimestamp = try output.strings("SELECT value FROM meta WHERE key='last_imported_timestamp'").first ?? ""
            var maxSeenEpoch: Int64 = parseDate(maxSeenTimestamp).map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } ?? Int64.min

            func recordSeenTimestamp(_ raw: String?) {
                guard let raw, !raw.isEmpty else { return }
                if let date = parseDate(raw) {
                    let ms = Int64((date.timeIntervalSince1970 * 1000).rounded())
                    if ms > maxSeenEpoch || (ms == maxSeenEpoch && raw > maxSeenTimestamp) {
                        maxSeenEpoch = ms
                        maxSeenTimestamp = raw
                    }
                } else if raw > maxSeenTimestamp {
                    maxSeenTimestamp = raw
                }
            }

            func readRowValues(_ statement: OpaquePointer, cols: [String]) -> [String: Any] {
                var values: [String: Any] = [:]
                for (offset, name) in cols.enumerated() {
                    let index = Int32(offset)
                    switch sqlite3_column_type(statement, index) {
                    case SQLITE_INTEGER: values[name] = sqlite3_column_int64(statement, index)
                    case SQLITE_FLOAT: values[name] = sqlite3_column_double(statement, index)
                    case SQLITE_TEXT:
                        let bytes = sqlite3_column_bytes(statement, index)
                        values[name] = String(decoding: UnsafeBufferPointer(start: sqlite3_column_text(statement, index), count: Int(bytes)), as: UTF8.self)
                    default: values[name] = NSNull()
                    }
                }
                return values
            }

            func upsertRow(_ values: [String: Any]) throws {
                guard let id = values["transcriptEntityId"] as? String, !id.isEmpty else {
                    throw StorageError("Wispr history contains an invalid transcript ID")
                }
                let timestamp = values["timestamp"] as? String
                recordSeenTimestamp(timestamp)
                let payload = String(decoding: try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]), as: UTF8.self)
                sqlite3_reset(previous); sqlite3_clear_bindings(previous)
                try output.bind(previous, [id])
                if try output.step(previous),
                   String(cString: sqlite3_column_text(previous, 0)) == payload {
                    sqlite3_reset(previous)
                    return
                }
                sqlite3_reset(previous)
                let epoch = timestamp.flatMap(parseDate).map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
                sqlite3_reset(insert); sqlite3_clear_bindings(insert)
                try output.bind(insert, [id, timestamp, epoch, values["numWords"], values["duration"],
                    values["speechDuration"], payload, now, now])
                _ = try output.step(insert)
                changed += Int(sqlite3_changes(output.db))
            }

            let existingCount = try output.integer("SELECT COUNT(*) FROM history")
            if maxSeenTimestamp.isEmpty && existingCount > 0 {
                if let latest = try output.strings("SELECT MAX(source_timestamp) FROM history WHERE source_timestamp IS NOT NULL AND source_timestamp <> ''").first,
                   !latest.isEmpty {
                    recordSeenTimestamp(latest)
                }
            }
            let useIncremental = !fullScan && existingCount > 0 && !maxSeenTimestamp.isEmpty
            let useTwoPhase = !useIncremental && existingCount > 0 && hasPostBlobColumns && preBlobColumns.contains("transcriptEntityId") && preBlobColumns.contains("timestamp")

            if useIncremental {
                // Indexed incremental tail scan: uses Wispr's timestamp index instead of
                // full-table scanning 1.7+ GB of inline audio BLOB overflow pages.
                let queryCursor = lookbackTimestamp(from: maxSeenTimestamp, seconds: 3600)
                let rows = try input.prepare("SELECT \(selection) FROM History WHERE timestamp >= ? ORDER BY timestamp ASC")
                defer { sqlite3_finalize(rows) }
                try input.bind(rows, [queryCursor])
                while try input.step(rows) {
                    if deadline.expired { throw StorageError("Wispr import exceeded its time budget") }
                    let values = readRowValues(rows, cols: columns)
                    scanned += 1
                    try upsertRow(values)
                }
            } else if useTwoPhase {
                // Fast pre-BLOB scan avoids walking 100+ MB of inline audio overflow pages in SQLite
                // for unchanged historical rows, while still refreshing any new, recent, or edited rows.
                let preSelection = preBlobColumns.map { "CASE WHEN typeof(\"\($0)\")='blob' THEN NULL ELSE \"\($0)\" END" }.joined(separator: ",")
                let preRows = try input.prepare("SELECT \(preSelection) FROM History")
                defer { sqlite3_finalize(preRows) }
                let byID = try input.prepare("SELECT \(selection) FROM History WHERE transcriptEntityId=?")
                defer { sqlite3_finalize(byID) }
                var idsToFetch: [String] = []
                while try input.step(preRows) {
                    if deadline.expired { throw StorageError("Wispr import exceeded its time budget") }
                    let pre = readRowValues(preRows, cols: preBlobColumns)
                    guard let id = pre["transcriptEntityId"] as? String, !id.isEmpty else {
                        throw StorageError("Wispr history contains an invalid transcript ID")
                    }
                    recordSeenTimestamp(pre["timestamp"] as? String)
                    scanned += 1
                    sqlite3_reset(previous); sqlite3_clear_bindings(previous)
                    try output.bind(previous, [id])
                    var needsFullFetch = true
                    if try output.step(previous) {
                        let storedEpochNull = sqlite3_column_type(previous, 1) == SQLITE_NULL
                        let storedEpoch = storedEpochNull ? nil : sqlite3_column_int64(previous, 1)
                        let isRecent = storedEpoch == nil || storedEpoch! >= recentCutoffMS
                        if !isRecent,
                           let ptr = sqlite3_column_text(previous, 0),
                           let data = String(cString: ptr).data(using: .utf8),
                           let stored = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                            let allPreMatch = preBlobColumns.allSatisfy { col in
                                let lhs = pre[col], rhs = stored[col]
                                if lhs is NSNull || lhs == nil { return rhs == nil || rhs is NSNull }
                                if let s1 = lhs as? String, let s2 = rhs as? String { return s1 == s2 }
                                if let n1 = lhs as? NSNumber, let n2 = rhs as? NSNumber { return n1 == n2 }
                                return false
                            }
                            if allPreMatch { needsFullFetch = false }
                        }
                    }
                    sqlite3_reset(previous)
                    if needsFullFetch { idsToFetch.append(id) }
                }
                for id in idsToFetch {
                    if deadline.expired { throw StorageError("Wispr import exceeded its time budget") }
                    sqlite3_reset(byID); sqlite3_clear_bindings(byID)
                    try input.bind(byID, [id])
                    if try input.step(byID) {
                        try upsertRow(readRowValues(byID, cols: columns))
                    }
                    sqlite3_reset(byID)
                }
            } else {
                let rows = try input.prepare("SELECT \(selection) FROM History")
                defer { sqlite3_finalize(rows) }
                while try input.step(rows) {
                    if deadline.expired { throw StorageError("Wispr import exceeded its time budget") }
                    let values = readRowValues(rows, cols: columns)
                    scanned += 1
                    try upsertRow(values)
                }
            }
            if !maxSeenTimestamp.isEmpty {
                try setMeta("last_imported_timestamp", maxSeenTimestamp)
            }
            try setMeta("last_sync_mode", useIncremental ? "incremental" : (useTwoPhase ? "two_phase" : "full"))
            try setMeta("last_success_ms", String(now))
            try setMeta("last_scanned_rows", String(scanned))
            try setMeta("last_changed_rows", String(changed))
            try setMeta("last_elapsed_ms", String(report("imported").elapsedMS))
            try output.exec("PRAGMA user_version=1; COMMIT")
            return report("imported", scanned, changed)
        } catch {
            // Rollback must remain possible after the progress-handler deadline expires.
            sqlite3_progress_handler(output.db, 0, nil, nil)
            try? output.exec("ROLLBACK")
            throw error
        }
    }

    private final class Deadline {
        let end: UInt64
        init(started: UInt64, seconds: TimeInterval) { end = started + UInt64(seconds * 1_000_000_000) }
        var expired: Bool { DispatchTime.now().uptimeNanoseconds >= end }
    }
    private final class Connection {
        var db: OpaquePointer?
        // Keep the progress callback's context alive until the connection is closed.
        let deadline: Deadline
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        init(_ path: URL, readOnly: Bool, deadline: Deadline) throws {
            self.deadline = deadline
            let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | SQLITE_OPEN_NOMUTEX
            var result = sqlite3_open_v2(path.path, &db, flags, nil)
            if readOnly && result == SQLITE_CANTOPEN && !deadline.expired {
                sqlite3_close(db); db = nil
                Thread.sleep(forTimeInterval: 0.25)
                result = sqlite3_open_v2(path.path, &db, flags, nil)
            }
            guard result == SQLITE_OK else {
                let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
                sqlite3_close(db); db = nil
                throw StorageError("Wispr database: \(message)")
            }
            sqlite3_busy_timeout(db, 200)
            sqlite3_progress_handler(db, 1000, { pointer in
                guard let pointer else { return 1 }
                return Unmanaged<Deadline>.fromOpaque(pointer).takeUnretainedValue().expired ? 1 : 0
            }, Unmanaged.passUnretained(deadline).toOpaque())
        }
        deinit { sqlite3_close_v2(db) }
        func check(_ code: Int32) throws {
            guard code == SQLITE_OK else { throw StorageError("Wispr database: \(String(cString: sqlite3_errmsg(db))) (\(code))") }
        }
        func exec(_ sql: String) throws { try check(sqlite3_exec(db, sql, nil, nil, nil)) }
        func prepare(_ sql: String) throws -> OpaquePointer {
            var statement: OpaquePointer?
            try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil))
            return statement!
        }
        func strings(_ sql: String, column: Int32 = 0) throws -> [String] {
            let statement = try prepare(sql); defer { sqlite3_finalize(statement) }
            var result: [String] = []
            while try step(statement) { result.append(String(cString: sqlite3_column_text(statement, column))) }
            return result
        }
        func tableColumns(_ table: String) throws -> [(cid: Int, name: String)] {
            let statement = try prepare("PRAGMA table_info(\(table))"); defer { sqlite3_finalize(statement) }
            var result: [(Int, String)] = []
            while try step(statement) {
                result.append((Int(sqlite3_column_int64(statement, 0)), String(cString: sqlite3_column_text(statement, 1))))
            }
            return result
        }
        func integer(_ sql: String) throws -> Int64 {
            let statement = try prepare(sql); defer { sqlite3_finalize(statement) }
            return try step(statement) ? sqlite3_column_int64(statement, 0) : 0
        }
        func step(_ statement: OpaquePointer) throws -> Bool {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            case let error: try check(error); return false
            }
        }
        func bind(_ statement: OpaquePointer, _ values: [Any?]) throws {
            for (offset, value) in values.enumerated() {
                let index = Int32(offset + 1), result: Int32
                if let text = value as? String { result = sqlite3_bind_text(statement, index, text, -1, transient) }
                else if let number = value as? NSNumber {
                    if ["f", "d"].contains(String(cString: number.objCType)) { result = sqlite3_bind_double(statement, index, number.doubleValue) }
                    else { result = sqlite3_bind_int64(statement, index, number.int64Value) }
                } else { result = sqlite3_bind_null(statement, index) }
                try check(result)
            }
        }
    }
}
