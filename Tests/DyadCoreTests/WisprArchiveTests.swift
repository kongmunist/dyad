import XCTest
import CSQLite
@testable import DyadCore

final class WisprArchiveTests: XCTestCase {
    private var directory: URL!
    private var source: URL!
    private var destination: URL!
    private var live: OpaquePointer?
    private let device = DeviceIdentity(uuid: "test-device", name: "test-mac")
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        source = directory.appendingPathComponent("flow.sqlite")
        destination = directory.appendingPathComponent("wispr/history.sqlite")
        XCTAssertEqual(sqlite3_open(source.path, &live), SQLITE_OK)
        try exec("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE History(transcriptEntityId TEXT PRIMARY KEY, timestamp TEXT,
                asrText TEXT, formattedText TEXT, editedText TEXT, numWords INTEGER,
                duration REAL, speechDuration REAL, timezoneOffsetMinutes INTEGER,
                audio BLOB, screenshot BLOB, textboxContents TEXT);
            INSERT INTO History VALUES('one','2026-01-01 00:00:00.125 +00:00',
                'hello world','Hello world.',NULL,2,1.75,1.5,420,
                zeroblob(2000000),zeroblob(1000000),'unrelated context');
            """)
    }
    override func tearDownWithError() throws {
        sqlite3_close(live); live = nil
        try FileManager.default.removeItem(at: directory)
    }
    private func exec(_ sql: String) throws {
        guard sqlite3_exec(live, sql, nil, nil, nil) == SQLITE_OK else {
            throw StorageError(String(cString: sqlite3_errmsg(live)))
        }
    }
    private func sync(budget: TimeInterval = 10) throws -> WisprImportReport {
        try WisprArchive.sync(source: source, destination: destination, device: device, timeBudget: budget)
    }
    private func scalar(_ sql: String) throws -> Int64 {
        var db: OpaquePointer?, statement: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(destination.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        return sqlite3_column_int64(statement, 0)
    }
    func testLiveWALImportIsCompactAndExcludesAudioAndSurroundingContext() throws {
        let before = try Data(contentsOf: source)
        let result = try sync()
        XCTAssertEqual(result.scanned, 1); XCTAssertEqual(result.changed, 1)
        XCTAssertEqual(try Data(contentsOf: source), before, "source database is never rewritten")
        XCTAssertEqual(try scalar("SELECT epoch_ms FROM history"), 1767225600125)
        XCTAssertEqual(try scalar("SELECT count(*) FROM history WHERE num_words=2 AND duration_s=1.75 AND speech_duration_s=1.5"), 1)
        XCTAssertEqual(try scalar("SELECT count(*) FROM history WHERE json_extract(payload,'$.asrText')='hello world' AND json_extract(payload,'$.formattedText')='Hello world.'"), 1)
        XCTAssertEqual(try scalar("SELECT count(*) FROM history WHERE json_type(payload,'$.audio') IS NULL AND json_type(payload,'$.screenshot') IS NULL AND json_type(payload,'$.textboxContents') IS NULL"), 1)
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        XCTAssertLessThan((attributes[.size] as! NSNumber).intValue, 100_000)
        XCTAssertEqual((attributes[.posixPermissions] as! NSNumber).intValue & 0o777, 0o600)
    }
    func testRepeatImportsDoNotDuplicateRowsAndOldEditsAreRefreshed() throws {
        _ = try sync()
        XCTAssertEqual(try sync().changed, 0)
        try exec("UPDATE History SET asrText='hello revised world',numWords=3,duration=2.5 WHERE transcriptEntityId='one'")
        XCTAssertEqual(try sync().changed, 1)
        XCTAssertEqual(try scalar("SELECT count(*) FROM history"), 1)
        XCTAssertEqual(try scalar("SELECT count(*) FROM history WHERE num_words=3 AND duration_s=2.5 AND json_extract(payload,'$.asrText')='hello revised world'"), 1)
        XCTAssertEqual(try sync().changed, 0)
    }
    func testPendingDictationUpdatesAndSourceDeletionNeverRemovesArchive() throws {
        try exec("INSERT INTO History(transcriptEntityId,timestamp) VALUES('pending','2026-01-01T01:00:00Z')")
        XCTAssertEqual(try sync().changed, 2)
        try exec("UPDATE History SET numWords=5,duration=2,asrText='a completed pending dictation now' WHERE transcriptEntityId='pending'; DELETE FROM History WHERE transcriptEntityId='one'")
        XCTAssertEqual(try sync().changed, 1)
        XCTAssertEqual(try scalar("SELECT count(*) FROM history"), 2)
        XCTAssertEqual(try scalar("SELECT count(*) FROM history WHERE transcript_id='pending' AND num_words=5 AND epoch_ms=1767229200000"), 1)
    }
    func testUnchangedRowsBeforeTimestampEditDoNotHideDerivedColumnUpdates() throws {
        _ = try sync()
        try exec("INSERT INTO History(transcriptEntityId,timestamp,asrText,numWords) VALUES('two','2026-01-01T01:00:00Z','second entry',2)")
        let added = try sync()
        XCTAssertEqual(added.scanned, 2); XCTAssertEqual(added.changed, 1)
        try exec("UPDATE History SET timestamp='2026-01-02T01:00:00Z',numWords=3 WHERE transcriptEntityId='two'")
        let edited = try sync()
        XCTAssertEqual(edited.scanned, 2); XCTAssertEqual(edited.changed, 1)
        XCTAssertEqual(try scalar("SELECT epoch_ms FROM history WHERE transcript_id='two'"), 1767315600000)
        XCTAssertEqual(try scalar("SELECT num_words FROM history WHERE transcript_id='two'"), 3)
        // After cursor advances to 2026-01-02T01:00:00Z, incremental sync only scans the recent tail (row 'two').
        let repeated = try sync()
        XCTAssertEqual(repeated.scanned, 1); XCTAssertEqual(repeated.changed, 0)
    }
    func testInvalidRowRollsBackTheWholeImport() throws {
        _ = try sync()
        try exec("UPDATE History SET numWords=999; INSERT INTO History(transcriptEntityId,timestamp) VALUES(NULL,'2026-01-01T02:00:00Z')")
        XCTAssertThrowsError(try sync())
        XCTAssertEqual(try scalar("SELECT num_words FROM history WHERE transcript_id='one'"), 2)
        XCTAssertEqual(try scalar("SELECT count(*) FROM history"), 1)
    }
    func testDeadlineAndWrongDeviceKeepPreviouslyImportedRows() throws {
        _ = try sync()
        try exec("UPDATE History SET numWords=999")
        XCTAssertThrowsError(try sync(budget: 0))
        XCTAssertThrowsError(try WisprArchive.sync(source: source, destination: destination,
            device: DeviceIdentity(uuid: "another-device", name: "other")))
        XCTAssertEqual(try scalar("SELECT num_words FROM history"), 2)
    }
    func testMissingSourceIsSkippedAndMissingOptionalColumnsAreAccepted() throws {
        let absent = directory.appendingPathComponent("absent.sqlite")
        let result = try WisprArchive.sync(source: absent, destination: destination, device: device)
        XCTAssertEqual(result.status, "source_missing")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        try exec("ALTER TABLE History DROP COLUMN speechDuration")
        XCTAssertEqual(try sync().changed, 1)
        XCTAssertEqual(try scalar("SELECT count(*) FROM history WHERE speech_duration_s IS NULL"), 1)
    }
    func testTwoPhasePreBlobScanUpdatesOldTextEditsAndRecentPostBlobEdits() throws {
        // Mirror production Wispr Flow layout where audio BLOB precedes numWords/status columns.
        let blobSource = directory.appendingPathComponent("flow_blob_order.sqlite")
        let blobDest = directory.appendingPathComponent("wispr/blob_order.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(blobSource.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        func run(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw StorageError(String(cString: sqlite3_errmsg(db)))
            }
        }
        let recentISO = ISO8601DateFormatter().string(from: Date())
        try run("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE History(
                transcriptEntityId TEXT PRIMARY KEY,
                asrText TEXT, formattedText TEXT, editedText TEXT,
                timestamp TEXT, audio BLOB, numWords INTEGER, status TEXT
            );
            INSERT INTO History VALUES('old-1','old text','Old text.',NULL,'2025-01-01 00:00:00.000 +00:00',zeroblob(1000000),2,'ok');
            INSERT INTO History VALUES('recent-1','recent text','Recent text.',NULL,'\(recentISO)',zeroblob(1000000),2,'pending');
            """)
        let first = try WisprArchive.sync(source: blobSource, destination: blobDest, device: device)
        XCTAssertEqual(first.scanned, 2); XCTAssertEqual(first.changed, 2)
        // Default incremental sync skips old 2025 row and only scans the recent tail (1 row).
        let incremental = try WisprArchive.sync(source: blobSource, destination: blobDest, device: device)
        XCTAssertEqual(incremental.scanned, 1); XCTAssertEqual(incremental.changed, 0)
        // Full-scan mode exercises the two-phase pre-BLOB scan across all rows.
        let secondFull = try WisprArchive.sync(source: blobSource, destination: blobDest, device: device, fullScan: true)
        XCTAssertEqual(secondFull.scanned, 2); XCTAssertEqual(secondFull.changed, 0)
        // Editing old pre-BLOB text AND recent post-BLOB status: incremental picks up recent edit fast;
        // fullScan picks up historical edits too.
        try run("UPDATE History SET asrText='old revised', numWords=3 WHERE transcriptEntityId='old-1'")
        try run("UPDATE History SET status='finalized', numWords=5 WHERE transcriptEntityId='recent-1'")
        let thirdInc = try WisprArchive.sync(source: blobSource, destination: blobDest, device: device)
        XCTAssertEqual(thirdInc.scanned, 1); XCTAssertEqual(thirdInc.changed, 1)
        let thirdFull = try WisprArchive.sync(source: blobSource, destination: blobDest, device: device, fullScan: true)
        XCTAssertEqual(thirdFull.scanned, 2); XCTAssertEqual(thirdFull.changed, 1)
    }
    func testIncrementalCursorBootstrapsFromExistingArchiveAndTracksNewRowsOnly() throws {
        // Insert a newer row 10 days after 'one', then sync once.
        try exec("INSERT INTO History(transcriptEntityId,timestamp,asrText,numWords) VALUES('day10','2026-01-11 12:00:00.000 +00:00','day ten',2)")
        let initial = try sync()
        XCTAssertEqual(initial.scanned, 2); XCTAssertEqual(initial.changed, 2)

        // Simulate a legacy archive that has rows in `history` but no `last_imported_timestamp` meta key yet.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(destination.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "DELETE FROM meta WHERE key='last_imported_timestamp'", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        // Add a new row on day 11 -> incremental sync bootstraps cursor from MAX(source_timestamp) and skips day 0!
        try exec("INSERT INTO History(transcriptEntityId,timestamp,asrText,numWords) VALUES('day11','2026-01-12 09:00:00.000 +00:00','day eleven',2)")
        let next = try sync()
        XCTAssertEqual(next.scanned, 2, "Should scan day10 (within 1h lookback) + day11, skipping old row 'one'")
        XCTAssertEqual(next.changed, 1)
        XCTAssertEqual(try scalar("SELECT count(*) FROM history"), 3)
        XCTAssertEqual(try scalar("SELECT count(*) FROM meta WHERE key='last_imported_timestamp' AND value='2026-01-12 09:00:00.000 +00:00'"), 1)
        XCTAssertEqual(try scalar("SELECT count(*) FROM meta WHERE key='last_sync_mode' AND value='incremental'"), 1)
    }
}
