import Foundation

/// Pure state & copy model for the Dyad Setup & Permissions onboarding screen.
/// Summarizes both live subsystem health ("What's working right now") and every macOS permission
/// Dyad requests, with clear privacy notes and auto-presentation logic.
public enum OnboardingCapabilityStatus: Equatable {
    case working
    case degraded
    case blocked
    case optionalOff
}

public struct OnboardingCapability: Equatable {
    public let id: String
    public let title: String
    public let detail: String
    public let status: OnboardingCapabilityStatus

    public init(id: String, title: String, detail: String, status: OnboardingCapabilityStatus) {
        self.id = id
        self.title = title
        self.detail = detail
        self.status = status
    }
}

public enum OnboardingPermissionTier: Equatable {
    case core
    case automation
    case optional
}

public struct OnboardingPermissionItem: Equatable {
    public let row: PermissionRow
    public let tier: OnboardingPermissionTier
    public let subtitle: String

    public init(row: PermissionRow, tier: OnboardingPermissionTier, subtitle: String) {
        self.row = row
        self.tier = tier
        self.subtitle = subtitle
    }
}

public struct OnboardingState: Equatable {
    public let headline: String
    public let subheadline: String
    public let coreGrantedCount: Int
    public let coreTotalCount: Int
    public let isCoreReady: Bool
    public let needsRestartHint: Bool
    public let capabilities: [OnboardingCapability]
    public let items: [OnboardingPermissionItem]
}

public enum OnboardingModel {
    public static let suppressAutoShowKey = "dyadOnboardingSuppressAutoShow"

    public static func shouldAutoPresent(
        accessibility: Bool,
        inputMonitoring: Bool,
        inputTapRunning: Bool,
        keysOrMouseWanted: Bool,
        suppressAutoShow: Bool
    ) -> Bool {
        guard !suppressAutoShow else { return false }
        if !accessibility { return true }
        if keysOrMouseWanted && (!inputMonitoring || !inputTapRunning) { return true }
        return false
    }

