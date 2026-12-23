import XCTest
@testable import DyadCore

final class BoundedChildProcessTests: XCTestCase {
    func testSuccessfulHelperReturnsOutput() {
        let done = expectation(description: "result")
        let child = BoundedChildProcess(executable: URL(fileURLWithPath: "/bin/echo"),
                                        arguments: ["scalar-result"], timeout: 2)
        child.start { result in
            guard case .exited(let status, let data) = result else {
                XCTFail("Unexpected result: \(result)"); done.fulfill(); return
            }
            XCTAssertEqual(status, 0)
            XCTAssertEqual(String(data: data, encoding: .utf8), "scalar-result\n")
            done.fulfill()
        }
        wait(for: [done], timeout: 3)
    }

    func testHungSetupIgnoringTERMIsKilledByIndependentWatchdog() {
        let done = expectation(description: "watchdog")
        // Simulates a setup call that never returns and cannot be cancelled with TERM.
        let child = BoundedChildProcess(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; while :; do :; done"], timeout: 0.2)
        let started = Date()
        child.start { result in
            if case .timedOut = result {} else { XCTFail("Unexpected result: \(result)") }
            XCTAssertLessThan(Date().timeIntervalSince(started), 2)
            done.fulfill()
        }
        wait(for: [done], timeout: 3)
    }

    func testCancelStopsHelperWithoutWaitingForItsDeadline() {
        let done = expectation(description: "cancelled")
        let child = BoundedChildProcess(executable: URL(fileURLWithPath: "/bin/sleep"),
                                        arguments: ["30"], timeout: 30)
        child.start { result in
            if case .cancelled = result {} else { XCTFail("Unexpected result: \(result)") }
            done.fulfill()
        }
        child.cancel()
        wait(for: [done], timeout: 2)
    }

    func testLaunchFailureAndCrashAreReported() {
        let failed = expectation(description: "launch failure")
        let crashed = expectation(description: "crashed helper")
        let missing = BoundedChildProcess(executable: URL(fileURLWithPath: "/nonexistent/dyad-helper"),
                                          arguments: [], timeout: 1)
        missing.start { result in
            if case .launchFailed = result {} else { XCTFail("Unexpected result: \(result)") }
            failed.fulfill()
        }
        let child = BoundedChildProcess(executable: URL(fileURLWithPath: "/bin/sh"),
                                        arguments: ["-c", "kill -KILL $$"], timeout: 2)
        child.start { result in
            guard case .exited(let status, _) = result else {
                XCTFail("Unexpected result: \(result)"); crashed.fulfill(); return
            }
            XCTAssertNotEqual(status, 0)
            crashed.fulfill()
        }
        wait(for: [failed, crashed], timeout: 3)
    }

    func testOversizedResultIsRejected() {
        let done = expectation(description: "bounded result")
        let child = BoundedChildProcess(executable: URL(fileURLWithPath: "/usr/bin/printf"),
            arguments: ["%s", String(repeating: "x", count: 9000)], timeout: 2)
        child.start { result in
            if case .outputTooLarge = result {} else { XCTFail("Unexpected result: \(result)") }
            done.fulfill()
        }
        wait(for: [done], timeout: 3)
    }
}
