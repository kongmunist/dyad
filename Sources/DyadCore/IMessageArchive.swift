import CSQLite
import Darwin
import Foundation

/// Strictly read-only, incremental archive collector for macOS Messages (`~/Library/Messages/chat.db`).
///
/// Uses an O(log N) primary-key seek (`WHERE m.ROWID > cursor`) and per-batch join lookups so
/// incremental ticks run in a few milliseconds even against 100k+ message databases.
/// Decodes modern macOS `attributedBody` (`NSArchiver` `streamtyped`) blobs in pure Swift without
/// invoking deprecated Objective-C unarchivers.
/// Stores normalized messages in `<device>/messages/imessage.sqlite` (`user_version = 1`, mode `0600`).
public enum IMessageArchive {
    public static let defaultSource: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Messages/chat.db")

    /// Apple Cocoa/CoreData epoch (`2001-01-01T00:00:00Z`) offset from Unix epoch (`1970-01-01T00:00:00Z`).
    private static let appleEpochOffsetSeconds: Double = 978_307_200.0

    public struct Report: Codable, Equatable {
        public let status: String
        public let scanned: Int
        public let inserted: Int
        public let totalArchived: Int
        public let batches: Int
        public let hasMore: Bool
        public let lastRowID: Int64
        public let elapsedMS: Int64

        public init(
            status: String,
            scanned: Int = 0,
            inserted: Int = 0,
            totalArchived: Int = 0,
            batches: Int = 0,
            hasMore: Bool = false,
            lastRowID: Int64 = 0,
            elapsedMS: Int64 = 0
        ) {
            self.status = status
            self.scanned = scanned
            self.inserted = inserted
            self.totalArchived = totalArchived
            self.batches = batches
            self.hasMore = hasMore
            self.lastRowID = lastRowID
            self.elapsedMS = elapsedMS
        }
    }

    // MARK: - Timestamp & Typedstream Helpers

    /// Convert Apple Messages `message.date` (nanoseconds, microseconds, or seconds since 2001-01-01)
    /// into Unix epoch milliseconds.
    public static func appleMessageDateToEpochMS(_ rawDate: Int64) -> Int64? {
        guard rawDate != 0 else { return nil }
        let absVal = abs(rawDate)
        let secondsSinceAppleEpoch: Double
        if absVal > 1_000_000_000_000_000 {
            secondsSinceAppleEpoch = Double(rawDate) / 1_000_000_000.0
        } else if absVal > 1_000_000_000_000 {
            secondsSinceAppleEpoch = Double(rawDate) / 1_000_000.0
        } else {
            secondsSinceAppleEpoch = Double(rawDate)
        }
        let unixSeconds = secondsSinceAppleEpoch + appleEpochOffsetSeconds
        // Sanity window: 2001-01-01 .. 2100-01-01
        guard unixSeconds.isFinite, unixSeconds >= 978_307_200.0, unixSeconds <= 4_102_444_800.0 else {
            return nil
        }
        return Int64((unixSeconds * 1000.0).rounded())
    }

    /// Decode UTF-8 message text from macOS Messages `attributedBody` (`streamtyped` NSArchiver blob).
    /// Returns `nil` if no valid UTF-8 text payload is present.
    public static func decodeAttributedBody(_ blob: Data?) -> String? {
        guard let blob, blob.count >= 16 else { return nil }
        let bytes = [UInt8](blob)
        // Locate ASCII marker "NSString" (present in both NSString and NSMutableString archives).
        let marker: [UInt8] = Array("NSString".utf8)
        guard let markerIdx = findSubsequence(marker, in: bytes, from: 0) else { return nil }
        var i = markerIdx + marker.count
        // Scan forward up to 32 bytes for typedstream string preamble (`\x01+`, falling back to bare `+`).
        let searchLimit = min(bytes.count, i + 32)
        let plusIdx: Int
        if let pairIdx = findSubsequence([0x01, 0x2B], in: Array(bytes[0..<searchLimit]), from: i) {
            plusIdx = pairIdx + 1
        } else if let bareIdx = bytes[i..<searchLimit].firstIndex(of: 0x2B) {
            plusIdx = bareIdx
        } else {
            return nil
        }
        i = plusIdx + 1
        guard i < bytes.count else { return nil }

        let length: Int
        let firstLenByte = bytes[i]
        i += 1
        if firstLenByte < 0x80 {
            length = Int(firstLenByte)
        } else if firstLenByte == 0x81 {
            guard i + 2 <= bytes.count else { return nil }
            length = Int(bytes[i]) | (Int(bytes[i + 1]) << 8)
            i += 2
        } else if firstLenByte == 0x82 {
            guard i + 4 <= bytes.count else { return nil }
            let val = UInt32(bytes[i])
                | (UInt32(bytes[i + 1]) << 8)
                | (UInt32(bytes[i + 2]) << 16)
                | (UInt32(bytes[i + 3]) << 24)
            length = Int(val)
            i += 4
        } else if firstLenByte == 0x83 {
            guard i + 8 <= bytes.count else { return nil }
            var val: UInt64 = 0
            for shift in 0..<8 {
                val |= UInt64(bytes[i + shift]) << UInt64(shift * 8)
            }
            guard val <= UInt64(bytes.count) else { return nil }
            length = Int(val)
            i += 8
        } else {
            return nil
        }

        guard length > 0, i + length <= bytes.count else { return nil }
        let slice = Data(bytes[i..<(i + length)])
        guard let decoded = String(data: slice, encoding: .utf8) else { return nil }
        return cleanMessageText(decoded)
    }

