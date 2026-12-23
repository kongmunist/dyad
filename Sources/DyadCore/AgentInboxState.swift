import Foundation
import SQLite3

/// One unresponded turn from an AI assistant or coding agent across CLI terminals,
/// dedicated desktop clients, and web apps (OpenAI ChatGPT/Codex, Anthropic Claude, Google Antigravity/Gemini).
public struct AgentTurn: Codable, Equatable, Identifiable {
    public let id: String
    public let agent: String
    public let displayAgent: String
    public let surface: AgentClientSurface
    public let provider: String       // "openai" | "anthropic" | "google" | "other"
    public let hostApp: String
    public let hostBundleID: String?
    public let sourceURL: String?
    public let cwd: String
    public let project: String
    public let sessionID: String
    public let windowTitle: String?
    public let tty: String?
    public let pid: Int32?
    public let tmuxPane: String?
    public let tmuxSocket: String?
    public let ghosttyWindowID: String?
    public let ghosttyTabID: String?
    public let ghosttyTerminalID: String?
    public let transcriptPath: String?
    public let transcriptSize: Int64?
    public let transcriptMtimeMS: Int64?
    public let priorContext: String?
    public let lastAnswer: String?
    public let priorContextTsMS: Int64?
    public let lastAnswerTsMS: Int64?
    public let reason: String
    public let tsMS: Int64
    public let updatedMS: Int64

    public init(
        id: String,
        agent: String,
        displayAgent: String,
        surface: AgentClientSurface = .cli,
        provider: String? = nil,
        hostApp: String,
        hostBundleID: String? = nil,
        sourceURL: String? = nil,
        cwd: String = "",
        project: String = "",
        sessionID: String = "",
        windowTitle: String? = nil,
        tty: String? = nil,
        pid: Int32? = nil,
        tmuxPane: String? = nil,
        tmuxSocket: String? = nil,
        ghosttyWindowID: String? = nil,
        ghosttyTabID: String? = nil,
        ghosttyTerminalID: String? = nil,
        transcriptPath: String? = nil,
        transcriptSize: Int64? = nil,
        transcriptMtimeMS: Int64? = nil,
        priorContext: String? = nil,
        lastAnswer: String? = nil,
        priorContextTsMS: Int64? = nil,
        lastAnswerTsMS: Int64? = nil,
        reason: String = "stop",
        tsMS: Int64,
        updatedMS: Int64
    ) {
        self.id = id
        self.agent = agent
        self.displayAgent = displayAgent
        self.surface = surface
        self.provider = provider ?? Self.inferProvider(agent: agent, hostApp: hostApp, bundleID: hostBundleID, sourceURL: sourceURL)
        self.hostApp = hostApp
        self.hostBundleID = hostBundleID
        self.sourceURL = sourceURL
        self.cwd = cwd
        self.project = project
        self.sessionID = sessionID
        self.windowTitle = windowTitle
        self.tty = tty
        self.pid = pid
        self.tmuxPane = tmuxPane
        self.tmuxSocket = tmuxSocket
        self.ghosttyWindowID = ghosttyWindowID
        self.ghosttyTabID = ghosttyTabID
        self.ghosttyTerminalID = ghosttyTerminalID
        self.transcriptPath = transcriptPath
        self.transcriptSize = transcriptSize
        self.transcriptMtimeMS = transcriptMtimeMS
        self.priorContext = priorContext
        self.lastAnswer = lastAnswer
        self.priorContextTsMS = priorContextTsMS
        self.lastAnswerTsMS = lastAnswerTsMS
        self.reason = reason
        self.tsMS = tsMS
        self.updatedMS = updatedMS
    }

    public static func inferProvider(agent: String, hostApp: String, bundleID: String?, sourceURL: String?) -> String {
        let a = agent.lowercased()
        let h = hostApp.lowercased()
        let b = (bundleID ?? "").lowercased()
        let u = (sourceURL ?? "").lowercased()
        if a == "codex" || a == "chatgpt" || b.contains("openai") || h == "chatgpt" || h == "codex" || u.contains("chatgpt.com") {
            return "openai"
        }
        if a == "claude" || b.contains("anthropic") || h == "claude" || u.contains("claude.ai") {
            return "anthropic"
        }
        if a == "antigravity" || a == "agy" || a == "gemini" || b.contains("antigravity") || h.contains("antigravity") || u.contains("gemini.google.com") {
            return "google"
        }
        return "other"
    }

    /// Compact, immediately scannable source badge distinguishing CLI, Desktop App, and Web clients.
    public var sourceBadge: String {
        let a = agent.lowercased()
        let h = hostApp.lowercased()
        switch surface {
        case .cli:
            switch a {
            case "claude": return "Claude Code"
            case "codex": return "Codex CLI"
            case "antigravity", "agy": return "Antigravity"
            case "chatgpt": return "ChatGPT CLI"
            case "gemini": return "Gemini CLI"
            default: return displayAgent
            }
        case .desktop:
            if a == "chatgpt" || h == "chatgpt" { return "ChatGPT" }
            if a == "codex" || h == "codex" { return "Codex App" }
            if a == "claude" || h == "claude" { return "Claude App" }
            if a == "antigravity" || a == "agy" || h.contains("antigravity") { return "Antigravity" }
            return displayAgent
        case .web:
            if a == "chatgpt" || (sourceURL ?? "").lowercased().contains("chatgpt") { return "ChatGPT Web" }
            if a == "claude" || (sourceURL ?? "").lowercased().contains("claude.ai") { return "Claude Web" }
            if a == "gemini" || (sourceURL ?? "").lowercased().contains("gemini.google.com") { return "Gemini" }
            return "\(displayAgent) Web"
        }
    }

    public var isWaitingOnQuestion: Bool {
        let r = reason.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return r == "ask_question" || r == "permission" || r == "waiting" || r == "elicitation"
    }

    public var titleLabel: String {
        if let wt = windowTitle, !wt.isEmpty { return wt }
        if !project.isEmpty { return project }
        return hostApp.isEmpty ? sourceBadge : hostApp
    }

    public var hostTag: String {
        if let pane = tmuxPane, !pane.isEmpty {
            return "\(hostApp) · tmux \(pane)"
        }
        if let tty, !tty.isEmpty {
            return "\(hostApp) · \(tty)"
        }
        switch surface {
        case .desktop: return "\(hostApp) · Desktop"
        case .web:
            if let url = sourceURL, let host = URL(string: url)?.host {
                return "\(hostApp) · \(host)"
            }
            return "\(hostApp) · Web"
        case .cli:
            return hostApp
        }
    }

    public var deliveryLabel: String {
        if let pane = tmuxPane, !pane.isEmpty {
            return "tmux \(pane)"
        }
        switch surface {
        case .desktop:
            let a = agent.lowercased()
            let h = hostApp.lowercased()
            if a == "chatgpt" || h == "chatgpt" { return "ChatGPT app" }
            if a == "codex" || h == "codex" { return "Codex app" }
            if a == "claude" || h == "claude" { return "Claude app" }
            if a == "antigravity" || a == "agy" || h.contains("antigravity") { return "Antigravity" }
            return hostApp.isEmpty ? "Desktop app" : "\(hostApp) app"
        case .web:
            return hostApp.isEmpty ? "Browser tab" : "\(hostApp) tab"
        case .cli:
            if !hostApp.isEmpty {
                return "\(hostApp) window"
            }
            if !sessionID.isEmpty && (agent.lowercased() == "claude" || agent.lowercased() == "codex") {
                return "\(agent.lowercased()) --resume"
            }
            return "Copy + focus"
        }
    }

    public static func relativeAge(from tsMS: Int64, nowMS: Int64) -> String {
        let deltaS = max(0, (nowMS - tsMS) / 1000)
        if deltaS < 45 { return "just now" }
        if deltaS < 3600 { return "\(max(1, deltaS / 60))m ago" }
        let hours = deltaS / 3600
        return "\(hours)h ago"
    }

    /// Compact local date + time label (e.g. `Dec 8, 2:31 PM`) shown on Prior Context & Last Answer headers.
    public static func formattedDateTime(_ epochMS: Int64, timeZone: TimeZone = .current) -> String {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = timeZone
        fmt.dateFormat = "MMM d, h:mm a"
        return fmt.string(from: Date(timeIntervalSince1970: Double(epochMS) / 1000.0))
    }
}

/// Pure, in-memory, unit-testable state store for unresponded AI agent turns across
/// CLI terminals, dedicated desktop clients, and web tabs.
/// Dedupes by session key AND within a 15-second cross-surface window (CLI stop-hook vs macOS banner),
/// expires untouched items after 24 hours, auto-clears desktop/web turns on focus,
/// and auto-clears CLI turns once the user focuses that terminal window and types >= 3 keys.
public final class AgentInboxStore {
    public static let expiryMS: Int64 = 24 * 60 * 60 * 1000
    public static let autoClearKeyThreshold: Int = 3
    public static let crossSurfaceDedupeWindowMS: Int64 = 15_000
    public static let jumpHintWindowMS: Int64 = 10 * 60 * 1000
    public static let transcriptActivityGraceMS: Int64 = 5_000

