import XCTest
import CSQLite
import Darwin
@testable import DyadCore

final class IMessageArchiveTests: XCTestCase {
    private var directory: URL!
    private var source: URL!
    private var destination: URL!
    private var live: OpaquePointer?
    private let device = DeviceIdentity(uuid: "test-imessage-device", name: "test-mac")

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("IMessageArchiveTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        source = directory.appendingPathComponent("chat.db")
        destination = directory.appendingPathComponent("messages/imessage.sqlite")
        XCTAssertEqual(sqlite3_open(source.path, &live), SQLITE_OK)

        try exec("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE handle(ROWID INTEGER PRIMARY KEY, id TEXT, service TEXT);
            CREATE TABLE chat(ROWID INTEGER PRIMARY KEY, guid TEXT, chat_identifier TEXT, display_name TEXT, style INTEGER);
            CREATE TABLE message(
                ROWID INTEGER PRIMARY KEY,
                guid TEXT,
                text TEXT,
                attributedBody BLOB,
                handle_id INTEGER,
                service TEXT,
                date INTEGER,
                is_from_me INTEGER,
                cache_has_attachments INTEGER,
                is_audio_message INTEGER DEFAULT 0,
                associated_message_type INTEGER,
                thread_originator_guid TEXT
            );
            CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER, PRIMARY KEY(chat_id, message_id));
            CREATE TABLE message_attachment_join(message_id INTEGER, attachment_id INTEGER, PRIMARY KEY(message_id, attachment_id));
            CREATE TABLE attachment(
                ROWID INTEGER PRIMARY KEY,
                guid TEXT,
                filename TEXT,
                transfer_name TEXT,
                mime_type TEXT,
                uti TEXT,
                total_bytes INTEGER,
                is_outgoing INTEGER
            );

            INSERT INTO handle VALUES(1, '+15551112222', 'iMessage');
            INSERT INTO handle VALUES(2, 'alice@example.com', 'iMessage');
            INSERT INTO chat VALUES(10, 'iMessage;-;+15551112222', '+15551112222', '', 45);
            INSERT INTO chat VALUES(20, 'iMessage;+;chat12345', 'chat12345', 'Founders Group', 43);
            """)
    }

    override func tearDownWithError() throws {
        if let live { sqlite3_close(live); self.live = nil }
        _ = chmod(source.path, 0o644)
        try? FileManager.default.removeItem(at: directory)
    }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(live, sql, nil, nil, nil) == SQLITE_OK else {
            throw StorageError(String(cString: sqlite3_errmsg(live)))
        }
    }

    private func scalarInt(_ sql: String) throws -> Int64 {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(destination.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        return sqlite3_column_int64(stmt, 0)
    }

    private func scalarText(_ sql: String) throws -> String? {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(destination.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        guard let ptr = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: ptr)
    }

    /// Build a synthetic Apple `streamtyped` `attributedBody` blob containing `text`.
    private func makeAttributedBody(_ text: String) -> Data {
        var d = Data([0x04, 0x0B])
        d.append(contentsOf: "streamtyped".utf8)
        d.append(contentsOf: [0x81, 0xE8, 0x03, 0x84, 0x01, 0x40, 0x84, 0x84, 0x84, 0x12])
        d.append(contentsOf: "NSAttributedString".utf8)
        d.append(contentsOf: [0x00, 0x84, 0x84, 0x08])
        d.append(contentsOf: "NSObject".utf8)
        d.append(contentsOf: [0x00, 0x85, 0x92, 0x84, 0x84, 0x84, 0x08])
        d.append(contentsOf: "NSString".utf8)
        d.append(contentsOf: [0x01, 0x94, 0x84, 0x01, 0x2B]) // '+'
        let utf8 = Array(text.utf8)
        if utf8.count < 0x80 {
            d.append(UInt8(utf8.count))
        } else {
            d.append(0x81)
            d.append(UInt8(utf8.count & 0xFF))
            d.append(UInt8((utf8.count >> 8) & 0xFF))
        }
        d.append(contentsOf: utf8)
        d.append(contentsOf: [0x86, 0x84, 0x02, 0x69, 0x49])
        return d
    }

    private func insertMessage(
        rowID: Int64,
        guid: String,
        text: String?,
        attributedBody: Data?,
        handleID: Int64,
        dateNS: Int64,
        isFromMe: Int64,
        chatID: Int64,
        attachments: Int = 0,
        assocType: Int64 = 0,
        replyGuid: String? = nil
    ) throws {
        var stmt: OpaquePointer?
        let sql = "INSERT INTO message(ROWID, guid, text, attributedBody, handle_id, service, date, is_from_me, cache_has_attachments, associated_message_type, thread_originator_guid) VALUES(?,?,?,?,?,'iMessage',?,?,?,?,?)"
        XCTAssertEqual(sqlite3_prepare_v2(live, sql, -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_int64(stmt, 1, rowID)
        sqlite3_bind_text(stmt, 2, guid, -1, transient)
        if let text { sqlite3_bind_text(stmt, 3, text, -1, transient) } else { sqlite3_bind_null(stmt, 3) }
        if let attributedBody {
            _ = attributedBody.withUnsafeBytes { buf in
                sqlite3_bind_blob(stmt, 4, buf.baseAddress, Int32(attributedBody.count), transient)
            }
        } else {
            sqlite3_bind_null(stmt, 4)
        }
        sqlite3_bind_int64(stmt, 5, handleID)
        sqlite3_bind_int64(stmt, 6, dateNS)
        sqlite3_bind_int64(stmt, 7, isFromMe)
        sqlite3_bind_int64(stmt, 8, attachments > 0 ? 1 : 0)
        sqlite3_bind_int64(stmt, 9, assocType)
        if let replyGuid { sqlite3_bind_text(stmt, 10, replyGuid, -1, transient) } else { sqlite3_bind_null(stmt, 10) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)

        try exec("INSERT INTO chat_message_join VALUES(\(chatID), \(rowID));")
        for a in 0..<attachments {
            let aid = rowID * 10 + Int64(a)
            try exec("INSERT INTO attachment VALUES(\(aid), 'att-\(aid)', NULL, 'photo_\(a).jpg', 'image/jpeg', 'public.jpeg', 1234, \(isFromMe));")
            try exec("INSERT INTO message_attachment_join VALUES(\(rowID), \(aid));")
        }
    }

    func testAttributedBodyShortLongUTF8AndDateConversion() {
        let shortBlob = makeAttributedBody("Hey, grab coffee at 3pm? ☕")
        XCTAssertEqual(IMessageArchive.decodeAttributedBody(shortBlob), "Hey, grab coffee at 3pm? ☕")

        let longText = String(repeating: "Testing multi-byte 中文 & emoji 🚀 ", count: 8)
        XCTAssertGreaterThan(longText.utf8.count, 200)
        let longBlob = makeAttributedBody("\u{FFFC}" + longText)
        XCTAssertEqual(IMessageArchive.decodeAttributedBody(longBlob), longText.trimmingCharacters(in: .whitespaces))

        // 2026-12-08 05:00:00 PST == 818_427_600 s since 2001-01-01
        let expectedMS: Int64 = 1_796_734_800_000
        XCTAssertEqual(IMessageArchive.appleMessageDateToEpochMS(818_427_600 * 1_000_000_000), expectedMS)
        XCTAssertEqual(IMessageArchive.appleMessageDateToEpochMS(818_427_600 * 1_000_000), expectedMS)
        XCTAssertEqual(IMessageArchive.appleMessageDateToEpochMS(818_427_600), expectedMS)
        XCTAssertNil(IMessageArchive.appleMessageDateToEpochMS(0))
    }

    func testIncrementalSyncJoinsAttachmentsAndFastNoop() throws {
        let baseNS: Int64 = 818_427_600 * 1_000_000_000
        try insertMessage(rowID: 1, guid: "g1", text: "Hello from text col", attributedBody: nil, handleID: 1, dateNS: baseNS, isFromMe: 0, chatID: 10)
        try insertMessage(rowID: 2, guid: "g2", text: nil, attributedBody: makeAttributedBody("Modern attributedBody message!"), handleID: 1, dateNS: baseNS + 60_000_000_000, isFromMe: 1, chatID: 10, attachments: 2, replyGuid: "g1")
        try insertMessage(rowID: 3, guid: "g3", text: "Group update", attributedBody: nil, handleID: 2, dateNS: baseNS + 120_000_000_000, isFromMe: 0, chatID: 20, assocType: 2000)

        let first = try IMessageArchive.sync(source: source, destination: destination, device: device)
        XCTAssertEqual(first.status, "imported")
        XCTAssertEqual(first.scanned, 3)
        XCTAssertEqual(first.inserted, 3)
        XCTAssertEqual(first.totalArchived, 3)
        XCTAssertFalse(first.hasMore)
        XCTAssertEqual(first.lastRowID, 3)

        XCTAssertEqual(try scalarText("SELECT text FROM imessage_messages WHERE source_rowid=2"), "Modern attributedBody message!")
        XCTAssertEqual(try scalarInt("SELECT attachment_count FROM imessage_messages WHERE source_rowid=2"), 2)
        XCTAssertEqual(try scalarInt("SELECT is_group_chat FROM imessage_messages WHERE source_rowid=3"), 1)
        XCTAssertEqual(try scalarText("SELECT chat_display_name FROM imessage_messages WHERE source_rowid=3"), "Founders Group")
        XCTAssertEqual(try scalarInt("SELECT associated_message_type FROM imessage_messages WHERE source_rowid=3"), 2000)

        // Repeat with no new messages -> fast 0-row no-op!
        let second = try IMessageArchive.sync(source: source, destination: destination, device: device)
        XCTAssertEqual(second.status, "imported")
        XCTAssertEqual(second.scanned, 0)
        XCTAssertEqual(second.inserted, 0)
        XCTAssertEqual(second.totalArchived, 3)

        // Append 1 new message -> scans ONLY ROWID 4!
        try insertMessage(rowID: 4, guid: "g4", text: "Incremental arrival", attributedBody: nil, handleID: 1, dateNS: baseNS + 180_000_000_000, isFromMe: 0, chatID: 10)
        let third = try IMessageArchive.sync(source: source, destination: destination, device: device)
        XCTAssertEqual(third.scanned, 1)
        XCTAssertEqual(third.inserted, 1)
        XCTAssertEqual(third.totalArchived, 4)
        XCTAssertEqual(third.lastRowID, 4)

        let attrs = try FileManager.default.attributesOfItem(atPath: destination.path)
        XCTAssertEqual(((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777, 0o600)
    }

    func testAudioMessagesAndAttachmentLocalExistence() throws {
        let baseNS: Int64 = 818_427_600 * 1_000_000_000
        let audioFile = directory.appendingPathComponent("Audio Message.caf")
        try Data([0x63, 0x61, 0x66, 0x66]).write(to: audioFile)
        let missingAudio = directory.appendingPathComponent("Expired.amr")

        try insertMessage(rowID: 10, guid: "ga1", text: nil, attributedBody: nil, handleID: 1, dateNS: baseNS, isFromMe: 0, chatID: 10)
        try exec("UPDATE message SET is_audio_message = 1, cache_has_attachments = 1 WHERE ROWID = 10;")
        try exec("INSERT INTO attachment VALUES(501, 'att-501', '\(audioFile.path)', 'Audio Message.caf', 'audio/x-caf', 'com.apple.coreaudio-format', 42000, 0);")
        try exec("INSERT INTO message_attachment_join VALUES(10, 501);")

        try insertMessage(rowID: 11, guid: "ga2", text: nil, attributedBody: nil, handleID: 1, dateNS: baseNS + 1_000_000_000, isFromMe: 1, chatID: 10)
        try exec("UPDATE message SET is_audio_message = 1, cache_has_attachments = 1 WHERE ROWID = 11;")
        try exec("INSERT INTO attachment VALUES(502, 'att-502', '\(missingAudio.path)', 'Audio Message.amr', 'audio/amr', 'org.3gpp.adaptive-multi-rate-audio', 19000, 1);")
        try exec("INSERT INTO message_attachment_join VALUES(11, 502);")

        let rep = try IMessageArchive.sync(source: source, destination: destination, device: device)
        XCTAssertEqual(rep.status, "imported")
        XCTAssertEqual(try scalarInt("SELECT is_audio_message FROM imessage_messages WHERE source_rowid=10"), 1)
        XCTAssertEqual(try scalarInt("SELECT is_audio_message FROM imessage_messages WHERE source_rowid=11"), 1)
        XCTAssertEqual(try scalarInt("SELECT is_audio FROM imessage_attachments WHERE attachment_rowid=501"), 1)
        XCTAssertEqual(try scalarInt("SELECT exists_locally FROM imessage_attachments WHERE attachment_rowid=501"), 1)
        XCTAssertEqual(try scalarInt("SELECT is_audio FROM imessage_attachments WHERE attachment_rowid=502"), 1)
        XCTAssertEqual(try scalarInt("SELECT exists_locally FROM imessage_attachments WHERE attachment_rowid=502"), 0)
    }

    func testMissingSourceAndPermissionHandling() throws {
        let missing = try IMessageArchive.sync(
            source: directory.appendingPathComponent("missing.db"),
            destination: destination,
            device: device
        )
        XCTAssertEqual(missing.status, "source_missing")

        if geteuid() != 0 {
            XCTAssertEqual(chmod(source.path, 0o000), 0)
            defer { _ = chmod(source.path, 0o644) }
            let denied = try IMessageArchive.sync(source: source, destination: destination, device: device)
            XCTAssertEqual(denied.status, "full_disk_access_required")
        }
    }
}
