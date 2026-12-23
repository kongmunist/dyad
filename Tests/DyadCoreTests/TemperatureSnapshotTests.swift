import XCTest
@testable import DyadCore

final class TemperatureSnapshotTests: XCTestCase {
    func testMappedAveragesRejectMissingAndInvalidSensors() throws {
        let result = TemperatureSnapshot.summarize(["Tp00": 40.04, "Tp04": 50.08, "Tp08": 0, "Tp0C": .nan,
                                                    "Tg0U": 37.3, "TB1T": 23.2, "TB2T": 23.4, "TH0x": -1], chip: "Apple M5 Pro")
        let groups = try XCTUnwrap(result["groups"] as? [String: [String: Any]])
        XCTAssertEqual(groups["cpu"]?["status"] as? String, "partial")
        XCTAssertEqual(groups["cpu"]?["sensor_count"] as? Int, 2)
        XCTAssertEqual(groups["cpu"]?["mean_c"] as? Double, 45.1)
        XCTAssertEqual(groups["cpu"]?["max_c"] as? Double, 50.1)
        XCTAssertEqual(groups["battery"]?["mean_c"] as? Double, 23.3)
        XCTAssertEqual(groups["ssd_nand"]?["status"] as? String, "unavailable")
        XCTAssertNil(groups["ssd_nand"]?["max_c"])
        XCTAssertEqual(TemperatureSnapshot.summarize(["Tp00": 40, "Tg0U": 35, "TB1T": 25, "TB2T": 25, "TH0x": 25], chip: "Apple M5 Pro")["status"] as? String, "partial")
    }
    func testProcessorMappingsDoNotCarryOverToOtherGenerations() throws {
        XCTAssertFalse(TemperatureSnapshot.keys(chip: "Apple M4 Pro").contains("Tp00"))
        let result = TemperatureSnapshot.summarize(["Tp00": 45, "TB1T": 25], chip: "Apple M4 Pro")
        let groups = try XCTUnwrap(result["groups"] as? [String: [String: Any]])
        XCTAssertEqual(groups["cpu"]?["status"] as? String, "unsupported_chip")
        XCTAssertNil(groups["cpu"]?["max_c"])
        XCTAssertEqual(groups["battery"]?["max_c"] as? Double, 25)
        XCTAssertTrue(TemperatureSnapshot.keys(chip: "Unknown").isEmpty)
    }
}
