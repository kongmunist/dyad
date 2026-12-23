import XCTest
import CSQLite
import Darwin
@testable import DyadCore

final class ChromeHistoryArchiveTests: XCTestCase {
    private var directory: URL!
    private var source: URL!
    private var destination: URL!
    private var live: OpaquePointer?
    private let device = DeviceIdentity(uuid: "test-chrome-device", name: "test-mac")

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChromeHistoryTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        source = directory.appendingPathComponent("History")
        destination = directory.appendingPathComponent("browser/chrome_history.sqlite")
        XCTAssertEqual(sqlite3_open(source.path, &live), SQLITE_OK)

        // WebKit timestamp helper:
        // 2026-12-08T10:00:00.250Z -> Unix 1_796_724_000.250 s
        // WebKit micros = (1_796_724_000 + 11_644_473_600) * 1_000_000 + 250_000 = 13_441_197_600_250_000
        try exec("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE urls(
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                url LONGVARCHAR,
                title LONGVARCHAR,
                visit_count INTEGER DEFAULT 0,
                typed_count INTEGER DEFAULT 0,
                last_visit_time INTEGER NOT NULL,
                hidden INTEGER DEFAULT 0
            );
            CREATE TABLE visits(
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                url INTEGER NOT NULL,
                visit_time INTEGER NOT NULL,
                from_visit INTEGER,
                transition INTEGER DEFAULT 0,
                segment_id INTEGER,
                visit_duration INTEGER DEFAULT 0
            );
            CREATE TABLE keyword_search_terms(
                keyword_id INTEGER NOT NULL,
                url_id INTEGER NOT NULL,
                term LONGVARCHAR NOT NULL,
                normalized_term LONGVARCHAR NOT NULL
            );

            INSERT INTO urls VALUES(1, 'https://www.Google.com/search?q=apple+biome+segb', 'apple biome segb - Google Search', 1, 0, 13441197600250000, 0);
            INSERT INTO urls VALUES(2, 'https://Docs.GitHub.COM/en/actions', 'GitHub Actions Docs', 2, 1, 13441197660000000, 0);
            INSERT INTO urls VALUES(3, 'chrome://settings/privacy', 'Settings', 1, 1, 13441197720000000, 0);

            -- Multiple keyword_search_terms for url_id=1 to verify zero row duplication!
            INSERT INTO keyword_search_terms VALUES(2, 1, 'apple biome segb', 'apple biome segb');
            INSERT INTO keyword_search_terms VALUES(3, 1, 'apple biome segb duplicate', 'apple biome segb duplicate');

