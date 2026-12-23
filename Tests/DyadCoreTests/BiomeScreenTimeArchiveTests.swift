import XCTest
import CSQLite
import Darwin
@testable import DyadCore

final class BiomeScreenTimeArchiveTests: XCTestCase {
    private var directory: URL!
    private var biomeRoot: URL!
    private var destination: URL!
    private let device = DeviceIdentity(uuid: "test-biome-device", name: "test-mac")

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BiomeScreenTimeTest-\(UUID().uuidString)", isDirectory: true)
        biomeRoot = directory.appendingPathComponent("Biome/streams/restricted", isDirectory: true)
        destination = directory.appendingPathComponent("phone/screentime.sqlite")
        try FileManager.default.createDirectory(at: biomeRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        // Restore any chmod'd dirs before cleanup.
        _ = chmod(biomeRoot.path, 0o755)
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Synthetic Protobuf & SEGB Builders

    private func appendVarint(_ value: UInt64, to data: inout Data) {
        var v = value
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            data.append(byte)
        } while v != 0
    }

    private func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private func appendDoubleLE(_ value: Double, to data: inout Data) {
        var bits = value.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    }

    private func pbVarint(field: Int, value: UInt64) -> Data {
        var d = Data()
        appendVarint(UInt64((field << 3) | 0), to: &d)
        appendVarint(value, to: &d)
        return d
    }

    private func pbDouble(field: Int, value: Double) -> Data {
        var d = Data()
        appendVarint(UInt64((field << 3) | 1), to: &d)
        appendDoubleLE(value, to: &d)
        return d
    }

    private func pbString(field: Int, value: String) -> Data {
        var d = Data()
        let utf8 = Data(value.utf8)
        appendVarint(UInt64((field << 3) | 2), to: &d)
        appendVarint(UInt64(utf8.count), to: &d)
        d.append(utf8)
        return d
    }

    private func makeAppInFocusProto(
        bundleID: String,
        tsCoreData: Double,
        starting: Bool,
        launchReason: String? = "SpringBoard",
        type: UInt64 = 1
    ) -> Data {
        var d = Data()
        if let launchReason { d.append(pbString(field: 1, value: launchReason)) }
        d.append(pbVarint(field: 2, value: type))
        d.append(pbVarint(field: 3, value: starting ? 1 : 0))
        d.append(pbDouble(field: 4, value: tsCoreData))
        d.append(pbString(field: 6, value: bundleID))
        return d
    }

    private func makeAppWebUsageProto(
        url: String,
        domain: String,
        appID: String,
        tsCoreData: Double,
        usageState: UInt64
    ) -> Data {
        var d = Data()
        d.append(pbString(field: 1, value: UUID().uuidString))
        d.append(pbDouble(field: 2, value: tsCoreData))
        d.append(pbVarint(field: 3, value: usageState))
        d.append(pbString(field: 4, value: url))
        d.append(pbString(field: 5, value: domain))
        d.append(pbString(field: 6, value: appID))
        d.append(pbVarint(field: 8, value: 1))
        return d
    }

    private func makeScreenLockedProto(starting: Bool) -> Data {
        // Test proto3 encoding: `starting == false` omits field 1 (empty payload).
        starting ? pbVarint(field: 1, value: 1) : Data()
    }

    /// Build a standard SEGB v1 segment (56-byte header with "SEGB" at offset 52 + 8-byte aligned records).
    private func buildSEGBv1(
        records: [(state: UInt32, creationTS: Double, payload: Data)],
        magicAtZero: Bool = false,
        trailingZeroBytes: Int = 0
    ) -> Data {
        var data = Data(count: 56)
        let magicOffset = magicAtZero ? 0 : 52
        data.replaceSubrange(magicOffset..<(magicOffset + 4), with: BiomeScreenTimeArchive.segbMagic)
        for rec in records {
            appendUInt32LE(UInt32(rec.payload.count), to: &data)
            appendUInt32LE(rec.state, to: &data)
            appendDoubleLE(rec.creationTS, to: &data)
            appendDoubleLE(rec.creationTS + 1.0, to: &data)
            appendUInt32LE(BiomeScreenTimeArchive.crc32(rec.payload), to: &data)
            appendUInt32LE(0, to: &data)
            data.append(rec.payload)
            let rem = data.count % 8
            if rem != 0 {
                data.append(Data(count: 8 - rem))
            }
        }
        if trailingZeroBytes > 0 {
            data.append(Data(count: trailingZeroBytes))
        }
        return data
    }

    /// Build a standard Apple SEGB v2 segment (32-byte header with "SEGB" at offset 0,
    /// 8-byte inline crc32+dataVersion per entry, optional unused slack, and 16-byte backward-growing trailers at EOF).
    private func buildSEGBv2(
        records: [(state: UInt32, creationTS: Double, payload: Data)],
        includeInlineHeader: Bool = true,
        unusedSlackBytes: Int = 64,
        zeroHeaderCount: Bool = false
    ) -> Data {
        var body = Data()
        var trailers: [(endOffset: UInt32, state: UInt32, creationTS: Double)] = []
        for rec in records {
            // Align start of entry to 4 bytes relative to byte 32.
            let rem = body.count % 4
            if rem != 0 { body.append(Data(count: 4 - rem)) }
            if includeInlineHeader {
                appendUInt32LE(BiomeScreenTimeArchive.crc32(rec.payload), to: &body)
                appendUInt32LE(1, to: &body) // dataVersion = 1
            }
            body.append(rec.payload)
            trailers.append((UInt32(body.count), rec.state, rec.creationTS))
        }

        var file = Data()
        file.append(contentsOf: BiomeScreenTimeArchive.segbMagic)
        appendUInt32LE(zeroHeaderCount ? 0 : UInt32(trailers.count), to: &file)
        appendDoubleLE(records.first?.creationTS ?? 818_416_800.0, to: &file)
        file.append(Data(count: 16)) // pad header to 32 bytes
        XCTAssertEqual(file.count, 32)

        file.append(body)
        if unusedSlackBytes > 0 {
            file.append(Data(count: unusedSlackBytes))
        }
        // Standard Apple SEGB v2 stores trailers growing backward from EOF (entry 0 is last 16 bytes).
        for t in trailers.reversed() {
            appendUInt32LE(t.endOffset, to: &file)
            appendUInt32LE(t.state, to: &file)
            appendDoubleLE(t.creationTS, to: &file)
        }
        return file
    }

