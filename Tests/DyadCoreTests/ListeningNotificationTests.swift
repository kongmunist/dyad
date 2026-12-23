import XCTest
@testable import DyadCore

final class ListeningNotificationTests: XCTestCase {
    func testInterleavedAudioEventsAndRepliesSurviveSplitAndCoalescedReads() throws {
        var stream = MetadataFrames()
        XCTAssertTrue(try stream.append(Data("{\"_event\":\"aud".utf8)).isEmpty)
        let frames = try stream.append(Data("io\"}\n{\"document_status\":\"ok\"}\n{\"audio\":".utf8))
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: frames[0]) as? [String: String])?["_event"], "audio")
        XCTAssertEqual((try JSONSerialization.jsonObject(with: frames[1]) as? [String: String])?["document_status"], "ok")
        XCTAssertEqual(try stream.append(Data("{}}\n".utf8)).count, 1)
    }
    func testBrokenStreamCannotGrowUnboundedOrHideOversizedTerminatedFrame() throws {
        var stream = MetadataFrames()
        XCTAssertThrowsError(try stream.append(Data(repeating: 65, count: 128 * 1024 + 1)))
        var terminated = MetadataFrames()
        var oversized = Data(repeating: 65, count: 128 * 1024 + 1)
        oversized.append(10)
        XCTAssertThrowsError(try terminated.append(oversized))
    }
    func testSpotifyPayloadRetainsPlaybackFieldsAndConvertsDurationOnly() throws {
        let info: [AnyHashable: Any] = ["Player State": "Playing", "Name": "Song", "Artist": "Artist", "Album": "Album",
                                      "Track ID": "spotify:track:1", "Duration": 120_000, "Playback Position": 42.5,
                                      "Has Artwork": true, "Unrelated": "not retained"]
        let playback = try XCTUnwrap(SpotifyNotification.playback(info))
        XCTAssertEqual(playback["state"] as? String, "playing")
        XCTAssertEqual(playback["track_id"] as? String, "spotify:track:1")
        XCTAssertEqual(playback["duration_s"] as? Double, 120)
        XCTAssertEqual(playback["position_s"] as? Double, 42.5)
        XCTAssertNil(playback["Unrelated"])
        XCTAssertNil(playback["Has Artwork"])
    }
    func testIncompleteNotificationsNeedInitialReadAndStoppedNeedsNoTrack() {
        XCTAssertNil(SpotifyNotification.playback([:]))
        XCTAssertNil(SpotifyNotification.playback(["Player State": "Playing"]))
        XCTAssertNil(SpotifyNotification.playback(["Player State": "unrecognized", "Name": "Song"]))
        XCTAssertEqual(SpotifyNotification.playback(["Player State": "Stopped"])?["state"] as? String, "stopped")
        let playback = SpotifyNotification.playback(["Player State": "Paused", "Name": "Song", "Duration": Double.nan, "Playback Position": -1])
        XCTAssertNil(playback?["duration_s"])
        XCTAssertNil(playback?["position_s"])
    }
}
