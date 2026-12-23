import Foundation

/// Menu-only status texts. Pure functions of state the recorder already tracks; nothing here
/// changes what is recorded.
public enum PermissionState: Equatable {
    /// `missing`: a yes/no permission (Accessibility, Input Monitoring) that is not granted.
    case granted, missing, notDetermined, denied, notRunning, unknown(Int)

    public var isGranted: Bool { self == .granted }
}

public enum AutomationTargets {
    /// Apps whose URL / document / playback is read over Apple Events, in menu order.
    public static let all: [(name: String, bundleID: String)] = [
        ("Chrome", "com.google.Chrome"), ("Safari", "com.apple.Safari"),
        ("Opera GX", "com.operasoftware.OperaGX"), ("Brave", "com.brave.Browser"),
        ("Arc", "company.thebrowser.Browser"), ("Finder", "com.apple.finder"),
        ("Preview", "com.apple.Preview"), ("Spotify", "com.spotify.client")]

    /// Maps a non-prompting `AEDeterminePermissionToAutomateTarget(..., askUserIfNeeded: false)` result.
    /// -1744 errAEEventWouldRequireUserConsent: never asked. -1743 errAEEventNotPermitted: denied.
    /// -600 procNotFound: the target is not running, so it cannot be checked.
    public static func state(osStatus: Int, running: Bool) -> PermissionState {
        guard running else { return .notRunning }
        switch osStatus {
        case 0: return .granted
        case -1744: return .notDetermined
        case -1743: return .denied
        case -600: return .notRunning
        default: return .unknown(osStatus)
        }
    }
}

public enum MenuText {
    /// One permission row. Granted rows rely on the menu checkmark; others say what a click does.
    public static func permission(_ name: String, _ state: PermissionState) -> String {
        switch state {
        case .granted: return name
        case .missing: return "\(name) — not granted (click to fix)"
        case .notDetermined: return "\(name) — not allowed yet (click to ask)"
        case .denied: return "\(name) — denied (click to open Settings)"
        case .notRunning: return "\(name) — not running"
        case .unknown(let code): return "\(name) — unknown (\(code)), click to retry"
        }
    }
}

/// The recorder's current gating state, as the menu summarizes it.
public struct RecordingSnapshot: Equatable {
    public var storageError = false
    /// `WindowTracker.inactiveReason`: paused, sleeping, display_asleep, locked, session_inactive.
    public var inactiveReason: String?
    public var idle = false
    public var accessibility = false
    public var urlCollectorHealthy = true
    public var keysEnabled = false
    public var mouseEnabled = false
    public var inputMonitoring = false
    public var inputTapRunning = false
    public var secureInput = false

    public init() {}

    var keysRecording: Bool { keysEnabled && inputMonitoring && inputTapRunning }
    var mouseRecording: Bool { mouseEnabled && inputMonitoring && inputTapRunning }

    public var summary: String {
        if storageError { return "Not recording: storage error" }
        switch inactiveReason {
        case nil: break
        case "paused": return "Paused by you: nothing recorded"
        case "sleeping": return "Not recording: Mac asleep"
        case "display_asleep": return "Not recording: display off"
        case "locked": return "Not recording: screen locked"
        case "session_inactive": return "Not recording: user session inactive"
        case let reason?: return "Not recording: \(reason)"
        }
        func mark(_ on: Bool) -> String { on ? "✓" : "✗" }
        // Secure Input pauses key and mouse capture only (InputPolicy); windows/URLs continue.
        if secureInput && (keysRecording || mouseRecording) {
            let on = [accessibility ? "windows" : "apps", urlCollectorHealthy ? "URLs" : nil].compactMap { $0 }
            return "Paused: Secure Input (keys + mouse off; \(on.joined(separator: "/")) on)"
        }
        let parts = "windows \(mark(accessibility)) · URLs \(mark(urlCollectorHealthy)) · keys \(mark(keysRecording)) · mouse \(mark(mouseRecording))"
        return (idle ? "Recording (idle): " : "Recording: ") + parts
    }
}
