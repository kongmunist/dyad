import XCTest
@testable import DyadCore

final class SettingsModelTests: XCTestCase {
    func testRowsFollowMenuOrderAndTexts() {
        let rows = PermissionRows.all(accessibility: true, inputMonitoring: false, location: .notDetermined,
                                      microphone: .notDetermined, fullDiskAccess: false,
                                      automation: ["com.google.Chrome": .granted, "com.apple.Safari": .denied])
        XCTAssertEqual(rows.map(\.name), ["Accessibility (window titles)", "Input Monitoring (keys + mouse)",
                                          "Full Disk Access (iPhone Screen Time)",
                                          "Location (Wi-Fi network name)", "Microphone (ambient noise level)"] + AutomationTargets.all.map(\.name))
        XCTAssertEqual(rows[0].title, "Accessibility (window titles)")
        XCTAssertEqual(rows[1].title, "Input Monitoring (keys + mouse) — not granted (click to fix)")
        XCTAssertEqual(rows[2].title, "Full Disk Access (iPhone Screen Time) — not granted (click to fix)")
        XCTAssertEqual(rows[3].title, "Location (Wi-Fi network name) — not allowed yet (click to ask)")
        XCTAssertEqual(rows[5].id, .automation(bundleID: "com.google.Chrome"))
        XCTAssertEqual(rows[5].title, "Chrome")
        XCTAssertEqual(rows[6].title, "Safari — denied (click to open Settings)")
        XCTAssertEqual(rows[7].title, "Opera GX — checking…", "no completed check yet")
        XCTAssertTrue(rows[7].isActionable, "a checking row stays clickable, as in the menu")
    }
    func testMarksAndInertRows() {
        let granted = PermissionRow(id: .location, name: "L", state: .granted)
        XCTAssertEqual(granted.mark, "✓"); XCTAssertFalse(granted.isActionable); XCTAssertNil(granted.fixButtonTitle)
        let closed = PermissionRow(id: .automation(bundleID: "x"), name: "Arc", state: .notRunning)
        XCTAssertEqual(closed.mark, "–"); XCTAssertFalse(closed.isActionable); XCTAssertNil(closed.fixButtonTitle)
        for state in [PermissionState.missing, .notDetermined, .denied, .unknown(-50)] {
            let row = PermissionRow(id: .accessibility, name: "A", state: state)
            XCTAssertEqual(row.mark, "✗"); XCTAssertTrue(row.isActionable)
        }
    }
    func testFixButtonsNameTheSharedClickAction() {
        XCTAssertEqual(PermissionRow(id: .accessibility, name: "", state: .missing).fixButtonTitle, "Grant…")
        XCTAssertEqual(PermissionRow(id: .inputMonitoring, name: "", state: .missing).fixButtonTitle, "Open Settings…")
        XCTAssertEqual(PermissionRow(id: .fullDiskAccess, name: "", state: .missing).fixButtonTitle, "Open Settings…")
        XCTAssertEqual(PermissionRow(id: .location, name: "", state: .notDetermined).fixButtonTitle, "Ask…")
        XCTAssertEqual(PermissionRow(id: .location, name: "", state: .denied).fixButtonTitle, "Open Settings…")
        XCTAssertEqual(PermissionRow(id: .microphone, name: "", state: .notDetermined).fixButtonTitle, "Ask…")
        XCTAssertEqual(PermissionRow(id: .microphone, name: "", state: .denied).fixButtonTitle, "Open Settings…")
        let chrome = PermissionRowID.automation(bundleID: "com.google.Chrome")
        XCTAssertEqual(PermissionRow(id: chrome, name: "", state: .denied).fixButtonTitle, "Open Settings…")
        XCTAssertEqual(PermissionRow(id: chrome, name: "", state: .notDetermined).fixButtonTitle, "Retry")
        XCTAssertEqual(PermissionRow(id: chrome, name: "", state: .unknown(-50)).fixButtonTitle, "Retry")
    }
    func testMenuBarIconDefaultsOn() throws {
        let suite = "SettingsModelTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(MenuBarIconSetting.isShown(defaults), "unset means shown")
        MenuBarIconSetting.set(false, defaults)
        XCTAssertFalse(MenuBarIconSetting.isShown(defaults))
        MenuBarIconSetting.set(true, defaults)
        XCTAssertTrue(MenuBarIconSetting.isShown(defaults))
        defaults.set("garbage", forKey: MenuBarIconSetting.key)
        XCTAssertTrue(MenuBarIconSetting.isShown(defaults), "unreadable value keeps the icon")
        XCTAssertEqual(MenuBarIconSetting.key, "showMenuBarIcon")
    }
    func testVersionLine() {
        XCTAssertEqual(SettingsText.version(short: "1.3", build: "4", schema: 3), "Version 1.3 (4) · schema 3")
        XCTAssertEqual(SettingsText.version(short: nil, build: nil, schema: 3), "Version ? · schema 3")
    }
}
