import Foundation

/// Independent change/confirmation clocks prevent unchanged 1 Hz observations
/// becoming rows while preserving changes in either environment channel.
public struct EnvironmentObservationFilter {
    private let confirmationIntervalMS: Int64
    private var signatures: [String: String] = [:]
    private var written: [String: Int64] = [:]
    public init(confirmationIntervalMS: Int64 = 60_000) {
        self.confirmationIntervalMS = confirmationIntervalMS
    }
    public mutating func prepare(_ fields: [String: [String: Any]], epochMS: Int64) -> [String: Any]? {
        var output: [String: Any] = [:]
        for (key, value) in fields {
            guard let signature = TelemetryJSON.encode(value) else { continue }
            if signatures[key] != signature || epochMS - (written[key] ?? epochMS) >= confirmationIntervalMS {
                signatures[key] = signature; written[key] = epochMS; output[key] = value
            }
        }
        return output.isEmpty ? nil : output
    }
}
