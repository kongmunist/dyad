import XCTest
import CSQLite
import Darwin
@testable import DyadCore

final class GranolaArchiveTests: XCTestCase {
    private var directory: URL!
    private var exportDir: URL!
    private var downloadsDir: URL!
    private var destination: URL!
    private let device = DeviceIdentity(uuid: "test-granola-device", name: "test-mac")

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GranolaArchiveTest-\(UUID().uuidString)", isDirectory: true)
        exportDir = directory.appendingPathComponent("exports", isDirectory: true)
        downloadsDir = directory.appendingPathComponent("Downloads", isDirectory: true)
        destination = directory.appendingPathComponent("granola/notes.sqlite")
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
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

    private func jsonData(_ obj: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    }

    // MARK: - 1. Unconfigured Clean Skip

    func testUnconfiguredReturnsCleanlyWithoutCreatingDatabase() throws {
        let config = GranolaArchive.Config(
            apiKey: nil,
            exportDirs: [exportDir],
            downloadsDir: downloadsDir
        )
        let report = try GranolaArchive.sync(
            config: config,
            destination: destination,
            device: device
        )
        XCTAssertEqual(report.status, "unconfigured")
        XCTAssertEqual(report.sourceMode, "none")
        XCTAssertEqual(report.notesScanned, 0)
        XCTAssertEqual(report.notesChanged, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path), "must not create an empty SQLite file when unconfigured")
    }

    // MARK: - 2. Mocked Public REST API v1 (Pagination, Transcripts, Incremental Cursor, 401/429 & Token Redaction)

    func testMockedPublicAPIPaginationTranscriptsIncrementalAndErrorHandling() throws {
        let secretToken = "grn_live_super_secret_token_987654321"
        let config = GranolaArchive.Config(
            apiKey: secretToken,
            apiBaseURL: "https://public-api.granola.ai/v1",
            includeTranscript: true,
            exportDirs: [exportDir],
            downloadsDir: downloadsDir,
            pageSize: 2
        )

        var requestedPaths: [String] = []
        var listQueries: [String] = []
        var detailRequests: [String] = []

        let transport: GranolaArchive.HTTPTransport = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(secretToken)")
            let url = try XCTUnwrap(request.url)
            let path = url.path
            let query = url.query ?? ""
            requestedPaths.append(path)

            if path == "/v1/notes" {
                listQueries.append(query)
                if query.contains("cursor=cursor-page-2") {
                    let body: [String: Any] = [
                        "notes": [
                            [
                                "id": "note-2",
                                "title": "Investor Check-in",
                                "created_at": "2026-12-08T16:00:00Z",
                                "updated_at": "2026-12-08T16:30:00Z",
                            ]
                        ],
                        "pagination": [
                            "has_more": false
                        ]
                    ]
                    return (try self.jsonData(body), 200, ["content-type": "application/json"])
                } else {
                    let body: [String: Any] = [
                        "notes": [
                            [
                                "id": "note-1",
                                "title": "Acme Product Sync",
                                "created_at": "2026-12-08T10:00:00Z",
                                "updated_at": "2026-12-08T10:45:00Z",
                            ]
                        ],
                        "next_cursor": "cursor-page-2",
                        "has_more": true
                    ]
                    return (try self.jsonData(body), 200, ["content-type": "application/json"])
                }
            }

            if path == "/v1/notes/note-1" {
                detailRequests.append("\(path)?\(query)")
                XCTAssertTrue(query.contains("include=transcript"))
                let body: [String: Any] = [
                    "id": "note-1",
                    "title": "Acme Product Sync",
                    "created_at": "2026-12-08T10:00:00Z",
                    "updated_at": "2026-12-08T10:45:00Z",
                    "url": "https://notes.granola.ai/d/note-1",
                    "calendar_event": [
                        "id": "cal-evt-99",
                        "attendees": [
                            ["name": "Alex Chen", "email": "alex@example.com"],
                            ["name": "Alex Chen", "email": "alex@example.com"],
                        ]
                    ],
                    "attendees": [
                        ["name": "Alex Chen", "email": "alex@example.com"]
                    ],
                    "folders": [["name": "Product"], ["name": "Weekly"]],
                    "summary_markdown": """
                    # Product Sync
                    Discussed v1.17.0 collector architecture.
                    ## Action Items
                    - [ ] **Alex**: Ship Granola archive collector
                    - [x] @alex: Verify API pagination
                    """,
                    "enhanced_notes": "Private follow-up note.",
                    "transcript": [
                        ["speaker": "Alex", "text": "Let's retire BigBrain and move Granola directly into ActivityTracker."],
                        ["speaker": "Alex", "text": "Sounds great, official API v1 plus CSV exports."],
                    ],
                    "action_items": [
                        ["text": "Update release checklist", "completed": false, "owner": "Alex"]
                    ]
                ]
                return (try self.jsonData(body), 200, ["content-type": "application/json"])
            }

            if path == "/v1/notes/note-2" {
                detailRequests.append("\(path)?\(query)")
                let body: [String: Any] = [
                    "id": "note-2",
                    "title": "Investor Check-in",
                    "created_at": "2026-12-08T16:00:00Z",
                    "updated_at": "2026-12-08T16:30:00Z",
                    "summary_markdown": "Quarterly update went well.\nTODO: Send deck by Friday",
                    "transcript": "Alex: Revenue doubled quarter over quarter.",
                ]
                return (try self.jsonData(body), 200, ["content-type": "application/json"])
            }

            XCTFail("Unexpected API request path: \(path)")
            return (Data(), 404, [:])
        }

        // First sync: paginates 2 pages and fetches both details with transcript.
        let first = try GranolaArchive.sync(
            config: config,
            destination: destination,
            device: device,
            transport: transport
        )
        XCTAssertEqual(first.status, "imported")
        XCTAssertEqual(first.sourceMode, "api")
        XCTAssertEqual(first.notesScanned, 2)
        XCTAssertEqual(first.notesChanged, 2)
        XCTAssertEqual(first.actionItemsSaved, 4) // 3 on note-1 + 1 on note-2
        XCTAssertFalse(first.hasMore)
        XCTAssertEqual(detailRequests.count, 2)

        XCTAssertEqual(try scalarInt("PRAGMA user_version"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_notes"), 2)
        XCTAssertEqual(try scalarString("SELECT calendar_event_id FROM granola_notes WHERE note_id='note-1'"), "cal-evt-99")
        XCTAssertEqual(try scalarString("SELECT link FROM granola_notes WHERE note_id='note-1'"), "https://notes.granola.ai/d/note-1")
        XCTAssertEqual(try scalarString("SELECT ingest_source FROM granola_notes WHERE note_id='note-1'"), "api")
        let transcript1 = try XCTUnwrap(try scalarString("SELECT transcript_text FROM granola_notes WHERE note_id='note-1'"))
        XCTAssertTrue(transcript1.contains("Alex: Let's retire BigBrain"))
        XCTAssertTrue(transcript1.contains("Alex: Sounds great"))
        let attendees1 = try XCTUnwrap(try scalarString("SELECT attendees_json FROM granola_notes WHERE note_id='note-1'"))
        XCTAssertTrue(attendees1.contains("Alex Chen <alex@example.com>"))
        XCTAssertTrue(attendees1.contains("Alex Chen <alex@example.com>"))
        let folders1 = try XCTUnwrap(try scalarString("SELECT folders_json FROM granola_notes WHERE note_id='note-1'"))
        XCTAssertEqual(folders1, "[\"Product\",\"Weekly\"]")
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_action_items WHERE note_id='note-1'"), 3)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_action_items WHERE note_id='note-1' AND completed=1 AND owner='@alex'"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_action_items WHERE note_id='note-2' AND text='Send deck by Friday'"), 1)

        // Second sync: sends `updated_after` cursor and skips detail GETs for unchanged notes!
        listQueries.removeAll()
        detailRequests.removeAll()
        let second = try GranolaArchive.sync(
            config: config,
            destination: destination,
            device: device,
            transport: transport
        )
        XCTAssertEqual(second.status, "imported")
        XCTAssertEqual(second.notesScanned, 0)
        XCTAssertEqual(second.notesChanged, 0)
        XCTAssertEqual(detailRequests.count, 0, "unchanged notes must skip detail GET")
        XCTAssertTrue(listQueries.first?.contains("updated_after=") == true)

        // 401 auth error handled cleanly without throwing.
        let authReport = try GranolaArchive.sync(
            config: config,
            destination: destination,
            device: device,
            transport: { _ in (Data("{\"error\":\"invalid token \(secretToken)\"}".utf8), 401, [:]) }
        )
        XCTAssertEqual(authReport.status, "auth_error")
        XCTAssertFalse(authReport.hasMore)

        // 429 rate limit handled cleanly with hasMore = true.
        let rateReport = try GranolaArchive.sync(
            config: config,
            destination: destination,
            device: device,
            transport: { _ in (Data("{\"error\":\"rate limited\"}".utf8), 429, ["retry-after": "60"]) }
        )
        XCTAssertEqual(rateReport.status, "rate_limited")
        XCTAssertTrue(rateReport.hasMore)

        // 500 error that echoes Bearer token MUST redact the secret token!
        do {
            _ = try GranolaArchive.sync(
                config: config,
                destination: destination,
                device: device,
                transport: { _ in
                    (Data("upstream error for Authorization: Bearer \(secretToken)".utf8), 500, [:])
                }
            )
            XCTFail("Expected 500 response to throw")
        } catch {
            let msg = String(describing: error)
            XCTAssertFalse(msg.contains(secretToken), "Bearer token must NEVER appear in error messages")
            XCTAssertTrue(msg.contains("[REDACTED]"))
        }

        // Strict path allowlist rejects path traversal / arbitrary endpoints.
        XCTAssertThrowsError(try GranolaArchive.makeAPIRequest(baseURL: config.apiBaseURL, noteID: "../users", apiKey: secretToken))
        XCTAssertThrowsError(try GranolaArchive.makeAPIRequest(baseURL: config.apiBaseURL, noteID: "a/b", apiKey: secretToken))
    }

    // MARK: - 3. Multi-Line RFC-4180 Bulk CSV Export + Incremental Skip & Re-import

    func testMultiLineRFC4180BulkCSVExportAndIncrementalSkip() throws {
        let csvURL = exportDir.appendingPathComponent("granola-export.csv")
        let initialCSV = "\u{FEFF}" + """
        id,Title,Created At,Updated At,Attendees,Summary Markdown,Action Items,Transcript,URL
        "csv-1","Hardware ""Bring-Up"" Review",2026-12-07T18:00:00Z,2026-12-07T18:30:00Z,"Alex, Sarah","Line 1 of summary
        Line 2 with ""quoted"" detail
        - [ ] **Sarah**: Order rev-B PCB","- [x] Alex: Finalize BOM","Alex: Power rail looks clean.
        Sarah: Ordering boards tomorrow.","https://notes.granola.ai/d/csv-1"
        "csv-2","1:1 Catchup",2026-12-08T12:00:00Z,2026-12-08T12:20:00Z,"Alex; Mike","Discussed Q1 roadmap.","Mike: Draft Q1 hiring plan","Alex: Any blockers?","https://notes.granola.ai/d/csv-2"
        """
        try initialCSV.write(to: csvURL, atomically: true, encoding: .utf8)

        let config = GranolaArchive.Config(
            apiKey: nil,
            exportDirs: [exportDir],
            downloadsDir: downloadsDir
        )

        let first = try GranolaArchive.sync(config: config, destination: destination, device: device)
        XCTAssertEqual(first.status, "imported")
        XCTAssertEqual(first.sourceMode, "export")
        XCTAssertEqual(first.filesScanned, 1)
        XCTAssertEqual(first.notesScanned, 2)
        XCTAssertEqual(first.notesChanged, 2)
        XCTAssertEqual(first.actionItemsSaved, 3)

        XCTAssertEqual(try scalarString("SELECT title FROM granola_notes WHERE note_id='csv-1'"), "Hardware \"Bring-Up\" Review")
        let summary1 = try XCTUnwrap(try scalarString("SELECT summary_md FROM granola_notes WHERE note_id='csv-1'"))
        XCTAssertTrue(summary1.contains("Line 2 with \"quoted\" detail"))
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_action_items WHERE note_id='csv-1'"), 2)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_action_items WHERE note_id='csv-1' AND completed=1 AND owner='Alex'"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_action_items WHERE note_id='csv-2' AND owner='Mike'"), 1)

        // Second sync with unchanged file skips parsing completely via granola_export_files.
        let second = try GranolaArchive.sync(config: config, destination: destination, device: device)
        XCTAssertEqual(second.filesScanned, 1)
        XCTAssertEqual(second.notesScanned, 0)
        XCTAssertEqual(second.notesChanged, 0)

        // Update CSV file with an edited note and a brand-new 3rd row.
        let updatedCSV = initialCSV + "\n" + """
        "csv-3","Design Critique",2026-12-08T19:00:00Z,2026-12-08T19:30:00Z,"Alex","Great feedback.","Action: Tighten padding","",""
        """
        try updatedCSV.write(to: csvURL, atomically: true, encoding: .utf8)

        let third = try GranolaArchive.sync(config: config, destination: destination, device: device)
        XCTAssertEqual(third.notesScanned, 3)
        XCTAssertEqual(third.notesChanged, 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_notes"), 3)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_action_items WHERE note_id='csv-3' AND text='Tighten padding'"), 1)
    }

    // MARK: - 4. Markdown/YAML Export + Action Item Extraction + Clean Refresh Without Orphans

    func testMarkdownYAMLFrontmatterCheckboxesAndActionItemRefresh() throws {
        let mdURL = exportDir.appendingPathComponent("2026-12-08-weekly-ops.md")
        let mdV1 = """
        ---
        granola_id: md-ops-1
        title: "Weekly Ops Sync"
        created_at: 2026-12-08T15:00:00Z
        updated_at: 2026-12-08T15:30:00Z
        attendees:
          - Alex Chen
          - Priya Patel
        folders: [Ops, Leadership]
        url: https://notes.granola.ai/d/md-ops-1
        ---
        # Weekly Ops Sync

        Key decisions were finalized.

        ## Action Items
        - [ ] **Alex**: Ship v1.17.0 signed build
        - [x] @priya: Confirm vendor quote
        - Bob: Audit latency dashboard
        - TODO: Archive BigBrain scripts

        ## Transcript
        Alex: All systems green.
        """
        try mdV1.write(to: mdURL, atomically: true, encoding: .utf8)

        let config = GranolaArchive.Config(apiKey: nil, exportDirs: [exportDir], downloadsDir: downloadsDir)
        let first = try GranolaArchive.sync(config: config, destination: destination, device: device)
        XCTAssertEqual(first.status, "imported")
        XCTAssertEqual(first.notesChanged, 1)
        XCTAssertEqual(first.actionItemsSaved, 4)

        XCTAssertEqual(try scalarString("SELECT title FROM granola_notes WHERE note_id='md-ops-1'"), "Weekly Ops Sync")
        XCTAssertEqual(try scalarString("SELECT ingest_source FROM granola_notes WHERE note_id='md-ops-1'"), "markdown_export")
        XCTAssertEqual(try scalarString("SELECT transcript_text FROM granola_notes WHERE note_id='md-ops-1'"), "Alex: All systems green.")
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_action_items WHERE note_id='md-ops-1'"), 4)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_action_items WHERE note_id='md-ops-1' AND completed=0 AND owner='Alex' AND text='Ship v1.17.0 signed build'"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_action_items WHERE note_id='md-ops-1' AND completed=1 AND owner='@priya'"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_action_items WHERE note_id='md-ops-1' AND owner='Bob'"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_action_items WHERE note_id='md-ops-1' AND owner IS NULL AND text='Archive BigBrain scripts'"), 1)

        // Update the same note removing 2 items and marking Alex's item completed -> zero orphaned rows!
        let mdV2 = """
        ---
        granola_id: md-ops-1
        title: "Weekly Ops Sync"
        created_at: 2026-12-08T15:00:00Z
        updated_at: 2026-12-08T16:00:00Z
        ---
        ## Action Items
        - [x] **Alex**: Ship v1.17.0 signed build
        - [ ] **Priya**: Send summary email
        """
        try mdV2.write(to: mdURL, atomically: true, encoding: .utf8)

        let second = try GranolaArchive.sync(config: config, destination: destination, device: device)
        XCTAssertEqual(second.notesChanged, 1)
        XCTAssertEqual(second.actionItemsSaved, 2)
        XCTAssertEqual(try scalarInt("SELECT action_item_count FROM granola_notes WHERE note_id='md-ops-1'"), 2)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_action_items WHERE note_id='md-ops-1'"), 2, "stale action items must be removed with zero orphans")
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_action_items WHERE note_id='md-ops-1' AND completed=1 AND owner='Alex'"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_action_items WHERE note_id='md-ops-1' AND owner='Bob'"), 0)
    }

    // MARK: - 5. Downloads Directory Safety + Config Loading + Permissions & Device Guard

    func testDownloadsDirectoryOnlyIngestsGranolaCSVsAndConfigLoading() throws {
        // Put official Granola CSV + unrelated sensitive files into Downloads.
        let granolaCSV = downloadsDir.appendingPathComponent("granola-export-2026.csv")
        try """
        id,title,created_at,summary
        dl-1,"Board Prep",2026-12-08T11:00:00Z,"Reviewed slides."
        """.write(to: granolaCSV, atomically: true, encoding: .utf8)

        let bankCSV = downloadsDir.appendingPathComponent("bank-statement.csv")
        try """
        id,title,created_at,summary
        bank-1,"Checking Account",2026-12-08T11:00:00Z,"Secret balance"
        """.write(to: bankCSV, atomically: true, encoding: .utf8)

        let randomMD = downloadsDir.appendingPathComponent("random-note.md")
        try "# Personal Journal\nNot a Granola export.".write(to: randomMD, atomically: true, encoding: .utf8)

        let granolaMD = downloadsDir.appendingPathComponent("granola-notes.md")
        try "# Not a CSV\nDownloads must only accept granola*.csv".write(to: granolaMD, atomically: true, encoding: .utf8)

        let config = GranolaArchive.Config(apiKey: nil, exportDirs: [exportDir], downloadsDir: downloadsDir)
        let report = try GranolaArchive.sync(config: config, destination: destination, device: device)
        XCTAssertEqual(report.status, "imported")
        XCTAssertEqual(report.filesScanned, 1, "must ONLY scan granola*.csv in Downloads")
        XCTAssertEqual(report.notesChanged, 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_notes"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_notes WHERE note_id='dl-1'"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_notes WHERE note_id='bank-1'"), 0)

        // Verify 0600 permissions & device ownership guard.
        let attrs = try FileManager.default.attributesOfItem(atPath: destination.path)
        XCTAssertEqual(((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777, 0o600)
        let foreignDevice = DeviceIdentity(uuid: "other-mac", name: "other")
        XCTAssertThrowsError(try GranolaArchive.sync(config: config, destination: destination, device: foreignDevice))

        // Verify config loader: api_key_path env-file format + GRANOLA_API_KEY env fallback.
        let keyFile = directory.appendingPathComponent("granola.env")
        try "# comment\nOTHER_KEY=ignore\nexport GRANOLA_API_KEY=\"grn_from_file_123\"\n".write(to: keyFile, atomically: true, encoding: .utf8)
        let cfgJSON = directory.appendingPathComponent("granola-config.json")
        try """
        {
          "api_key_path": "\(keyFile.path)",
          "include_transcript": false,
          "export_dirs": ["\(exportDir.path)"]
        }
        """.write(to: cfgJSON, atomically: true, encoding: .utf8)

        let loadedFromFile = GranolaArchive.loadConfig(
            configURL: cfgJSON,
            environment: [:],
            includeDefaultExportDirs: false,
            downloadsDir: nil
        )
        XCTAssertEqual(loadedFromFile.apiKey, "grn_from_file_123")
        XCTAssertFalse(loadedFromFile.includeTranscript)
        XCTAssertEqual(loadedFromFile.exportDirs.map(\.path), [exportDir.standardizedFileURL.path])

        let loadedFromEnv = GranolaArchive.loadConfig(
            configURL: directory.appendingPathComponent("missing.json"),
            environment: ["GRANOLA_API_KEY": "grn_from_env_456"],
            includeDefaultExportDirs: false,
            downloadsDir: nil
        )
        XCTAssertEqual(loadedFromEnv.apiKey, "grn_from_env_456")
        XCTAssertTrue(loadedFromEnv.includeTranscript)
    }

    func testExpiredHTTPDeadlineStillCommitsFetchedNotesWithoutSQLiteInterrupt() throws {
        let config = GranolaArchive.Config(apiKey: "grn_test_slow", exportDirs: [], downloadsDir: nil)
        let report = try GranolaArchive.sync(
            config: config,
            destination: destination,
            device: device,
            timeBudget: 0.5,
            transport: { req in
                let path = req.url?.path ?? ""
                if path.hasSuffix("/notes") {
                    let payload = """
                    {"notes":[{"id":"slow-1","title":"Slow Note 1","updated_at":"2026-12-09T10:00:00Z"},{"id":"slow-2","title":"Slow Note 2","updated_at":"2026-12-09T11:00:00Z"}],"has_more":false}
                    """
                    return (Data(payload.utf8), 200, [:])
                }
                // Exceed the 0.5s HTTP budget during detail fetch so deadline.expired == true before COMMIT!
                Thread.sleep(forTimeInterval: 0.6)
                let detail = """
                {"id":"slow-1","title":"Slow Note 1","created_at":"2026-12-09T09:00:00Z","updated_at":"2026-12-09T10:00:00Z","summary_markdown":"Saved cleanly even after HTTP deadline."}
                """
                return (Data(detail.utf8), 200, [:])
            }
        )
        XCTAssertEqual(report.status, "imported")
        XCTAssertEqual(report.notesChanged, 1)
        XCTAssertTrue(report.hasMore)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_notes WHERE note_id='slow-1'"), 1)
    }

    func testDetail404SkippedAndDetail500CommitsPartialPage() throws {
        let config = GranolaArchive.Config(apiKey: "grn_test_err", exportDirs: [], downloadsDir: nil)
        XCTAssertThrowsError(
            try GranolaArchive.sync(
                config: config,
                destination: destination,
                device: device,
                transport: { req in
                    let path = req.url?.path ?? ""
                    if path.hasSuffix("/notes") {
                        let payload = """
                        {"notes":[{"id":"ok-1","updated_at":"2026-12-09T10:00:00Z"},{"id":"gone-404","updated_at":"2026-12-09T10:05:00Z"},{"id":"boom-500","updated_at":"2026-12-09T10:10:00Z"}],"has_more":false}
                        """
                        return (Data(payload.utf8), 200, [:])
                    }
                    if path.hasSuffix("/ok-1") {
                        return (Data("""
                        {"id":"ok-1","title":"Saved OK","created_at":"2026-12-09T10:00:00Z","updated_at":"2026-12-09T10:00:00Z"}
                        """.utf8), 200, [:])
                    }
                    if path.hasSuffix("/gone-404") {
                        return (Data("not found".utf8), 404, [:])
                    }
                    return (Data("server boom".utf8), 500, [:])
                }
            )
        )
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM granola_notes WHERE note_id='ok-1'"), 1, "note downloaded before 500 must be persisted")
    }
}
