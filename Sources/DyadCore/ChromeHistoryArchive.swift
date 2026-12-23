import CSQLite
import Darwin
import Foundation

/// Strictly read-only incremental importer for Google Chrome's `History` SQLite database
/// (`~/Library/Application Support/Google/Chrome/Default/History`).
///
/// Copies `History` (plus `-wal` / `-shm` if present) to an isolated `0600` temporary directory
/// before opening SQLite so it never locks or contends with a live Chrome process, and deletes
/// the temporary copy in `defer`.
///
/// Stores incremental visits in `<device>/browser/chrome_history.sqlite` (`PRAGMA user_version = 1`).
public enum ChromeHistoryArchive {
    /// Seconds between Chrome WebKit epoch (1601-01-01T00:00:00Z) and Unix epoch (1970-01-01T00:00:00Z).
    public static let webKitEpochOffsetSeconds: Int64 = 11_644_473_600
    public static let webKitEpochOffsetMS: Int64 = 11_644_473_600_000

    public static let defaultSource: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Google/Chrome/Default/History")

    public struct Report: Codable, Equatable {
        public let status: String
        public let scanned: Int
        public let inserted: Int
        public let batches: Int
        public let hasMore: Bool
        public let lastVisitID: Int64
        public let elapsedMS: Int64

        public init(
            status: String,
            scanned: Int = 0,
            inserted: Int = 0,
            batches: Int = 0,
            hasMore: Bool = false,
            lastVisitID: Int64 = 0,
            elapsedMS: Int64 = 0
        ) {
            self.status = status
            self.scanned = scanned
            self.inserted = inserted
            self.batches = batches
            self.hasMore = hasMore
            self.lastVisitID = lastVisitID
            self.elapsedMS = elapsedMS
        }
    }

    // MARK: - Pure Helpers

    /// Convert Chrome WebKit microseconds (since 1601-01-01T00:00:00Z) to Unix epoch milliseconds.
    public static func webKitMicrosToEpochMS(_ webKitMicros: Int64) -> Int64 {
        guard webKitMicros > 0 else { return 0 }
        return (webKitMicros / 1_000) - webKitEpochOffsetMS
    }

    /// Extract a clean lowercase host/domain string from a visited URL.
    public static func extractDomain(from urlString: String) -> String {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let components = URLComponents(string: trimmed)
        let url = URL(string: trimmed)
        let scheme = (components?.scheme ?? url?.scheme)?.lowercased()
        let rawHost = (components?.host ?? url?.host)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if let rawHost, !rawHost.isEmpty {
            let cleanedHost = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
            if let scheme, scheme != "http" && scheme != "https" {
                return "\(scheme)://\(cleanedHost)"
            }
            return cleanedHost
        }

        if let scheme, !scheme.isEmpty {
            if scheme == "about" {
                return trimmed.lowercased()
            }
            return scheme
        }
        return ""
    }

    // MARK: - Incremental Sync