    private func writeSegment(_ relPath: String, data: Data) throws -> URL {
        let url = biomeRoot.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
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

    // MARK: - Tests

    func testSEGBv1AndV2ParsingAcrossLocalAndRemoteStreams() throws {
        // CoreData 818416800.0 == 2026-12-08T10:00:00Z == Unix ms 1_796_724_000_000
        let t0: Double = 818_416_800.0

        // 1. Local App.InFocus (SEGB v2 with inline crc32+dataVersion header + deleted entry skipped)
        let localFocus = buildSEGBv2(records: [
            (1, t0, makeAppInFocusProto(bundleID: "com.mitchellh.ghostty", tsCoreData: t0, starting: true)),
            (3, t0 + 10, makeAppInFocusProto(bundleID: "com.deleted.app", tsCoreData: t0 + 10, starting: true)),
            (1, t0 + 90, makeAppInFocusProto(bundleID: "com.mitchellh.ghostty", tsCoreData: t0 + 90, starting: false)),
        ])
        _ = try writeSegment("App.InFocus/local/0000000818416800", data: localFocus)

        // 2. Remote iPhone App.InFocus (SEGB v1 with trailing zero slack)
        let remoteFocus = buildSEGBv1(records: [
            (1, t0 + 100, makeAppInFocusProto(bundleID: "com.burbn.instagram", tsCoreData: t0 + 100, starting: true)),
            (1, t0 + 220, makeAppInFocusProto(bundleID: "com.burbn.instagram", tsCoreData: t0 + 220, starting: false)),
        ], trailingZeroBytes: 128)
        _ = try writeSegment("App.InFocus/remote/IPHONE-17-UUID/0000000818416900", data: remoteFocus)

        // 3. Remote iPhone App.WebUsage (SEGB v2 with unflushed header entryCount=0)
        let remoteWeb = buildSEGBv2(records: [
            (1, t0 + 300, makeAppWebUsageProto(
                url: "https://News.YCombinator.com/item?id=123",
                domain: "News.YCombinator.com",
                appID: "com.apple.mobilesafari",
                tsCoreData: t0 + 300,
                usageState: 1
            )),
            (1, t0 + 360, makeAppWebUsageProto(
                url: "https://News.YCombinator.com/item?id=123",
                domain: "News.YCombinator.com",
                appID: "com.apple.mobilesafari",
                tsCoreData: t0 + 360,
                usageState: 2
            )),
        ], zeroHeaderCount: true)
        _ = try writeSegment("App.WebUsage/remote/IPHONE-17-UUID/0000000818417100", data: remoteWeb)

        // 4. Local Device.ScreenLocked (SEGB v2 raw protobuf without 8-byte header; includes proto3 empty unlock)
        let screenLock = buildSEGBv2(records: [
            (1, t0 + 400, makeScreenLockedProto(starting: true)),
            (1, t0 + 500, makeScreenLockedProto(starting: false)),
        ], includeInlineHeader: false)
        _ = try writeSegment("Device.ScreenLocked/local/0000000818417200", data: screenLock)

        // Ignored non-segment metadata files should never crash or be counted.
        _ = try writeSegment("App.InFocus/local/lock", data: Data(repeating: 0, count: 64))
        _ = try writeSegment("App.InFocus/local/.DS_Store", data: Data(repeating: 1, count: 64))

        let report = try BiomeScreenTimeArchive.sync(root: biomeRoot, destination: destination, device: device)
        XCTAssertEqual(report.status, "imported")
        XCTAssertEqual(report.segmentsScanned, 4)
        XCTAssertEqual(report.segmentsParsed, 4)
        XCTAssertEqual(report.eventsInserted, 8)
        XCTAssertEqual(report.remoteEventsInserted, 4)
        XCTAssertEqual(report.remoteDevices, 1)
        XCTAssertFalse(report.hasMore)

        XCTAssertEqual(try scalarInt("PRAGMA user_version"), 3)
        XCTAssertEqual(try scalarInt("PRAGMA auto_vacuum"), 2)
        XCTAssertEqual(try scalarString("SELECT type FROM sqlite_master WHERE name='biome_events'"), "view")
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events"), 8)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events WHERE bundle_or_domain='com.deleted.app'"), 0)
        XCTAssertEqual(
            try scalarInt("SELECT count(*) FROM biome_events WHERE stream='App.InFocus' AND is_remote=0 AND bundle_or_domain='com.mitchellh.ghostty' AND is_starting=1 AND ts_ms=1796724000000"),
            1
        )
        XCTAssertEqual(
            try scalarInt("SELECT count(*) FROM biome_events WHERE stream='App.InFocus' AND is_remote=1 AND device_id='IPHONE-17-UUID' AND bundle_or_domain='com.burbn.instagram'"),
            2
        )
        XCTAssertEqual(
            try scalarInt("SELECT count(*) FROM biome_events WHERE stream='App.WebUsage' AND is_remote=1 AND bundle_or_domain='news.ycombinator.com' AND is_starting=1"),
            1
        )
        XCTAssertEqual(
            try scalarInt("SELECT count(*) FROM biome_events WHERE stream='Device.ScreenLocked' AND bundle_or_domain='device.screen_locked' AND is_starting=1"),
            1
        )
        XCTAssertEqual(
            try scalarInt("SELECT count(*) FROM biome_events WHERE stream='Device.ScreenLocked' AND bundle_or_domain='device.screen_locked' AND is_starting=0"),
            1
        )

