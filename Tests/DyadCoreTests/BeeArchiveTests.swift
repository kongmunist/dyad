import CSQLite
import Foundation
import XCTest
@testable import DyadCore

final class BeeArchiveTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bee-archive-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func testDevice(_ uuid: String = "TEST-DEVICE-BEE-001") -> DeviceIdentity {
        DeviceIdentity(uuid: uuid, name: "TestMac", computerName: "TestMac", localHostName: "TestMac.local")
    }

    private func jsonData(_ obj: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    }

    private func queryInt(_ dbURL: URL, _ sql: String) -> Int64 {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        return sqlite3_column_int64(stmt, 0)
    }

    private func queryText(_ dbURL: URL, _ sql: String) -> String? {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: ptr)
    }

    func testBackfillAndDailyIncrementalSync() throws {
        let dest = tempDir.appendingPathComponent("bee/bee.sqlite")
        let device = testDevice()
        var phase = 1
        var seenCommands: [[String]] = []

        let transport: BeeArchive.CLITransport = { _, args, _ in
            seenCommands.append(args)
            if args == ["me", "--json"] {
                return (self.jsonData(["id": 34863, "first_name": "Alex", "last_name": "C.", "timezone": "America/Los_Angeles"]), Data(), 0)
            }
            if args.first == "changed" {
                if phase == 1 {
                    return (self.jsonData([
                        "meta": ["next_cursor": "v1-1000", "updated": false],
                        "facts": [],
                        "todos": [],
                        "dailies": [],
                        "conversations": [],
                        "journals": [],
                    ]), Data(), 0)
                } else {
                    XCTAssertTrue(args.contains("--cursor"))
                    XCTAssertTrue(args.contains("v1-1000"))
                    return (self.jsonData([
                        "meta": ["next_cursor": "v1-2000", "updated": true],
                        "facts": [[
                            "id": 202,
                            "text": "Prefers daily Bee syncs",
                            "tags": ["preferences"],
                            "created_at": 1797240000000,
                            "confirmed": false,
                            "timezone": "America/Los_Angeles",
                        ]],
                        "todos": [[
                            "id": 301,
                            "text": "Ship Bee integration",
                            "completed": true,
                            "created_at": 1797240001000,
                        ]],
                        "dailies": [],
                        "conversations": [[
                            "id": 1002,
                            "start_time": 1797240100000,
                            "end_time": 1797240160000,
                            "device_type": "bee_pioneer",
                            "state": "COMPLETED",
                            "short_summary": "Incremental chat",
                            "summary": "Discussed Bee incremental sync.",
                            "created_at": 1797240100000,
                            "updated_at": 1797240165000,
                            "transcriptions": [[
                                "id": 9002,
                                "realtime": false,
                                "utterances": [
                                    [
                                        "id": 5003,
                                        "realtime": false,
                                        "start": 0.5,
                                        "end": 3.2,
                                        "spoken_at": 1797240100500,
                                        "speaker": "Alex",
                                        "text": "Daily cadence is fine.",
                                        "created_at": 1797240165000,
                                    ],
                                ],
                            ]],
                        ]],
                        "journals": [[
                            "id": 401,
                            "title": "Evening Reflection",
                            "text": "Good progress today.",
                            "created_at": 1797240200000,
                        ]],
                    ]), Data(), 0)
                }
            }
            if args.prefix(2) == ["conversations", "list"] {
                return (self.jsonData([
                    "conversations": [[
                        "id": 1001,
                        "start_time": 1797201000000,
                        "end_time": 1797202000000,
                        "device_type": "unknown",
                        "state": "COMPLETED",
                        "short_summary": "Initial chat",
                        "summary": "Full summary text",
                        "created_at": 1797201000000,
                        "updated_at": 1797202010000,
                        "utterances_count": 2,
                    ]],
                    "next_cursor": NSNull(),
                ]), Data(), 0)
            }
            if args == ["conversations", "get", "1001", "--json"] {
                return (self.jsonData([
                    "conversation": [
                        "id": 1001,
                        "start_time": 1797201000000,
                        "end_time": 1797202000000,
                        "device_type": "unknown",
                        "state": "COMPLETED",
                        "short_summary": "Initial chat",
                        "summary": "Full summary text",
                        "created_at": 1797201000000,
                        "updated_at": 1797202010000,
                        "primary_location": [
                            "address": "San Francisco, CA",
                            "latitude": 37.75,
                            "longitude": -122.40,
                        ],
                        "suggested_links": ["https://docs.bee.computer"],
                        "transcriptions": [[
                            "id": 9001,
                            "realtime": false,
                            "utterances": [
                                [
                                    "id": 5001,
                                    "realtime": false,
                                    "start": 1.0,
                                    "end": 4.0,
                                    "spoken_at": 1797201001000,
                                    "speaker": "Speaker 1",
                                    "text": "Hello from Bee wearable",
                                    "created_at": 1797202005000,
                                ],
                                [
                                    "id": 5002,
                                    "realtime": false,
                                    "start": 4.5,
                                    "end": 6.0,
                                    "spoken_at": 1797201004500,
                                    "speaker": "Speaker 2",
                                    "text": "Sounds great",
                                    "created_at": 1797202006000,
                                ],
                            ],
                        ]],
                    ],
                ]), Data(), 0)
            }
            if args.prefix(2) == ["daily", "list"] {
                return (self.jsonData([
                    "daily_summaries": [[
                        "id": 701,
                        "date": "1797120000000",
                        "date_time": 1797235199999,
                        "short_summary": "Productive day",
                        "summary": "Detailed daily summary",
                        "conversations_count": 1,
                        "created_at": 1797220987606,
                    ]],
                    "next_cursor": NSNull(),
                ]), Data(), 0)
            }
            if args.prefix(2) == ["facts", "list"] {
                if args.contains("--unconfirmed") {
                    return (self.jsonData([
                        "facts": [[
                            "id": 201,
                            "text": "Builds health wearables",
                            "tags": ["health", "technology"],
                            "created_at": 1797202302134,
                            "confirmed": false,
                        ]],
                        "next_cursor": NSNull(),
                    ]), Data(), 0)
                }
                return (self.jsonData(["facts": [], "next_cursor": NSNull()]), Data(), 0)
            }
            if args.prefix(2) == ["todos", "list"] {
                return (self.jsonData(["todos": [], "next_cursor": NSNull()]), Data(), 0)
            }
            if args.prefix(2) == ["journals", "list"] {
                return (self.jsonData(["journals": [], "next_cursor": NSNull()]), Data(), 0)
            }
            if args.prefix(2) == ["insights", "list"] {
                let items: [[String: Any]] = phase == 1
                    ? [[
                        "id": 801,
                        "title": "Sleep trend",
                        "description": "Deep sleep recovered well.",
                        "suggested_actions": ["Keep tracking"],
                        "generated_at": 1797167184627,
                        "timezone": "America/Los_Angeles",
                    ]]
                    : [
                        [
                            "id": 802,
                            "title": "New insight",
                            "description": "Fresh daily pattern.",
                            "suggested_actions": [],
                            "generated_at": 1797241000000,
                            "timezone": "America/Los_Angeles",
                        ],
                        [
                            "id": 801,
                            "title": "Sleep trend",
                            "description": "Deep sleep recovered well.",
                            "suggested_actions": ["Keep tracking"],
                            "generated_at": 1797167184627,
                            "timezone": "America/Los_Angeles",
                        ],
                    ]
                return (self.jsonData(["insights": items, "next_cursor": NSNull()]), Data(), 0)
            }
            if args.prefix(2) == ["locations", "recent"] {
                if let idx = args.firstIndex(of: "--limit"), idx + 1 < args.count, let lim = Int(args[idx + 1]) {
                    XCTAssertLessThanOrEqual(lim, 100, "Bee locations API caps --limit at 100")
                }
                return (self.jsonData([
                    "visits": [[
                        "visit_id": "visit-1",
                        "start_at": 1797236932776,
                        "end_at": 1797237343638,
                        "duration_ms": 410862,
                        "latitude": 37.7459,
                        "longitude": -122.3999,
                        "sample_count": 10,
                        "address": "San Francisco, CA",
                        "source_device_ids": [],
                    ]],
                ]), Data(), 0)
            }
            XCTFail("Unexpected CLI args: \(args)")
            return (Data(), Data(), 1)
        }

        // Pass 1: Initial backfill
        let r1 = try BeeArchive.sync(destination: dest, device: device, timeBudget: 15.0, transport: transport)
        XCTAssertEqual(r1.status, "imported")
        XCTAssertEqual(r1.mode, "backfill")
        XCTAssertEqual(r1.stage, "done")
        XCTAssertFalse(r1.hasMore)
        XCTAssertEqual(r1.utterancesSaved, 2)
        XCTAssertEqual(r1.dailiesSaved, 1)
        XCTAssertEqual(r1.factsSaved, 1)
        XCTAssertEqual(r1.insightsSaved, 1)
        XCTAssertEqual(r1.locationsSaved, 1)

        XCTAssertEqual(queryInt(dest, "SELECT COUNT(*) FROM bee_conversations"), 1)
        XCTAssertEqual(queryInt(dest, "SELECT word_count FROM bee_conversations WHERE conversation_id=1001"), 6)
        XCTAssertEqual(queryInt(dest, "SELECT speaker_count FROM bee_conversations WHERE conversation_id=1001"), 2)
        XCTAssertEqual(queryInt(dest, "SELECT duration_ms FROM bee_conversations WHERE conversation_id=1001"), 1_000_000)
        XCTAssertEqual(queryText(dest, "SELECT primary_location_address FROM bee_conversations WHERE conversation_id=1001"), "San Francisco, CA")
        XCTAssertEqual(queryInt(dest, "SELECT COUNT(*) FROM bee_utterances"), 2)

        let state = BeeArchive.readSyncState(at: dest)
        XCTAssertEqual(state?.isBackfillComplete, true)
        XCTAssertNotNil(state?.lastSyncMS)

        // Pass 2: Daily incremental sync
        phase = 2
        let r2 = try BeeArchive.sync(destination: dest, device: device, timeBudget: 15.0, transport: transport)
        XCTAssertEqual(r2.status, "imported")
        XCTAssertEqual(r2.mode, "incremental")
        XCTAssertFalse(r2.hasMore)
        XCTAssertEqual(r2.conversationsSaved, 1)
        XCTAssertEqual(r2.utterancesSaved, 1)
        XCTAssertEqual(r2.factsSaved, 1)
        XCTAssertEqual(r2.todosSaved, 1)
        XCTAssertEqual(r2.journalsSaved, 1)
        XCTAssertEqual(r2.insightsSaved, 1)
        XCTAssertEqual(r2.locationsSaved, 0) // unchanged visit-1

        XCTAssertEqual(queryInt(dest, "SELECT COUNT(*) FROM bee_conversations"), 2)
        XCTAssertEqual(queryInt(dest, "SELECT COUNT(*) FROM bee_utterances"), 3)
        XCTAssertEqual(queryInt(dest, "SELECT COUNT(*) FROM bee_facts"), 2)
        XCTAssertEqual(queryInt(dest, "SELECT COUNT(*) FROM bee_todos"), 1)
        XCTAssertEqual(queryInt(dest, "SELECT COUNT(*) FROM bee_journals"), 1)
        XCTAssertEqual(queryInt(dest, "SELECT COUNT(*) FROM bee_insights"), 2)
        XCTAssertEqual(queryText(dest, "SELECT value FROM meta WHERE key='changes_cursor'"), "v1-2000")
    }

    func testUnauthenticatedDoesNotCreateDatabase() throws {
        let dest = tempDir.appendingPathComponent("bee/bee.sqlite")
        let transport: BeeArchive.CLITransport = { _, _, _ in
            (Data(), Data("Not logged in. Run \"bee login\" first.\n".utf8), 1)
        }
        let report = try BeeArchive.sync(destination: dest, device: testDevice(), transport: transport)
        XCTAssertEqual(report.status, "unauthenticated")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
    }

    func testRejectsAnotherDevicesArchive() throws {
        let dest = tempDir.appendingPathComponent("bee/bee.sqlite")
        let transport: BeeArchive.CLITransport = { _, args, _ in
            if args == ["me", "--json"] {
                return (self.jsonData(["id": 1, "first_name": "A"]), Data(), 0)
            }
            if args.first == "changed" {
                return (self.jsonData(["meta": ["next_cursor": "v1-1"], "facts": [], "todos": [], "dailies": [], "conversations": [], "journals": []]), Data(), 0)
            }
            if args.prefix(2) == ["conversations", "list"] { return (self.jsonData(["conversations": [], "next_cursor": NSNull()]), Data(), 0) }
            if args.prefix(2) == ["daily", "list"] { return (self.jsonData(["daily_summaries": [], "next_cursor": NSNull()]), Data(), 0) }
            if args.prefix(2) == ["facts", "list"] { return (self.jsonData(["facts": [], "next_cursor": NSNull()]), Data(), 0) }
            if args.prefix(2) == ["todos", "list"] { return (self.jsonData(["todos": [], "next_cursor": NSNull()]), Data(), 0) }
            if args.prefix(2) == ["journals", "list"] { return (self.jsonData(["journals": [], "next_cursor": NSNull()]), Data(), 0) }
            if args.prefix(2) == ["insights", "list"] { return (self.jsonData(["insights": [], "next_cursor": NSNull()]), Data(), 0) }
            if args.prefix(2) == ["locations", "recent"] { return (self.jsonData(["visits": []]), Data(), 0) }
            return (Data(), Data(), 1)
        }
        _ = try BeeArchive.sync(destination: dest, device: testDevice("DEVICE-A"), transport: transport)
        XCTAssertThrowsError(try BeeArchive.sync(destination: dest, device: testDevice("DEVICE-B"), transport: transport))
    }

    func testResolveCLIFindsNativeBinaryInNVM() throws {
        let fakeHome = tempDir.appendingPathComponent("fakehome", isDirectory: true)
        #if arch(arm64)
        let platformDir = "mac-arm64"
        #else
        let platformDir = "mac-x64"
        #endif
        let native = fakeHome.appendingPathComponent(".nvm/versions/node/v24.16.0/lib/node_modules/@beeai/cli/dist/platforms/\(platformDir)/bee")
        try FileManager.default.createDirectory(at: native.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: native)
        chmod(native.path, 0o755)

        let resolved = BeeArchive.resolveCLI(config: BeeArchive.Config(), environment: [:], homeDirectory: fakeHome)
        XCTAssertEqual(resolved?.standardizedFileURL.path, native.standardizedFileURL.path)
    }
}
