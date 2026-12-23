import CoreGraphics
import XCTest
@testable import DyadCore

final class FocusHUDFollowPolicyTests: XCTestCase {
    private let screenA = CGRect(x: 0, y: 0, width: 1512, height: 982)
    private let screenB = CGRect(x: 1512, y: 0, width: 2560, height: 1440)

    func testInstantCursorSnapWhenClearlyInsideNewDisplayAndEdgeSettleOnSeam() {
        let policy = FocusHUDFollowPolicy(initialDisplayID: 1)

        // Grazing 2pt inside Screen B's left seam -> 30ms edge settle (no flicker on 1px border brush)
        let seam = policy.observeCursor(point: CGPoint(x: 1514, y: 500), screenID: 2, screenFrame: screenB)
        XCTAssertEqual(seam, .deferEdgeSettle(displayID: 2, delayMS: FocusHUDFollowPolicy.edgeSettleDelayMS))
        XCTAssertEqual(policy.currentDisplayID, 1)

        // Crossing >= 6pt into Screen B -> instantaneous 0ms snap!
        let clear = policy.observeCursor(point: CGPoint(x: 1530, y: 500), screenID: 2, screenFrame: screenB)
        XCTAssertEqual(clear, .snap(displayID: 2, reorderFront: false))
        XCTAssertEqual(policy.currentDisplayID, 2)

        // Further moves on Screen B -> no-op
        XCTAssertEqual(policy.observeCursor(point: CGPoint(x: 1900, y: 700), screenID: 2, screenFrame: screenB), .none)

        // Clicking even 1pt inside Screen A -> instantaneous 0ms snap!
        let click = policy.observeCursor(point: CGPoint(x: 1511, y: 500), screenID: 1, screenFrame: screenA, isClick: true)
        XCTAssertEqual(click, .snap(displayID: 1, reorderFront: false))
        XCTAssertEqual(policy.currentDisplayID, 1)
    }

    func testKeyboardAppSwitchFollowsImmediatelyAndIgnoresParkedMouseJitter() {
        let policy = FocusHUDFollowPolicy(initialDisplayID: 1)
        let parkedMouse = CGPoint(x: 700, y: 400)

        // User Cmd+Tabs to Ghostty on Screen B while mouse stays parked on Screen A
        let switched = policy.observeActiveContext(
            app: "Ghostty",
            bundleID: "com.mitchellh.ghostty",
            pid: 100,
            windowToken: 1,
            displayID: 2,
            isTransientNoise: false,
            isSelfApp: false,
            currentCursorPoint: parkedMouse,
            currentCursorDisplayID: 1
        )
        XCTAssertEqual(switched, .snap(displayID: 2, reorderFront: true))
        XCTAssertEqual(policy.currentDisplayID, 2)

        // 3pt optical-mouse desk jitter on Screen A must NOT yank HUD back to Screen A
        let jitter = policy.observeCursor(point: CGPoint(x: 703, y: 401), screenID: 1, screenFrame: screenA)
        XCTAssertEqual(jitter, .none)
        XCTAssertEqual(policy.currentDisplayID, 2)

        // Intentional 20pt cursor movement on Screen A snaps HUD right back to Screen A
        let intentional = policy.observeCursor(point: CGPoint(x: 725, y: 400), screenID: 1, screenFrame: screenA)
        XCTAssertEqual(intentional, .snap(displayID: 1, reorderFront: false))
        XCTAssertEqual(policy.currentDisplayID, 1)
    }

    func testPassiveTitleTickDoesNotYankHUDFromCursorDisplay() {
        let policy = FocusHUDFollowPolicy(initialDisplayID: 1)

        // Ghostty focused on Screen A
        _ = policy.observeActiveContext(
            app: "Ghostty", bundleID: "com.mitchellh.ghostty", pid: 100, windowToken: 7, displayID: 1,
            isTransientNoise: false, isSelfApp: false, currentCursorPoint: CGPoint(x: 400, y: 400), currentCursorDisplayID: 1
        )

        // User moves mouse to Screen B to read docs
        XCTAssertEqual(
            policy.observeCursor(point: CGPoint(x: 1800, y: 500), screenID: 2, screenFrame: screenB),
            .snap(displayID: 2, reorderFront: false)
        )

        // Same Ghostty window emits a title update on Screen A -> MUST NOT pull HUD back!
        let titleTick = policy.observeActiveContext(
            app: "Ghostty", bundleID: "com.mitchellh.ghostty", pid: 100, windowToken: 7, displayID: 1,
            isTransientNoise: false, isSelfApp: false, currentCursorPoint: CGPoint(x: 1800, y: 500), currentCursorDisplayID: 2
        )
        XCTAssertEqual(titleTick, .none)
        XCTAssertEqual(policy.currentDisplayID, 2)

        // Cmd+~ to a DIFFERENT Ghostty window (token 8) on Screen A -> DOES snap immediately!
        let windowSwitch = policy.observeActiveContext(
            app: "Ghostty", bundleID: "com.mitchellh.ghostty", pid: 100, windowToken: 8, displayID: 1,
            isTransientNoise: false, isSelfApp: false, currentCursorPoint: CGPoint(x: 1800, y: 500), currentCursorDisplayID: 2
        )
        XCTAssertEqual(windowSwitch, .snap(displayID: 1, reorderFront: true))
    }

    func testTransientOverlaysAndSelfAppAreIgnored() {
        let policy = FocusHUDFollowPolicy(initialDisplayID: 1)

        XCTAssertEqual(
            policy.observeActiveContext(
                app: "Spotlight", bundleID: "com.apple.Spotlight", pid: 200, windowToken: 1, displayID: 2,
                isTransientNoise: true, isSelfApp: false, currentCursorPoint: nil, currentCursorDisplayID: nil
            ),
            .none
        )
        XCTAssertEqual(
            policy.observeActiveContext(
                app: "Dyad", bundleID: "com.dyad.app", pid: 300, windowToken: 1, displayID: 2,
                isTransientNoise: false, isSelfApp: true, currentCursorPoint: nil, currentCursorDisplayID: nil
            ),
            .none
        )
        XCTAssertEqual(policy.currentDisplayID, 1)
    }

    func testSpaceChangeAndFocusedWindowDragFollowImmediately() {
        let policy = FocusHUDFollowPolicy(initialDisplayID: 1)

        // Space change always snaps & reorders front
        XCTAssertEqual(policy.observeSpaceChange(preferredDisplayID: 1), .snap(displayID: 1, reorderFront: true))

        // Dragging a window onto Screen B follows immediately
        XCTAssertEqual(
            policy.observeFocusedWindowDisplay(displayID: 2, currentCursorPoint: CGPoint(x: 1600, y: 500), currentCursorDisplayID: 2),
            .snap(displayID: 2, reorderFront: true)
        )
        XCTAssertEqual(policy.currentDisplayID, 2)
    }
}
