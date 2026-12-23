import Foundation

/// Behavioral habits detected by `AlfredCoach` when a faster Alfred workflow or leader chord exists.
public enum CoachRuleID: String, CaseIterable, Codable, Equatable {
    case chromeToMessagesPaste = "chrome_to_messages_paste"
    case finderDownloadsGrab = "finder_downloads_grab"
    case manualPortalNav = "manual_portal_nav"
    case manualTranslateHop = "manual_translate_hop"
    case calendarMessagesPingpong = "calendar_messages_pingpong"

    public var workflow: String {
        switch self {
        case .chromeToMessagesPaste: return "text-friends"
        case .finderDownloadsGrab: return "downloads-actioner"
        case .manualPortalNav: return "portal-jumper"
        case .manualTranslateHop: return "quick-translate"
        case .calendarMessagesPingpong: return "calendar-avail"
        }
    }

    public var title: String {
        switch self {
        case .chromeToMessagesPaste: return "Send faster with Alfred 't'"
        case .finderDownloadsGrab: return "Grab recent files with 'dl'"
        case .manualPortalNav: return "Jump straight with Alfred 'g'"
        case .manualTranslateHop: return "Translate in place with \\r"
        case .calendarMessagesPingpong: return "Share free slots with 'avail'"
        }
    }

    public var body: String {
        switch self {
        case .chromeToMessagesPaste:
            return "Use Alfred 't' to send active tab or clipboard directly"
        case .finderDownloadsGrab:
            return "Use Alfred 'dl' to QuickLook & paste recent files"
        case .manualPortalNav:
            return "Use Alfred 'g' to jump straight to open tabs & portals"
        case .manualTranslateHop:
            return "Translate copied or selected text faster without switching tabs"
        case .calendarMessagesPingpong:
            return "Use Alfred 'avail' to copy your next 3 days of free slots"
        }
    }

    public var actionLabel: String {
        switch self {
        case .chromeToMessagesPaste: return "Open 't'"
        case .finderDownloadsGrab: return "Open 'dl'"
        case .manualPortalNav: return "Open 'g'"
        case .manualTranslateHop: return "Translate \\r"
        case .calendarMessagesPingpong: return "Open 'avail'"
        }
    }

    /// Alfred query to pre-fill when clicking the action button (`nil` means trigger inline translate).
    public var alfredQuery: String? {
        switch self {
        case .chromeToMessagesPaste: return "t "
        case .finderDownloadsGrab: return "dl "
        case .manualPortalNav: return "g "
        case .manualTranslateHop: return nil
        case .calendarMessagesPingpong: return "avail "
        }
    }
}

public struct CoachTip: Equatable {
    public let ruleID: CoachRuleID
    public let workflow: String
    public let title: String
    public let body: String
    public let actionLabel: String
    public let alfredQuery: String?

    public init(
        ruleID: CoachRuleID,
        title: String? = nil,
        body: String? = nil,
        actionLabel: String? = nil,
        alfredQuery: String? = nil
    ) {
        self.ruleID = ruleID
        self.workflow = ruleID.workflow
        self.title = title ?? ruleID.title
        self.body = body ?? ruleID.body
        self.actionLabel = actionLabel ?? ruleID.actionLabel
        self.alfredQuery = alfredQuery ?? ruleID.alfredQuery
    }
}

/// Pure, unit-testable behavioral habit coach that suggests existing Alfred workflows / `\[letter]` chords:
/// - Suppresses if matching workflow was used in the prior 30s
/// - No global cooldown or daily cap (single-shot per behavioral event; while a toast is on screen, focusAlertSuppressed prevents overlap)
/// - Suppressed only while a Focus Alert card is actively visible or explicitly snoozed
/// - Auto-silences a workflow (or individual portal) for 14 days once >= 3 uses are logged in rolling 7d
/// - Permanent per-rule mute + master enabled toggle
public final class AlfredCoach {
    public static let recentWorkflowGraceMS: Int64 = 30 * 1000
    public static let globalCooldownMS: Int64 = 0
    public static let adoptionWindowMS: Int64 = 7 * 24 * 60 * 60 * 1000
    public static let adoptionThresholdCount: Int = 3
    public static let adoptionSilenceMS: Int64 = 14 * 24 * 60 * 60 * 1000

