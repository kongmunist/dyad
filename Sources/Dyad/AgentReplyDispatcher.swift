import AppKit
import ApplicationServices
import Carbon
import Foundation
import DyadCore

/// Dispatches inline replies from the Menu-Bar Agent Inbox back to the exact target agent session:
///   Priority 1: `tmux send-keys` into `turn.tmuxPane` (zero focus steal!)
///   Priority 2: Ghostty 1.3.1 native AppleScript `input text` + `send key "enter"` to exact `ghosttyTerminalID` (zero focus steal, zero clipboard clobber!)
///   Priority 3: Safe Ghostty AppleScript `cwd` (+ `windowTitle`) match ONLY if unambiguous (exactly 1 terminal);
///               NEVER blindly pastes into an arbitrary Ghostty window — copies to clipboard instead!
///   Priority 4: Non-Ghostty running host window activation + pasteboard-preserving `⌘V` + `Return`
///   Priority 5: Headless CLI `--resume` fallback (`claude` / `codex`) when host window isn't running
final class AgentReplyDispatcher {
    struct DeliveryResult {
        let method: String   // "tmux" | "ghostty_id" | "ghostty_cwd" | "window" | "cli_resume"
        let badge: String    // e.g. "Sent to Ghostty pane ✓"
    }

    enum ReplyError: LocalizedError {
        case emptyReply
        case hostUnavailable(String)
        case dispatchFailed(String)

        var errorDescription: String? {
            switch self {
            case .emptyReply: return "Type a reply first"
            case .hostUnavailable(let msg): return msg
            case .dispatchFailed(let msg): return msg
            }
        }
    }

    private let queue = DispatchQueue(label: "Dyad.agent-reply-dispatch", qos: .userInitiated)

    private static let ghosttySendByIDScript = """
    on run argv
        set tid to item 1 of argv
        set replyText to item 2 of argv
        tell application "Ghostty"
            set matched to (every terminal whose id is tid)
            if (count of matched) is 0 then
                return "NOT_FOUND"
            end if
            set targetTerm to item 1 of matched
            input text replyText to targetTerm
            delay 0.06
            send key "enter" to targetTerm
            return "OK"
        end tell
    end run
    """

    private static let ghosttySendByCwdScript = """
    on run argv
        set targetCwd to item 1 of argv
        set targetTitle to item 2 of argv
        set replyText to item 3 of argv
        tell application "Ghostty"
            set candidates to {}
            repeat with trm in terminals
                set wd to ""
                try
                    set wd to (working directory of trm as text)
                end try
                if wd ends with "/" and (length of wd) > 1 then
                    set wd to text 1 thru -2 of wd
                end if
                if targetCwd is not "" and wd is targetCwd then
                    set end of candidates to trm
                end if
            end repeat
            if (count of candidates) > 1 and targetTitle is not "" then
                set refined to {}
                repeat with trm in candidates
                    set nm to ""
                    try
                        set nm to (name of trm as text)
                    end try
                    if nm contains targetTitle then
                        set end of refined to trm
                    end if
                end repeat
                if (count of refined) > 0 then
                    set candidates to refined
                end if
            end if
            if (count of candidates) is 1 then
                set targetTerm to item 1 of candidates
                input text replyText to targetTerm
                delay 0.06
                send key "enter" to targetTerm
                return "OK"
            else if (count of candidates) is 0 then
                return "NONE"
            else
                return "AMBIGUOUS:" & (count of candidates as text)
            end if
        end tell
    end run
    """

    private static let ghosttyFocusByIDScript = """
    on run argv
        set tid to item 1 of argv
        set tabID to item 2 of argv
        tell application "Ghostty"
            if tabID is not "" then
                repeat with w in windows
                    repeat with t in tabs of w
                        try
                            if (id of t as text) is tabID then
                                select tab t
                                exit repeat
                            end if
                        end try
                    end repeat
                end repeat
            end if
            set matched to (every terminal whose id is tid)
            if (count of matched) is 0 then
                return "NOT_FOUND"
            end if
            focus (item 1 of matched)
            return "OK"
        end tell
    end run
    """

