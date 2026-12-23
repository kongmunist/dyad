import XCTest
@testable import DyadCore

final class MetadataChangeFilterTests: XCTestCase {
    func testAudioInputActivityChangesAreIndependentOfOutputState() throws {
        var filter = MetadataChangeFilter()
        let idle: [String: Any] = ["audio_activity": ["processes": [["pid": 1, "running_input": false]]]]
        let active: [String: Any] = ["audio_activity": ["processes": [["pid": 1, "running_input": true]]]]
        XCTAssertNotNil(filter.prepare(idle, epochMS: 1000)?["audio_activity"])
        XCTAssertNil(filter.prepare(idle, epochMS: 2000))
        XCTAssertNotNil(filter.prepare(active, epochMS: 3000)?["audio_activity"])
        XCTAssertNil(filter.prepare(active, epochMS: 4000))
        XCTAssertNotNil(filter.prepare(idle, epochMS: 5000)?["audio_activity"])
    }
    func testStageTimingsDoNotCauseExtraWrites() throws {
        var filter = MetadataChangeFilter()
        var sample: [String: Any] = ["pid": 1, "url": "a", "permission_check_ms": ["app": 500.0], "applescript_ms": ["app": 10.0], "spotify_query_ms": 100.0]
        XCTAssertNotNil(filter.prepare(sample, epochMS: 1000))
        sample["permission_check_ms"] = ["app": 0.01]
        sample["applescript_ms"] = ["app": 12.0]
        sample["spotify_query_ms"] = 50.0
        XCTAssertNil(filter.prepare(sample, epochMS: 2000))
        XCTAssertNotNil(try XCTUnwrap(filter.prepare(sample, epochMS: 61_000))["permission_check_ms"])
    }
    func testURLTransitionsSurviveMusicUpdatesAndRepeatedSamples() throws {
        var filter = MetadataChangeFilter()
        var sample: [String: Any] = ["pid": 1, "window_token": 2, "url": "https://example.com", "stale": false]
        XCTAssertEqual(filter.prepare(sample, epochMS: 1000)?["url"] as? String, "https://example.com")
        sample["sample_started_ms"] = 2000
        XCTAssertNil(filter.prepare(sample, epochMS: 2000))
        sample["spotify"] = ["position_s": 42]
        XCTAssertNil(try XCTUnwrap(filter.prepare(sample, epochMS: 3000))["url"])
        sample["url"] = "https://example.com/login"
        XCTAssertEqual(filter.prepare(sample, epochMS: 4000)?["url"] as? String, "https://example.com/login")
        sample["url"] = "https://example.com"
        XCTAssertNotNil(filter.prepare(sample, epochMS: 5000)?["url"])
        XCTAssertNil(try XCTUnwrap(filter.prepare(sample, epochMS: 65_000))["url"], "health heartbeat must not duplicate URL")
    }
    func testStaleResultDoesNotReplaceLastURLAndWindowsRemainIndependent() throws {
        var filter = MetadataChangeFilter()
        var sample: [String: Any] = ["pid": 1, "window_token": 2, "url": "a", "stale": false]
        _ = filter.prepare(sample, epochMS: 1000)
        sample["stale"] = true; sample["url"] = "b"
        XCTAssertNil(try XCTUnwrap(filter.prepare(sample, epochMS: 2000))["url"])
        sample["stale"] = false
        XCTAssertEqual(filter.prepare(sample, epochMS: 3000)?["url"] as? String, "b")
        sample["window_token"] = 3
        XCTAssertNotNil(filter.prepare(sample, epochMS: 4000)?["url"])
    }
    func testAudioRouteAndNoiseModeChangesAreRetainedWithoutURLDuplication() throws {
        var filter = MetadataChangeFilter()
        var sample: [String: Any] = ["pid": 1, "window_token": 2, "url": "a",
                                    "audio": ["uid": "headphones", "noise_control": ["mode": "anc"]]]
        _ = filter.prepare(sample, epochMS: 1000)
        XCTAssertNil(filter.prepare(sample, epochMS: 2000))
        sample["audio"] = ["uid": "headphones", "noise_control": ["mode": "transparency"]]
        let modeChange = try XCTUnwrap(filter.prepare(sample, epochMS: 3000))
        XCTAssertNotNil(modeChange["audio"])
        XCTAssertNil(modeChange["url"])
        sample["audio"] = ["uid": "speakers", "noise_control": ["mode": "unknown", "status": "not_supported"]]
        XCTAssertNotNil(filter.prepare(sample, epochMS: 4000))
        XCTAssertNil(filter.prepare(sample, epochMS: 5000))
    }

    func testAdvancingSongPositionDoesNotWriteUntilConfirmationOrSongChange() throws {
        var filter = MetadataChangeFilter()
        var sample: [String: Any] = ["spotify": ["state": "playing", "track_id": "a", "position_s": 1]]
        XCTAssertNotNil(filter.prepare(sample, epochMS: 1000)?["spotify"])
        sample["spotify"] = ["state": "playing", "track_id": "a", "position_s": 2]
        XCTAssertNil(filter.prepare(sample, epochMS: 2000))
        XCTAssertNotNil(filter.prepare(sample, epochMS: 61_000)?["spotify"])
        sample["spotify"] = ["state": "playing", "track_id": "b", "position_s": 0]
        XCTAssertNotNil(filter.prepare(sample, epochMS: 62_000)?["spotify"])
        sample["spotify"] = ["state": "paused", "track_id": "b", "position_s": 1]
        XCTAssertNotNil(filter.prepare(sample, epochMS: 63_000)?["spotify"])
    }
    func testFocusChangesDoNotDuplicateListeningSignalsOrDelayTheirConfirmation() throws {
        var filter = MetadataChangeFilter()
        var sample: [String: Any] = ["pid": 1, "audio": ["uid": "headphones", "noise_control": ["mode": "anc"]],
                                    "spotify": ["state": "playing", "track_id": "a", "position_s": 1]]
        _ = filter.prepare(sample, epochMS: 1000)
        for index in 2...59 {
            sample["pid"] = index
            let focused = try XCTUnwrap(filter.prepare(sample, epochMS: Int64(index * 1000)))
            XCTAssertNil(focused["audio"])
            XCTAssertNil(focused["spotify"])
        }
        let confirmation = try XCTUnwrap(filter.prepare(sample, epochMS: 61_000))
        XCTAssertNotNil(confirmation["audio"])
        XCTAssertNotNil(confirmation["spotify"])
    }

    func testSpotifyRecoveryWritesStateEvenWhenSongDidNotChange() throws {
        var filter = MetadataChangeFilter()
        let sample: [String: Any] = ["spotify": ["state": "paused", "track_id": "a"]]
        _ = filter.prepare(sample, epochMS: 1000)
        XCTAssertNotNil(filter.prepare(["spotify_error": -1743], epochMS: 2000))
        XCTAssertNotNil(filter.prepare(sample, epochMS: 3000)?["spotify"])
    }

}
