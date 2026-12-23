import Foundation
import SQLite3
import DyadCore

/// Lightweight, bounded, background-only local session enricher for desktop client notifications.
/// Inspects only files modified within the last 120 seconds (tail-reading <= 64 KB) to hydrate
/// `priorContext`, full `lastAnswer`, and Codex/ChatGPT `sessionID` + `threadTitle` for deep-linking.
final class AgentSessionEnricher {
    private let queue = DispatchQueue(label: "Dyad.agent-session-enricher", qos: .utility)
    private static let recentWindowSeconds: TimeInterval = 180
    private static let maxTailBytes = 64 * 1024

    struct Enrichment {
        let priorContext: String?
        let lastAnswer: String?
        let transcriptPath: String?
        let sessionID: String?
        let threadTitle: String?
        let sourceURL: String?

        init(
            priorContext: String? = nil,
            lastAnswer: String? = nil,
            transcriptPath: String? = nil,
            sessionID: String? = nil,
            threadTitle: String? = nil,
            sourceURL: String? = nil
        ) {
            self.priorContext = priorContext
            self.lastAnswer = lastAnswer
            self.transcriptPath = transcriptPath
            self.sessionID = sessionID
            self.threadTitle = threadTitle
            self.sourceURL = sourceURL
        }
    }

    struct CodexThreadMatch {
        let id: String
        let name: String?
        let rolloutPath: String?
        let cwd: String?
    }