            INSERT INTO visits VALUES(10, 1, 13441197600250000, 0, 805306368, 0, 45000000);
            INSERT INTO visits VALUES(11, 2, 13441197660000000, 10, 805306369, 0, 120500000);
            INSERT INTO visits VALUES(12, 3, 13441197720000000, 0, 805306368, 0, 3000000);
            """)
    }

    override func tearDownWithError() throws {
        if let live { sqlite3_close(live); self.live = nil }
        try? FileManager.default.removeItem(at: directory)
    }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(live, sql, nil, nil, nil) == SQLITE_OK else {
            throw StorageError(String(cString: sqlite3_errmsg(live)))
        }
    }

    private func scalarInt(_ sql: String) throws -> Int64 {
        var db: OpaquePointer?, stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(destination.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt); sqlite3_close(db) }
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        return sqlite3_column_int64(stmt, 0)
    }

    private func scalarString(_ sql: String) throws -> String? {
        var db: OpaquePointer?, stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(destination.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt); sqlite3_close(db) }
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
        guard sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: ptr)
    }

    func testWebKitTimestampConversionAndDomainExtraction() {
        XCTAssertEqual(ChromeHistoryArchive.webKitMicrosToEpochMS(13_441_197_600_250_000), 1_796_724_000_250)
        XCTAssertEqual(ChromeHistoryArchive.webKitMicrosToEpochMS(0), 0)

        XCTAssertEqual(ChromeHistoryArchive.extractDomain(from: "https://Docs.GitHub.COM/en/actions"), "docs.github.com")
        XCTAssertEqual(ChromeHistoryArchive.extractDomain(from: "http://LOCALHOST:8080/api"), "localhost")
        XCTAssertEqual(ChromeHistoryArchive.extractDomain(from: "chrome://settings/privacy"), "chrome://settings")
        XCTAssertEqual(ChromeHistoryArchive.extractDomain(from: "about:blank"), "about:blank")
    }

    func testIncrementalImportSearchTermsWalSnapshotAndTempCleanup() throws {
        // Keep `live` connection open with an uncommitted WAL checkpoint to prove zero SQLITE_BUSY contention.
        let beforeTempDirs = Set((try? FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory())) ?? [])
            .filter { $0.hasPrefix("dyad-chrome-history-") }

        let first = try ChromeHistoryArchive.sync(source: source, destination: destination, device: device)
        XCTAssertEqual(first.status, "imported")
        XCTAssertEqual(first.scanned, 3)
        XCTAssertEqual(first.inserted, 3)
        XCTAssertEqual(first.lastVisitID, 12)
        XCTAssertFalse(first.hasMore)

        // Verify temp directory cleaned up in defer.
        let afterTempDirs = Set((try? FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory())) ?? [])
            .filter { $0.hasPrefix("dyad-chrome-history-") }
        XCTAssertEqual(afterTempDirs, beforeTempDirs, "temp copy must be removed in defer")

        XCTAssertEqual(try scalarInt("SELECT count(*) FROM chrome_visits"), 3)
        XCTAssertEqual(try scalarInt("SELECT visit_time_ms FROM chrome_visits WHERE visit_id=10"), 1_796_724_000_250)
        XCTAssertEqual(try scalarInt("SELECT visit_duration_ms FROM chrome_visits WHERE visit_id=10"), 45_000)
        XCTAssertEqual(try scalarString("SELECT domain FROM chrome_visits WHERE visit_id=10"), "www.google.com")
        XCTAssertEqual(try scalarString("SELECT search_term FROM chrome_visits WHERE visit_id=10"), "apple biome segb")
        XCTAssertEqual(try scalarString("SELECT domain FROM chrome_visits WHERE visit_id=11"), "docs.github.com")
        XCTAssertEqual(try scalarInt("SELECT from_visit FROM chrome_visits WHERE visit_id=11"), 10)
        XCTAssertEqual(try scalarString("SELECT domain FROM chrome_visits WHERE visit_id=12"), "chrome://settings")

        // Second sync with no new visits -> scans 0 rows!
        let second = try ChromeHistoryArchive.sync(source: source, destination: destination, device: device)
        XCTAssertEqual(second.scanned, 0)
        XCTAssertEqual(second.inserted, 0)
        XCTAssertEqual(second.lastVisitID, 12)

        // Append a new visit into the live WAL-mode DB while connection stays open -> incremental cursor picks it up!
        try exec("""
            INSERT INTO urls VALUES(4, 'https://linear.app/acme/issue/ENG-42', 'ENG-42', 1, 0, 13441197800000000, 0);
            INSERT INTO visits VALUES(13, 4, 13441197800000000, 11, 805306369, 0, 15000000);
            """)
        let third = try ChromeHistoryArchive.sync(source: source, destination: destination, device: device)
        XCTAssertEqual(third.scanned, 1)
        XCTAssertEqual(third.inserted, 1)
        XCTAssertEqual(third.lastVisitID, 13)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM chrome_visits"), 4)
        XCTAssertEqual(try scalarString("SELECT domain FROM chrome_visits WHERE visit_id=13"), "linear.app")

        // Verify 0600 permissions.
        let attrs = try FileManager.default.attributesOfItem(atPath: destination.path)
        XCTAssertEqual(((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777, 0o600)
    }

    func testMissingSourceAndDeviceOwnershipGuard() throws {
        let missing = try ChromeHistoryArchive.sync(
            source: directory.appendingPathComponent("NoSuchHistory"),
            destination: destination,
            device: device
        )
        XCTAssertEqual(missing.status, "source_missing")

        _ = try ChromeHistoryArchive.sync(source: source, destination: destination, device: device)
        let foreignDevice = DeviceIdentity(uuid: "other-mac-uuid", name: "other-mac")
        XCTAssertThrowsError(try ChromeHistoryArchive.sync(source: source, destination: destination, device: foreignDevice))
    }
}
