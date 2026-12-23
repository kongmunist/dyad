import CSQLite
import Darwin
import Foundation

/// Strictly read-only incremental importer for Apple Calendar's local database
/// (`~/Library/Group Containers/group.com.apple.calendar/Calendar.sqlitedb`).
///
/// Scopes strictly to allowlisted calendars (ignoring legacy/school/holiday calendars) and parses:
/// 1. Structured medication doses (`is_dose = 1` + child rows in `calendar_doses`)
/// 2. 5:00 AM local completed to-dos (`is_completed_todo = 1`)
/// 3. Luma events (both in a `Luma` calendar and via `lu.ma` links inside primary calendars)
///
/// Writes into `<device>/calendar/calendar.sqlite` (`PRAGMA user_version = 1`).
public enum CalendarArchive {
    /// Seconds between Unix epoch (1970-01-01) and Apple CoreData reference date (2001-01-01).
    public static let coreDataEpochOffset: Double = 978_307_200.0

    public static let defaultSource: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Group Containers/group.com.apple.calendar/Calendar.sqlitedb")

    /// Verified medication dose abbreviations (lowercase code -> canonical substance label).
    public static let doseSubstances: [String: String] = [
        "m": "Modafinil/Armodafinil",
        "add": "Adderall",
        "np": "Nicotine Patch",
        "nicpatch": "Nicotine Patch",
        "caf": "Caffeine",
        "ryb": "Rybelsus",
        "tirz": "Tirzepatide",
        "oz": "Ozempic",
        "zyn": "Zyn",
        "nic": "Nicotine",
        "reta": "Retatrutide",
        "rit": "Ritalin",
        "bro": "Bromantane",
        "vyv": "Vyvanse",
    ]

    public struct ParsedDose: Codable, Equatable {
        public let code: String
        public let substance: String
        public let amount: Double
        public let rawToken: String

        public init(code: String, substance: String, amount: Double, rawToken: String) {
            self.code = code
            self.substance = substance
            self.amount = amount
            self.rawToken = rawToken
        }
    }

    public struct Report: Codable, Equatable {
        public let status: String
        public let matchedCalendars: Int
        public let scanned: Int
        public let changed: Int
        public let dosesParsed: Int
        public let completedTodos: Int
        public let lumaEvents: Int
        public let hasMore: Bool
        public let elapsedMS: Int64

        public init(
            status: String,
            matchedCalendars: Int = 0,
            scanned: Int = 0,
            changed: Int = 0,
            dosesParsed: Int = 0,
            completedTodos: Int = 0,
            lumaEvents: Int = 0,
            hasMore: Bool = false,
            elapsedMS: Int64 = 0
        ) {
            self.status = status
            self.matchedCalendars = matchedCalendars
            self.scanned = scanned
            self.changed = changed
            self.dosesParsed = dosesParsed
            self.completedTodos = completedTodos
            self.lumaEvents = lumaEvents
            self.hasMore = hasMore
            self.elapsedMS = elapsedMS
        }
    }

    // MARK: - Timestamp Conversion

    public static func coreDataSecondsToEpochMS(_ coreDataSeconds: Double) -> Int64 {
        Int64(((coreDataSeconds + coreDataEpochOffset) * 1000.0).rounded())
    }

    // MARK: - Allowlist Scoping

    private static let genericCalendarNames: Set<String> = [
        "", "calendar", "primary", "default", "home", "events", "main",
    ]

