import XCTest
import AudioDeviceBridge
@testable import DyadCore

final class ReliabilitySprintTests: XCTestCase {
    func testObjCExceptionCatcherConvertsNSExceptionToSwiftError() {
        var ran = false
        XCTAssertNoThrow(try ObjCExceptionCatcher.run { ran = true })
        XCTAssertTrue(ran)

        do {
            try ObjCExceptionCatcher.run {
                NSException(name: NSExceptionName("com.apple.coreaudio.avfaudio"),
                            reason: "Simulated AVAudioFormat mismatch",
                            userInfo: nil).raise()
            }
            XCTFail("Expected ObjC NSException to be caught as a Swift Error")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "com.dyad.app.ObjCException")
            XCTAssertTrue(error.localizedDescription.contains("Simulated AVAudioFormat mismatch"))
            XCTAssertEqual(error.userInfo["NSExceptionName"] as? String, "com.apple.coreaudio.avfaudio")
        }
    }

    func testArchiveSchedulePolicyResumesIncompleteQuicklyAndWaitsNormallyWhenComplete() {
        let now: TimeInterval = 1_800_000_000
        // No previous run -> run immediately
        XCTAssertTrue(ArchiveSchedulePolicy.shouldRun(lastCompletedAt: nil, incomplete: false, now: now))
        // Complete run 1 hour ago -> wait full 12h
        XCTAssertFalse(ArchiveSchedulePolicy.shouldRun(lastCompletedAt: now - 3600, incomplete: false, now: now))
        // Complete run 13 hours ago -> run
        XCTAssertTrue(ArchiveSchedulePolicy.shouldRun(lastCompletedAt: now - 13 * 3600, incomplete: false, now: now))
        // Incomplete run 2 minutes ago -> wait until 5m resume interval
        XCTAssertFalse(ArchiveSchedulePolicy.shouldRun(lastCompletedAt: now - 120, incomplete: true, now: now))
        // Incomplete run 6 minutes ago -> resume!
        XCTAssertTrue(ArchiveSchedulePolicy.shouldRun(lastCompletedAt: now - 360, incomplete: true, now: now))
    }

    func testFocusTelemetryAlertAndBookmarkPayloads() {
        let bm = WorkBookmark(
            id: "agent:antigravity:com.mitchellh.ghostty:sid:ef06",
            kind: .notification,
            label: "Agy · Downloads s004",
            detail: "Finished in Ghostty · ttys004",
            appName: "Ghostty",
            bundleID: "com.mitchellh.ghostty",
            url: nil,
            windowHint: "Downloads",
            updatedMS: 1_796_500_000_000,
            priority: 94
        )
        let shown = FocusTelemetry.alertEventFields(
            action: "shown",
            kind: .distraction,
            title: "4m on youtube.com",
            isUrgent: true,
            bookmark: bm,
            score: 35,
            focusState: .drift
        )
        let shownEvent = shown["focus_alert"] as? [String: Any]
        XCTAssertEqual(shownEvent?["action"] as? String, "shown")
        XCTAssertEqual(shownEvent?["kind"] as? String, "distraction")
        XCTAssertEqual(shownEvent?["has_bookmark"] as? Bool, true)
        XCTAssertEqual(shownEvent?["bookmark_id"] as? String, bm.id)
        XCTAssertEqual(shownEvent?["score"] as? Int, 35)
        XCTAssertNotNil(TelemetryJSON.encode(shown))

        let snooze = FocusTelemetry.alertEventFields(action: "break_15m", kind: .mediaStall, snoozeMinutes: 15)
        XCTAssertEqual((snooze["focus_alert"] as? [String: Any])?["snooze_minutes"] as? Int, 15)

        let autoDismiss = FocusTelemetry.alertEventFields(action: "auto_dismissed", kind: .thrashing, reason: "timeout")
        XCTAssertEqual((autoDismiss["focus_alert"] as? [String: Any])?["reason"] as? String, "timeout")

        let clicked = FocusTelemetry.bookmarkClickedFields(bookmark: bm, source: "focus_hud", nowMS: 1_796_500_045_000)
        let clickEvent = clicked["bookmark_clicked"] as? [String: Any]
        XCTAssertEqual(clickEvent?["id"] as? String, bm.id)
        XCTAssertEqual(clickEvent?["source"] as? String, "focus_hud")
        XCTAssertEqual(clickEvent?["age_ms"] as? Int64, 45_000)
        XCTAssertEqual(clickEvent?["bundle_id"] as? String, "com.mitchellh.ghostty")
        XCTAssertNotNil(TelemetryJSON.encode(clicked))
    }

    func testAlfredWorkflowEventDecodesAndEncodesCleanly() throws {
        let raw = #"{"ts_ms":1796726400123,"workflow":"unix-timestamp","trigger":"ts","action":"copy","ok":true,"meta":{"mode":"epoch","format":"local_la"}}"#
        let event = try JSONDecoder().decode(AlfredWorkflowEvent.self, from: Data(raw.utf8))
        XCTAssertEqual(event.tsMS, 1_796_726_400_123)
        XCTAssertEqual(event.workflow, "unix-timestamp")
        XCTAssertEqual(event.trigger, "ts")
        XCTAssertEqual(event.action, "copy")
        XCTAssertEqual(event.ok, true)
        XCTAssertEqual(event.meta?["mode"], "epoch")
        let fields = event.telemetryFields()
        XCTAssertNotNil(TelemetryJSON.encode(fields))
    }

    func testBatteryObservationFilterEmitsOnChangeAndPeriodicConfirmation() {
        var filter = BatteryObservationFilter(confirmationIntervalMS: 300_000)
        let base: Int64 = 1_796_700_000_000
        let sample1: [String: Any] = [
            "status": "ok", "percent": 95, "power_source": "AC Power",
            "is_charging": false, "is_plugged_in": true, "adapter_watts": 96,
            "sample_started_ms": base, "sample_completed_ms": base + 2,
        ]
        XCTAssertNotNil(filter.prepare(sample1, epochMS: base))

        // Identical semantic state 60s later -> suppressed
        var sample2 = sample1
        sample2["sample_started_ms"] = base + 60_000
        sample2["sample_completed_ms"] = base + 60_002
        XCTAssertNil(filter.prepare(sample2, epochMS: base + 60_000))

        // Unplugged (power_source/wattage changed) 120s later -> emitted immediately!
        var sample3 = sample2
        sample3["power_source"] = "Battery Power"
        sample3["is_plugged_in"] = false
        sample3.removeValue(forKey: "adapter_watts")
        XCTAssertNotNil(filter.prepare(sample3, epochMS: base + 120_000))

        // Steady on battery 5 minutes later -> confirmation emitted!
        XCTAssertNotNil(filter.prepare(sample3, epochMS: base + 420_000))
    }
}
