import XCTest
import CSQLite
import Darwin
@testable import DyadCore

final class ScreenTimeArchiveTests: XCTestCase {
    private var directory: URL!
    private var source: URL!
    private var destination: URL!
    private var live: OpaquePointer?
    private let device = DeviceIdentity(uuid: "test-device", name: "test-mac")

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ScreenTimeTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        source = directory.appendingPathComponent("knowledgeC.db")
        destination = directory.appendingPathComponent("phone/screentime.sqlite")
        XCTAssertEqual(sqlite3_open(source.path, &live), SQLITE_OK)
        // CoreData epoch: 2026-12-08T10:00:00Z = Unix 1796724000 -> CoreData 1796724000 - 978307200 = 818416800
        try exec("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE ZSOURCE(
                Z_PK INTEGER PRIMARY KEY,
                ZSOURCEID VARCHAR,
                ZBUNDLEID VARCHAR,
                ZDEVICEID VARCHAR
            );
            CREATE TABLE ZSYNCPEER(
                Z_PK INTEGER PRIMARY KEY,
                ZDEVICEID VARCHAR,
                ZMODEL VARCHAR
            );
            CREATE TABLE ZOBJECT(
                Z_PK INTEGER PRIMARY KEY,
                ZSTREAMNAME VARCHAR,
                ZVALUESTRING VARCHAR,
                ZSTARTDATE TIMESTAMP,
                ZENDDATE TIMESTAMP,
                ZCREATIONDATE TIMESTAMP,
                ZSECONDSFROMGMT INTEGER,
                ZSOURCE INTEGER
            );
            INSERT INTO ZSYNCPEER VALUES(1, 'IPHONE-UUID-1', 'iPhone17,1');
            INSERT INTO ZSOURCE VALUES(1, 'com.apple.frontboard.systemappservices', 'com.burbn.instagram', 'IPHONE-UUID-1');
            INSERT INTO ZSOURCE VALUES(2, 'com.apple.SpringBoard', 'com.apple.MobileSMS', 'IPHONE-UUID-1');
            INSERT INTO ZSOURCE VALUES(3, 'com.apple.LaunchServices', 'com.mitchellh.ghostty', NULL);