    public static func sync(
        source: URL = defaultSource,
        destination: URL,
        device: DeviceIdentity,
        timeBudget: TimeInterval = 5.0,
        batchSize: Int = 10_000,
        maxRowsPerSync: Int = 50_000,
        fullScan: Bool = false
    ) throws -> Report {
        let started = DispatchTime.now().uptimeNanoseconds
        let deadline = Deadline(started: started, seconds: max(0.5, timeBudget))
        let effectiveBatchSize = max(1, min(batchSize, 50_000))
        let effectiveMaxRows = max(effectiveBatchSize, min(maxRowsPerSync, 50_000))
        func report(
            _ status: String,
            scanned: Int = 0,
            inserted: Int = 0,
            batches: Int = 0,
            hasMore: Bool = false,
            lastVisitID: Int64 = 0
        ) -> Report {
            Report(
                status: status,
                scanned: scanned,
                inserted: inserted,
                batches: batches,
                hasMore: hasMore,
                lastVisitID: lastVisitID,
                elapsedMS: Int64((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
            )
        }

        if access(source.path, R_OK) != 0 {
            let err = errno
            if err == EPERM || err == EACCES {
                return report("permission_denied")
            }
            if err == ENOENT || err == ENOTDIR {
                return report("source_missing")
            }
        }
        guard FileManager.default.fileExists(atPath: source.path) else {
            return report("source_missing")
        }

        // Copy History (+ optional -wal / -shm) to a private 0700 temp directory to avoid SQLITE_BUSY with Chrome.
        let fm = FileManager.default
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("dyad-chrome-history-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: tempDir) }

        let tempHistory = tempDir.appendingPathComponent("History")
        do {
            try fm.copyItem(at: source, to: tempHistory)
            chmod(tempHistory.path, 0o600)
        } catch {
            let ns = error as NSError
            if ns.domain == NSCocoaErrorDomain && (ns.code == NSFileReadNoPermissionError || ns.code == 257) {
                return report("permission_denied")
            }
            if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError {
                return report("source_missing")
            }
            throw StorageError("Chrome History copy failed: \(error.localizedDescription)")
        }

        var copiedWAL = false
        for suffix in ["-wal", "-shm"] {
            let sidecarSrc = URL(fileURLWithPath: source.path + suffix)
            if fm.fileExists(atPath: sidecarSrc.path) {
                let sidecarDst = URL(fileURLWithPath: tempHistory.path + suffix)
                if (try? fm.copyItem(at: sidecarSrc, to: sidecarDst)) != nil {
                    chmod(sidecarDst.path, 0o600)
                    if suffix == "-wal" { copiedWAL = true }
                }
            }
        }

        let input: Connection
        do {
            let ro = try Connection(tempHistory, readOnly: true, deadline: deadline)
            try ro.exec("PRAGMA query_only=ON")
            _ = try ro.tableColumns("visits")
            input = ro
        } catch {
            // If Chrome had an active -wal without -shm, opening the throwaway temp copy RW+query_only
            // allows SQLite to build a temporary -shm index to replay WAL pages safely without writing.
            if copiedWAL {
                let rw = try Connection(tempHistory, readOnly: false, deadline: deadline)
                try rw.exec("PRAGMA query_only=ON")
                input = rw
            } else {
                throw error
            }
        }

        let visitCols = Set(try input.tableColumns("visits"))
        let urlCols = Set(try input.tableColumns("urls"))
        guard visitCols.contains("id"),
              visitCols.contains("url"),
              visitCols.contains("visit_time"),
              urlCols.contains("id"),
              urlCols.contains("url") else {
            throw StorageError("Chrome History schema is unsupported (missing visits/urls columns)")
        }

        let searchCols = Set((try? input.tableColumns("keyword_search_terms")) ?? [])
        let hasSearchTerms = searchCols.contains("url_id") && searchCols.contains("term")
        let titleExpr = urlCols.contains("title") ? "u.title" : "NULL"
        let durationExpr = visitCols.contains("visit_duration") ? "COALESCE(v.visit_duration, 0)" : "0"
        let transitionExpr = visitCols.contains("transition") ? "COALESCE(v.transition, 0)" : "0"
        let fromVisitExpr = visitCols.contains("from_visit") ? "v.from_visit" : "NULL"
        // Correlated scalar lookup avoids row duplication if multiple keyword_search_terms share url_id.
        let searchExpr = hasSearchTerms
            ? "(SELECT k.term FROM keyword_search_terms k WHERE k.url_id = u.id LIMIT 1)"
            : "NULL"

        try fm.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let output = try Connection(destination, readOnly: false, deadline: deadline)
        chmod(destination.path, 0o600)
        let schema = try output.integer("PRAGMA user_version")
        guard (0...1).contains(schema) else {
            throw StorageError("Unsupported Chrome History archive schema \(schema)")
        }

        try output.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; BEGIN IMMEDIATE")
        var cursorVisitID: Int64 = 0
        do {
            try output.exec("""
                CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS chrome_visits(
                    visit_id INTEGER PRIMARY KEY,
                    visit_time_ms INTEGER NOT NULL,
                    url TEXT NOT NULL,
                    domain TEXT NOT NULL,
                    title TEXT,
                    visit_duration_ms INTEGER NOT NULL,
                    transition INTEGER NOT NULL,
                    from_visit INTEGER,
                    search_term TEXT,
                    imported_ms INTEGER NOT NULL
                );
                CREATE INDEX IF NOT EXISTS chrome_visits_time ON chrome_visits(visit_time_ms);
                CREATE INDEX IF NOT EXISTS chrome_visits_domain_time ON chrome_visits(domain, visit_time_ms);
                """)
            let recordedOwner = try output.strings("SELECT value FROM meta WHERE key='device_uuid'").first
            guard recordedOwner == nil || recordedOwner == device.uuid else {
                throw StorageError("Chrome History archive belongs to another device")
            }

            let initMeta = try output.prepare(
                "INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value"
            )
            defer { sqlite3_finalize(initMeta) }
            for (k, v) in [("device_uuid", device.uuid), ("device_name", device.name), ("source_path", source.path)] {
                sqlite3_reset(initMeta); sqlite3_clear_bindings(initMeta)
                try output.bind(initMeta, [k, v]); _ = try output.step(initMeta)
            }

            if !fullScan {
                if let rawID = try output.strings("SELECT value FROM meta WHERE key='last_visit_id'").first,
                   let parsedID = Int64(rawID) {
                    cursorVisitID = parsedID
                } else {
                    cursorVisitID = try output.integer("SELECT COALESCE(MAX(visit_id), 0) FROM chrome_visits")
                }
            }
            if schema < 1 {
                try output.exec("PRAGMA user_version=1")
            }
            try output.exec("COMMIT")
        } catch {
            sqlite3_progress_handler(output.db, 0, nil, nil)
            try? output.exec("ROLLBACK")
            throw error
        }

        let selectSQL = """
            SELECT v.id, v.visit_time, u.url, \(titleExpr),
                   \(durationExpr), \(transitionExpr), \(fromVisitExpr), \(searchExpr)
            FROM visits v
            INNER JOIN urls u ON v.url = u.id
            WHERE v.id > ?
            ORDER BY v.id ASC
            LIMIT ?
            """
        let rowsStmt = try input.prepare(selectSQL)
        defer { sqlite3_finalize(rowsStmt) }

        let insertVisit = try output.prepare("""
            INSERT INTO chrome_visits(
                visit_id, visit_time_ms, url, domain, title,
                visit_duration_ms, transition, from_visit, search_term, imported_ms
            ) VALUES(?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(visit_id) DO UPDATE SET
                visit_duration_ms=excluded.visit_duration_ms,
                title=COALESCE(excluded.title, chrome_visits.title),
                search_term=COALESCE(excluded.search_term, chrome_visits.search_term)
            WHERE chrome_visits.visit_duration_ms <> excluded.visit_duration_ms
               OR COALESCE(chrome_visits.title, '') <> COALESCE(excluded.title, '')
               OR COALESCE(chrome_visits.search_term, '') <> COALESCE(excluded.search_term, '')
            """)
        defer { sqlite3_finalize(insertVisit) }

        let metaStmt = try output.prepare(
            "INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value"
        )
        defer { sqlite3_finalize(metaStmt) }
        func setMeta(_ key: String, _ value: String) throws {
            sqlite3_reset(metaStmt); sqlite3_clear_bindings(metaStmt)
            try output.bind(metaStmt, [key, value]); _ = try output.step(metaStmt)
        }

        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
        var queryAfterID: Int64 = fullScan ? 0 : cursorVisitID
        var maxSeenID: Int64 = cursorVisitID
        var totalScanned = 0
        var totalInserted = 0
        var batches = 0
        var hasMore = false

        try input.exec("BEGIN")
        defer { try? input.exec("END") }

        while totalScanned < effectiveMaxRows {
            if batches > 0 && deadline.remainingSeconds < 0.25 {
                hasMore = true
                break
            }
            let batchLimit = min(effectiveBatchSize, effectiveMaxRows - totalScanned)
            sqlite3_reset(rowsStmt); sqlite3_clear_bindings(rowsStmt)
            try input.bind(rowsStmt, [queryAfterID, batchLimit])

            try output.exec("BEGIN IMMEDIATE")
            var batchFetched = 0
            var batchLastID = queryAfterID
            var hitDeadlineMidBatch = false
            do {
                while try input.step(rowsStmt) {
                    batchFetched += 1
                    let visitID = sqlite3_column_int64(rowsStmt, 0)
                    batchLastID = visitID
                    if visitID > maxSeenID { maxSeenID = visitID }

                    let visitTimeMicros = sqlite3_column_int64(rowsStmt, 1)
                    guard let url = readText(rowsStmt, 2), !url.isEmpty else {
                        if deadline.expired { hitDeadlineMidBatch = true; break }
                        continue
                    }
                    let visitTimeMS = webKitMicrosToEpochMS(visitTimeMicros)
                    let domain = extractDomain(from: url)
                    let title = readText(rowsStmt, 3)
                    let durationMicros = sqlite3_column_int64(rowsStmt, 4)
                    let durationMS = max(0, durationMicros / 1_000)
                    let transition = sqlite3_column_int64(rowsStmt, 5)
                    let fromVisit: Int64? = sqlite3_column_type(rowsStmt, 6) == SQLITE_NULL
                        ? nil
                        : sqlite3_column_int64(rowsStmt, 6)
                    let searchTerm = readText(rowsStmt, 7)

                    totalScanned += 1

                    sqlite3_reset(insertVisit); sqlite3_clear_bindings(insertVisit)
                    try output.bind(insertVisit, [
                        visitID,
                        visitTimeMS,
                        url,
                        domain,
                        title,
                        durationMS,
                        transition,
                        fromVisit,
                        searchTerm,
                        nowMS,
                    ])
                    _ = try output.step(insertVisit)
                    totalInserted += Int(sqlite3_changes(output.db))

                    if deadline.expired {
                        hitDeadlineMidBatch = true
                        break
                    }
                }

                batches += 1
                try setMeta("last_visit_id", String(maxSeenID))
                try setMeta("last_success_ms", String(nowMS))
                try setMeta("last_scanned_rows", String(totalScanned))
                try setMeta("last_inserted_rows", String(totalInserted))
                try setMeta("last_batches", String(batches))
                try output.exec("COMMIT")
            } catch {
                sqlite3_progress_handler(output.db, 0, nil, nil)
                try? output.exec("ROLLBACK")
                throw error
            }

            queryAfterID = batchLastID

            if hitDeadlineMidBatch {
                hasMore = true
                break
            }
            if batchFetched < batchLimit {
                hasMore = false
                break
            }
            if totalScanned >= effectiveMaxRows {
                sqlite3_reset(rowsStmt); sqlite3_clear_bindings(rowsStmt)
                try input.bind(rowsStmt, [queryAfterID, 1])
                hasMore = (try? input.step(rowsStmt)) == true
                break
            }
        }

        let latestVisitMS = (try? output.integer("SELECT COALESCE(MAX(visit_time_ms), 0) FROM chrome_visits")) ?? 0
        try? output.exec("BEGIN IMMEDIATE")
        try? setMeta("latest_visit_ms", String(latestVisitMS))
        try? output.exec("COMMIT")

        return report(
            "imported",
            scanned: totalScanned,
            inserted: totalInserted,
            batches: batches,
            hasMore: hasMore,
            lastVisitID: maxSeenID
        )
    }

    // MARK: - Local SQLite Helpers

    private static func readText(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(statement, index) else { return nil }
        let bytes = sqlite3_column_bytes(statement, index)
        return String(decoding: UnsafeBufferPointer(start: ptr, count: Int(bytes)), as: UTF8.self)
    }

    private final class Deadline {
        let end: UInt64
        init(started: UInt64, seconds: TimeInterval) {
            end = started + UInt64(seconds * 1_000_000_000)
        }
        var expired: Bool { DispatchTime.now().uptimeNanoseconds >= end }
        var remainingSeconds: TimeInterval {
            let now = DispatchTime.now().uptimeNanoseconds
            guard end > now else { return 0 }
            return Double(end - now) / 1_000_000_000.0
        }
    }

    private final class Connection {
        var db: OpaquePointer?
        let deadline: Deadline
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        init(_ path: URL, readOnly: Bool, deadline: Deadline) throws {
            self.deadline = deadline
            let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | SQLITE_OPEN_NOMUTEX
            let result = sqlite3_open_v2(path.path, &db, flags, nil)
            guard result == SQLITE_OK else {
                let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
                sqlite3_close(db); db = nil
                throw StorageError("Chrome History database: \(message) (\(result))")
            }
            sqlite3_busy_timeout(db, 300)
            sqlite3_progress_handler(db, 1000, { pointer in
                guard let pointer else { return 1 }
                return Unmanaged<Deadline>.fromOpaque(pointer).takeUnretainedValue().expired ? 1 : 0
            }, Unmanaged.passUnretained(deadline).toOpaque())
        }
        deinit { sqlite3_close_v2(db) }

        func check(_ code: Int32) throws {
            guard code == SQLITE_OK else {
                throw StorageError("Chrome History database: \(String(cString: sqlite3_errmsg(db))) (\(code))")
            }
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
            while try step(statement) {
                if let ptr = sqlite3_column_text(statement, column) {
                    result.append(String(cString: ptr))
                }
            }
            return result
        }
        func tableColumns(_ table: String) throws -> [String] {
            let statement = try prepare("PRAGMA table_info(\(table))"); defer { sqlite3_finalize(statement) }
            var result: [String] = []
            while try step(statement) {
                if let ptr = sqlite3_column_text(statement, 1) {
                    result.append(String(cString: ptr))
                }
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
                else if let num = value as? Int64 { result = sqlite3_bind_int64(statement, index, num) }
                else if let num = value as? Int { result = sqlite3_bind_int64(statement, index, Int64(num)) }
                else if let num = value as? Double { result = sqlite3_bind_double(statement, index, num) }
                else { result = sqlite3_bind_null(statement, index) }
                try check(result)
            }
        }
    }
}
