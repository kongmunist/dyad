import CSQLite
import Foundation
import XCTest
@testable import DyadCore

final class AIPromptArchiveTests: XCTestCase {
    private var tempDir: URL!
    private let device = DeviceIdentity(uuid: "test-device-uuid-prompts", name: "test-mac")

    override func setUpWithError() throws {
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("dyad-ai-prompts-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func buildCaptainDB(at url: URL) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE panes(id INTEGER PRIMARY KEY, kind TEXT, label TEXT, cwd TEXT, model_id TEXT);
        CREATE TABLE messages(
            id INTEGER PRIMARY KEY, session_type TEXT, session_id INTEGER,
            role TEXT, content TEXT, tool_name TEXT, tool_input TEXT, model TEXT, created_at TEXT
        );
        INSERT INTO panes VALUES (1, 'captain', 'Captain', '/Users/demo', 'neon');
        INSERT INTO panes VALUES (8, 'shepherd', 'webapp', '/Users/demo/webapp', 'opus');
        INSERT INTO panes VALUES (23, 'helper', 'Helper #1', '/Users/demo', 'neon');

        INSERT INTO messages VALUES (1, 'pane', 1, 'user', 'Check test latency across builds', NULL, NULL, 'neon', '2026-12-29T10:00:00.123Z');
        INSERT INTO messages VALUES (2, 'pane', 1, 'assistant', 'Sure, checking now.', NULL, NULL, 'neon', '2026-12-29T10:00:02.000Z');
        INSERT INTO messages VALUES (3, 'pane', 1, 'user', 'Parallel question while busy', 'routed_to_helper', '{"helperId":23}', 'neon', '2026-12-29T10:05:00.000Z');
        INSERT INTO messages VALUES (4, 'pane', 23, 'user', 'Parallel question while busy', NULL, NULL, 'neon', '2026-12-29T10:05:00.050Z');
        INSERT INTO messages VALUES (5, 'pane', 23, 'user', 'Follow-up directly inside helper', NULL, NULL, 'neon', '2026-12-29T10:06:00.000Z');
        INSERT INTO messages VALUES (6, 'pane', 8, 'user', '[Decision #10 answered: Ship release?]', NULL, NULL, 'opus', '2026-12-29T10:07:00.000Z');
        INSERT INTO messages VALUES (7, 'pane', 8, 'user', '[Scheduled Task #2] Run nightly audit', NULL, NULL, 'opus', '2026-12-29T10:08:00.000Z');
        INSERT INTO messages VALUES (8, 'pane', 8, 'user', 'From P6 (captain): Heads up on icon', NULL, NULL, 'opus', '2026-12-29T10:09:00.000Z');
        INSERT INTO messages VALUES (9, 'pane', 8, 'user', 'Refactor the router tests cleanly', NULL, NULL, 'opus', '2026-12-29T10:10:00.000Z');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    func testAllFourSourcesIngestDeduplicateAndComputeMetrics() throws {
        let capDB = tempDir.appendingPathComponent("captain.db")
        try buildCaptainDB(at: capDB)

        let claudeURL = tempDir.appendingPathComponent("claude_history.jsonl")
        let claudeLines = [
            #"{"display":"explain how zstd framing works\nin detail","pastedContents":{"1":{"content":"abc"}},"timestamp":1798183565055,"project":"/Users/demo/repo","sessionId":"cl-sess-1"}"#,
            #"{"display":"/compact","pastedContents":{},"timestamp":1798183599000,"project":"/Users/demo/repo","sessionId":"cl-sess-1"}"#,
        ].joined(separator: "\n") + "\n"
        try claudeLines.write(to: claudeURL, atomically: true, encoding: .utf8)

        let codexURL = tempDir.appendingPathComponent("codex_history.jsonl")
        let codexLines = [
            #"{"session_id":"cx-sess-1","ts":1798070149,"text":"write unit tests for parser"}"#,
            #"{"session_id":"cx-sess-1","ts":1798070180,"text":"   "}"#, // blank skipped
        ].joined(separator: "\n") + "\n"
        try codexLines.write(to: codexURL, atomically: true, encoding: .utf8)

        let agyURL = tempDir.appendingPathComponent("agy_history.jsonl")
        let agyLines = #"{"display":"benchmark sqlite wal mode 🚀","timestamp":1798542853275,"workspace":"/Users/demo/dyad","conversationId":"agy-conv-1"}"# + "\n"
        try agyLines.write(to: agyURL, atomically: true, encoding: .utf8)

        let dest = tempDir.appendingPathComponent("prompts/prompts.sqlite")
        let sources = AIPromptArchive.Sources(
            captainDB: capDB,
            claudeHistory: claudeURL,
            codexHistory: codexURL,
            antigravityHistory: agyURL
        )

        let r1 = try AIPromptArchive.sync(sources: sources, destination: dest, device: device)
        XCTAssertEqual(r1.status, "imported")
        // Captain: 8 user rows (assistant id=2 ignored) + Claude: 2 + Codex: 1 (blank skipped) + Antigravity: 1 = 12
        XCTAssertEqual(r1.inserted, 12)
        XCTAssertEqual(r1.totalArchived, 12)
        XCTAssertFalse(r1.hasMore)

        // Verify stored classification, deduplication, and metrics
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dest.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }

        func queryRows(_ sql: String) -> [[String: Any]] {
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            var rows: [[String: Any]] = []
            let count = sqlite3_column_count(stmt)
            while sqlite3_step(stmt) == SQLITE_ROW {
                var row: [String: Any] = [:]
                for i in 0..<count {
                    let name = String(cString: sqlite3_column_name(stmt, i))
                    switch sqlite3_column_type(stmt, i) {
                    case SQLITE_INTEGER: row[name] = sqlite3_column_int64(stmt, i)
                    case SQLITE_TEXT: row[name] = String(cString: sqlite3_column_text(stmt, i))
                    default: break
                    }
                }
                rows.append(row)
            }
            return rows
        }

        // Check Captain routed_to_helper kept as human (id=3) while helper mirror (id=4) marked helper_mirror & is_human=0
        let capRows = Dictionary(uniqueKeysWithValues: queryRows("SELECT prompt_id, origin, is_human, pane_label FROM prompts WHERE source='captain'").map { ($0["prompt_id"] as! String, $0) })
        XCTAssertEqual(capRows["captain:1"]?["origin"] as? String, "captain_chat")
        XCTAssertEqual(capRows["captain:1"]?["is_human"] as? Int64, 1)
        XCTAssertEqual(capRows["captain:3"]?["origin"] as? String, "captain_routed_to_helper")
        XCTAssertEqual(capRows["captain:3"]?["is_human"] as? Int64, 1)
        XCTAssertEqual(capRows["captain:4"]?["origin"] as? String, "helper_mirror")
        XCTAssertEqual(capRows["captain:4"]?["is_human"] as? Int64, 0)
        XCTAssertEqual(capRows["captain:5"]?["origin"] as? String, "helper_chat")
        XCTAssertEqual(capRows["captain:5"]?["is_human"] as? Int64, 1)
        XCTAssertEqual(capRows["captain:6"]?["origin"] as? String, "decision_answer")
        XCTAssertEqual(capRows["captain:6"]?["is_human"] as? Int64, 0)
        XCTAssertEqual(capRows["captain:7"]?["origin"] as? String, "scheduled_task")
        XCTAssertEqual(capRows["captain:7"]?["is_human"] as? Int64, 0)
        XCTAssertEqual(capRows["captain:8"]?["origin"] as? String, "peer_message")
        XCTAssertEqual(capRows["captain:8"]?["is_human"] as? Int64, 0)
        XCTAssertEqual(capRows["captain:9"]?["origin"] as? String, "pane_chat")
        XCTAssertEqual(capRows["captain:9"]?["is_human"] as? Int64, 1)

        // Check Claude multiline + pastedContents + slash command
        let clRows = queryRows("SELECT word_count, line_count, is_slash_command, has_pasted_content, cwd FROM prompts WHERE source='claude_code' ORDER BY epoch_ms ASC")
        XCTAssertEqual(clRows.count, 2)
        XCTAssertEqual(clRows[0]["word_count"] as? Int64, 7)
        XCTAssertEqual(clRows[0]["line_count"] as? Int64, 2)
        XCTAssertEqual(clRows[0]["is_slash_command"] as? Int64, 0)
        XCTAssertEqual(clRows[0]["has_pasted_content"] as? Int64, 1)
        XCTAssertEqual(clRows[0]["cwd"] as? String, "/Users/demo/repo")
        XCTAssertEqual(clRows[1]["is_slash_command"] as? Int64, 1)
        XCTAssertEqual(clRows[1]["has_pasted_content"] as? Int64, 0)

        // Check Codex seconds -> ms normalization
        let cxRows = queryRows("SELECT epoch_ms, word_count, session_id FROM prompts WHERE source='codex'")
        XCTAssertEqual(cxRows.count, 1)
        XCTAssertEqual(cxRows[0]["epoch_ms"] as? Int64, 1_798_070_149_000)
        XCTAssertEqual(cxRows[0]["word_count"] as? Int64, 5)
        XCTAssertEqual(cxRows[0]["session_id"] as? String, "cx-sess-1")

        // Check Antigravity UTF-8 emoji + workspace
        let agyRows = queryRows("SELECT epoch_ms, word_count, cwd, session_id FROM prompts WHERE source='antigravity'")
        XCTAssertEqual(agyRows.count, 1)
        XCTAssertEqual(agyRows[0]["epoch_ms"] as? Int64, 1_798_542_853_275)
        XCTAssertEqual(agyRows[0]["word_count"] as? Int64, 5)
        XCTAssertEqual(agyRows[0]["cwd"] as? String, "/Users/demo/dyad")
        XCTAssertEqual(agyRows[0]["session_id"] as? String, "agy-conv-1")

        // 2. Immediate re-sync must be a fast no-op across all 4 sources
        let r2 = try AIPromptArchive.sync(sources: sources, destination: dest, device: device)
        XCTAssertEqual(r2.inserted, 0)
        XCTAssertEqual(r2.scanned, 0)
        XCTAssertEqual(r2.bySource["captain"]?.status, "up_to_date")
        XCTAssertEqual(r2.bySource["claude_code"]?.status, "up_to_date")
        XCTAssertEqual(r2.bySource["codex"]?.status, "up_to_date")
        XCTAssertEqual(r2.bySource["antigravity"]?.status, "up_to_date")

        // 3. Append a partial line to Codex, sync (should not lose partial), then finish the line & sync again
        let fh = try FileHandle(forWritingTo: codexURL)
        try fh.seekToEnd()
        fh.write(Data(#"{"session_id":"cx-sess-2","ts":1798070999,"text":"part"#.utf8))
        try fh.close()
        let r3 = try AIPromptArchive.sync(sources: sources, destination: dest, device: device)
        XCTAssertEqual(r3.inserted, 0)

        let fh2 = try FileHandle(forWritingTo: codexURL)
        try fh2.seekToEnd()
        fh2.write(Data("ial line completed\"}\n".utf8))
        try fh2.close()
        let r4 = try AIPromptArchive.sync(sources: sources, destination: dest, device: device)
        XCTAssertEqual(r4.inserted, 1)
        XCTAssertEqual(r4.totalArchived, 13)
    }

    func testMissingSourcesAndDeviceOwnershipGuard() throws {
        let dest = tempDir.appendingPathComponent("prompts/prompts.sqlite")
        let missing = AIPromptArchive.Sources(
            captainDB: tempDir.appendingPathComponent("no-captain.db"),
            claudeHistory: tempDir.appendingPathComponent("no-claude.jsonl"),
            codexHistory: tempDir.appendingPathComponent("no-codex.jsonl"),
            antigravityHistory: tempDir.appendingPathComponent("no-agy.jsonl")
        )
        let r = try AIPromptArchive.sync(sources: missing, destination: dest, device: device)
        XCTAssertEqual(r.status, "source_missing")
        XCTAssertEqual(r.totalArchived, 0)

        // Different device UUID must be rejected
        let otherDevice = DeviceIdentity(uuid: "different-device-uuid", name: "other-mac")
        XCTAssertThrowsError(try AIPromptArchive.sync(sources: missing, destination: dest, device: otherDevice))
    }
}