    public static let chromeToMessagesWindowMS: Int64 = 15 * 1000
    public static let finderDownloadsWindowMS: Int64 = 20 * 1000
    public static let translateHopWindowMS: Int64 = 20 * 1000
    public static let calendarPingPongWindowMS: Int64 = 60 * 1000
    public static let browserNavShortcutWindowMS: Int64 = 15 * 1000
    /// Grace window after in-browser tab/window cycling (`Ctrl+Tab`, `Ctrl+Shift+Tab`, `Ctrl+~`, `Cmd+~`)
    /// during which landing on a portal tab suppresses `manual_portal_nav` coaching. Cleared immediately
    /// on any browser mouse click or explicit nav shortcut (`⌘L`/`⌘T`/`⌘⇧A`).
    public static let browserCycleShortcutWindowMS: Int64 = 3 * 1000
    public static let programmaticJumpGraceMS: Int64 = 5 * 1000
    /// Grace window after entering a browser from another app so multi-window Chrome activation
    /// settling (e.g. `⌘⇧G` / `⌘Tab` briefly sampling a secondary Chrome window before the front
    /// Mail window settles) never fires a bogus `manual_portal_nav` tip.
    public static let browserActivationSettleMS: Int64 = 1_500

    private static let baseKnownPortalHosts: Set<String> = [
        "github.com",
        "mail.google.com",
        "linear.app",
        "app.mercury.com",
        "dashboard.stripe.com",
        "console.aws.amazon.com",
        "drive.google.com",
    ]

    public static var knownPortalHosts: Set<String> {
        var hosts = baseKnownPortalHosts
        for h in PersonalConfig.current.knownPortalHosts {
            let norm = h.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !norm.isEmpty { hosts.insert(norm) }
        }
        return hosts
    }

    /// Global `⌘⇧6/7/8/9` hotkey hints shown when coaching manual navigation to high-frequency portals.
    private static let baseDirectPortalHints: [String: (name: String, shortcut: String)] = [
        "mail.google.com": ("Mail", "⌘⇧6"),
        "github.com": ("GitHub", "⌘⇧7"),
        "linear.app": ("Linear", "⌘⇧8"),
        "dashboard.stripe.com": ("Stripe", "⌘⇧9"),
    ]

    public static var directPortalHints: [String: (name: String, shortcut: String)] {
        let custom = PersonalConfig.current.directPortalHints
        guard !custom.isEmpty else { return baseDirectPortalHints }
        var out: [String: (name: String, shortcut: String)] = [:]
        for (host, pair) in custom where pair.count >= 2 {
            out[host.lowercased()] = (pair[0], pair[1])
        }
        return out.isEmpty ? baseDirectPortalHints : out
    }

    public var enabled: Bool = true
    public private(set) var mutedRules: Set<CoachRuleID>

    private var workflowUseTimestamps: [String: [Int64]] = [:]
    private var autoSilencedUntilMS: [String: Int64] = [:]

    // Rolling behavioral signals
    private var lastBrowserCopyMS: Int64?
    private var lastTranslateSourceCopyMS: Int64?
    private var lastFinderDownloadsMS: Int64?
    /// Host observed during the CURRENT continuous browser visit (`nil` until first URL after entering Chrome).
    /// Prevents false positives when `⌘Tab`bing straight back to an already-front portal tab!
    private var lastBrowserHostInVisit: String?
    /// Timestamp when the current continuous browser visit began (`nil` while outside a browser).
    private var browserEnteredMS: Int64?
    /// Timestamp of recent in-browser navigation/tab-search shortcuts (`⌘L`, `⌘T`, `⌘⇧A`).
    private var lastBrowserNavShortcutMS: Int64?
    /// Timestamp of recent in-browser tab/window cycling/closing shortcuts (`Ctrl+Tab`, `Ctrl+~`, `Cmd+~`, `Cmd+W`, `Cmd+1..9`, `Cmd+Shift+T`, Back/Forward).
    private var lastBrowserCycleShortcutMS: Int64?
    /// True once the first host change after a cycling shortcut has been observed, preventing a fast
    /// in-page click right after `Ctrl+Tab`/`⌘W` (before the 250ms AX coalesce) from cancelling suppression.
    private var cycleShortcutConsumed: Bool = false
    /// Timestamp of recent programmatic jump (Focus HUD pill, Agent Inbox jump, Work Bookmark, or portal hotkey).
    private var lastProgrammaticJumpMS: Int64?
    private var lastPingPongLane: PingPongLane?
    private var pingPongSwitchTimestamps: [Int64] = []