    /// Non-typing keyCodes (function keys like F13 Alfred trigger, navigation/arrows, Escape, Tab, Clear)
    /// that must never count toward `autoClearKeyThreshold`.
    private static let nonTypingKeyCodes: Set<Int64> = [
        48,  // Tab
        53,  // Escape
        64,  // F17
        71,  // Clear / NumLock
        79,  // F18
        80,  // F19
        90,  // F20
        96,  // F5
        97,  // F6
        98,  // F7
        99,  // F3
        100, // F8
        101, // F9
        103, // F11
        105, // F13 (Alfred launcher hotkey)
        106, // F16
        107, // F14
        109, // F10
        111, // F12
        113, // F15
        114, // Help
        115, // Home
        116, // PageUp
        117, // ForwardDelete
        118, // F4
        119, // End
        120, // F2
        121, // PageDown
        122, // F1
        123, // LeftArrow
        124, // RightArrow
        125, // DownArrow
        126, // UpArrow
    ]

    /// True only for genuine text-input keystrokes (plain or Shift-modified typing keys).
    /// Rejects `⌘`/`⌃`/`⌥` shortcuts, function keys (e.g. `F13` Alfred trigger), arrows, Escape, and Tab
    /// so app-switching, scrolling, copying, or invoking a launcher never wipes a waiting agent pane.
    public static func isTypingKeyForAutoClear(keyCode: Int64, flags: Int64) -> Bool {
        let nonShiftModifiers = LeaderChordEngine.maskCommand
            | LeaderChordEngine.maskControl
            | LeaderChordEngine.maskOption
        if (flags & nonShiftModifiers) != 0 {
            return false
        }
        return !nonTypingKeyCodes.contains(keyCode)
    }