    public static func cleanMessageText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        // Strip Apple's inline attachment object-replacement sentinel (`U+FFFC`) and trim.
        let cleaned = raw
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static let audioExtensions: Set<String> = [
        "caf", "m4a", "amr", "aac", "mp3", "wav", "ogg", "opus", "aif", "aiff", "flac",
    ]

    public static func isAudioAttachment(
        mimeType: String?,
        uti: String?,
        filename: String?,
        transferName: String?,
        messageIsAudio: Bool = false
    ) -> Bool {
        if messageIsAudio { return true }
        if let mime = mimeType?.lowercased(), mime.hasPrefix("audio/") { return true }
        if let u = uti?.lowercased(), u.contains("audio") || u.contains(".caf") || u.contains(".amr") { return true }
        for candidate in [filename, transferName] {
            if let path = candidate, !path.isEmpty {
                let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
                if audioExtensions.contains(ext) { return true }
            }
        }
        return false
    }

    private static func attachmentExistsLocally(_ rawFilename: String?) -> Int64 {
        guard let raw = rawFilename?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return 0
        }
        let expanded = (raw as NSString).expandingTildeInPath
        return access(expanded, F_OK) == 0 ? 1 : 0
    }

    private static func findSubsequence(_ needle: [UInt8], in haystack: [UInt8], from start: Int) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count, start <= haystack.count - needle.count else {
            return nil
        }
        let limit = haystack.count - needle.count
        var i = start
        while i <= limit {
            if haystack[i] == needle[0] {
                var matched = true
                for j in 1..<needle.count {
                    if haystack[i + j] != needle[j] {
                        matched = false
                        break
                    }
                }
                if matched { return i }
            }
            i += 1
        }
        return nil
    }

    // MARK: - Incremental Sync

    public static func sync(
        source: URL = defaultSource,
        destination: URL,
        device: DeviceIdentity,
        timeBudget: TimeInterval = 5.0,
        batchSize: Int = 2_000,
        maxRowsPerSync: Int = 25_000,
        fullScan: Bool = false
    ) throws -> Report {
        let started = DispatchTime.now().uptimeNanoseconds
        let deadline = Deadline(started: started, seconds: max(0.05, timeBudget))

        func elapsed() -> Int64 {
            Int64((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDir), !isDir.boolValue else {
            return Report(status: "source_missing", elapsedMS: elapsed())
        }

        let input: Connection
        do {
            input = try Connection(source, readOnly: true, deadline: deadline)
        } catch is PermissionDeniedError {
            return Report(status: "full_disk_access_required", elapsedMS: elapsed())
        }

        let msgCols: Set<String>
        do {
            msgCols = Set(try input.tableColumns("message"))
        } catch is PermissionDeniedError {
            return Report(status: "full_disk_access_required", elapsedMS: elapsed())
        }
        guard msgCols.contains("date"), msgCols.contains("is_from_me") else {
            return Report(status: "unsupported_schema", elapsedMS: elapsed())
        }

        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let output = try Connection(destination, readOnly: false, deadline: deadline)
        chmod(destination.path, 0o600)
        try output.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;")

        var cursorRowID: Int64 = 0
        var migratedSchema = false
        try output.exec("BEGIN IMMEDIATE")
        do {
            let schema = try output.integer("PRAGMA user_version")
            try output.exec("""
                CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS imessage_messages(
                    source_rowid INTEGER PRIMARY KEY,
                    guid TEXT,
                    ts_ms INTEGER NOT NULL,
                    is_from_me INTEGER NOT NULL,
                    service TEXT,
                    handle_id TEXT,
                    chat_guid TEXT,
                    chat_identifier TEXT,
                    chat_display_name TEXT,
                    is_group_chat INTEGER NOT NULL,
                    text TEXT,
                    text_chars INTEGER NOT NULL,
                    has_attachments INTEGER NOT NULL,
                    attachment_count INTEGER NOT NULL,
                    is_audio_message INTEGER NOT NULL DEFAULT 0,
                    associated_message_type INTEGER NOT NULL,
                    reply_to_guid TEXT,
                    first_imported_ms INTEGER NOT NULL,
                    updated_ms INTEGER NOT NULL
                );
                CREATE INDEX IF NOT EXISTS imessage_messages_ts ON imessage_messages(ts_ms);
                CREATE INDEX IF NOT EXISTS imessage_messages_chat_ts ON imessage_messages(chat_identifier, ts_ms);
                CREATE INDEX IF NOT EXISTS imessage_messages_handle_ts ON imessage_messages(handle_id, ts_ms);
                CREATE TABLE IF NOT EXISTS imessage_attachments(
                    attachment_rowid INTEGER NOT NULL,
                    message_rowid INTEGER NOT NULL,
                    guid TEXT,
                    filename TEXT,
                    transfer_name TEXT,
                    mime_type TEXT,
                    uti TEXT,
                    total_bytes INTEGER NOT NULL,
                    is_outgoing INTEGER NOT NULL,
                    is_audio INTEGER NOT NULL,
                    exists_locally INTEGER NOT NULL,
                    PRIMARY KEY(message_rowid, attachment_rowid)
                );
                CREATE INDEX IF NOT EXISTS imessage_attachments_msg ON imessage_attachments(message_rowid);
                CREATE INDEX IF NOT EXISTS imessage_attachments_audio ON imessage_attachments(is_audio, message_rowid);
                """)

            if schema == 1 {
                let existingCols = Set(try output.tableColumns("imessage_messages"))
                if !existingCols.contains("is_audio_message") {
                    try output.exec("ALTER TABLE imessage_messages ADD COLUMN is_audio_message INTEGER NOT NULL DEFAULT 0")
                }
                migratedSchema = true
            }
            if schema == 2 {
                // Upgrade imessage_attachments from single-column attachment_rowid PK to composite (message_rowid, attachment_rowid).
                try output.exec("""
                    CREATE TABLE IF NOT EXISTS imessage_attachments_v3(
                        attachment_rowid INTEGER NOT NULL,
                        message_rowid INTEGER NOT NULL,
                        guid TEXT,
                        filename TEXT,
                        transfer_name TEXT,
                        mime_type TEXT,
                        uti TEXT,
                        total_bytes INTEGER NOT NULL,
                        is_outgoing INTEGER NOT NULL,
                        is_audio INTEGER NOT NULL,
                        exists_locally INTEGER NOT NULL,
                        PRIMARY KEY(message_rowid, attachment_rowid)
                    );
                    INSERT OR REPLACE INTO imessage_attachments_v3
                        SELECT attachment_rowid, message_rowid, guid, filename, transfer_name,
                               mime_type, uti, total_bytes, is_outgoing, is_audio, exists_locally
                        FROM imessage_attachments;
                    DROP TABLE imessage_attachments;
                    ALTER TABLE imessage_attachments_v3 RENAME TO imessage_attachments;
                    CREATE INDEX IF NOT EXISTS imessage_attachments_msg ON imessage_attachments(message_rowid);
                    CREATE INDEX IF NOT EXISTS imessage_attachments_audio ON imessage_attachments(is_audio, message_rowid);
                    """)
                // Rescan so historical shared attachments (many-to-many) are backfilled into the composite PK table.
                migratedSchema = true
            } else if schema == 3 {
                // One-time backfill for archives migrated to v3 by an earlier build that did not reset the cursor.
                let backfilled = try output.strings("SELECT value FROM meta WHERE key='v3_attachments_backfilled'").first
                if backfilled != "1" {
                    let hasExisting = try output.integer("SELECT EXISTS(SELECT 1 FROM imessage_messages LIMIT 1)")
                    if hasExisting != 0 { migratedSchema = true }
                }
            }

            let recordedOwner = try output.strings("SELECT value FROM meta WHERE key='device_uuid'").first
            guard recordedOwner == nil || recordedOwner == device.uuid else {
                throw StorageError("iMessage archive belongs to another device")
            }

            let initMeta = try output.prepare(
                "INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value"
            )
            defer { sqlite3_finalize(initMeta) }
            for (k, v) in [
                ("device_uuid", device.uuid),
                ("device_name", device.name),
                ("source_path", source.path),
            ] {
                sqlite3_reset(initMeta); sqlite3_clear_bindings(initMeta)
                try output.bind(initMeta, [k, v]); _ = try output.step(initMeta)
            }

            if migratedSchema {
                cursorRowID = 0
                sqlite3_reset(initMeta); sqlite3_clear_bindings(initMeta)
                try output.bind(initMeta, ["last_imported_rowid", "0"]); _ = try output.step(initMeta)
            } else if !fullScan {
                if let rawCursor = try output.strings("SELECT value FROM meta WHERE key='last_imported_rowid'").first,
                   let parsed = Int64(rawCursor) {
                    cursorRowID = parsed
                } else {
                    cursorRowID = try output.integer("SELECT COALESCE(MAX(source_rowid), 0) FROM imessage_messages")
                }
            }
            if schema < 3 {
                try output.exec("PRAGMA user_version=3")
            }
            try output.exec("COMMIT")
        } catch {
            sqlite3_progress_handler(output.db, 0, nil, nil)
            try? output.exec("ROLLBACK")
            throw error
        }

        // Propagate errors from MAX(ROWID) probe (never turn probe failure into 0 and report success).
        let maxLiveRowID = try input.integer("SELECT COALESCE(MAX(ROWID), 0) FROM message")
        let liveFirstGUID = msgCols.contains("guid")
            ? (try input.strings("SELECT guid FROM message WHERE guid IS NOT NULL ORDER BY ROWID ASC LIMIT 1").first)
            : nil
        let liveCursorGUID: String? = (msgCols.contains("guid") && cursorRowID > 0)
            ? (try input.strings("SELECT guid FROM message WHERE ROWID=\(cursorRowID) AND guid IS NOT NULL LIMIT 1").first)
            : nil
        let archivedCursorGUID: String? = (cursorRowID > 0)
            ? (try output.strings("SELECT guid FROM imessage_messages WHERE source_rowid=\(cursorRowID) AND guid IS NOT NULL LIMIT 1").first)
            : nil
        let recordedFirstGUID = try output.strings("SELECT value FROM meta WHERE key='source_first_guid'").first
        let sourceReplaced = (maxLiveRowID < cursorRowID)
            || (recordedFirstGUID != nil && liveFirstGUID != nil && recordedFirstGUID != liveFirstGUID)
            || (archivedCursorGUID != nil && liveCursorGUID != nil && archivedCursorGUID != liveCursorGUID)
        if sourceReplaced {
            cursorRowID = 0
        }

        let forceRescan = fullScan || migratedSchema || sourceReplaced
        // Fast check: if max ROWID hasn't advanced and source wasn't replaced, return in ~1 ms without loading lookups.
        if !forceRescan {
            if maxLiveRowID <= cursorRowID {
                let totalArchived = Int((try? output.integer("SELECT count(*) FROM imessage_messages")) ?? 0)
                let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
                sqlite3_progress_handler(output.db, 0, nil, nil)
                try? output.exec("BEGIN IMMEDIATE")
                if let metaStmt = try? output.prepare(
                    "INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value"
                ) {
                    defer { sqlite3_finalize(metaStmt) }
                    var metaPairs = [
                        ("last_success_ms", String(nowMS)),
                        ("last_scanned_rows", "0"),
                        ("last_inserted_rows", "0"),
                        ("v3_attachments_backfilled", "1"),
                    ]
                    if let liveFirstGUID, recordedFirstGUID == nil {
                        metaPairs.append(("source_first_guid", liveFirstGUID))
                    }
                    for (k, v) in metaPairs {
                        sqlite3_reset(metaStmt); sqlite3_clear_bindings(metaStmt)
                        try? output.bind(metaStmt, [k, v]); _ = try? output.step(metaStmt)
                    }
                }
                try? output.exec("COMMIT")
                return Report(
                    status: "imported",
                    scanned: 0,
                    inserted: 0,
                    totalArchived: totalArchived,
                    batches: 0,
                    hasMore: false,
                    lastRowID: cursorRowID,
                    elapsedMS: elapsed()
                )
            }
        }

        // Preload compact lookup tables with progress handler disarmed so a tight deadline
        // never silently truncates handles/chats and commits orphaned metadata.
        sqlite3_progress_handler(input.db, 0, nil, nil)
        var handlesByID: [Int64: String] = [:]
        if let hStmt = try? input.prepare("SELECT ROWID, id FROM handle") {
            defer { sqlite3_finalize(hStmt) }
            while try input.step(hStmt) {
                let hid = sqlite3_column_int64(hStmt, 0)
                if let txt = readText(hStmt, 1) { handlesByID[hid] = txt }
            }
        }

        struct ChatInfo {
            let guid: String?
            let identifier: String?
            let displayName: String?
            let isGroup: Bool
        }
        var chatsByID: [Int64: ChatInfo] = [:]
        let chatCols = Set((try? input.tableColumns("chat")) ?? [])
        let chatStyleExpr = chatCols.contains("style") ? "style" : "0"
        let chatDisplayExpr = chatCols.contains("display_name") ? "display_name" : "NULL"
        let chatIdentExpr = chatCols.contains("chat_identifier") ? "chat_identifier" : "NULL"
        let chatGuidExpr = chatCols.contains("guid") ? "guid" : "NULL"
        if let cStmt = try? input.prepare("SELECT ROWID, \(chatGuidExpr), \(chatIdentExpr), \(chatDisplayExpr), \(chatStyleExpr) FROM chat") {
            defer { sqlite3_finalize(cStmt) }
            while try input.step(cStmt) {
                let cid = sqlite3_column_int64(cStmt, 0)
                let guid = readText(cStmt, 1)
                let ident = readText(cStmt, 2)
                let dname = readText(cStmt, 3)
                let style = sqlite3_column_int64(cStmt, 4)
                // Apple Messages chat.style == 43 is a group chat (45 is 1:1 DM); fallback to `;+;` in guid.
                let isGroup = (style == 43) || (guid?.contains(";+;") == true)
                chatsByID[cid] = ChatInfo(guid: guid, identifier: ident, displayName: dname, isGroup: isGroup)
            }
        }
        input.armDeadline()

        let guidExpr = msgCols.contains("guid") ? "m.guid" : "NULL"
        let serviceExpr = msgCols.contains("service") ? "m.service" : "NULL"
        let handleExpr = msgCols.contains("handle_id") ? "COALESCE(m.handle_id, 0)" : "0"
        let textExpr = msgCols.contains("text") ? "m.text" : "NULL"
        let attrBodyExpr = msgCols.contains("attributedBody") ? "m.attributedBody" : "NULL"
        let cacheAttExpr = msgCols.contains("cache_has_attachments") ? "COALESCE(m.cache_has_attachments, 0)" : "0"
        let isAudioExpr = msgCols.contains("is_audio_message") ? "COALESCE(m.is_audio_message, 0)" : "0"
        let assocTypeExpr = msgCols.contains("associated_message_type") ? "COALESCE(m.associated_message_type, 0)" : "0"
        let replyGuidExpr = msgCols.contains("thread_originator_guid") ? "m.thread_originator_guid" : "NULL"

        let selectSQL = """
            SELECT m.ROWID, \(guidExpr), m.date, COALESCE(m.is_from_me, 0),
                   \(serviceExpr), \(handleExpr), \(textExpr), \(attrBodyExpr),
                   \(cacheAttExpr), \(assocTypeExpr), \(replyGuidExpr), \(isAudioExpr)
            FROM message m
            WHERE m.ROWID > ?
            ORDER BY m.ROWID ASC
            LIMIT ?
            """
        let msgStmt = try input.prepare(selectSQL)
        defer { sqlite3_finalize(msgStmt) }

        let tablesInSource = Set((try? input.strings("SELECT name FROM sqlite_master WHERE type='table'")) ?? [])
        let hasChatJoin = tablesInSource.contains("chat_message_join")
        let hasAttJoin = tablesInSource.contains("message_attachment_join")
        let hasAttTable = tablesInSource.contains("attachment")
        let chatJoinStmt: OpaquePointer? = hasChatJoin
            ? (try? input.prepare("SELECT message_id, chat_id FROM chat_message_join WHERE message_id BETWEEN ? AND ?"))
            : nil
        defer { if let s = chatJoinStmt { sqlite3_finalize(s) } }

        let attJoinStmt: OpaquePointer? = hasAttJoin
            ? (try? input.prepare("SELECT message_id, COUNT(*) FROM message_attachment_join WHERE message_id BETWEEN ? AND ? GROUP BY message_id"))
            : nil
        defer { if let s = attJoinStmt { sqlite3_finalize(s) } }

        var attDetailStmt: OpaquePointer? = nil
        if hasAttJoin && hasAttTable {
            let attCols = Set((try? input.tableColumns("attachment")) ?? [])
            let aGuid = attCols.contains("guid") ? "a.guid" : "NULL"
            let aFile = attCols.contains("filename") ? "a.filename" : "NULL"
            let aName = attCols.contains("transfer_name") ? "a.transfer_name" : "NULL"
            let aMime = attCols.contains("mime_type") ? "a.mime_type" : "NULL"
            let aUti = attCols.contains("uti") ? "a.uti" : "NULL"
            let aBytes = attCols.contains("total_bytes") ? "COALESCE(a.total_bytes, 0)" : "0"
            let aOut = attCols.contains("is_outgoing") ? "COALESCE(a.is_outgoing, 0)" : "0"
            attDetailStmt = try? input.prepare("""
                SELECT j.message_id, a.ROWID, \(aGuid), \(aFile), \(aName), \(aMime), \(aUti), \(aBytes), \(aOut)
                FROM message_attachment_join j
                JOIN attachment a ON a.ROWID = j.attachment_id
                WHERE j.message_id BETWEEN ? AND ?
                """)
        }
        defer { if let s = attDetailStmt { sqlite3_finalize(s) } }

        let upsertMsg = try output.prepare("""
            INSERT INTO imessage_messages(
                source_rowid, guid, ts_ms, is_from_me, service, handle_id,
                chat_guid, chat_identifier, chat_display_name, is_group_chat,
                text, text_chars, has_attachments, attachment_count, is_audio_message,
                associated_message_type, reply_to_guid, first_imported_ms, updated_ms
            ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(source_rowid) DO UPDATE SET
                guid=excluded.guid,
                ts_ms=excluded.ts_ms,
                is_from_me=excluded.is_from_me,
                service=excluded.service,
                handle_id=excluded.handle_id,
                text=excluded.text,
                text_chars=excluded.text_chars,
                chat_guid=excluded.chat_guid,
                chat_identifier=excluded.chat_identifier,
                chat_display_name=excluded.chat_display_name,
                is_group_chat=excluded.is_group_chat,
                has_attachments=excluded.has_attachments,
                attachment_count=excluded.attachment_count,
                is_audio_message=excluded.is_audio_message,
                associated_message_type=excluded.associated_message_type,
                reply_to_guid=excluded.reply_to_guid,
                updated_ms=excluded.updated_ms
            WHERE COALESCE(imessage_messages.guid, '') <> COALESCE(excluded.guid, '')
               OR imessage_messages.ts_ms <> excluded.ts_ms
               OR imessage_messages.is_from_me <> excluded.is_from_me
               OR COALESCE(imessage_messages.service, '') <> COALESCE(excluded.service, '')
               OR COALESCE(imessage_messages.handle_id, '') <> COALESCE(excluded.handle_id, '')
               OR COALESCE(imessage_messages.text, '') <> COALESCE(excluded.text, '')
               OR COALESCE(imessage_messages.chat_guid, '') <> COALESCE(excluded.chat_guid, '')
               OR COALESCE(imessage_messages.chat_identifier, '') <> COALESCE(excluded.chat_identifier, '')
               OR COALESCE(imessage_messages.chat_display_name, '') <> COALESCE(excluded.chat_display_name, '')
               OR imessage_messages.is_group_chat <> excluded.is_group_chat
               OR imessage_messages.has_attachments <> excluded.has_attachments
               OR imessage_messages.attachment_count <> excluded.attachment_count
               OR imessage_messages.is_audio_message <> excluded.is_audio_message
               OR imessage_messages.associated_message_type <> excluded.associated_message_type
               OR COALESCE(imessage_messages.reply_to_guid, '') <> COALESCE(excluded.reply_to_guid, '')
            """)
        defer { sqlite3_finalize(upsertMsg) }

        let deleteStaleAtts = try output.prepare("DELETE FROM imessage_attachments WHERE message_rowid=?")
        defer { sqlite3_finalize(deleteStaleAtts) }

        let upsertAtt = try output.prepare("""
            INSERT INTO imessage_attachments(
                attachment_rowid, message_rowid, guid, filename, transfer_name,
                mime_type, uti, total_bytes, is_outgoing, is_audio, exists_locally
            ) VALUES(?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(message_rowid, attachment_rowid) DO UPDATE SET
                filename=excluded.filename,
                transfer_name=excluded.transfer_name,
                mime_type=excluded.mime_type,
                uti=excluded.uti,
                total_bytes=excluded.total_bytes,
                is_audio=excluded.is_audio,
                exists_locally=excluded.exists_locally
            """)
        defer { sqlite3_finalize(upsertAtt) }

        let metaStmt = try output.prepare(
            "INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value"
        )
        defer { sqlite3_finalize(metaStmt) }
        func setMeta(_ key: String, _ value: String) throws {
            sqlite3_reset(metaStmt); sqlite3_clear_bindings(metaStmt)
            try output.bind(metaStmt, [key, value]); _ = try output.step(metaStmt)
        }

        let effectiveBatchSize = max(1, batchSize)
        let effectiveMaxRows = max(effectiveBatchSize, maxRowsPerSync)
        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)

        var currentCursor = cursorRowID
        var totalScanned = 0
        var totalInserted = 0
        var batches = 0
        var hasMore = false

        struct RawRow {
            let rowID: Int64
            let guid: String?
            let tsMS: Int64
            let isFromMe: Int64
            let service: String?
            let handleKey: Int64
            let text: String?
            let cacheHasAtt: Int64
            let isAudioMessage: Int64
            let assocType: Int64
            let replyGuid: String?
        }

        struct RawAttachment {
            let attRowID: Int64
            let messageRowID: Int64
            let guid: String?
            let filename: String?
            let transferName: String?
            let mimeType: String?
            let uti: String?
            let totalBytes: Int64
            let isOutgoing: Int64
        }

        while totalScanned < effectiveMaxRows {
            if batches > 0 && deadline.remainingSeconds < 0.25 {
                hasMore = true
                break
            }
            let batchLimit = min(effectiveBatchSize, effectiveMaxRows - totalScanned)
            sqlite3_reset(msgStmt); sqlite3_clear_bindings(msgStmt)
            try input.bind(msgStmt, [currentCursor, batchLimit])

            var batchRows: [RawRow] = []
            batchRows.reserveCapacity(min(batchLimit, 2048))
            var rawFetched = 0
            var batchMinRowID: Int64 = Int64.max
            var batchMaxRowID: Int64 = currentCursor
            var firstTailZeroRowID: Int64?
            var hitDeadlineMidBatch = false

            while true {
                if rawFetched > 0 && (rawFetched % 128 == 0) && deadline.remainingSeconds < 0.25 {
                    hitDeadlineMidBatch = true
                    break
                }
                let hasRow: Bool
                do {
                    hasRow = try input.step(msgStmt)
                } catch is DeadlineInterruptedError {
                    hitDeadlineMidBatch = true
                    break
                }
                guard hasRow else { break }
                rawFetched += 1

                let rowID = sqlite3_column_int64(msgStmt, 0)
                let rawDate = sqlite3_column_int64(msgStmt, 2)
                guard let tsMS = appleMessageDateToEpochMS(rawDate) else {
                    // Hold committed cursor before any zero-date row near the live tail so imagent
                    // in-flight writes are retried, WITHOUT blocking valid later rows in this batch!
                    if rowID > maxLiveRowID - 20 {
                        if firstTailZeroRowID == nil { firstTailZeroRowID = rowID }
                    } else if firstTailZeroRowID == nil, rowID > batchMaxRowID {
                        batchMaxRowID = rowID
                    }
                    continue
                }
                if rowID < batchMinRowID { batchMinRowID = rowID }
                if firstTailZeroRowID == nil, rowID > batchMaxRowID { batchMaxRowID = rowID }

                let guid = readText(msgStmt, 1)
                let isFromMe = sqlite3_column_int64(msgStmt, 3) != 0 ? Int64(1) : Int64(0)
                let service = readText(msgStmt, 4)
                let handleKey = sqlite3_column_int64(msgStmt, 5)

                var resolvedText = cleanMessageText(readText(msgStmt, 6))
                if resolvedText == nil, let blob = readBlob(msgStmt, 7) {
                    resolvedText = decodeAttributedBody(blob)
                }
                let cacheHasAtt = sqlite3_column_int64(msgStmt, 8) != 0 ? Int64(1) : Int64(0)
                let assocType = sqlite3_column_int64(msgStmt, 9)
                let replyGuid = readText(msgStmt, 10)
                let isAudioMsg = sqlite3_column_int64(msgStmt, 11) != 0 ? Int64(1) : Int64(0)

                batchRows.append(RawRow(
                    rowID: rowID,
                    guid: guid,
                    tsMS: tsMS,
                    isFromMe: isFromMe,
                    service: service,
                    handleKey: handleKey,
                    text: resolvedText,
                    cacheHasAtt: cacheHasAtt,
                    isAudioMessage: isAudioMsg,
                    assocType: assocType,
                    replyGuid: replyGuid
                ))
            }

            if rawFetched == 0 {
                hasMore = hitDeadlineMidBatch
                break
            }

            // O(batch) join resolution scoped strictly to [batchMinRowID, batchMaxRowID].
            // Disarm deadline progress handler so bounded per-batch joins NEVER silently truncate!
            sqlite3_progress_handler(input.db, 0, nil, nil)
            defer { input.armDeadline() }
            var msgToChat: [Int64: ChatInfo] = [:]
            if let s = chatJoinStmt, batchMinRowID <= batchMaxRowID {
                sqlite3_reset(s); sqlite3_clear_bindings(s)
                try input.bind(s, [batchMinRowID, batchMaxRowID])
                while try input.step(s) {
                    let mid = sqlite3_column_int64(s, 0)
                    let cid = sqlite3_column_int64(s, 1)
                    if msgToChat[mid] == nil, let info = chatsByID[cid] {
                        msgToChat[mid] = info
                    }
                }
            }

            var msgAttCounts: [Int64: Int64] = [:]
            var batchAttachments: [RawAttachment] = []
            var audioMessageIDs: Set<Int64> = []
            if let s = attDetailStmt, batchMinRowID <= batchMaxRowID {
                sqlite3_reset(s); sqlite3_clear_bindings(s)
                try input.bind(s, [batchMinRowID, batchMaxRowID])
                while try input.step(s) {
                    let mid = sqlite3_column_int64(s, 0)
                    let aid = sqlite3_column_int64(s, 1)
                    let aguid = readText(s, 2)
                    let afile = readText(s, 3)
                    let aname = readText(s, 4)
                    let amime = readText(s, 5)
                    let auti = readText(s, 6)
                    let abytes = sqlite3_column_int64(s, 7)
                    let aout = sqlite3_column_int64(s, 8) != 0 ? Int64(1) : Int64(0)
                    msgAttCounts[mid, default: 0] += 1
                    if isAudioAttachment(mimeType: amime, uti: auti, filename: afile, transferName: aname) {
                        audioMessageIDs.insert(mid)
                    }
                    batchAttachments.append(RawAttachment(
                        attRowID: aid,
                        messageRowID: mid,
                        guid: aguid,
                        filename: afile,
                        transferName: aname,
                        mimeType: amime,
                        uti: auti,
                        totalBytes: abytes,
                        isOutgoing: aout
                    ))
                }
            } else if let s = attJoinStmt, batchMinRowID <= batchMaxRowID {
                sqlite3_reset(s); sqlite3_clear_bindings(s)
                try input.bind(s, [batchMinRowID, batchMaxRowID])
                while try input.step(s) {
                    let mid = sqlite3_column_int64(s, 0)
                    let cnt = sqlite3_column_int64(s, 1)
                    msgAttCounts[mid] = cnt
                }
            }
            input.armDeadline()

            // Write batch cleanly without risking mid-COMMIT SQLITE_INTERRUPT.
            sqlite3_progress_handler(output.db, 0, nil, nil)
            try output.exec("BEGIN IMMEDIATE")
            do {
                var audioMsgFlags: [Int64: Bool] = [:]
                for r in batchRows {
                    let handleText = handlesByID[r.handleKey]
                    let chat = msgToChat[r.rowID]
                    let attCount = msgAttCounts[r.rowID] ?? (r.cacheHasAtt != 0 ? 1 : 0)
                    let hasAtt: Int64 = (r.cacheHasAtt != 0 || attCount > 0) ? 1 : 0
                    let isAudio: Int64 = (r.isAudioMessage != 0 || audioMessageIDs.contains(r.rowID)) ? 1 : 0
                    if isAudio != 0 { audioMsgFlags[r.rowID] = true }
                    let textChars = Int64(r.text?.count ?? 0)
                    sqlite3_reset(upsertMsg); sqlite3_clear_bindings(upsertMsg)
                    try output.bind(upsertMsg, [
                        r.rowID,
                        r.guid,
                        r.tsMS,
                        r.isFromMe,
                        r.service,
                        handleText,
                        chat?.guid,
                        chat?.identifier,
                        chat?.displayName,
                        (chat?.isGroup == true) ? Int64(1) : Int64(0),
                        r.text,
                        textChars,
                        hasAtt,
                        attCount,
                        isAudio,
                        r.assocType,
                        r.replyGuid,
                        nowMS,
                        nowMS,
                    ])
                    _ = try output.step(upsertMsg)
                    let ch = Int(sqlite3_changes(output.db))
                    if ch > 0 { totalInserted += ch }
                }
                let importedRowIDs = Set(batchRows.map(\.rowID))
                if sourceReplaced {
                    // Clear stale attachments for any reused message_rowid before re-inserting current links.
                    for rid in importedRowIDs {
                        sqlite3_reset(deleteStaleAtts); sqlite3_clear_bindings(deleteStaleAtts)
                        try output.bind(deleteStaleAtts, [rid])
                        _ = try output.step(deleteStaleAtts)
                    }
                }
                for a in batchAttachments where importedRowIDs.contains(a.messageRowID) {
                    let isAudioAtt: Int64 = isAudioAttachment(
                        mimeType: a.mimeType,
                        uti: a.uti,
                        filename: a.filename,
                        transferName: a.transferName,
                        messageIsAudio: audioMsgFlags[a.messageRowID] == true
                    ) ? 1 : 0
                    let localExists = attachmentExistsLocally(a.filename)
                    sqlite3_reset(upsertAtt); sqlite3_clear_bindings(upsertAtt)
                    try output.bind(upsertAtt, [
                        a.attRowID,
                        a.messageRowID,
                        a.guid,
                        a.filename,
                        a.transferName,
                        a.mimeType,
                        a.uti,
                        a.totalBytes,
                        a.isOutgoing,
                        isAudioAtt,
                        localExists,
                    ])
                    _ = try output.step(upsertAtt)
                }
                totalScanned += rawFetched
                if let holdAt = firstTailZeroRowID {
                    currentCursor = max(currentCursor, holdAt - 1)
                } else {
                    currentCursor = max(currentCursor, batchMaxRowID)
                }
                batches += 1
                try setMeta("last_imported_rowid", String(currentCursor))
                if let liveFirstGUID { try setMeta("source_first_guid", liveFirstGUID) }
                if !hitDeadlineMidBatch && rawFetched < batchLimit {
                    try setMeta("v3_attachments_backfilled", "1")
                }
                try setMeta("last_success_ms", String(nowMS))
                try setMeta("last_scanned_rows", String(totalScanned))
                try setMeta("last_inserted_rows", String(totalInserted))
                try output.exec("COMMIT")
            } catch {
                try? output.exec("ROLLBACK")
                throw error
            }

            if hitDeadlineMidBatch {
                hasMore = true
                break
            }
            if rawFetched < batchLimit {
                hasMore = false
                break
            }
            if totalScanned >= effectiveMaxRows {
                sqlite3_reset(msgStmt); sqlite3_clear_bindings(msgStmt)
                try input.bind(msgStmt, [currentCursor, 1])
                hasMore = ((try? input.step(msgStmt)) == true)
                break
            }
        }

        let totalArchived = Int((try? output.integer("SELECT count(*) FROM imessage_messages")) ?? 0)
        return Report(
            status: "imported",
            scanned: totalScanned,
            inserted: totalInserted,
            totalArchived: totalArchived,
            batches: batches,
            hasMore: hasMore,
            lastRowID: currentCursor,
            elapsedMS: elapsed()
        )
    }

    // MARK: - SQLite Plumbing

    private static func readText(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL,
              let ptr = sqlite3_column_text(statement, column) else { return nil }
        let len = Int(sqlite3_column_bytes(statement, column))
        guard len > 0 else { return nil }
        return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
    }

    private static func readBlob(_ statement: OpaquePointer, _ column: Int32) -> Data? {
        guard sqlite3_column_type(statement, column) == SQLITE_BLOB,
              let ptr = sqlite3_column_blob(statement, column) else { return nil }
        let len = Int(sqlite3_column_bytes(statement, column))
        guard len > 0 else { return nil }
        return Data(bytes: ptr, count: len)
    }

    private struct PermissionDeniedError: Error {}
    private struct DeadlineInterruptedError: Error {}

    private final class Deadline {
        let end: UInt64
        init(started: UInt64, seconds: TimeInterval) {
            end = started &+ UInt64(max(0.05, seconds) * 1_000_000_000)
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
            var result = sqlite3_open_v2(path.path, &db, flags, nil)
            if readOnly && result == SQLITE_CANTOPEN && !deadline.expired {
                sqlite3_close(db); db = nil
                Thread.sleep(forTimeInterval: 0.25)
                result = sqlite3_open_v2(path.path, &db, flags, nil)
            }
            guard result == SQLITE_OK else {
                let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
                sqlite3_close(db); db = nil
                if readOnly && (result == SQLITE_PERM || result == SQLITE_AUTH || result == SQLITE_CANTOPEN) {
                    throw PermissionDeniedError()
                }
                throw StorageError("iMessage database: \(message) (\(result))")
            }
            sqlite3_busy_timeout(db, 200)
            armDeadline()
        }
        func armDeadline() {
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
                throw StorageError("iMessage database: \(String(cString: sqlite3_errmsg(db))) (\(code))")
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
                if let text = value as? String {
                    // Bind explicit UTF-8 byte length so embedded NUL bytes never truncate stored text.
                    let utf8 = Array(text.utf8)
                    result = utf8.withUnsafeBytes { buf in
                        let ptr = buf.baseAddress?.assumingMemoryBound(to: CChar.self)
                        return sqlite3_bind_text(statement, index, ptr, Int32(utf8.count), transient)
                    }
                }
                else if let num = value as? Int64 { result = sqlite3_bind_int64(statement, index, num) }
                else if let num = value as? Int { result = sqlite3_bind_int64(statement, index, Int64(num)) }
                else if let num = value as? Double { result = sqlite3_bind_double(statement, index, num) }
                else { result = sqlite3_bind_null(statement, index) }
                try check(result)
            }
        }
    }
}