    private static let ghosttyFocusByCwdScript = """
    on run argv
        set targetCwd to item 1 of argv
        set targetTitle to item 2 of argv
        tell application "Ghostty"
            set candidates to {}
            repeat with w in windows
                repeat with t in tabs of w
                    repeat with trm in terminals of t
                        set wd to ""
                        try
                            set wd to (working directory of trm as text)
                        end try
                        if wd ends with "/" and (length of wd) > 1 then
                            set wd to text 1 thru -2 of wd
                        end if
                        if targetCwd is not "" and wd is targetCwd then
                            set end of candidates to {t, trm}
                        end if
                    end repeat
                end repeat
            end repeat
            if (count of candidates) > 1 and targetTitle is not "" then
                set refined to {}
                repeat with pair in candidates
                    set trm to item 2 of pair
                    set nm to ""
                    try
                        set nm to (name of trm as text)
                    end try
                    if nm contains targetTitle then
                        set end of refined to pair
                    end if
                end repeat
                if (count of refined) > 0 then
                    set candidates to refined
                end if
            end if
            if (count of candidates) = 1 then
                set picked to item 1 of candidates
                select tab (item 1 of picked)
                focus (item 2 of picked)
                return "OK"
            end if
            return "NONE"
        end tell
    end run
    """

    private static let chromeFocusTabScript = """
    on run argv
        set targetHost to item 1 of argv
        set targetPath to item 2 of argv
        set titleNeedle to item 3 of argv
        tell application "Google Chrome"
            if not running then return "NOT_RUNNING"
            set titleWin to missing value
            set titleIdx to 0
            set convWin to missing value
            set convIdx to 0
            set fallbackWin to missing value
            set fallbackIdx to 0
            repeat with w in windows
                try
                    set urls to URL of tabs of w
                    set titles to title of tabs of w
                    repeat with idx from 1 to count of urls
                        set u to (item idx of urls as text)
                        set isHostMatch to (u starts with ("https://" & targetHost & "/")) or (u starts with ("https://www." & targetHost & "/")) or (u starts with ("http://" & targetHost & "/")) or (u is ("https://" & targetHost)) or (u is ("https://www." & targetHost))
                        if isHostMatch then
                            if targetPath is not "" and u contains targetPath then
                                set active tab index of w to idx
                                set index of w to 1
                                activate
                                return "OK"
                            end if
                            if targetPath is "" then
                                set nm to ""
                                try
                                    set nm to (item idx of titles as text)
                                end try
                                if titleWin is missing value and titleNeedle is not "" and nm contains titleNeedle then
                                    set titleWin to w
                                    set titleIdx to idx
                                end if
                                if convWin is missing value and (u contains "/c/" or u contains "/chat/" or u contains "/app/" or u contains "/g/") then
                                    set convWin to w
                                    set convIdx to idx
                                end if
                                if fallbackWin is missing value then
                                    set fallbackWin to w
                                    set fallbackIdx to idx
                                end if
                            end if
                        end if
                    end repeat
                end try
            end repeat
            if targetPath is not "" then
                return "NONE"
            end if
            if titleWin is not missing value then
                set active tab index of titleWin to titleIdx
                set index of titleWin to 1
                activate
                return "OK"
            end if
            if convWin is not missing value then
                set active tab index of convWin to convIdx
                set index of convWin to 1
                activate
                return "OK"
            end if
            if fallbackWin is not missing value then
                set active tab index of fallbackWin to fallbackIdx
                set index of fallbackWin to 1
                activate
                return "OK"
            end if
            return "NONE"
        end tell
    end run
    """

