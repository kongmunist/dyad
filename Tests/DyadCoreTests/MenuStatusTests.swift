import XCTest
@testable import DyadCore

final class MenuStatusTests: XCTestCase {
    private func active() -> RecordingSnapshot {
        var s = RecordingSnapshot()
        s.accessibility = true; s.urlCollectorHealthy = true
        s.keysEnabled = true; s.mouseEnabled = true; s.inputMonitoring = true; s.inputTapRunning = true
        return s
    }
    func testEverythingRecording() {
        XCTAssertEqual(active().summary, "Recording: windows ✓ · URLs ✓ · keys ✓ · mouse ✓")
    }
    func testNeitherKeysNorMouse() {
        var s = active(); s.keysEnabled = false; s.mouseEnabled = false
        XCTAssertEqual(s.summary, "Recording: windows ✓ · URLs ✓ · keys ✗ · mouse ✗")
        s.secureInput = true
        XCTAssertEqual(s.summary, "Recording: windows ✓ · URLs ✓ · keys ✗ · mouse ✗", "Secure Input changes nothing when input is off")
    }
    func testInputNeedsPermissionAndRunningTap() {
        var s = active(); s.inputMonitoring = false
        XCTAssertEqual(s.summary, "Recording: windows ✓ · URLs ✓ · keys ✗ · mouse ✗")
        s = active(); s.inputTapRunning = false
        XCTAssertEqual(s.summary, "Recording: windows ✓ · URLs ✓ · keys ✗ · mouse ✗")
        s = active(); s.mouseEnabled = false
        XCTAssertEqual(s.summary, "Recording: windows ✓ · URLs ✓ · keys ✓ · mouse ✗")
    }
    func testMissingAccessibilityAndURLs() {
        var s = active(); s.accessibility = false; s.urlCollectorHealthy = false
        XCTAssertEqual(s.summary, "Recording: windows ✗ · URLs ✗ · keys ✓ · mouse ✓")
    }
    func testSecureInputPausesKeysAndMouseOnly() {
        var s = active(); s.secureInput = true
        XCTAssertEqual(s.summary, "Paused: Secure Input (keys + mouse off; windows/URLs on)")
        s.accessibility = false; s.urlCollectorHealthy = false
        XCTAssertEqual(s.summary, "Paused: Secure Input (keys + mouse off; apps on)")
    }
    func testIdle() {
        var s = active(); s.idle = true
        XCTAssertEqual(s.summary, "Recording (idle): windows ✓ · URLs ✓ · keys ✓ · mouse ✓")
    }
    func testInactiveReasonsWinAndStorageErrorWinsOverAll() {
        var s = active(); s.secureInput = true
        let expected = ["paused": "Paused by you: nothing recorded", "sleeping": "Not recording: Mac asleep",
                        "display_asleep": "Not recording: display off", "locked": "Not recording: screen locked",
                        "session_inactive": "Not recording: user session inactive", "other": "Not recording: other"]
        for (reason, text) in expected {
            s.inactiveReason = reason
            XCTAssertEqual(s.summary, text, reason)
        }
        s.storageError = true
        XCTAssertEqual(s.summary, "Not recording: storage error")
    }
    func testAutomationStatusMapping() {
        XCTAssertEqual(AutomationTargets.state(osStatus: 0, running: true), .granted)
        XCTAssertEqual(AutomationTargets.state(osStatus: -1744, running: true), .notDetermined)
        XCTAssertEqual(AutomationTargets.state(osStatus: -1743, running: true), .denied)
        XCTAssertEqual(AutomationTargets.state(osStatus: -600, running: true), .notRunning)
        XCTAssertEqual(AutomationTargets.state(osStatus: 0, running: false), .notRunning, "never claim a status for a closed app")
        XCTAssertEqual(AutomationTargets.state(osStatus: -50, running: true), .unknown(-50))
        XCTAssertTrue(PermissionState.granted.isGranted)
        XCTAssertFalse(PermissionState.notRunning.isGranted)
    }
    func testAutomationTargetsCoverEveryRequestedApp() {
        XCTAssertEqual(AutomationTargets.all.map(\.name),
                       ["Chrome", "Safari", "Opera GX", "Brave", "Arc", "Finder", "Preview", "Spotify"])
        // Every browser target is one the metadata helper actually samples.
        for target in AutomationTargets.all where !["Finder", "Preview", "Spotify"].contains(target.name) {
            XCTAssertTrue(BrowserSupport.browserIDs.contains(target.bundleID), target.name)
        }
    }
    func testPermissionRowTexts() {
        XCTAssertEqual(MenuText.permission("Chrome", .granted), "Chrome")
        XCTAssertEqual(MenuText.permission("Accessibility (window titles)", .missing),
                       "Accessibility (window titles) — not granted (click to fix)")
        XCTAssertEqual(MenuText.permission("Chrome", .notDetermined), "Chrome — not allowed yet (click to ask)")
        XCTAssertEqual(MenuText.permission("Chrome", .denied), "Chrome — denied (click to open Settings)")
        XCTAssertEqual(MenuText.permission("Arc", .notRunning), "Arc — not running")
        XCTAssertEqual(MenuText.permission("Arc", .unknown(-50)), "Arc — unknown (-50), click to retry")
    }
}
