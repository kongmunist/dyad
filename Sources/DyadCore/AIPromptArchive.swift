import CryptoKit
import CSQLite
import Darwin
import Foundation

/// Strictly read-only incremental archive of user AI prompts across local coding/assistant tools:
/// - **Captain** (`~/Library/Application Support/Captain/captain.db`, `messages WHERE role='user'`)
/// - **Claude Code** (`~/.claude/history.jsonl`)
/// - **Codex** (`~/.codex/history.jsonl`)
/// - **Antigravity** (`~/.gemini/antigravity-cli/history.jsonl`)
///
/// Stores unified, deduplicated prompts with precomputed length/word/line counts and origin/human
/// classification in `<device>/prompts/prompts.sqlite` (`PRAGMA user_version = 1`) for fast
/// prompt-length, vocabulary, and longitudinal usage analysis.
///
/// Missing sources are skipped silently so users who only run a subset of tools get clean syncs.
public enum AIPromptArchive {
    public struct Sources: Equatable {
        public var captainDB: URL?
        public var claudeHistory: URL?
        public var codexHistory: URL?
        public var antigravityHistory: URL?

        public init(
            captainDB: URL? = AIPromptArchive.defaultCaptainDB,
            claudeHistory: URL? = AIPromptArchive.defaultClaudeHistory,
            codexHistory: URL? = AIPromptArchive.defaultCodexHistory,
            antigravityHistory: URL? = AIPromptArchive.defaultAntigravityHistory
        ) {
            self.captainDB = captainDB
            self.claudeHistory = claudeHistory
            self.codexHistory = codexHistory
            self.antigravityHistory = antigravityHistory
        }
    }

