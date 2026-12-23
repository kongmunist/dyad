import Foundation

/// Average acoustic energy in digital full-scale units, never an average of decibels.
/// The input adapter limits each chunk to remainingFrames before computing its energy.
public struct NoiseLevelAverage {
    public let sampleRate: Double
    public let channels: Int
    public let targetFrames: Int
    public private(set) var frames = 0
    private var energy = 0.0
    private var peak = 0.0

    public init(sampleRate: Double, channels: Int) {
        self.sampleRate = sampleRate; self.channels = channels
        targetFrames = sampleRate.isFinite && sampleRate > 0 ? Int(sampleRate.rounded()) : 0
    }
    public var remainingFrames: Int { max(0, targetFrames - frames) }
    public var complete: Bool { targetFrames > 0 && frames == targetFrames }
    @discardableResult public mutating func append(frames count: Int, sumSquares: Double, peak: Double) -> Bool {
        guard channels > 0, count > 0, count <= remainingFrames,
              sumSquares.isFinite, sumSquares >= 0, peak.isFinite, peak >= 0 else { return false }
        frames += count; energy += sumSquares; self.peak = max(self.peak, peak)
        return true
    }
    public var result: [String: Double]? {
        guard complete, channels > 0 else { return nil }
        return ["duration_s": Double(frames) / sampleRate,
                "rms_dbfs": 10 * log10(max(1e-16, energy / Double(frames * channels))),
                "peak_dbfs": 20 * log10(max(1e-8, peak))]
    }
}