            -- 1: iPhone Instagram session (120s)
            INSERT INTO ZOBJECT VALUES(10, '/app/usage', 'com.burbn.instagram', 818416800.0, 818416920.0, 818416925.0, -28800, 1);
            -- 2: Local Mac Ghostty session (300s)
            INSERT INTO ZOBJECT VALUES(11, '/app/usage', 'com.mitchellh.ghostty', 818417000.0, 818417300.0, 818417301.0, -28800, 3);
            -- 3: Non-app-usage stream (must be ignored!)
            INSERT INTO ZOBJECT VALUES(12, '/device/isLocked', 'locked', 818417300.0, 818417400.0, 818417401.0, -28800, 1);
            """)
    }

    override func tearDownWithError() throws {
        if let live { sqlite3_close(live); self.live = nil }
        // Restore permissions if a test chmod'd a file to 0o000 before cleanup.
        _ = chmod(source.path, 0o644)
        try? FileManager.default.removeItem(at: directory)
    }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(live, sql, nil, nil, nil) == SQLITE_OK else {
            throw StorageError(String(cString: sqlite3_errmsg(live)))
        }
    }

    private func scalar(_ sql: String) throws -> Int64 {
        var db: OpaquePointer?, stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(destination.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt); sqlite3_close(db) }
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        return sqlite3_column_int64(stmt, 0)
    }

    func testCoreDataEpochConversionAndRemoteVsLocalImport() throws {
        XCTAssertEqual(ScreenTimeArchive.coreDataSecondsToEpochMS(818_416_800.0), 1_796_724_000_000)
        XCTAssertTrue(ScreenTimeArchive.hasFullDiskAccess(source: source))

        let report = try ScreenTimeArchive.sync(source: source, destination: destination, device: device)
        XCTAssertEqual(report.status, "imported")
        XCTAssertEqual(report.scanned, 2)
        XCTAssertEqual(report.changed, 2)
        XCTAssertEqual(report.remoteChanged, 1)

        // Verify iPhone row preserved CoreData->Unix ms conversion, device ID, model, and remote flag
        XCTAssertEqual(try scalar("SELECT count(*) FROM app_usage"), 2)
        XCTAssertEqual(try scalar("SELECT start_ms FROM app_usage WHERE source_pk=10"), 1_796_724_000_000)
        XCTAssertEqual(try scalar("SELECT end_ms FROM app_usage WHERE source_pk=10"), 1_796_724_120_000)
        XCTAssertEqual(try scalar("SELECT count(*) FROM app_usage WHERE source_pk=10 AND bundle_id='com.burbn.instagram' AND is_remote=1 AND device_id='IPHONE-UUID-1' AND device_model='iPhone17,1' AND duration_s=120.0"), 1)
        // Verify local Mac row has is_remote=0 and device_id IS NULL
        XCTAssertEqual(try scalar("SELECT count(*) FROM app_usage WHERE source_pk=11 AND bundle_id='com.mitchellh.ghostty' AND is_remote=0 AND device_id IS NULL"), 1)
        // Verify file permissions are private (0600)
        let attrs = try FileManager.default.attributesOfItem(atPath: destination.path)
        XCTAssertEqual(((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777, 0o600)
    }

    func testIncrementalCursorAdvancesAndCatchesRetroactivePhoneSync() throws {
        // Insert 100 historical rows (PKs 1..100) then sync
        var sql = ""
        for pk in 100..<160 {
            let start = 818_000_000.0 + Double(pk * 60)
            sql += "INSERT INTO ZOBJECT VALUES(\(pk), '/app/usage', 'com.apple.MobileSMS', \(start), \(start + 30), \(start + 31), -28800, 2);"
        }
        try exec(sql)
        let first = try ScreenTimeArchive.sync(source: source, destination: destination, device: device)
        XCTAssertEqual(first.scanned, 62)
        XCTAssertEqual(first.changed, 62)

        // Repeat with no new data -> incremental PK lookback skips old rows (< 159-32), 0 changes!
        let second = try ScreenTimeArchive.sync(source: source, destination: destination, device: device)
        XCTAssertLessThanOrEqual(second.scanned, 33)
        XCTAssertEqual(second.changed, 0)

        // Retroactive iPhone session synced later gets a NEW higher Z_PK (160) with an older timestamp!
        try exec("INSERT INTO ZOBJECT VALUES(160, '/app/usage', 'com.atebits.Tweetie2', 818400000.0, 818400600.0, 818420000.0, -28800, 1)")
        let third = try ScreenTimeArchive.sync(source: source, destination: destination, device: device)
        XCTAssertEqual(third.changed, 1)
        XCTAssertEqual(third.remoteChanged, 1)
        XCTAssertEqual(try scalar("SELECT count(*) FROM app_usage WHERE source_pk=160 AND bundle_id='com.atebits.Tweetie2' AND is_remote=1"), 1)
        XCTAssertEqual(try scalar("SELECT CAST(value AS INTEGER) FROM meta WHERE key='last_imported_pk'"), 160)
    }

    func testGracefulFullDiskAccessDeniedAndMissingSourceHandling() throws {
        // 1) Missing source returns source_missing without creating destination
        let absent = directory.appendingPathComponent("does-not-exist.db")
        let missingReport = try ScreenTimeArchive.sync(source: absent, destination: destination, device: device)
        XCTAssertEqual(missingReport.status, "source_missing")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))

        // 2) Unreadable source (simulating missing Full Disk Access via chmod 000) returns full_disk_access_required cleanly without throwing!
        sqlite3_close(live); live = nil
        XCTAssertEqual(chmod(source.path, 0o000), 0)
        // Note: if running as root, chmod 000 is still readable; skip only if UID == 0.
        if geteuid() != 0 {
            XCTAssertFalse(ScreenTimeArchive.hasFullDiskAccess(source: source))
            let deniedReport = try ScreenTimeArchive.sync(source: source, destination: destination, device: device)
            XCTAssertEqual(deniedReport.status, "full_disk_access_required")
            XCTAssertEqual(deniedReport.scanned, 0)
            XCTAssertEqual(deniedReport.changed, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }
    }

    func testMultiBatchCatchUpLoopAndDuplicateSyncPeersMultiDevice() throws {
        // Add a second iPad peer AND a duplicate ZSYNCPEER entry for IPHONE-UUID-1 (must not duplicate rows!)
        try exec("""
            INSERT INTO ZSYNCPEER VALUES(2, 'IPHONE-UUID-1', 'iPhone17,1');
            INSERT INTO ZSYNCPEER VALUES(3, 'IPAD-UUID-2', 'iPad16,3');
            INSERT INTO ZSOURCE VALUES(4, 'com.apple.frontboard.systemappservices', 'com.apple.mobilenotes', 'IPAD-UUID-2');
            """)
        // Insert 240 additional rows across iPhone (src 1), iPad (src 4), and Mac (src 3)
        var sql = ""
        for i in 0..<240 {
            let pk = 200 + i
            let start = 818_420_000.0 + Double(i * 45)
            let src = (i % 3 == 0) ? 1 : ((i % 3 == 1) ? 4 : 3)
            let bundle = (src == 4) ? "com.apple.mobilenotes" : "com.example.app"
            sql += "INSERT INTO ZOBJECT VALUES(\(pk), '/app/usage', '\(bundle)', \(start), \(start + 30), \(start + 31), -28800, \(src));"
        }
        try exec(sql)

        // First catch-up tick capped at 100 rows in 50-row batches -> 2 batches, hasMore == true, progress committed!
        let first = try ScreenTimeArchive.sync(
            source: source,
            destination: destination,
            device: device,
            batchSize: 50,
            maxRowsPerSync: 100
        )
        XCTAssertEqual(first.status, "imported")
        XCTAssertEqual(first.scanned, 100)
        XCTAssertEqual(first.changed, 100)
        XCTAssertEqual(first.batches, 2)
        XCTAssertTrue(first.hasMore)
        XCTAssertEqual(first.syncPeerCount, 2)
        XCTAssertEqual(try scalar("SELECT count(*) FROM app_usage"), 100)

        // Second catch-up tick finishes all remaining 142 rows across multiple batches -> hasMore == false!
        let second = try ScreenTimeArchive.sync(
            source: source,
            destination: destination,
            device: device,
            batchSize: 50,
            maxRowsPerSync: 500
        )
        XCTAssertEqual(second.status, "imported")
        XCTAssertFalse(second.hasMore)
        XCTAssertGreaterThanOrEqual(second.batches, 3)
        XCTAssertEqual(try scalar("SELECT count(*) FROM app_usage"), 242)
        // Verify both remote devices (iPhone + iPad) were stored cleanly without ZSYNCPEER join duplication!
        XCTAssertEqual(try scalar("SELECT count(DISTINCT device_id) FROM app_usage WHERE is_remote=1"), 2)
        XCTAssertEqual(try scalar("SELECT count(*) FROM app_usage WHERE device_id='IPAD-UUID-2' AND device_model='iPad16,3' AND is_remote=1"), 80)
    }
}
