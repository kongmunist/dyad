import Foundation
import CSQLite
import Darwin

public struct ScreenTimeImportReport: Codable, Equatable {
    public let status: String
    public let scanned: Int
    public let changed: Int
    public let remoteChanged: Int
    public let elapsedMS: Int64
    public let batches: Int
    public let hasMore: Bool
    public let syncPeerCount: Int

    public init(
        status: String,
        scanned: Int,
        changed: Int,
        remoteChanged: Int,
        elapsedMS: Int64,
        batches: Int = 0,
        hasMore: Bool = false,
        syncPeerCount: Int = 0
    ) {
        self.status = status
        self.scanned = scanned
        self.changed = changed
        self.remoteChanged = remoteChanged
        self.elapsedMS = elapsedMS
        self.batches = batches
        self.hasMore = hasMore
        self.syncPeerCount = syncPeerCount
    }
}

/// Strictly read-only incremental importer for macOS CoreDuet `knowledgeC.db` (`/app/usage`),
/// capturing synced iPhone/iPad Screen Time alongside local app usage into `<device>/phone/screentime.sqlite`.
/// Loops 10,000-row batches cleanly within a 5-second wall-clock budget (up to 100k rows/tick),
/// committing each batch atomically so large catch-ups never block startup or lose progress.
/// Requires Full Disk Access; fails gracefully with `status = "full_disk_access_required"` when denied.
public enum ScreenTimeArchive {
    /// CoreData / Apple Reference Date epoch offset (`2001-01-01T00:00:00Z` in Unix seconds).
    public static let coreDataEpochOffsetSeconds: Double = 978_307_200.0
    public static let defaultBatchSize: Int = 10_000
    public static let defaultMaxRowsPerSync: Int = 100_000

