import Foundation

public enum SpotifyNotification {
    /// Spotify's native notification payload; only the documented-in-practice
    /// playback fields are retained. Unknown payloads request an initial read.
    public static func playback(_ info: [AnyHashable: Any]) -> [String: Any]? {
        guard let state = (info["Player State"] as? String)?.lowercased(),
              ["playing", "paused", "stopped"].contains(state) else { return nil }
        guard state == "stopped" || info["Track ID"] is String || info["Name"] is String else { return nil }
        var result: [String: Any] = ["state": state]
        for (source, target) in [("Track ID", "track_id"), ("Name", "track"), ("Artist", "artist"), ("Album", "album")] {
            if let value = info[source] as? String { result[target] = value }
        }
        if let duration = info["Duration"] as? NSNumber, duration.doubleValue.isFinite, duration.doubleValue >= 0 {
            result["duration_s"] = duration.doubleValue / 1000
        }
        if let position = info["Playback Position"] as? NSNumber, position.doubleValue.isFinite, position.doubleValue >= 0 {
            result["position_s"] = position.doubleValue
        }
        return result
    }
}