        let attrs = try FileManager.default.attributesOfItem(atPath: destination.path)
        XCTAssertEqual(((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777, 0o600)
    }

    func testIncrementalOffsetTrackingAndAppend() throws {
        let t0: Double = 818_416_800.0
        let v1Path = "App.InFocus/local/seg_v1"
        let v2Path = "App.InFocus/remote/IPAD-UUID/seg_v2"

        let v1Initial = buildSEGBv1(records: [
            (1, t0, makeAppInFocusProto(bundleID: "com.apple.Safari", tsCoreData: t0, starting: true)),
        ])
        let v2Initial = buildSEGBv2(records: [
            (1, t0 + 10, makeAppInFocusProto(bundleID: "com.apple.Notes", tsCoreData: t0 + 10, starting: true)),
        ])
        let v1URL = try writeSegment(v1Path, data: v1Initial)
        let v2URL = try writeSegment(v2Path, data: v2Initial)

        let first = try BiomeScreenTimeArchive.sync(root: biomeRoot, destination: destination, device: device)
        XCTAssertEqual(first.segmentsParsed, 2)
        XCTAssertEqual(first.eventsInserted, 2)

        // Second sync with unchanged files skips parsing completely.
        let second = try BiomeScreenTimeArchive.sync(root: biomeRoot, destination: destination, device: device)
        XCTAssertEqual(second.segmentsScanned, 2)
        XCTAssertEqual(second.segmentsParsed, 0)
        XCTAssertEqual(second.eventsInserted, 0)

        // Append new records to BOTH v1 and v2 segments.
        let v1Grown = buildSEGBv1(records: [
            (1, t0, makeAppInFocusProto(bundleID: "com.apple.Safari", tsCoreData: t0, starting: true)),
            (1, t0 + 60, makeAppInFocusProto(bundleID: "com.apple.Safari", tsCoreData: t0 + 60, starting: false)),
        ])
        let v2Grown = buildSEGBv2(records: [
            (1, t0 + 10, makeAppInFocusProto(bundleID: "com.apple.Notes", tsCoreData: t0 + 10, starting: true)),
            (1, t0 + 70, makeAppInFocusProto(bundleID: "com.apple.Notes", tsCoreData: t0 + 70, starting: false)),
        ])
        try v1Grown.write(to: v1URL)
        try v2Grown.write(to: v2URL)

        let third = try BiomeScreenTimeArchive.sync(root: biomeRoot, destination: destination, device: device)
        XCTAssertEqual(third.segmentsParsed, 2)
        XCTAssertEqual(third.eventsInserted, 2)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events"), 4)

        // Full re-scan produces ZERO duplicate rows because event_uid is invariant across incremental vs full scan.
        let fourth = try BiomeScreenTimeArchive.sync(root: biomeRoot, destination: destination, device: device, fullScan: true)
        XCTAssertEqual(fourth.eventsInserted, 0)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events"), 4)
    }

    func testSchemaV1ToV2MigrationPreservesExistingKnowledgeCAppUsage() throws {
        // Create a real v1 screentime.sqlite via ScreenTimeArchive first.
        let knowledgeSource = directory.appendingPathComponent("knowledgeC.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(knowledgeSource.path, &db), SQLITE_OK)
        let setupSQL = """
            CREATE TABLE ZSOURCE(Z_PK INTEGER PRIMARY KEY, ZSOURCEID VARCHAR, ZBUNDLEID VARCHAR, ZDEVICEID VARCHAR);
            CREATE TABLE ZSYNCPEER(Z_PK INTEGER PRIMARY KEY, ZDEVICEID VARCHAR, ZMODEL VARCHAR);
            CREATE TABLE ZOBJECT(
                Z_PK INTEGER PRIMARY KEY, ZSTREAMNAME VARCHAR, ZVALUESTRING VARCHAR,
                ZSTARTDATE TIMESTAMP, ZENDDATE TIMESTAMP, ZCREATIONDATE TIMESTAMP,
                ZSECONDSFROMGMT INTEGER, ZSOURCE INTEGER
            );
            INSERT INTO ZSOURCE VALUES(1, 'src', 'com.apple.Safari', NULL);
            INSERT INTO ZOBJECT VALUES(10, '/app/usage', 'com.apple.Safari', 818416800.0, 818416920.0, 818416921.0, -28800, 1);
            """
        XCTAssertEqual(sqlite3_exec(db, setupSQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let legacyReport = try ScreenTimeArchive.sync(source: knowledgeSource, destination: destination, device: device)
        XCTAssertEqual(legacyReport.status, "imported")
        XCTAssertEqual(try scalarInt("PRAGMA user_version"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM app_usage"), 1)

        // Migrate v1 -> v2 via BiomeScreenTimeArchive.
        let seg = buildSEGBv2(records: [
            (1, 818_417_000.0, makeAppInFocusProto(bundleID: "com.mitchellh.ghostty", tsCoreData: 818_417_000.0, starting: true)),
        ])
        _ = try writeSegment("App.InFocus/local/seg1", data: seg)

        let biomeReport = try BiomeScreenTimeArchive.sync(root: biomeRoot, destination: destination, device: device)
        XCTAssertEqual(biomeReport.status, "imported")
        XCTAssertEqual(biomeReport.eventsInserted, 1)
        XCTAssertEqual(try scalarInt("PRAGMA user_version"), 3)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM app_usage"), 1, "existing knowledgeC rows preserved")
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events"), 1)

        // Running ScreenTimeArchive again on schema v3 must succeed AND preserve user_version=3!
        XCTAssertEqual(sqlite3_open(knowledgeSource.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "INSERT INTO ZOBJECT VALUES(11, '/app/usage', 'com.apple.Terminal', 818417100.0, 818417200.0, 818417201.0, -28800, 1);", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let legacyAgain = try ScreenTimeArchive.sync(source: knowledgeSource, destination: destination, device: device)
        XCTAssertEqual(legacyAgain.status, "imported")
        XCTAssertEqual(legacyAgain.changed, 1)
        XCTAssertEqual(try scalarInt("PRAGMA user_version"), 3, "must not downgrade schema v3 back to v1")
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM app_usage"), 2)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events"), 1)
    }

    func testProbeBiomeAndPermissionHandling() throws {
        let t0: Double = 818_416_800.0
        _ = try writeSegment(
            "App.InFocus/local/segA",
            data: buildSEGBv2(records: [(1, t0, makeAppInFocusProto(bundleID: "com.apple.Finder", tsCoreData: t0, starting: true))])
        )
        _ = try writeSegment(
            "App.InFocus/remote/IPHONE-99/segB",
            data: buildSEGBv1(records: [(1, t0 + 5, makeAppInFocusProto(bundleID: "com.apple.MobileSMS", tsCoreData: t0 + 5, starting: true))], magicAtZero: true)
        )

        let probe = BiomeScreenTimeArchive.probe(root: biomeRoot)
        XCTAssertEqual(probe.status, "ok")
        XCTAssertTrue(probe.allStreamDirectories.contains("App.InFocus"))
        let focus = try XCTUnwrap(probe.streams["App.InFocus"])
        XCTAssertTrue(focus.exists)
        XCTAssertEqual(focus.localSegmentCount, 1)
        XCTAssertEqual(focus.remoteDevices["IPHONE-99"], 1)
        XCTAssertEqual(focus.totalParsedEventsInSamples, 2)

        let missing = BiomeScreenTimeArchive.probe(root: directory.appendingPathComponent("does-not-exist"))
        XCTAssertEqual(missing.status, "source_missing")

        if geteuid() != 0 {
            XCTAssertEqual(chmod(biomeRoot.path, 0o000), 0)
            defer { _ = chmod(biomeRoot.path, 0o755) }
            let deniedProbe = BiomeScreenTimeArchive.probe(root: biomeRoot)
            XCTAssertEqual(deniedProbe.status, "full_disk_access_required")
            let deniedSync = try BiomeScreenTimeArchive.sync(root: biomeRoot, destination: destination, device: device)
            XCTAssertEqual(deniedSync.status, "full_disk_access_required")
        }
    }

    func testDeriveIntervalsAndCorruptSEGBSafety() {
        let events: [BiomeScreenTimeArchive.BiomeEvent] = [
            .init(eventUID: "1", stream: "App.InFocus", tsMS: 1_000_000, bundleOrDomain: "com.apple.Safari", isStarting: 1, isRemote: false, deviceID: nil, extraJSON: nil),
            .init(eventUID: "2", stream: "App.InFocus", tsMS: 1_045_000, bundleOrDomain: "com.apple.Safari", isStarting: 0, isRemote: false, deviceID: nil, extraJSON: nil),
            .init(eventUID: "3", stream: "App.InFocus", tsMS: 1_010_000, bundleOrDomain: "com.apple.Safari", isStarting: 1, isRemote: true, deviceID: "IPHONE-1", extraJSON: nil),
            .init(eventUID: "4", stream: "App.InFocus", tsMS: 1_070_000, bundleOrDomain: "com.apple.Safari", isStarting: 0, isRemote: true, deviceID: "IPHONE-1", extraJSON: nil),
        ]
        let intervals = BiomeScreenTimeArchive.deriveIntervals(from: events)
        XCTAssertEqual(intervals.count, 2)
        XCTAssertEqual(intervals.first(where: { !$0.isRemote })?.durationS, 45.0)
        XCTAssertEqual(intervals.first(where: { $0.isRemote })?.durationS, 60.0)

        // Corrupt / truncated inputs must never crash.
        XCTAssertEqual(BiomeScreenTimeArchive.parseSEGB(Data()).records.count, 0)
        XCTAssertEqual(BiomeScreenTimeArchive.parseSEGB(Data("NOT_SEGB_DATA".utf8)).version, 0)
        var corruptV1 = Data(count: 90)
        corruptV1.replaceSubrange(52..<56, with: BiomeScreenTimeArchive.segbMagic)
        corruptV1[56] = 0xFF; corruptV1[57] = 0xFF; corruptV1[58] = 0xFF; corruptV1[59] = 0x7F // giant payload len
        XCTAssertEqual(BiomeScreenTimeArchive.parseSEGB(corruptV1).records.count, 0)

        var corruptV2 = Data(count: 64)
        corruptV2.replaceSubrange(0..<4, with: BiomeScreenTimeArchive.segbMagic)
        corruptV2[4] = 0xFF; corruptV2[5] = 0xFF // absurd entry count
        XCTAssertEqual(BiomeScreenTimeArchive.parseSEGB(corruptV2).records.count, 0)
    }

    func testSEGBv2SealedSegmentSentinelAndScreenTimeAppUsage() throws {
        // Real macOS/iOS sealed SEGB v2 segments end with a rollover sentinel trailer (state=4, endOffset=0).
        let t0: Double = 818_327_000.0
        let unixT0: Double = t0 + BiomeScreenTimeArchive.coreDataEpochOffset
        var stProto1 = Data()
        stProto1.append(pbVarint(field: 1, value: 1))
        stProto1.append(pbDouble(field: 2, value: unixT0))
        stProto1.append(pbString(field: 3, value: "com.google.Chrome"))

        var stProto2 = Data()
        stProto2.append(pbVarint(field: 1, value: 0))
        stProto2.append(pbDouble(field: 2, value: unixT0 + 42.0))
        stProto2.append(pbString(field: 3, value: "com.google.Chrome"))

        // Construct a sealed 4096-byte SEGB v2 segment with 2 written entries + 1 trailing (state=4, endOffset=0) sentinel.
        let fileSize = 4096
        var file = Data(count: fileSize)
        file.replaceSubrange(0..<4, with: BiomeScreenTimeArchive.segbMagic)
        var hdrCount = UInt32(3).littleEndian
        withUnsafeBytes(of: &hdrCount) { file.replaceSubrange(4..<8, with: $0) }
        var hdrTS = t0.bitPattern.littleEndian
        withUnsafeBytes(of: &hdrTS) { file.replaceSubrange(8..<16, with: $0) }

        var relCursor = 0
        var trailers: [(endOffset: UInt32, state: UInt32, ts: Double)] = []
        for (proto, ts) in [(stProto1, t0), (stProto2, t0 + 42.0)] {
            var frame = Data()
            appendUInt32LE(0, to: &frame)
            appendUInt32LE(0, to: &frame)
            frame.append(proto)
            let startAbs = 32 + relCursor
            file.replaceSubrange(startAbs..<(startAbs + frame.count), with: frame)
            let endRel = relCursor + frame.count
            trailers.append((UInt32(endRel), 1, ts))
            relCursor = (endRel + 3) & ~3
        }
        // Closed-segment EOF rollover sentinel
        trailers.append((0, 4, t0 + 100.0))

        for (i, tr) in trailers.enumerated() {
            var raw = Data()
            appendUInt32LE(tr.endOffset, to: &raw)
            appendUInt32LE(tr.state, to: &raw)
            appendDoubleLE(tr.ts, to: &raw)
            let off = fileSize - (i + 1) * 16
            file.replaceSubrange(off..<(off + 16), with: raw)
        }

        _ = try writeSegment("ScreenTime.AppUsage/local/818327000000000", data: file)

        let report = try BiomeScreenTimeArchive.sync(root: biomeRoot, destination: destination, device: device)
        XCTAssertEqual(report.status, "imported")
        XCTAssertEqual(report.eventsInserted, 2)
        XCTAssertEqual(
            try scalarInt("SELECT count(*) FROM biome_events WHERE stream='ScreenTime.AppUsage' AND bundle_or_domain='com.google.Chrome'"),
            2
        )
        XCTAssertEqual(
            try scalarInt("SELECT count(*) FROM biome_events WHERE stream='ScreenTime.AppUsage' AND is_starting=1"),
            1
        )
        XCTAssertEqual(
            try scalarInt("SELECT count(*) FROM biome_events WHERE stream='ScreenTime.AppUsage' AND is_starting=0"),
            1
        )

        // Incremental re-run must skip the sealed segment with 0 new inserts.
        let second = try BiomeScreenTimeArchive.sync(root: biomeRoot, destination: destination, device: device)
        XCTAssertEqual(second.eventsInserted, 0)
        XCTAssertEqual(second.segmentsParsed, 0)
    }

    func testSEGBv2MmapInPlaceAppendWithUnchangedMtimeAndSizeStillImports() throws {
        // Simulate macOS Biome mmap append to a pre-allocated 512 KiB (or 4 KiB) SEGB v2 segment:
        // identical file size AND identical st_mtime before & after appending entry #2.
        let t0: Double = 818_427_600.0
        let fileSize = 4096
        func makeV2File(entries: [(bundle: String, ts: Double, starting: Bool)]) -> Data {
            var file = Data(count: fileSize)
            file.replaceSubrange(0..<4, with: BiomeScreenTimeArchive.segbMagic)
            var hdrCount = UInt32(entries.count).littleEndian
            withUnsafeBytes(of: &hdrCount) { file.replaceSubrange(4..<8, with: $0) }
            var hdrTS = t0.bitPattern.littleEndian
            withUnsafeBytes(of: &hdrTS) { file.replaceSubrange(8..<16, with: $0) }
            var relCursor = 0
            for (i, e) in entries.enumerated() {
                var frame = Data()
                appendUInt32LE(0, to: &frame)
                appendUInt32LE(0, to: &frame)
                frame.append(makeAppInFocusProto(bundleID: e.bundle, tsCoreData: e.ts, starting: e.starting))
                let startAbs = 32 + relCursor
                file.replaceSubrange(startAbs..<(startAbs + frame.count), with: frame)
                let endRel = relCursor + frame.count
                relCursor = (endRel + 3) & ~3

                var tr = Data()
                appendUInt32LE(UInt32(endRel), to: &tr)
                appendUInt32LE(1, to: &tr)
                appendDoubleLE(e.ts, to: &tr)
                let off = fileSize - (i + 1) * 16
                file.replaceSubrange(off..<(off + 16), with: tr)
            }
            return file
        }

        let segURL = try writeSegment(
            "App.InFocus/local/818327085922341",
            data: makeV2File(entries: [("com.google.Chrome", t0, true)])
        )
        var st1 = stat()
        XCTAssertEqual(stat(segURL.path, &st1), 0)

        let first = try BiomeScreenTimeArchive.sync(root: biomeRoot, destination: destination, device: device)
        XCTAssertEqual(first.eventsInserted, 1)

        // Overwrite in-place with 2nd entry (same 4096-byte size) AND restore exact original mtime!
        try makeV2File(entries: [
            ("com.google.Chrome", t0, true),
            ("com.google.Chrome", t0 + 30.0, false),
        ]).write(to: segURL, options: [])
        var times = [st1.st_atimespec, st1.st_mtimespec]
        XCTAssertEqual(utimensat(AT_FDCWD, segURL.path, &times, 0), 0)

        var st2 = stat()
        XCTAssertEqual(stat(segURL.path, &st2), 0)
        XCTAssertEqual(st1.st_size, st2.st_size)
        XCTAssertEqual(st1.st_mtimespec.tv_sec, st2.st_mtimespec.tv_sec)
        XCTAssertEqual(st1.st_mtimespec.tv_nsec, st2.st_mtimespec.tv_nsec)

        let second = try BiomeScreenTimeArchive.sync(root: biomeRoot, destination: destination, device: device)
        XCTAssertEqual(second.eventsInserted, 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events"), 2)
    }

    func testSchemaV2ToV3MigrationPreservesExactRowsNullsAndDeduplicatesFullScan() throws {
        // Seed a real v2 screentime.sqlite with a legacy biome_events TABLE (TEXT PRIMARY KEY).
        let t0: Double = 818_416_800.0
        let tsMS: Int64 = 1_796_724_000_000
        let segName = "0000000818416800"
        let matchingUID = "App.InFocus|local|\(segName)|i0|\(tsMS)"

        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(destination.path, &db), SQLITE_OK)
        let v2SQL = """
            PRAGMA user_version=2;
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            INSERT INTO meta VALUES('device_uuid', '\(device.uuid)');
            INSERT INTO meta VALUES('device_name', '\(device.name)');
            CREATE TABLE biome_segments(path TEXT PRIMARY KEY, mtime_ns INTEGER NOT NULL, size INTEGER NOT NULL, last_offset INTEGER NOT NULL, updated_ms INTEGER NOT NULL);
            CREATE TABLE biome_events(
                event_uid TEXT PRIMARY KEY,
                stream TEXT NOT NULL,
                ts_ms INTEGER NOT NULL,
                bundle_or_domain TEXT NOT NULL,
                is_starting INTEGER,
                is_remote INTEGER NOT NULL,
                device_id TEXT,
                extra_json TEXT,
                imported_ms INTEGER NOT NULL
            );
            INSERT INTO biome_events VALUES('\(matchingUID)', 'App.InFocus', \(tsMS), 'com.mitchellh.ghostty', 1, 0, NULL, '{"launch_reason":"SpringBoard","segb_version":2,"type":1}', 1796724001000);
            INSERT INTO biome_events VALUES('App.WebUsage|IPHONE-1|seg|i1|1796724010000', 'App.WebUsage', 1796724010000, 'example.com', NULL, 1, 'IPHONE-1', NULL, 1796724011000);
            INSERT INTO biome_events VALUES('App.InFocus|IPHONE-1|seg|i2|1796724020000', 'App.InFocus', 1796724020000, 'com.mitchellh.ghostty', 0, 1, 'IPHONE-1', '{"launch_reason":"SpringBoard","segb_version":2,"type":1}', 1796724021000);
            """
        XCTAssertEqual(sqlite3_exec(db, v2SQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        // Write a segment whose first record produces the exact same matchingUID as row 1 above,
        // plus one brand-new record at index 1.
        let segData = buildSEGBv2(records: [
            (1, t0, makeAppInFocusProto(bundleID: "com.mitchellh.ghostty", tsCoreData: t0, starting: true)),
            (1, t0 + 90, makeAppInFocusProto(bundleID: "com.mitchellh.ghostty", tsCoreData: t0 + 90, starting: false)),
        ])
        _ = try writeSegment("App.InFocus/local/\(segName)", data: segData)

        let report = try BiomeScreenTimeArchive.sync(root: biomeRoot, destination: destination, device: device)
        XCTAssertEqual(report.status, "imported")
        // Row 0 already existed in v2 and hashed to the identical uid_hash, so only row 1 should count as inserted!
        XCTAssertEqual(report.eventsInserted, 1)
        XCTAssertEqual(try scalarInt("PRAGMA user_version"), 3)
        XCTAssertEqual(try scalarString("SELECT type FROM sqlite_master WHERE name='biome_events'"), "view")
        XCTAssertEqual(try scalarString("SELECT type FROM sqlite_master WHERE name='biome_events_v3'"), "table")
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events"), 4)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events_v3"), 4)

        // Verify NULL preservation (is_starting IS NULL, device_id IS NULL, extra_json IS NULL).
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events WHERE is_starting IS NULL AND bundle_or_domain='example.com' AND extra_json IS NULL"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events WHERE is_remote=0 AND device_id IS NULL"), 2)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events WHERE is_remote=1 AND device_id='IPHONE-1'"), 2)
        // Verify lookup table deduplication (com.mitchellh.ghostty appears 3 times -> 1 entity row).
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_entities"), 2)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_streams"), 2)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_devices"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_extras"), 1)

        // Full re-scan after v2->v3 migration must produce ZERO duplicate rows.
        let full = try BiomeScreenTimeArchive.sync(root: biomeRoot, destination: destination, device: device, fullScan: true)
        XCTAssertEqual(full.eventsInserted, 0)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events"), 4)
    }