    private enum PingPongLane: Equatable {
        case chat
        case calendar
    }

    public init(enabled: Bool = true, mutedRules: Set<CoachRuleID> = []) {
        self.enabled = enabled
        self.mutedRules = mutedRules
    }

    public func mute(_ rule: CoachRuleID) {
        mutedRules.insert(rule)
    }

    public func unmute(_ rule: CoachRuleID) {
        mutedRules.remove(rule)
    }

    public func mutedRuleRawValues() -> [String] {
        mutedRules.map(\.rawValue).sorted()
    }

    public struct AdoptionSnapshot: Codable, Equatable {
        public let workflowUseTimestamps: [String: [Int64]]
        public let autoSilencedUntilMS: [String: Int64]
    }

    public func exportAdoptionSnapshot(nowMS: Int64) -> AdoptionSnapshot {
        let cutoff = nowMS - Self.adoptionWindowMS
        var uses: [String: [Int64]] = [:]
        for (k, list) in workflowUseTimestamps {
            let kept = list.filter { $0 >= cutoff }
            if !kept.isEmpty { uses[k] = kept }
        }
        let silences = autoSilencedUntilMS.filter { $0.value > nowMS }
        return AdoptionSnapshot(workflowUseTimestamps: uses, autoSilencedUntilMS: silences)
    }

    public func importAdoptionSnapshot(_ snapshot: AdoptionSnapshot, nowMS: Int64) {
        let cutoff = nowMS - Self.adoptionWindowMS
        workflowUseTimestamps = [:]
        for (k, list) in snapshot.workflowUseTimestamps {
            let kept = list.filter { $0 >= cutoff }.sorted()
            if !kept.isEmpty { workflowUseTimestamps[k.lowercased()] = kept }
        }
        autoSilencedUntilMS = [:]
        for (k, until) in snapshot.autoSilencedUntilMS where until > nowMS {
            autoSilencedUntilMS[k.lowercased()] = until
        }
    }

    /// Record an `alfred_workflow` telemetry event (also auto-silences that workflow for 14d at >= 3 uses in 7d).
    public func observeWorkflowUse(workflow: String, nowMS: Int64) {
        let key = workflow.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        var list = workflowUseTimestamps[key, default: []]
        let cutoff = nowMS - Self.adoptionWindowMS
        list.removeAll { $0 < cutoff }
        list.append(nowMS)
        workflowUseTimestamps[key] = list
        if list.count >= Self.adoptionThresholdCount {
            autoSilencedUntilMS[key] = max(autoSilencedUntilMS[key] ?? 0, nowMS + Self.adoptionSilenceMS)
        }
    }

    public func isAutoSilenced(workflow: String, nowMS: Int64) -> Bool {
        let key = workflow.lowercased()
        if let until = autoSilencedUntilMS[key], nowMS < until {
            return true
        }
        return false
    }

    /// Record that the user just jumped via a Focus HUD pill, Agent Inbox button, Work Bookmark,
    /// or direct portal hotkey so transient focus / Chrome fallback URL events during the switch
    /// never pop up a bogus coaching toast.
    public func observeProgrammaticJump(nowMS: Int64) {
        lastProgrammaticJumpMS = nowMS
        lastBrowserHostInVisit = nil
        browserEnteredMS = nil
        lastBrowserNavShortcutMS = nil
        lastBrowserCycleShortcutMS = nil
        cycleShortcutConsumed = false
    }

