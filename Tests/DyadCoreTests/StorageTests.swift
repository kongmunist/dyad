import XCTest
import CSQLite
@testable import DyadCore

final class StorageTests: XCTestCase {
    func testKeyReleaseRetainsNativeClockAndAuxiliaryFields() throws {
        let path = directory.appendingPathComponent("keyup.sqlite").path
        let db = try Database(path: path, session: "keyup")
        var release = Record(stamp: Stamp(epochMS: 1788220800123, continuousNS: 9000),
            kind: .keyUp, pid: 42, payload: "{\"hold_ns\":250,\"pairing_status\":\"paired\"}",
            keyCode: 12, flags: 1048576, isRepeat: false, sourceNS: 8900)
        release.sequence = 1
        try db.append([release]); db.close()
        XCTAssertEqual(try scalar(path, "SELECT kind FROM events"), 16)
        XCTAssertEqual(try scalar(path, "SELECT source_ns FROM events"), 8900)
        XCTAssertEqual(try scalar(path, "SELECT key_code FROM events"), 12)
        XCTAssertEqual(try scalar(path, "SELECT json_extract(detail,'$.hold_ns') FROM events"), 250)
    }

    func testArchivedRetryWatermarkDoesNotDuplicateEventsAndNewIDsStayUnique() throws {
        let path = directory.appendingPathComponent("archived.sqlite").path
        let db = try Database(path: path, session: "retry")
        try db.append([record(1), record(2), record(3)])
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, """
            BEGIN IMMEDIATE;
            INSERT INTO archive_watermarks SELECT session_id,2 FROM events WHERE seq=2;
            DELETE FROM events WHERE seq<=2;
            COMMIT;
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)
        try db.append([record(1), record(2), record(3), record(4)])
        db.close()
        XCTAssertEqual(try scalar(path, "SELECT COUNT(*) FROM events"), 2)
        XCTAssertEqual(try scalar(path, "SELECT id FROM events WHERE seq=4"), 4)
        XCTAssertEqual(try scalar(path, "SELECT COUNT(*) FROM events WHERE seq<=2"), 0)
    }
    func testMouseMigrationAndRetryPreserveCoordinatesAndExistingEvents() throws {
        let path = directory.appendingPathComponent("mouse.sqlite").path
        let original = try Database(path: path, session: "test")
        try original.append([record(1, kind: .keyDown, payload: nil)]); original.close()
        var raw: OpaquePointer?; XCTAssertEqual(sqlite3_open(path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, "DROP TABLE mouse_events; PRAGMA user_version=1", nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)
        let migrated = try Database(path: path, session: "test")
        var click = Record(stamp: Stamp(epochMS: 1788220800123, continuousNS: 5000), kind: .mouseDown,
                           flags: 0, sourceNS: 4990,
                           mouse: MouseSample(x: -120.25, y: 340.5, eventType: 3, button: 1, clickCount: 2))
        click.sequence = 2
        try migrated.append([click]); try migrated.append([click]); migrated.close()
        XCTAssertEqual(try scalar(path, "PRAGMA user_version"), Database.schemaVersion)
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM events"), 2)
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM mouse_events"), 1)
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM mouse_events m JOIN events e ON e.id=m.event_id WHERE e.seq=2 AND m.x=-120.25 AND m.y=340.5 AND m.button=1 AND m.click_count=2 AND e.source_ns=4990"), 1)
    }
    func testScrollRowsRoundTripAndSchema3FilesGainScrollColumns() throws {
        let path = directory.appendingPathComponent("scroll.sqlite").path
        let first = try Database(path: path, session: "test")
        try first.append([record(1, kind: .keyDown, payload: nil)]); first.close()
        var raw: OpaquePointer?; XCTAssertEqual(sqlite3_open(path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, """
            CREATE TABLE old_mouse AS SELECT event_id,x,y,event_type,button,click_count,observations FROM mouse_events;
            DROP TABLE mouse_events;
            CREATE TABLE mouse_events(event_id INTEGER PRIMARY KEY REFERENCES events(id), x REAL NOT NULL, y REAL NOT NULL,
                event_type INTEGER NOT NULL, button INTEGER, click_count INTEGER, observations INTEGER NOT NULL);
            DROP TABLE old_mouse; PRAGMA user_version=3;
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)
        let migrated = try Database(path: path, session: "test")
        var wheel = Record(stamp: Stamp(epochMS: 1788220800500, continuousNS: 6000), kind: .mouseMove, flags: 0,
                           mouse: MouseSample(x: 400, y: 300, eventType: 22, observations: 3,
                                              scroll: ScrollDelta(dx: -2, dy: -48, phase: 3, momentumPhase: 0)))
        wheel.sequence = 2
        try migrated.append([wheel]); migrated.close()
        XCTAssertEqual(try scalar(path, "PRAGMA user_version"), Database.schemaVersion)
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM events"), 2, "existing rows kept")
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM mouse_events m JOIN events e ON e.id=m.event_id WHERE e.kind=10 AND m.event_type=22 AND m.scroll_dx=-2 AND m.scroll_dy=-48 AND m.scroll_phase=3 AND m.momentum_phase=0 AND m.observations=3 AND m.button IS NULL"), 1)
    }
    func testScrollBufferSumsWithinAGestureAndSplitsAtBoundaries() {
        func wheel(_ n: Int64, dy: Int64, phase: Int64 = 2, momentum: Int64 = 0) -> Record {
            Record(stamp: Stamp(epochMS: n, continuousNS: n), kind: .mouseMove,
                   mouse: MouseSample(x: 10, y: 20, eventType: 22, scroll: ScrollDelta(dx: 0, dy: dy, phase: phase, momentumPhase: momentum)))
        }
        var buffer = ScrollBuffer()
        XCTAssertNil(buffer.push(wheel(1, dy: -5, phase: 1)))
        XCTAssertNil(buffer.push(wheel(2, dy: -7)))
        XCTAssertNil(buffer.push(wheel(3, dy: -3, phase: 4)))
        let finger = buffer.push(wheel(4, dy: -9, phase: 0, momentum: 1))
        XCTAssertEqual(finger?.mouse?.scroll, ScrollDelta(dx: 0, dy: -15, phase: 7, momentumPhase: 0))
        XCTAssertEqual(finger?.mouse?.observations, 3)
        XCTAssertEqual(finger?.stamp.epochMS, 1, "a merged row keeps its first sample's time")
        XCTAssertNil(buffer.push(wheel(5, dy: -4, phase: 0, momentum: 2)))
        let nextGesture = buffer.push(wheel(6, dy: 2, phase: 1))
        XCTAssertEqual(nextGesture?.mouse?.scroll, ScrollDelta(dx: 0, dy: -13, phase: 0, momentumPhase: 2))
        XCTAssertEqual(buffer.drain()?.mouse?.scroll?.dy, 2)
        XCTAssertTrue(buffer.isEmpty)
    }
    private let artemis = DeviceIdentity(uuid: "220EA510-57B3-51C8-9A72-2E0C1CC0B213", name: "artemis",
                                         computerName: "Alex’s MacBook Pro", localHostName: "Alexs-MacBook-Pro-3")
    private let other = DeviceIdentity(uuid: "0F1E2D3C-0000-0000-0000-000000000000", name: "work-mac")
    private func text(_ path: String, _ sql: String) throws -> String? {
        var db: OpaquePointer?; XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: value)
    }
    func testDeviceIdentityIsRecordedPerFileAndSessionAndForeignFilesAreRefused() throws {
        let path = directory.appendingPathComponent("2026-10.sqlite").path
        let first = try Database(path: path, session: "s1", device: artemis)
        try first.append([record(1)]); first.close()
        XCTAssertEqual(try text(path, "SELECT value FROM meta WHERE key='device_uuid'"), artemis.uuid)
        XCTAssertEqual(try text(path, "SELECT value FROM meta WHERE key='device_name'"), "artemis")
        XCTAssertEqual(try text(path, "SELECT value FROM meta WHERE key='computer_name'"), "Alex’s MacBook Pro")
        XCTAssertEqual(try text(path, "SELECT device_uuid FROM sessions WHERE uuid='s1'"), artemis.uuid)
        XCTAssertEqual(try text(path, "SELECT device_name FROM sessions WHERE uuid='s1'"), "artemis")
        XCTAssertThrowsError(try Database(path: path, session: "s2", device: other)) { error in
            XCTAssertTrue(String(describing: error).contains("belongs to device"))
        }
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM sessions"), 1, "a refused open writes nothing")
        let again = try Database(path: path, session: "s3", device: artemis); again.close()
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM sessions WHERE device_uuid='\(artemis.uuid)'"), 2)
    }
    func testSchema2FileGainsDeviceIdentityWithoutRewritingEvents() throws {
        let path = directory.appendingPathComponent("2026-09.sqlite").path
        var raw: OpaquePointer?; XCTAssertEqual(sqlite3_open(path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE sessions(id INTEGER PRIMARY KEY, uuid TEXT NOT NULL UNIQUE);
            CREATE TABLE contexts(id INTEGER PRIMARY KEY, digest BLOB NOT NULL UNIQUE, json TEXT NOT NULL);
            CREATE TABLE events(id INTEGER PRIMARY KEY, session_id INTEGER NOT NULL REFERENCES sessions(id),
                seq INTEGER NOT NULL, epoch_ms INTEGER NOT NULL, continuous_ns INTEGER NOT NULL, kind INTEGER NOT NULL,
                pid INTEGER, context_id INTEGER REFERENCES contexts(id), detail TEXT, key_code INTEGER, flags INTEGER,
                is_repeat INTEGER, source_ns INTEGER, UNIQUE(session_id, seq));
            CREATE TABLE mouse_events(event_id INTEGER PRIMARY KEY REFERENCES events(id), x REAL NOT NULL, y REAL NOT NULL,
                event_type INTEGER NOT NULL, button INTEGER, click_count INTEGER, observations INTEGER NOT NULL);
            INSERT INTO sessions(uuid) VALUES ('old');
            INSERT INTO events(session_id,seq,epoch_ms,continuous_ns,kind,detail) VALUES (1,1,1788220800000,5,4,'start'),(1,2,1788220801000,6,5,'active');
            PRAGMA user_version=2;
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)
        let digest = "SELECT group_concat(id||'|'||session_id||'|'||seq||'|'||epoch_ms||'|'||continuous_ns||'|'||kind||'|'||coalesce(detail,''),';') FROM events"
        let before = try text(path, digest)
        let db = try Database(path: path, session: "new", device: artemis)
        try db.append([record(1, kind: .heartbeat, payload: "active")]); db.close()
        XCTAssertEqual(try scalar(path, "PRAGMA user_version"), Database.schemaVersion)
        XCTAssertTrue(try XCTUnwrap(text(path, digest)).hasPrefix(try XCTUnwrap(before)), "existing event rows unchanged")
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM events"), 3)
        XCTAssertNil(try text(path, "SELECT device_uuid FROM sessions WHERE uuid='old'"), "old sessions are not rewritten")
        XCTAssertEqual(try text(path, "SELECT device_uuid FROM sessions WHERE uuid='new'"), artemis.uuid)
        XCTAssertEqual(try text(path, "SELECT value FROM meta WHERE key='device_uuid'"), artemis.uuid)
    }
    func testDeviceFolderIsNamedAndReusedByHardwareUUID() throws {
        XCTAssertEqual(artemis.defaultFolderName, "artemis-220EA510")
        XCTAssertEqual(DeviceIdentity(uuid: artemis.uuid, name: "Alex’s MacBook Pro").defaultFolderName, "Alex-s-MacBook-Pro-220EA510")
        XCTAssertEqual(try other.directory(in: directory).path,
                       directory.appendingPathComponent("devices/work-mac-0F1E2D3C").path)
        let existing = directory.appendingPathComponent("devices/old-name-220EA510")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        XCTAssertEqual(try artemis.directory(in: directory).lastPathComponent, "old-name-220EA510",
                       "a renamed Mac keeps writing into its existing folder")
        let store = try MonthlyStore(directory: try artemis.directory(in: directory), session: "s", device: artemis)
        try store.append([record(1)]); store.close()
        XCTAssertTrue(FileManager.default.fileExists(atPath: existing.appendingPathComponent("2026-09.sqlite").path))
    }
    func testMotionCoalescingKeepsFinalPointTimestampAndObservationCount() throws {
        var buffer = MouseMotionBuffer()
        for n: Int64 in 1...20 {
            buffer.push(Record(stamp: Stamp(epochMS: n, continuousNS: n), kind: .mouseMove,
                               sourceNS: n, mouse: MouseSample(x: Double(n), y: -5, eventType: 6)))
        }
        let last = try XCTUnwrap(buffer.drain())
        XCTAssertEqual(last.mouse?.x, 20); XCTAssertEqual(last.mouse?.observations, 20)
        XCTAssertEqual(last.stamp.epochMS, 20); XCTAssertEqual(last.sourceNS, 20)
        XCTAssertNil(buffer.drain())
    }
    func testMouseStorageBudget() throws {
        let path = directory.appendingPathComponent("mouse-budget.sqlite").path
        let db = try Database(path: path, session: "mouse-benchmark")
        for batch: Int64 in 0..<32 {
            let records = (0..<256).map { offset -> Record in
                let seq = batch * 256 + Int64(offset)
                var row = Record(stamp: Stamp(epochMS: 1788220800123 + seq * 50, continuousNS: 123456789012345 + seq * 50_000_000),
                                 kind: .mouseMove, pid: 42424, flags: 0, sourceNS: 123456789012345 + seq * 50_000_000,
                                 mouse: MouseSample(x: Double(seq % 1920) + 0.25, y: Double(seq % 1080) + 0.5, eventType: 5, observations: 6))
                row.sequence = seq; return row
            }
            try db.append(records)
        }
        try db.checkpoint(); db.close()
        let size = (try FileManager.default.attributesOfItem(atPath: path)[.size] as! NSNumber).intValue
        XCTAssertLessThan(size, 8192 * 200)
        print("SYNTHETIC MOUSE: \(Double(size) / 8192) bytes/sample including both tables and indexes")
    }
    func testUnavailableTelemetryNumbersBecomeNull() throws {
        let text = try XCTUnwrap(TelemetryJSON.encode(["rate": Double.nan, "nested": ["infinity": Double.infinity], "ok": true, "ping": 1.5]))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertTrue(object["rate"] is NSNull)
        XCTAssertEqual(object["ok"] as? Bool, true)
        XCTAssertEqual(object["ping"] as? Double, 1.5)
    }
    func testIMUEncodingMigrationAndIdempotentRetry() throws {
        var chunk = IMUChunk()
        chunk.append(offsetUS: 0x01020304, usage: 3, x: -65536, y: 32768, z: Int32.min)
        XCTAssertEqual(chunk.count, 1)
        XCTAssertEqual(Array(chunk.data), [4,3,2,1,3,0,0,255,255,0,128,0,0,0,0,0,128])
        let path = directory.appendingPathComponent("imu.sqlite").path
        let old = try Database(path: path, session: "test")
        try old.append([record(1)]); old.close()
        var raw: OpaquePointer?; XCTAssertEqual(sqlite3_open(path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, "DROP TABLE imu_chunks; PRAGMA user_version=4", nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)
        let db = try Database(path: path, session: "test")
        var row = Record(kind: .imu, imu: chunk); row.sequence = 2
        try db.append([row]); try db.append([row]); db.close()
        XCTAssertEqual(try scalar(path, "PRAGMA user_version"), Database.schemaVersion)
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM events"), 2)
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM imu_chunks WHERE sample_count=1 AND encoding=1 AND hex(samples)='04030201030000FFFF0080000000000080'"), 1)
        let writer = try EventWriter(directory: directory.appendingPathComponent("bounded"), byteCapacity: 270)
        XCTAssertFalse(writer.submit(Record(kind: .imu, imu: chunk))) // Binary data counts toward ingress limits.
        XCTAssertNil(writer.finish())
    }
    func testEightHoursOfIMUStorageBudget() throws {
        let path = directory.appendingPathComponent("imu-budget.sqlite").path
        let db = try Database(path: path, session: "budget")
        var chunk = IMUChunk()
        for sample in 0..<10 {
            for usage: UInt8 in [3, 9] {
                chunk.append(offsetUS: UInt32(sample * 100000), usage: usage,
                             x: -100, y: 120, z: usage == 3 ? -65536 : 1000)
            }
        }
        for batch in 0..<288 {
            let rows = (0..<100).map { i -> Record in
                let second = Int64(batch * 100 + i)
                var row = Record(stamp: Stamp(epochMS: 1788220800000 + second * 1000,
                                             continuousNS: 5000000000000 + second * 1000000000), kind: .imu, imu: chunk)
                row.sequence = second + 1; return row
            }
            try db.append(rows)
        }
        try db.checkpoint(); db.close()
        let size = (try FileManager.default.attributesOfItem(atPath: path)[.size] as! NSNumber).intValue
        XCTAssertLessThan(size, 15_000_000)
        print("IMU STORAGE: \(size) bytes / 8h, projected \(size * 3) bytes / 24h at 10 Hz per sensor (SQLite + indexes)")
    }
    private var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }
    private func record(_ sequence: Int64, ms: Int64 = 1_788_220_800_000,
                        kind: Kind = .context, payload: String? = "{\"title\":\"comma, newline\\n雪\"}") -> Record {
        var result = Record(stamp: Stamp(epochMS: ms, continuousNS: sequence * 1_000_000), kind: kind,
                            pid: 42, payload: payload, keyCode: kind == .keyDown ? 12 : nil,
                            flags: kind == .keyDown ? 1_048_576 : nil, sourceNS: 123_456_789)
        result.sequence = sequence; return result
    }
    private func scalar(_ path: String, _ sql: String) throws -> Int64 {
        var db: OpaquePointer?; XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        return sqlite3_column_int64(statement, 0)
    }
    private func databasePath() throws -> String {
        try XCTUnwrap(databasePaths().first)
    }
    /// The writer stamps its own gap markers with the current wall clock, so they can land in a
    /// different monthly file than the fixed-date test records. Count across every monthly file.
    private func databasePaths() throws -> [String] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "sqlite" }.map(\.path).sorted()
    }
    private func total(_ sql: String) throws -> Int64 {
        try databasePaths().reduce(0) { try $0 + scalar($1, sql) }
    }
    private func maximum(_ sql: String) throws -> Int64 {
        try databasePaths().map { try scalar($0, sql) }.max() ?? 0
    }
    func testDeduplicationAndIdempotentRetry() throws {
        let path = directory.appendingPathComponent("test.sqlite").path
        let db = try Database(path: path, session: "session-A")
        let batch = [record(1), record(2), record(3, kind: .keyDown, payload: nil)]
        try db.append(batch); try db.append(batch)
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM events"), 3)
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM contexts"), 1)
        XCTAssertEqual(try scalar(path, "SELECT source_ns FROM events WHERE seq=3"), 123_456_789)
        XCTAssertEqual(try scalar(path, "SELECT key_code FROM events WHERE seq=3"), 12)
        db.close()
        let second = try Database(path: path, session: "session-B")
        try second.append([record(1)])
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM sessions"), 2)
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM events"), 4)
        second.close()
    }
    func testMonthlyRotationAndBackwardClockWithRetry() throws {
        let store = try MonthlyStore(directory: directory, session: "same-session")
        let batch = [record(1, ms: 1_788_220_799_999), // Aug 31 UTC
                     record(2, ms: 1_788_220_800_000), // Sep 1 UTC
                     record(3, ms: 1_788_220_799_500)]
        try store.append(batch); try store.append(batch); store.close()
        let paths = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "sqlite" }
        XCTAssertEqual(paths.count, 2)
        XCTAssertEqual(try paths.reduce(0) { try $0 + scalar($1.path, "SELECT count(*) FROM events") }, 3)
    }
    func testRollbackDoesNotReuseInvalidContextCacheEntries() throws {
        let path = directory.appendingPathComponent("rollback.sqlite").path
        let database = try Database(path: path, session: "rollback")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        XCTAssertEqual(sqlite3_exec(connection, "CREATE TRIGGER fail_insert BEFORE INSERT ON events WHEN NEW.seq=2 BEGIN SELECT RAISE(ABORT,'injected'); END", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try database.append([record(1, payload: "A"), record(2, payload: "B")]))
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM events"), 0)
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM contexts"), 0)
        XCTAssertEqual(sqlite3_exec(connection, "DROP TRIGGER fail_insert", nil, nil, nil), SQLITE_OK)
        try database.append([record(3, payload: "C"), record(4, payload: "A")])
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM events e JOIN contexts c ON c.id=e.context_id WHERE e.seq=4 AND c.json='A'"), 1)
        database.close()
    }
    /// Observe persisted rows without flushing the writer under test.
    private func awaitStoredRows(_ expected: Int64, timeout: TimeInterval = 2) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let path = (try? databasePaths())?.first {
                // The file can appear before the writer finishes creating its schema.
                // A readiness probe must tolerate that interval without failing XCTest.
                var db: OpaquePointer?, statement: OpaquePointer?
                if sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
                   sqlite3_prepare_v2(db, "SELECT count(*) FROM events", -1, &statement, nil) == SQLITE_OK,
                   sqlite3_step(statement) == SQLITE_ROW {
                    let count = sqlite3_column_int64(statement, 0)
                    sqlite3_finalize(statement); sqlite3_close(db)
                    if count == expected { return }
                } else {
                    sqlite3_finalize(statement); sqlite3_close(db)
                }
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTFail("Timed out waiting for \(expected) persisted rows")
    }
    func testBufferedRecordsReachDiskAtDeadline() throws {
        let writer = try EventWriter(directory: directory, flushInterval: 0.2)
        defer { _ = writer.finish() }
        XCTAssertTrue(writer.submit(record(0, kind: .keyDown, payload: nil)))
        try awaitStoredRows(1)
    }
    func testEarlyFlushDoesNotShortenNextBatchDeadline() throws {
        let writer = try EventWriter(directory: directory, flushInterval: 1)
        defer { _ = writer.finish() }
        XCTAssertTrue(writer.submit(record(0, kind: .keyDown, payload: nil)))
        Thread.sleep(forTimeInterval: 0.5)
        writer.flushSoon()
        try awaitStoredRows(1)
        XCTAssertTrue(writer.submit(record(0, kind: .keyUp, payload: nil)))
        Thread.sleep(forTimeInterval: 0.75)
        XCTAssertEqual(try total("SELECT count(*) FROM events"), 1)
        try awaitStoredRows(2)
    }
    func testRecordThresholdFlushesBeforeLongDeadline() throws {
        let writer = try EventWriter(directory: directory, flushInterval: 60)
        defer { _ = writer.finish() }
        for _ in 0..<256 { XCTAssertTrue(writer.submit(record(0, kind: .keyDown, payload: nil))) }
        try awaitStoredRows(256)
    }
    func testOverflowIsBoundedAndRecorded() throws {
        let writer = try EventWriter(directory: directory, capacity: 2)
        XCTAssertTrue(writer.submit(record(0)))
        XCTAssertTrue(writer.submit(record(0)))
        XCTAssertFalse(writer.submit(record(0)))
        XCTAssertFalse(writer.submit(record(0)))
        writer.synchronize()
        XCTAssertEqual(try total("SELECT count(*) FROM events"), 3)
        XCTAssertEqual(try total("SELECT count(*) FROM events WHERE detail='ingress_dropped:2'"), 1)
        XCTAssertEqual(try maximum("SELECT coalesce(max(seq),0) FROM events"), 5)
        XCTAssertNil(writer.finish())
        XCTAssertFalse(writer.submit(record(0)))
    }
    func testDiskLockFailureRetryPreservesRecords() throws {
        let writer = try EventWriter(directory: directory)
        writer.submit(record(0)); writer.synchronize()
        let path = try databasePath()
        var blocker: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &blocker), SQLITE_OK)
        defer { sqlite3_close(blocker) }
        XCTAssertEqual(sqlite3_exec(blocker, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        writer.submit(record(0, kind: .keyDown, payload: nil)); writer.synchronize()
        XCTAssertNotNil(writer.error)
        XCTAssertFalse(writer.submit(record(0)))
        writer.retry(); writer.synchronize() // Repeated failure must retain a bounded batch.
        XCTAssertNotNil(writer.error)
        XCTAssertEqual(sqlite3_exec(blocker, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        writer.retry(); writer.synchronize()
        XCTAssertNil(writer.error)
        XCTAssertEqual(try total("SELECT count(*) FROM events WHERE kind=2"), 1)
        XCTAssertEqual(try total("SELECT count(*) FROM events WHERE detail='ingress_dropped:1'"), 1)
        XCTAssertNil(writer.finish())
    }
    func testMetadataByteBudget() throws {
        let writer = try EventWriter(directory: directory, capacity: 8192, byteCapacity: 512)
        XCTAssertTrue(writer.submit(record(0, payload: String(repeating: "x", count: 200))))
        XCTAssertFalse(writer.submit(record(0, payload: String(repeating: "y", count: 200))))
        writer.synchronize()
        XCTAssertEqual(try total("SELECT count(*) FROM events WHERE detail='ingress_dropped:1'"), 1)
        XCTAssertNil(writer.finish())
    }
    func testAutomaticRecoveryPreservesFailedBatchAndReportsGap() throws {
        let writer = try EventWriter(directory: directory, retryInterval: 0.1)
        writer.submit(record(0)); writer.synchronize()
        let path = try databasePath()
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        XCTAssertEqual(sqlite3_exec(connection, "CREATE TRIGGER fail_write BEFORE INSERT ON events BEGIN SELECT RAISE(ABORT,'temporary storage failure'); END", nil, nil, nil), SQLITE_OK)
        let failures = expectation(description: "Initial failure and automatic retry failure")
        failures.expectedFulfillmentCount = 2
        failures.assertForOverFulfill = false
        writer.onFailure = { _ in failures.fulfill() }
        let recovered = expectation(description: "Automatic recovery")
        writer.onRecovery = { recovered.fulfill() }
        writer.submit(record(0, kind: .keyDown, payload: nil)); writer.synchronize()
        XCTAssertNotNil(writer.error)
        XCTAssertFalse(writer.submit(record(0)))
        wait(for: [failures], timeout: 3)
        XCTAssertEqual(sqlite3_exec(connection, "DROP TRIGGER fail_write", nil, nil, nil), SQLITE_OK)
        wait(for: [recovered], timeout: 3)
        writer.synchronize()
        XCTAssertNil(writer.error)
        XCTAssertEqual(try total("SELECT count(*) FROM events WHERE kind=2"), 1)
        XCTAssertEqual(try total("SELECT count(*) FROM events WHERE detail='ingress_dropped:1'"), 1)
        XCTAssertTrue(writer.submit(record(0, kind: .heartbeat, payload: "active")))
        XCTAssertNil(writer.finish())
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM events WHERE kind=5"), 1)
    }
    func testConcurrentIngressDoesNotLoseSequenceOrRows() throws {
        let writer = try EventWriter(directory: directory, capacity: 8192)
        DispatchQueue.concurrentPerform(iterations: 2000) { _ in
            XCTAssertTrue(writer.submit(record(0, kind: .keyDown, payload: nil)))
        }
        writer.synchronize()
        let path = try databasePath()
        XCTAssertEqual(try scalar(path, "SELECT count(*) FROM events"), 2000)
        XCTAssertEqual(try scalar(path, "SELECT count(DISTINCT seq) FROM events"), 2000)
        XCTAssertNil(writer.finish())
    }
    func testContextFilterKeepsStateAndWindowChanges() {
        var filter = ContextFilter()
        var context = WindowContext()
        context.title = "same"; context.windowToken = 1
        XCTAssertTrue(filter.changed(context)); XCTAssertFalse(filter.changed(context))
        context.windowToken = 2; XCTAssertTrue(filter.changed(context))
        context.state = "sleeping"; XCTAssertTrue(filter.changed(context))
    }
    func testContextFilterStripsBrailleSpinnersAndSuppressesIdleTitleChurn() {
        XCTAssertEqual(WindowContext.strippingLeadingBrailleSpinner("⠋ Working on task"), "Working on task")
        XCTAssertEqual(WindowContext.strippingLeadingBrailleSpinner("⠙⠹  Working on task"), "Working on task")
        XCTAssertEqual(WindowContext.strippingLeadingBrailleSpinner("  Normal indented"), "  Normal indented")
        XCTAssertEqual(WindowContext.strippingLeadingBrailleSpinner("⣿"), "")

        var filter = ContextFilter()
        var ctx = WindowContext(state: "active")
        ctx.app = "Ghostty"; ctx.bundleID = "com.mitchellh.ghostty"; ctx.windowToken = 1
        ctx.title = "⠋ antigravity — Downloads"
        XCTAssertTrue(filter.changed(ctx))
        for glyph in ["⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"] {
            ctx.title = "\(glyph) antigravity — Downloads"
            XCTAssertFalse(filter.changed(ctx), "Spinner frame \(glyph) should not emit a duplicate context row")
        }
        // Genuine title change while active IS emitted
        ctx.title = "⠋ antigravity — menubarapps"
        XCTAssertTrue(filter.changed(ctx))

        // Transition to idle IS emitted, but subsequent title-only churn while idle is suppressed!
        ctx.state = "idle"
        XCTAssertTrue(filter.changed(ctx))
        ctx.title = "(3) Unread — Gmail"
        XCTAssertFalse(filter.changed(ctx), "Title-only diff while idle should be suppressed")
        ctx.title = "(4) Unread — Gmail"
        XCTAssertFalse(filter.changed(ctx))
        // Returning to active IS emitted
        ctx.state = "active"
        XCTAssertTrue(filter.changed(ctx))
    }
    func testStoragePermissionsAndFutureSchemaRejection() throws {
        let writer = try EventWriter(directory: directory)
        writer.submit(record(0)); writer.synchronize(); XCTAssertNil(writer.finish())
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let path = try databasePath()
        let fileAttributes = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual((fileAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        var db: OpaquePointer?; sqlite3_open(path, &db)
        sqlite3_exec(db, "PRAGMA user_version=99", nil, nil, nil); sqlite3_close(db)
        XCTAssertThrowsError(try Database(path: path, session: "future"))
    }
    func testSyntheticStorageBudget() throws {
        let db = try Database(path: directory.appendingPathComponent("bench.sqlite").path, session: "bench")
        let start = Date()
        for batch in 0..<100 {
            try db.append((0..<256).map { offset in
                let sequence = Int64(batch * 256 + offset + 1)
                var record = Record(stamp: Stamp(epochMS: 1_788_220_800_000 + sequence * 80,
                                                  continuousNS: 1_234_567_890_000_000 + sequence * 80_000_000),
                                    kind: .keyDown, pid: 42424, keyCode: sequence % 128,
                                    flags: 1_048_576, isRepeat: false,
                                    sourceNS: 1_234_567_800_000_000 + sequence * 80_000_000)
                record.sequence = sequence
                return record
            })
        }
        try db.checkpoint(); db.close()
        let size = (try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("bench.sqlite").path)[.size] as! NSNumber).int64Value
        print("SYNTHETIC: 25,600 keys, \(size) bytes, \(Double(size) / 25600) bytes/key, \(Date().timeIntervalSince(start)) seconds")
        XCTAssertLessThan(size, 25600 * 160)
    }
}
