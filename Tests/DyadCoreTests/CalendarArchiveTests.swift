import XCTest
import CSQLite
import Darwin
@testable import DyadCore

final class CalendarArchiveTests: XCTestCase {
    private var directory: URL!
    private var source: URL!
    private var destination: URL!
    private var live: OpaquePointer?
    private let device = DeviceIdentity(uuid: "test-calendar-device", name: "test-mac")
    private let laTZ = TimeZone(identifier: "America/Los_Angeles")!

    override func setUpWithError() throws {
        PersonalConfig.setForTesting(PersonalConfig(calendarAllowlist: [
            "alex@acme.example", "alex@example.com", "alex.research@example.com",
            "Meeting Log", "Partiful", "Luma", "Team Sync",
        ]))
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CalendarArchiveTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        source = directory.appendingPathComponent("Calendar.sqlitedb")
        destination = directory.appendingPathComponent("calendar/calendar.sqlite")
        XCTAssertEqual(sqlite3_open(source.path, &live), SQLITE_OK)

        // CoreData reference helpers for 2026-12-08 in America/Los_Angeles (PST = UTC-8):
        // 2026-12-08 05:00:00 PST == 2026-12-08 13:00:00 UTC == Unix 1_796_734_800 == CoreData 818_427_600.0
        // 2026-12-08 09:00:00 PST == 2026-12-08 17:00:00 UTC == Unix 1_796_749_200 == CoreData 818_442_000.0
        try exec("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE Store(
                ROWID INTEGER PRIMARY KEY,
                name TEXT
            );
            CREATE TABLE Calendar(
                ROWID INTEGER PRIMARY KEY,
                title TEXT,
                store_id INTEGER
            );
            CREATE TABLE Location(
                ROWID INTEGER PRIMARY KEY,
                title TEXT,
                address TEXT
            );
            CREATE TABLE CalendarItem(
                ROWID INTEGER PRIMARY KEY,
                UUID TEXT,
                calendar_id INTEGER,
                summary TEXT,
                start_date REAL,
                end_date REAL,
                all_day INTEGER,
                start_tz TEXT,
                location_id INTEGER,
                url TEXT,
                description TEXT,
                status INTEGER,
                last_modified REAL,
                entity_type INTEGER
            );

            INSERT INTO Store VALUES(1, 'alex@acme.example');
            INSERT INTO Store VALUES(2, 'alex@example.com');
            INSERT INTO Store VALUES(3, 'alex.research@example.com');
            INSERT INTO Store VALUES(4, 'Subscribed Calendars');
            INSERT INTO Store VALUES(5, 'iCloud');

            -- Allowlisted active calendars (7)
            INSERT INTO Calendar VALUES(1, 'alex@acme.example', 1);
            INSERT INTO Calendar VALUES(2, 'alex@example.com', 2);
            INSERT INTO Calendar VALUES(3, 'alex.research@example.com', 3);
            INSERT INTO Calendar VALUES(4, 'Meeting Log', 1);
            INSERT INTO Calendar VALUES(5, 'Partiful', 4);
            INSERT INTO Calendar VALUES(6, 'Luma', 4);
            INSERT INTO Calendar VALUES(7, 'Team Sync', 2);

            -- Excluded legacy / noise calendars (including ones inside allowlisted Google Stores!)
            INSERT INTO Calendar VALUES(8, 'ETHZ', 3);
            INSERT INTO Calendar VALUES(9, 'Steinmetz', 5);
            INSERT INTO Calendar VALUES(10, 'Holidays in United States', 2);

            INSERT INTO Location VALUES(1, 'SF Founder House', '123 Market St');
            INSERT INTO Location VALUES(2, 'https://lu.ma/ai-dinner', NULL);

            -- 1: Normal work event with lu.ma link in location inside primary calendar -> is_luma=1
            INSERT INTO CalendarItem VALUES(101, 'u101', 1, 'Founder Dinner', 818442000.0, 818449200.0, 0, 'America/Los_Angeles', 2, NULL, 'Hosted via lu.ma/ai-dinner', 1, 818400000.0, 2);
            -- 2: Medication dose (single decimal)
            INSERT INTO CalendarItem VALUES(102, 'u102', 2, '37.5 M', 818442000.0, 818442900.0, 0, 'America/Los_Angeles', NULL, NULL, NULL, 1, 818400001.0, 2);
            -- 3: Medication dose (leading dot decimal)
            INSERT INTO CalendarItem VALUES(103, 'u103', 2, '.25 oz', 818442100.0, 818442200.0, 0, 'America/Los_Angeles', NULL, NULL, NULL, 1, 818400002.0, 2);
            -- 4: Multi-dose title
            INSERT INTO CalendarItem VALUES(104, 'u104', 2, '1 nic 1 caf', 818442200.0, 818442300.0, 0, 'America/Los_Angeles', NULL, NULL, NULL, 1, 818400003.0, 2);
            -- 5: Completed to-do moved to 5:00 AM PST -> is_completed_todo=1
            INSERT INTO CalendarItem VALUES(105, 'u105', 1, 'Ship v1.16.0 context collectors', 818427600.0, 818429400.0, 0, 'America/Los_Angeles', NULL, NULL, NULL, 1, 818400004.0, 2);
            -- 6: All-day event at 5:00 AM -> MUST NOT be flagged as completed todo!
            INSERT INTO CalendarItem VALUES(106, 'u106', 1, 'Conference Day', 818427600.0, 818514000.0, 1, 'America/Los_Angeles', NULL, NULL, NULL, 1, 818400005.0, 2);
            -- 7: Dose logged at 5:00 AM -> is_dose=1, MUST NOT be flagged as completed todo!
            INSERT INTO CalendarItem VALUES(107, 'u107', 2, '112.5 m', 818427600.0, 818428500.0, 0, 'America/Los_Angeles', NULL, NULL, NULL, 1, 818400006.0, 2);
            -- 8: Meeting Log event that looks superficially like a dose -> MUST NOT false positive!
            INSERT INTO CalendarItem VALUES(108, 'u108', 4, '2 m standup', 818442000.0, 818443800.0, 0, 'America/Los_Angeles', 1, NULL, NULL, 1, 818400007.0, 2);
            -- 9: Partiful event
            INSERT INTO CalendarItem VALUES(109, 'u109', 5, 'Rooftop Party', 818460000.0, 818470000.0, 0, 'America/Los_Angeles', NULL, 'https://partiful.com/e/xyz', NULL, 1, 818400008.0, 2);
            -- 10: Luma calendar event
            INSERT INTO CalendarItem VALUES(110, 'u110', 6, 'Demo Night', 818465000.0, 818472000.0, 0, 'America/Los_Angeles', NULL, NULL, NULL, 1, 818400009.0, 2);
            -- 11: Team Sync event
            INSERT INTO CalendarItem VALUES(111, 'u111', 7, 'Penn Founders Meetup', 818468000.0, 818475000.0, 0, 'America/Los_Angeles', NULL, NULL, NULL, 1, 818400010.0, 2);

            -- Excluded calendars (MUST BE DROPPED!)
            INSERT INTO CalendarItem VALUES(201, 'u201', 8, 'Algorithms Lecture', 818442000.0, 818445600.0, 0, 'Europe/Zurich', NULL, NULL, NULL, 1, 818400011.0, 2);
            INSERT INTO CalendarItem VALUES(202, 'u202', 9, 'Robotics Lab', 818442000.0, 818445600.0, 0, 'America/New_York', NULL, NULL, NULL, 1, 818400012.0, 2);
            INSERT INTO CalendarItem VALUES(203, 'u203', 10, 'Thanksgiving Day', 818442000.0, 818528400.0, 1, 'America/Los_Angeles', NULL, NULL, NULL, 1, 818400013.0, 2);
            """)
    }

    override func tearDownWithError() throws {
        PersonalConfig.setForTesting(nil)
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
        var db: OpaquePointer?, stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(destination.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt); sqlite3_close(db) }
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        return sqlite3_column_int64(stmt, 0)
    }

    func testMedicationDoseParserPositiveAndNegativeCases() {
        let m1 = CalendarArchive.parseMedicationDoses("37.5 M")
        XCTAssertEqual(m1.count, 1)
        XCTAssertEqual(m1[0].code, "m")
        XCTAssertEqual(m1[0].substance, "Modafinil/Armodafinil")
        XCTAssertEqual(m1[0].amount, 37.5, accuracy: 0.0001)

        let oz = CalendarArchive.parseMedicationDoses(".25 oz")
        XCTAssertEqual(oz.count, 1)
        XCTAssertEqual(oz[0].code, "oz")
        XCTAssertEqual(oz[0].substance, "Ozempic")
        XCTAssertEqual(oz[0].amount, 0.25, accuracy: 0.0001)

        let m2 = CalendarArchive.parseMedicationDoses("  112.5 m ")
        XCTAssertEqual(m2.count, 1)
        XCTAssertEqual(m2[0].amount, 112.5, accuracy: 0.0001)

        let multi = CalendarArchive.parseMedicationDoses("1 nic 1 caf")
        XCTAssertEqual(multi.count, 2)
        XCTAssertEqual(multi[0].code, "nic")
        XCTAssertEqual(multi[0].substance, "Nicotine")
        XCTAssertEqual(multi[0].amount, 1.0, accuracy: 0.0001)
        XCTAssertEqual(multi[1].code, "caf")
        XCTAssertEqual(multi[1].substance, "Caffeine")
        XCTAssertEqual(multi[1].amount, 1.0, accuracy: 0.0001)

        let patch = CalendarArchive.parseMedicationDoses("14 nicpatch 100 caf")
        XCTAssertEqual(patch.count, 2)
        XCTAssertEqual(patch[0].code, "nicpatch")
        XCTAssertEqual(patch[0].substance, "Nicotine Patch")
        XCTAssertEqual(patch[0].amount, 14.0, accuracy: 0.0001)

        // All verified codes parse cleanly.
        for (sample, expectedCode) in [
            ("10 add", "add"),
            ("1 np", "np"),
            ("3 ryb", "ryb"),
            ("2.5 tirz", "tirz"),
            ("6 zyn", "zyn"),
            ("2 reta", "reta"),
            ("10 rit", "rit"),
            ("50 bro", "bro"),
            ("30 vyv", "vyv"),
        ] {
            let parsed = CalendarArchive.parseMedicationDoses(sample)
            XCTAssertEqual(parsed.count, 1, "Expected dose match for \(sample)")
            XCTAssertEqual(parsed.first?.code, expectedCode)
        }

        // Strict zero-false-positive negative tests.
        for nonDose in [
            "2 m standup",
            "Meet with M",
            "5 oz steak dinner",
            "100mg caffeine chat",
            "1 nic break with team",
            "Add new feature",
            ".",
            ". m",
            "37. m",
            "0 m",
            "",
            "   ",
        ] {
            XCTAssertTrue(CalendarArchive.parseMedicationDoses(nonDose).isEmpty, "Must NOT parse '\(nonDose)' as a dose")
        }
    }

    func testCompletedTodoFiveAMLocalDetection() {
        // 2026-12-08 05:00:00 PST == Unix 1_796_734_800_000 ms
        let fiveAMPST: Int64 = 1_796_734_800_000
        let fiveZeroOnePST: Int64 = fiveAMPST + 60_000
        XCTAssertTrue(CalendarArchive.isCompletedTodo(
            startEpochMS: fiveAMPST, allDay: false, isDose: false, startTimeZoneIdentifier: "America/Los_Angeles"
        ))
        XCTAssertFalse(CalendarArchive.isCompletedTodo(
            startEpochMS: fiveZeroOnePST, allDay: false, isDose: false, startTimeZoneIdentifier: "America/Los_Angeles"
        ))
        XCTAssertFalse(CalendarArchive.isCompletedTodo(
            startEpochMS: fiveAMPST, allDay: true, isDose: false, startTimeZoneIdentifier: "America/Los_Angeles"
        ))
        XCTAssertFalse(CalendarArchive.isCompletedTodo(
            startEpochMS: fiveAMPST, allDay: false, isDose: true, startTimeZoneIdentifier: "America/Los_Angeles"
        ))
        // Floating timezone falls back to injected defaultTimeZone.
        XCTAssertTrue(CalendarArchive.isCompletedTodo(
            startEpochMS: fiveAMPST, allDay: false, isDose: false, startTimeZoneIdentifier: "_float", defaultTimeZone: laTZ
        ))
    }

    func testScopedAllowlistSyncDosesTodosLumaAndIncrementalUpdate() throws {
        let first = try CalendarArchive.sync(
            source: source,
            destination: destination,
            device: device,
            defaultTimeZone: laTZ
        )
        XCTAssertEqual(first.status, "imported")
        XCTAssertEqual(first.matchedCalendars, 7)
        XCTAssertEqual(first.scanned, 11)
        XCTAssertEqual(first.changed, 11)
        XCTAssertEqual(first.dosesParsed, 5) // 37.5 M + .25 oz + (1 nic + 1 caf) + 112.5 m
        XCTAssertEqual(first.completedTodos, 1) // only row 105 (not 106 all-day, not 107 dose)
        XCTAssertEqual(first.lumaEvents, 2) // row 101 via lu.ma + row 110 in Luma calendar
        XCTAssertFalse(first.hasMore)

        // Excluded calendars (ETHZ, Steinmetz, Holidays) must NEVER be imported.
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM calendar_events"), 11)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM calendar_events WHERE calendar_title IN ('ETHZ', 'Steinmetz', 'Holidays in United States')"), 0)

        // Verify structured flags & child calendar_doses table.
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM calendar_events WHERE source_rowid=101 AND is_luma=1"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM calendar_events WHERE source_rowid=110 AND is_luma=1"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM calendar_events WHERE source_rowid=105 AND is_completed_todo=1"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM calendar_events WHERE source_rowid=106 AND is_completed_todo=0"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM calendar_events WHERE source_rowid=107 AND is_dose=1 AND is_completed_todo=0"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM calendar_events WHERE source_rowid=108 AND is_dose=0"), 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM calendar_doses"), 5)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM calendar_doses WHERE event_rowid=104 AND code IN ('nic', 'caf')"), 2)

        // Repeat with no changes -> 0 scanned, 0 changed.
        let second = try CalendarArchive.sync(source: source, destination: destination, device: device, defaultTimeZone: laTZ)
        XCTAssertEqual(second.scanned, 0)
        XCTAssertEqual(second.changed, 0)

        // Update existing event 102 in place (bump last_modified) & add new row 112.
        try exec("""
            UPDATE CalendarItem SET summary='1 nic 2 caf', last_modified=818400500.0 WHERE ROWID=102;
            INSERT INTO CalendarItem VALUES(112, 'u112', 3, 'Paper Review', 818427600.0, 818431200.0, 0, 'America/Los_Angeles', NULL, NULL, NULL, 1, 818400501.0, 2);
            """)
        let third = try CalendarArchive.sync(source: source, destination: destination, device: device, defaultTimeZone: laTZ)
        XCTAssertEqual(third.scanned, 2)
        XCTAssertEqual(third.changed, 2)
        XCTAssertEqual(third.completedTodos, 1)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM calendar_events"), 12)
        // Old single dose for row 102 replaced cleanly by 2 new doses (total doses = 5 - 1 + 2 = 6).
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM calendar_doses WHERE event_rowid=102"), 2)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM calendar_doses"), 6)

        // File permissions must be 0600.
        let attrs = try FileManager.default.attributesOfItem(atPath: destination.path)
        XCTAssertEqual(((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777, 0o600)
    }

    func testCalendarAllowlistSettingAndPermissionHandling() throws {
        PersonalConfig.setForTesting(PersonalConfig(calendarAllowlist: [
            "alex@acme.example", "alex@example.com", "alex.research@example.com",
            "Meeting Log", "Partiful", "Luma", "Team Sync"
        ]))
        defer { PersonalConfig.setForTesting(nil) }
        let suite = "CalendarAllowlistTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(CalendarAllowlistSetting.calendars(defaults).count, 7)
        XCTAssertTrue(CalendarAllowlistSetting.calendars(defaults).contains("Team Sync"))
        CalendarAllowlistSetting.set(["Work", "  Personal  "], defaults)
        XCTAssertEqual(CalendarAllowlistSetting.calendars(defaults), ["Work", "Personal"])
        CalendarAllowlistSetting.set([], defaults)
        XCTAssertEqual(CalendarAllowlistSetting.calendars(defaults), CalendarAllowlistSetting.defaultCalendars)

        let missing = try CalendarArchive.sync(
            source: directory.appendingPathComponent("missing.sqlitedb"),
            destination: destination,
            device: device
        )
        XCTAssertEqual(missing.status, "source_missing")

        if geteuid() != 0 {
            XCTAssertEqual(chmod(source.path, 0o000), 0)
            defer { _ = chmod(source.path, 0o644) }
            let denied = try CalendarArchive.sync(source: source, destination: destination, device: device)
            XCTAssertEqual(denied.status, "full_disk_access_required")
        }
    }

    func testCalendarTinyBudgetInterruptCommitsCleanlyInsteadOfThrowing() throws {
        // Insert enough extra rows that a tiny timeBudget hits the cooperative/SQLITE_INTERRUPT path.
        try exec("BEGIN;")
        for i in 1000..<1600 {
            try exec("INSERT INTO CalendarItem VALUES(\(i), 'u\(i)', 1, 'Sync Event \(i)', \(818442000.0 + Double(i)), \(818442600.0 + Double(i)), 0, 'America/Los_Angeles', NULL, NULL, NULL, 1, \(818400100.0 + Double(i)), 2);")
        }
        try exec("COMMIT;")

        // Even with a tiny 0.001s budget, sync must NEVER throw SQLITE_INTERRUPT (9) — it commits cleanly.
        let partial = try CalendarArchive.sync(
            source: source,
            destination: destination,
            device: device,
            defaultTimeZone: laTZ,
            timeBudget: 0.001,
            batchSize: 50,
            maxRowsPerSync: 1000
        )
        XCTAssertEqual(partial.status, "imported")

        // Subsequent normal sync finishes all remaining rows cleanly.
        let finish = try CalendarArchive.sync(
            source: source,
            destination: destination,
            device: device,
            defaultTimeZone: laTZ
        )
        XCTAssertEqual(finish.status, "imported")
        XCTAssertFalse(finish.hasMore)
        XCTAssertEqual(try scalarInt("SELECT count(*) FROM calendar_events"), 611)
    }
}
