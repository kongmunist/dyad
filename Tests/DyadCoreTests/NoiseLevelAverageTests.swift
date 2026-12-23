import XCTest
@testable import DyadCore

final class NoiseLevelAverageTests: XCTestCase {
    func testUnequalChunksAverageEnergyAcrossChannels() throws {
        var average = NoiseLevelAverage(sampleRate: 48000, channels: 2)
        // A quarter second at amplitude 1, then three quarters at 0.5: mean energy .4375.
        XCTAssertTrue(average.append(frames: 12000, sumSquares: 24000, peak: 1))
        XCTAssertNil(average.result)
        XCTAssertTrue(average.append(frames: 36000, sumSquares: 18000, peak: 0.5))
        let result = try XCTUnwrap(average.result)
        XCTAssertEqual(result["rms_dbfs"]!, 10 * log10(0.4375), accuracy: 1e-10)
        XCTAssertEqual(result["peak_dbfs"], 0)
        XCTAssertEqual(result["duration_s"], 1)
        XCTAssertEqual(average.remainingFrames, 0)
        XCTAssertFalse(average.append(frames: 1, sumSquares: 1, peak: 1))
    }
    func testSilenceIsFiniteAndOversizedOrInvalidChunksAreRejected() throws {
        var average = NoiseLevelAverage(sampleRate: 44100, channels: 1)
        XCTAssertFalse(average.append(frames: 44101, sumSquares: 0, peak: 0))
        XCTAssertFalse(average.append(frames: 44100, sumSquares: .nan, peak: 0))
        XCTAssertEqual(average.frames, 0)
        XCTAssertTrue(average.append(frames: 44100, sumSquares: 0, peak: 0))
        XCTAssertEqual(try XCTUnwrap(average.result)["rms_dbfs"], -160)
    }
}