    private static func isGhostty(_ turn: AgentTurn) -> Bool {
        let h = turn.hostApp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let b = (turn.hostBundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return h == "ghostty" || b == "com.mitchellh.ghostty"
    }

    private static func isCodexCapableDesktop(_ turn: AgentTurn) -> Bool {
        guard turn.surface == .desktop else { return false }
        let h = turn.hostApp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let b = (turn.hostBundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return b == "com.openai.codex" || h == "chatgpt" || h == "codex"
    }

    private static func normalizedCwd(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// Focus the exact target terminal/tab/window (used by both `↗` and clicking the `"Ghostty window"` pill).
    func focusTarget(turn: AgentTurn, completion: ((Bool) -> Void)? = nil) {
        if turn.surface == .web, let rawURL = turn.sourceURL, let url = URL(string: rawURL) {
            let host = (url.host ?? "").lowercased()
            let targetPath = AgentInboxStore.isConversationURL(rawURL) ? url.path : ""
            let genericTitles: Set<String> = ["chatgpt", "chatgpt.com", "claude", "claude.ai", "gemini", "gemini.google.com", "google chrome", ""]
            let rawTitle = (turn.windowTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let titleNeedle = genericTitles.contains(rawTitle.lowercased()) ? "" : rawTitle
            if !host.isEmpty {
                queue.async {
                    let res = self.runProcess(
                        executable: "/usr/bin/osascript",
                        args: ["-e", Self.chromeFocusTabScript, "--", host, targetPath, titleNeedle],
                        timeout: 2.0
                    )
                    let ok = (res.status == 0 && res.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "OK")
                    var resolvedURL = url
                    if !ok, !AgentInboxStore.isConversationURL(rawURL),
                       let match = AgentSessionEnricher.lookupWebConversation(turn: turn),
                       let better = URL(string: match.url) {
                        resolvedURL = better
                    }
                    DispatchQueue.main.async {
                        if !ok { NSWorkspace.shared.open(resolvedURL) }
                        completion?(true)
                    }
                }
                return
            }
            NSWorkspace.shared.open(url)
            completion?(true)
            return
        }

        if Self.isGhostty(turn) {
            queue.async {
                if let tid = turn.ghosttyTerminalID?.trimmingCharacters(in: .whitespacesAndNewlines), !tid.isEmpty {
                    let tabID = turn.ghosttyTabID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let res = self.runProcess(
                        executable: "/usr/bin/osascript",
                        args: ["-e", Self.ghosttyFocusByIDScript, "--", tid, tabID],
                        timeout: 2.0
                    )
                    if res.status == 0 && res.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "OK" {
                        DispatchQueue.main.async { completion?(true) }
                        return
                    }
                }
                let cwd = Self.normalizedCwd(turn.cwd)
                let title = turn.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !cwd.isEmpty {
                    let res = self.runProcess(
                        executable: "/usr/bin/osascript",
                        args: ["-e", Self.ghosttyFocusByCwdScript, "--", cwd, title],
                        timeout: 2.0
                    )
                    if res.status == 0 && res.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "OK" {
                        DispatchQueue.main.async { completion?(true) }
                        return
                    }
                }
                DispatchQueue.main.async {
                    self.activateNonGhosttyApp(turn: turn)
                    completion?(true)
                }
            }
            return
        }

        activateNonGhosttyApp(turn: turn)
        completion?(true)
    }

    func jumpToWindow(turn: AgentTurn) {
        focusTarget(turn: turn, completion: nil)
    }

    /// Lightweight query for Ghostty's currently focused split-pane terminal ID so typing in
    /// one pane auto-clears ONLY that exact pane's inbox entry (never sibling panes in the same folder).
    func queryFocusedGhosttyTerminalID(completion: @escaping (String?) -> Void) {
        queue.async {
            let script = """
            tell application "Ghostty"
                try
                    return (id of focused terminal of selected tab of front window as text)
                on error
                    return ""
                end try
            end tell
            """
            let res = self.runProcess(executable: "/usr/bin/osascript", args: ["-e", script], timeout: 1.0)
            let tid = res.status == 0 ? res.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : ""
            DispatchQueue.main.async {
                completion(tid.isEmpty ? nil : tid)
            }
        }
    }

    /// Resolve the exact deep-link URL for a ChatGPT/Codex desktop turn so clicking a pill jumps
    /// straight into the specific chat (`https://chatgpt.com/c/<id>` or `/g/<project>/c/<id>` for cloud
    /// ChatGPT chats, `codex://threads/<id>` for Codex threads) instead of opening generic ChatGPT.
    private static func resolveCodexDesktopDeepLink(for turn: AgentTurn) -> URL? {
        // 1. Already enriched with a specific conversation URL (e.g. https://chatgpt.com/c/... or /g/.../c/...)
        if let rawURL = turn.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           AgentInboxStore.isConversationURL(rawURL),
           let parsed = URL(string: rawURL),
           let host = parsed.host?.lowercased(),
           (host == "chatgpt.com" || host == "chat.openai.com") {
            return parsed
        }
        let isChatGPTAgent = turn.agent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "chatgpt"

        // 2. Unified ChatGPT/Codex catalog (`~/.codex/sqlite/codex.db` -> `local_thread_catalog`)
        if let catalog = AgentInboxStore.lookupLocalThreadCatalog(
            hintTitle: turn.windowTitle,
            hintBody: turn.lastAnswer,
            nearTsMS: turn.tsMS,
            preferChatGPT: isChatGPTAgent
        ), let url = URL(string: catalog.deepLinkURL) {
            return url
        }

        // 3. Stored sessionID (if already populated)
        let storedID = turn.sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !storedID.isEmpty, !storedID.hasPrefix("debug-") {
            if let deep = AgentInboxStore.codexThreadDeepLinkURL(
                threadID: storedID,
                sourceKind: isChatGPTAgent ? "chatgpt" : "vscode"
            ), let url = URL(string: deep) {
                return url
            }
        }

        // 4. Local Codex SQLite (`~/.codex/state_5.sqlite`)
        if let resolved = AgentSessionEnricher.lookupCodexThread(
            hintTitle: turn.windowTitle,
            hintBody: turn.lastAnswer,
            nearTsMS: turn.tsMS,
            desktopOnly: turn.surface == .desktop
        ), let deep = AgentInboxStore.codexThreadDeepLinkURL(threadID: resolved.id, sourceKind: "vscode"),
           let url = URL(string: deep) {
            return url
        }

        // 5. Fallback for ChatGPT desktop chats not yet synced into `codex.db`: Chrome history cache
        if isChatGPTAgent {
            let generic: Set<String> = ["chatgpt", "codex", "new message", "notification", ""]
            let rawTitle = (turn.windowTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let needle = generic.contains(rawTitle.lowercased()) ? "" : rawTitle.lowercased()
            if let hist = AgentSessionEnricher.lookupChromeHistoryConversation(
                host: "chatgpt.com",
                titleNeedle: needle,
                nearTsMS: turn.tsMS
            ), let url = URL(string: hist.url) {
                return url
            }
        }
        return nil
    }

    private func activateNonGhosttyApp(turn: AgentTurn) {
        let matched = findRunningApp(hostApp: turn.hostApp, bundleID: turn.hostBundleID)
        let appURL: URL? = matched?.bundleURL
            ?? turn.hostBundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }

        // ChatGPT.app / Codex.app (`com.openai.codex`) natively route:
        // - Cloud ChatGPT conversations via `https://chatgpt.com/c/<id>` or `https://chatgpt.com/g/<proj>/c/<id>`
        //   (handled directly by ChatGPT.app's `open-url` `chatGptConversation` handler)
        // - Local/remote Codex threads via `codex://threads/<id>` (optional `?hostId=...`)
        if Self.isCodexCapableDesktop(turn), let appURL {
            let resolvedDeepLink: URL? = Self.resolveCodexDesktopDeepLink(for: turn)
            if let deepLink = resolvedDeepLink {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                NSWorkspace.shared.open([deepLink], withApplicationAt: appURL, configuration: cfg)
                return
            }
        }

        guard let app = matched else {
            if let appURL {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                NSWorkspace.shared.openApplication(at: appURL, configuration: cfg)
            }
            return
        }
        let pid = app.processIdentifier
        let genericDesktopTitles: Set<String> = ["chatgpt", "codex", "claude", "antigravity", "gemini", turn.hostApp.lowercased()]
        let cleanTitle = (turn.windowTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hint: String? = {
            if turn.surface == .cli {
                return (!cleanTitle.isEmpty ? cleanTitle : nil) ?? (!turn.project.isEmpty ? turn.project : nil)
            }
            return (!cleanTitle.isEmpty && !genericDesktopTitles.contains(cleanTitle.lowercased())) ? cleanTitle : nil
        }()

        if let appURL = app.bundleURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, _ in
                DispatchQueue.main.async {
                    if let hint { Self.raiseMatchingWindow(pid: pid, hint: hint) }
                }
            }
        }
        if let hint {
            Self.raiseMatchingWindow(pid: pid, hint: hint)
        }
        app.activate(options: [.activateIgnoringOtherApps])
    }

    func dispatch(
        reply: String,
        to turn: AgentTurn,
        completion: @escaping (Result<DeliveryResult, ReplyError>) -> Void
    ) {
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            completion(.failure(.emptyReply))
            return
        }

        queue.async {
            // Priority 1: tmux pane delivery (zero focus steal!)
            if let pane = turn.tmuxPane?.trimmingCharacters(in: .whitespacesAndNewlines), !pane.isEmpty {
                if self.sendViaTmux(pane: pane, tmuxSocketEnv: turn.tmuxSocket, text: trimmed) {
                    DispatchQueue.main.async {
                        completion(.success(DeliveryResult(method: "tmux", badge: "Sent via tmux \(pane) ✓")))
                    }
                    return
                }
            }

            // Priority 2 & 3: Ghostty 1.3.1 exact AppleScript terminal delivery (NEVER blindly pastes into wrong split!)
            if Self.isGhostty(turn) {
                if let tid = turn.ghosttyTerminalID?.trimmingCharacters(in: .whitespacesAndNewlines), !tid.isEmpty {
                    let res = self.runProcess(
                        executable: "/usr/bin/osascript",
                        args: ["-e", Self.ghosttySendByIDScript, "--", tid, trimmed],
                        timeout: 3.0
                    )
                    if res.status == 0 && res.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "OK" {
                        DispatchQueue.main.async {
                            completion(.success(DeliveryResult(method: "ghostty_id", badge: "Sent to Ghostty pane ✓")))
                        }
                        return
                    }
                }

                // Safe fallback when ghosttyTerminalID is missing/stale: match ONLY if unambiguous (exactly 1 pane).
                let cwd = Self.normalizedCwd(turn.cwd)
                let title = turn.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let cwdRes = self.runProcess(
                    executable: "/usr/bin/osascript",
                    args: ["-e", Self.ghosttySendByCwdScript, "--", cwd, title, trimmed],
                    timeout: 3.0
                )
                let outcome = cwdRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                if cwdRes.status == 0 && outcome == "OK" {
                    DispatchQueue.main.async {
                        completion(.success(DeliveryResult(method: "ghostty_cwd", badge: "Sent to Ghostty pane ✓")))
                    }
                    return
                }

                // If pane is completely gone, try headless CLI resume; if ambiguous, NEVER guess — copy to clipboard!
                if outcome.hasPrefix("AMBIGUOUS") {
                    DispatchQueue.main.async {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(trimmed, forType: .string)
                        completion(.failure(.dispatchFailed("Multiple Ghostty panes match — reply copied; click target")))
                    }
                    return
                }
                if let resumed = self.sendViaHeadlessCLI(turn: turn, text: trimmed) {
                    DispatchQueue.main.async { completion(.success(resumed)) }
                    return
                }
                DispatchQueue.main.async {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(trimmed, forType: .string)
                    completion(.failure(.dispatchFailed("Ghostty pane not matched — reply copied; click target")))
                }
                return
            }

            // Priority 4: Non-Ghostty running host window (Desktop apps, Web browser, other terminals)
            DispatchQueue.main.async {
                if turn.surface == .web {
                    self.focusTarget(turn: turn) { _ in
                        if let app = self.findRunningApp(hostApp: turn.hostApp, bundleID: turn.hostBundleID) {
                            self.sendViaHostWindow(app: app, turn: turn, text: trimmed, completion: completion)
                        } else {
                            completion(.failure(.hostUnavailable("\(turn.hostApp) is not running")))
                        }
                    }
                    return
                }
                if let app = self.findRunningApp(hostApp: turn.hostApp, bundleID: turn.hostBundleID) {
                    self.sendViaHostWindow(app: app, turn: turn, text: trimmed, completion: completion)
                    return
                }

                // Priority 5: Headless CLI resume fallback if window isn't running
                self.queue.async {
                    if let resumed = self.sendViaHeadlessCLI(turn: turn, text: trimmed) {
                        DispatchQueue.main.async { completion(.success(resumed)) }
                    } else {
                        DispatchQueue.main.async {
                            completion(.failure(.hostUnavailable("\(turn.hostApp) is not running")))
                        }
                    }
                }
            }
        }
    }

    // MARK: - Priority 1: tmux

    private static func tmuxExecutable() -> String? {
        for path in ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"] {
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    private static func socketPath(from tmuxEnv: String?) -> String? {
        guard let raw = tmuxEnv?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let first = raw.split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
        return first.isEmpty ? nil : first
    }

    private func sendViaTmux(pane: String, tmuxSocketEnv: String?, text: String) -> Bool {
        guard let tmux = Self.tmuxExecutable() else { return false }
        var baseArgs: [String] = []
        if let sock = Self.socketPath(from: tmuxSocketEnv) {
            baseArgs += ["-S", sock]
        }

        let listOut = runProcess(executable: tmux, args: baseArgs + ["list-panes", "-a", "-F", "#{pane_id}"], timeout: 2.0)
        guard listOut.status == 0 else { return false }
        let panes = Set(listOut.stdout.split(whereSeparator: \.isNewline).map { String($0).trimmingCharacters(in: .whitespaces) })
        guard panes.contains(pane) else { return false }

        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if normalized.contains("\n") {
            let bufName = "dyad_inbox_\(getpid())"
            let setRes = runProcess(executable: tmux, args: baseArgs + ["set-buffer", "-b", bufName, "--", normalized], timeout: 2.0)
            guard setRes.status == 0 else { return false }
            let pasteRes = runProcess(executable: tmux, args: baseArgs + ["paste-buffer", "-p", "-b", bufName, "-d", "-t", pane], timeout: 2.0)
            guard pasteRes.status == 0 else { return false }
        } else {
            let sendRes = runProcess(executable: tmux, args: baseArgs + ["send-keys", "-t", pane, "-l", "--", normalized], timeout: 2.0)
            guard sendRes.status == 0 else { return false }
        }

        usleep(35_000)
        let enterRes = runProcess(executable: tmux, args: baseArgs + ["send-keys", "-t", pane, "Enter"], timeout: 2.0)
        return enterRes.status == 0
    }

    // MARK: - Priority 4: AX window raise + pasteboard-preserving Cmd+V + Return

    private func sendViaHostWindow(
        app: NSRunningApplication,
        turn: AgentTurn,
        text: String,
        completion: @escaping (Result<DeliveryResult, ReplyError>) -> Void
    ) {
        let pb = NSPasteboard.general
        let savedSnapshot = Self.snapshotPasteboard(pb)

        let pid = app.processIdentifier
        let hint = (turn.surface == .cli)
            ? ((turn.windowTitle?.isEmpty == false ? turn.windowTitle : nil) ?? (!turn.project.isEmpty ? turn.project : nil))
            : nil
        if let hint {
            Self.raiseMatchingWindow(pid: pid, hint: hint)
        }
        app.activate(options: [.activateIgnoringOtherApps])

        pb.clearContents()
        pb.setString(text, forType: .string)
        let ourChangeCount = pb.changeCount

        let appName = app.localizedName ?? turn.hostApp
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            if let hint { Self.raiseMatchingWindow(pid: pid, hint: hint) }
            SyntheticKeyboard.postKey(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                SyntheticKeyboard.postKey(keyCode: CGKeyCode(kVK_Return), flags: [])
                completion(.success(DeliveryResult(method: "window", badge: "Sent to \(appName) ✓")))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) {
                    if pb.changeCount == ourChangeCount {
                        Self.restorePasteboard(pb, snapshot: savedSnapshot)
                    }
                }
            }
        }
    }

    // MARK: - Priority 5: Headless CLI resume fallback

    private func sendViaHeadlessCLI(turn: AgentTurn, text: String) -> DeliveryResult? {
        let sid = turn.sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let agent = turn.agent.lowercased()

        let executable: String
        let args: [String]
        if agent == "claude" {
            executable = "\(home)/.local/bin/claude"
            args = ["--resume", sid, "-p", text]
        } else if agent == "codex" {
            executable = "\(home)/.local/bin/codex"
            args = ["exec", "resume", sid, text]
        } else {
            return nil
        }
        guard FileManager.default.isExecutableFile(atPath: executable) else { return nil }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        if !turn.cwd.isEmpty, FileManager.default.fileExists(atPath: turn.cwd) {
            proc.currentDirectoryURL = URL(fileURLWithPath: turn.cwd)
        }
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            return DeliveryResult(method: "cli_resume", badge: "Sent via \(agent) --resume ✓")
        } catch {
            return nil
        }
    }