    public static var defaultCaptainDB: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Captain/captain.db")
    }
    public static var defaultClaudeHistory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/history.jsonl")
    }
    public static var defaultCodexHistory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/history.jsonl")
    }
    public static var defaultAntigravityHistory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/history.jsonl")
    }

    public struct SourceStats: Codable, Equatable {
        public var status: String
        public var scanned: Int
        public var inserted: Int
        public var hasMore: Bool

        public init(status: String, scanned: Int = 0, inserted: Int = 0, hasMore: Bool = false) {
            self.status = status
            self.scanned = scanned
            self.inserted = inserted
            self.hasMore = hasMore
        }
    }

    public struct Report: Codable, Equatable {
        public let status: String
        public let scanned: Int
        public let inserted: Int
        public let totalArchived: Int
        public let hasMore: Bool
        public let bySource: [String: SourceStats]
        public let elapsedMS: Int64

        public init(
            status: String,
            scanned: Int = 0,
            inserted: Int = 0,
            totalArchived: Int = 0,
            hasMore: Bool = false,
            bySource: [String: SourceStats] = [:],
            elapsedMS: Int64 = 0
        ) {
            self.status = status
            self.scanned = scanned
            self.inserted = inserted
            self.totalArchived = totalArchived
            self.hasMore = hasMore
            self.bySource = bySource
            self.elapsedMS = elapsedMS
        }
    }

    public struct PromptMetrics: Equatable {
        public let charCount: Int
        public let wordCount: Int
        public let lineCount: Int
        public let isSlashCommand: Bool
    }

    // MARK: - Pure Helpers

    public static func computeMetrics(_ text: String) -> PromptMetrics {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let charCount = trimmed.count
        let wordCount = trimmed.split(whereSeparator: \.isWhitespace).count
        let lineCount = trimmed.isEmpty ? 0 : trimmed.components(separatedBy: .newlines).count
        let isSlash = trimmed.hasPrefix("/")
        return PromptMetrics(
            charCount: charCount,
            wordCount: wordCount,
            lineCount: lineCount,
            isSlashCommand: isSlash
        )
    }

    /// Normalize a Unix timestamp that may be expressed in seconds (`~1.7e9`) or milliseconds (`~1.7e12`).
    public static func normalizeEpochMS(_ raw: Double) -> Int64? {
        guard raw.isFinite, raw > 1_000_000_000 else { return nil }
        if raw >= 1_000_000_000_000 {
            return Int64(raw.rounded())
        }
        return Int64((raw * 1000.0).rounded())
    }

    /// Classify a Captain `messages` row (`role='user'`) into `(origin, isHuman)`.
    public static func classifyCaptainMessage(
        sessionType: String,
        paneKind: String?,
        toolName: String?,
        content: String,
        isHelperMirror: Bool
    ) -> (origin: String, isHuman: Bool) {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let tn = (toolName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if isHelperMirror {
            return ("helper_mirror", false)
        }
        if tn == "routed_to_helper" {
            return ("captain_routed_to_helper", true)
        }
        if trimmed.hasPrefix("[Decision #") {
            return ("decision_answer", false)
        }
        if trimmed.hasPrefix("[Scheduled") {
            return ("scheduled_task", false)
        }
        if trimmed.hasPrefix("From P") {
            return ("peer_message", false)
        }
        if trimmed.hasPrefix("[Provider Switch") || trimmed.hasPrefix("[Context") {
            return ("system_handoff", false)
        }
        if sessionType == "worker" {
            return ("worker_chat", false)
        }
        switch (paneKind ?? "").lowercased() {
        case "captain":
            return ("captain_chat", true)
        case "helper":
            return ("helper_chat", true)
        case "shepherd", "pane", "domain":
            return ("pane_chat", true)
        default:
            return ("captain_other", true)
        }
    }

    /// Deterministic stable prompt ID for JSONL sources (`<source>:<epochMS>:<sha256_16>`).
    public static func makeJSONLPromptID(source: String, epochMS: Int64, sessionID: String?, text: String) -> String {
        let material = "\(sessionID ?? "")\n\(text)"
        let digest = SHA256.hash(data: Data(material.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(source):\(epochMS):\(hex)"
    }

    private static func parseCaptainHelperID(from toolInput: String?) -> Int64? {
        guard let raw = toolInput, !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let n = obj["helperId"] as? NSNumber { return n.int64Value }
        if let s = obj["helperId"] as? String, let v = Int64(s) { return v }
        return nil
    }

    // MARK: - Incremental Sync

    public static func sync(
        sources: Sources = Sources(),
        destination: URL,
        device: DeviceIdentity,
        timeBudget: TimeInterval = 5.0,
        maxCaptainRowsPerSync: Int = 5_000,
        maxJSONLBytesPerSync: Int = 4 * 1024 * 1024,
        fullScan: Bool = false
    ) throws -> Report {
        let started = DispatchTime.now().uptimeNanoseconds
        let deadline = Deadline(started: started, seconds: max(0.5, timeBudget))
        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)

        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let output = try Connection(destination, readOnly: false, deadline: deadline)
        chmod(destination.path, 0o600)
        let schema = try output.integer("PRAGMA user_version")
        guard (0...1).contains(schema) else {
            throw StorageError("Unsupported AI prompt archive schema \(schema)")
        }
        try output.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; BEGIN IMMEDIATE")

        var bySource: [String: SourceStats] = [:]
        var totalScanned = 0
        var totalInserted = 0
        var anyHasMore = false
        var totalArchived = 0

        do {
            try output.exec("""
                CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS prompts(
                    prompt_id TEXT PRIMARY KEY NOT NULL,
                    source TEXT NOT NULL,
                    source_record_id TEXT,
                    session_id TEXT,
                    pane_label TEXT,
                    cwd TEXT,
                    model TEXT,
                    origin TEXT NOT NULL,
                    is_human INTEGER NOT NULL,
                    epoch_ms INTEGER NOT NULL,
                    text TEXT NOT NULL,
                    char_count INTEGER NOT NULL,
                    word_count INTEGER NOT NULL,
                    line_count INTEGER NOT NULL,
                    is_slash_command INTEGER NOT NULL,
                    has_pasted_content INTEGER NOT NULL,
                    first_imported_ms INTEGER NOT NULL,
                    updated_ms INTEGER NOT NULL
                );
                CREATE INDEX IF NOT EXISTS prompts_time ON prompts(epoch_ms);
                CREATE INDEX IF NOT EXISTS prompts_source_time ON prompts(source, epoch_ms);
                CREATE INDEX IF NOT EXISTS prompts_human_time ON prompts(is_human, epoch_ms);
                """)

            let recordedOwner = try output.strings("SELECT value FROM meta WHERE key='device_uuid'").first
            guard recordedOwner == nil || recordedOwner == device.uuid else {
                throw StorageError("AI prompt archive belongs to another device")
            }

            let metaStmt = try output.prepare("INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value")
            defer { sqlite3_finalize(metaStmt) }
            func setMeta(_ key: String, _ value: String) throws {
                sqlite3_reset(metaStmt); sqlite3_clear_bindings(metaStmt)
                try output.bind(metaStmt, [key, value])
                _ = try output.step(metaStmt)
            }
            func getMeta(_ key: String) throws -> String? {
                let stmt = try output.prepare("SELECT value FROM meta WHERE key=?")
                defer { sqlite3_finalize(stmt) }
                try output.bind(stmt, [key])
                if try output.step(stmt) {
                    return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
                }
                return nil
            }

            try setMeta("device_uuid", device.uuid)
            try setMeta("device_name", device.name)

            let upsertStmt = try output.prepare("""
                INSERT INTO prompts(
                    prompt_id, source, source_record_id, session_id, pane_label, cwd, model,
                    origin, is_human, epoch_ms, text, char_count, word_count, line_count,
                    is_slash_command, has_pasted_content, first_imported_ms, updated_ms
                ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(prompt_id) DO UPDATE SET
                    session_id=excluded.session_id,
                    pane_label=excluded.pane_label,
                    cwd=excluded.cwd,
                    model=excluded.model,
                    origin=excluded.origin,
                    is_human=excluded.is_human,
                    epoch_ms=excluded.epoch_ms,
                    text=excluded.text,
                    char_count=excluded.char_count,
                    word_count=excluded.word_count,
                    line_count=excluded.line_count,
                    is_slash_command=excluded.is_slash_command,
                    has_pasted_content=excluded.has_pasted_content,
                    updated_ms=excluded.updated_ms
                WHERE prompts.text <> excluded.text
                   OR prompts.origin <> excluded.origin
                   OR prompts.is_human <> excluded.is_human
                   OR prompts.epoch_ms <> excluded.epoch_ms
                """)
            defer { sqlite3_finalize(upsertStmt) }

            func upsertPrompt(
                promptID: String,
                source: String,
                sourceRecordID: String?,
                sessionID: String?,
                paneLabel: String?,
                cwd: String?,
                model: String?,
                origin: String,
                isHuman: Bool,
                epochMS: Int64,
                text: String,
                hasPastedContent: Bool
            ) throws -> Bool {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return false }
                let m = computeMetrics(trimmed)
                let beforeChanges = sqlite3_total_changes(output.db)
                sqlite3_reset(upsertStmt); sqlite3_clear_bindings(upsertStmt)
                try output.bind(upsertStmt, [
                    promptID,
                    source,
                    sourceRecordID,
                    sessionID,
                    paneLabel,
                    cwd,
                    model,
                    origin,
                    Int64(isHuman ? 1 : 0),
                    epochMS,
                    trimmed,
                    Int64(m.charCount),
                    Int64(m.wordCount),
                    Int64(m.lineCount),
                    Int64(m.isSlashCommand ? 1 : 0),
                    Int64(hasPastedContent ? 1 : 0),
                    nowMS,
                    nowMS,
                ])
                _ = try output.step(upsertStmt)
                return sqlite3_total_changes(output.db) > beforeChanges
            }

            // 1. Sync Captain SQLite (copy to private 0700 temp dir to never lock live Captain)
            if let capURL = sources.captainDB {
                let st = try syncCaptain(
                    source: capURL,
                    output: output,
                    getMeta: getMeta,
                    setMeta: setMeta,
                    upsert: upsertPrompt,
                    deadline: deadline,
                    maxRows: max(1, maxCaptainRowsPerSync),
                    fullScan: fullScan
                )
                bySource["captain"] = st
                totalScanned += st.scanned
                totalInserted += st.inserted
                if st.hasMore { anyHasMore = true }
            }

            // 2. Sync JSONL CLI histories (Claude Code, Codex, Antigravity)
            let jsonlSpecs: [(name: String, url: URL?, textKey: String, tsKey: String, sessionKey: String, cwdKey: String?, pastedKey: String?)] = [
                ("claude_code", sources.claudeHistory, "display", "timestamp", "sessionId", "project", "pastedContents"),
                ("codex", sources.codexHistory, "text", "ts", "session_id", nil, nil),
                ("antigravity", sources.antigravityHistory, "display", "timestamp", "conversationId", "workspace", nil),
            ]
            for spec in jsonlSpecs {
                guard let url = spec.url else { continue }
                if deadline.expired {
                    bySource[spec.name] = SourceStats(status: "deferred", hasMore: true)
                    anyHasMore = true
                    continue
                }
                let st = try syncJSONL(
                    sourceName: spec.name,
                    url: url,
                    textKey: spec.textKey,
                    tsKey: spec.tsKey,
                    sessionKey: spec.sessionKey,
                    cwdKey: spec.cwdKey,
                    pastedKey: spec.pastedKey,
                    getMeta: getMeta,
                    setMeta: setMeta,
                    upsert: upsertPrompt,
                    deadline: deadline,
                    maxBytes: max(4096, maxJSONLBytesPerSync),
                    fullScan: fullScan
                )
                bySource[spec.name] = st
                totalScanned += st.scanned
                totalInserted += st.inserted
                if st.hasMore { anyHasMore = true }
            }

            totalArchived = Int(try output.integer("SELECT COUNT(*) FROM prompts"))
            try setMeta("last_sync_ms", String(nowMS))
            try setMeta("total_prompts", String(totalArchived))
            try output.exec("PRAGMA user_version=1; COMMIT")
        } catch {
            sqlite3_progress_handler(output.db, 0, nil, nil)
            try? output.exec("ROLLBACK")
            throw error
        }

        let anyAvailable = bySource.values.contains { $0.status != "source_missing" }
        let overallStatus = anyAvailable ? "imported" : "source_missing"
        return Report(
            status: overallStatus,
            scanned: totalScanned,
            inserted: totalInserted,
            totalArchived: totalArchived,
            hasMore: anyHasMore,
            bySource: bySource,
            elapsedMS: Int64((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
        )
    }

    // MARK: - Captain SQLite Sync

    private static func syncCaptain(
        source: URL,
        output: Connection,
        getMeta: (String) throws -> String?,
        setMeta: (String, String) throws -> Void,
        upsert: (String, String, String?, String?, String?, String?, String?, String, Bool, Int64, String, Bool) throws -> Bool,
        deadline: Deadline,
        maxRows: Int,
        fullScan: Bool
    ) throws -> SourceStats {
        if access(source.path, R_OK) != 0 {
            let err = errno
            if err == EPERM || err == EACCES { return SourceStats(status: "permission_denied") }
            if err == ENOENT || err == ENOTDIR { return SourceStats(status: "source_missing") }
        }
        guard FileManager.default.fileExists(atPath: source.path) else {
            return SourceStats(status: "source_missing")
        }

        let fm = FileManager.default
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("dyad-captain-prompts-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: tempDir) }

        let tempDB = tempDir.appendingPathComponent("captain.db")
        try fm.copyItem(at: source, to: tempDB)
        chmod(tempDB.path, 0o600)
        for suffix in ["-wal", "-shm"] {
            let sideSrc = URL(fileURLWithPath: source.path + suffix)
            if fm.fileExists(atPath: sideSrc.path) {
                let sideDst = URL(fileURLWithPath: tempDB.path + suffix)
                if (try? fm.copyItem(at: sideSrc, to: sideDst)) != nil {
                    chmod(sideDst.path, 0o600)
                }
            }
        }

        let input = try Connection(tempDB, readOnly: true, deadline: deadline)
        let msgCols = Set(try input.tableColumns("messages").map(\.name))
        guard msgCols.contains("id"), msgCols.contains("role"), msgCols.contains("content") else {
            return SourceStats(status: "unsupported_schema")
        }
        let hasPanes = !(try input.tableColumns("panes")).isEmpty

        var cursor = fullScan ? 0 : (Int64((try getMeta("captain_last_message_id")) ?? "") ?? 0)
        let maxSourceID = try input.integer("SELECT COALESCE(MAX(id), 0) FROM messages WHERE role='user'")
        if maxSourceID < cursor {
            // Database was reset or replaced; rescan from 0 cleanly.
            cursor = 0
        }
        if !fullScan && cursor >= maxSourceID && maxSourceID > 0 {
            return SourceStats(status: "up_to_date")
        }

        let fractionalISO = ISO8601DateFormatter()
        fractionalISO.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let wholeISO = ISO8601DateFormatter()
        func parseISO(_ raw: String?) -> Int64 {
            guard let raw, !raw.isEmpty else { return 0 }
            if let d = fractionalISO.date(from: raw) ?? wholeISO.date(from: raw) {
                return Int64((d.timeIntervalSince1970 * 1000.0).rounded())
            }
            return 0
        }

        // Track routed_to_helper entries so the mirrored helper pane copy isn't double-counted as a second human prompt.
        struct RoutedRef { let helperID: Int64; let content: String; let epochMS: Int64 }
        var routedRefs: [RoutedRef] = []

        // Also seed routedRefs from the most recent archived captain_routed_to_helper rows across batch boundaries.
        let seedStmt = try output.prepare("""
            SELECT text, epoch_ms FROM prompts
            WHERE source='captain' AND origin='captain_routed_to_helper'
            ORDER BY epoch_ms DESC LIMIT 20
            """)
        defer { sqlite3_finalize(seedStmt) }
        var recentRoutedTexts: [(text: String, epochMS: Int64)] = []
        while try output.step(seedStmt) {
            if let ptr = sqlite3_column_text(seedStmt, 0) {
                recentRoutedTexts.append((String(cString: ptr), sqlite3_column_int64(seedStmt, 1)))
            }
        }

        let query: String
        if hasPanes {
            query = """
                SELECT m.id, m.session_type, m.session_id, m.content, m.tool_name, m.tool_input,
                       m.model, m.created_at, p.kind, p.label, p.cwd, p.model_id
                FROM messages m
                LEFT JOIN panes p ON m.session_type='pane' AND p.id=m.session_id
                WHERE m.role='user' AND m.id > ?
                ORDER BY m.id ASC
                LIMIT ?
                """
        } else {
            query = """
                SELECT m.id, m.session_type, m.session_id, m.content, m.tool_name, m.tool_input,
                       m.model, m.created_at, NULL, NULL, NULL, NULL
                FROM messages m
                WHERE m.role='user' AND m.id > ?
                ORDER BY m.id ASC
                LIMIT ?
                """
        }

        let stmt = try input.prepare(query)
        defer { sqlite3_finalize(stmt) }
        try input.bind(stmt, [cursor, Int64(maxRows)])

        var scanned = 0
        var inserted = 0
        var lastID = cursor
        var hitDeadline = false

        func colStr(_ idx: Int32) -> String? {
            guard sqlite3_column_type(stmt, idx) != SQLITE_NULL,
                  let ptr = sqlite3_column_text(stmt, idx) else { return nil }
            let len = Int(sqlite3_column_bytes(stmt, idx))
            return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
        }

        while try input.step(stmt) {
            if deadline.expired {
                hitDeadline = true
                break
            }
            let msgID = sqlite3_column_int64(stmt, 0)
            let sessionType = colStr(1) ?? "pane"
            let sessionIDNum = sqlite3_column_int64(stmt, 2)
            let content = colStr(3) ?? ""
            let toolName = colStr(4)
            let toolInput = colStr(5)
            let msgModel = colStr(6)
            let createdAt = colStr(7)
            let paneKind = colStr(8)
            let paneLabel = colStr(9)
            let paneCWD = colStr(10)
            let paneModel = colStr(11)

            scanned += 1
            lastID = msgID

            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let epochMS = parseISO(createdAt)

            if toolName == "routed_to_helper", let helperID = parseCaptainHelperID(from: toolInput) {
                routedRefs.append(RoutedRef(helperID: helperID, content: trimmed, epochMS: epochMS))
            }

            let isHelperMirror: Bool
            if (paneKind ?? "").lowercased() == "helper" {
                let matchedBatch = routedRefs.contains {
                    $0.helperID == sessionIDNum && $0.content == trimmed && abs($0.epochMS - epochMS) <= 15_000
                }
                let matchedPrev = recentRoutedTexts.contains {
                    $0.text == trimmed && abs($0.epochMS - epochMS) <= 15_000
                }
                isHelperMirror = matchedBatch || matchedPrev
            } else {
                isHelperMirror = false
            }

            let (origin, isHuman) = classifyCaptainMessage(
                sessionType: sessionType,
                paneKind: paneKind,
                toolName: toolName,
                content: trimmed,
                isHelperMirror: isHelperMirror
            )
            let model = (msgModel?.isEmpty == false ? msgModel : paneModel)
            let changed = try upsert(
                "captain:\(msgID)",
                "captain",
                String(msgID),
                "\(sessionType):\(sessionIDNum)",
                paneLabel,
                paneCWD,
                model,
                origin,
                isHuman,
                epochMS,
                trimmed,
                false
            )
            if changed { inserted += 1 }
        }

        if lastID > cursor {
            try setMeta("captain_last_message_id", String(lastID))
        }
        let hasMore = hitDeadline || lastID < maxSourceID
        return SourceStats(status: "imported", scanned: scanned, inserted: inserted, hasMore: hasMore)
    }

    // MARK: - Incremental JSONL History Sync

    private static func syncJSONL(
        sourceName: String,
        url: URL,
        textKey: String,
        tsKey: String,
        sessionKey: String,
        cwdKey: String?,
        pastedKey: String?,
        getMeta: (String) throws -> String?,
        setMeta: (String, String) throws -> Void,
        upsert: (String, String, String?, String?, String?, String?, String?, String, Bool, Int64, String, Bool) throws -> Bool,
        deadline: Deadline,
        maxBytes: Int,
        fullScan: Bool
    ) throws -> SourceStats {
        var st = stat()
        guard stat(url.path, &st) == 0 else {
            let err = errno
            if err == EPERM || err == EACCES { return SourceStats(status: "permission_denied") }
            return SourceStats(status: "source_missing")
        }
        let fileInode = UInt64(st.st_ino)
        let fileSize = UInt64(max(0, st.st_size))

        let inodeMetaKey = "jsonl_inode_\(sourceName)"
        let offsetMetaKey = "jsonl_offset_\(sourceName)"
        let prevInode = UInt64((try getMeta(inodeMetaKey)) ?? "")
        let prevOffset = UInt64((try getMeta(offsetMetaKey)) ?? "") ?? 0

        var startOffset: UInt64
        if !fullScan && prevInode == fileInode && prevOffset == fileSize {
            return SourceStats(status: "up_to_date")
        }
        if fullScan || prevInode != fileInode || prevOffset > fileSize {
            startOffset = 0
        } else {
            startOffset = prevOffset
        }

        let remaining = fileSize > startOffset ? fileSize - startOffset : 0
        if remaining == 0 {
            try setMeta(inodeMetaKey, String(fileInode))
            try setMeta(offsetMetaKey, String(fileSize))
            return SourceStats(status: "up_to_date")
        }

        let fd = open(url.path, O_RDONLY)
        if fd < 0 {
            let err = errno
            if err == EPERM || err == EACCES { return SourceStats(status: "permission_denied") }
            return SourceStats(status: "source_missing")
        }
        defer { close(fd) }

        if startOffset > 0 {
            guard lseek(fd, off_t(startOffset), SEEK_SET) >= 0 else {
                throw StorageError("Failed to seek \(sourceName) history to offset \(startOffset)")
            }
        }

        let toRead = Int(min(remaining, UInt64(maxBytes)))
        var buffer = Data(count: toRead)
        var bytesRead = 0
        while bytesRead < toRead {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: bytesRead), toRead - bytesRead)
            }
            if n <= 0 { break }
            bytesRead += n
        }
        buffer.count = bytesRead

        // Only advance through the last complete newline so an in-progress append isn't split.
        guard let lastNewline = buffer.lastIndex(of: 0x0A) else {
            // File has data without a trailing newline yet (still being written or single un-terminated line).
            // If we read the entire file and it's non-empty with no newline, wait unless EOF is valid complete JSON.
            if startOffset + UInt64(bytesRead) == fileSize,
               let obj = try? JSONSerialization.jsonObject(with: buffer) as? [String: Any] {
                let (s, ins) = try ingestJSONLObject(
                    obj,
                    sourceName: sourceName,
                    recordOffset: startOffset,
                    textKey: textKey,
                    tsKey: tsKey,
                    sessionKey: sessionKey,
                    cwdKey: cwdKey,
                    pastedKey: pastedKey,
                    upsert: upsert
                )
                try setMeta(inodeMetaKey, String(fileInode))
                try setMeta(offsetMetaKey, String(startOffset + UInt64(bytesRead)))
                return SourceStats(status: "imported", scanned: s, inserted: ins, hasMore: false)
            }
            return SourceStats(status: "up_to_date")
        }

        let completeEnd = lastNewline + 1
        var lineStart = 0
        var scanned = 0
        var inserted = 0
        var consumed = 0
        var hitDeadline = false

        while lineStart < completeEnd {
            if deadline.expired {
                hitDeadline = true
                break
            }
            let lineEnd = buffer[lineStart..<completeEnd].firstIndex(of: 0x0A) ?? completeEnd
            let lineData = buffer[lineStart..<lineEnd]
            let recordOffset = startOffset + UInt64(lineStart)
            lineStart = lineEnd + 1
            consumed = lineStart

            if lineData.isEmpty { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(lineData)) as? [String: Any] else {
                continue
            }
            let (s, ins) = try ingestJSONLObject(
                obj,
                sourceName: sourceName,
                recordOffset: recordOffset,
                textKey: textKey,
                tsKey: tsKey,
                sessionKey: sessionKey,
                cwdKey: cwdKey,
                pastedKey: pastedKey,
                upsert: upsert
            )
            scanned += s
            inserted += ins
        }

        let newOffset = startOffset + UInt64(consumed)
        try setMeta(inodeMetaKey, String(fileInode))
        try setMeta(offsetMetaKey, String(newOffset))
        let hasMore = hitDeadline || newOffset < fileSize
        return SourceStats(status: "imported", scanned: scanned, inserted: inserted, hasMore: hasMore)
    }

    private static func ingestJSONLObject(
        _ obj: [String: Any],
        sourceName: String,
        recordOffset: UInt64,
        textKey: String,
        tsKey: String,
        sessionKey: String,
        cwdKey: String?,
        pastedKey: String?,
        upsert: (String, String, String?, String?, String?, String?, String?, String, Bool, Int64, String, Bool) throws -> Bool
    ) throws -> (scanned: Int, inserted: Int) {
        guard let rawText = obj[textKey] as? String else { return (0, 0) }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (0, 0) }

        let rawTS: Double?
        if let n = obj[tsKey] as? NSNumber {
            rawTS = n.doubleValue
        } else if let s = obj[tsKey] as? String {
            rawTS = Double(s)
        } else {
            rawTS = nil
        }
        guard let tsVal = rawTS, let epochMS = normalizeEpochMS(tsVal) else {
            return (1, 0)
        }

        let sessionID = obj[sessionKey] as? String
        let cwd = cwdKey.flatMap { obj[$0] as? String }
        var hasPasted = false
        if let pk = pastedKey, let pastedVal = obj[pk] {
            if let dict = pastedVal as? [String: Any] {
                hasPasted = !dict.isEmpty
            } else if let arr = pastedVal as? [Any] {
                hasPasted = !arr.isEmpty
            } else if let str = pastedVal as? String {
                hasPasted = !str.isEmpty
            }
        }

        let promptID = makeJSONLPromptID(source: sourceName, epochMS: epochMS, sessionID: sessionID, text: trimmed)
        let changed = try upsert(
            promptID,
            sourceName,
            String(recordOffset),
            sessionID,
            nil,
            cwd,
            nil,
            "interactive",
            true,
            epochMS,
            trimmed,
            hasPasted
        )
        return (1, changed ? 1 : 0)
    }

    // MARK: - Self-Contained SQLite Wrapper

    private final class Deadline {
        let end: UInt64
        init(started: UInt64, seconds: TimeInterval) { end = started + UInt64(seconds * 1_000_000_000) }
        var expired: Bool { DispatchTime.now().uptimeNanoseconds >= end }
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
                throw StorageError("AI prompt database: \(message)")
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
                throw StorageError("AI prompt database: \(String(cString: sqlite3_errmsg(db))) (\(code))")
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

        func tableColumns(_ table: String) throws -> [(cid: Int, name: String)] {
            let statement = try prepare("PRAGMA table_info(\(table))"); defer { sqlite3_finalize(statement) }
            var result: [(Int, String)] = []
            while try step(statement) {
                if let ptr = sqlite3_column_text(statement, 1) {
                    result.append((Int(sqlite3_column_int64(statement, 0)), String(cString: ptr)))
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
                if let text = value as? String {
                    result = sqlite3_bind_text(statement, index, text, -1, transient)
                } else if let i64 = value as? Int64 {
                    result = sqlite3_bind_int64(statement, index, i64)
                } else if let i = value as? Int {
                    result = sqlite3_bind_int64(statement, index, Int64(i))
                } else if let number = value as? NSNumber {
                    if ["f", "d"].contains(String(cString: number.objCType)) {
                        result = sqlite3_bind_double(statement, index, number.doubleValue)
                    } else {
                        result = sqlite3_bind_int64(statement, index, number.int64Value)
                    }
                } else {
                    result = sqlite3_bind_null(statement, index)
                }
                try check(result)
            }
        }
    }
}