    func enrichAsync(for turn: AgentTurn, completion: @escaping (Enrichment?) -> Void) {
        // Only try local transcript enrichment for providers that write local session JSONL/SQLite files.
        let agent = turn.agent.lowercased()
        let provider = turn.provider.lowercased()
        guard provider == "openai" || provider == "anthropic" || provider == "google" else {
            completion(nil)
            return
        }
        queue.async {
            let result = Self.lookupRecentTranscript(turn: turn, agent: agent, provider: provider)
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Fast read-only lookup in `~/.codex/state_5.sqlite` to resolve the exact Codex/ChatGPT thread UUID
    /// for deep-linking via `codex://threads/<id>`. Requires recency so stale threads (e.g. days old)
    /// or unrelated CLI sessions are never misattached to a desktop notification.
    static func lookupCodexThread(
        hintTitle: String?,
        hintBody: String?,
        nearTsMS: Int64,
        desktopOnly: Bool = false,
        dbPath: String? = nil
    ) -> CodexThreadMatch? {
        let resolvedPath = dbPath ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/state_5.sqlite").path
        guard FileManager.default.fileExists(atPath: resolvedPath) else { return nil }

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(resolvedPath, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)

        // Only match user-initiated interactive Codex/ChatGPT threads — never `codex exec` batch runs or subagents.
        let sourceFilter = desktopOnly ? "COALESCE(source, '') = 'vscode'" : "COALESCE(source, 'cli') IN ('cli', 'vscode')"
        let sql = """
        SELECT id, name, title, rollout_path, cwd, updated_at
        FROM threads
        WHERE archived = 0
          AND COALESCE(thread_source, 'user') = 'user'
          AND \(sourceFilter)
          AND LOWER(COALESCE(originator, '')) NOT IN ('codex_exec', 'codex-exec')
          AND COALESCE(attached_thread_parent_id, '') = ''
        ORDER BY updated_at DESC
        LIMIT 30
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }

        let genericHints: Set<String> = ["chatgpt", "codex", "new message", "notification", ""]
        let rawTitle = (hintTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let titleNeedle = genericHints.contains(rawTitle.lowercased()) ? "" : rawTitle.lowercased()
        let rawBody = (hintBody ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let bodyNeedle = rawBody.count >= 6 ? String(rawBody.prefix(48)).lowercased() : ""
        let targetEpochS = Double(nearTsMS) / 1000.0
        let maxTitleMatchAgeS: Double = 6 * 3600

        var recentCandidate: (match: CodexThreadMatch, deltaS: Double)?
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idC = sqlite3_column_text(stmt, 0) else { continue }
            let tid = String(cString: idC)
            let name = sqlite3_column_text(stmt, 1).map { String(cString: $0) }?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = sqlite3_column_text(stmt, 2).map { String(cString: $0) }?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rollout = sqlite3_column_text(stmt, 3).map { String(cString: $0) }?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cwd = sqlite3_column_text(stmt, 4).map { String(cString: $0) }?.trimmingCharacters(in: .whitespacesAndNewlines)
            let updatedS = sqlite3_column_double(stmt, 5)
            let delta = abs(targetEpochS - updatedS)
            let match = CodexThreadMatch(
                id: tid,
                name: (name?.isEmpty == false) ? name : nil,
                rolloutPath: (rollout?.isEmpty == false) ? rollout : nil,
                cwd: (cwd?.isEmpty == false) ? cwd : nil
            )

            let lowerName = (name ?? "").lowercased()
            let lowerTitle = (title ?? "").lowercased()
            if delta <= maxTitleMatchAgeS {
                if !titleNeedle.isEmpty && (
                    (!lowerName.isEmpty && (lowerName.contains(titleNeedle) || titleNeedle.contains(lowerName)))
                    || (!lowerTitle.isEmpty && lowerTitle.contains(titleNeedle))
                ) {
                    return match
                }
                if !bodyNeedle.isEmpty && !lowerName.isEmpty && bodyNeedle.contains(lowerName) {
                    return match
                }
            }
            // Only fall back to recency when the notification carried NO specific thread title.
            if titleNeedle.isEmpty && delta <= recentWindowSeconds {
                if recentCandidate == nil || delta < recentCandidate!.deltaS {
                    recentCandidate = (match, delta)
                }
            }
        }
        return recentCandidate?.match
    }

    /// Resolve the actual conversation URL (e.g. `https://chatgpt.com/c/<id>`, `https://claude.ai/chat/<id>`,
    /// `https://gemini.google.com/app/<id>`) for a web notification turn by checking live Chrome tabs first,
    /// then falling back to ActivityTracker's synced `chrome_history.sqlite`.
    static func lookupWebConversation(turn: AgentTurn) -> (url: String, title: String?)? {
        guard turn.surface == .web,
              let raw = turn.sourceURL,
              let host = URL(string: raw)?.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        let genericHints: Set<String> = [
            "chatgpt", "chatgpt.com", "claude", "claude.ai", "gemini", "gemini.google.com",
            "google chrome", "new message", "notification", ""
        ]
        let rawTitle = (turn.windowTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let titleNeedle = genericHints.contains(rawTitle.lowercased()) ? "" : rawTitle.lowercased()

        // 1. Check live open Chrome tabs (bulk per-window fetch, ~0.1s)
        if let tabMatch = lookupOpenChromeConversationTab(host: host, titleNeedle: titleNeedle) {
            return tabMatch
        }

        // 2. Fall back to ActivityTracker's synced `browser/chrome_history.sqlite`
        return lookupChromeHistoryConversation(host: host, titleNeedle: titleNeedle, nearTsMS: turn.tsMS)
    }

    private static func lookupOpenChromeConversationTab(host: String, titleNeedle: String) -> (url: String, title: String?)? {
        let script = """
        on run argv
            set targetHost to item 1 of argv
            tell application "Google Chrome"
                if not running then return ""
                set out to ""
                repeat with w in windows
                    try
                        set urls to URL of tabs of w
                        set titles to title of tabs of w
                        repeat with i from 1 to count of urls
                            set u to (item i of urls as text)
                            if u contains targetHost then
                                set t to ""
                                try
                                    set t to (item i of titles as text)
                                end try
                                set out to out & u & tab & t & linefeed
                            end if
                        end repeat
                    end try
                end repeat
                return out
            end tell
        end run
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script, "--", host]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return nil
        }
        let deadline = Date().addingTimeInterval(1.2)
        while proc.isRunning && Date() < deadline {
            usleep(10_000)
        }
        if proc.isRunning {
            proc.terminate()
            return nil
        }
        guard proc.terminationStatus == 0 else { return nil }
        let raw = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        var titleAndConv: (String, String?)?
        var anyConv: (String, String?)?
        for line in raw.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            let url = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            let title = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
            guard AgentInboxStore.isConversationURL(url) else { continue }
            let cleanTitle = title.isEmpty ? nil : title
            if !titleNeedle.isEmpty && title.lowercased().contains(titleNeedle) {
                titleAndConv = (url, cleanTitle)
                break
            }
            if anyConv == nil {
                anyConv = (url, cleanTitle)
            }
        }
        return titleAndConv ?? anyConv
    }

    static func lookupChromeHistoryConversation(host: String, titleNeedle: String, nearTsMS: Int64) -> (url: String, title: String?)? {
        let appSupport = DyadPaths.dataDirectory()
            .appendingPathComponent("devices", isDirectory: true)
        guard let deviceDirs = try? FileManager.default.contentsOfDirectory(at: appSupport, includingPropertiesForKeys: nil) else {
            return nil
        }
        let historyPaths = deviceDirs
            .map { $0.appendingPathComponent("browser/chrome_history.sqlite").path }
            .filter { FileManager.default.fileExists(atPath: $0) }
        guard let dbPath = historyPaths.first else { return nil }

        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)

        let sql = """
        SELECT url, title, visit_time_ms
        FROM chrome_visits
        WHERE domain = ? AND visit_time_ms >= ?
        ORDER BY visit_time_ms DESC
        LIMIT 80
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }

        let cutoff24h = nearTsMS - (24 * 60 * 60 * 1000)
        sqlite3_bind_text(stmt, 1, (host as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_int64(stmt, 2, cutoff24h)

        var recentAnyConv: (url: String, title: String?)?
        let recentCutoff30m = nearTsMS - (30 * 60 * 1000)
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let urlC = sqlite3_column_text(stmt, 0) else { continue }
            let url = String(cString: urlC)
            guard AgentInboxStore.isConversationURL(url) else { continue }
            let title = sqlite3_column_text(stmt, 1).map { String(cString: $0) }?.trimmingCharacters(in: .whitespacesAndNewlines)
            let visitMS = sqlite3_column_int64(stmt, 2)
            let cleanTitle = (title?.isEmpty == false) ? title : nil
            if !titleNeedle.isEmpty, let lowerT = cleanTitle?.lowercased(),
               (lowerT.contains(titleNeedle) || titleNeedle.contains(lowerT)) {
                return (url, cleanTitle)
            }
            if recentAnyConv == nil && visitMS >= recentCutoff30m {
                recentAnyConv = (url, cleanTitle)
            }
        }
        return recentAnyConv
    }

    private static func lookupRecentTranscript(turn: AgentTurn, agent: String, provider: String) -> Enrichment? {
        if turn.surface == .web {
            guard let match = lookupWebConversation(turn: turn) else { return nil }
            return Enrichment(threadTitle: match.title, sourceURL: match.url)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let now = Date()

        if provider == "anthropic" || agent == "claude" {
            let root = home.appendingPathComponent(".claude/projects", isDirectory: true)
            guard let file = newestJSONL(under: root, maxDepth: 2, modifiedWithin: recentWindowSeconds, now: now) else { return nil }
            return parseClaudeTail(file)
        }
        if provider == "openai" || agent == "codex" || agent == "chatgpt" {
            let desktopOnly = (turn.surface == .desktop)
            // Priority 1 for ChatGPT desktop chats: check unified `~/.codex/sqlite/codex.db`
            // (`local_thread_catalog`), which indexes regular cloud ChatGPT conversations (`source_kind = 'chatgpt'`)
            // that are absent from `~/.codex/state_5.sqlite`.
            if agent == "chatgpt",
               let catalogMatch = AgentInboxStore.lookupLocalThreadCatalog(
                   hintTitle: turn.windowTitle,
                   hintBody: turn.lastAnswer,
                   nearTsMS: turn.tsMS,
                   preferChatGPT: true
               ) {
                if catalogMatch.sourceKind == "chatgpt" {
                    return Enrichment(
                        sessionID: catalogMatch.threadID,
                        threadTitle: catalogMatch.displayTitle,
                        sourceURL: catalogMatch.deepLinkURL
                    )
                }
            }

            if let match = lookupCodexThread(hintTitle: turn.windowTitle, hintBody: turn.lastAnswer, nearTsMS: turn.tsMS, desktopOnly: desktopOnly) {
                if let rpath = match.rolloutPath, FileManager.default.fileExists(atPath: rpath),
                   let parsed = parseCodexTail(URL(fileURLWithPath: rpath)) {
                    return Enrichment(
                        priorContext: parsed.priorContext,
                        lastAnswer: parsed.lastAnswer,
                        transcriptPath: rpath,
                        sessionID: match.id,
                        threadTitle: match.name
                    )
                }
                return Enrichment(
                    priorContext: nil,
                    lastAnswer: nil,
                    transcriptPath: match.rolloutPath,
                    sessionID: match.id,
                    threadTitle: match.name
                )
            }

            // Secondary fallback: check `~/.codex/sqlite/codex.db` for any matching desktop thread,
            // then `chrome_history.sqlite` for ChatGPT conversation URLs if catalog hasn't synced yet.
            if let catalogMatch = AgentInboxStore.lookupLocalThreadCatalog(
                hintTitle: turn.windowTitle,
                hintBody: turn.lastAnswer,
                nearTsMS: turn.tsMS,
                preferChatGPT: (agent == "chatgpt")
            ) {
                return Enrichment(
                    sessionID: catalogMatch.threadID,
                    threadTitle: catalogMatch.displayTitle,
                    sourceURL: catalogMatch.deepLinkURL
                )
            }
            if agent == "chatgpt" {
                let rawTitle = (turn.windowTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let generic: Set<String> = ["chatgpt", "codex", "new message", "notification", ""]
                let needle = generic.contains(rawTitle.lowercased()) ? "" : rawTitle.lowercased()
                if let histMatch = lookupChromeHistoryConversation(host: "chatgpt.com", titleNeedle: needle, nearTsMS: turn.tsMS) {
                    return Enrichment(threadTitle: histMatch.title, sourceURL: histMatch.url)
                }
            }
            // Do not fall back to raw unfiltered `~/.codex/sessions/*.jsonl`, which can pull in
            // `codex exec` background runs or unrelated CLI sessions.
            return nil
        }
        if provider == "google" || agent == "antigravity" || agent == "agy" {
            let root = home.appendingPathComponent(".gemini/antigravity-cli/brain", isDirectory: true)
            guard let file = newestAgyTranscript(under: root, modifiedWithin: recentWindowSeconds, now: now) else { return nil }
            return parseAgyTail(file)
        }
        return nil
    }

    private static func newestJSONL(under root: URL, maxDepth: Int, modifiedWithin window: TimeInterval, now: Date) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return nil }
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        let rootDepth = root.pathComponents.count
        var bestURL: URL?
        var bestDate = now.addingTimeInterval(-window)
        var visited = 0

        for case let url as URL in enumerator {
            visited += 1
            if visited > 512 { break }
            let depth = url.pathComponents.count - rootDepth
            if let isDir = try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory, isDir {
                if depth >= maxDepth { enumerator.skipDescendants() }
                continue
            }
            guard url.pathExtension.lowercased() == "jsonl" else { continue }
            if let mdate = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               mdate > bestDate {
                bestDate = mdate
                bestURL = url
            }
        }
        return bestURL
    }

    private static func newestAgyTranscript(under root: URL, modifiedWithin window: TimeInterval, now: Date) -> URL? {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        var bestURL: URL?
        var bestDate = now.addingTimeInterval(-window)
        for dir in dirs.prefix(128) {
            let cand = dir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
            if let mdate = try? cand.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               mdate > bestDate {
                bestDate = mdate
                bestURL = cand
            }
        }
        return bestURL
    }

    private static func readTailLines(_ url: URL) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let truncated = size > UInt64(maxTailBytes)
        let start = truncated ? size - UInt64(maxTailBytes) : 0
        try? handle.seek(toOffset: start)
        guard var data = try? handle.readToEnd(), !data.isEmpty else { return [] }
        if truncated, let nl = data.firstIndex(of: 0x0A) {
            data = data.suffix(from: data.index(after: nl))
        }
        return String(decoding: data, as: UTF8.self).components(separatedBy: .newlines)
    }

    private static func parseClaudeTail(_ url: URL) -> Enrichment? {
        var lastUser: String?
        var lastPromptFallback: String?
        var lastAssistant: String?
        for line in readTailLines(url) where !line.isEmpty {
            guard let data = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            let type = (obj["type"] as? String ?? "").lowercased()
            if type == "last-prompt", let lp = obj["lastPrompt"] as? String, !lp.isEmpty {
                lastPromptFallback = lp
                continue
            }
            if obj["isMeta"] as? Bool == true { continue }
            guard let msg = obj["message"] as? [String: Any] else { continue }
            let role = (msg["role"] as? String ?? type).lowercased()
            if role == "user" {
                if let text = extractBlocks(msg["content"], user: true), !text.isEmpty { lastUser = text }
            } else if role == "assistant" {
                if let text = extractBlocks(msg["content"], user: false), !text.isEmpty { lastAssistant = text }
            }
        }
        let prior = trim(lastUser ?? lastPromptFallback, limit: 500)
        let ans = trim(lastAssistant, limit: 1600)
        guard prior != nil || ans != nil else { return nil }
        return Enrichment(priorContext: prior, lastAnswer: ans, transcriptPath: url.path, sessionID: nil, threadTitle: nil)
    }

    private static func extractUUIDFromFilename(_ name: String) -> String? {
        let pattern = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
        guard let range = name.range(of: pattern, options: .regularExpression) else { return nil }
        return String(name[range])
    }

    private static func parseCodexTail(_ url: URL) -> Enrichment? {
        var lastUser: String?
        var lastAssistant: String?
        for line in readTailLines(url) where !line.isEmpty {
            guard let data = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let payload = obj["payload"] as? [String: Any] else { continue }
            let type = (obj["type"] as? String ?? "").lowercased()
            let ptype = (payload["type"] as? String ?? "").lowercased()
            if type == "event_msg" {
                if ptype == "user_message", let m = payload["message"] as? String, !m.isEmpty {
                    lastUser = m
                } else if ptype == "task_complete", let lam = payload["last_agent_message"] as? String, !lam.isEmpty {
                    lastAssistant = lam
                }
            } else if type == "response_item" && ptype == "message" {
                let role = (payload["role"] as? String ?? "").lowercased()
                if role == "user", let t = extractBlocks(payload["content"], user: true), !t.hasPrefix("# AGENTS.md"), !t.hasPrefix("<environment_context>") {
                    lastUser = t
                } else if role == "assistant", let t = extractBlocks(payload["content"], user: false) {
                    lastAssistant = t
                }
            }
        }
        let prior = trim(lastUser, limit: 500)
        let ans = trim(lastAssistant, limit: 1600)
        let sid = extractUUIDFromFilename(url.lastPathComponent)
        guard prior != nil || ans != nil || sid != nil else { return nil }
        return Enrichment(priorContext: prior, lastAnswer: ans, transcriptPath: url.path, sessionID: sid, threadTitle: nil)
    }

    private static func parseAgyTail(_ url: URL) -> Enrichment? {
        var lastUser: String?
        var lastAssistant: String?
        for line in readTailLines(url) where !line.isEmpty {
            guard let data = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            let step = (obj["type"] as? String ?? "").uppercased()
            if step == "USER_INPUT", let c = obj["content"] as? String, !c.isEmpty {
                lastUser = c
            } else if (step == "PLANNER_RESPONSE" || step == "NOTIFY_USER"), let c = obj["content"] as? String, !c.isEmpty {
                lastAssistant = c
            }
        }
        let prior = trim(lastUser, limit: 500)
        let ans = trim(lastAssistant, limit: 1600)
        guard prior != nil || ans != nil else { return nil }
        return Enrichment(priorContext: prior, lastAnswer: ans, transcriptPath: url.path, sessionID: nil, threadTitle: nil)
    }

    private static func extractBlocks(_ raw: Any?, user: Bool) -> String? {
        if let str = raw as? String {
            let t = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        guard let arr = raw as? [[String: Any]] else { return nil }
        let wanted: Set<String> = user ? ["text", "input_text"] : ["text", "output_text"]
        let parts = arr.compactMap { block -> String? in
            let bt = (block["type"] as? String ?? "").lowercased()
            guard wanted.contains(bt), let txt = block["text"] as? String else { return nil }
            let cleaned = txt.trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? nil : cleaned
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    private static func trim(_ text: String?, limit: Int) -> String? {
        guard let cleaned = text?.trimmingCharacters(in: .whitespacesAndNewlines), !cleaned.isEmpty else { return nil }
        if cleaned.count <= limit { return cleaned }
        return String(cleaned.prefix(max(1, limit - 1))).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}
