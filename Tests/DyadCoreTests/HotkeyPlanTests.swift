import XCTest
@testable import DyadCore

final class HotkeyPlanTests: XCTestCase {
    private let json = """
    {"version": 1, "generated_ms": 5, "parameters": {"min_share": 0.03},
     "scopes": {
      "web:x.com": {"visits": 9, "slots": {"1": {"id": "a", "title": "Notifications", "since_ms": 1,
         "evidence": {"count": 4}, "stop_before": "Post",
         "steps": [{"type": "press", "action": "press", "role": "Link", "match": "url",
                    "value": "https://x.com/notifications", "label": "Notifications"},
                   {"type": "key", "combo": "cmd+V", "key_code": 9, "flags": 1048576, "label": "cmd+V"}]}}},
      "app:Google Chrome": {"visits": 3, "slots": {"2": {"id": "b", "title": "Close", "steps": []}}},
      "web:empty.test": {"visits": 1, "slots": {}}}}
    """

    private func plan() throws -> HotkeyPlan {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("plan-\(UUID().uuidString).json")
        try json.data(using: .utf8)!.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try HotkeyPlan.load(url)
    }

    func testDecodesPlannerOutputAndIgnoresUnknownFields() throws {
        let slot = try XCTUnwrap(plan().scopes["web:x.com"]?.slots["1"])
        XCTAssertEqual(slot.title, "Notifications")
        XCTAssertEqual(slot.stopBefore, "Post")
        XCTAssertEqual(slot.steps[0].match, "url")
        XCTAssertEqual(slot.steps[1].keyCode, 9)
        XCTAssertEqual(slot.steps[1].flags, 0x100000)
    }

    func testRejectsUnknownPlanVersion() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("plan-\(UUID().uuidString).json")
        try #"{"version": 2, "scopes": {}}"#.data(using: .utf8)!.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try HotkeyPlan.load(url)) {
            XCTAssertEqual($0 as? HotkeyPlan.PlanError, .unsupportedVersion(2))
        }
    }

    func testWebsiteSlotsWinAndTheAppIsTheFallback() throws {
        let plan = try plan()
        XCTAssertEqual(plan.slots(app: "Google Chrome", url: "https://www.x.com/home?a=1").scope, "web:x.com")
        // A site without slots, an unknown site and a non-web page all fall back to the browser's own slots.
        for url in ["https://empty.test/", "https://unknown.test/", "chrome://newtab/"] {
            let found = plan.slots(app: "Google Chrome", url: url)
            XCTAssertEqual(found.scope, "app:Google Chrome", url)
            XCTAssertEqual(found.slots["2"]?.title, "Close")
        }
        XCTAssertTrue(plan.slots(app: "Notes", url: nil).slots.isEmpty)
        XCTAssertEqual(plan.slots(app: "Notes", url: nil).scope, "app:Notes")
    }

    func testScopeNamesMatchThePlanner() {
        XCTAssertEqual(HotkeyMatching.scope(app: "Google Chrome", url: "https://WWW.Example.com/a"), "web:example.com")
        XCTAssertEqual(HotkeyMatching.scope(app: "Google Chrome", url: "http://127.0.0.1:8765/?fit"), "web:127.0.0.1:8765")
        XCTAssertEqual(HotkeyMatching.scope(app: "Finder", url: "file:///Users/x/Downloads/"), "app:Finder")
        XCTAssertEqual(HotkeyMatching.scope(app: nil, url: nil), "app:unknown")
    }

    func testLabelsAreCleanedLikeThePlanner() {
        XCTAssertEqual(HotkeyMatching.cleanLabel("  Start \n Scan\t+ Config "), "Start Scan + Config")
        XCTAssertEqual(HotkeyMatching.cleanLabel(String(repeating: "x", count: 100)).count, 80)
        XCTAssertEqual(HotkeyMatching.cleanLabel(nil), "")
    }

    func testSelectorPrefersTheIdentifierThenThreeClasses() {
        XCTAssertEqual(HotkeyMatching.selector(domID: "packed", classes: ["a"]), "#packed")
        XCTAssertEqual(HotkeyMatching.selector(domID: "", classes: ["a", "b", "c", "d"]), ".a.b.c")
        XCTAssertNil(HotkeyMatching.selector(domID: nil, classes: []))
    }

    func testStepMatchesByItsRecordedIdentityAndRole() {
        func step(_ match: String, _ value: String, role: String = "Button") -> HotkeyPlan.Step {
            HotkeyPlan.Step(type: "press", action: "press", role: role, match: match, value: value)
        }
        func matches(_ step: HotkeyPlan.Step, role: String = "AXButton", name: String? = nil, url: String? = nil,
                     domID: String? = nil, classes: [String] = [], inner: String? = nil) -> Bool {
            HotkeyMatching.matches(step, role: role, name: name, url: url, domID: domID, classes: classes) { inner }
        }
        XCTAssertTrue(matches(step("name", "Stop Scan"), name: " Stop  Scan "))
        XCTAssertFalse(matches(step("name", "Stop Scan"), name: "Stop Scan 2"))
        XCTAssertFalse(matches(step("name", "Stop Scan"), role: "AXLink", name: "Stop Scan"))
        XCTAssertTrue(matches(step("url", "https://x.com/notifications", role: "Link"), role: "AXLink",
                              name: "Notifications (3 unread)", url: "https://x.com/notifications"))
        XCTAssertTrue(matches(step("selector", "#packed"), name: "Packed (4)", domID: "packed"))
        XCTAssertTrue(matches(step("selector", ".tile.clickable", role: "Group"), role: "AXGroup", classes: ["tile", "clickable"]))
        XCTAssertTrue(matches(step("inner", "Open tile", role: "Group"), role: "AXGroup", inner: "Open tile"))
        // A named element is never matched through the text beneath it.
        XCTAssertFalse(matches(step("inner", "Open tile", role: "Group"), role: "AXGroup", name: "Named", inner: "Open tile"))
        XCTAssertFalse(matches(step("name", ""), name: ""))
    }
}