    /// True when an on-screen floating overlay or focused AX element belongs to a non-activating
    /// launcher (Alfred, Spotlight, Raycast) whose keystrokes must never be attributed to the
    /// underlying terminal or chat window.
    public static func isFloatingLauncherApp(name: String?, bundleID: String?) -> Bool {
        let lowerName = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerBundle = (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowerBundle.hasPrefix("com.runningwithcrayons.alfred")
            || lowerBundle == "com.apple.spotlight"
            || lowerBundle.hasPrefix("com.raycast.")
            || lowerBundle.hasPrefix("at.obdev.launchbar") {
            return true
        }
        return lowerName == "alfred"
            || lowerName.hasPrefix("alfred ")
            || lowerName == "spotlight"
            || lowerName == "raycast"
            || lowerName == "launchbar"
    }

    private static let singleWindowAgentApps: Set<String> = ["claude", "codex", "chatgpt", "antigravity"]
    private static let singleWindowAgentBundles: Set<String> = [
        "com.anthropic.claudefordesktop", "com.openai.codex", "com.openai.chat", "com.google.antigravity"
    ]
    private static let terminalHostApps: Set<String> = ["ghostty", "terminal", "iterm2", "warp", "cursor", "code", "xcode"]
    private static let terminalHostBundles: Set<String> = [
        "com.mitchellh.ghostty", "com.apple.terminal", "com.googlecode.iterm2",
        "dev.warp.warp-stable", "com.todesktop.230313mzl4w4u92", "com.microsoft.vscode", "com.apple.dt.xcode"
    ]

    private var itemsByID: [String: AgentTurn] = [:]
    private var lastJumpedTurnID: String?
    private var lastJumpedAtMS: Int64 = 0

    public init() {}

    public var turns: [AgentTurn] {
        itemsByID.values.sorted {
            if $0.updatedMS != $1.updatedMS { return $0.updatedMS > $1.updatedMS }
            return $0.id < $1.id
        }
    }

    public var unrespondedCount: Int { itemsByID.count }

    public func turn(id: String) -> AgentTurn? { itemsByID[id] }

    public static func inferSurface(for event: AgentStopEvent) -> AgentClientSurface {
        if let explicit = event.surface { return explicit }
        if let url = event.sourceURL, !url.isEmpty { return .web }
        let lowerHost = event.hostApp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerBundle = (event.hostBundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if FocusStateTracker.isBrowser(app: lowerHost, bundleID: lowerBundle) { return .web }
        if terminalHostApps.contains(lowerHost) || terminalHostBundles.contains(lowerBundle) { return .cli }
        if (event.tmuxPane?.isEmpty == false) || (event.tty?.isEmpty == false) { return .cli }
        if singleWindowAgentApps.contains(lowerHost) || singleWindowAgentBundles.contains(lowerBundle) || lowerBundle.contains("antigravity") {
            return .desktop
        }
        return .cli
    }

    public static func sessionKey(for event: AgentStopEvent) -> String {
        let agentKey = event.agent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let surface = inferSurface(for: event)
        let cleanBundle = (event.hostBundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hostApp = event.hostApp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Keep ChatGPT and Codex distinct even when both apps report bundleID `com.openai.codex`.
        let hostKey: String
        if cleanBundle == "com.openai.codex" && !hostApp.isEmpty {
            hostKey = "\(cleanBundle):\(hostApp)"
        } else {
            hostKey = cleanBundle.isEmpty ? (hostApp.isEmpty ? "unknown" : hostApp) : cleanBundle
        }

        let sid = event.sessionID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rawTTY = (event.tty ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let tty = (rawTTY.isEmpty || rawTTY == "??" || rawTTY == "?") ? "" : rawTTY.lowercased()
        let proj = event.project.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let discriminator: String
        if !sid.isEmpty {
            discriminator = "sid:\(sid)"
        } else if !tty.isEmpty {
            discriminator = "tty:\(tty)"
        } else if let pid = event.pid, pid > 0 {
            discriminator = "pid:\(pid)"
        } else if surface == .desktop || surface == .web {
            if let specificTitle = Self.specificDesktopTitleKey(
                windowTitle: event.windowTitle,
                hostApp: hostApp,
                agent: agentKey
            ) {
                discriminator = "\(surface.rawValue):\(agentKey.isEmpty ? hostApp : agentKey):title:\(specificTitle)"
            } else {
                discriminator = "\(surface.rawValue):\(agentKey.isEmpty ? hostApp : agentKey)"
            }
        } else {
            discriminator = "proj:\(proj.isEmpty ? hostKey : proj)"
        }
        return "\(agentKey.isEmpty ? "agent" : agentKey):\(hostKey):\(discriminator)"
    }

    /// Classify a macOS Notification Center banner into an `AgentStopEvent` if it originates
    /// from OpenAI (ChatGPT/Codex), Anthropic (Claude), or Google (Antigravity/Gemini) — desktop OR browser web.
    public static func eventFromNotification(
        appName: String,
        bundleID: String?,
        description: String,
        nowMS: Int64
    ) -> AgentStopEvent? {
        let cleanApp = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerApp = cleanApp.lowercased()
        let cleanBundle = (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerBundle = cleanBundle.lowercased()
        let body = extractNotificationBody(description: description, appName: cleanApp)
        let lowerDesc = description.lowercased()

        // 1. Dedicated Desktop Clients
        if lowerBundle == "com.openai.chat" || lowerApp == "chatgpt" {
            return AgentStopEvent(
                agent: "chatgpt",
                hostApp: "ChatGPT",
                hostBundleID: cleanBundle.isEmpty ? "com.openai.chat" : cleanBundle,
                reason: "notification",
                tsMS: nowMS,
                windowTitle: extractNotificationTitle(body: body, fallback: "ChatGPT"),
                lastAnswer: body.isEmpty ? nil : body,
                surface: .desktop
            )
        }
        if lowerBundle == "com.openai.codex" || lowerApp == "codex" {
            return AgentStopEvent(
                agent: "codex",
                hostApp: "Codex",
                hostBundleID: cleanBundle.isEmpty ? "com.openai.codex" : cleanBundle,
                reason: "notification",
                tsMS: nowMS,
                windowTitle: extractNotificationTitle(body: body, fallback: "Codex"),
                lastAnswer: body.isEmpty ? nil : body,
                surface: .desktop
            )
        }
        if lowerBundle == "com.anthropic.claudefordesktop" || lowerApp == "claude" {
            return AgentStopEvent(
                agent: "claude",
                hostApp: "Claude",
                hostBundleID: cleanBundle.isEmpty ? "com.anthropic.claudefordesktop" : cleanBundle,
                reason: "notification",
                tsMS: nowMS,
                windowTitle: extractNotificationTitle(body: body, fallback: "Claude"),
                lastAnswer: body.isEmpty ? nil : body,
                surface: .desktop
            )
        }
        if lowerBundle.contains("antigravity") || lowerApp.contains("antigravity") {
            return AgentStopEvent(
                agent: "antigravity",
                hostApp: cleanApp.isEmpty ? "Antigravity" : cleanApp,
                hostBundleID: cleanBundle.isEmpty ? "com.google.antigravity" : cleanBundle,
                reason: "notification",
                tsMS: nowMS,
                windowTitle: extractNotificationTitle(body: body, fallback: "Antigravity"),
                lastAnswer: body.isEmpty ? nil : body,
                surface: .desktop
            )
        }

        // 2. Browser Web Notifications (Chrome / Safari / Arc / Brave)
        // Require the actual AI site domain (never bare words like "chatgpt"/"claude"/"gemini")
        // so unrelated Chrome notifications (e.g. Gmail or Meta Ads mentioning "ChatGPT") never
        // create bogus pills pointing to bare `https://chatgpt.com/`.
        if FocusStateTracker.isBrowser(app: cleanApp, bundleID: lowerBundle) {
            if lowerDesc.contains("chatgpt.com") || lowerDesc.contains("chat.openai.com") {
                return AgentStopEvent(
                    agent: "chatgpt",
                    hostApp: cleanApp,
                    hostBundleID: cleanBundle.isEmpty ? nil : cleanBundle,
                    reason: "notification",
                    tsMS: nowMS,
                    windowTitle: extractWebNotificationTitle(body: body, domain: "chatgpt.com", fallback: "ChatGPT"),
                    lastAnswer: body.isEmpty ? nil : body,
                    surface: .web,
                    sourceURL: "https://chatgpt.com/"
                )
            }
            if lowerDesc.contains("claude.ai") {
                return AgentStopEvent(
                    agent: "claude",
                    hostApp: cleanApp,
                    hostBundleID: cleanBundle.isEmpty ? nil : cleanBundle,
                    reason: "notification",
                    tsMS: nowMS,
                    windowTitle: extractWebNotificationTitle(body: body, domain: "claude.ai", fallback: "Claude"),
                    lastAnswer: body.isEmpty ? nil : body,
                    surface: .web,
                    sourceURL: "https://claude.ai/"
                )
            }
            if lowerDesc.contains("gemini.google.com") {
                return AgentStopEvent(
                    agent: "gemini",
                    hostApp: cleanApp,
                    hostBundleID: cleanBundle.isEmpty ? nil : cleanBundle,
                    reason: "notification",
                    tsMS: nowMS,
                    windowTitle: extractWebNotificationTitle(body: body, domain: "gemini.google.com", fallback: "Gemini"),
                    lastAnswer: body.isEmpty ? nil : body,
                    surface: .web,
                    sourceURL: "https://gemini.google.com/"
                )
            }
        }

        return nil
    }

    @discardableResult
    public func ingest(event: AgentStopEvent, nowMS: Int64) -> AgentTurn? {
        pruneExpired(nowMS: nowMS)
        if event.isWorkingSignal {
            _ = markWorking(event: event, nowMS: nowMS)
            return nil
        }
        let hostApp = event.hostApp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hostApp.isEmpty else { return nil }

        let surface = Self.inferSurface(for: event)
        let provider = AgentTurn.inferProvider(agent: event.agent, hostApp: hostApp, bundleID: event.hostBundleID, sourceURL: event.sourceURL)
        let isBanner = (event.reason.lowercased() == "notification")

        // Cross-surface deduplication within 15s:
        // Case A: A macOS notification arrives right after a CLI/local stop-hook (or an identical/generic banner)
        // for the same provider -> enrich existing turn, never double-count!
        // Never collapse two distinct desktop notification threads that have different specific titles.
        if isBanner {
            let incomingTitleKey = Self.specificDesktopTitleKey(
                windowTitle: event.windowTitle,
                hostApp: hostApp.lowercased(),
                agent: event.agent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            )
            if let recentMatch = itemsByID.values.first(where: { existing in
                guard existing.provider == provider,
                      existing.provider != "other",
                      abs(nowMS - existing.updatedMS) <= Self.crossSurfaceDedupeWindowMS else {
                    return false
                }
                if existing.surface == .cli || existing.reason.lowercased() != "notification" {
                    return existing.surface == .cli
                        || Self.sameHost(appA: existing.hostApp, bundleA: existing.hostBundleID, appB: hostApp, bundleB: event.hostBundleID)
                }
                guard Self.sameHost(appA: existing.hostApp, bundleA: existing.hostBundleID, appB: hostApp, bundleB: event.hostBundleID) else {
                    return false
                }
                let existingTitleKey = Self.specificDesktopTitleKey(
                    windowTitle: existing.windowTitle,
                    hostApp: existing.hostApp.lowercased(),
                    agent: existing.agent.lowercased()
                )
                if let a = existingTitleKey, let b = incomingTitleKey, a != b {
                    return false
                }
                return true
            }) {
                let mergedAnswer = (recentMatch.lastAnswer?.isEmpty == false) ? recentMatch.lastAnswer : Self.nonEmpty(event.lastAnswer)
                let merged = AgentTurn(
                    id: recentMatch.id,
                    agent: recentMatch.agent,
                    displayAgent: recentMatch.displayAgent,
                    surface: recentMatch.surface,
                    provider: recentMatch.provider,
                    hostApp: recentMatch.hostApp,
                    hostBundleID: recentMatch.hostBundleID,
                    sourceURL: recentMatch.sourceURL ?? Self.nonEmpty(event.sourceURL),
                    cwd: recentMatch.cwd,
                    project: recentMatch.project,
                    sessionID: recentMatch.sessionID,
                    windowTitle: recentMatch.windowTitle ?? Self.nonEmpty(event.windowTitle),
                    tty: recentMatch.tty,
                    pid: recentMatch.pid,
                    tmuxPane: recentMatch.tmuxPane,
                    tmuxSocket: recentMatch.tmuxSocket,
                    ghosttyWindowID: recentMatch.ghosttyWindowID,
                    ghosttyTabID: recentMatch.ghosttyTabID,
                    ghosttyTerminalID: recentMatch.ghosttyTerminalID,
                    transcriptPath: recentMatch.transcriptPath,
                    transcriptSize: recentMatch.transcriptSize,
                    transcriptMtimeMS: recentMatch.transcriptMtimeMS,
                    priorContext: recentMatch.priorContext,
                    lastAnswer: mergedAnswer,
                    priorContextTsMS: recentMatch.priorContextTsMS,
                    lastAnswerTsMS: recentMatch.lastAnswerTsMS ?? event.lastAnswerTsMS,
                    reason: recentMatch.reason,
                    tsMS: recentMatch.tsMS,
                    updatedMS: max(recentMatch.updatedMS, nowMS)
                )
                itemsByID[recentMatch.id] = merged
                return merged
            }
        } else {
            // Case B: A richer stop-hook arrives within 15s after a macOS notification banner -> replace AT MOST ONE
            // matching banner stub (never bulk-wipe multiple unrelated ChatGPT chats when a Codex CLI finishes!).
            let incomingAgent = event.agent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let incomingSID = event.sessionID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let incomingTitle = (event.windowTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let candidates = itemsByID.values.filter { existing in
                guard existing.reason.lowercased() == "notification",
                      existing.provider == provider,
                      existing.provider != "other",
                      abs(nowMS - existing.updatedMS) <= Self.crossSurfaceDedupeWindowMS else {
                    return false
                }
                // Exact sessionID match always corroborates.
                if !incomingSID.isEmpty && !existing.sessionID.isEmpty {
                    return existing.sessionID.lowercased() == incomingSID
                }
                // Never let a CLI Codex stop wipe a ChatGPT desktop banner unless titles corroborate!
                if existing.agent != incomingAgent && !Self.sameHost(appA: existing.hostApp, bundleA: existing.hostBundleID, appB: hostApp, bundleB: event.hostBundleID) {
                    if let exTitle = Self.specificDesktopTitleKey(windowTitle: existing.windowTitle, hostApp: existing.hostApp, agent: existing.agent),
                       !incomingTitle.isEmpty,
                       (incomingTitle.contains(exTitle) || exTitle.contains(incomingTitle)) {
                        return true
                    }
                    return false
                }
                return true
            }
            if let bestBanner = candidates.max(by: { $0.updatedMS < $1.updatedMS }) {
                itemsByID.removeValue(forKey: bestBanner.id)
            }
        }

        let id = Self.sessionKey(for: event)
        let existing = itemsByID[id]
        // Reject out-of-order stale stop hooks older than an already-ingested newer completion for the same slot.
        if let existing, event.tsMS > 0, existing.tsMS > 0, event.tsMS < existing.tsMS {
            return existing
        }

        let cleanBundle = Self.nonEmpty(event.hostBundleID) ?? existing?.hostBundleID
        let cleanTitle = Self.nonEmpty(WindowContext.strippingLeadingBrailleSpinner(event.windowTitle)) ?? existing?.windowTitle
        let rawTTY = Self.nonEmpty(event.tty)
        let cleanTTY = (rawTTY == "??" || rawTTY == "?") ? nil : (rawTTY ?? existing?.tty)
        let cleanPane = Self.nonEmpty(event.tmuxPane) ?? existing?.tmuxPane
        let cleanSocket = Self.nonEmpty(event.tmuxSocket) ?? existing?.tmuxSocket
        let cleanGhosttyWin = Self.nonEmpty(event.ghosttyWindowID) ?? existing?.ghosttyWindowID
        let cleanGhosttyTab = Self.nonEmpty(event.ghosttyTabID) ?? existing?.ghosttyTabID
        let cleanGhosttyTerm = Self.nonEmpty(event.ghosttyTerminalID) ?? existing?.ghosttyTerminalID
        let cleanTranscript = Self.nonEmpty(event.transcriptPath) ?? existing?.transcriptPath
        let cleanPrior = Self.nonEmpty(event.priorContext) ?? existing?.priorContext
        let cleanAnswer = Self.nonEmpty(event.lastAnswer) ?? existing?.lastAnswer
        let cleanPriorTS = event.priorContextTsMS ?? existing?.priorContextTsMS
        let cleanAnswerTS = event.lastAnswerTsMS ?? existing?.lastAnswerTsMS
        let cleanCwd = Self.nonEmpty(event.cwd) ?? existing?.cwd ?? ""
        let cleanProject = Self.nonEmpty(event.project) ?? existing?.project ?? ""
        let cleanSession = Self.nonEmpty(event.sessionID) ?? existing?.sessionID ?? ""
        let cleanURL = Self.nonEmpty(event.sourceURL) ?? existing?.sourceURL

        let effectiveTS = event.tsMS > 0 ? event.tsMS : nowMS
        let turn = AgentTurn(
            id: id,
            agent: event.agent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            displayAgent: event.displayAgent,
            surface: surface,
            provider: provider,
            hostApp: hostApp,
            hostBundleID: cleanBundle,
            sourceURL: cleanURL,
            cwd: cleanCwd,
            project: cleanProject,
            sessionID: cleanSession,
            windowTitle: cleanTitle,
            tty: cleanTTY,
            pid: event.pid ?? existing?.pid,
            tmuxPane: cleanPane,
            tmuxSocket: cleanSocket,
            ghosttyWindowID: cleanGhosttyWin,
            ghosttyTabID: cleanGhosttyTab,
            ghosttyTerminalID: cleanGhosttyTerm,
            transcriptPath: cleanTranscript,
            transcriptSize: event.transcriptSize ?? (cleanTranscript == existing?.transcriptPath ? existing?.transcriptSize : nil),
            transcriptMtimeMS: event.transcriptMtimeMS ?? (cleanTranscript == existing?.transcriptPath ? existing?.transcriptMtimeMS : nil),
            priorContext: cleanPrior,
            lastAnswer: cleanAnswer,
            priorContextTsMS: cleanPriorTS,
            lastAnswerTsMS: cleanAnswerTS,
            reason: event.reason,
            tsMS: effectiveTS,
            updatedMS: nowMS
        )
        itemsByID[id] = turn
        return turn
    }

    /// True when `rawURL` points to a specific web AI conversation path (e.g. `/c/<id>`, `/chat/<id>`, `/app/<id>`)
    /// rather than a bare site homepage (`https://chatgpt.com/`).
    public static func isConversationURL(_ rawURL: String?) -> Bool {
        guard let raw = nonEmpty(rawURL), let url = URL(string: raw) else { return false }
        let path = url.path.lowercased()
        return path.contains("/c/") || path.contains("/chat/") || path.contains("/app/") || path.contains("/g/")
    }

    /// One matched thread from the unified ChatGPT / Codex desktop catalog (`~/.codex/sqlite/codex.db`).
    public struct LocalThreadCatalogMatch: Equatable {
        public let threadID: String
        public let hostID: String
        public let displayTitle: String
        public let sourceKind: String
        public let projectID: String?
        public let deepLinkURL: String

        public init(
            threadID: String,
            hostID: String,
            displayTitle: String,
            sourceKind: String,
            projectID: String?,
            deepLinkURL: String
        ) {
            self.threadID = threadID
            self.hostID = hostID
            self.displayTitle = displayTitle
            self.sourceKind = sourceKind
            self.projectID = projectID
            self.deepLinkURL = deepLinkURL
        }
    }

    private static func isSafeURLPathToken(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 160 else { return false }
        return value.unicodeScalars.allSatisfy { s in
            (s.value >= 48 && s.value <= 57)   // 0-9
            || (s.value >= 65 && s.value <= 90) // A-Z
            || (s.value >= 97 && s.value <= 122) // a-z
            || s.value == 45 || s.value == 95  // - _
        }
    }

    /// Build the exact deep-link URL accepted by `/Applications/ChatGPT.app` (`com.openai.codex`):
    /// - Cloud ChatGPT chats (`sourceKind == "chatgpt"` or `hostID` starting with `"chatgpt:"`):
    ///   `https://chatgpt.com/g/<projectID>/c/<threadID>` or `https://chatgpt.com/c/<threadID>`
    ///   (handled directly by ChatGPT.app's `open-url` `chatGptConversation` route when opened with ChatGPT.app).
    /// - Local/remote Codex threads: `codex://threads/<threadID>` (with `?hostId=...` when non-local).
    public static func codexThreadDeepLinkURL(
        threadID: String,
        hostID: String? = nil,
        sourceKind: String? = nil,
        projectID: String? = nil
    ) -> String? {
        let cleanID = threadID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty, !cleanID.hasPrefix("debug-") else { return nil }
        let cleanKind = (sourceKind ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanHost = (hostID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let isChatGPT = cleanKind == "chatgpt" || cleanHost.lowercased().hasPrefix("chatgpt:")
        if isChatGPT {
            guard isSafeURLPathToken(cleanID) else { return nil }
            if let rawProj = nonEmpty(projectID), isSafeURLPathToken(rawProj) {
                return "https://chatgpt.com/g/\(rawProj)/c/\(cleanID)"
            }
            return "https://chatgpt.com/c/\(cleanID)"
        }
        guard let encodedID = cleanID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            return nil
        }
        if !cleanHost.isEmpty && cleanHost.lowercased() != "local" {
            var comps = URLComponents(string: "codex://threads/\(encodedID)")
            comps?.queryItems = [URLQueryItem(name: "hostId", value: cleanHost)]
            return comps?.string ?? "codex://threads/\(encodedID)"
        }
        return "codex://threads/\(encodedID)"
    }

    /// Read-only lookup in `~/.codex/sqlite/codex.db` (`local_thread_catalog`) to resolve regular ChatGPT
    /// desktop conversations and Codex threads to their exact conversation ID + deep-link URL.
    public static func lookupLocalThreadCatalog(
        hintTitle: String?,
        hintBody: String? = nil,
        nearTsMS: Int64,
        preferChatGPT: Bool? = nil,
        dbPath: String? = nil
    ) -> LocalThreadCatalogMatch? {
        let resolvedPath = dbPath ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/sqlite/codex.db").path
        guard FileManager.default.fileExists(atPath: resolvedPath) else { return nil }

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(resolvedPath, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)

        let sql = """
        SELECT thread_id, host_id, display_title, source_kind, project_id, source_updated_at, source_recency_at
        FROM local_thread_catalog
        WHERE missing_candidate = 0
        ORDER BY source_recency_at DESC, source_updated_at DESC
        LIMIT 120
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }

        let genericHints: Set<String> = ["chatgpt", "codex", "new message", "notification", ""]
        let rawTitle = (hintTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let titleNeedle = genericHints.contains(rawTitle.lowercased()) ? "" : rawTitle.lowercased()
        let rawBody = (hintBody ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let bodyNeedle = rawBody.count >= 6 ? String(rawBody.prefix(64)).lowercased() : ""
        let targetEpochS = Double(nearTsMS) / 1000.0
        let maxTitleMatchAgeS: Double = 7 * 24 * 3600
        let maxRecencyFallbackS: Double = 180

        // Rank: 0 = exact title match, 1 = prefix/contains title match, 2 = body match, 3 = recency fallback (when untitled)
        var best: (rank: Int, kindBonus: Int, deltaS: Double, match: LocalThreadCatalogMatch)?

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idC = sqlite3_column_text(stmt, 0),
                  let hostC = sqlite3_column_text(stmt, 1),
                  let titleC = sqlite3_column_text(stmt, 2),
                  let kindC = sqlite3_column_text(stmt, 3) else { continue }
            let threadID = String(cString: idC).trimmingCharacters(in: .whitespacesAndNewlines)
            let hostID = String(cString: hostC).trimmingCharacters(in: .whitespacesAndNewlines)
            let displayTitle = String(cString: titleC).trimmingCharacters(in: .whitespacesAndNewlines)
            let sourceKind = String(cString: kindC).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let projectID = sqlite3_column_text(stmt, 4).map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
            let rawUpdated = sqlite3_column_double(stmt, 5)
            let rawRecency = sqlite3_column_double(stmt, 6)
            let bestRawTS = max(rawUpdated, rawRecency)
            let updatedS = bestRawTS > 10_000_000_000 ? (bestRawTS / 1000.0) : bestRawTS
            let deltaS = updatedS > 0 ? abs(targetEpochS - updatedS) : Double.greatestFiniteMagnitude

            guard let deepLink = codexThreadDeepLinkURL(
                threadID: threadID,
                hostID: hostID,
                sourceKind: sourceKind,
                projectID: projectID
            ) else { continue }

            let isChatGPT = (sourceKind == "chatgpt" || hostID.lowercased().hasPrefix("chatgpt:"))
            let kindBonus: Int = {
                guard let prefer = preferChatGPT else { return 0 }
                return (isChatGPT == prefer) ? 0 : 1
            }()

            let lowerDisplay = displayTitle.lowercased()
            var candidateRank: Int?
            if !titleNeedle.isEmpty && deltaS <= maxTitleMatchAgeS {
                if lowerDisplay == titleNeedle {
                    candidateRank = 0
                } else if lowerDisplay.count >= 6 && titleNeedle.count >= 6
                    && (lowerDisplay.contains(titleNeedle) || titleNeedle.contains(lowerDisplay)) {
                    candidateRank = 1
                }
            }
            if candidateRank == nil && !bodyNeedle.isEmpty && lowerDisplay.count >= 6 && deltaS <= maxTitleMatchAgeS {
                if bodyNeedle.contains(lowerDisplay) {
                    candidateRank = 2
                }
            }
            if candidateRank == nil && titleNeedle.isEmpty && deltaS <= maxRecencyFallbackS {
                candidateRank = 3
            }

            guard let rank = candidateRank else { continue }
            let match = LocalThreadCatalogMatch(
                threadID: threadID,
                hostID: hostID,
                displayTitle: displayTitle,
                sourceKind: sourceKind,
                projectID: nonEmpty(projectID),
                deepLinkURL: deepLink
            )
            if let cur = best {
                if (rank, kindBonus, deltaS) < (cur.rank, cur.kindBonus, cur.deltaS) {
                    best = (rank, kindBonus, deltaS, match)
                }
            } else {
                best = (rank, kindBonus, deltaS, match)
            }
        }
        return best?.match
    }

    /// Enrich an existing turn asynchronously (e.g. after reading a local session transcript for a desktop notification
    /// or resolving a specific browser conversation URL for a web notification).
    @discardableResult
    public func enrich(
        id: String,
        priorContext: String? = nil,
        lastAnswer: String? = nil,
        transcriptPath: String? = nil,
        transcriptSize: Int64? = nil,
        transcriptMtimeMS: Int64? = nil,
        sessionID: String? = nil,
        windowTitle: String? = nil,
        project: String? = nil,
        cwd: String? = nil,
        sourceURL: String? = nil
    ) -> AgentTurn? {
        guard let existing = itemsByID[id] else { return nil }
        let resolvedSession = !existing.sessionID.isEmpty ? existing.sessionID : (Self.nonEmpty(sessionID) ?? "")
        let genericTitles: Set<String> = [
            "chatgpt", "chatgpt.com", "chat.openai.com",
            "codex", "claude", "claude.ai",
            "antigravity", "gemini", "gemini.google.com",
            existing.hostApp.lowercased()
        ]
        let existingTitleLower = (existing.windowTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let resolvedTitle: String? = (existingTitleLower.isEmpty || genericTitles.contains(existingTitleLower))
            ? (Self.nonEmpty(windowTitle) ?? existing.windowTitle)
            : existing.windowTitle
        let resolvedSourceURL: String? = {
            if let incoming = Self.nonEmpty(sourceURL),
               !Self.isConversationURL(existing.sourceURL) || Self.isConversationURL(incoming) {
                return incoming
            }
            return existing.sourceURL
        }()
        let updated = AgentTurn(
            id: existing.id,
            agent: existing.agent,
            displayAgent: existing.displayAgent,
            surface: existing.surface,
            provider: existing.provider,
            hostApp: existing.hostApp,
            hostBundleID: existing.hostBundleID,
            sourceURL: resolvedSourceURL,
            cwd: Self.nonEmpty(cwd) ?? existing.cwd,
            project: Self.nonEmpty(project) ?? existing.project,
            sessionID: resolvedSession,
            windowTitle: resolvedTitle,
            tty: existing.tty,
            pid: existing.pid,
            tmuxPane: existing.tmuxPane,
            tmuxSocket: existing.tmuxSocket,
            ghosttyWindowID: existing.ghosttyWindowID,
            ghosttyTabID: existing.ghosttyTabID,
            ghosttyTerminalID: existing.ghosttyTerminalID,
            transcriptPath: Self.nonEmpty(transcriptPath) ?? existing.transcriptPath,
            transcriptSize: transcriptSize ?? existing.transcriptSize,
            transcriptMtimeMS: transcriptMtimeMS ?? existing.transcriptMtimeMS,
            priorContext: Self.nonEmpty(priorContext) ?? existing.priorContext,
            lastAnswer: Self.nonEmpty(lastAnswer) ?? existing.lastAnswer,
            priorContextTsMS: existing.priorContextTsMS,
            lastAnswerTsMS: existing.lastAnswerTsMS,
            reason: existing.reason,
            tsMS: existing.tsMS,
            updatedMS: existing.updatedMS
        )
        itemsByID[id] = updated

        // If enriching a desktop notification resolved its true conversation sessionID and another
        // sibling pill in the same desktop app already resolved to the exact same sessionID (e.g., a
        // ChatGPT chat that was renamed between two turns), keep the newer turn and retire the stale duplicate.
        if !resolvedSession.isEmpty && existing.surface == .desktop {
            let hostBundle = (existing.hostBundleID ?? "").lowercased()
            let duplicates = itemsByID.values.filter { other in
                other.id != updated.id
                    && other.surface == .desktop
                    && (other.hostBundleID ?? "").lowercased() == hostBundle
                    && other.sessionID.lowercased() == resolvedSession.lowercased()
            }
            for dup in duplicates {
                if updated.tsMS >= dup.tsMS {
                    if lastJumpedTurnID == dup.id { lastJumpedTurnID = updated.id }
                    itemsByID.removeValue(forKey: dup.id)
                } else {
                    if lastJumpedTurnID == updated.id { lastJumpedTurnID = dup.id }
                    itemsByID.removeValue(forKey: updated.id)
                    return dup
                }
            }
        }
        return updated
    }

    @discardableResult
    public func markResponded(id: String) -> AgentTurn? {
        if lastJumpedTurnID == id { lastJumpedTurnID = nil }
        return itemsByID.removeValue(forKey: id)
    }

    @discardableResult
    public func dismiss(id: String) -> AgentTurn? {
        if lastJumpedTurnID == id { lastJumpedTurnID = nil }
        return itemsByID.removeValue(forKey: id)
    }

    @discardableResult
    public func dismissAll() -> Int {
        let count = itemsByID.count
        itemsByID.removeAll()
        lastJumpedTurnID = nil
        return count
    }

    /// Record which turn the user explicitly jumped to via `↗` WITHOUT clearing it.
    /// Keeps the turn unread if the user just peeks and doesn't reply, while ensuring that
    /// actual typing (>= 3 keys) in that host app clears ONLY this exact turn!
    public func noteJumped(id: String, nowMS: Int64) {
        guard itemsByID[id] != nil else { return }
        lastJumpedTurnID = id
        lastJumpedAtMS = nowMS
    }

    /// Clears any waiting turn whose agent just started or resumed working (`PreInvocation` / `UserPromptSubmit`).
    /// Never clears a turn whose `tsMS` is strictly newer than the working signal (guards against out-of-order files).
    @discardableResult
    public func markWorking(event: AgentStopEvent, nowMS: Int64) -> [AgentTurn] {
        pruneExpired(nowMS: nowMS)
        let exactID = Self.sessionKey(for: event)
        let lowerAgent = event.agent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let sid = event.sessionID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rawTTY = (event.tty ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTTY = (rawTTY.isEmpty || rawTTY == "??" || rawTTY == "?") ? "" : rawTTY.lowercased()
        let pid = event.pid ?? 0
        let hostApp = event.hostApp.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBundle = (event.hostBundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hasExactIdentifier = !sid.isEmpty || !cleanTTY.isEmpty || pid > 1

        // Count how many turns share the same PID so PID-only fallback never wipes sibling sessions on a shared daemon.
        let pidCounts: [Int32: Int] = itemsByID.values.reduce(into: [:]) { acc, t in
            if let p = t.pid, p > 1 { acc[p, default: 0] += 1 }
        }

        var matchingIDs = itemsByID.values.compactMap { turn -> String? in
            // Reject working signals strictly older than the completion (prevents delayed/reordered hooks erasing newer turns).
            if event.tsMS > 0 && turn.tsMS > 0 && event.tsMS < turn.tsMS {
                return nil
            }
            if turn.id == exactID {
                return turn.id
            }
            let sameAgentOrOpenAIPair = lowerAgent.isEmpty
                || turn.agent == lowerAgent
                || ((lowerAgent == "codex" || lowerAgent == "chatgpt") && (turn.agent == "codex" || turn.agent == "chatgpt"))
            guard sameAgentOrOpenAIPair else { return nil }

            // When BOTH the working signal and the waiting turn carry a sessionID, require an exact sessionID match.
            // Never fall through to `pid` or `tty` and wipe an unrelated thread sharing the same app-server daemon!
            if !sid.isEmpty && !turn.sessionID.isEmpty {
                return turn.sessionID.lowercased() == sid ? turn.id : nil
            }
            if !cleanTTY.isEmpty, let turnTTY = turn.tty?.lowercased(), !turnTTY.isEmpty, turnTTY == cleanTTY {
                return turn.id
            }
            if pid > 1, let turnPID = turn.pid, turnPID == pid, (pidCounts[pid] ?? 0) == 1 {
                return turn.id
            }
            return nil
        }

        if matchingIDs.isEmpty && !hasExactIdentifier && !hostApp.isEmpty {
            let hostMatches = itemsByID.values.filter { turn in
                (event.tsMS == 0 || turn.tsMS == 0 || event.tsMS >= turn.tsMS)
                    && (lowerAgent.isEmpty || turn.agent == lowerAgent)
                    && Self.sameHost(appA: turn.hostApp, bundleA: turn.hostBundleID, appB: hostApp, bundleB: cleanBundle.isEmpty ? nil : cleanBundle)
            }
            if hostMatches.count == 1, let sole = hostMatches.first {
                matchingIDs = [sole.id]
            }
        }

        var cleared: [AgentTurn] = []
        for id in matchingIDs {
            if let removed = markResponded(id: id) {
                cleared.append(removed)
            }
        }
        return cleared
    }

    /// Secondary safety net for already-running sessions or autonomous wakeups:
    /// if a waiting turn's `transcriptPath` grew strictly after the post-stop grace period (5s),
    /// the agent is provably writing new steps right now (turn is NOT on the user) -> clear it!
    @discardableResult
    public func pruneActiveTranscripts(
        nowMS: Int64,
        fileInfo: (String) -> (size: Int64, mtimeMS: Int64)?
    ) -> [AgentTurn] {
        pruneExpired(nowMS: nowMS)
        var activeIDs: [String] = []
        for turn in itemsByID.values {
            guard let path = turn.transcriptPath, !path.isEmpty else { continue }
            guard let info = fileInfo(path) else { continue }
            let baselineMtime = max(turn.transcriptMtimeMS ?? 0, turn.tsMS)
            guard info.mtimeMS > baselineMtime + Self.transcriptActivityGraceMS else { continue }
            if let baselineSize = turn.transcriptSize, baselineSize > 0 {
                guard info.size > baselineSize else { continue }
            } else {
                guard info.size > 0, info.mtimeMS > max(turn.tsMS, turn.updatedMS) + Self.transcriptActivityGraceMS else {
                    continue
                }
            }
            activeIDs.append(turn.id)
        }
        var cleared: [AgentTurn] = []
        for id in activeIDs {
            if let removed = markResponded(id: id) {
                cleared.append(removed)
            }
        }
        return cleared
    }

    /// Removes CLI waiting turns whose owning process has exited (e.g. closed terminal tab or dead batch child).
    @discardableResult
    public func pruneDeadProcesses(isAlive: (Int32) -> Bool) -> [AgentTurn] {
        let deadIDs = itemsByID.values.compactMap { turn -> String? in
            guard turn.surface == .cli, let pid = turn.pid, pid > 1 else { return nil }
            return isAlive(pid) ? nil : turn.id
        }
        var cleared: [AgentTurn] = []
        for id in deadIDs {
            if let removed = markResponded(id: id) {
                cleared.append(removed)
            }
        }
        return cleared
    }

    private struct PersistedSnapshot: Codable {
        let version: Int
        let savedAtMS: Int64
        let turns: [AgentTurn]
    }

    /// Atomically persists current waiting turns so ActivityTracker restarts/upgrades never wipe waiting agents.
    @discardableResult
    public func save(to url: URL, excludingIDs: Set<String> = [], nowMS: Int64) -> Bool {
        let persistedTurns = turns.filter { !excludingIDs.contains($0.id) }
        let snap = PersistedSnapshot(version: 1, savedAtMS: nowMS, turns: persistedTurns)
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(snap) else { return false }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let tmp = url.deletingLastPathComponent()
                .appendingPathComponent(".\(url.lastPathComponent).tmp.\(getpid()).\(UUID().uuidString.prefix(8))")
            try data.write(to: tmp, options: [.atomic])
            _ = chmod(tmp.path, 0o600)
            guard rename(tmp.path, url.path) == 0 else {
                try? fm.removeItem(at: tmp)
                return false
            }
            return true
        } catch {
            return false
        }
    }

    /// Restores unexpired waiting turns from disk without clobbering fresher in-memory entries.
    @discardableResult
    public func load(from url: URL, nowMS: Int64) -> Int {
        guard let data = try? Data(contentsOf: url),
              let snap = try? JSONDecoder().decode(PersistedSnapshot.self, from: data) else {
            return 0
        }
        var restored = 0
        for turn in snap.turns {
            guard nowMS - turn.updatedMS <= Self.expiryMS else { continue }
            if let existing = itemsByID[turn.id], existing.updatedMS >= turn.updatedMS {
                continue
            }
            itemsByID[turn.id] = turn
            restored += 1
        }
        pruneExpired(nowMS: nowMS)
        return restored
    }

    @discardableResult
    public func pruneExpired(nowMS: Int64) -> Int {
        let before = itemsByID.count
        itemsByID = itemsByID.filter { nowMS - $0.value.updatedMS <= Self.expiryMS }
        if let jid = lastJumpedTurnID, itemsByID[jid] == nil {
            lastJumpedTurnID = nil
        }
        return before - itemsByID.count
    }

    /// Identifies which waiting turn (if any) the user is currently focused on, so the Focus HUD pills
    /// and Agent Inbox popup can highlight it in real time. Never guesses when multiple panes collide.
    public func focusedTurnID(
        app: String?,
        bundleID: String?,
        windowTitle: String?,
        url: String? = nil,
        activeGhosttyTerminalID: String? = nil
    ) -> String? {
        guard !itemsByID.isEmpty else { return nil }
        let cleanApp = (app ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBundle = (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanApp.isEmpty || !cleanBundle.isEmpty else { return nil }

        let lowerTitle = (WindowContext.strippingLeadingBrailleSpinner(windowTitle) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let lowerURL = (url ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let activeTID = activeGhosttyTerminalID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let sameHostTurns = turns.filter { turn in
            Self.sameHost(appA: turn.hostApp, bundleA: turn.hostBundleID, appB: cleanApp, bundleB: cleanBundle.isEmpty ? nil : cleanBundle)
        }

        // 1. Exact Ghostty terminal ID match (unambiguous across split panes & tabs even in the same folder!)
        if !activeTID.isEmpty && !sameHostTurns.isEmpty {
            if let exact = sameHostTurns.first(where: {
                $0.ghosttyTerminalID?.trimmingCharacters(in: .whitespacesAndNewlines) == activeTID
            }) {
                return exact.id
            }
        }

        // 2. Web turns (focused browser tab matches an AI web client)
        if FocusStateTracker.isBrowser(app: cleanApp, bundleID: cleanBundle.lowercased()) {
            let webMatches = turns.filter { turn in
                turn.surface == .web && Self.matchesWebTurn(turn: turn, lowerURL: lowerURL, lowerTitle: lowerTitle)
            }
            if let first = webMatches.first {
                return first.id
            }
        }

        guard !sameHostTurns.isEmpty else { return nil }

        // 3. Desktop app turns (Claude.app, Codex.app, ChatGPT.app, Antigravity.app)
        let desktopTurns = sameHostTurns.filter {
            $0.surface == .desktop || Self.isSingleWindowHost(app: $0.hostApp, bundleID: $0.hostBundleID)
        }
        if desktopTurns.count == 1, let sole = desktopTurns.first {
            return sole.id
        } else if desktopTurns.count > 1 && !lowerTitle.isEmpty {
            let matched = desktopTurns.filter { Self.matchesSpecificDesktopTitle(turn: $0, focusedTitleLower: lowerTitle) }
            if matched.count == 1, let exact = matched.first {
                return exact.id
            }
        }

        // 4. CLI turns: filter out any turn whose known Ghostty terminal ID proves it's a DIFFERENT pane
        let cliTurns = sameHostTurns.filter {
            $0.surface == .cli && !Self.isSingleWindowHost(app: $0.hostApp, bundleID: $0.hostBundleID)
        }
        let eligibleCLI = cliTurns.filter { turn in
            if !activeTID.isEmpty,
               let turnTID = turn.ghosttyTerminalID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !turnTID.isEmpty,
               turnTID != activeTID {
                return false
            }
            return true
        }
        guard !eligibleCLI.isEmpty else { return nil }

        let matchedByHint = eligibleCLI.filter { turn in
            let titleHint = (turn.windowTitle ?? "").lowercased()
            let projectHint = turn.project.lowercased()
            let ttyHint = (turn.tty ?? "").lowercased()
            return (!titleHint.isEmpty && lowerTitle.contains(titleHint))
                || (!projectHint.isEmpty && lowerTitle.contains(projectHint))
                || (!ttyHint.isEmpty && lowerTitle.contains(ttyHint))
        }
        if matchedByHint.count == 1, let unique = matchedByHint.first {
            return unique.id
        }
        if eligibleCLI.count == 1, let sole = eligibleCLI.first {
            // Only fallback when activeTID wasn't known (non-Ghostty terminal) OR turn has no ghosttyTerminalID
            if activeTID.isEmpty || (sole.ghosttyTerminalID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false) {
                let titleHint = (sole.windowTitle ?? "").lowercased()
                let projectHint = sole.project.lowercased()
                if titleHint.isEmpty && projectHint.isEmpty {
                    return sole.id
                }
            }
        }
        return nil
    }

    /// Mere focus changes never wipe waiting turns (the user may peek without responding).
    /// Clearing happens only on actual user input (`autoClearOnUserActivity`), inline reply, or explicit dismiss.
    @discardableResult
    public func autoClearOnFocus(
        app: String?,
        bundleID: String?,
        url: String?,
        windowTitle: String?,
        nowMS: Int64
    ) -> [AgentTurn] {
        pruneExpired(nowMS: nowMS)
        return []
    }

    /// Clears a waiting turn ONLY when the user actually types >= 3 keys in that exact agent's host pane/app/tab.
    /// Priority:
    /// 1. Exact Ghostty `activeGhosttyTerminalID` match (unambiguous across split panes even in the same folder)
    /// 2. Turn the user explicitly jumped to via `↗` within the last 10m in the same host app/tab
    /// 3. Unambiguous single-thread desktop / browser tab / CLI title match (never bulk-wipes sibling threads/panes!)
    @discardableResult
    public func autoClearOnUserActivity(
        app: String?,
        bundleID: String?,
        windowTitle: String?,
        keysTyped: Int,
        nowMS: Int64,
        url: String? = nil,
        activeGhosttyTerminalID: String? = nil
    ) -> [AgentTurn] {
        pruneExpired(nowMS: nowMS)
        guard keysTyped >= Self.autoClearKeyThreshold else { return [] }
        let cleanApp = (app ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBundle = (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanApp.isEmpty || !cleanBundle.isEmpty else { return [] }

        let lowerTitle = (WindowContext.strippingLeadingBrailleSpinner(windowTitle) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let lowerURL = (url ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let activeTID = activeGhosttyTerminalID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let sameHostTurns = itemsByID.values.filter { turn in
            Self.sameHost(appA: turn.hostApp, bundleA: turn.hostBundleID, appB: cleanApp, bundleB: cleanBundle.isEmpty ? nil : cleanBundle)
        }

        // 1. Exact Ghostty terminal ID match (unambiguous across split panes & tabs even in same cwd!).
        if !activeTID.isEmpty && !sameHostTurns.isEmpty {
            let exactMatches = sameHostTurns.filter {
                $0.ghosttyTerminalID?.trimmingCharacters(in: .whitespacesAndNewlines) == activeTID
            }
            if !exactMatches.isEmpty {
                var cleared: [AgentTurn] = []
                for turn in exactMatches {
                    if let removed = markResponded(id: turn.id) { cleared.append(removed) }
                }
                return cleared
            }
        }

        // 2. Recently jumped turn (`↗`) in this same host app (or matching browser site):
        //    If the user jumped to a specific turn and now types >= 3 keys in that host, clear ONLY that turn.
        //    (If Ghostty reported a different activeTID than the jumped turn's ghosttyTerminalID, do NOT clear it!)
        if let jid = lastJumpedTurnID,
           nowMS >= lastJumpedAtMS,
           (nowMS - lastJumpedAtMS) <= Self.jumpHintWindowMS,
           let jumped = itemsByID[jid] {
            let hostMatches: Bool = {
                if jumped.surface == .web {
                    guard FocusStateTracker.isBrowser(app: cleanApp, bundleID: cleanBundle.lowercased()) else { return false }
                    return Self.matchesWebTurn(turn: jumped, lowerURL: lowerURL, lowerTitle: lowerTitle)
                }
                return Self.sameHost(appA: jumped.hostApp, bundleA: jumped.hostBundleID, appB: cleanApp, bundleB: cleanBundle.isEmpty ? nil : cleanBundle)
            }()
            let ghosttyIDConflicts = !activeTID.isEmpty
                && (jumped.ghosttyTerminalID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                && jumped.ghosttyTerminalID?.trimmingCharacters(in: .whitespacesAndNewlines) != activeTID
            let desktopTitleConflicts: Bool = {
                guard jumped.surface == .desktop, !lowerTitle.isEmpty else { return false }
                return Self.contradictsSpecificDesktopTitle(turn: jumped, focusedTitleLower: lowerTitle)
            }()
            if hostMatches && !ghosttyIDConflicts && !desktopTitleConflicts {
                if let removed = markResponded(id: jumped.id) {
                    return [removed]
                }
            }
        }

        var cleared: [AgentTurn] = []

        // 3. Web turns: clear only unambiguously matched web conversation tabs (never bulk-wipe sibling web chats!).
        if FocusStateTracker.isBrowser(app: cleanApp, bundleID: cleanBundle.lowercased()) {
            let webMatches = itemsByID.values.filter { turn in
                turn.surface == .web && Self.matchesWebTurn(turn: turn, lowerURL: lowerURL, lowerTitle: lowerTitle)
            }
            if webMatches.count == 1, let soleWeb = webMatches.first {
                if let removed = markResponded(id: soleWeb.id) { cleared.append(removed) }
            } else if webMatches.count > 1 {
                let exactPathOrTitle = webMatches.filter { turn in
                    if let src = turn.sourceURL, Self.isConversationURL(src), let path = URL(string: src)?.path.lowercased(), !path.isEmpty {
                        return lowerURL.contains(path)
                    }
                    return Self.matchesSpecificDesktopTitle(turn: turn, focusedTitleLower: lowerTitle)
                }
                if exactPathOrTitle.count == 1, let exact = exactPathOrTitle.first {
                    if let removed = markResponded(id: exact.id) { cleared.append(removed) }
                }
            }
            if !cleared.isEmpty { return cleared }
        }

        guard !sameHostTurns.isEmpty else { return [] }

        // 4. Desktop turns: never bulk-wipe multiple separate threads in the same desktop app,
        //    and never clear a sole remaining thread whose specific title contradicts the focused window!
        let desktopTurns = sameHostTurns.filter {
            $0.surface == .desktop || Self.isSingleWindowHost(app: $0.hostApp, bundleID: $0.hostBundleID)
        }
        if desktopTurns.count == 1, let sole = desktopTurns.first {
            if !Self.contradictsSpecificDesktopTitle(turn: sole, focusedTitleLower: lowerTitle) {
                if let removed = markResponded(id: sole.id) { cleared.append(removed) }
            }
        } else if desktopTurns.count > 1 && !lowerTitle.isEmpty {
            let matched = desktopTurns.filter { Self.matchesSpecificDesktopTitle(turn: $0, focusedTitleLower: lowerTitle) }
            if matched.count == 1, let exact = matched.first {
                if let removed = markResponded(id: exact.id) { cleared.append(removed) }
            }
        }

        // 5. CLI turns: only clear when the window title/project/tty uniquely identifies a single waiting turn
        //    (and never when activeGhosttyTerminalID proves the user is typing in a different Ghostty pane!).
        let cliTurns = sameHostTurns.filter {
            $0.surface == .cli && !Self.isSingleWindowHost(app: $0.hostApp, bundleID: $0.hostBundleID)
        }
        if !cliTurns.isEmpty {
            let eligibleCLI = cliTurns.filter { turn in
                if !activeTID.isEmpty,
                   let turnTID = turn.ghosttyTerminalID?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !turnTID.isEmpty,
                   turnTID != activeTID {
                    return false
                }
                return true
            }
            let matchedByHint = eligibleCLI.filter { turn in
                let titleHint = (turn.windowTitle ?? "").lowercased()
                let projectHint = turn.project.lowercased()
                let ttyHint = (turn.tty ?? "").lowercased()
                return (!titleHint.isEmpty && lowerTitle.contains(titleHint))
                    || (!projectHint.isEmpty && lowerTitle.contains(projectHint))
                    || (!ttyHint.isEmpty && lowerTitle.contains(ttyHint))
            }
            if matchedByHint.count == 1, let unique = matchedByHint.first {
                if let removed = markResponded(id: unique.id) { cleared.append(removed) }
            } else if eligibleCLI.count == 1, let sole = eligibleCLI.first {
                let titleHint = (sole.windowTitle ?? "").lowercased()
                let projectHint = sole.project.lowercased()
                if titleHint.isEmpty && projectHint.isEmpty {
                    if let removed = markResponded(id: sole.id) { cleared.append(removed) }
                }
            }
        }
        return cleared
    }

    private static func matchesWebTurn(turn: AgentTurn, lowerURL: String, lowerTitle: String) -> Bool {
        let turnHost = turn.sourceURL.flatMap { URL(string: $0)?.host?.lowercased() } ?? ""
        let focusedHost = URL(string: lowerURL)?.host?.lowercased() ?? ""
        // If we know the focused browser tab's host and it is a DIFFERENT site (e.g. mail.google.com vs chatgpt.com),
        // NEVER match by title substring (so a Gmail email titled "ChatGPT invoice" cannot wipe ChatGPT Web turns!).
        if !focusedHost.isEmpty && !turnHost.isEmpty {
            let normFocused = focusedHost.hasPrefix("www.") ? String(focusedHost.dropFirst(4)) : focusedHost
            let normTurn = turnHost.hasPrefix("www.") ? String(turnHost.dropFirst(4)) : turnHost
            guard normFocused == normTurn else { return false }
            if let srcURL = turn.sourceURL, isConversationURL(srcURL),
               let turnPath = URL(string: srcURL)?.path.lowercased(), !turnPath.isEmpty {
                let focusedPath = URL(string: lowerURL)?.path.lowercased() ?? ""
                return focusedPath == turnPath || focusedPath.hasPrefix(turnPath + "/")
            }
            return true
        }
        let hostMatch = !turnHost.isEmpty && lowerURL.contains(turnHost)
        let titleMatch = lowerURL.isEmpty && !turn.agent.isEmpty && lowerTitle.contains(turn.agent.lowercased())
        return hostMatch || titleMatch
    }

    private static func specificDesktopTitleKey(windowTitle: String?, hostApp: String, agent: String) -> String? {
        let hint = (WindowContext.strippingLeadingBrailleSpinner(windowTitle) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard hint.count >= 4 else { return nil }
        let genericNames: Set<String> = [
            "chatgpt", "chatgpt.com", "chat.openai.com",
            "codex", "claude", "claude.ai",
            "antigravity", "gemini", "gemini.google.com",
            hostApp.lowercased(), agent.lowercased(),
        ]
        guard !genericNames.contains(hint) else { return nil }
        return hint
    }

    private static func matchesSpecificDesktopTitle(turn: AgentTurn, focusedTitleLower: String) -> Bool {
        guard let hint = specificDesktopTitleKey(
            windowTitle: turn.windowTitle,
            hostApp: turn.hostApp,
            agent: turn.agent
        ) else { return false }
        return focusedTitleLower.contains(hint)
    }

    /// True when BOTH the waiting desktop turn and the currently focused window have specific
    /// non-generic titles and they clearly refer to DIFFERENT conversations (prevents key #4
    /// in ChatGPT conversation A from wiping unrelated waiting conversation B).
    private static func contradictsSpecificDesktopTitle(turn: AgentTurn, focusedTitleLower: String) -> Bool {
        guard let turnHint = specificDesktopTitleKey(
            windowTitle: turn.windowTitle,
            hostApp: turn.hostApp,
            agent: turn.agent
        ) else { return false }
        guard let focusedHint = specificDesktopTitleKey(
            windowTitle: focusedTitleLower,
            hostApp: turn.hostApp,
            agent: turn.agent
        ) else { return false }
        return !focusedHint.contains(turnHint) && !turnHint.contains(focusedHint)
    }

    /// Privacy-safe SQLite metadata payload (`kind=6`, `agent_inbox`). Never logs prompt/reply prose.
    public static func telemetryFields(
        action: String,
        turn: AgentTurn?,
        delivery: String? = nil,
        remainingCount: Int? = nil
    ) -> [String: Any] {
        var payload: [String: Any] = ["action": action]
        if let turn {
            payload["agent"] = turn.agent
            payload["surface"] = turn.surface.rawValue
            payload["provider"] = turn.provider
            payload["host_app"] = turn.hostApp
            if let bid = turn.hostBundleID, !bid.isEmpty { payload["host_bundle_id"] = bid }
            if !turn.project.isEmpty { payload["project"] = turn.project }
            payload["has_context"] = (turn.priorContext?.isEmpty == false)
            payload["has_answer"] = (turn.lastAnswer?.isEmpty == false)
            payload["has_tmux"] = (turn.tmuxPane?.isEmpty == false)
            payload["has_ghostty_id"] = (turn.ghosttyTerminalID?.isEmpty == false)
        }
        if let delivery, !delivery.isEmpty { payload["delivery"] = delivery }
        if let remainingCount { payload["remaining_count"] = remainingCount }
        return ["agent_inbox": payload]
    }

    /// Rich sample turns for local debug screenshot verification (Markdown + timestamps + Ghostty pane ID + CLI & Desktop).
    public static func debugSampleTurns(nowMS: Int64) -> [AgentStopEvent] {
        let richMarkdown = """
        ### Release v1.15.2 Ready
        Routed replies straight to the exact Ghostty split pane via `terminal id` (zero focus steal, zero clipboard clobber) and added date + time on both headers.
        - **Resizable floating panel** anchored beneath the menu-bar icon
        - Click top header to collapse the agent list · click `Ghostty window` to focus it in the background
        - Alfred snippets switched to `TSS ` (seconds) and `TSM ` (milliseconds)
        ```swift
        // Ghostty 1.3.1 exact split-pane dispatch (zero focus steal)
        input text replyText to targetTerm
        send key "enter" to targetTerm
        ```
        Want me to deploy the signed build now?
        """
        return [
            AgentStopEvent(
                agent: "claude",
                hostApp: "Ghostty",
                hostBundleID: "com.mitchellh.ghostty",
                cwd: "/Users/user/Projects/dyad",
                project: "dyad",
                sessionID: "debug-claude-1",
                reason: "stop",
                tsMS: nowMS - 95_000,
                tty: "ttys004",
                windowTitle: "dyad — claude",
                priorContext: "Fix wrong-terminal reply routing in Ghostty splits, make the inbox resizable with a collapsible top bar, and add timestamps.",
                lastAnswer: richMarkdown,
                ghosttyWindowID: "DEBUG-WIN-1",
                ghosttyTabID: "DEBUG-TAB-1",
                ghosttyTerminalID: "DEBUG-TERM-1",
                priorContextTsMS: nowMS - 230_000,
                lastAnswerTsMS: nowMS - 95_000,
                surface: .cli
            ),
            AgentStopEvent(
                agent: "chatgpt",
                hostApp: "ChatGPT",
                hostBundleID: "com.openai.chat",
                cwd: "",
                project: "Enclosure Notes",
                sessionID: "debug-chatgpt-2",
                reason: "notification",
                tsMS: nowMS - 260_000,
                windowTitle: "Thermal Model Notes",
                priorContext: "Compare 0.8mm vs 1.2mm aluminum heatsink thermal headroom at 15W continuous.",
                lastAnswer: "With a **1.2mm heatsink**, peak temperature drops by **4.6°C** under 15W steady load (`43.2°C` vs `47.8°C`).\n- Keeps margin `> 6°C` below derating threshold\n- Adds only `1.9g` total mass",
                priorContextTsMS: nowMS - 410_000,
                lastAnswerTsMS: nowMS - 260_000,
                surface: .desktop
            ),
            AgentStopEvent(
                agent: "antigravity",
                hostApp: "Ghostty",
                hostBundleID: "com.mitchellh.ghostty",
                cwd: "/Users/user/Downloads",
                project: "Downloads",
                sessionID: "debug-agy-3",
                reason: "NO_TOOL_CALL",
                tsMS: nowMS - 540_000,
                tty: "ttys009",
                windowTitle: "dagy",
                priorContext: "Update Alfred unix-timestamp snippets to TSS and TSM with trailing spaces.",
                lastAnswer: "Updated `TSS ` (seconds) and `TSM ` (ms) snippet triggers and reloaded Alfred 5 cleanly.",
                tmuxPane: "%3",
                priorContextTsMS: nowMS - 720_000,
                lastAnswerTsMS: nowMS - 540_000,
                surface: .cli
            ),
        ]
    }

    private static func extractNotificationBody(description: String, appName: String) -> String {
        var text = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !appName.isEmpty {
            let prefix = appName + ", "
            if text.lowercased().hasPrefix(prefix.lowercased()) {
                text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if text.caseInsensitiveCompare(appName) == .orderedSame {
                return ""
            }
        }
        return text
    }

    private static func extractNotificationTitle(body: String, fallback: String) -> String {
        guard !body.isEmpty else { return fallback }
        let firstSegment = body.components(separatedBy: CharacterSet(charactersIn: "\n,")).first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if firstSegment.count >= 3 && firstSegment.count <= 48 {
            return firstSegment
        }
        return fallback
    }

    /// Strip the leading origin domain (`chatgpt.com`, `claude.ai`, `gemini.google.com`) from Chrome web
    /// notification bodies so the real thread title (`"Thermal Model Notes"`) is extracted instead of `"chatgpt.com"`.
    private static func extractWebNotificationTitle(body: String, domain: String, fallback: String) -> String {
        guard !body.isEmpty else { return fallback }
        let segments = body
            .components(separatedBy: CharacterSet(charactersIn: "\n,"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let skipDomains: Set<String> = [domain.lowercased(), "www." + domain.lowercased(), "chat.openai.com", "https://" + domain.lowercased()]
        for seg in segments {
            let lower = seg.lowercased()
            if skipDomains.contains(lower) { continue }
            if lower.hasPrefix(domain.lowercased() + " — ") {
                let after = String(seg.dropFirst(domain.count + 3)).trimmingCharacters(in: .whitespacesAndNewlines)
                if after.count >= 3 && after.count <= 48 { return after }
                continue
            }
            if seg.count >= 3 && seg.count <= 48 {
                return seg
            }
        }
        return fallback
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func sameHost(appA: String, bundleA: String?, appB: String, bundleB: String?) -> Bool {
        let la = appA.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lb = appB.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ba = (bundleA ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let bb = (bundleB ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // ChatGPT.app and Codex.app can both report `com.openai.codex`; require app name match when either is ChatGPT/Codex!
        if (ba == "com.openai.codex" || bb == "com.openai.codex") && !la.isEmpty && !lb.isEmpty {
            if la == "chatgpt" || lb == "chatgpt" || la == "codex" || lb == "codex" {
                return la == lb
            }
        }
        if !ba.isEmpty && !bb.isEmpty {
            return ba == bb
        }
        return !la.isEmpty && la == lb
    }

    private static func isSingleWindowHost(app: String, bundleID: String?) -> Bool {
        let lb = (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !lb.isEmpty {
            return singleWindowAgentBundles.contains(lb) || lb.contains("antigravity")
        }
        return singleWindowAgentApps.contains(app.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}
