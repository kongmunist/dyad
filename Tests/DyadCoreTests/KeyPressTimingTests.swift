import XCTest
@testable import DyadCore

final class KeyPressTimingTests: XCTestCase {
    func testRepeatsDoNotRestartHoldAndReleaseConsumesPress() {
        var timing = KeyPressTiming()
        _ = timing.observe(code: 0, sourceNS: 100, down: true, repeatEvent: false)
        _ = timing.observe(code: 0, sourceNS: 200, down: true, repeatEvent: true)
        let released = timing.observe(code: 0, sourceNS: 350, down: false, repeatEvent: false)
        XCTAssertEqual(released["down_source_ns"] as? Int64, 100)
        XCTAssertEqual(released["hold_ns"] as? Int64, 250)
        XCTAssertEqual(timing.observe(code: 0, sourceNS: 400, down: false, repeatEvent: false)["pairing_status"] as? String, "unmatched_release")
    }
    func testCaptureGapsAndOrphanRepeatsNeverInventDurations() {
        var timing = KeyPressTiming()
        _ = timing.observe(code: 12, sourceNS: 100, down: true, repeatEvent: false)
        timing.reset()
        _ = timing.observe(code: 12, sourceNS: 200, down: true, repeatEvent: true)
        let released = timing.observe(code: 12, sourceNS: 300, down: false, repeatEvent: false)
        XCTAssertNil(released["hold_ns"])
        XCTAssertEqual(released["pairing_status"] as? String, "unmatched_release")
    }
    func testOverlappingKeysAndInvalidClockAreIndependent() {
        var timing = KeyPressTiming()
        _ = timing.observe(code: 0, sourceNS: 100, down: true, repeatEvent: false)
        _ = timing.observe(code: 1, sourceNS: 120, down: true, repeatEvent: false)
        XCTAssertNil(timing.observe(code: 0, sourceNS: 90, down: false, repeatEvent: false)["hold_ns"])
        XCTAssertEqual(timing.observe(code: 1, sourceNS: 170, down: false, repeatEvent: false)["hold_ns"] as? Int64, 50)
    }
}
