import XCTest
@testable import DyadCore

final class NotificationBannerStateTests: XCTestCase {
    func testOriginsUseKnownAppLabelsIncludingClosedAppsAndAliases() {
        let installed = NotificationAppIdentity(name: "Example App", bundleID: "local.example.app", aliases: ["Example"])
        XCTAssertEqual(NotificationOriginResolver.resolve(description: "Example, A notification", apps: [installed]), installed)
        XCTAssertEqual(NotificationOriginResolver.resolve(description: "Example App", apps: [installed]), installed)
        XCTAssertNil(NotificationOriginResolver.resolve(description: "Someone, Example App sent a message", apps: [installed]))
        XCTAssertNil(NotificationOriginResolver.resolve(description: "Unknown App, A notification", apps: [installed]))
    }
    func testOriginsPreferLongestLabelAndRejectAmbiguousNames() {
        let short = NotificationAppIdentity(name: "Acme", bundleID: "local.acme")
        let long = NotificationAppIdentity(name: "Acme, Inc", bundleID: "local.acme.inc")
        XCTAssertEqual(NotificationOriginResolver.resolve(description: "Acme, Inc, New item", apps: [short, long]), long)
        let duplicate = NotificationAppIdentity(name: "Acme", bundleID: "local.other.acme")
        XCTAssertNil(NotificationOriginResolver.resolve(description: "Acme, New item", apps: [short, duplicate]))
    }
    func testHistoryWidgetsAndHiddenElementsDoNotQualify() {
        XCTAssertTrue(NotificationBannerRole.accepts(subrole: "AXNotificationCenterAlertStack", historyOpen: false, visible: true))
        XCTAssertFalse(NotificationBannerRole.accepts(subrole: "AXNotificationCenterAlertStack", historyOpen: true, visible: true))
        XCTAssertFalse(NotificationBannerRole.accepts(subrole: "AXNotificationCenterAlert", historyOpen: false, visible: false))
        XCTAssertFalse(NotificationBannerRole.accepts(subrole: "AXHostingView", historyOpen: false, visible: true))
        XCTAssertFalse(NotificationBannerRole.accepts(subrole: "AXUnknown", historyOpen: false, visible: true))
    }
    func testExistingBannerAndRepeatedCallbacksAreNotNewArrivals() {
        var state = NotificationBannerState()
        let first = NotificationBannerObservation(token: 1, fingerprint: "a")
        XCTAssertEqual(state.update([first]).map(\.event), ["already_visible"])
        XCTAssertTrue(state.update([first, first]).isEmpty)
        let updated = NotificationBannerObservation(token: 1, fingerprint: "b")
        XCTAssertEqual(state.update([updated]).map(\.event), ["updated"])
        XCTAssertEqual(state.update([]).map(\.event), ["disappeared"])
        XCTAssertEqual(state.update([first]).map(\.event), ["appeared"])
    }
    func testIncompleteScanCannotInventDisappearanceOrConsumeBaseline() {
        var state = NotificationBannerState()
        let banner = NotificationBannerObservation(token: 1, fingerprint: "a")
        XCTAssertTrue(state.update([], complete: false).isEmpty)
        XCTAssertEqual(state.update([banner]).map(\.event), ["already_visible"])
        XCTAssertTrue(state.update([], complete: false).isEmpty)
        XCTAssertTrue(state.update([banner]).isEmpty)
        state.reset()
        XCTAssertEqual(state.update([banner]).map(\.event), ["already_visible"])
    }
}
