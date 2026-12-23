import XCTest
@testable import DyadCore

final class EnvironmentObservationFilterTests: XCTestCase {
    func testChangesAndConfirmationsUseIndependentClocks() throws {
        var filter = EnvironmentObservationFilter()
        let lid: [String: Any] = ["status": "ok", "degrees": 95]
        let light: [String: Any] = ["status": "ok", "percent": 68.8]
        XCTAssertEqual(try XCTUnwrap(filter.prepare(["lid_angle": lid, "screen_brightness": light], epochMS: 1000)).count, 2)
        for second in 2..<60 { XCTAssertNil(filter.prepare(["lid_angle": lid, "screen_brightness": light], epochMS: Int64(second * 1000))) }
        let changed = try XCTUnwrap(filter.prepare(["lid_angle": ["status": "ok", "degrees": 96], "screen_brightness": light], epochMS: 60_000))
        XCTAssertNotNil(changed["lid_angle"]); XCTAssertNil(changed["screen_brightness"])
        let confirmation = try XCTUnwrap(filter.prepare(["lid_angle": ["status": "ok", "degrees": 96], "screen_brightness": light], epochMS: 61_000))
        XCTAssertNil(confirmation["lid_angle"]); XCTAssertNotNil(confirmation["screen_brightness"])
    }
    func testUnavailableAndRecoveryAreRecordedWithoutInventedValues() throws {
        var filter = EnvironmentObservationFilter()
        XCTAssertNotNil(filter.prepare(["lid_angle": ["status": "unavailable"]], epochMS: 0))
        XCTAssertNil(filter.prepare(["lid_angle": ["status": "unavailable"]], epochMS: 1000))
        let recovered = try XCTUnwrap(filter.prepare(["lid_angle": ["status": "ok", "degrees": 90]], epochMS: 2000))
        XCTAssertEqual((recovered["lid_angle"] as? [String: Any])?["degrees"] as? Int, 90)
    }
}
