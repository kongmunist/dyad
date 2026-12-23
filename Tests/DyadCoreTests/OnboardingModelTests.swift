import XCTest
@testable import DyadCore

final class OnboardingModelTests: XCTestCase {
    func testAutoPresentTriggersWhenAccessibilityOrInputMissingAndRespectsSuppress() {
        XCTAssertTrue(OnboardingModel.shouldAutoPresent(
            accessibility: false, inputMonitoring: true, inputTapRunning: true,
            keysOrMouseWanted: true, suppressAutoShow: false
        ))
        XCTAssertTrue(OnboardingModel.shouldAutoPresent(
            accessibility: true, inputMonitoring: false, inputTapRunning: false,
            keysOrMouseWanted: true, suppressAutoShow: false
        ))
        XCTAssertTrue(OnboardingModel.shouldAutoPresent(
            accessibility: true, inputMonitoring: true, inputTapRunning: false,
            keysOrMouseWanted: true, suppressAutoShow: false
        ))
        XCTAssertFalse(OnboardingModel.shouldAutoPresent(
            accessibility: true, inputMonitoring: true, inputTapRunning: true,
            keysOrMouseWanted: true, suppressAutoShow: false
        ))
        XCTAssertFalse(OnboardingModel.shouldAutoPresent(
            accessibility: false, inputMonitoring: false, inputTapRunning: false,
            keysOrMouseWanted: true, suppressAutoShow: true
        ))
    }

    func testBuildReflectsBlockedWorkingAndNeedsRestartStates() {
        var blockedSnap = RecordingSnapshot()
        blockedSnap.accessibility = false
        blockedSnap.inputMonitoring = false
        blockedSnap.inputTapRunning = false
        blockedSnap.keysEnabled = false
        blockedSnap.mouseEnabled = false

        let autoDenied: [String: PermissionState] = [
            "com.google.Chrome": .denied,
            "com.apple.Safari": .notRunning,
        ]
        let rows = PermissionRows.all(
            accessibility: false,
            inputMonitoring: false,
            location: .notDetermined,
            microphone: .notDetermined,
            fullDiskAccess: false,
            automation: autoDenied
        )
        let state = OnboardingModel.build(
            snapshot: blockedSnap,
            rows: rows,
            fullDiskAccess: false,
            imuEnabled: true,
            noiseEnabled: false,
            locationState: .notDetermined,
            microphoneState: .notDetermined,
            automationStates: autoDenied
        )
        XCTAssertFalse(state.isCoreReady)
        XCTAssertEqual(state.coreGrantedCount, 0)
        XCTAssertEqual(state.capabilities.first(where: { $0.id == "windows" })?.status, .blocked)
        XCTAssertEqual(state.capabilities.first(where: { $0.id == "input" })?.status, .blocked)
        XCTAssertEqual(state.capabilities.first(where: { $0.id == "urls" })?.status, .blocked)
        XCTAssertEqual(state.capabilities.first(where: { $0.id == "archives" })?.status, .degraded)

        // All granted and running -> fully ready!
        var readySnap = RecordingSnapshot()
        readySnap.accessibility = true
        readySnap.inputMonitoring = true
        readySnap.inputTapRunning = true
        readySnap.keysEnabled = true
        readySnap.mouseEnabled = true
        readySnap.urlCollectorHealthy = true
        let autoGranted: [String: PermissionState] = ["com.google.Chrome": .granted]
        let readyRows = PermissionRows.all(
            accessibility: true,
            inputMonitoring: true,
            location: .granted,
            microphone: .granted,
            fullDiskAccess: true,
            automation: autoGranted
        )
        let ready = OnboardingModel.build(
            snapshot: readySnap,
            rows: readyRows,
            fullDiskAccess: true,
            imuEnabled: true,
            noiseEnabled: true,
            locationState: .granted,
            microphoneState: .granted,
            automationStates: autoGranted
        )
        XCTAssertTrue(ready.isCoreReady)
        XCTAssertEqual(ready.coreGrantedCount, ready.coreTotalCount)
        XCTAssertEqual(ready.headline, "Dyad is fully set up")
        XCTAssertEqual(ready.capabilities.first(where: { $0.id == "input" })?.status, .working)
        XCTAssertEqual(ready.capabilities.first(where: { $0.id == "urls" })?.status, .working)

        // Input Monitoring granted but tap not yet running -> needsRestartHint = true
        var restartSnap = readySnap
        restartSnap.inputTapRunning = false
        let restartState = OnboardingModel.build(
            snapshot: restartSnap,
            rows: readyRows,
            fullDiskAccess: true,
            imuEnabled: true,
            noiseEnabled: false,
            locationState: .notDetermined,
            microphoneState: .notDetermined,
            automationStates: autoGranted
        )
        XCTAssertTrue(restartState.needsRestartHint)
        XCTAssertEqual(restartState.capabilities.first(where: { $0.id == "input" })?.status, .degraded)
    }
}