    // MARK: - Helpers

    func findRunningApp(hostApp: String, bundleID: String?) -> NSRunningApplication? {
        let running = NSWorkspace.shared.runningApplications
        // ChatGPT.app and Codex.app can share bundleID `com.openai.codex`; prefer exact localizedName match first!
        if let bid = bundleID, !bid.isEmpty {
            if let exact = running.first(where: { $0.bundleIdentifier == bid && $0.localizedName?.caseInsensitiveCompare(hostApp) == .orderedSame }) {
                return exact
            }
        }
        if let byName = running.first(where: { $0.localizedName?.caseInsensitiveCompare(hostApp) == .orderedSame }) {
            return byName
        }
        // Never fall back to bundle-only match for shared `com.openai.codex` when a specific sibling app name was requested!
        if let bid = bundleID, !bid.isEmpty {
            let lb = bid.lowercased()
            let lh = hostApp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lb == "com.openai.codex" && (lh == "chatgpt" || lh == "codex") {
                return nil
            }
            return running.first(where: { $0.bundleIdentifier == bid })
        }
        return nil
    }

    static func raiseMatchingWindow(pid: pid_t, hint: String) {
        guard AXIsProcessTrusted() else { return }
        let needle = hint.lowercased()
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else {
            return
        }
        for win in windows {
            var titleRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success,
                  let title = titleRef as? String else {
                continue
            }
            if title.lowercased().contains(needle) {
                AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                return
            }
        }
    }

