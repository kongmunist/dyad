import Foundation

/// Pure pieces shared by the status-item menu and the Settings window (⌘,). Nothing here
/// changes what is recorded.

/// Which permission a row describes; the app maps each to its existing click-to-fix action.
public enum PermissionRowID: Hashable {
    case accessibility, inputMonitoring, fullDiskAccess, location, microphone
    case automation(bundleID: String)
}

public struct PermissionRow: Equatable {
    public let id: PermissionRowID
    public let name: String
    public let state: PermissionState
    /// Automation status not yet known (first background check still running).
    public let checking: Bool

    public init(id: PermissionRowID, name: String, state: PermissionState, checking: Bool = false) {
        self.id = id; self.name = name; self.state = state; self.checking = checking
    }

    /// Menu row text, also shown in Settings.
    public var title: String { checking ? name + " — checking…" : MenuText.permission(name, state) }
    /// Granted and not-running rows have nothing to fix (inert in the menu, no button in Settings).
    public var isActionable: Bool { !(state.isGranted || state == .notRunning) }
    public var mark: String {
        if state.isGranted { return "✓" }
        return state == .notRunning ? "–" : "✗"
    }
    /// Settings button label naming what the shared click action does; nil when inert.
    public var fixButtonTitle: String? {
        guard isActionable else { return nil }
        switch id {
        case .accessibility: return "Grant…"
        case .inputMonitoring: return "Open Settings…"
        case .fullDiskAccess: return "Open Settings…"
        case .microphone: return state == .notDetermined ? "Ask…" : "Open Settings…"
        case .location: return state == .notDetermined ? "Ask…" : "Open Settings…"
        case .automation: return state == .denied ? "Open Settings…" : "Retry"
        }
    }
}

public enum PermissionRows {
    public static let accessibilityName = "Accessibility (window titles)"
    public static let inputMonitoringName = "Input Monitoring (keys + mouse)"
    public static let fullDiskAccessName = "Full Disk Access (iPhone Screen Time)"
    public static let locationName = "Location (Wi-Fi network name)"
    public static let automationHeader = "Automation (URLs / documents / Spotify)"

    /// Rows in menu order. `automation` holds the last completed non-prompting check per bundle ID;
    /// a missing entry means the first check is still running.
    public static func all(accessibility: Bool, inputMonitoring: Bool, location: PermissionState,
                           microphone: PermissionState, fullDiskAccess: Bool = false,
                           automation: [String: PermissionState]) -> [PermissionRow] {
        var rows = [
            PermissionRow(id: .accessibility, name: accessibilityName, state: accessibility ? .granted : .missing),
            PermissionRow(id: .inputMonitoring, name: inputMonitoringName, state: inputMonitoring ? .granted : .missing),
            PermissionRow(id: .fullDiskAccess, name: fullDiskAccessName, state: fullDiskAccess ? .granted : .missing),
            PermissionRow(id: .location, name: locationName, state: location),
            PermissionRow(id: .microphone, name: "Microphone (ambient noise level)", state: microphone)]
        for target in AutomationTargets.all {
            let state = automation[target.bundleID]
            rows.append(PermissionRow(id: .automation(bundleID: target.bundleID), name: target.name,
                                      state: state ?? .unknown(0), checking: state == nil))
        }
        return rows
    }
}

/// "Show menu bar icon" preference. Default ON: an unset or unreadable value shows the icon.
public enum MenuBarIconSetting {
    public static let key = "showMenuBarIcon"
    public static func isShown(_ defaults: UserDefaults) -> Bool {
        (defaults.object(forKey: key) as? NSNumber)?.boolValue ?? true
    }
    public static func set(_ shown: Bool, _ defaults: UserDefaults) { defaults.set(shown, forKey: key) }
}

/// Active Apple Calendar allowlist for read-only CalendarArchive capture.
/// Matches case-insensitively on Calendar.title or Store.title (trimmed / substring).
public enum CalendarAllowlistSetting {
    public static let key = "calendarAllowlist"
    public static var defaultCalendars: [String] {
        PersonalConfig.current.calendarAllowlist
    }

    public static func calendars(_ defaults: UserDefaults = .standard) -> [String] {
        guard let stored = defaults.stringArray(forKey: key) else { return defaultCalendars }
        let cleaned = stored
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return cleaned.isEmpty ? defaultCalendars : cleaned
    }

    public static func set(_ calendars: [String], _ defaults: UserDefaults = .standard) {
        let cleaned = calendars
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if cleaned.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(cleaned, forKey: key)
        }
    }
}

public enum SettingsText {
    /// Footer version line from Info.plist values; `--version` builds have no bundle values.
    public static func version(short: String?, build: String?, schema: Int64) -> String {
        var text = "Version " + (short ?? "?")
        if let build, !build.isEmpty { text += " (\(build))" }
        return text + " · schema \(schema)"
    }
}
