import CSQLite
import Darwin
import Foundation

/// Strictly read-only, official-pathway incremental archive collector for Granola meeting notes.
///
/// Supports ONLY official, documented Granola ingestion pathways:
/// 1. Official Granola Public REST API v1 (`GET /v1/notes` and `GET /v1/notes/{id}?include=transcript`
///    with `Authorization: Bearer <token>`). Strictly allowlists ONLY GET `/notes` and `/notes/{id}`
///    and redacts Bearer tokens from all error strings.
/// 2. Official Bulk CSV exports (`Settings -> Profile -> Generate CSV`) and local Markdown/YAML export
///    folders (plus `~/Downloads/granola*.csv` ONLY — never scanning arbitrary non-Granola files).
///
/// Never reads, opens, or touches local encrypted application caches.
/// Stores normalized notes and extracted action items in `<device>/granola/notes.sqlite` (`user_version = 1`).
public enum GranolaArchive {
    public static let defaultAPIBaseURL = "https://public-api.granola.ai/v1"

    public static var defaultConfigURL: URL {
        DyadPaths.dataDirectory().appendingPathComponent("runtime/granola-config.json")
    }

    public static var defaultExportDirs: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            DyadPaths.dataDirectory().appendingPathComponent("granola-exports", isDirectory: true),
            home.appendingPathComponent("Dropbox/Granola", isDirectory: true),
            home.appendingPathComponent("Documents/Granola", isDirectory: true),
        ]
    }

    public static let defaultDownloadsDir: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Downloads", isDirectory: true)

    /// Injectable HTTP transport returning `(responseBody, httpStatusCode, lowercasedHeaders)`.
    public typealias HTTPTransport = (URLRequest) throws -> (Data, Int, [String: String])

    public struct Config: Equatable {
        public var apiKey: String?
        public var apiBaseURL: String
        public var includeTranscript: Bool
        public var exportDirs: [URL]
        public var downloadsDir: URL?
        public var pageSize: Int

        public init(
            apiKey: String? = nil,
            apiBaseURL: String = GranolaArchive.defaultAPIBaseURL,
            includeTranscript: Bool = true,
            exportDirs: [URL] = GranolaArchive.defaultExportDirs,
            downloadsDir: URL? = GranolaArchive.defaultDownloadsDir,
            pageSize: Int = 30
        ) {
            let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.apiKey = (trimmedKey?.isEmpty == false) ? trimmedKey : nil
            let trimmedBase = apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            self.apiBaseURL = trimmedBase.isEmpty ? GranolaArchive.defaultAPIBaseURL : Self.stripTrailingSlash(trimmedBase)
            self.includeTranscript = includeTranscript
            self.exportDirs = exportDirs
            self.downloadsDir = downloadsDir
            self.pageSize = max(1, min(pageSize, 100))
        }

        private static func stripTrailingSlash(_ s: String) -> String {
            var out = s
            while out.hasSuffix("/") { out.removeLast() }
            return out
        }
    }

    public struct ActionItem: Codable, Equatable {
        public let text: String
        public let completed: Bool
        public let owner: String?

        public init(text: String, completed: Bool = false, owner: String? = nil) {
            self.text = text
            self.completed = completed
            self.owner = owner
        }
    }

    public struct ParsedNote: Equatable {
        public let noteID: String
        public let title: String
        public let createdMS: Int64
        public let updatedMS: Int64
        public let calendarEventID: String?
        public let attendeesJSON: String?
        public let foldersJSON: String?
        public let summaryMD: String?
        public let notesMD: String?
        public let transcriptText: String?
        public let link: String?
        public let ingestSource: String
        public let origin: String?
        public let actionItems: [ActionItem]
    }

    public struct Report: Codable, Equatable {
        public let status: String
        public let sourceMode: String
        public let notesScanned: Int
        public let notesChanged: Int
        public let actionItemsSaved: Int
        public let filesScanned: Int
        public let hasMore: Bool
        public let elapsedMS: Int64

        public init(
            status: String,
            sourceMode: String = "none",
            notesScanned: Int = 0,
            notesChanged: Int = 0,
            actionItemsSaved: Int = 0,
            filesScanned: Int = 0,
            hasMore: Bool = false,
            elapsedMS: Int64 = 0
        ) {
            self.status = status
            self.sourceMode = sourceMode
            self.notesScanned = notesScanned
            self.notesChanged = notesChanged
            self.actionItemsSaved = actionItemsSaved
            self.filesScanned = filesScanned
            self.hasMore = hasMore
            self.elapsedMS = elapsedMS
        }
    }

    // MARK: - Config Loading

    /// Load optional JSON configuration (`granola-config.json`), resolving `api_key`, `api_key_path`,
    /// `GRANOLA_API_KEY` env var, `api_base_url`, `include_transcript`, and `export_dirs`.
    public static func loadConfig(
        configURL: URL = defaultConfigURL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        extraExportDirs: [URL] = [],
        includeTranscriptOverride: Bool? = nil,
        includeDefaultExportDirs: Bool = true,
        downloadsDir: URL? = defaultDownloadsDir
    ) -> Config {
        var apiKey: String?
        var apiBaseURL = defaultAPIBaseURL
        var includeTranscript = true
        var configuredDirs: [URL] = []

        if FileManager.default.fileExists(atPath: configURL.path),
           let data = try? Data(contentsOf: configURL),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let rawKey = obj["api_key"] as? String {
                let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { apiKey = trimmed }
            }
            if apiKey == nil, let rawPath = obj["api_key_path"] as? String {
                let expanded = expandTildePath(rawPath)
                if !expanded.isEmpty {
                    apiKey = readAPIKeyFile(URL(fileURLWithPath: expanded))
                }
            }
            if let rawBase = obj["api_base_url"] as? String {
                let trimmed = rawBase.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { apiBaseURL = trimmed }
            }
            if let inc = obj["include_transcript"] as? Bool {
                includeTranscript = inc
            }
            if let rawDirs = obj["export_dirs"] as? [String] {
                for raw in rawDirs {
                    let expanded = expandTildePath(raw)
                    if !expanded.isEmpty {
                        configuredDirs.append(URL(fileURLWithPath: expanded, isDirectory: true))
                    }
                }
            }
        }

        if apiKey == nil, let envKey = environment["GRANOLA_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envKey.isEmpty {
            apiKey = envKey
        }
        if let includeTranscriptOverride {
            includeTranscript = includeTranscriptOverride
        }

        var mergedDirs: [URL] = []
        var seenPaths: Set<String> = []
        let candidates = configuredDirs + extraExportDirs + (includeDefaultExportDirs ? defaultExportDirs : [])
        for dir in candidates {
            let std = dir.standardizedFileURL.path
            if seenPaths.insert(std).inserted {
                mergedDirs.append(dir.standardizedFileURL)
            }
        }

        return Config(
            apiKey: apiKey,
            apiBaseURL: apiBaseURL,
            includeTranscript: includeTranscript,
            exportDirs: mergedDirs,
            downloadsDir: downloadsDir
        )
    }

    static func expandTildePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return (trimmed as NSString).expandingTildeInPath
    }

    /// Reads an API key from a file supporting either a plain single-line key or `GRANOLA_API_KEY=...` env format.
    public static func readAPIKeyFile(_ url: URL) -> String? {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let lines = content.components(separatedBy: .newlines)
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            var candidate = line
            if candidate.hasPrefix("export ") {
                candidate = String(candidate.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
            }
            if candidate.hasPrefix("GRANOLA_API_KEY=") {
                candidate = String(candidate.dropFirst("GRANOLA_API_KEY=".count)).trimmingCharacters(in: .whitespaces)
            } else if candidate.contains("=") {
                // Skip unrelated env variables in a multi-key env file.
                continue
            }
            candidate = stripMatchingQuotes(candidate)
            if !candidate.isEmpty { return candidate }
        }
        return nil
    }

    private static func stripMatchingQuotes(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2,
           ((trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"")) ||
            (trimmed.hasPrefix("'") && trimmed.hasSuffix("'"))) {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    // MARK: - Token Redaction & Strict API URL Allowlist

    /// Redact API Bearer tokens from any error string or response excerpt before logging/throwing.
    public static func redactToken(_ text: String, token: String?) -> String {
        var out = text
        if let token, !token.isEmpty {
            out = out.replacingOccurrences(of: token, with: "[REDACTED]")
        }
        if let regex = try? NSRegularExpression(pattern: "(?i)Bearer\\s+\\S+", options: []) {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = regex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "Bearer [REDACTED]")
        }
        return out
    }

    /// Build a strictly allowlisted GET request for `/notes` or `/notes/{id}` ONLY.
    public static func makeAPIRequest(
        baseURL: String,
        noteID: String? = nil,
        queryItems: [URLQueryItem] = [],
        apiKey: String,
        timeout: TimeInterval = 10.0
    ) throws -> URLRequest {
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var cleanBase = trimmedBase
        while cleanBase.hasSuffix("/") { cleanBase.removeLast() }

        let relativePath: String
        if let noteID {
            let trimmedID = noteID.trimmingCharacters(in: .whitespacesAndNewlines)
            let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
            guard !trimmedID.isEmpty,
                  !trimmedID.contains("/"),
                  !trimmedID.contains("\\"),
                  !trimmedID.contains(".."),
                  !trimmedID.contains("?"),
                  !trimmedID.contains("#"),
                  let encoded = trimmedID.addingPercentEncoding(withAllowedCharacters: allowed) else {
                throw StorageError("Invalid Granola note identifier")
            }
            relativePath = "/notes/\(encoded)"
        } else {
            relativePath = "/notes"
        }

        guard var components = URLComponents(string: cleanBase + relativePath),
              let scheme = components.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = components.host, !host.isEmpty else {
            throw StorageError("Invalid Granola API base URL")
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw StorageError("Unable to build Granola API URL")
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: max(1.0, timeout))
        request.httpMethod = "GET"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("ActivityTracker/1.18", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// Synchronous URLSession HTTP transport using an ephemeral session (no cookies/caches on disk).
    public static func defaultHTTPTransport(_ request: URLRequest) throws -> (Data, Int, [String: String]) {
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = request.timeoutInterval
        sessionConfig.timeoutIntervalForResource = max(request.timeoutInterval, 15.0)
        sessionConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: sessionConfig)
        defer { session.finishTasksAndInvalidate() }

        let sem = DispatchSemaphore(value: 0)
        var resultData = Data()
        var statusCode = 0
        var headers: [String: String] = [:]
        var transportError: Error?

        let task = session.dataTask(with: request) { data, response, error in
            if let error {
                transportError = error
            } else {
                resultData = data ?? Data()
                if let http = response as? HTTPURLResponse {
                    statusCode = http.statusCode
                    for (k, v) in http.allHeaderFields {
                        headers[String(describing: k).lowercased()] = String(describing: v)
                    }
                }
            }
            sem.signal()
        }
        task.resume()
        let waitResult = sem.wait(timeout: .now() + max(1.5, request.timeoutInterval + 1.0))
        if waitResult == .timedOut {
            task.cancel()
            throw StorageError("Granola API request timed out")
        }
        if let transportError {
            throw transportError
        }
        return (resultData, statusCode, headers)
    }

    // MARK: - Timestamp Parsing

    /// Parse ISO-8601, SQL-like, YYYY-MM-DD, or numeric Unix timestamps into epoch milliseconds.
    public static func parseTimestampMS(_ raw: Any?) -> Int64? {
        if let num = raw as? Int64 {
            return normalizeNumericTimestamp(Double(num))
        }
        if let num = raw as? Int {
            return normalizeNumericTimestamp(Double(num))
        }
        if let num = raw as? Double, num.isFinite {
            return normalizeNumericTimestamp(num)
        }
        guard let str = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty else {
            return nil
        }
        if let num = Double(str), num.isFinite, str.rangeOfCharacter(from: CharacterSet.letters) == nil, !str.contains("-") {
            return normalizeNumericTimestamp(num)
        }

        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = isoFrac.date(from: str) {
            return Int64((date.timeIntervalSince1970 * 1000.0).rounded())
        }
        let isoStd = ISO8601DateFormatter()
        isoStd.formatOptions = [.withInternetDateTime]
        if let date = isoStd.date(from: str) {
            return Int64((date.timeIntervalSince1970 * 1000.0).rounded())
        }

        let formats = [
            "yyyy-MM-dd'T'HH:mm:ss.SSSSSS",
            "yyyy-MM-dd'T'HH:mm:ss.SSS",
            "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd HH:mm:ss ZZZZZ",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd HH:mm",
            "yyyy-MM-dd",
            "MM/dd/yyyy HH:mm:ss",
            "MM/dd/yyyy",
            "MMM d, yyyy",
            "MMMM d, yyyy",
        ]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for fmt in formats {
            formatter.dateFormat = fmt
            if let date = formatter.date(from: str) {
                return Int64((date.timeIntervalSince1970 * 1000.0).rounded())
            }
        }
        return nil
    }

    private static func normalizeNumericTimestamp(_ value: Double) -> Int64? {
        guard value.isFinite, value > 0 else { return nil }
        // Distinguish Unix milliseconds (>= 1e11) from Unix seconds (>= 1e8).
        if value >= 100_000_000_000 {
            return Int64(value.rounded())
        }
        if value >= 100_000_000 {
            return Int64((value * 1000.0).rounded())
        }
        return nil
    }

    public static func formatISO8601(_ epochMS: Int64) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date(timeIntervalSince1970: Double(epochMS) / 1000.0))
    }

    // MARK: - Action Item Extraction

    private static let actionSectionHeadings: Set<String> = [
        "action items",
        "action item",
        "next steps",
        "next step",
        "follow-ups",
        "follow ups",
        "follow-up",
        "follow up",
        "to-dos",
        "todos",
        "to-do",
        "to dos",
        "tasks",
        "takeaways & next steps",
        "takeaways and next steps",
    ]

    private static let checkboxRegex = try! NSRegularExpression(
        pattern: "^\\s*(?:[-*+•]|\\d+[.)])\\s*\\[([ xX])\\]\\s*(.+?)\\s*$",
        options: []
    )
    private static let bulletRegex = try! NSRegularExpression(
        pattern: "^\\s*(?:[-*+•]|\\d+[.)])\\s+(.+?)\\s*$",
        options: []
    )
    private static let headingRegex = try! NSRegularExpression(
        pattern: "^\\s*(#{1,6})\\s+(.+?)\\s*#*\\s*$",
        options: []
    )
    private static let boldHeadingRegex = try! NSRegularExpression(
        pattern: "^\\s*\\*\\*([^*]{2,60})\\*\\*:?\\s*$",
        options: []
    )
    private static let inlineTagRegex = try! NSRegularExpression(
        pattern: "^\\s*(?:[-*+•]|\\d+[.)])?\\s*(?:TODO|ACTION(?:\\s+ITEM)?|NEXT\\s+STEP)\\s*:\\s*(.+?)\\s*$",
        options: [.caseInsensitive]
    )
    private static let boldOwnerRegex = try! NSRegularExpression(
        pattern: "^\\*\\*([^*:]{1,40})\\*\\*\\s*:\\s*(.+)$|^\\*\\*([^*:]{1,40}):\\*\\*\\s*(.+)$",
        options: []
    )
    private static let handleOwnerRegex = try! NSRegularExpression(
        pattern: "^@([A-Za-z0-9._-]{1,32})\\s*(?::|-)\\s*(.+)$",
        options: []
    )
    private static let plainOwnerRegex = try! NSRegularExpression(
        pattern: "^([A-Z][A-Za-z0-9'.-]+(?:\\s+[A-Z][A-Za-z0-9'.-]+){0,2})\\s*:\\s*(.+)$",
        options: []
    )
    private static let ignoredOwnerPrefixes: Set<String> = [
        "todo", "action", "action item", "next step", "note", "http", "https", "mailto", "owner", "summary", "follow up", "follow-up",
    ]

    /// Extract structured action items from Markdown text (checkboxes, Action Items / Next Steps
    /// headings, inline `TODO:`/`Action:` tags) plus optional structured API/CSV entries.
    public static func extractActionItems(
        markdownSources: [String?] = [],
        structuredItems: [ActionItem] = []
    ) -> [ActionItem] {
        var collected: [ActionItem] = []

        for item in structuredItems {
            let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let owner = item.owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
                collected.append(ActionItem(text: trimmed, completed: item.completed, owner: owner))
            } else {
                let (parsedOwner, parsedText) = splitOwnerPrefix(trimmed)
                collected.append(ActionItem(text: parsedText, completed: item.completed, owner: parsedOwner))
            }
        }

        for source in markdownSources {
            guard let markdown = source, !markdown.isEmpty else { continue }
            let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
            var inActionSection = false
            var actionHeadingLevel = 0
            var inCodeFence = false

            for rawLine in lines {
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                    inCodeFence.toggle()
                    continue
                }
                if inCodeFence { continue }
                if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                    inActionSection = false
                    continue
                }

                let nsRange = NSRange(rawLine.startIndex..<rawLine.endIndex, in: rawLine)

                // Check Markdown ATX heading (`# ...`).
                if let match = headingRegex.firstMatch(in: rawLine, options: [], range: nsRange),
                   let hashesRange = Range(match.range(at: 1), in: rawLine),
                   let titleRange = Range(match.range(at: 2), in: rawLine) {
                    let level = rawLine[hashesRange].count
                    let normalized = normalizeHeadingTitle(String(rawLine[titleRange]))
                    if actionSectionHeadings.contains(normalized) {
                        inActionSection = true
                        actionHeadingLevel = level
                    } else if inActionSection && level <= actionHeadingLevel {
                        inActionSection = false
                    }
                    continue
                }

                // Check standalone bold heading (`**Action Items**` / `**Next Steps:**`).
                if let match = boldHeadingRegex.firstMatch(in: rawLine, options: [], range: nsRange),
                   let titleRange = Range(match.range(at: 1), in: rawLine) {
                    let normalized = normalizeHeadingTitle(String(rawLine[titleRange]))
                    if actionSectionHeadings.contains(normalized) {
                        inActionSection = true
                        actionHeadingLevel = 6
                    } else {
                        inActionSection = false
                    }
                    continue
                }

                // 1. Markdown checkbox anywhere in note.
                if let match = checkboxRegex.firstMatch(in: rawLine, options: [], range: nsRange),
                   let stateRange = Range(match.range(at: 1), in: rawLine),
                   let bodyRange = Range(match.range(at: 2), in: rawLine) {
                    let completed = rawLine[stateRange].lowercased() == "x"
                    let body = String(rawLine[bodyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !body.isEmpty {
                        let (owner, cleanText) = splitOwnerPrefix(body)
                        collected.append(ActionItem(text: cleanText, completed: completed, owner: owner))
                    }
                    continue
                }

                // 2. Inline `TODO:` / `Action:` / `Next Step:` anywhere in note.
                if let match = inlineTagRegex.firstMatch(in: rawLine, options: [], range: nsRange),
                   let bodyRange = Range(match.range(at: 1), in: rawLine) {
                    let body = String(rawLine[bodyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !body.isEmpty {
                        let (owner, cleanText) = splitOwnerPrefix(body)
                        collected.append(ActionItem(text: cleanText, completed: false, owner: owner))
                    }
                    continue
                }

                // 3. Regular bullet inside an Action Items / Next Steps section.
                if inActionSection,
                   let match = bulletRegex.firstMatch(in: rawLine, options: [], range: nsRange),
                   let bodyRange = Range(match.range(at: 1), in: rawLine) {
                    let body = String(rawLine[bodyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !body.isEmpty {
                        let (owner, cleanText) = splitOwnerPrefix(body)
                        collected.append(ActionItem(text: cleanText, completed: false, owner: owner))
                    }
                }
            }
        }

        // Deduplicate preserving insertion order (upgrading completed=true if any duplicate is completed).
        var deduped: [ActionItem] = []
        var indexByKey: [String: Int] = [:]
        for item in collected {
            let key = item.text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            if let idx = indexByKey[key] {
                let existing = deduped[idx]
                let mergedOwner = existing.owner ?? item.owner
                let mergedCompleted = existing.completed || item.completed
                deduped[idx] = ActionItem(text: existing.text, completed: mergedCompleted, owner: mergedOwner)
            } else {
                indexByKey[key] = deduped.count
                deduped.append(item)
            }
        }
        return deduped
    }

    private static func normalizeHeadingTitle(_ title: String) -> String {
        var cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned = cleaned.replacingOccurrences(of: "*", with: "")
        cleaned = cleaned.replacingOccurrences(of: ":", with: "")
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Strip leading emoji/punctuation (e.g. "✅ Action Items").
        while let first = cleaned.unicodeScalars.first, !CharacterSet.alphanumerics.contains(first) {
            cleaned.unicodeScalars.removeFirst()
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func splitOwnerPrefix(_ raw: String) -> (owner: String?, text: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let nsRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)

        if let match = boldOwnerRegex.firstMatch(in: trimmed, options: [], range: nsRange) {
            let ownerIdx = match.range(at: 1).location != NSNotFound ? 1 : 3
            let restIdx = ownerIdx + 1
            if let oRange = Range(match.range(at: ownerIdx), in: trimmed),
               let rRange = Range(match.range(at: restIdx), in: trimmed) {
                let owner = String(trimmed[oRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                let rest = String(trimmed[rRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !owner.isEmpty, !rest.isEmpty, !ignoredOwnerPrefixes.contains(owner.lowercased()) {
                    return (owner, rest)
                }
            }
        }

        if let match = handleOwnerRegex.firstMatch(in: trimmed, options: [], range: nsRange),
           let oRange = Range(match.range(at: 1), in: trimmed),
           let rRange = Range(match.range(at: 2), in: trimmed) {
            let owner = "@" + String(trimmed[oRange])
            let rest = String(trimmed[rRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty {
                return (owner, rest)
            }
        }

        if let match = plainOwnerRegex.firstMatch(in: trimmed, options: [], range: nsRange),
           let oRange = Range(match.range(at: 1), in: trimmed),
           let rRange = Range(match.range(at: 2), in: trimmed) {
            let owner = String(trimmed[oRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = String(trimmed[rRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !owner.isEmpty, !rest.isEmpty, owner.count <= 32,
               !ignoredOwnerPrefixes.contains(owner.lowercased()),
               !rest.hasPrefix("//") {
                return (owner, rest)
            }
        }

        return (nil, trimmed)
    }

    // MARK: - Pure-Swift RFC-4180 CSV Parser

    /// Parse RFC-4180 CSV text handling UTF-8 BOM, quoted multi-line fields, and escaped `""` quotes.
    public static func parseCSV(_ rawContent: String) -> [[String]] {
        var content = rawContent
        if content.hasPrefix("\u{FEFF}") {
            content.removeFirst()
        }
        guard !content.isEmpty else { return [] }

        var rows: [[String]] = []
        var currentRow: [String] = []
        var currentField = ""
        var inQuotes = false

        var idx = content.startIndex
        while idx < content.endIndex {
            let ch = content[idx]
            let nextIdx = content.index(after: idx)

            if inQuotes {
                if ch == "\"" {
                    if nextIdx < content.endIndex && content[nextIdx] == "\"" {
                        currentField.append("\"")
                        idx = content.index(after: nextIdx)
                        continue
                    } else {
                        inQuotes = false
                    }
                } else {
                    currentField.append(ch)
                }
            } else {
                if ch == "\"" && currentField.isEmpty {
                    inQuotes = true
                } else if ch == "," {
                    currentRow.append(currentField)
                    currentField = ""
                } else if ch == "\r" {
                    currentRow.append(currentField)
                    currentField = ""
                    if !isBlankCSVRow(currentRow) { rows.append(currentRow) }
                    currentRow = []
                    if nextIdx < content.endIndex && content[nextIdx] == "\n" {
                        idx = content.index(after: nextIdx)
                        continue
                    }
                } else if ch == "\n" {
                    currentRow.append(currentField)
                    currentField = ""
                    if !isBlankCSVRow(currentRow) { rows.append(currentRow) }
                    currentRow = []
                } else {
                    currentField.append(ch)
                }
            }
            idx = nextIdx
        }

        if !currentField.isEmpty || !currentRow.isEmpty {
            currentRow.append(currentField)
            if !isBlankCSVRow(currentRow) { rows.append(currentRow) }
        }
        return rows
    }

    private static func isBlankCSVRow(_ row: [String]) -> Bool {
        row.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static func normalizeHeader(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out = ""
        var prevUnderscore = false
        for scalar in lower.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
                prevUnderscore = false
            } else if !prevUnderscore && !out.isEmpty {
                out.append("_")
                prevUnderscore = true
            }
        }
        while out.hasSuffix("_") { out.removeLast() }
        return out
    }

    /// Parse notes from an official Granola bulk CSV export file.
    public static func parseCSVExport(
        _ content: String,
        fileURL: URL,
        fileMtimeMS: Int64
    ) -> [ParsedNote] {
        let rows = parseCSV(content)
        guard rows.count >= 2 else { return [] }
        let headers = rows[0].map(normalizeHeader)
        let headerIndex: [String: Int] = Dictionary(
            headers.enumerated().map { ($0.element, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )

        func value(in row: [String], keys: [String]) -> String? {
            for key in keys {
                if let idx = headerIndex[key], idx < row.count {
                    let v = row[idx].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !v.isEmpty { return v }
                }
            }
            return nil
        }

        let fileName = fileURL.lastPathComponent
        var notes: [ParsedNote] = []

        for (rowOffset, row) in rows.dropFirst().enumerated() {
            let title = value(in: row, keys: ["title", "meeting_title", "note_title", "name", "subject"])
            let summaryMD = value(in: row, keys: ["summary_markdown", "note_summary", "enhanced_notes", "summary", "ai_summary"])
            let notesMD = value(in: row, keys: ["notes_markdown", "notes", "my_notes", "user_notes", "private_notes", "content", "body"])
            let transcript = value(in: row, keys: ["transcript", "full_transcript", "transcript_text"])
            let actionRaw = value(in: row, keys: ["action_items", "next_steps", "follow_ups", "todos", "tasks"])

            // Skip completely empty/non-note rows.
            if title == nil && summaryMD == nil && notesMD == nil && transcript == nil {
                continue
            }

            let createdMS = parseTimestampMS(value(in: row, keys: ["created_at", "date", "meeting_date", "start_time", "created", "timestamp"]))
                ?? fileMtimeMS
            let updatedMS = parseTimestampMS(value(in: row, keys: ["updated_at", "modified_at", "updated"]))
                ?? createdMS

            let rawID = value(in: row, keys: ["id", "note_id", "granola_id", "document_id", "uuid"])
            let noteID = rawID ?? "csv:\(fileName):\(rowOffset + 1)"

            let attendeesRaw = value(in: row, keys: ["attendees", "participants", "people"])
            let attendeesJSON = encodeStringListJSON(parseDelimitedOrJSONList(attendeesRaw))
            let foldersRaw = value(in: row, keys: ["folders", "folder", "tags", "lists"])
            let foldersJSON = encodeStringListJSON(parseDelimitedOrJSONList(foldersRaw))
            let link = value(in: row, keys: ["url", "link", "web_url", "granola_url"])
            let calEventID = value(in: row, keys: ["calendar_event_id", "event_id"])

            let structuredActions = parseActionItemsField(actionRaw)
            let actionItems = extractActionItems(
                markdownSources: [summaryMD, notesMD],
                structuredItems: structuredActions
            )

            notes.append(ParsedNote(
                noteID: noteID,
                title: title ?? "Untitled Note",
                createdMS: createdMS,
                updatedMS: updatedMS,
                calendarEventID: calEventID,
                attendeesJSON: attendeesJSON,
                foldersJSON: foldersJSON,
                summaryMD: summaryMD,
                notesMD: notesMD,
                transcriptText: transcript,
                link: link,
                ingestSource: "csv_export",
                origin: fileName,
                actionItems: actionItems
            ))
        }
        return notes
    }

    // MARK: - Pure-Swift YAML Frontmatter + Markdown Parser

    /// Parse a Granola Markdown export (with optional YAML frontmatter) into a `ParsedNote`.
    public static func parseMarkdownExport(
        _ rawContent: String,
        fileURL: URL,
        fileMtimeMS: Int64
    ) -> ParsedNote? {
        var content = rawContent
        if content.hasPrefix("\u{FEFF}") { content.removeFirst() }
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        let (frontmatter, body) = splitYAMLFrontmatter(normalized)

        func fmString(_ keys: [String]) -> String? {
            for key in keys {
                if let vals = frontmatter[key], let first = vals.first, !first.isEmpty {
                    return first
                }
            }
            return nil
        }

        func fmList(_ keys: [String]) -> [String] {
            for key in keys {
                if let vals = frontmatter[key], !vals.isEmpty {
                    return vals
                }
            }
            return []
        }

        let fileName = fileURL.lastPathComponent
        let baseName = fileURL.deletingPathExtension().lastPathComponent

        let noteID = fmString(["granola_id", "id", "note_id", "uuid"])
            ?? "md:\(fileName)"
        let title = fmString(["title", "name", "meeting_title"])
            ?? extractFirstMarkdownH1(body)
            ?? baseName
        let createdMS = parseTimestampMS(fmString(["created_at", "date", "meeting_date", "start_time", "created"]))
            ?? extractDateFromFilenameMS(baseName)
            ?? fileMtimeMS
        let updatedMS = parseTimestampMS(fmString(["updated_at", "modified_at", "updated"]))
            ?? max(createdMS, fileMtimeMS)

        let attendees = fmList(["attendees", "participants", "people"])
        let folders = fmList(["folders", "folder", "tags", "lists"])
        let link = fmString(["url", "link", "web_url", "granola_url"])
        let calEventID = fmString(["calendar_event_id", "event_id"])

        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let (summaryPart, transcriptPart) = splitOptionalTranscriptSection(trimmedBody)
        let structuredActions = fmList(["action_items", "next_steps"]).map { ActionItem(text: $0) }
        let actionItems = extractActionItems(
            markdownSources: [summaryPart, trimmedBody],
            structuredItems: structuredActions
        )

        return ParsedNote(
            noteID: noteID,
            title: title.isEmpty ? "Untitled Note" : title,
            createdMS: createdMS,
            updatedMS: updatedMS,
            calendarEventID: calEventID,
            attendeesJSON: encodeStringListJSON(attendees),
            foldersJSON: encodeStringListJSON(folders),
            summaryMD: summaryPart.isEmpty ? nil : summaryPart,
            notesMD: nil,
            transcriptText: transcriptPart,
            link: link,
            ingestSource: "markdown_export",
            origin: fileName,
            actionItems: actionItems
        )
    }

    private static func splitYAMLFrontmatter(_ text: String) -> ([String: [String]], String) {
        let lines = text.components(separatedBy: "\n")
        guard let first = lines.first, first.trimmingCharacters(in: .whitespaces) == "---" else {
            return ([:], text)
        }
        var closingIdx: Int?
        for i in 1..<lines.count {
            let t = lines[i].trimmingCharacters(in: .whitespaces)
            if t == "---" || t == "..." {
                closingIdx = i
                break
            }
        }
        guard let end = closingIdx else {
            return ([:], text)
        }

        var map: [String: [String]] = [:]
        var activeListKey: String?
        for i in 1..<end {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            if trimmed.hasPrefix("- "), let key = activeListKey {
                let item = stripMatchingQuotes(String(trimmed.dropFirst(2)))
                if !item.isEmpty {
                    map[key, default: []].append(item)
                }
                continue
            }

            if let colon = line.firstIndex(of: ":") {
                let rawKey = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let rawVal = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                let key = normalizeHeader(rawKey)
                guard !key.isEmpty else { activeListKey = nil; continue }

                if rawVal.isEmpty {
                    activeListKey = key
                    map[key] = map[key] ?? []
                } else if rawVal.hasPrefix("[") && rawVal.hasSuffix("]") {
                    activeListKey = nil
                    let inner = String(rawVal.dropFirst().dropLast())
                    let items = inner.split(separator: ",").map { stripMatchingQuotes(String($0)) }.filter { !$0.isEmpty }
                    if !items.isEmpty { map[key] = items }
                } else {
                    activeListKey = nil
                    let cleaned = stripMatchingQuotes(rawVal)
                    if !cleaned.isEmpty { map[key] = [cleaned] }
                }
            }
        }

        let bodyLines = Array(lines[(end + 1)...])
        return (map, bodyLines.joined(separator: "\n"))
    }

    private static func extractFirstMarkdownH1(_ body: String) -> String? {
        for line in body.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("# ") {
                let title = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty { return title }
            }
        }
        return nil
    }

    private static func extractDateFromFilenameMS(_ baseName: String) -> Int64? {
        guard let regex = try? NSRegularExpression(pattern: "\\b(\\d{4}-\\d{2}-\\d{2})\\b"),
              let match = regex.firstMatch(in: baseName, range: NSRange(baseName.startIndex..<baseName.endIndex, in: baseName)),
              let range = Range(match.range(at: 1), in: baseName) else {
            return nil
        }
        return parseTimestampMS(String(baseName[range]))
    }

    private static func splitOptionalTranscriptSection(_ body: String) -> (summary: String, transcript: String?) {
        let lines = body.components(separatedBy: "\n")
        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                let headingText = normalizeHeadingTitle(trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "# ")))
                if headingText == "transcript" || headingText == "full transcript" {
                    let summary = lines[..<idx].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    let transcript = lines[(idx + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    return (summary, transcript.isEmpty ? nil : transcript)
                }
            }
        }
        return (body, nil)
    }

    // MARK: - API JSON Parsing

    static func parseAPINoteJSON(_ obj: [String: Any], fallbackNowMS: Int64) -> ParsedNote? {
        let rawID = firstNonEmptyString(obj, keys: ["id", "note_id", "document_id", "uuid"])
        guard let noteID = rawID else { return nil }

        let title = firstNonEmptyString(obj, keys: ["title", "name", "meeting_title"]) ?? "Untitled Note"
        let calObj = obj["calendar_event"] as? [String: Any]
        let calEventID = firstNonEmptyString(calObj ?? [:], keys: ["id", "event_id"])
            ?? firstNonEmptyString(obj, keys: ["calendar_event_id"])

        let createdMS = parseTimestampMS(obj["created_at"])
            ?? parseTimestampMS(obj["createdAt"])
            ?? parseTimestampMS(calObj?["start_time"])
            ?? parseTimestampMS(obj["date"])
            ?? fallbackNowMS
        let updatedMS = parseTimestampMS(obj["updated_at"])
            ?? parseTimestampMS(obj["updatedAt"])
            ?? createdMS

        let attendees = extractAttendees(from: obj, calendarEvent: calObj)
        let folders = extractFolders(from: obj)

        let summaryMD = extractMarkdownField(obj, keys: ["summary_markdown", "summary_text", "markdown", "summary"])
        let notesMD = extractMarkdownField(obj, keys: ["notes_markdown", "enhanced_notes", "notes", "user_notes", "private_notes"])
        let transcriptText = extractTranscript(from: obj)
        let link = firstNonEmptyString(obj, keys: ["url", "web_url", "link", "share_url"])

        var structuredActions: [ActionItem] = []
        for key in ["action_items", "next_steps", "todos", "tasks"] {
            if let raw = obj[key] {
                structuredActions.append(contentsOf: parseStructuredActionItems(raw))
            }
        }
        let actionItems = extractActionItems(
            markdownSources: [summaryMD, notesMD],
            structuredItems: structuredActions
        )

        return ParsedNote(
            noteID: noteID,
            title: title,
            createdMS: createdMS,
            updatedMS: updatedMS,
            calendarEventID: calEventID,
            attendeesJSON: encodeStringListJSON(attendees),
            foldersJSON: encodeStringListJSON(folders),
            summaryMD: summaryMD,
            notesMD: notesMD,
            transcriptText: transcriptText,
            link: link,
            ingestSource: "api",
            origin: "public_api_v1",
            actionItems: actionItems
        )
    }

    private static func firstNonEmptyString(_ dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let str = dict[key] as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private static func extractMarkdownField(_ dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let str = dict[key] as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            } else if let nested = dict[key] as? [String: Any] {
                if let inner = firstNonEmptyString(nested, keys: ["markdown", "text", "content", "plain_text"]) {
                    return inner
                }
            }
        }
        return nil
    }

    private static func extractAttendees(from obj: [String: Any], calendarEvent: [String: Any]?) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        func add(_ raw: String) {
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            if seen.insert(cleaned.lowercased()).inserted {
                result.append(cleaned)
            }
        }
        func consume(_ value: Any?) {
            guard let array = value as? [Any] else { return }
            for entry in array {
                if let str = entry as? String {
                    add(str)
                } else if let dict = entry as? [String: Any] {
                    let name = firstNonEmptyString(dict, keys: ["name", "display_name", "full_name"])
                    let email = firstNonEmptyString(dict, keys: ["email", "address"])
                    if let name, let email, !name.lowercased().contains(email.lowercased()) {
                        add("\(name) <\(email)>")
                    } else if let name {
                        add(name)
                    } else if let email {
                        add(email)
                    }
                }
            }
        }
        consume(obj["attendees"])
        consume(calendarEvent?["attendees"])
        consume(obj["participants"])
        return result
    }

    private static func extractFolders(from obj: [String: Any]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        func add(_ raw: String) {
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            if seen.insert(cleaned.lowercased()).inserted {
                result.append(cleaned)
            }
        }
        for key in ["folders", "folder_ids", "lists", "tags"] {
            if let array = obj[key] as? [Any] {
                for entry in array {
                    if let str = entry as? String {
                        add(str)
                    } else if let dict = entry as? [String: Any],
                              let name = firstNonEmptyString(dict, keys: ["name", "title", "id"]) {
                        add(name)
                    }
                }
            }
        }
        return result
    }

    private static func extractTranscript(from obj: [String: Any]) -> String? {
        for key in ["transcript", "transcript_segments", "utterances", "full_transcript"] {
            guard let raw = obj[key] else { continue }
            if let str = raw as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            } else if let segments = raw as? [Any] {
                var lines: [String] = []
                for seg in segments {
                    if let s = seg as? String {
                        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty { lines.append(t) }
                    } else if let dict = seg as? [String: Any] {
                        guard let text = firstNonEmptyString(dict, keys: ["text", "content", "transcript", "body"]) else {
                            continue
                        }
                        let speaker: String?
                        if let speakerObj = dict["speaker"] as? [String: Any] {
                            speaker = firstNonEmptyString(speakerObj, keys: ["name", "source", "label", "id"])
                        } else {
                            speaker = firstNonEmptyString(dict, keys: ["speaker", "speaker_name", "source", "role"])
                        }
                        if let speaker, !speaker.isEmpty {
                            lines.append("\(speaker): \(text)")
                        } else {
                            lines.append(text)
                        }
                    }
                }
                if !lines.isEmpty { return lines.joined(separator: "\n") }
            }
        }
        return nil
    }

    private static func parseStructuredActionItems(_ raw: Any) -> [ActionItem] {
        var items: [ActionItem] = []
        if let arr = raw as? [Any] {
            for elem in arr {
                if let str = elem as? String {
                    let t = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { items.append(ActionItem(text: t)) }
                } else if let dict = elem as? [String: Any] {
                    guard let text = firstNonEmptyString(dict, keys: ["text", "title", "description", "content", "task"]) else {
                        continue
                    }
                    let completed = (dict["completed"] as? Bool)
                        ?? (dict["done"] as? Bool)
                        ?? (dict["checked"] as? Bool)
                        ?? false
                    let owner = firstNonEmptyString(dict, keys: ["owner", "assignee", "person"])
                    items.append(ActionItem(text: text, completed: completed, owner: owner))
                }
            }
        } else if let str = raw as? String {
            items.append(contentsOf: parseActionItemsField(str))
        }
        return items
    }

    private static func parseActionItemsField(_ raw: String?) -> [ActionItem] {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return [] }
        if raw.hasPrefix("["),
           let data = raw.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) {
            return parseStructuredActionItems(parsed)
        }
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var items: [ActionItem] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let nsRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let match = checkboxRegex.firstMatch(in: trimmed, options: [], range: nsRange),
               let stateRange = Range(match.range(at: 1), in: trimmed),
               let bodyRange = Range(match.range(at: 2), in: trimmed) {
                items.append(ActionItem(
                    text: String(trimmed[bodyRange]),
                    completed: trimmed[stateRange].lowercased() == "x"
                ))
            } else if let match = inlineTagRegex.firstMatch(in: trimmed, options: [], range: nsRange),
                      let bodyRange = Range(match.range(at: 1), in: trimmed) {
                items.append(ActionItem(text: String(trimmed[bodyRange])))
            } else if let match = bulletRegex.firstMatch(in: trimmed, options: [], range: nsRange),
                      let bodyRange = Range(match.range(at: 1), in: trimmed) {
                items.append(ActionItem(text: String(trimmed[bodyRange])))
            } else if lines.count == 1 && trimmed.contains(";") {
                for part in trimmed.split(separator: ";") {
                    let p = part.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !p.isEmpty { items.append(ActionItem(text: p)) }
                }
            } else {
                items.append(ActionItem(text: trimmed))
            }
        }
        return items
    }

    private static func parseDelimitedOrJSONList(_ raw: String?) -> [String] {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return [] }
        if raw.hasPrefix("["),
           let data = raw.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [Any] {
            var out: [String] = []
            for elem in arr {
                if let s = elem as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    out.append(s.trimmingCharacters(in: .whitespacesAndNewlines))
                } else if let d = elem as? [String: Any],
                          let name = firstNonEmptyString(d, keys: ["name", "email", "title"]) {
                    out.append(name)
                }
            }
            return out
        }
        let separators = CharacterSet(charactersIn: ",;\n")
        return raw.components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func encodeStringListJSON(_ values: [String]) -> String? {
        guard !values.isEmpty else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Export File Discovery

    private enum ExportFileKind {
        case csv
        case markdown
    }

    private struct DiscoveredExportFile {
        let url: URL
        let kind: ExportFileKind
        let size: Int64
        let mtimeNS: Int64
    }

    private static func statRegularFile(_ url: URL) -> (size: Int64, mtimeNS: Int64)? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        let mtimeNS = Int64(st.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_mtimespec.tv_nsec)
        return (Int64(st.st_size), mtimeNS)
    }

    /// True if a filename in `~/Downloads` is an official Granola CSV export (`granola*.csv`, case-insensitive).
    public static func isAllowedDownloadsExportFilename(_ filename: String) -> Bool {
        let lower = filename.lowercased()
        return lower.hasPrefix("granola") && lower.hasSuffix(".csv")
    }

    private static func discoverExportFiles(config: Config) -> [DiscoveredExportFile] {
        let fm = FileManager.default
        var files: [DiscoveredExportFile] = []
        var seenPaths: Set<String> = []

        func scanDirectory(_ dir: URL, depth: Int) {
            guard depth <= 3 else { return }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { return }
            guard let entries = try? fm.contentsOfDirectory(atPath: dir.path).sorted() else { return }
            for name in entries where !name.isEmpty && !name.hasPrefix(".") {
                let child = dir.appendingPathComponent(name)
                var childIsDir: ObjCBool = false
                guard fm.fileExists(atPath: child.path, isDirectory: &childIsDir) else { continue }
                if childIsDir.boolValue {
                    scanDirectory(child, depth: depth + 1)
                    continue
                }
                let ext = child.pathExtension.lowercased()
                let kind: ExportFileKind
                if ext == "csv" {
                    kind = .csv
                } else if ext == "md" || ext == "markdown" {
                    kind = .markdown
                } else {
                    continue
                }
                let std = child.standardizedFileURL.path
                guard seenPaths.insert(std).inserted, let st = statRegularFile(child), st.size > 0 else {
                    continue
                }
                files.append(DiscoveredExportFile(url: child.standardizedFileURL, kind: kind, size: st.size, mtimeNS: st.mtimeNS))
            }
        }

        for dir in config.exportDirs {
            scanDirectory(dir, depth: 0)
        }

        // Strict safety rule: in ~/Downloads, ONLY scan top-level files matching case-insensitive `granola*.csv`.
        if let downloads = config.downloadsDir {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: downloads.path, isDirectory: &isDir), isDir.boolValue,
               let entries = try? fm.contentsOfDirectory(atPath: downloads.path).sorted() {
                for name in entries where !name.hasPrefix(".") && isAllowedDownloadsExportFilename(name) {
                    let child = downloads.appendingPathComponent(name)
                    let std = child.standardizedFileURL.path
                    guard seenPaths.insert(std).inserted, let st = statRegularFile(child), st.size > 0 else {
                        continue
                    }
                    files.append(DiscoveredExportFile(url: child.standardizedFileURL, kind: .csv, size: st.size, mtimeNS: st.mtimeNS))
                }
            }
        }

        // Process newest export files first so recent notes land immediately within budget.
        return files.sorted { lhs, rhs in
            if lhs.mtimeNS != rhs.mtimeNS { return lhs.mtimeNS > rhs.mtimeNS }
            return lhs.url.path < rhs.url.path
        }
    }

    // MARK: - Incremental Sync

    public static func sync(
        config: Config = loadConfig(),
        destination: URL,
        device: DeviceIdentity,
        timeBudget: TimeInterval = 5.0,
        fullScan: Bool = false,
        transport: HTTPTransport? = nil
    ) throws -> Report {
        let started = DispatchTime.now().uptimeNanoseconds
        let deadline = Deadline(started: started, seconds: max(0.5, timeBudget))
        let httpTransport = transport ?? defaultHTTPTransport

        let exportFiles = discoverExportFiles(config: config)
        let hasAPI = (config.apiKey != nil)
        let hasExports = !exportFiles.isEmpty

        let sourceMode: String
        switch (hasAPI, hasExports) {
        case (true, true): sourceMode = "api+export"
        case (true, false): sourceMode = "api"
        case (false, true): sourceMode = "export"
        case (false, false): sourceMode = "none"
        }

        func makeReport(
            _ status: String,
            notesScanned: Int = 0,
            notesChanged: Int = 0,
            actionItemsSaved: Int = 0,
            filesScanned: Int = 0,
            hasMore: Bool = false
        ) -> Report {
            Report(
                status: status,
                sourceMode: sourceMode,
                notesScanned: notesScanned,
                notesChanged: notesChanged,
                actionItemsSaved: actionItemsSaved,
                filesScanned: filesScanned,
                hasMore: hasMore,
                elapsedMS: Int64((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
            )
        }

        // When neither API key nor any export CSV/MD file exists, return cleanly without creating an empty DB.
        guard hasAPI || hasExports else {
            return makeReport("unconfigured")
        }

        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let output = try Connection(destination, deadline: deadline)
        chmod(destination.path, 0o600)
        let schema = try output.integer("PRAGMA user_version")
        guard (0...1).contains(schema) else {
            throw StorageError("Unsupported Granola archive schema \(schema)")
        }

        try output.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; BEGIN IMMEDIATE")
        var existingFileCursors: [String: (mtimeNS: Int64, size: Int64)] = [:]
        var existingNoteUpdatedMS: [String: Int64] = [:]
        var apiUpdatedAfter: String?
        do {
            try output.exec("""
                CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS granola_export_files(
                    path TEXT PRIMARY KEY,
                    mtime_ns INTEGER NOT NULL,
                    size INTEGER NOT NULL,
                    updated_ms INTEGER NOT NULL
                );
                CREATE TABLE IF NOT EXISTS granola_notes(
                    note_id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    created_ms INTEGER NOT NULL,
                    updated_ms INTEGER NOT NULL,
                    calendar_event_id TEXT,
                    attendees_json TEXT,
                    folders_json TEXT,
                    summary_md TEXT,
                    notes_md TEXT,
                    transcript_text TEXT,
                    link TEXT,
                    ingest_source TEXT NOT NULL,
                    origin TEXT,
                    action_item_count INTEGER NOT NULL,
                    first_imported_ms INTEGER NOT NULL,
                    local_updated_ms INTEGER NOT NULL
                );
                CREATE INDEX IF NOT EXISTS granola_notes_created ON granola_notes(created_ms);
                CREATE INDEX IF NOT EXISTS granola_notes_updated ON granola_notes(updated_ms);
                CREATE TABLE IF NOT EXISTS granola_action_items(
                    note_id TEXT NOT NULL,
                    item_index INTEGER NOT NULL,
                    text TEXT NOT NULL,
                    completed INTEGER NOT NULL,
                    owner TEXT,
                    created_ms INTEGER NOT NULL,
                    PRIMARY KEY(note_id, item_index)
                );
                CREATE INDEX IF NOT EXISTS granola_action_items_created ON granola_action_items(created_ms);
                """)

            let recordedOwner = try output.strings("SELECT value FROM meta WHERE key='device_uuid'").first
            guard recordedOwner == nil || recordedOwner == device.uuid else {
                throw StorageError("Granola archive belongs to another device")
            }

            let initMeta = try output.prepare(
                "INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value"
            )
            defer { sqlite3_finalize(initMeta) }
            for (k, v) in [("device_uuid", device.uuid), ("device_name", device.name), ("source_mode", sourceMode)] {
                sqlite3_reset(initMeta); sqlite3_clear_bindings(initMeta)
                try output.bind(initMeta, [k, v]); _ = try output.step(initMeta)
            }

            if !fullScan {
                let fileStmt = try output.prepare("SELECT path, mtime_ns, size FROM granola_export_files")
                defer { sqlite3_finalize(fileStmt) }
                while try output.step(fileStmt) {
                    if let path = readText(fileStmt, 0) {
                        existingFileCursors[path] = (sqlite3_column_int64(fileStmt, 1), sqlite3_column_int64(fileStmt, 2))
                    }
                }
                let noteStmt = try output.prepare("SELECT note_id, updated_ms FROM granola_notes")
                defer { sqlite3_finalize(noteStmt) }
                while try output.step(noteStmt) {
                    if let id = readText(noteStmt, 0) {
                        existingNoteUpdatedMS[id] = sqlite3_column_int64(noteStmt, 1)
                    }
                }
                apiUpdatedAfter = try output.strings("SELECT value FROM meta WHERE key='api_updated_after'").first
            }

            if schema < 1 {
                try output.exec("PRAGMA user_version=1")
            }
            try output.exec("COMMIT")
        } catch {
            try? output.exec("ROLLBACK")
            throw error
        }

        let upsertNote = try output.prepare("""
            INSERT INTO granola_notes(
                note_id, title, created_ms, updated_ms, calendar_event_id,
                attendees_json, folders_json, summary_md, notes_md, transcript_text,
                link, ingest_source, origin, action_item_count, first_imported_ms, local_updated_ms
            ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(note_id) DO UPDATE SET
                title=excluded.title,
                created_ms=excluded.created_ms,
                updated_ms=excluded.updated_ms,
                calendar_event_id=COALESCE(excluded.calendar_event_id, granola_notes.calendar_event_id),
                attendees_json=COALESCE(excluded.attendees_json, granola_notes.attendees_json),
                folders_json=COALESCE(excluded.folders_json, granola_notes.folders_json),
                summary_md=COALESCE(excluded.summary_md, granola_notes.summary_md),
                notes_md=COALESCE(excluded.notes_md, granola_notes.notes_md),
                transcript_text=COALESCE(excluded.transcript_text, granola_notes.transcript_text),
                link=COALESCE(excluded.link, granola_notes.link),
                ingest_source=excluded.ingest_source,
                origin=excluded.origin,
                action_item_count=excluded.action_item_count,
                local_updated_ms=excluded.local_updated_ms
            WHERE granola_notes.title <> excluded.title
               OR granola_notes.updated_ms <> excluded.updated_ms
               OR COALESCE(granola_notes.summary_md, '') <> COALESCE(excluded.summary_md, granola_notes.summary_md, '')
               OR COALESCE(granola_notes.notes_md, '') <> COALESCE(excluded.notes_md, granola_notes.notes_md, '')
               OR COALESCE(granola_notes.transcript_text, '') <> COALESCE(excluded.transcript_text, granola_notes.transcript_text, '')
               OR COALESCE(granola_notes.attendees_json, '') <> COALESCE(excluded.attendees_json, granola_notes.attendees_json, '')
               OR COALESCE(granola_notes.folders_json, '') <> COALESCE(excluded.folders_json, granola_notes.folders_json, '')
               OR COALESCE(granola_notes.link, '') <> COALESCE(excluded.link, granola_notes.link, '')
               OR granola_notes.action_item_count <> excluded.action_item_count
            """)
        defer { sqlite3_finalize(upsertNote) }

        let deleteActions = try output.prepare("DELETE FROM granola_action_items WHERE note_id = ?")
        defer { sqlite3_finalize(deleteActions) }

        let insertAction = try output.prepare("""
            INSERT INTO granola_action_items(
                note_id, item_index, text, completed, owner, created_ms
            ) VALUES(?,?,?,?,?,?)
            """)
        defer { sqlite3_finalize(insertAction) }

        let upsertExportFile = try output.prepare("""
            INSERT INTO granola_export_files(path, mtime_ns, size, updated_ms)
            VALUES(?,?,?,?)
            ON CONFLICT(path) DO UPDATE SET
                mtime_ns=excluded.mtime_ns,
                size=excluded.size,
                updated_ms=excluded.updated_ms
            """)
        defer { sqlite3_finalize(upsertExportFile) }

        let metaStmt = try output.prepare(
            "INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value"
        )
        defer { sqlite3_finalize(metaStmt) }
        func setMeta(_ key: String, _ value: String) throws {
            sqlite3_reset(metaStmt); sqlite3_clear_bindings(metaStmt)
            try output.bind(metaStmt, [key, value]); _ = try output.step(metaStmt)
        }

        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
        var notesScanned = 0
        var notesChanged = 0
        var actionItemsSaved = 0
        var filesScanned = 0
        var hasMore = false
        var finalStatus = "imported"

        func saveNote(_ note: ParsedNote) throws {
            notesScanned += 1
            sqlite3_reset(upsertNote); sqlite3_clear_bindings(upsertNote)
            try output.bind(upsertNote, [
                note.noteID,
                note.title,
                note.createdMS,
                note.updatedMS,
                note.calendarEventID,
                note.attendeesJSON,
                note.foldersJSON,
                note.summaryMD,
                note.notesMD,
                note.transcriptText,
                note.link,
                note.ingestSource,
                note.origin,
                Int64(note.actionItems.count),
                nowMS,
                nowMS,
            ])
            _ = try output.step(upsertNote)
            let changed = Int(sqlite3_changes(output.db))
            if changed > 0 {
                notesChanged += changed
                sqlite3_reset(deleteActions); sqlite3_clear_bindings(deleteActions)
                try output.bind(deleteActions, [note.noteID])
                _ = try output.step(deleteActions)

                for (idx, item) in note.actionItems.enumerated() {
                    sqlite3_reset(insertAction); sqlite3_clear_bindings(insertAction)
                    try output.bind(insertAction, [
                        note.noteID,
                        Int64(idx),
                        item.text,
                        item.completed ? Int64(1) : Int64(0),
                        item.owner,
                        note.createdMS,
                    ])
                    _ = try output.step(insertAction)
                    actionItemsSaved += 1
                }
            }
            existingNoteUpdatedMS[note.noteID] = max(existingNoteUpdatedMS[note.noteID] ?? 0, note.updatedMS)
        }

        // MARK: Path B — Bulk CSV & Markdown/YAML Export Folders
        for (idx, file) in exportFiles.enumerated() {
            if idx > 0 && deadline.remainingSeconds < 0.25 {
                hasMore = true
                break
            }
            filesScanned += 1
            if !fullScan, let prior = existingFileCursors[file.url.path],
               prior.mtimeNS == file.mtimeNS && prior.size == file.size {
                continue
            }
            guard let text = try? String(contentsOf: file.url, encoding: .utf8) else {
                continue
            }
            let fileMtimeMS = file.mtimeNS / 1_000_000
            let parsedNotes: [ParsedNote]
            switch file.kind {
            case .csv:
                parsedNotes = parseCSVExport(text, fileURL: file.url, fileMtimeMS: fileMtimeMS)
            case .markdown:
                if let note = parseMarkdownExport(text, fileURL: file.url, fileMtimeMS: fileMtimeMS) {
                    parsedNotes = [note]
                } else {
                    parsedNotes = []
                }
            }

            try output.exec("BEGIN IMMEDIATE")
            do {
                for note in parsedNotes {
                    try saveNote(note)
                }
                sqlite3_reset(upsertExportFile); sqlite3_clear_bindings(upsertExportFile)
                try output.bind(upsertExportFile, [file.url.path, file.mtimeNS, file.size, nowMS])
                _ = try output.step(upsertExportFile)
                try output.exec("COMMIT")
            } catch {
                try? output.exec("ROLLBACK")
                throw error
            }
        }

        // MARK: Path A — Official Granola Public REST API v1
        if let apiKey = config.apiKey, !hasMore {
            var cursor: String?
            var seenCursors: Set<String> = []
            var maxSeenAPIUpdatedMS: Int64 = 0
            var apiCompletedAllPages = true
            let maxPages = 50

            pageLoop: for pageIdx in 0..<maxPages {
                if pageIdx > 0 && deadline.remainingSeconds < 0.3 {
                    hasMore = true
                    apiCompletedAllPages = false
                    break
                }

                var queryItems = [URLQueryItem(name: "page_size", value: String(config.pageSize))]
                if let cursor, !cursor.isEmpty {
                    queryItems.append(URLQueryItem(name: "cursor", value: cursor))
                }
                if !fullScan, let apiUpdatedAfter, !apiUpdatedAfter.isEmpty {
                    queryItems.append(URLQueryItem(name: "updated_after", value: apiUpdatedAfter))
                }

                let listReq = try makeAPIRequest(
                    baseURL: config.apiBaseURL,
                    noteID: nil,
                    queryItems: queryItems,
                    apiKey: apiKey,
                    timeout: min(10.0, max(1.0, deadline.remainingSeconds))
                )

                let listData: Data
                let listStatus: Int
                do {
                    let resp = try httpTransport(listReq)
                    listData = resp.0
                    listStatus = resp.1
                } catch {
                    throw StorageError("Granola API request failed: \(redactToken(String(describing: error), token: apiKey))")
                }

                if listStatus == 401 || listStatus == 403 {
                    finalStatus = "auth_error"
                    apiCompletedAllPages = false
                    break
                }
                if listStatus == 429 {
                    finalStatus = "rate_limited"
                    hasMore = true
                    apiCompletedAllPages = false
                    break
                }
                guard (200...299).contains(listStatus) else {
                    let snippet = redactToken(String(decoding: listData.prefix(256), as: UTF8.self), token: apiKey)
                    throw StorageError("Granola API list returned HTTP \(listStatus): \(snippet)")
                }

                let parsedList = try JSONSerialization.jsonObject(with: listData)
                let rawNotes: [[String: Any]]
                var nextCursor: String?
                var pageHasMore = false

                if let dict = parsedList as? [String: Any] {
                    let arr = (dict["notes"] as? [[String: Any]])
                        ?? (dict["data"] as? [[String: Any]])
                        ?? (dict["items"] as? [[String: Any]])
                        ?? []
                    rawNotes = arr
                    let pagination = dict["pagination"] as? [String: Any]
                    let rawNext = (dict["next_cursor"] as? String)
                        ?? (pagination?["next_cursor"] as? String)
                        ?? (dict["cursor"] as? String)
                    if let rawNext, !rawNext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        nextCursor = rawNext
                    }
                    pageHasMore = (dict["has_more"] as? Bool)
                        ?? (pagination?["has_more"] as? Bool)
                        ?? (nextCursor != nil)
                } else if let arr = parsedList as? [[String: Any]] {
                    rawNotes = arr
                } else {
                    rawNotes = []
                }

                var fetchedPageNotes: [ParsedNote] = []
                for summaryObj in rawNotes {
                    guard let noteID = firstNonEmptyString(summaryObj, keys: ["id", "note_id", "document_id", "uuid"]) else {
                        continue
                    }
                    let summaryUpdatedMS = parseTimestampMS(summaryObj["updated_at"])
                        ?? parseTimestampMS(summaryObj["updatedAt"])
                        ?? parseTimestampMS(summaryObj["created_at"])
                        ?? parseTimestampMS(summaryObj["createdAt"])
                        ?? 0
                    if summaryUpdatedMS > maxSeenAPIUpdatedMS {
                        maxSeenAPIUpdatedMS = summaryUpdatedMS
                    }

                    // Incremental skip: avoid redundant detail fetch when local copy is already up to date.
                    if !fullScan,
                       let existingMS = existingNoteUpdatedMS[noteID],
                       summaryUpdatedMS > 0 && existingMS >= summaryUpdatedMS {
                        continue
                    }

                    let detailCutoff = min(1.5, max(0.25, timeBudget * 0.2))
                    if !fetchedPageNotes.isEmpty && deadline.remainingSeconds < detailCutoff {
                        hasMore = true
                        apiCompletedAllPages = false
                        break
                    }

                    func commitFetchedPageNotes() {
                        guard !fetchedPageNotes.isEmpty else { return }
                        do {
                            try output.exec("BEGIN IMMEDIATE")
                            for note in fetchedPageNotes { try saveNote(note) }
                            try output.exec("COMMIT")
                            fetchedPageNotes.removeAll()
                        } catch {
                            try? output.exec("ROLLBACK")
                        }
                    }

                    var detailQuery: [URLQueryItem] = []
                    if config.includeTranscript {
                        detailQuery.append(URLQueryItem(name: "include", value: "transcript"))
                    }
                    let detailReq = try makeAPIRequest(
                        baseURL: config.apiBaseURL,
                        noteID: noteID,
                        queryItems: detailQuery,
                        apiKey: apiKey,
                        timeout: min(10.0, max(3.0, deadline.remainingSeconds))
                    )

                    let detailData: Data
                    let detailStatus: Int
                    do {
                        let resp = try httpTransport(detailReq)
                        detailData = resp.0
                        detailStatus = resp.1
                    } catch {
                        commitFetchedPageNotes()
                        throw StorageError("Granola API detail request failed: \(redactToken(String(describing: error), token: apiKey))")
                    }

                    if detailStatus == 401 || detailStatus == 403 {
                        finalStatus = "auth_error"
                        apiCompletedAllPages = false
                        break
                    }
                    if detailStatus == 429 {
                        finalStatus = "rate_limited"
                        hasMore = true
                        apiCompletedAllPages = false
                        break
                    }
                    if detailStatus == 404 {
                        // Skip deleted/vanished note cleanly instead of aborting the whole page.
                        continue
                    }
                    guard (200...299).contains(detailStatus) else {
                        commitFetchedPageNotes()
                        let snippet = redactToken(String(decoding: detailData.prefix(256), as: UTF8.self), token: apiKey)
                        throw StorageError("Granola API detail returned HTTP \(detailStatus): \(snippet)")
                    }

                    if let detailObj = (try? JSONSerialization.jsonObject(with: detailData)) as? [String: Any] {
                        let payload = (detailObj["note"] as? [String: Any])
                            ?? (detailObj["data"] as? [String: Any])
                            ?? detailObj
                        var merged = summaryObj
                        for (k, v) in payload { merged[k] = v }
                        if let parsed = parseAPINoteJSON(merged, fallbackNowMS: nowMS) {
                            if parsed.updatedMS > maxSeenAPIUpdatedMS {
                                maxSeenAPIUpdatedMS = parsed.updatedMS
                            }
                            fetchedPageNotes.append(parsed)
                        }
                    }
                }

                if !fetchedPageNotes.isEmpty {
                    try output.exec("BEGIN IMMEDIATE")
                    do {
                        for note in fetchedPageNotes {
                            try saveNote(note)
                        }
                        try output.exec("COMMIT")
                    } catch {
                        try? output.exec("ROLLBACK")
                        throw error
                    }
                }

                if finalStatus != "imported" || hasMore {
                    break pageLoop
                }
                if pageHasMore, let nextCursor, seenCursors.insert(nextCursor).inserted {
                    if pageIdx == maxPages - 1 {
                        hasMore = true
                        apiCompletedAllPages = false
                        break pageLoop
                    }
                    cursor = nextCursor
                } else {
                    break pageLoop
                }
            }

            if apiCompletedAllPages && finalStatus == "imported" && !hasMore && maxSeenAPIUpdatedMS > 0 {
                // Keep a 60s safety overlap so notes edited during pagination or sub-ms rounding are never skipped;
                // existingNoteUpdatedMS already skips unchanged notes with 0 extra detail GETs.
                let cursorMS = max(0, maxSeenAPIUpdatedMS - 60_000)
                try? output.exec("BEGIN IMMEDIATE")
                try? setMeta("api_updated_after", formatISO8601(cursorMS))
                try? output.exec("COMMIT")
            }
        }

        try? output.exec("BEGIN IMMEDIATE")
        try? setMeta("last_sync_ms", String(nowMS))
        try? setMeta("last_status", finalStatus)
        try? setMeta("source_mode", sourceMode)
        try? output.exec("COMMIT")

        return makeReport(
            finalStatus,
            notesScanned: notesScanned,
            notesChanged: notesChanged,
            actionItemsSaved: actionItemsSaved,
            filesScanned: filesScanned,
            hasMore: hasMore
        )
    }

    // MARK: - Local SQLite Helpers

    private static func readText(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(statement, index) else { return nil }
        let bytes = sqlite3_column_bytes(statement, index)
        return String(decoding: UnsafeBufferPointer(start: ptr, count: Int(bytes)), as: UTF8.self)
    }

    private final class Deadline {
        let end: UInt64
        init(started: UInt64, seconds: TimeInterval) {
            end = started + UInt64(seconds * 1_000_000_000)
        }
        var expired: Bool { DispatchTime.now().uptimeNanoseconds >= end }
        var remainingSeconds: TimeInterval {
            let now = DispatchTime.now().uptimeNanoseconds
            guard end > now else { return 0 }
            return Double(end - now) / 1_000_000_000.0
        }
    }

    private final class Connection {
        var db: OpaquePointer?
        let deadline: Deadline
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        init(_ path: URL, deadline: Deadline) throws {
            self.deadline = deadline
            let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
            let result = sqlite3_open_v2(path.path, &db, flags, nil)
            guard result == SQLITE_OK else {
                let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
                sqlite3_close(db); db = nil
                throw StorageError("Granola archive database: \(message) (\(result))")
            }
            // Do NOT arm sqlite3_progress_handler on the local output DB: HTTP page/detail fetches
            // already enforce `deadline.remainingSeconds`, and letting SQLite interrupt a COMMIT
            // right after a slow HTTP call finishes throws away freshly downloaded notes (SQLITE_INTERRUPT 9).
            sqlite3_busy_timeout(db, 300)
        }
        deinit { sqlite3_close_v2(db) }

        func check(_ code: Int32) throws {
            guard code == SQLITE_OK else {
                throw StorageError("Granola archive database: \(String(cString: sqlite3_errmsg(db))) (\(code))")
            }
        }
        func exec(_ sql: String) throws { try check(sqlite3_exec(db, sql, nil, nil, nil)) }
        func prepare(_ sql: String) throws -> OpaquePointer {
            var statement: OpaquePointer?
            try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil))
            return statement!
        }
        func strings(_ sql: String, column: Int32 = 0) throws -> [String] {
            let statement = try prepare(sql); defer { sqlite3_finalize(statement) }
            var result: [String] = []
            while try step(statement) {
                if let ptr = sqlite3_column_text(statement, column) {
                    result.append(String(cString: ptr))
                }
            }
            return result
        }
        func integer(_ sql: String) throws -> Int64 {
            let statement = try prepare(sql); defer { sqlite3_finalize(statement) }
            return try step(statement) ? sqlite3_column_int64(statement, 0) : 0
        }
        func step(_ statement: OpaquePointer) throws -> Bool {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            case let error: try check(error); return false
            }
        }
        func bind(_ statement: OpaquePointer, _ values: [Any?]) throws {
            for (offset, value) in values.enumerated() {
                let index = Int32(offset + 1), result: Int32
                if let text = value as? String { result = sqlite3_bind_text(statement, index, text, -1, transient) }
                else if let num = value as? Int64 { result = sqlite3_bind_int64(statement, index, num) }
                else if let num = value as? Int { result = sqlite3_bind_int64(statement, index, Int64(num)) }
                else if let num = value as? Double { result = sqlite3_bind_double(statement, index, num) }
                else { result = sqlite3_bind_null(statement, index) }
                try check(result)
            }
        }
    }
}