    private func runProcess(executable: String, args: [String], timeout: TimeInterval) -> (status: Int32, stdout: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return (-1, "")
        }
        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning && Date() < deadline {
            usleep(10_000)
        }
        if proc.isRunning {
            proc.terminate()
            return (-1, "")
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        return (proc.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    static func snapshotPasteboard(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        guard let items = pb.pasteboardItems else { return [] }
        return items.compactMap { item in
            var map: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    map[type] = data
                }
            }
            return map.isEmpty ? nil : map
        }
    }

    static func restorePasteboard(_ pb: NSPasteboard, snapshot: [[NSPasteboard.PasteboardType: Data]]) {
        pb.clearContents()
        guard !snapshot.isEmpty else { return }
        let restoredItems: [NSPasteboardItem] = snapshot.map { map in
            let item = NSPasteboardItem()
            for (type, data) in map {
                item.setData(data, forType: type)
            }
            return item
        }
        pb.writeObjects(restoredItems)
    }
}

/// Shared helper for posting clean CGEvent key presses and launching Alfred queries off the main thread.
enum SyntheticKeyboard {
    static func postKey(keyCode: CGKeyCode, flags: CGEventFlags = []) {
        let src = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else {
            return
        }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    static func sendBackspaces(_ count: Int) {
        guard count > 0 else { return }
        for _ in 0..<count {
            postKey(keyCode: CGKeyCode(kVK_Delete), flags: [])
        }
    }
}

enum AlfredLauncher {
    private static let queue = DispatchQueue(label: "Dyad.alfred-launcher", qos: .userInitiated)

    static func open(query: String) {
        queue.async {
            let escaped = query
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let script = "tell application id \"com.runningwithcrayons.Alfred\" to search \"\(escaped)\""
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", script]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
        }
    }
}