    func testSchemaV2ToV3MigrationPreservesByteDistinctUnicodeAndRejectsCorruptLegacyType() throws {
        // NFC ("e\u{00E9}" = U+00E9) vs NFD ("e\u{0301}") are equal in Swift String but byte-distinct in SQLite BINARY.
        let nfc = "caf\u{00E9}.example"
        let nfd = "cafe\u{0301}.example"
        XCTAssertEqual(nfc, nfd, "Swift String equates NFC and NFD")
        XCTAssertNotEqual(Data(nfc.utf8), Data(nfd.utf8), "UTF-8 bytes are distinct")

        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(destination.path, &db), SQLITE_OK)
        let sql = """
            PRAGMA user_version=2;
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            INSERT INTO meta VALUES('device_uuid', '\(device.uuid)');
            CREATE TABLE biome_segments(path TEXT PRIMARY KEY, mtime_ns INTEGER NOT NULL, size INTEGER NOT NULL, last_offset INTEGER NOT NULL, updated_ms INTEGER NOT NULL);
            CREATE TABLE biome_events(
                event_uid TEXT PRIMARY KEY, stream TEXT NOT NULL, ts_ms INTEGER NOT NULL,
                bundle_or_domain TEXT NOT NULL, is_starting INTEGER, is_remote INTEGER NOT NULL,
                device_id TEXT, extra_json TEXT, imported_ms INTEGER NOT NULL
            );
            INSERT INTO biome_events VALUES('u1', 'App.WebUsage', 1796724000000, '\(nfc)', 1, 0, NULL, NULL, 1796724001000);
            INSERT INTO biome_events VALUES('u2', 'App.WebUsage', 1796724005000, '\(nfd)', 1, 0, NULL, NULL, 1796724006000);
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        _ = try writeSegment("App.InFocus/local/seg", data: buildSEGBv2(records: []))
        _ = try BiomeScreenTimeArchive.sync(root: biomeRoot, destination: destination, device: device)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_entities"), 2, "NFC and NFD must remain byte-distinct lookup rows")
        XCTAssertEqual(try scalarInt("SELECT count(DISTINCT hex(CAST(bundle_or_domain AS BLOB))) FROM biome_events"), 2)

        // Now verify an unsupported non-integer legacy column aborts migration atomically without dropping v2 table!
        let badDest = directory.appendingPathComponent("bad_v2.sqlite")
        var badDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(badDest.path, &badDB), SQLITE_OK)
        let badSQL = """
            PRAGMA user_version=2;
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            INSERT INTO meta VALUES('device_uuid', '\(device.uuid)');
            CREATE TABLE biome_segments(path TEXT PRIMARY KEY, mtime_ns INTEGER NOT NULL, size INTEGER NOT NULL, last_offset INTEGER NOT NULL, updated_ms INTEGER NOT NULL);
            CREATE TABLE biome_events(
                event_uid TEXT PRIMARY KEY, stream TEXT NOT NULL, ts_ms INTEGER NOT NULL,
                bundle_or_domain TEXT NOT NULL, is_starting INTEGER, is_remote INTEGER NOT NULL,
                device_id TEXT, extra_json TEXT, imported_ms INTEGER NOT NULL
            );
            INSERT INTO biome_events VALUES('u-bad', 'App.InFocus', 1796724000000, 'com.bad', 1.5, 0, NULL, NULL, 1796724001000);
            """
        XCTAssertEqual(sqlite3_exec(badDB, badSQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(badDB)

        XCTAssertThrowsError(try BiomeScreenTimeArchive.sync(root: biomeRoot, destination: badDest, device: device))
        var checkDB: OpaquePointer?, stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(badDest.path, &checkDB, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt); sqlite3_close(checkDB) }
        XCTAssertEqual(sqlite3_prepare_v2(checkDB, "SELECT type FROM sqlite_master WHERE name='biome_events'", -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(String(cString: sqlite3_column_text(stmt, 0)), "table", "legacy v2 table must remain intact after rollback")
    }

    func testLooksLikeBundleIDRejectsNumericVersionStrings() {
        XCTAssertFalse(BiomeScreenTimeArchive.looksLikeBundleID("8.25.0"))
        XCTAssertFalse(BiomeScreenTimeArchive.looksLikeBundleID("1.1.35"))
        XCTAssertFalse(BiomeScreenTimeArchive.looksLikeBundleID("1.2026.300"))
        XCTAssertTrue(BiomeScreenTimeArchive.looksLikeBundleID("com.apple.MobileSMS"))
        XCTAssertTrue(BiomeScreenTimeArchive.looksLikeBundleID("dev.AcmeMobile3"))
        XCTAssertTrue(BiomeScreenTimeArchive.looksLikeBundleID("md.obsidian"))
    }

    func testProbeDiscoversRemoteSegmentsAcrossAllRestrictedStreams() throws {
        let seg = buildSEGBv2(records: [])
        _ = try writeSegment("App.InFocus/remote/IPHONE-A/000001", data: seg)
        _ = try writeSegment("Media.NowPlaying/remote/IPHONE-A/000002", data: seg)
        _ = try writeSegment("UserFocus.ComputedMode/remote/IPHONE-A/000003", data: seg)
        _ = try writeSegment("App.WebUsage/local/000004", data: seg)

        let report = BiomeScreenTimeArchive.probe(root: biomeRoot)
        XCTAssertEqual(report.status, "ok")
        XCTAssertEqual(report.remoteStreams["App.InFocus"]?["IPHONE-A"], 1)
        XCTAssertEqual(report.remoteStreams["Media.NowPlaying"]?["IPHONE-A"], 1)
        XCTAssertEqual(report.remoteStreams["UserFocus.ComputedMode"]?["IPHONE-A"], 1)
        XCTAssertNil(report.remoteStreams["App.WebUsage"])
    }

    func testMediaNowPlayingAndDeviceBluetoothDecodingAndSync() throws {
        let t0: Double = 818_420_000.0
        var outDev = Data()
        outDev.append(pbVarint(field: 1, value: 1))
        outDev.append(pbString(field: 3, value: "AirPods-UID-1"))
        var outDevField = Data()
        appendVarint(UInt64((14 << 3) | 2), to: &outDevField)
        appendVarint(UInt64(outDev.count), to: &outDevField)
        outDevField.append(outDev)

        var npPlaying = Data()
        npPlaying.append(pbString(field: 1, value: "track-1"))
        npPlaying.append(pbDouble(field: 2, value: t0))
        npPlaying.append(pbVarint(field: 3, value: 1)) // playing
        npPlaying.append(pbString(field: 4, value: "Discovery"))
        npPlaying.append(pbString(field: 5, value: "Daft Punk"))
        npPlaying.append(pbVarint(field: 6, value: 320))
        npPlaying.append(pbString(field: 8, value: "One More Time"))
        npPlaying.append(pbVarint(field: 9, value: 45))
        npPlaying.append(pbString(field: 10, value: "Audio"))
        npPlaying.append(outDevField)
        npPlaying.append(pbString(field: 15, value: "com.spotify.client"))

        var npPaused = Data()
        npPaused.append(pbString(field: 1, value: "track-1"))
        npPaused.append(pbDouble(field: 2, value: t0 + 180))
        npPaused.append(pbVarint(field: 3, value: 2)) // paused
        npPaused.append(pbString(field: 8, value: "One More Time"))
        npPaused.append(pbString(field: 15, value: "com.spotify.client"))

        let npSeg = buildSEGBv2(records: [
            (1, t0, npPlaying),
            (1, t0 + 180, npPaused),
        ])
        _ = try writeSegment("Media.NowPlaying/remote/IPHONE-1/000001", data: npSeg)

        var btConnected = Data()
        btConnected.append(pbString(field: 1, value: "AA:BB:CC:DD:EE:FF"))
        btConnected.append(pbString(field: 2, value: "Alex's AirPods Pro"))
        btConnected.append(pbVarint(field: 3, value: 8212))
        btConnected.append(pbVarint(field: 4, value: 1)) // starting = true
        btConnected.append(pbVarint(field: 5, value: 1))
        btConnected.append(pbVarint(field: 6, value: 92))
        btConnected.append(pbVarint(field: 7, value: 88))
        btConnected.append(pbVarint(field: 8, value: 90))
        btConnected.append(pbVarint(field: 9, value: 1)) // appleAudioDevice
        btConnected.append(pbVarint(field: 10, value: 1)) // userWearing
        btConnected.append(pbVarint(field: 11, value: 76))

        // Proto3 omits field 4 when starting == false (disconnected).
        var btDisconnected = Data()
        btDisconnected.append(pbString(field: 1, value: "AA:BB:CC:DD:EE:FF"))
        btDisconnected.append(pbString(field: 2, value: "Alex's AirPods Pro"))
        btDisconnected.append(pbVarint(field: 9, value: 1))

        let btSeg = buildSEGBv2(records: [
            (1, t0 + 10, btConnected),
            (1, t0 + 610, btDisconnected),
        ])
        _ = try writeSegment("Device.Wireless.Bluetooth/remote/IPHONE-1/000002", data: btSeg)

        let report = try BiomeScreenTimeArchive.sync(root: biomeRoot, destination: destination, device: device)
        XCTAssertEqual(report.status, "imported")
        XCTAssertEqual(report.eventsInserted, 4)
        XCTAssertEqual(report.remoteEventsInserted, 4)

        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events WHERE stream='Media.NowPlaying' AND is_remote=1 AND device_id='IPHONE-1'"), 2)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events WHERE stream='Media.NowPlaying' AND bundle_or_domain='com.spotify.client' AND is_starting=1"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events WHERE stream='Media.NowPlaying' AND is_starting=0"), 1)
        let npExtra = try scalarString("SELECT extra_json FROM biome_events WHERE stream='Media.NowPlaying' AND is_starting=1")
        XCTAssertTrue(npExtra?.contains("One More Time") == true)
        XCTAssertTrue(npExtra?.contains("Daft Punk") == true)
        XCTAssertTrue(npExtra?.contains("AirPods-UID-1") == true)

        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events WHERE stream='Device.Wireless.Bluetooth' AND is_remote=1 AND device_id='IPHONE-1'"), 2)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events WHERE stream='Device.Wireless.Bluetooth' AND bundle_or_domain=\"Alex's AirPods Pro\" AND is_starting=1"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM biome_events WHERE stream='Device.Wireless.Bluetooth' AND bundle_or_domain=\"Alex's AirPods Pro\" AND is_starting=0"), 1)
        let btExtra = try scalarString("SELECT extra_json FROM biome_events WHERE stream='Device.Wireless.Bluetooth' AND is_starting=1")
        XCTAssertTrue(btExtra?.contains("AA:BB:CC:DD:EE:FF") == true)
        XCTAssertTrue(btExtra?.contains("\"user_wearing\":true") == true)
        XCTAssertTrue(btExtra?.contains("\"battery_case\":92") == true)
    }
}
