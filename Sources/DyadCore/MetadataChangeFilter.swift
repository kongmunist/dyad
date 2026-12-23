import Foundation

/// URL presence means a transition, not another sample of the same URL. Status / music
/// changes are independent; periodic health records do not duplicate URL values.
public struct MetadataChangeFilter {
    private var previousURL: [String: String] = [:]
    private var previousMetadata: String?
    private var lastWrittenMS: Int64 = 0
    private var previousSignals: [String: String] = [:]
    private var signalWrittenMS: [String: Int64] = [:]
    public init() {}
    public mutating func prepare(_ sample: [String: Any], epochMS: Int64) -> [String: Any]? {
        var fields = sample
        let identity = "\(sample["pid"] ?? "none"):\(sample["window_token"] ?? "none")"
        var urlChanged = false
        if sample["stale"] as? Bool != true, let url = sample["url"] as? String {
            urlChanged = previousURL[identity] != url
            if urlChanged {
                previousURL[identity] = url
                // Bound state to currently / recently observed windows.
                if previousURL.count > 128 { previousURL = [identity: url] }
                fields["url_event"] = "changed"
            } else { fields.removeValue(forKey: "url") }
        } else {
            // A stale sample must never advance or masquerade as a URL transition.
            fields.removeValue(forKey: "url")
        }
        // Signals have their own change/confirmation clocks, independent of focus
        // and URL changes. Spotify position advances continuously; it is retained
        // in written samples but does not itself trigger another record.
        if sample["spotify_error"] != nil {
            previousSignals.removeValue(forKey: "spotify")
            signalWrittenMS.removeValue(forKey: "spotify")
        }
        var signalChanged = false
        for key in ["spotify", "audio", "audio_activity"] {
            guard var value = sample[key] as? [String: Any] else { continue }
            if key == "spotify" { value.removeValue(forKey: "position_s") }
            let signature = TelemetryJSON.encode(value)
            if signature != previousSignals[key] || epochMS - (signalWrittenMS[key] ?? 0) >= 60_000 {
                signalChanged = true
                previousSignals[key] = signature
                signalWrittenMS[key] = epochMS
            } else {
                fields.removeValue(forKey: key)
            }
        }
        var semantic = fields
        for key in ["sample_started_ms", "sample_completed_ms", "permission_check_ms", "applescript_ms", "spotify_query_ms", "document_retry_after_ms", "spotify_retry_after_ms", "url", "url_event", "spotify", "audio", "audio_activity"] { semantic.removeValue(forKey: key) }
        let signature = TelemetryJSON.encode(semantic)
        guard urlChanged || signalChanged || signature != previousMetadata || epochMS - lastWrittenMS >= 60_000 else { return nil }
        previousMetadata = signature; lastWrittenMS = epochMS
        return fields
    }
}
