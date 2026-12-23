import Foundation

/// Structured metadata payloads (`kind=6`) for Focus HUD / Alert loop closure and Alfred usage telemetry,
/// plus change/confirmation filtering for `kind=7` battery/power telemetry.
public enum FocusTelemetry {
    public static func alertEventFields(
        action: String,
        kind: FocusAlertKind,
        reason: String? = nil,
        title: String? = nil,
        isUrgent: Bool? = nil,
        bookmark: WorkBookmark? = nil,
        score: Int? = nil,
        focusState: FocusState? = nil,
        snoozeMinutes: Int? = nil
    ) -> [String: Any] {
        var event: [String: Any] = [
            "action": action,
            "kind": kind.rawValue,
        ]
        if let reason, !reason.isEmpty { event["reason"] = reason }
        if let title, !title.isEmpty { event["title"] = title }
        if let isUrgent { event["is_urgent"] = isUrgent }
        if let bookmark {
            event["has_bookmark"] = true
            event["bookmark_id"] = bookmark.id
            event["bookmark_kind"] = bookmark.kind.rawValue
            event["bookmark_app"] = bookmark.appName
        } else if action == "shown" {
            event["has_bookmark"] = false
        }
        if let score { event["score"] = score }
        if let focusState { event["focus_state"] = focusState.rawValue }
        if let snoozeMinutes { event["snooze_minutes"] = snoozeMinutes }
        return ["focus_alert": event]
    }

    public static func bookmarkClickedFields(
        bookmark: WorkBookmark,
        source: String,
        nowMS: Int64
    ) -> [String: Any] {
        let ageMS = max(0, nowMS - bookmark.updatedMS)
        var event: [String: Any] = [
            "id": bookmark.id,
            "kind": bookmark.kind.rawValue,
            "label": bookmark.label,
            "app": bookmark.appName,
            "has_url": bookmark.url != nil,
            "has_window_hint": bookmark.windowHint != nil,
            "source": source,
            "age_ms": ageMS,
        ]
        if let bundleID = bookmark.bundleID, !bundleID.isEmpty {
            event["bundle_id"] = bundleID
        }
        return ["bookmark_clicked": event]
    }
}

/// Privacy-safe Alfred workflow invocation event emitted by workflows into
/// `runtime/alfred-events/` and ingested into SQLite (`kind=6`, `alfred_workflow`).
public struct AlfredWorkflowEvent: Codable, Equatable {
    public let tsMS: Int64
    public let workflow: String
    public let trigger: String
    public let action: String
    public let ok: Bool?
    public let meta: [String: String]?

    public enum CodingKeys: String, CodingKey {
        case tsMS = "ts_ms"
        case workflow
        case trigger
        case action
        case ok
        case meta
    }

    public init(
        tsMS: Int64,
        workflow: String,
        trigger: String,
        action: String,
        ok: Bool? = nil,
        meta: [String: String]? = nil
    ) {
        self.tsMS = tsMS
        self.workflow = workflow
        self.trigger = trigger
        self.action = action
        self.ok = ok
        self.meta = meta
    }

    public func telemetryFields() -> [String: Any] {
        var payload: [String: Any] = [
            "ts_ms": tsMS,
            "workflow": workflow,
            "trigger": trigger,
            "action": action,
        ]
        if let ok { payload["ok"] = ok }
        if let meta, !meta.isEmpty { payload["meta"] = meta }
        return ["alfred_workflow": payload]
    }
}

/// Emits `kind=7` battery/power samples immediately on state change (SoC %, charging,
/// power source, adapter wattage, low-power mode) or every 5 minutes as a confirmation.
public struct BatteryObservationFilter {
    public let confirmationIntervalMS: Int64
    private var previousSignature: String?
    private var lastWrittenMS: Int64 = 0

    public init(confirmationIntervalMS: Int64 = 5 * 60 * 1000) {
        self.confirmationIntervalMS = confirmationIntervalMS
    }

    public mutating func prepare(_ sample: [String: Any], epochMS: Int64) -> [String: Any]? {
        var semantic = sample
        for key in ["sample_started_ms", "sample_completed_ms", "time_to_empty_min", "time_to_full_min", "adapter_voltage_mv", "adapter_current_ma"] {
            semantic.removeValue(forKey: key)
        }
        let signature = TelemetryJSON.encode(semantic)
        let changed = signature != previousSignature
        let dueConfirmation = previousSignature == nil || (epochMS - lastWrittenMS) >= confirmationIntervalMS
        guard changed || dueConfirmation else { return nil }
        previousSignature = signature
        lastWrittenMS = epochMS
        return sample
    }
}