    public static var defaultSource: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Knowledge/knowledgeC.db")
    }

    /// Non-prompting Full Disk Access probe: verifies whether `knowledgeC.db` can be opened for reading.
    public static func hasFullDiskAccess(source: URL = defaultSource) -> Bool {
        let fd = open(source.path, O_RDONLY)
        if fd >= 0 {
            var header = [UInt8](repeating: 0, count: 16)
            let n = read(fd, &header, header.count)
            close(fd)
            return n >= 0
        }
        let err = errno
        if err == EPERM || err == EACCES {
            return false
        }
        // If knowledgeC.db doesn't exist yet, fall back to checking its parent TCC-protected directory.
        let dir = source.deletingLastPathComponent().path
        if let dp = opendir(dir) {
            closedir(dp)
            return true
        }
        return false
    }

    public static func coreDataSecondsToEpochMS(_ coreDataSeconds: Double) -> Int64 {
        Int64(((coreDataSeconds + coreDataEpochOffsetSeconds) * 1000.0).rounded())
    }

    public static func sync(
        source: URL = defaultSource,
        destination: URL,
        device: DeviceIdentity,
        timeBudget: TimeInterval = 5,
        fullScan: Bool = false,
        batchSize: Int = defaultBatchSize,
        maxRowsPerSync: Int = defaultMaxRowsPerSync
    ) throws -> ScreenTimeImportReport {
        let started = DispatchTime.now().uptimeNanoseconds
        func report(
            _ status: String,
            _ scanned: Int = 0,
            _ changed: Int = 0,
            _ remoteChanged: Int = 0,
            batches: Int = 0,
            hasMore: Bool = false,
            syncPeerCount: Int = 0
        ) -> ScreenTimeImportReport {
            ScreenTimeImportReport(
                status: status,
                scanned: scanned,
                changed: changed,
                remoteChanged: remoteChanged,
                elapsedMS: Int64((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000),
                batches: batches,
                hasMore: hasMore,
                syncPeerCount: syncPeerCount
            )
        }

        // Probe file readability cleanly before opening SQLite so missing FDA never produces noisy errors.
        let probeFD = open(source.path, O_RDONLY)
        if probeFD < 0 {
            let err = errno
            if err == EPERM || err == EACCES {
                return report("full_disk_access_required")
            }
            if err == ENOENT {
                return report("source_missing")
            }
            return report("source_unreadable")
        }
        var probeByte: UInt8 = 0
        let probeRead = read(probeFD, &probeByte, 1)
        let probeErr = errno
        close(probeFD)
        if probeRead < 0 && (probeErr == EPERM || probeErr == EACCES) {
            return report("full_disk_access_required")
        }

        let effectiveBatchSize = max(1, batchSize)
        let effectiveMaxRows = max(effectiveBatchSize, maxRowsPerSync)
        let deadline = Deadline(started: started, seconds: max(0.05, timeBudget))
        let input: Connection
        do {
            input = try Connection(source, readOnly: true, deadline: deadline)
        } catch let err as PermissionDeniedError {
            _ = err
            return report("full_disk_access_required")
        }

        let objectCols: Set<String>
        do {
            objectCols = Set(try input.tableColumns("ZOBJECT"))
        } catch let err as PermissionDeniedError {
            _ = err
            return report("full_disk_access_required")
        }
        guard objectCols.contains("Z_PK"),
              objectCols.contains("ZSTREAMNAME"),
              objectCols.contains("ZVALUESTRING"),
              objectCols.contains("ZSTARTDATE"),
              objectCols.contains("ZENDDATE") else {
            throw StorageError("knowledgeC.db schema is unsupported (missing ZOBJECT app-usage columns)")
        }

        let sourceCols = Set((try? input.tableColumns("ZSOURCE")) ?? [])
        let hasSourceJoin = objectCols.contains("ZSOURCE") && sourceCols.contains("Z_PK")
        let peerCols = Set((try? input.tableColumns("ZSYNCPEER")) ?? [])
        let hasPeerTable = peerCols.contains("ZDEVICEID") && peerCols.contains("ZMODEL")
        let hasPeerLookup = hasSourceJoin && sourceCols.contains("ZDEVICEID") && hasPeerTable

        let syncPeerCount: Int
        if peerCols.contains("ZDEVICEID") {
            syncPeerCount = Int((try? input.integer("SELECT count(DISTINCT ZDEVICEID) FROM ZSYNCPEER WHERE ZDEVICEID IS NOT NULL AND ZDEVICEID <> ''")) ?? 0)
        } else {
            syncPeerCount = 0
        }

        let createdExpr = objectCols.contains("ZCREATIONDATE") ? "o.ZCREATIONDATE" : "NULL"
        let tzExpr = objectCols.contains("ZSECONDSFROMGMT") ? "o.ZSECONDSFROMGMT" : "NULL"
        let deviceIDExpr = (hasSourceJoin && sourceCols.contains("ZDEVICEID")) ? "s.ZDEVICEID" : "NULL"
        let sourceIDExpr = (hasSourceJoin && sourceCols.contains("ZSOURCEID")) ? "s.ZSOURCEID" : "NULL"
        // Correlated scalar lookup avoids row multiplication if ZSYNCPEER has multiple entries per ZDEVICEID.
        let deviceModelExpr = hasPeerLookup
            ? "(SELECT p.ZMODEL FROM ZSYNCPEER p WHERE p.ZDEVICEID = s.ZDEVICEID AND p.ZMODEL IS NOT NULL LIMIT 1)"
            : "NULL"
        let joinClause = hasSourceJoin ? " LEFT JOIN ZSOURCE s ON o.ZSOURCE = s.Z_PK" : ""

        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let output = try Connection(destination, readOnly: false, deadline: deadline)
        chmod(destination.path, 0o600)
        let schema = try output.integer("PRAGMA user_version")
        guard (0...3).contains(schema) else {
            throw StorageError("Unsupported Screen Time archive schema \(schema)")
        }
        if schema == 0, (try? output.integer("PRAGMA page_count")) == 0 {
            try? output.exec("PRAGMA auto_vacuum=INCREMENTAL")
        }

        // Ensure schema and verify device ownership once up front.
        try output.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; BEGIN IMMEDIATE")
        var cursorPK: Int64 = 0
        do {
            try output.exec("""
                CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS app_usage(
                    source_pk INTEGER PRIMARY KEY NOT NULL,
                    bundle_id TEXT NOT NULL,
                    start_ms INTEGER NOT NULL,
                    end_ms INTEGER NOT NULL,
                    duration_s REAL NOT NULL,
                    created_ms INTEGER,
                    tz_offset_s INTEGER,
                    device_id TEXT,
                    device_model TEXT,
                    is_remote INTEGER NOT NULL,
                    source_id TEXT,
                    first_imported_ms INTEGER NOT NULL,
                    updated_ms INTEGER NOT NULL
                );
                CREATE INDEX IF NOT EXISTS app_usage_start ON app_usage(start_ms);
                CREATE INDEX IF NOT EXISTS app_usage_device_start ON app_usage(is_remote, device_id, start_ms);
                CREATE INDEX IF NOT EXISTS app_usage_bundle_start ON app_usage(bundle_id, start_ms);
                """)
            let recordedOwner = try output.strings("SELECT value FROM meta WHERE key='device_uuid'").first
            guard recordedOwner == nil || recordedOwner == device.uuid else {
                throw StorageError("Screen Time archive belongs to another device")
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
                if let rawPK = try output.strings("SELECT value FROM meta WHERE key='last_imported_pk'").first,
                   let parsedPK = Int64(rawPK) {
                    cursorPK = parsedPK
                } else {
                    cursorPK = try output.integer("SELECT COALESCE(MAX(source_pk), 0) FROM app_usage")
                }
            }
            let lockedSchema = try output.integer("PRAGMA user_version")
            guard (0...3).contains(lockedSchema) else {
                throw StorageError("Unsupported Screen Time archive schema \(lockedSchema)")
            }
            if lockedSchema < 1 {
                try output.exec("PRAGMA user_version=1")
            }
            try output.exec("COMMIT")
        } catch {
            sqlite3_progress_handler(output.db, 0, nil, nil)
            try? output.exec("ROLLBACK")
            throw error
        }

        // Small PK lookback on the first batch catches any recently finalized tail row whose ZENDDATE updated in place.
        var queryAfterPK: Int64 = (!fullScan && cursorPK > 0) ? max(0, cursorPK - 32) : 0
        var maxSeenPK: Int64 = cursorPK

        let selectSQL = """
            SELECT o.Z_PK, o.ZVALUESTRING, o.ZSTARTDATE, o.ZENDDATE,
                   \(createdExpr), \(tzExpr), \(deviceIDExpr), \(deviceModelExpr), \(sourceIDExpr)
            FROM ZOBJECT o\(joinClause)
            WHERE o.ZSTREAMNAME = '/app/usage'
              AND o.ZVALUESTRING IS NOT NULL
              AND o.ZSTARTDATE IS NOT NULL
              AND o.ZENDDATE IS NOT NULL
              AND o.Z_PK > ?
            ORDER BY o.Z_PK ASC
            LIMIT ?
            """
        let rowsStmt = try input.prepare(selectSQL)
        defer { sqlite3_finalize(rowsStmt) }

        let upsert = try output.prepare("""
            INSERT INTO app_usage(
                source_pk, bundle_id, start_ms, end_ms, duration_s,
                created_ms, tz_offset_s, device_id, device_model, is_remote,
                source_id, first_imported_ms, updated_ms
            ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(source_pk) DO UPDATE SET
                bundle_id=excluded.bundle_id,
                start_ms=excluded.start_ms,
                end_ms=excluded.end_ms,
                duration_s=excluded.duration_s,
                created_ms=excluded.created_ms,
                tz_offset_s=excluded.tz_offset_s,
                device_id=excluded.device_id,
                device_model=excluded.device_model,
                is_remote=excluded.is_remote,
                source_id=excluded.source_id,
                updated_ms=excluded.updated_ms
            WHERE app_usage.end_ms <> excluded.end_ms
               OR app_usage.start_ms <> excluded.start_ms
               OR app_usage.bundle_id <> excluded.bundle_id
               OR COALESCE(app_usage.device_id, '') <> COALESCE(excluded.device_id, '')
               OR COALESCE(app_usage.device_model, '') <> COALESCE(excluded.device_model, '')
            """)
        defer { sqlite3_finalize(upsert) }

        let metaStmt = try output.prepare(
            "INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value"
        )
        defer { sqlite3_finalize(metaStmt) }
        func setMeta(_ key: String, _ value: String) throws {
            sqlite3_reset(metaStmt); sqlite3_clear_bindings(metaStmt)
            try output.bind(metaStmt, [key, value]); _ = try output.step(metaStmt)
        }

        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
        var totalScanned = 0
        var totalChanged = 0
        var totalRemoteChanged = 0
        var batches = 0
        var hasMore = false

        try input.exec("BEGIN")
        defer { try? input.exec("END") }

        // Multi-batch catch-up loop: commits every 10,000-row batch cleanly within timeBudget & maxRowsPerSync.
        while totalScanned < effectiveMaxRows {
            if batches > 0 && deadline.remainingSeconds < 0.25 {
                hasMore = true
                break
            }
            let batchLimit = min(effectiveBatchSize, effectiveMaxRows - totalScanned)
            sqlite3_reset(rowsStmt); sqlite3_clear_bindings(rowsStmt)
            try input.bind(rowsStmt, [queryAfterPK, batchLimit])

            try output.exec("BEGIN IMMEDIATE")
            var batchFetched = 0
            var batchLastPK = queryAfterPK
            var hitDeadlineMidBatch = false
            do {
                while try input.step(rowsStmt) {
                    batchFetched += 1
                    let pk = sqlite3_column_int64(rowsStmt, 0)
                    batchLastPK = pk
                    if pk > maxSeenPK { maxSeenPK = pk }

                    guard let bundle = readText(rowsStmt, 1), !bundle.isEmpty else {
                        if deadline.expired { hitDeadlineMidBatch = true; break }
                        continue
                    }
                    let startCore = sqlite3_column_double(rowsStmt, 2)
                    let endCore = sqlite3_column_double(rowsStmt, 3)
                    guard startCore.isFinite, endCore.isFinite else { continue }

                    let startMS = coreDataSecondsToEpochMS(startCore)
                    let endMS = coreDataSecondsToEpochMS(endCore)
                    let durationS = max(0.0, endCore - startCore)
                    let createdMS: Int64? = sqlite3_column_type(rowsStmt, 4) == SQLITE_NULL
                        ? nil
                        : coreDataSecondsToEpochMS(sqlite3_column_double(rowsStmt, 4))
                    let tzOffsetS: Int64? = sqlite3_column_type(rowsStmt, 5) == SQLITE_NULL
                        ? nil
                        : sqlite3_column_int64(rowsStmt, 5)
                    let rawDeviceID = readText(rowsStmt, 6)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let deviceID = (rawDeviceID?.isEmpty == false) ? rawDeviceID : nil
                    let rawModel = readText(rowsStmt, 7)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let deviceModel = (rawModel?.isEmpty == false) ? rawModel : nil
                    let sourceID = readText(rowsStmt, 8)
                    let isRemote: Int64 = deviceID != nil ? 1 : 0

                    totalScanned += 1

                    sqlite3_reset(upsert); sqlite3_clear_bindings(upsert)
                    try output.bind(upsert, [
                        pk, bundle, startMS, endMS, durationS,
                        createdMS, tzOffsetS, deviceID, deviceModel, isRemote,
                        sourceID, nowMS, nowMS
                    ])
                    _ = try output.step(upsert)
                    let rowChanges = Int(sqlite3_changes(output.db))
                    if rowChanges > 0 {
                        totalChanged += rowChanges
                        if isRemote == 1 { totalRemoteChanged += rowChanges }
                    }

                    if deadline.expired {
                        hitDeadlineMidBatch = true
                        break
                    }
                }

                batches += 1
                try setMeta("last_imported_pk", String(maxSeenPK))
                try setMeta("last_success_ms", String(nowMS))
                try setMeta("last_scanned_rows", String(totalScanned))
                try setMeta("last_changed_rows", String(totalChanged))
                try setMeta("last_remote_changed_rows", String(totalRemoteChanged))
                try setMeta("last_batches", String(batches))
                try setMeta("sync_peer_count", String(syncPeerCount))
                try setMeta("last_elapsed_ms", String(report("imported").elapsedMS))
                try output.exec("COMMIT")
            } catch {
                sqlite3_progress_handler(output.db, 0, nil, nil)
                try? output.exec("ROLLBACK")
                throw error
            }

            queryAfterPK = batchLastPK

            if hitDeadlineMidBatch {
                hasMore = true
                break
            }
            if batchFetched < batchLimit {
                hasMore = false
                break
            }
            // Filled the batch completely; if we hit maxRowsPerSync cap, check if another row exists.
            if totalScanned >= effectiveMaxRows {
                sqlite3_reset(rowsStmt); sqlite3_clear_bindings(rowsStmt)
                try input.bind(rowsStmt, [queryAfterPK, 1])
                hasMore = (try? input.step(rowsStmt)) == true
                break
            }
        }

        // Persist final distinct remote device count & latest start_ms metadata quickly.
        let remoteDevices = (try? output.integer("SELECT count(DISTINCT device_id) FROM app_usage WHERE is_remote=1 AND device_id IS NOT NULL")) ?? 0
        let latestStartMS = (try? output.integer("SELECT COALESCE(MAX(start_ms), 0) FROM app_usage")) ?? 0
        try? output.exec("BEGIN IMMEDIATE")
        try? setMeta("distinct_remote_devices", String(remoteDevices))
        try? setMeta("latest_start_ms", String(latestStartMS))
        try? output.exec("COMMIT")

        return report(
            "imported",
            totalScanned,
            totalChanged,
            totalRemoteChanged,
            batches: batches,
            hasMore: hasMore,
            syncPeerCount: syncPeerCount
        )
    }

    private static func readText(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(statement, index) else { return nil }
        let bytes = sqlite3_column_bytes(statement, index)
        return String(decoding: UnsafeBufferPointer(start: ptr, count: Int(bytes)), as: UTF8.self)
    }

    private struct PermissionDeniedError: Error {}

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
                if readOnly && (result == SQLITE_PERM || result == SQLITE_AUTH || result == SQLITE_CANTOPEN) {
                    throw PermissionDeniedError()
                }
                throw StorageError("knowledgeC database: \(message) (\(result))")
            }
            sqlite3_busy_timeout(db, 200)
            sqlite3_progress_handler(db, 1000, { pointer in
                guard let pointer else { return 1 }
                return Unmanaged<Deadline>.fromOpaque(pointer).takeUnretainedValue().expired ? 1 : 0
            }, Unmanaged.passUnretained(deadline).toOpaque())
        }
        deinit { sqlite3_close_v2(db) }

        func check(_ code: Int32) throws {
            guard code == SQLITE_OK else {
                if code == SQLITE_PERM || code == SQLITE_AUTH {
                    throw PermissionDeniedError()
                }
                throw StorageError("knowledgeC database: \(String(cString: sqlite3_errmsg(db))) (\(code))")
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