    /// True if a calendar matches the active allowlist (case-insensitive trimmed substring match).
    /// Protects against email account stores (e.g., `Store.name = "user@example.com"`) pulling in
    /// unrelated sibling calendars (e.g., `"ETHZ"`, `"Steinmetz"`, `"Holidays in United States"`).
    public static func matchesAllowlist(
        calendarTitle: String?,
        storeTitle: String?,
        allowlist: [String] = CalendarAllowlistSetting.defaultCalendars
    ) -> Bool {
        let needles = allowlist
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !needles.isEmpty else { return false }

        let calLower = (calendarTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !calLower.isEmpty && needles.contains(where: { calLower.contains($0) }) {
            return true
        }

        let storeLower = (storeTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !storeLower.isEmpty && needles.contains(where: { storeLower.contains($0) }) else {
            return false
        }

        // If the Store is an email account (contains "@"), only match through Store.title when
        // the Calendar itself has a generic/empty title, so named sub-calendars like "Holidays" or
        // "ETHZ" in the same Google account are NOT inadvertently included.
        if storeLower.contains("@") {
            return genericCalendarNames.contains(calLower)
        }
        return true
    }

    // MARK: - Luma Event Detection

    public static func isLumaEvent(
        calendarTitle: String?,
        location: String?,
        url: String?,
        description: String?
    ) -> Bool {
        if let cal = calendarTitle?.lowercased(), cal.contains("luma") {
            return true
        }
        for field in [url, location, description] {
            guard let text = field?.lowercased(), !text.isEmpty else { continue }
            if text.contains("lu.ma") || text.contains("luma.com") {
                return true
            }
        }
        return false
    }

    // MARK: - Medication Dose Parser

    // Codes sorted longest-first so `nicpatch` matches before `nic` / `np`.
    private static let doseCodePattern = "nicpatch|tirz|reta|add|caf|ryb|zyn|nic|rit|bro|vyv|np|oz|m"
    private static let doseNumberPattern = "(?:[0-9]+\\.[0-9]+|\\.[0-9]+|[0-9]+)"

    private static let fullDoseRegex: NSRegularExpression = {
        let token = "\(doseNumberPattern)\\s*(?:\(doseCodePattern))"
        let pattern = "^\(token)(?:(?:\\s*[,+&]\\s*|\\s+)\(token))*$"
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static let singleDoseTokenRegex: NSRegularExpression = {
        let pattern = "(\(doseNumberPattern))\\s*(\(doseCodePattern))"
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    /// Parse structured medication dose titles such as `"37.5 M"`, `".25 oz"`, `"112.5 m"`,
    /// or multi-dose entries like `"1 nic 1 caf"`.
    ///
    /// Requires the ENTIRE trimmed title to consist purely of one or more `<number> <code>`
    /// tokens so meeting titles like `"2 m standup"` or `"Meet with M"` return `[]`.
    public static func parseMedicationDoses(_ title: String) -> [ParsedDose] {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 160 else { return [] }
        let fullRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard fullDoseRegex.firstMatch(in: trimmed, options: [], range: fullRange) != nil else {
            return []
        }

        let matches = singleDoseTokenRegex.matches(in: trimmed, options: [], range: fullRange)
        guard !matches.isEmpty else { return [] }

        var doses: [ParsedDose] = []
        doses.reserveCapacity(matches.count)
        for match in matches {
            guard let wholeRange = Range(match.range(at: 0), in: trimmed),
                  let numRange = Range(match.range(at: 1), in: trimmed),
                  let codeRange = Range(match.range(at: 2), in: trimmed),
                  let amount = Double(trimmed[numRange]),
                  amount.isFinite, amount > 0 else {
                return []
            }
            let code = trimmed[codeRange].lowercased()
            guard let substance = doseSubstances[code] else { return [] }
            doses.append(ParsedDose(
                code: code,
                substance: substance,
                amount: amount,
                rawToken: String(trimmed[wholeRange])
            ))
        }
        return doses
    }

    // MARK: - Completed To-Do Detection (5:00 AM Local Time)

    /// Flag non-all-day, non-dose events whose local start time is exactly 05:00 (`hour == 5 && minute == 0`).
    public static func isCompletedTodo(
        startEpochMS: Int64,
        allDay: Bool,
        isDose: Bool,
        startTimeZoneIdentifier: String? = nil,
        defaultTimeZone: TimeZone = .current
    ) -> Bool {
        guard !allDay, !isDose else { return false }
        let tz: TimeZone
        if let rawTZ = startTimeZoneIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTZ.isEmpty, rawTZ != "_float",
           let parsed = TimeZone(identifier: rawTZ) {
            tz = parsed
        } else {
            tz = defaultTimeZone
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let date = Date(timeIntervalSince1970: Double(startEpochMS) / 1000.0)
        let comps = cal.dateComponents([.hour, .minute], from: date)
        return comps.hour == 5 && comps.minute == 0
    }

    // MARK: - Incremental Read-Only Sync

    public static func sync(
        source: URL = defaultSource,
        destination: URL,
        device: DeviceIdentity,
        allowlist: [String] = CalendarAllowlistSetting.defaultCalendars,
        defaultTimeZone: TimeZone = .current,
        timeBudget: TimeInterval = 5.0,
        batchSize: Int = 2_000,
        maxRowsPerSync: Int = 20_000,
        fullScan: Bool = false
    ) throws -> Report {
        let started = DispatchTime.now().uptimeNanoseconds
        let deadline = Deadline(started: started, seconds: max(0.5, timeBudget))
        let effectiveBatchSize = max(1, min(batchSize, 10_000))
        let effectiveMaxRows = max(effectiveBatchSize, maxRowsPerSync)
        func report(
            _ status: String,
            matchedCalendars: Int = 0,
            scanned: Int = 0,
            changed: Int = 0,
            dosesParsed: Int = 0,
            completedTodos: Int = 0,
            lumaEvents: Int = 0,
            hasMore: Bool = false
        ) -> Report {
            Report(
                status: status,
                matchedCalendars: matchedCalendars,
                scanned: scanned,
                changed: changed,
                dosesParsed: dosesParsed,
                completedTodos: completedTodos,
                lumaEvents: lumaEvents,
                hasMore: hasMore,
                elapsedMS: Int64((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
            )
        }

        if access(source.path, R_OK) != 0 {
            let err = errno
            if err == EPERM || err == EACCES {
                return report("full_disk_access_required")
            }
            if err == ENOENT || err == ENOTDIR {
                return report("source_missing")
            }
        }
        guard FileManager.default.fileExists(atPath: source.path) else {
            return report("source_missing")
        }

        let input: Connection
        do {
            input = try Connection(source, readOnly: true, deadline: deadline)
        } catch is PermissionDeniedError {
            return report("full_disk_access_required")
        }
        try? input.exec("PRAGMA query_only=ON")

        let itemCols: Set<String>
        let calCols: Set<String>
        do {
            itemCols = Set(try input.tableColumns("CalendarItem"))
            calCols = Set(try input.tableColumns("Calendar"))
        } catch is PermissionDeniedError {
            return report("full_disk_access_required")
        }

        guard itemCols.contains("calendar_id"),
              itemCols.contains("summary"),
              itemCols.contains("start_date"),
              calCols.contains("title") else {
            throw StorageError("Calendar.sqlitedb schema is unsupported (missing CalendarItem/Calendar columns)")
        }

        let storeCols = Set((try? input.tableColumns("Store")) ?? [])
        let hasStoreJoin = calCols.contains("store_id") && (!storeCols.isEmpty)
        let storeTitleExpr: String
        if hasStoreJoin && storeCols.contains("name") {
            storeTitleExpr = "s.name"
        } else if hasStoreJoin && storeCols.contains("title") {
            storeTitleExpr = "s.title"
        } else {
            storeTitleExpr = "NULL"
        }
        let storeJoin = (storeTitleExpr != "NULL") ? " LEFT JOIN Store s ON c.store_id = s.ROWID" : ""

        // Step 1: Resolve allowlisted Calendar ROWIDs strictly in memory.
        struct CalendarMeta {
            let rowID: Int64
            let title: String
            let storeTitle: String?
        }
        var allowedCalendars: [Int64: CalendarMeta] = [:]
        do {
            let calStmt = try input.prepare("SELECT c.ROWID, c.title, \(storeTitleExpr) FROM Calendar c\(storeJoin)")
            defer { sqlite3_finalize(calStmt) }
            while try input.step(calStmt) {
                let calID = sqlite3_column_int64(calStmt, 0)
                let title = readText(calStmt, 1) ?? ""
                let store = readText(calStmt, 2)
                if matchesAllowlist(calendarTitle: title, storeTitle: store, allowlist: allowlist) {
                    allowedCalendars[calID] = CalendarMeta(rowID: calID, title: title, storeTitle: store)
                }
            }
        } catch is PermissionDeniedError {
            return report("full_disk_access_required")
        }

        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let output = try Connection(destination, readOnly: false, deadline: deadline)
        chmod(destination.path, 0o600)
        let schema = try output.integer("PRAGMA user_version")
        guard (0...1).contains(schema) else {
            throw StorageError("Unsupported Calendar archive schema \(schema)")
        }

        let allowlistSignature = allowlist
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
            .sorted()
            .joined(separator: "\n")

        try output.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; BEGIN IMMEDIATE")
        var cursorRowID: Int64 = 0
        var cursorModified: Double = -Double.greatestFiniteMagnitude
        var effectiveFullScan = fullScan
        do {
            try output.exec("""
                CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS calendar_events(
                    source_rowid INTEGER PRIMARY KEY NOT NULL,
                    event_uuid TEXT,
                    calendar_id INTEGER NOT NULL,
                    calendar_title TEXT NOT NULL,
                    store_title TEXT,
                    summary TEXT NOT NULL,
                    start_ms INTEGER NOT NULL,
                    end_ms INTEGER,
                    all_day INTEGER NOT NULL,
                    start_tz TEXT,
                    location TEXT,
                    url TEXT,
                    description TEXT,
                    status INTEGER,
                    is_luma INTEGER NOT NULL,
                    is_dose INTEGER NOT NULL,
                    is_completed_todo INTEGER NOT NULL,
                    last_modified_ms INTEGER,
                    first_imported_ms INTEGER NOT NULL,
                    updated_ms INTEGER NOT NULL
                );
                CREATE INDEX IF NOT EXISTS calendar_events_start ON calendar_events(start_ms);
                CREATE INDEX IF NOT EXISTS calendar_events_cal_start ON calendar_events(calendar_title, start_ms);
                CREATE INDEX IF NOT EXISTS calendar_events_dose_start ON calendar_events(is_dose, start_ms);
                CREATE INDEX IF NOT EXISTS calendar_events_todo_start ON calendar_events(is_completed_todo, start_ms);

                CREATE TABLE IF NOT EXISTS calendar_doses(
                    event_rowid INTEGER NOT NULL,
                    dose_index INTEGER NOT NULL,
                    start_ms INTEGER NOT NULL,
                    code TEXT NOT NULL,
                    substance TEXT NOT NULL,
                    amount REAL NOT NULL,
                    raw_token TEXT NOT NULL,
                    PRIMARY KEY (event_rowid, dose_index)
                );
                CREATE INDEX IF NOT EXISTS calendar_doses_start ON calendar_doses(start_ms);
                CREATE INDEX IF NOT EXISTS calendar_doses_code_start ON calendar_doses(code, start_ms);
                """)

            let recordedOwner = try output.strings("SELECT value FROM meta WHERE key='device_uuid'").first
            guard recordedOwner == nil || recordedOwner == device.uuid else {
                throw StorageError("Calendar archive belongs to another device")
            }

            let priorAllowlist = try output.strings("SELECT value FROM meta WHERE key='allowlist_signature'").first
            if priorAllowlist != nil && priorAllowlist != allowlistSignature {
                effectiveFullScan = true
            }

            let initMeta = try output.prepare(
                "INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value"
            )
            defer { sqlite3_finalize(initMeta) }
            for (k, v) in [
                ("device_uuid", device.uuid),
                ("device_name", device.name),
                ("source_path", source.path),
                ("allowlist_signature", allowlistSignature),
            ] {
                sqlite3_reset(initMeta); sqlite3_clear_bindings(initMeta)
                try output.bind(initMeta, [k, v]); _ = try output.step(initMeta)
            }

            if !effectiveFullScan {
                if let rawID = try output.strings("SELECT value FROM meta WHERE key='last_imported_rowid'").first,
                   let parsedID = Int64(rawID) {
                    cursorRowID = parsedID
                } else {
                    cursorRowID = try output.integer("SELECT COALESCE(MAX(source_rowid), 0) FROM calendar_events")
                }
                if let rawMod = try output.strings("SELECT value FROM meta WHERE key='last_imported_modified'").first,
                   let parsedMod = Double(rawMod), parsedMod.isFinite {
                    cursorModified = parsedMod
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

        guard !allowedCalendars.isEmpty else {
            return report("imported", matchedCalendars: 0)
        }

        let locationCols = Set((try? input.tableColumns("Location")) ?? [])
        let hasLocationJoin = itemCols.contains("location_id") && locationCols.contains("title")
        let locationExpr: String
        let locationJoin: String
        if hasLocationJoin {
            if locationCols.contains("address") {
                locationExpr = "CASE WHEN l.title IS NOT NULL AND l.address IS NOT NULL AND l.address <> '' AND l.title <> l.address THEN l.title || ' ' || l.address ELSE COALESCE(l.title, l.address) END"
            } else {
                locationExpr = "l.title"
            }
            locationJoin = " LEFT JOIN Location l ON ci.location_id = l.ROWID"
        } else if itemCols.contains("location") {
            locationExpr = "ci.location"
            locationJoin = ""
        } else {
            locationExpr = "NULL"
            locationJoin = ""
        }

        let uuidExpr: String = itemCols.contains("UUID") ? "ci.UUID"
            : (itemCols.contains("unique_identifier") ? "ci.unique_identifier" : "NULL")
        let endExpr = itemCols.contains("end_date") ? "ci.end_date" : "NULL"
        let allDayExpr = itemCols.contains("all_day") ? "COALESCE(ci.all_day, 0)" : "0"
        let tzExpr = itemCols.contains("start_tz") ? "ci.start_tz" : "NULL"
        let urlExpr = itemCols.contains("url") ? "ci.url" : "NULL"
        let descExpr = itemCols.contains("description") ? "ci.description" : "NULL"
        let statusExpr = itemCols.contains("status") ? "ci.status" : "NULL"
        let hasLastModified = itemCols.contains("last_modified")
        let lastModExpr = hasLastModified ? "ci.last_modified" : "NULL"
        let entityFilter = itemCols.contains("entity_type")
            ? " AND (ci.entity_type IS NULL OR ci.entity_type = 2)"
            : ""

        let calendarIDList = allowedCalendars.keys.sorted().map(String.init).joined(separator: ",")
        let incrementalWhere: String
        let useModifiedCursor = !effectiveFullScan && cursorRowID > 0 && hasLastModified && cursorModified > -Double.greatestFiniteMagnitude
        if useModifiedCursor {
            incrementalWhere = "AND ci.ROWID > ? AND (ci.ROWID > ? OR (ci.last_modified IS NOT NULL AND ci.last_modified > ?))"
        } else {
            incrementalWhere = "AND ci.ROWID > ?"
        }

        let selectSQL = """
            SELECT ci.ROWID, \(uuidExpr), ci.calendar_id, ci.summary, ci.start_date, \(endExpr),
                   \(allDayExpr), \(tzExpr), \(locationExpr), \(urlExpr), \(descExpr), \(statusExpr), \(lastModExpr)
            FROM CalendarItem ci\(locationJoin)
            WHERE ci.calendar_id IN (\(calendarIDList))
              AND ci.start_date IS NOT NULL
              \(entityFilter)
              \(incrementalWhere)
            ORDER BY ci.ROWID ASC
            LIMIT ?
            """
        let rowsStmt = try input.prepare(selectSQL)
        defer { sqlite3_finalize(rowsStmt) }

        let upsertEvent = try output.prepare("""
            INSERT INTO calendar_events(
                source_rowid, event_uuid, calendar_id, calendar_title, store_title,
                summary, start_ms, end_ms, all_day, start_tz, location, url, description,
                status, is_luma, is_dose, is_completed_todo, last_modified_ms,
                first_imported_ms, updated_ms
            ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(source_rowid) DO UPDATE SET
                event_uuid=excluded.event_uuid,
                calendar_id=excluded.calendar_id,
                calendar_title=excluded.calendar_title,
                store_title=excluded.store_title,
                summary=excluded.summary,
                start_ms=excluded.start_ms,
                end_ms=excluded.end_ms,
                all_day=excluded.all_day,
                start_tz=excluded.start_tz,
                location=excluded.location,
                url=excluded.url,
                description=excluded.description,
                status=excluded.status,
                is_luma=excluded.is_luma,
                is_dose=excluded.is_dose,
                is_completed_todo=excluded.is_completed_todo,
                last_modified_ms=excluded.last_modified_ms,
                updated_ms=excluded.updated_ms
            WHERE calendar_events.summary <> excluded.summary
               OR calendar_events.start_ms <> excluded.start_ms
               OR COALESCE(calendar_events.end_ms, -1) <> COALESCE(excluded.end_ms, -1)
               OR calendar_events.all_day <> excluded.all_day
               OR COALESCE(calendar_events.location, '') <> COALESCE(excluded.location, '')
               OR COALESCE(calendar_events.url, '') <> COALESCE(excluded.url, '')
               OR COALESCE(calendar_events.description, '') <> COALESCE(excluded.description, '')
               OR calendar_events.is_luma <> excluded.is_luma
               OR calendar_events.is_dose <> excluded.is_dose
               OR calendar_events.is_completed_todo <> excluded.is_completed_todo
               OR COALESCE(calendar_events.last_modified_ms, -1) <> COALESCE(excluded.last_modified_ms, -1)
            """)
        defer { sqlite3_finalize(upsertEvent) }

        let deleteDoses = try output.prepare("DELETE FROM calendar_doses WHERE event_rowid = ?")
        defer { sqlite3_finalize(deleteDoses) }

        let insertDose = try output.prepare("""
            INSERT INTO calendar_doses(
                event_rowid, dose_index, start_ms, code, substance, amount, raw_token
            ) VALUES(?,?,?,?,?,?,?)
            """)
        defer { sqlite3_finalize(insertDose) }

        let metaStmt = try output.prepare(
            "INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value"
        )
        defer { sqlite3_finalize(metaStmt) }
        func setMeta(_ key: String, _ value: String) throws {
            sqlite3_reset(metaStmt); sqlite3_clear_bindings(metaStmt)
            try output.bind(metaStmt, [key, value]); _ = try output.step(metaStmt)
        }

        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
        var pageAfterRowID: Int64 = useModifiedCursor ? 0 : (effectiveFullScan ? 0 : cursorRowID)
        var maxSeenRowID: Int64 = cursorRowID
        var maxSeenModified: Double = cursorModified
        var totalScanned = 0
        var totalChanged = 0
        var totalDosesParsed = 0
        var totalCompletedTodos = 0
        var totalLumaEvents = 0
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
            if useModifiedCursor {
                try input.bind(rowsStmt, [pageAfterRowID, cursorRowID, cursorModified, batchLimit])
            } else {
                try input.bind(rowsStmt, [pageAfterRowID, batchLimit])
            }

            try output.exec("BEGIN IMMEDIATE")
            var batchFetched = 0
            var batchLastRowID = pageAfterRowID
            var hitDeadlineMidBatch = false
            do {
                while true {
                    if batchFetched > 0 && deadline.remainingSeconds < 0.2 {
                        hitDeadlineMidBatch = true
                        break
                    }
                    let hasRow: Bool
                    do {
                        hasRow = try input.step(rowsStmt)
                    } catch is DeadlineInterruptedError {
                        hitDeadlineMidBatch = true
                        break
                    }
                    guard hasRow else { break }
                    batchFetched += 1
                    let rowID = sqlite3_column_int64(rowsStmt, 0)
                    batchLastRowID = rowID
                    if rowID > maxSeenRowID { maxSeenRowID = rowID }

                    let eventUUID = readText(rowsStmt, 1)
                    let calID = sqlite3_column_int64(rowsStmt, 2)
                    guard let calMeta = allowedCalendars[calID] else { continue }
                    let summary = (readText(rowsStmt, 3) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let startCore = sqlite3_column_double(rowsStmt, 4)
                    guard startCore.isFinite else { continue }
                    let startMS = coreDataSecondsToEpochMS(startCore)

                    let endMS: Int64?
                    if sqlite3_column_type(rowsStmt, 5) == SQLITE_NULL {
                        endMS = nil
                    } else {
                        let endCore = sqlite3_column_double(rowsStmt, 5)
                        endMS = endCore.isFinite ? coreDataSecondsToEpochMS(endCore) : nil
                    }

                    let allDay = sqlite3_column_int64(rowsStmt, 6) != 0
                    let startTZ = readText(rowsStmt, 7)
                    let location = readText(rowsStmt, 8)
                    let url = readText(rowsStmt, 9)
                    let description = readText(rowsStmt, 10)
                    let status: Int64? = sqlite3_column_type(rowsStmt, 11) == SQLITE_NULL
                        ? nil
                        : sqlite3_column_int64(rowsStmt, 11)

                    let lastModCore: Double?
                    let lastModMS: Int64?
                    if sqlite3_column_type(rowsStmt, 12) == SQLITE_NULL {
                        lastModCore = nil
                        lastModMS = nil
                    } else {
                        let lm = sqlite3_column_double(rowsStmt, 12)
                        if lm.isFinite {
                            lastModCore = lm
                            lastModMS = coreDataSecondsToEpochMS(lm)
                            if lm > maxSeenModified { maxSeenModified = lm }
                        } else {
                            lastModCore = nil
                            lastModMS = nil
                        }
                    }
                    _ = lastModCore

                    let doses = parseMedicationDoses(summary)
                    let isDose = !doses.isEmpty
                    let isTodo = isCompletedTodo(
                        startEpochMS: startMS,
                        allDay: allDay,
                        isDose: isDose,
                        startTimeZoneIdentifier: startTZ,
                        defaultTimeZone: defaultTimeZone
                    )
                    let isLuma = isLumaEvent(
                        calendarTitle: calMeta.title,
                        location: location,
                        url: url,
                        description: description
                    )

                    totalScanned += 1

                    sqlite3_reset(upsertEvent); sqlite3_clear_bindings(upsertEvent)
                    try output.bind(upsertEvent, [
                        rowID,
                        eventUUID,
                        calID,
                        calMeta.title,
                        calMeta.storeTitle,
                        summary,
                        startMS,
                        endMS,
                        allDay ? Int64(1) : Int64(0),
                        startTZ,
                        location,
                        url,
                        description,
                        status,
                        isLuma ? Int64(1) : Int64(0),
                        isDose ? Int64(1) : Int64(0),
                        isTodo ? Int64(1) : Int64(0),
                        lastModMS,
                        nowMS,
                        nowMS,
                    ])
                    _ = try output.step(upsertEvent)
                    let rowChanges = Int(sqlite3_changes(output.db))
                    if rowChanges > 0 {
                        totalChanged += rowChanges
                        if isTodo { totalCompletedTodos += 1 }
                        if isLuma { totalLumaEvents += 1 }

                        // Keep child calendar_doses strictly synchronized with calendar_events.
                        sqlite3_reset(deleteDoses); sqlite3_clear_bindings(deleteDoses)
                        try output.bind(deleteDoses, [rowID])
                        _ = try output.step(deleteDoses)

                        for (idx, dose) in doses.enumerated() {
                            sqlite3_reset(insertDose); sqlite3_clear_bindings(insertDose)
                            try output.bind(insertDose, [
                                rowID,
                                Int64(idx),
                                startMS,
                                dose.code,
                                dose.substance,
                                dose.amount,
                                dose.rawToken,
                            ])
                            _ = try output.step(insertDose)
                            totalDosesParsed += 1
                        }
                    }

                    if deadline.expired {
                        hitDeadlineMidBatch = true
                        break
                    }
                }

                // Clear output progress handler right before committing so a finished batch
                // is never interrupted and rolled back mid-COMMIT.
                sqlite3_progress_handler(output.db, 0, nil, nil)
                batches += 1
                try setMeta("last_imported_rowid", String(maxSeenRowID))
                try setMeta("last_success_ms", String(nowMS))
                try setMeta("matched_calendars", String(allowedCalendars.count))
                try setMeta("last_scanned_rows", String(totalScanned))
                try setMeta("last_changed_rows", String(totalChanged))
                try output.exec("COMMIT")
            } catch is DeadlineInterruptedError {
                sqlite3_progress_handler(output.db, 0, nil, nil)
                batches += 1
                try setMeta("last_imported_rowid", String(maxSeenRowID))
                try setMeta("last_success_ms", String(nowMS))
                try setMeta("matched_calendars", String(allowedCalendars.count))
                try setMeta("last_scanned_rows", String(totalScanned))
                try setMeta("last_changed_rows", String(totalChanged))
                try output.exec("COMMIT")
                hitDeadlineMidBatch = true
            } catch {
                sqlite3_progress_handler(output.db, 0, nil, nil)
                try? output.exec("ROLLBACK")
                throw error
            }

            pageAfterRowID = batchLastRowID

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
                if useModifiedCursor {
                    try input.bind(rowsStmt, [pageAfterRowID, cursorRowID, cursorModified, 1])
                } else {
                    try input.bind(rowsStmt, [pageAfterRowID, 1])
                }
                hasMore = (try? input.step(rowsStmt)) == true
                break
            }
        }

        // Only advance last_imported_modified once the full pass finishes without truncation.
        if !hasMore && maxSeenModified > -Double.greatestFiniteMagnitude {
            try? output.exec("BEGIN IMMEDIATE")
            try? setMeta("last_imported_modified", String(maxSeenModified))
            try? output.exec("COMMIT")
        }

        return report(
            "imported",
            matchedCalendars: allowedCalendars.count,
            scanned: totalScanned,
            changed: totalChanged,
            dosesParsed: totalDosesParsed,
            completedTodos: totalCompletedTodos,
            lumaEvents: totalLumaEvents,
            hasMore: hasMore
        )
    }

    // MARK: - Local SQLite Helpers

    private static func readText(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(statement, index) else { return nil }
        let bytes = sqlite3_column_bytes(statement, index)
        return String(decoding: UnsafeBufferPointer(start: ptr, count: Int(bytes)), as: UTF8.self)
    }

    private struct PermissionDeniedError: Error {}
    private struct DeadlineInterruptedError: Error {}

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
                throw StorageError("Calendar database: \(message) (\(result))")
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
                if code == SQLITE_INTERRUPT {
                    throw DeadlineInterruptedError()
                }
                throw StorageError("Calendar database: \(String(cString: sqlite3_errmsg(db))) (\(code))")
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
