import XCTest
@testable import DyadCore

final class DisplayTopologyTests: XCTestCase {
    func testCanonicalOrderAndTelemetryFieldsCountExternalMonitors() {
        let ext = DisplayDescriptor(
            id: 69734400,
            name: "Studio Display",
            builtin: false,
            main: false,
            vendorID: 1552,
            modelID: 44615,
            x: 1800,
            y: -271,
            width: 2560,
            height: 1440,
            pixelWidth: 5120,
            pixelHeight: 2880,
            scale: 2.0
        )
        let builtin = DisplayDescriptor(
            id: 1,
            name: "Built-in Retina Display",
            builtin: true,
            main: true,
            vendorID: 1552,
            modelID: 41051,
            x: 0,
            y: 0,
            width: 1800,
            height: 1169,
            pixelWidth: 3600,
            pixelHeight: 2338,
            scale: 2.0
        )

        // Ordering is deterministic regardless of input order
        let f1 = DisplayTopology.telemetryFields(from: [ext, builtin])
        let f2 = DisplayTopology.telemetryFields(from: [builtin, ext])
        XCTAssertEqual(TelemetryJSON.encode(f1), TelemetryJSON.encode(f2))
        XCTAssertEqual(f1["count"] as? Int, 2)
        XCTAssertEqual(f1["external_count"] as? Int, 1)
        XCTAssertEqual(f1["has_external"] as? Bool, true)

        let list = f1["displays"] as? [[String: Any]]
        XCTAssertEqual(list?.count, 2)
        XCTAssertEqual(list?.first?["name"] as? String, "Built-in Retina Display")
        XCTAssertEqual(list?.last?["name"] as? String, "Studio Display")
        XCTAssertEqual(list?.last?["builtin"] as? Bool, false)

        // Laptop-only case
        let laptopOnly = DisplayTopology.telemetryFields(from: [builtin])
        XCTAssertEqual(laptopOnly["count"] as? Int, 1)
        XCTAssertEqual(laptopOnly["external_count"] as? Int, 0)
        XCTAssertEqual(laptopOnly["has_external"] as? Bool, false)
    }

    func testEnvironmentFilterEmitsOnlyOnTopologyChangeOrConfirmation() {
        let builtin = DisplayDescriptor(id: 1, name: "Built-in", builtin: true, main: true, x: 0, y: 0, width: 1800, height: 1169)
        let ext = DisplayDescriptor(id: 42, name: "LG UltraFine", builtin: false, main: false, x: 1800, y: 0, width: 2560, height: 1440)

        var filter = EnvironmentObservationFilter(confirmationIntervalMS: 300_000)
        // Initial laptop-only emits
        XCTAssertNotNil(filter.prepare(["display_topology": DisplayTopology.telemetryFields(from: [builtin])], epochMS: 1_000))
        // Unchanged 30s later is suppressed
        XCTAssertNil(filter.prepare(["display_topology": DisplayTopology.telemetryFields(from: [builtin])], epochMS: 31_000))
        // Plugging in external monitor emits immediately
        let plugged = filter.prepare(["display_topology": DisplayTopology.telemetryFields(from: [ext, builtin])], epochMS: 35_000)
        XCTAssertNotNil(plugged)
        let topo = plugged?["display_topology"] as? [String: Any]
        XCTAssertEqual(topo?["has_external"] as? Bool, true)
        XCTAssertEqual(topo?["external_count"] as? Int, 1)
        // Same topology in reverse input order is suppressed
        XCTAssertNil(filter.prepare(["display_topology": DisplayTopology.telemetryFields(from: [builtin, ext])], epochMS: 65_000))
    }

    func testDisplayForWindowUsesMaxOverlapAndNearestFallback() {
        let builtin = DisplayDescriptor(id: 1, name: "Built-in", builtin: true, main: true, x: 0, y: 0, width: 1800, height: 1169)
        let ext = DisplayDescriptor(id: 42, name: "External", builtin: false, main: false, x: 1800, y: 0, width: 2560, height: 1440)
        let displays = [builtin, ext]

        // Fully on built-in
        let d1 = DisplayTopology.displayForWindow(x: 100, y: 100, width: 1200, height: 800, displays: displays)
        XCTAssertEqual(d1?.id, 1)
        XCTAssertEqual(d1?.builtin, true)

        // Straddling boundary, 75% on external -> picks external
        let d2 = DisplayTopology.displayForWindow(x: 1550, y: 100, width: 1000, height: 800, displays: displays)
        XCTAssertEqual(d2?.id, 42)
        XCTAssertEqual(d2?.builtin, false)

        // Off-screen to the right -> nearest fallback picks external
        let d3 = DisplayTopology.displayForWindow(x: 5000, y: 200, width: 400, height: 300, displays: displays)
        XCTAssertEqual(d3?.id, 42)
    }

    func testWindowContextCodableRoundTripWithDisplayFields() throws {
        var ctx = WindowContext(state: "active", accessibility: "observed")
        ctx.app = "Ghostty"
        ctx.displayID = 42
        ctx.displayBuiltin = false
        let json = try ctx.json()
        XCTAssertTrue(json.contains("\"displayID\":42"))
        XCTAssertTrue(json.contains("\"displayBuiltin\":false"))
        let decoded = try JSONDecoder().decode(WindowContext.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.displayID, 42)
        XCTAssertEqual(decoded.displayBuiltin, false)

        // Legacy context JSON without display fields still decodes cleanly
        let legacy = #"{"accessibility":"observed","app":"Ghostty","state":"active"}"#
        let decodedLegacy = try JSONDecoder().decode(WindowContext.self, from: Data(legacy.utf8))
        XCTAssertNil(decodedLegacy.displayID)
        XCTAssertNil(decodedLegacy.displayBuiltin)
    }
}