    public static func build(
        snapshot: RecordingSnapshot,
        rows: [PermissionRow],
        fullDiskAccess: Bool,
        imuEnabled: Bool,
        noiseEnabled: Bool,
        locationState: PermissionState,
        microphoneState: PermissionState,
        automationStates: [String: PermissionState]
    ) -> OnboardingState {
        let keysOrMouseWanted = snapshot.keysEnabled || snapshot.mouseEnabled
        let inputWorking = snapshot.inputMonitoring && snapshot.inputTapRunning
        let inputNeedsRestart = snapshot.inputMonitoring && !snapshot.inputTapRunning

        // Browser Automation status (Chrome / Safari / Arc / Brave etc.)
        let browserBundles = Set(AutomationTargets.all.filter {
            let b = $0.bundleID.lowercased()
            return b.contains("chrome") || b.contains("safari") || b.contains("brave") || b.contains("arc") || b.contains("browser")
        }.map(\.bundleID))
        let runningBrowserStates = browserBundles.compactMap { automationStates[$0] }.filter { $0 != .notRunning }
        let anyBrowserGranted = runningBrowserStates.contains(where: \.isGranted)
        let anyBrowserBlocked = runningBrowserStates.contains { !$0.isGranted }

        // Live "What's Working Right Now" capabilities
        let windowCap: OnboardingCapability = snapshot.accessibility
            ? OnboardingCapability(
                id: "windows",
                title: "Apps & Window Titles",
                detail: "Capturing active apps, titles & Focus HUD display",
                status: .working
            )
            : OnboardingCapability(
                id: "windows",
                title: "Apps & Window Titles",
                detail: "App names only — grant Accessibility for titles & HUD",
                status: .blocked
            )

        let inputCap: OnboardingCapability
        if inputWorking && keysOrMouseWanted {
            let parts = [snapshot.keysEnabled ? "keys" : nil, snapshot.mouseEnabled ? "mouse" : nil].compactMap { $0 }.joined(separator: " + ")
            inputCap = OnboardingCapability(
                id: "input",
                title: "Keys & Mouse",
                detail: "Recording \(parts) (cadence & counts only)",
                status: .working
            )
        } else if inputNeedsRestart {
            inputCap = OnboardingCapability(
                id: "input",
                title: "Keys & Mouse",
                detail: "Permission granted — click Restart Dyad to activate",
                status: .degraded
            )
        } else if !snapshot.inputMonitoring {
            inputCap = OnboardingCapability(
                id: "input",
                title: "Keys & Mouse",
                detail: "Not recording — grant Input Monitoring",
                status: .blocked
            )
        } else {
            inputCap = OnboardingCapability(
                id: "input",
                title: "Keys & Mouse",
                detail: "Permission granted (recording toggled off in Settings)",
                status: .optionalOff
            )
        }

        let urlCap: OnboardingCapability
        if anyBrowserGranted || (snapshot.urlCollectorHealthy && !anyBrowserBlocked) {
            urlCap = OnboardingCapability(
                id: "urls",
                title: "Browser URLs",
                detail: "Capturing active tab domains for Flow / Inward / Outward",
                status: .working
            )
        } else if anyBrowserBlocked {
            urlCap = OnboardingCapability(
                id: "urls",
                title: "Browser URLs",
                detail: "Blocked — grant Chrome / Safari Automation below",
                status: .blocked
            )
        } else {
            urlCap = OnboardingCapability(
                id: "urls",
                title: "Browser URLs",
                detail: "Waiting for a supported browser to run",
                status: .optionalOff
            )
        }

        let archiveCap: OnboardingCapability = fullDiskAccess
            ? OnboardingCapability(
                id: "archives",
                title: "Local Archives",
                detail: "iPhone Screen Time, Apple Calendar & iMessage readable",
                status: .working
            )
            : OnboardingCapability(
                id: "archives",
                title: "Local Archives",
                detail: "Grant Full Disk Access for Screen Time & Calendar sync",
                status: .degraded
            )

        let sensorParts: [String] = [
            imuEnabled ? "IMU" : nil,
            locationState.isGranted ? "Wi-Fi" : nil,
            (noiseEnabled && microphoneState.isGranted) ? "Noise" : nil,
        ].compactMap { $0 }
        let sensorCap = OnboardingCapability(
            id: "sensors",
            title: "Sensors & Environment",
            detail: sensorParts.isEmpty ? "Optional (enable IMU, Wi-Fi, or ambient dB below)" : "Active: \(sensorParts.joined(separator: " · "))",
            status: sensorParts.isEmpty ? .optionalOff : .working
        )

        let capabilities = [windowCap, inputCap, urlCap, archiveCap, sensorCap]

        // Map PermissionRows into grouped OnboardingPermissionItems with clear explanations
        let items: [OnboardingPermissionItem] = rows.map { row in
            switch row.id {
            case .accessibility:
                return OnboardingPermissionItem(
                    row: row,
                    tier: .core,
                    subtitle: "Window titles, focused display for Focus HUD, and notification banners."
                )
            case .inputMonitoring:
                return OnboardingPermissionItem(
                    row: row,
                    tier: .core,
                    subtitle: "Typing cadence, typo rate, and mouse activity. Never records raw text or passwords."
                )
            case .fullDiskAccess:
                return OnboardingPermissionItem(
                    row: row,
                    tier: .core,
                    subtitle: "Read-only sync of iPhone Screen Time (Biome), Apple Calendar, and iMessage archives."
                )
            case .location:
                return OnboardingPermissionItem(
                    row: row,
                    tier: .optional,
                    subtitle: "Reads current Wi-Fi network name only. Never records geographic location."
                )
            case .microphone:
                return OnboardingPermissionItem(
                    row: row,
                    tier: .optional,
                    subtitle: "Measures 1s/min ambient dB level when enabled. Never saves audio."
                )
            case .automation(let bundleID):
                let sub: String
                if bundleID.lowercased().contains("chrome") || bundleID.lowercased().contains("safari") || bundleID.lowercased().contains("brave") || bundleID.lowercased().contains("arc") {
                    sub = "Reads active tab URL & domain for accurate Flow / Inward / Outward classification."
                } else if bundleID.lowercased().contains("spotify") {
                    sub = "Logs currently playing track for listening history."
                } else {
                    sub = "Reads active document path for local activity history."
                }
                return OnboardingPermissionItem(row: row, tier: .automation, subtitle: sub)
            }
        }

        // Core readiness counts Accessibility + Input Monitoring + Full Disk Access + any running browser Automation
        let coreChecks: [Bool] = [
            snapshot.accessibility,
            inputWorking,
            fullDiskAccess,
        ] + (runningBrowserStates.isEmpty ? [] : [anyBrowserGranted && !anyBrowserBlocked])
        let coreGranted = coreChecks.filter { $0 }.count
        let coreTotal = coreChecks.count
        let isCoreReady = snapshot.accessibility && inputWorking && (!anyBrowserBlocked)

        let headline: String
        let subheadline: String
        if coreGranted == coreTotal {
            headline = "Dyad is fully set up"
            subheadline = "All core permissions are granted and recording locally on your Mac."
        } else if inputNeedsRestart {
            headline = "Almost ready — restart Dyad to activate"
            subheadline = "macOS requires a quick relaunch after granting Input Monitoring or Full Disk Access."
        } else if !snapshot.accessibility || !snapshot.inputMonitoring {
            headline = "Grant permissions to enable full recording"
            subheadline = "All data stays local in ~/Library/Application Support/Dyad — nothing is uploaded."
        } else {
            headline = "Core tracking is active (\(coreGranted)/\(coreTotal) ready)"
            subheadline = "Grant remaining browser Automation or Full Disk Access for complete timeline & Focus HUD accuracy."
        }

        return OnboardingState(
            headline: headline,
            subheadline: subheadline,
            coreGrantedCount: coreGranted,
            coreTotalCount: coreTotal,
            isCoreReady: isCoreReady,
            needsRestartHint: inputNeedsRestart,
            capabilities: capabilities,
            items: items
        )
    }
}