    /// Observe an explicit in-browser navigation/tab-hunting shortcut (`⌘L`, `⌘T`, or `⌘⇧A`).
    /// Only these active navigation actions (or switching from another host inside Chrome) count as
    /// slower than a direct portal shortcut — a plain `⌘Tab` back to an already-open tab never triggers!
    public func observeBrowserNavShortcut(
        app: String?,
        bundleID: String?,
        nowMS: Int64
    ) {
        let appName = (app ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerBundle = (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard FocusStateTracker.isBrowser(app: appName, bundleID: lowerBundle) else { return }
        lastBrowserNavShortcutMS = nowMS
        lastBrowserCycleShortcutMS = nil
        cycleShortcutConsumed = false
    }

    /// Observe in-browser tab/window cycling, closing, direct tab selection, or history navigation
    /// (`Ctrl+Tab`, `Ctrl+Shift+Tab`, `Ctrl+~`, `Cmd+~`, `Cmd+W`, `Cmd+1..9`, `Cmd+Shift+T`, Back/Forward).
    /// Landing on a portal via quick keyboard navigation does not pop up a shortcut coaching toast.
    public func observeBrowserCycleShortcut(
        app: String?,
        bundleID: String?,
        nowMS: Int64
    ) {
        let appName = (app ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerBundle = (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard FocusStateTracker.isBrowser(app: appName, bundleID: lowerBundle) else { return }
        lastBrowserCycleShortcutMS = nowMS
        cycleShortcutConsumed = false
        lastBrowserNavShortcutMS = nil
    }

    /// Observe a left mouse click inside a browser so clicking onto a portal after keyboard
    /// tab/window cycling re-enables coaching for the click-driven switch, without cancelling
    /// suppression if the user clicks inside the page immediately after `Ctrl+Tab`/`⌘W` before the
    /// 250ms AX URL update has arrived!
    public func observeBrowserClick(
        app: String?,
        bundleID: String?,
        nowMS: Int64
    ) {
        let appName = (app ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerBundle = (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard FocusStateTracker.isBrowser(app: appName, bundleID: lowerBundle) else { return }
        if let cycleMS = lastBrowserCycleShortcutMS {
            if cycleShortcutConsumed || nowMS < cycleMS || (nowMS - cycleMS) >= 400 {
                lastBrowserCycleShortcutMS = nil
                cycleShortcutConsumed = false
            }
        }
    }

    /// Observe `⌘C` or `⌘V` inside the current foreground app.
    public func observeClipboardShortcut(
        isCopy: Bool,
        app: String?,
        bundleID: String?,
        nowMS: Int64,
        focusAlertSuppressed: Bool = false
    ) -> CoachTip? {
        let appName = (app ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerApp = appName.lowercased()
        let lowerBundle = (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if isCopy {
            if FocusStateTracker.isBrowser(app: appName, bundleID: lowerBundle) {
                lastBrowserCopyMS = nowMS
            }
            if Self.isTranslateSourceApp(lowerApp: lowerApp, lowerBundle: lowerBundle) {
                lastTranslateSourceCopyMS = nowMS
            }
            return nil
        }

        // Paste (`⌘V`) in Messages shortly after copying in a browser -> chrome_to_messages_paste
        if Self.isMessagesApp(lowerApp: lowerApp, lowerBundle: lowerBundle),
           let copyMS = lastBrowserCopyMS,
           nowMS - copyMS >= 0,
           nowMS - copyMS <= Self.chromeToMessagesWindowMS {
            lastBrowserCopyMS = nil
            return tryEmit(.chromeToMessagesPaste, nowMS: nowMS, focusAlertSuppressed: focusAlertSuppressed)
        }
        return nil
    }

    /// Observe a foreground window context or browser URL update.
    public func observeContext(
        app: String?,
        bundleID: String?,
        url: String?,
        title: String?,
        nowMS: Int64,
        focusAlertSuppressed: Bool = false
    ) -> CoachTip? {
        let appName = (app ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerApp = appName.lowercased()
        let lowerBundle = (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerTitle = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rawURL = (url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let host = Self.extractNormalizedHost(rawURL)

        if FocusStateTracker.isTransientNoise(app: appName, bundleID: lowerBundle, url: rawURL, title: title) {
            return nil
        }
        if let jumpMS = lastProgrammaticJumpMS,
           nowMS - jumpMS >= 0,
           nowMS - jumpMS <= Self.programmaticJumpGraceMS {
            lastBrowserHostInVisit = nil
            browserEnteredMS = nil
            lastBrowserNavShortcutMS = nil
            lastBrowserCycleShortcutMS = nil
            return nil
        }

        // Track Finder in Downloads or Desktop
        if lowerApp == "finder" || lowerBundle == "com.apple.finder" {
            let lowerDoc = rawURL.lowercased()
            if lowerTitle.contains("downloads") || lowerTitle.contains("desktop")
                || lowerDoc.contains("/downloads") || lowerDoc.contains("/desktop") {
                lastFinderDownloadsMS = nowMS
            }
            lastBrowserHostInVisit = nil
            browserEnteredMS = nil
            lastBrowserNavShortcutMS = nil
            lastBrowserCycleShortcutMS = nil
            return nil
        }

        // Rule 2: Finder (Downloads/Desktop) -> Messages/Chrome/WeChat/Slack within 20s
        if let finderMS = lastFinderDownloadsMS {
            if nowMS - finderMS > Self.finderDownloadsWindowMS {
                lastFinderDownloadsMS = nil
            } else if Self.isFileDropTarget(lowerApp: lowerApp, lowerBundle: lowerBundle) {
                lastFinderDownloadsMS = nil
                if let tip = tryEmit(.finderDownloadsGrab, nowMS: nowMS, focusAlertSuppressed: focusAlertSuppressed) {
                    return tip
                }
            }
        }

        // Rule 5: Calendar <-> Messages/Beeper ping-pong (>= 2 switches within 60s)
        let lane = Self.classifyPingPongLane(lowerApp: lowerApp, lowerBundle: lowerBundle, host: host)
        if let lane {
            if let prev = lastPingPongLane, prev != lane {
                pingPongSwitchTimestamps.removeAll { nowMS - $0 > Self.calendarPingPongWindowMS }
                pingPongSwitchTimestamps.append(nowMS)
                lastPingPongLane = lane
                if pingPongSwitchTimestamps.count >= 2 {
                    pingPongSwitchTimestamps.removeAll()
                    if let tip = tryEmit(.calendarMessagesPingpong, nowMS: nowMS, focusAlertSuppressed: focusAlertSuppressed) {
                        return tip
                    }
                }
            } else {
                lastPingPongLane = lane
            }
        } else {
            // Leaving both lanes cleanly clears stale ping-pong sequence if >60s old
            pingPongSwitchTimestamps.removeAll { nowMS - $0 > Self.calendarPingPongWindowMS }
        }

        // Browser-URL-driven rules (Rules 3 & 4)
        let isBrowser = FocusStateTracker.isBrowser(app: appName, bundleID: lowerBundle)
        if isBrowser {
            if browserEnteredMS == nil {
                browserEnteredMS = nowMS
            }
            if let host, !host.isEmpty {
                let prevHostInVisit = lastBrowserHostInVisit
                lastBrowserHostInVisit = host

                // Rule 4: Copy in WeChat/Chrome/Preview -> translate.google.com or deepl.com within 20s
                if (host == "translate.google.com" || host == "deepl.com" || host.hasSuffix(".deepl.com")),
                   let copyMS = lastTranslateSourceCopyMS,
                   nowMS - copyMS >= 0,
                   nowMS - copyMS <= Self.translateHopWindowMS {
                    lastTranslateSourceCopyMS = nil
                    if let tip = tryEmit(.manualTranslateHop, nowMS: nowMS, focusAlertSuppressed: focusAlertSuppressed) {
                        return tip
                    }
                }

                // Rule 3: Manual browser navigation to a known portal — ONLY when it actually took more
                // effort than a shortcut (i.e. clicked/switched from a DIFFERENT host within Chrome after the
                // initial 1.5s multi-window activation settle period, OR used `⌘⇧A`/`⌘L`/`⌘T` tab-search/omnibox
                // within 15s). Never fires on plain `⌘Tab`/`⌘⇧G` activating Chrome, nor on quick keyboard
                // tab/window cycling (`Ctrl+Tab`, `Ctrl+Shift+Tab`, `Ctrl+~`, `Cmd+~`).
                let settlingBrowserActivation: Bool = {
                    guard let entered = browserEnteredMS else { return false }
                    return nowMS >= entered && (nowMS - entered) < Self.browserActivationSettleMS
                }()
                let recentNavShortcut: Bool = {
                    guard let navMS = lastBrowserNavShortcutMS else { return false }
                    return nowMS >= navMS && (nowMS - navMS) <= Self.browserNavShortcutWindowMS
                }()
                let recentCycleShortcut: Bool = {
                    guard let cycleMS = lastBrowserCycleShortcutMS else { return false }
                    return nowMS >= cycleMS && (nowMS - cycleMS) <= Self.browserCycleShortcutWindowMS
                }()
                let hostDiffersFromPrev = (prevHostInVisit != host)
                if recentCycleShortcut && hostDiffersFromPrev {
                    cycleShortcutConsumed = true
                }
                let switchedFromOtherHostInBrowser = !settlingBrowserActivation && !recentCycleShortcut && (prevHostInVisit != nil && prevHostInVisit != host)
                if Self.knownPortalHosts.contains(host)
                    && (switchedFromOtherHostInBrowser || (recentNavShortcut && (hostDiffersFromPrev || prevHostInVisit == nil))) {
                    lastBrowserNavShortcutMS = nil
                    if let tip = tryEmitPortalTip(forHost: host, rawURL: rawURL, nowMS: nowMS, focusAlertSuppressed: focusAlertSuppressed) {
                        return tip
                    }
                }
            }
        } else {
            lastBrowserHostInVisit = nil
            browserEnteredMS = nil
            lastBrowserNavShortcutMS = nil
            lastBrowserCycleShortcutMS = nil
            cycleShortcutConsumed = false
        }

        return nil
    }

    /// Normalized per-portal adoption key (e.g. `"portal:github.com"`) so adopting one portal
    /// hotkey (`⌘⇧6` Mail) never auto-silences coaching for another portal (`⌘⇧7` GitHub).
    public static func portalAdoptionKey(forHost host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalized = trimmed.hasPrefix("www.") ? String(trimmed.dropFirst(4)) : trimmed
        return normalized.isEmpty ? CoachRuleID.manualPortalNav.workflow : "portal:\(normalized)"
    }

    public static func portalAdoptionKey(forURL url: String) -> String {
        guard let host = extractNormalizedHost(url) else {
            return CoachRuleID.manualPortalNav.workflow
        }
        if host == "mail.google.com", let parsed = URL(string: url) {
            let path = parsed.path.lowercased()
            if path.contains("/mail/u/1/") || path.hasSuffix("/mail/u/1") {
                return "portal:mail.google.com/u/1"
            }
        }
        return portalAdoptionKey(forHost: host)
    }

    private func tryEmitPortalTip(forHost host: String, rawURL: String, nowMS: Int64, focusAlertSuppressed: Bool) -> CoachTip? {
        let isWorkGmail: Bool = {
            guard host == "mail.google.com", let parsed = URL(string: rawURL) else { return false }
            let path = parsed.path.lowercased()
            return path.contains("/mail/u/1/") || path.hasSuffix("/mail/u/1")
        }()
        let portalKey = isWorkGmail ? "portal:mail.google.com/u/1" : Self.portalAdoptionKey(forHost: host)
        // Direct-hotkey portals (`⌘⇧6/7/8/9`) only auto-silence when THAT specific portal's shortcut
        // is adopted (>= 3 uses in 7d). Work Gmail (/u/1) has no dedicated global hotkey so it falls back to Alfred `g`.
        let directHint: (name: String, shortcut: String)? = isWorkGmail
            ? nil
            : Self.directPortalHints[host]
        let adoptionKeys: [String] = directHint != nil
            ? [portalKey]
            : [portalKey, CoachRuleID.manualPortalNav.workflow]
        // Honor the 30s recent-use grace on both the specific portal and generic Alfred `g` so
        // jumping via Alfred `g` never self-triggers a toast right after landing.
        let recentGraceKeys = [portalKey, CoachRuleID.manualPortalNav.workflow]
        guard let base = tryEmit(
            .manualPortalNav,
            nowMS: nowMS,
            focusAlertSuppressed: focusAlertSuppressed,
            adoptionKeys: adoptionKeys,
            recentGraceKeys: recentGraceKeys
        ) else {
            return nil
        }
        if let hint = directHint {
            return CoachTip(
                ruleID: .manualPortalNav,
                title: "Jump straight to \(hint.name) with \(hint.shortcut)",
                body: "Use \(hint.shortcut) directly (or Alfred 'g') instead of hunting tabs or typing the URL",
                actionLabel: base.actionLabel,
                alfredQuery: base.alfredQuery
            )
        }
        return base
    }

    private func tryEmit(
        _ rule: CoachRuleID,
        nowMS: Int64,
        focusAlertSuppressed: Bool,
        adoptionKeys: [String]? = nil,
        recentGraceKeys: [String]? = nil
    ) -> CoachTip? {
        guard enabled else { return nil }
        guard !focusAlertSuppressed else { return nil }
        guard !mutedRules.contains(rule) else { return nil }

        let defaultKey = rule.workflow.lowercased()
        let silenceKeys = adoptionKeys ?? [defaultKey]
        // Auto-silenced for 14d once the user adopted the workflow / specific portal (>= 3 uses in rolling 7d)
        if silenceKeys.contains(where: { isAutoSilenced(workflow: $0, nowMS: nowMS) }) {
            return nil
        }
        // Suppress if the matching workflow was ALREADY used in the prior 30s
        let graceKeys = recentGraceKeys ?? [defaultKey]
        for key in graceKeys {
            if let lastUse = workflowUseTimestamps[key.lowercased()]?.last,
               nowMS - lastUse <= Self.recentWorkflowGraceMS,
               nowMS >= lastUse {
                return nil
            }
        }
        return CoachTip(ruleID: rule)
    }

    public static func telemetryFields(action: String, ruleID: CoachRuleID) -> [String: Any] {
        [
            "alfred_coach": [
                "action": action,
                "rule_id": ruleID.rawValue,
                "workflow": ruleID.workflow,
            ]
        ]
    }

    private static func extractNormalizedHost(_ rawURL: String) -> String? {
        guard !rawURL.isEmpty, let host = URL(string: rawURL)?.host?.lowercased() else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private static func isMessagesApp(lowerApp: String, lowerBundle: String) -> Bool {
        lowerApp == "messages" || lowerBundle == "com.apple.mobilesms"
    }

    private static func isTranslateSourceApp(lowerApp: String, lowerBundle: String) -> Bool {
        if lowerApp == "wechat" || lowerBundle == "com.tencent.xinwechat" { return true }
        if lowerApp == "preview" || lowerBundle == "com.apple.preview" { return true }
        return FocusStateTracker.isBrowser(app: lowerApp, bundleID: lowerBundle)
    }

    private static func isFileDropTarget(lowerApp: String, lowerBundle: String) -> Bool {
        if isMessagesApp(lowerApp: lowerApp, lowerBundle: lowerBundle) { return true }
        if lowerApp == "wechat" || lowerBundle == "com.tencent.xinwechat" { return true }
        if lowerApp == "slack" || lowerBundle == "com.tinyspeck.slackmacgap" { return true }
        return FocusStateTracker.isBrowser(app: lowerApp, bundleID: lowerBundle)
    }

    private static func classifyPingPongLane(lowerApp: String, lowerBundle: String, host: String?) -> PingPongLane? {
        if isMessagesApp(lowerApp: lowerApp, lowerBundle: lowerBundle)
            || lowerApp == "beeper" || lowerApp == "beeper desktop"
            || lowerBundle.contains("beeper") {
            return .chat
        }
        if lowerApp == "calendar" || lowerBundle == "com.apple.ical" || host == "calendar.google.com" {
            return .calendar
        }
        return nil
    }
}
