import Foundation

/// Pairs physical presses within one uninterrupted capture interval. Repeats do
/// not restart the hold clock; an unmatched release never invents a duration.
public struct KeyPressTiming {
    private var pressed: [Int64: Int64] = [:]
    public init() {}
    public mutating func reset() { pressed.removeAll(keepingCapacity: true) }
    public mutating func observe(code: Int64, sourceNS: Int64, down: Bool, repeatEvent: Bool) -> [String: Any] {
        guard sourceNS > 0 else {
            pressed.removeValue(forKey: code)
            return ["pairing_status": "invalid_source_clock"]
        }
        if down {
            if !repeatEvent { pressed[code] = sourceNS }
            return [:]
        }
        guard let began = pressed.removeValue(forKey: code), sourceNS >= began else {
            return ["pairing_status": "unmatched_release"]
        }
        return ["pairing_status": "paired", "down_source_ns": began, "hold_ns": sourceNS - began]
    }
}
