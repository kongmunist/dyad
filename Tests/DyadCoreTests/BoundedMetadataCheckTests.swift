import XCTest
@testable import DyadCore

final class BoundedMetadataCheckTests: XCTestCase {
    func testHungTargetDoesNotBlockOthersOrCreateDuplicateWorkers() {
        let checks = BoundedMetadataCheck()
        let release = DispatchSemaphore(value: 0)
        let started = expectation(description: "check started")
        defer { release.signal() }
        let begin = Date()
        XCTAssertNil(checks.resolve("hung", timeout: 0.02) {
            started.fulfill(); release.wait(); return 0
        })
        wait(for: [started], timeout: 1)
        XCTAssertNil(checks.resolve("hung", timeout: 0.02) {
            XCTFail("Must reuse the blocked check"); return -1
        })
        XCTAssertEqual(checks.resolve("other", timeout: 1) { 0 }, 0)
        XCTAssertLessThan(Date().timeIntervalSince(begin), 1)
    }

    func testLateResultIsReusedAndExplicitInvalidationRechecks() {
        let checks = BoundedMetadataCheck()
        let release = DispatchSemaphore(value: 0)
        XCTAssertNil(checks.resolve("target", timeout: 0.01) { release.wait(); return 0 })
        release.signal()
        XCTAssertEqual(checks.resolve("target", timeout: 1) {
            XCTFail("Late result should be reused"); return -1
        }, 0)
        XCTAssertEqual(checks.resolve("target", timeout: 1) { -1 }, 0)
        checks.invalidate("target")
        XCTAssertEqual(checks.resolve("target", timeout: 1) { -1743 }, -1743)
        XCTAssertEqual(checks.resolve("target", timeout: 1, maxAge: 0) { 0 }, 0)
    }
}
