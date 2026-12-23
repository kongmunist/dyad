import CSQLite
import Darwin
import Foundation

/// Read-only, official-pathway incremental archive collector for Bee (by Amazon) wearable data.
///
/// Uses the official Bee CLI (`@beeai/cli` / native `bee` binary), which handles Bee Private Compute
/// attestation and authenticated session storage natively:
/// - Initial resumable backfill across conversations (with full speaker-labeled transcriptions/utterances),
///   daily summaries, facts (confirmed + unconfirmed), todos, journals, insights, and location visits.
/// - Incremental daily updates via `bee changed --cursor <cursor> --json` (which returns updated
///   conversations with utterances, dailies, facts, todos, and journals in one request) plus recent
///   insights and location visits.
///
/// Stores normalized records in `<device>/bee/bee.sqlite` (`user_version = 1`).
public enum BeeArchive {
    public static let defaultConfigURL: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ActivityTracker/runtime/bee-config.json")

    /// Injectable CLI transport returning `(stdout, stderr, exitStatus)`.
    public typealias CLITransport = (_ executable: URL, _ arguments: [String], _ timeout: TimeInterval) throws -> (Data, Data, Int32)

    public struct Config: Equatable {
        public var cliPath: String?
        public var includeTranscripts: Bool
        public var includeLocations: Bool
        public var pageSize: Int

        public init(
            cliPath: String? = nil,
            includeTranscripts: Bool = true,
            includeLocations: Bool = true,
            pageSize: Int = 50
        ) {
            let trimmed = cliPath?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.cliPath = (trimmed?.isEmpty == false) ? trimmed : nil
            self.includeTranscripts = includeTranscripts
            self.includeLocations = includeLocations
            self.pageSize = max(1, min(pageSize, 100))
        }
    }

    public struct Report: Codable, Equatable {
        public let status: String
        public let mode: String
        public let stage: String
        public let conversationsSaved: Int
        public let utterancesSaved: Int
        public let dailiesSaved: Int
        public let factsSaved: Int
        public let todosSaved: Int
        public let journalsSaved: Int
        public let insightsSaved: Int
        public let locationsSaved: Int
        public let hasMore: Bool
        public let elapsedMS: Int64

        public init(
            status: String,
            mode: String = "none",
            stage: String = "none",
            conversationsSaved: Int = 0,
            utterancesSaved: Int = 0,
            dailiesSaved: Int = 0,
            factsSaved: Int = 0,
            todosSaved: Int = 0,
            journalsSaved: Int = 0,
            insightsSaved: Int = 0,
            locationsSaved: Int = 0,
            hasMore: Bool = false,
            elapsedMS: Int64 = 0
        ) {
            self.status = status
            self.mode = mode
            self.stage = stage
            self.conversationsSaved = conversationsSaved
            self.utterancesSaved = utterancesSaved
            self.dailiesSaved = dailiesSaved
            self.factsSaved = factsSaved
            self.todosSaved = todosSaved
            self.journalsSaved = journalsSaved
            self.insightsSaved = insightsSaved
            self.locationsSaved = locationsSaved
            self.hasMore = hasMore
            self.elapsedMS = elapsedMS
        }
    }

    public struct SyncState: Equatable {
        public let backfillStage: String?
        public let lastSyncMS: Int64?

        public var isBackfillComplete: Bool { backfillStage == "done" }
    }

    // MARK: - Configuration & CLI discovery

    public static func loadConfig(
        configURL: URL = defaultConfigURL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        cliPathOverride: String? = nil,
        includeTranscriptsOverride: Bool? = nil,
        includeLocationsOverride: Bool? = nil
    ) -> Config {
        var cliPath: String?
        var includeTranscripts = true
        var includeLocations = true
        var pageSize = 50

        if let data = try? Data(contentsOf: configURL),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let s = nonEmptyString(obj["cli_path"] ?? obj["cliPath"]) {
                cliPath = expandPath(s)
            }
            if let b = obj["include_transcripts"] as? Bool { includeTranscripts = b }
            else if let b = obj["includeTranscripts"] as? Bool { includeTranscripts = b }
            if let b = obj["include_locations"] as? Bool { includeLocations = b }
            else if let b = obj["includeLocations"] as? Bool { includeLocations = b }
            if let n = intValue(obj["page_size"] ?? obj["pageSize"]) { pageSize = n }
        }

        if let envPath = nonEmptyString(environment["BEE_CLI_PATH"]) {
            cliPath = expandPath(envPath)
        }
        if let override = nonEmptyString(cliPathOverride) {
            cliPath = expandPath(override)
        }
        if let inc = includeTranscriptsOverride { includeTranscripts = inc }
        if let loc = includeLocationsOverride { includeLocations = loc }

        return Config(
            cliPath: cliPath,
            includeTranscripts: includeTranscripts,
            includeLocations: includeLocations,
            pageSize: pageSize
        )
    }

    /// Resolve the Bee CLI binary, preferring the standalone native Mach-O binary bundled inside
    /// `@beeai/cli` so scheduled LaunchAgent runs work cleanly without nvm or Node on `PATH`.
    public static func resolveCLI(
        config: Config = Config(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        let fm = FileManager.default
        func isExecutable(_ url: URL) -> Bool {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue && fm.isExecutableFile(atPath: url.path)
        }

        if let explicit = config.cliPath {
            let url = URL(fileURLWithPath: expandPath(explicit))
            if isExecutable(url) { return resolveNativeIfWrapper(url) ?? url }
            return nil
        }

        #if arch(arm64)
        let platformDir = "mac-arm64"
        #else
        let platformDir = "mac-x64"
        #endif

        // 1. Prefer standalone native Mach-O binaries in nvm installations (newest node version first).
        let nvmRoot = homeDirectory.appendingPathComponent(".nvm/versions/node", isDirectory: true)
        if let versions = try? fm.contentsOfDirectory(at: nvmRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            let sorted = versions.sorted { compareVersionNames($0.lastPathComponent, $1.lastPathComponent) }
            for verDir in sorted {
                let native = verDir.appendingPathComponent("lib/node_modules/@beeai/cli/dist/platforms/\(platformDir)/bee")
                if isExecutable(native) { return native }
            }
            for verDir in sorted {
                let bin = verDir.appendingPathComponent("bin/bee")
                if isExecutable(bin) { return resolveNativeIfWrapper(bin) ?? bin }
            }
        }

        // 2. Homebrew / global npm / Volta / fnm / ~/.local standalone native binaries.
        let globalNativeCandidates: [URL] = [
            URL(fileURLWithPath: "/opt/homebrew/lib/node_modules/@beeai/cli/dist/platforms/\(platformDir)/bee"),
            URL(fileURLWithPath: "/usr/local/lib/node_modules/@beeai/cli/dist/platforms/\(platformDir)/bee"),
            homeDirectory.appendingPathComponent(".npm-global/lib/node_modules/@beeai/cli/dist/platforms/\(platformDir)/bee"),
            homeDirectory.appendingPathComponent(".volta/tools/image/packages/@beeai/cli/lib/node_modules/@beeai/cli/dist/platforms/\(platformDir)/bee"),
        ]
        for url in globalNativeCandidates where isExecutable(url) {
            return url
        }

        // 3. Standard bin directories + PATH.
        var binDirs: [String] = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            homeDirectory.appendingPathComponent(".local/bin").path,
            homeDirectory.appendingPathComponent(".npm-global/bin").path,
            homeDirectory.appendingPathComponent(".volta/bin").path,
        ]
        if let pathEnv = environment["PATH"] {
            for entry in pathEnv.split(separator: ":").map(String.init) where !entry.isEmpty && !binDirs.contains(entry) {
                binDirs.append(entry)
            }
        }
        for dir in binDirs {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent("bee")
            if isExecutable(candidate) {
                return resolveNativeIfWrapper(candidate) ?? candidate
            }
        }
        return nil
    }

    /// If `candidate` is the `@beeai/cli/bin/bee.js` Node wrapper symlink, unwrap it to the sibling
    /// native `dist/platforms/mac-<arch>/bee` binary so execution does not depend on `node` in `PATH`.
    private static func resolveNativeIfWrapper(_ candidate: URL) -> URL? {
        let resolved = candidate.resolvingSymlinksInPath()
        guard resolved.lastPathComponent == "bee.js" else { return nil }
        #if arch(arm64)
        let platformDir = "mac-arm64"
        #else
        let platformDir = "mac-x64"
        #endif
        let native = resolved
            .deletingLastPathComponent() // bin/
            .deletingLastPathComponent() // @beeai/cli/
            .appendingPathComponent("dist/platforms/\(platformDir)/bee")
        return FileManager.default.isExecutableFile(atPath: native.path) ? native : nil
    }

    private static func compareVersionNames(_ lhs: String, _ rhs: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            let trimmed = s.hasPrefix("v") ? String(s.dropFirst()) : s
            return trimmed.split(separator: ".").map { Int($0) ?? 0 }
        }
        let a = parts(lhs), b = parts(rhs)
        for i in 0..<max(a.count, b.count) {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv { return av > bv }
        }
        return lhs > rhs
    }

    // MARK: - Sync state inspection (for daily scheduler)

    /// Read lightweight scheduling metadata (`backfill_stage`, `last_sync_ms`) from an existing Bee archive.
    public static func readSyncState(at destination: URL) -> SyncState? {
        guard FileManager.default.fileExists(atPath: destination.path) else { return nil }
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(destination.path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)

        var stage: String?
        var lastSyncMS: Int64?
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT key, value FROM meta WHERE key IN ('backfill_stage', 'last_sync_ms')", -1, &stmt, nil) == SQLITE_OK,
           let stmt {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let kPtr = sqlite3_column_text(stmt, 0),
                      let vPtr = sqlite3_column_text(stmt, 1) else { continue }
                let k = String(cString: kPtr)
                let v = String(cString: vPtr)
                if k == "backfill_stage" { stage = v }
                else if k == "last_sync_ms" { lastSyncMS = Int64(v) }
            }
        }
        return SyncState(backfillStage: stage, lastSyncMS: lastSyncMS)
    }

    // MARK: - Default CLI transport

    private static let maxCLIOutputBytes = 32 * 1024 * 1024

    public static func defaultCLITransport(
        executable: URL,
        arguments: [String],
        timeout: TimeInterval
    ) throws -> (Data, Data, Int32) {
        let clampedTimeout = max(1.0, min(timeout, 120.0))
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments

        // Preserve HOME/USER for Bee CLI credential resolution, and prepend the binary's directory
        // to PATH in case a Node wrapper script is invoked under LaunchAgent.
        var env = ProcessInfo.processInfo.environment
        let binDir = executable.deletingLastPathComponent().path
        let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        if !existingPath.split(separator: ":").contains(Substring(binDir)) {
            env["PATH"] = "\(binDir):\(existingPath)"
        }
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let readGroup = DispatchGroup()
        let lock = NSLock()
        var outData = Data()
        var errData = Data()
        var outOverflow = false

        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { readGroup.leave() }
            let fh = outPipe.fileHandleForReading
            var buf = Data()
            while true {
                let chunk = fh.availableData
                if chunk.isEmpty { break }
                if buf.count + chunk.count > maxCLIOutputBytes {
                    lock.lock(); outOverflow = true; lock.unlock()
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                    break
                }
                buf.append(chunk)
            }
            try? fh.close()
            lock.lock(); outData = buf; lock.unlock()
        }

        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { readGroup.leave() }
            let fh = errPipe.fileHandleForReading
            var buf = Data()
            while true {
                let chunk = fh.availableData
                if chunk.isEmpty { break }
                if buf.count < 65536 {
                    buf.append(chunk.prefix(65536 - buf.count))
                }
            }
            try? fh.close()
            lock.lock(); errData = buf; lock.unlock()
        }

        let waitSem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            process.waitUntilExit()
            waitSem.signal()
        }

        var timedOut = false
        if waitSem.wait(timeout: .now() + clampedTimeout) == .timedOut {
            timedOut = true
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            _ = waitSem.wait(timeout: .now() + 2.0)
        }
        _ = readGroup.wait(timeout: .now() + 2.0)

        if timedOut {
            throw StorageError("Bee CLI command timed out (\(arguments.prefix(2).joined(separator: " ")))")
        }
        lock.lock()
        let overflow = outOverflow
        let finalOut = outData
        let finalErr = errData
        lock.unlock()
        if overflow {
            throw StorageError("Bee CLI output exceeded \(maxCLIOutputBytes) bytes")
        }
        return (finalOut, finalErr, process.terminationStatus)
    }

    // MARK: - Main sync entry point

    public static func sync(
        config: Config = loadConfig(),
        destination: URL,
        device: DeviceIdentity,
        timeBudget: TimeInterval = 20.0,
        fullScan: Bool = false,
        transport: CLITransport? = nil
    ) throws -> Report {
        let started = DispatchTime.now().uptimeNanoseconds
        let deadline = Deadline(started: started, seconds: max(1.0, timeBudget))

        func makeReport(
            _ status: String,
            mode: String = "none",
            stage: String = "none",
            conversations: Int = 0,
            utterances: Int = 0,
            dailies: Int = 0,
            facts: Int = 0,
            todos: Int = 0,
            journals: Int = 0,
            insights: Int = 0,
            locations: Int = 0,
            hasMore: Bool = false
        ) -> Report {
            Report(
                status: status,
                mode: mode,
                stage: stage,
                conversationsSaved: conversations,
                utterancesSaved: utterances,
                dailiesSaved: dailies,
                factsSaved: facts,
                todosSaved: todos,
                journalsSaved: journals,
                insightsSaved: insights,
                locationsSaved: locations,
                hasMore: hasMore,
                elapsedMS: Int64((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
            )
        }

        let cliURL: URL
        if transport != nil {
            cliURL = config.cliPath.map { URL(fileURLWithPath: expandPath($0)) } ?? URL(fileURLWithPath: "/usr/local/bin/bee")
        } else {
            guard let discovered = resolveCLI(config: config) else {
                return makeReport("cli_missing")
            }
            cliURL = discovered
        }

        let execTransport = transport ?? defaultCLITransport

        func runJSON(_ args: [String], minTimeout: TimeInterval = 10.0) throws -> Any {
            let remaining = max(minTimeout, deadline.remainingSeconds)
            let (out, err, code) = try execTransport(cliURL, args, min(remaining, 45.0))
            if code != 0 {
                let errText = String(decoding: err.isEmpty ? out : err, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if isAuthFailure(errText) {
                    throw AuthFailureError(errText)
                }
                if isRateLimited(errText) {
                    throw RateLimitedError(errText)
                }
                if isNotFound(errText) {
                    throw NotFoundError(errText)
                }
                let snippet = errText.isEmpty ? "exit \(code)" : String(errText.prefix(240))
                throw StorageError("Bee CLI failed (\(args.prefix(2).joined(separator: " "))): \(snippet)")
            }
            guard !out.isEmpty else {
                throw StorageError("Bee CLI returned empty output (\(args.prefix(2).joined(separator: " ")))")
            }
            do {
                return try JSONSerialization.jsonObject(with: out)
            } catch {
                throw StorageError("Invalid JSON from Bee CLI (\(args.prefix(2).joined(separator: " "))): \(error.localizedDescription)")
            }
        }

        // Preflight profile check: verifies authentication before creating/modifying the archive.
        let profileObj: [String: Any]
        do {
            guard let dict = try runJSON(["me", "--json"], minTimeout: 8.0) as? [String: Any] else {
                throw StorageError("Unexpected Bee profile payload")
            }
            profileObj = dict
        } catch is AuthFailureError {
            return makeReport("unauthenticated")
        } catch is RateLimitedError {
            return makeReport("rate_limited", hasMore: true)
        }

        // Open/initialize SQLite archive.
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let db = try Connection(destination, deadline: deadline)
        chmod(destination.path, 0o600)
        let schema = try db.integer("PRAGMA user_version")
        guard (0...1).contains(schema) else {
            throw StorageError("Unsupported Bee archive schema \(schema)")
        }

        try db.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON; BEGIN IMMEDIATE")
        var backfillStage = "conversations_list"
        var backfillCursor: String?
        var changesCursor: String?
        var lastLocationsMS: Int64?

        do {
            try createSchema(db)

            let recordedOwner = try db.strings("SELECT value FROM meta WHERE key='device_uuid'").first
            guard recordedOwner == nil || recordedOwner == device.uuid else {
                throw StorageError("Bee archive belongs to another device")
            }

            let userID = int64Value(profileObj["id"]).map(String.init) ?? ""
            let first = nonEmptyString(profileObj["first_name"]) ?? ""
            let last = nonEmptyString(profileObj["last_name"]) ?? ""
            let fullName = [first, last].filter { !$0.isEmpty }.joined(separator: " ")
            let tz = nonEmptyString(profileObj["timezone"]) ?? ""

            var metaPairs: [(String, String)] = [
                ("device_uuid", device.uuid),
                ("device_name", device.name),
                ("cli_path", cliURL.path),
            ]
            if !userID.isEmpty { metaPairs.append(("bee_user_id", userID)) }
            if !fullName.isEmpty { metaPairs.append(("bee_user_name", fullName)) }
            if !tz.isEmpty { metaPairs.append(("bee_timezone", tz)) }

            try setMetaPairs(db, metaPairs)

            if fullScan {
                backfillStage = "conversations_list"
                backfillCursor = nil
                changesCursor = try db.strings("SELECT value FROM meta WHERE key='changes_cursor'").first
                lastLocationsMS = nil
                try setMetaPairs(db, [
                    ("backfill_stage", backfillStage),
                    ("backfill_cursor", ""),
                ])
            } else {
                if let savedStage = try db.strings("SELECT value FROM meta WHERE key='backfill_stage'").first,
                   !savedStage.isEmpty {
                    backfillStage = savedStage
                }
                if let savedCursor = try db.strings("SELECT value FROM meta WHERE key='backfill_cursor'").first,
                   !savedCursor.isEmpty {
                    backfillCursor = savedCursor
                }
                if let savedChanges = try db.strings("SELECT value FROM meta WHERE key='changes_cursor'").first,
                   !savedChanges.isEmpty {
                    changesCursor = savedChanges
                }
                if let savedLoc = try db.strings("SELECT value FROM meta WHERE key='last_locations_ms'").first,
                   let v = Int64(savedLoc) {
                    lastLocationsMS = v
                }
            }

            if schema < 1 {
                try db.exec("PRAGMA user_version=1")
            }
            try db.exec("COMMIT")
        } catch {
            try? db.exec("ROLLBACK")
            throw error
        }

        let writer = try ArchiveWriter(db: db)
        let mode = (backfillStage == "done" && !fullScan) ? "incremental" : "backfill"
        var counters = Counters()
        var hasMore = false

        func persistState(stage: String, cursor: String?, changes: String?, locMS: Int64?, markSynced: Bool = false) throws {
            var pairs: [(String, String)] = [
                ("backfill_stage", stage),
                ("backfill_cursor", cursor ?? ""),
            ]
            if let changes, !changes.isEmpty {
                pairs.append(("changes_cursor", changes))
            }
            if let locMS {
                pairs.append(("last_locations_ms", String(locMS)))
            }
            if markSynced {
                pairs.append(("last_sync_ms", String(Int64(Date().timeIntervalSince1970 * 1000))))
            }
            try db.exec("BEGIN IMMEDIATE")
            do {
                try setMetaPairs(db, pairs)
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }

        func ingestChangedResponse(_ obj: [String: Any]) throws -> String? {
            let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
            let nextCursor = nonEmptyString((obj["meta"] as? [String: Any])?["next_cursor"])
            try db.exec("BEGIN IMMEDIATE")
            do {
                if let convs = obj["conversations"] as? [[String: Any]] {
                    for c in convs {
                        let res = try writer.upsertConversation(c, hasFullDetail: true, nowMS: nowMS)
                        if res.changed { counters.conversations += 1 }
                        counters.utterances += res.utterancesSaved
                    }
                }
                if let dailies = obj["dailies"] as? [[String: Any]] {
                    for d in dailies {
                        if try writer.upsertDaily(d, nowMS: nowMS) { counters.dailies += 1 }
                    }
                }
                if let facts = obj["facts"] as? [[String: Any]] {
                    for f in facts {
                        if try writer.upsertFact(f, nowMS: nowMS) { counters.facts += 1 }
                    }
                }
                if let todos = obj["todos"] as? [[String: Any]] {
                    for t in todos {
                        if try writer.upsertTodo(t, nowMS: nowMS) { counters.todos += 1 }
                    }
                }
                if let journals = obj["journals"] as? [[String: Any]] {
                    for j in journals {
                        if try writer.upsertJournal(j, nowMS: nowMS) { counters.journals += 1 }
                    }
                }
                if let nextCursor {
                    try setMetaPairs(db, [("changes_cursor", nextCursor)])
                }
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
            return nextCursor
        }

        do {
            if mode == "backfill" {
                // Seed changes_cursor before backfilling so edits during multi-pass backfill are captured later.
                if changesCursor == nil && !deadline.expired {
                    if let obj = try runJSON(["changed", "--json"]) as? [String: Any] {
                        if let next = try ingestChangedResponse(obj) {
                            changesCursor = next
                        }
                    }
                }

                // Backfill state machine — progresses cleanly across stages within timeBudget.
                while backfillStage != "done" {
                    if deadline.expired {
                        hasMore = true
                        break
                    }

                    switch backfillStage {
                    case "conversations_list":
                        var args = ["conversations", "list", "--limit", String(config.pageSize), "--json"]
                        if let c = backfillCursor { args += ["--cursor", c] }
                        guard let obj = try runJSON(args) as? [String: Any] else {
                            throw StorageError("Unexpected Bee conversations list payload")
                        }
                        let items = obj["conversations"] as? [[String: Any]] ?? []
                        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
                        try db.exec("BEGIN IMMEDIATE")
                        do {
                            for item in items {
                                let res = try writer.upsertConversation(item, hasFullDetail: false, nowMS: nowMS)
                                if res.changed { counters.conversations += 1 }
                            }
                            try db.exec("COMMIT")
                        } catch {
                            try? db.exec("ROLLBACK")
                            throw error
                        }
                        let nextCursor = nonEmptyString(obj["next_cursor"])
                        if let nextCursor, !items.isEmpty {
                            backfillCursor = nextCursor
                            try persistState(stage: backfillStage, cursor: backfillCursor, changes: changesCursor, locMS: lastLocationsMS)
                        } else {
                            backfillStage = config.includeTranscripts ? "conversations_detail" : "daily"
                            backfillCursor = nil
                            try persistState(stage: backfillStage, cursor: nil, changes: changesCursor, locMS: lastLocationsMS)
                        }

                    case "conversations_detail":
                        if !config.includeTranscripts {
                            backfillStage = "daily"
                            backfillCursor = nil
                            try persistState(stage: backfillStage, cursor: nil, changes: changesCursor, locMS: lastLocationsMS)
                            continue
                        }
                        let pendingIDs = try writer.pendingTranscriptConversationIDs(limit: 15)
                        if pendingIDs.isEmpty {
                            backfillStage = "daily"
                            backfillCursor = nil
                            try persistState(stage: backfillStage, cursor: nil, changes: changesCursor, locMS: lastLocationsMS)
                            continue
                        }
                        for convID in pendingIDs {
                            if deadline.expired {
                                hasMore = true
                                break
                            }
                            let rawObj: Any?
                            do {
                                rawObj = try runJSON(["conversations", "get", String(convID), "--json"])
                            } catch is NotFoundError {
                                rawObj = nil
                            }
                            guard let obj = rawObj as? [String: Any],
                                  let conv = obj["conversation"] as? [String: Any] else {
                                // Mark attempted so a deleted/malformed item doesn't stall backfill forever.
                                try db.exec("BEGIN IMMEDIATE")
                                try writer.markTranscriptFetched(conversationID: convID)
                                try db.exec("COMMIT")
                                continue
                            }
                            let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
                            try db.exec("BEGIN IMMEDIATE")
                            do {
                                let res = try writer.upsertConversation(conv, hasFullDetail: true, nowMS: nowMS)
                                if res.changed { counters.conversations += 1 }
                                counters.utterances += res.utterancesSaved
                                try db.exec("COMMIT")
                            } catch {
                                try? db.exec("ROLLBACK")
                                throw error
                            }
                        }
                        if hasMore { break }

                    case "daily":
                        var args = ["daily", "list", "--limit", String(config.pageSize), "--json"]
                        if let c = backfillCursor { args += ["--cursor", c] }
                        guard let obj = try runJSON(args) as? [String: Any] else {
                            throw StorageError("Unexpected Bee daily list payload")
                        }
                        let items = obj["daily_summaries"] as? [[String: Any]] ?? []
                        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
                        try db.exec("BEGIN IMMEDIATE")
                        do {
                            for item in items {
                                if try writer.upsertDaily(item, nowMS: nowMS) { counters.dailies += 1 }
                            }
                            try db.exec("COMMIT")
                        } catch {
                            try? db.exec("ROLLBACK")
                            throw error
                        }
                        let nextCursor = nonEmptyString(obj["next_cursor"])
                        if let nextCursor, !items.isEmpty {
                            backfillCursor = nextCursor
                            try persistState(stage: backfillStage, cursor: backfillCursor, changes: changesCursor, locMS: lastLocationsMS)
                        } else {
                            backfillStage = "facts_confirmed"
                            backfillCursor = nil
                            try persistState(stage: backfillStage, cursor: nil, changes: changesCursor, locMS: lastLocationsMS)
                        }

                    case "facts_confirmed", "facts_unconfirmed":
                        let unconfirmed = (backfillStage == "facts_unconfirmed")
                        var args = ["facts", "list", "--limit", String(config.pageSize), "--json"]
                        if unconfirmed { args.append("--unconfirmed") }
                        if let c = backfillCursor { args += ["--cursor", c] }
                        guard let obj = try runJSON(args) as? [String: Any] else {
                            throw StorageError("Unexpected Bee facts list payload")
                        }
                        let items = obj["facts"] as? [[String: Any]] ?? []
                        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
                        try db.exec("BEGIN IMMEDIATE")
                        do {
                            for item in items {
                                if try writer.upsertFact(item, nowMS: nowMS) { counters.facts += 1 }
                            }
                            try db.exec("COMMIT")
                        } catch {
                            try? db.exec("ROLLBACK")
                            throw error
                        }
                        let nextCursor = nonEmptyString(obj["next_cursor"])
                        if let nextCursor, !items.isEmpty {
                            backfillCursor = nextCursor
                            try persistState(stage: backfillStage, cursor: backfillCursor, changes: changesCursor, locMS: lastLocationsMS)
                        } else {
                            backfillStage = unconfirmed ? "todos" : "facts_unconfirmed"
                            backfillCursor = nil
                            try persistState(stage: backfillStage, cursor: nil, changes: changesCursor, locMS: lastLocationsMS)
                        }

                    case "todos":
                        var args = ["todos", "list", "--limit", String(config.pageSize), "--json"]
                        if let c = backfillCursor { args += ["--cursor", c] }
                        guard let obj = try runJSON(args) as? [String: Any] else {
                            throw StorageError("Unexpected Bee todos list payload")
                        }
                        let items = obj["todos"] as? [[String: Any]] ?? []
                        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
                        try db.exec("BEGIN IMMEDIATE")
                        do {
                            for item in items {
                                if try writer.upsertTodo(item, nowMS: nowMS) { counters.todos += 1 }
                            }
                            try db.exec("COMMIT")
                        } catch {
                            try? db.exec("ROLLBACK")
                            throw error
                        }
                        let nextCursor = nonEmptyString(obj["next_cursor"])
                        if let nextCursor, !items.isEmpty {
                            backfillCursor = nextCursor
                            try persistState(stage: backfillStage, cursor: backfillCursor, changes: changesCursor, locMS: lastLocationsMS)
                        } else {
                            backfillStage = "journals"
                            backfillCursor = nil
                            try persistState(stage: backfillStage, cursor: nil, changes: changesCursor, locMS: lastLocationsMS)
                        }

                    case "journals":
                        var args = ["journals", "list", "--limit", String(config.pageSize), "--json"]
                        if let c = backfillCursor { args += ["--cursor", c] }
                        guard let obj = try runJSON(args) as? [String: Any] else {
                            throw StorageError("Unexpected Bee journals list payload")
                        }
                        let items = obj["journals"] as? [[String: Any]] ?? []
                        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
                        try db.exec("BEGIN IMMEDIATE")
                        do {
                            for item in items {
                                if try writer.upsertJournal(item, nowMS: nowMS) { counters.journals += 1 }
                            }
                            try db.exec("COMMIT")
                        } catch {
                            try? db.exec("ROLLBACK")
                            throw error
                        }
                        let nextCursor = nonEmptyString(obj["next_cursor"])
                        if let nextCursor, !items.isEmpty {
                            backfillCursor = nextCursor
                            try persistState(stage: backfillStage, cursor: backfillCursor, changes: changesCursor, locMS: lastLocationsMS)
                        } else {
                            backfillStage = "insights"
                            backfillCursor = nil
                            try persistState(stage: backfillStage, cursor: nil, changes: changesCursor, locMS: lastLocationsMS)
                        }

                    case "insights":
                        var args = ["insights", "list", "--limit", String(config.pageSize), "--json"]
                        if let c = backfillCursor { args += ["--cursor", c] }
                        guard let obj = try runJSON(args) as? [String: Any] else {
                            throw StorageError("Unexpected Bee insights list payload")
                        }
                        let items = obj["insights"] as? [[String: Any]] ?? []
                        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
                        try db.exec("BEGIN IMMEDIATE")
                        do {
                            for item in items {
                                if try writer.upsertInsight(item, nowMS: nowMS) { counters.insights += 1 }
                            }
                            try db.exec("COMMIT")
                        } catch {
                            try? db.exec("ROLLBACK")
                            throw error
                        }
                        let nextCursor = nonEmptyString(obj["next_cursor"])
                        if let nextCursor, !items.isEmpty {
                            backfillCursor = nextCursor
                            try persistState(stage: backfillStage, cursor: backfillCursor, changes: changesCursor, locMS: lastLocationsMS)
                        } else {
                            backfillStage = config.includeLocations ? "locations" : "done"
                            backfillCursor = nil
                            try persistState(stage: backfillStage, cursor: nil, changes: changesCursor, locMS: lastLocationsMS, markSynced: backfillStage == "done")
                        }

                    case "locations":
                        if config.includeLocations {
                            let args = ["locations", "recent", "--from", "2020-01-01", "--limit", "100", "--json"]
                            if let obj = try runJSON(args) as? [String: Any] {
                                let visits = obj["visits"] as? [[String: Any]] ?? []
                                let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
                                var maxStart = lastLocationsMS ?? 0
                                try db.exec("BEGIN IMMEDIATE")
                                do {
                                    for v in visits {
                                        if try writer.upsertLocation(v, nowMS: nowMS) { counters.locations += 1 }
                                        if let s = int64Value(v["start_at"]), s > maxStart { maxStart = s }
                                    }
                                    try db.exec("COMMIT")
                                } catch {
                                    try? db.exec("ROLLBACK")
                                    throw error
                                }
                                if maxStart > 0 { lastLocationsMS = maxStart }
                            }
                        }
                        backfillStage = "done"
                        backfillCursor = nil
                        try persistState(stage: "done", cursor: nil, changes: changesCursor, locMS: lastLocationsMS, markSynced: true)

                    default:
                        backfillStage = "done"
                        backfillCursor = nil
                        try persistState(stage: "done", cursor: nil, changes: changesCursor, locMS: lastLocationsMS, markSynced: true)
                    }
                }
            } else {
                // Daily incremental path:
                // 1. Pull all changed conversations (with full utterances), dailies, facts, todos, journals.
                var changedArgs = ["changed", "--json"]
                if let c = changesCursor { changedArgs += ["--cursor", c] }
                if let obj = try runJSON(changedArgs) as? [String: Any] {
                    if let next = try ingestChangedResponse(obj) {
                        changesCursor = next
                    }
                }

                // 2. Pull any new insights (stop as soon as we hit an already-stored insight).
                if !deadline.expired {
                    var cursor: String?
                    for _ in 0..<5 {
                        if deadline.expired { break }
                        var args = ["insights", "list", "--limit", String(config.pageSize), "--json"]
                        if let cursor { args += ["--cursor", cursor] }
                        guard let obj = try runJSON(args) as? [String: Any] else { break }
                        let items = obj["insights"] as? [[String: Any]] ?? []
                        if items.isEmpty { break }
                        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
                        var hitExisting = false
                        try db.exec("BEGIN IMMEDIATE")
                        do {
                            for item in items {
                                if let iid = int64Value(item["id"]), try writer.insightExists(id: iid) {
                                    hitExisting = true
                                }
                                if try writer.upsertInsight(item, nowMS: nowMS) { counters.insights += 1 }
                            }
                            try db.exec("COMMIT")
                        } catch {
                            try? db.exec("ROLLBACK")
                            throw error
                        }
                        if hitExisting { break }
                        cursor = nonEmptyString(obj["next_cursor"])
                        if cursor == nil { break }
                    }
                }

                // 3. Pull recent location visits since last synced visit (with 2-day overlap for updated dwell/end times).
                if config.includeLocations && !deadline.expired {
                    let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
                    let lookbackMS = max(0, (lastLocationsMS ?? (nowMS - 7 * 86_400_000)) - 2 * 86_400_000)
                    let fromDate = utcDateString(epochMS: lookbackMS)
                    if let obj = try runJSON(["locations", "recent", "--from", fromDate, "--limit", "100", "--json"]) as? [String: Any] {
                        let visits = obj["visits"] as? [[String: Any]] ?? []
                        var maxStart = lastLocationsMS ?? 0
                        try db.exec("BEGIN IMMEDIATE")
                        do {
                            for v in visits {
                                if try writer.upsertLocation(v, nowMS: nowMS) { counters.locations += 1 }
                                if let s = int64Value(v["start_at"]), s > maxStart { maxStart = s }
                            }
                            try db.exec("COMMIT")
                        } catch {
                            try? db.exec("ROLLBACK")
                            throw error
                        }
                        if maxStart > 0 { lastLocationsMS = maxStart }
                    }
                }

                // 4. Drain any conversations still missing transcripts.
                if config.includeTranscripts && !deadline.expired {
                    let pendingIDs = try writer.pendingTranscriptConversationIDs(limit: 10)
                    for convID in pendingIDs {
                        if deadline.expired { hasMore = true; break }
                        let rawObj: Any?
                        do {
                            rawObj = try runJSON(["conversations", "get", String(convID), "--json"])
                        } catch is NotFoundError {
                            rawObj = nil
                        }
                        if let obj = rawObj as? [String: Any],
                           let conv = obj["conversation"] as? [String: Any] {
                            let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
                            try db.exec("BEGIN IMMEDIATE")
                            do {
                                let res = try writer.upsertConversation(conv, hasFullDetail: true, nowMS: nowMS)
                                if res.changed { counters.conversations += 1 }
                                counters.utterances += res.utterancesSaved
                                try db.exec("COMMIT")
                            } catch {
                                try? db.exec("ROLLBACK")
                                throw error
                            }
                        } else {
                            try db.exec("BEGIN IMMEDIATE")
                            try writer.markTranscriptFetched(conversationID: convID)
                            try db.exec("COMMIT")
                        }
                    }
                }

                try persistState(stage: "done", cursor: nil, changes: changesCursor, locMS: lastLocationsMS, markSynced: !hasMore)
            }
        } catch is AuthFailureError {
            return makeReport(
                "unauthenticated",
                mode: mode,
                stage: backfillStage,
                conversations: counters.conversations,
                utterances: counters.utterances,
                dailies: counters.dailies,
                facts: counters.facts,
                todos: counters.todos,
                journals: counters.journals,
                insights: counters.insights,
                locations: counters.locations,
                hasMore: false
            )
        } catch is RateLimitedError {
            return makeReport(
                "rate_limited",
                mode: mode,
                stage: backfillStage,
                conversations: counters.conversations,
                utterances: counters.utterances,
                dailies: counters.dailies,
                facts: counters.facts,
                todos: counters.todos,
                journals: counters.journals,
                insights: counters.insights,
                locations: counters.locations,
                hasMore: true
            )
        }

        return makeReport(
            "imported",
            mode: mode,
            stage: backfillStage,
            conversations: counters.conversations,
            utterances: counters.utterances,
            dailies: counters.dailies,
            facts: counters.facts,
            todos: counters.todos,
            journals: counters.journals,
            insights: counters.insights,
            locations: counters.locations,
            hasMore: hasMore
        )
    }

    // MARK: - SQLite schema & writer

    private static func createSchema(_ db: Connection) throws {
        try db.exec("""
            CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS bee_conversations(
                conversation_id INTEGER PRIMARY KEY,
                start_ms INTEGER NOT NULL,
                end_ms INTEGER,
                duration_ms INTEGER,
                device_type TEXT,
                state TEXT,
                short_summary TEXT,
                summary TEXT,
                primary_location_json TEXT,
                primary_location_address TEXT,
                primary_location_lat REAL,
                primary_location_lon REAL,
                suggested_links_json TEXT,
                utterances_count INTEGER NOT NULL DEFAULT 0,
                word_count INTEGER NOT NULL DEFAULT 0,
                speaker_count INTEGER NOT NULL DEFAULT 0,
                has_transcript INTEGER NOT NULL DEFAULT 0,
                created_ms INTEGER,
                updated_ms INTEGER,
                first_imported_ms INTEGER NOT NULL,
                local_updated_ms INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS bee_conversations_start ON bee_conversations(start_ms);
            CREATE INDEX IF NOT EXISTS bee_conversations_updated ON bee_conversations(updated_ms);
            CREATE TABLE IF NOT EXISTS bee_utterances(
                utterance_id INTEGER PRIMARY KEY,
                conversation_id INTEGER NOT NULL REFERENCES bee_conversations(conversation_id) ON DELETE CASCADE,
                transcription_id INTEGER,
                realtime INTEGER NOT NULL DEFAULT 0,
                start_s REAL,
                end_s REAL,
                spoken_at_ms INTEGER,
                speaker TEXT,
                text TEXT NOT NULL,
                word_count INTEGER NOT NULL DEFAULT 0,
                created_ms INTEGER
            );
            CREATE INDEX IF NOT EXISTS bee_utterances_conv ON bee_utterances(conversation_id, spoken_at_ms, start_s);
            CREATE INDEX IF NOT EXISTS bee_utterances_spoken ON bee_utterances(spoken_at_ms);
            CREATE TABLE IF NOT EXISTS bee_daily_summaries(
                daily_id INTEGER PRIMARY KEY,
                date_ms INTEGER,
                date_time_ms INTEGER,
                short_summary TEXT,
                summary TEXT,
                email_summary TEXT,
                calendar_summary TEXT,
                account_summaries_json TEXT,
                conversations_count INTEGER,
                conversations_json TEXT,
                locations_json TEXT,
                corrections_json TEXT,
                created_ms INTEGER,
                first_imported_ms INTEGER NOT NULL,
                local_updated_ms INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS bee_daily_date ON bee_daily_summaries(date_time_ms);
            CREATE TABLE IF NOT EXISTS bee_facts(
                fact_id INTEGER PRIMARY KEY,
                text TEXT NOT NULL,
                tags_json TEXT,
                confirmed INTEGER NOT NULL DEFAULT 0,
                timezone TEXT,
                created_ms INTEGER,
                first_imported_ms INTEGER NOT NULL,
                local_updated_ms INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS bee_facts_created ON bee_facts(created_ms);
            CREATE TABLE IF NOT EXISTS bee_todos(
                todo_id INTEGER PRIMARY KEY,
                text TEXT NOT NULL,
                completed INTEGER NOT NULL DEFAULT 0,
                alarm_at_ms INTEGER,
                created_ms INTEGER,
                updated_ms INTEGER,
                raw_json TEXT,
                first_imported_ms INTEGER NOT NULL,
                local_updated_ms INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS bee_todos_created ON bee_todos(created_ms);
            CREATE TABLE IF NOT EXISTS bee_journals(
                journal_id INTEGER PRIMARY KEY,
                title TEXT,
                text TEXT,
                created_ms INTEGER,
                updated_ms INTEGER,
                raw_json TEXT,
                first_imported_ms INTEGER NOT NULL,
                local_updated_ms INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS bee_journals_created ON bee_journals(created_ms);
            CREATE TABLE IF NOT EXISTS bee_insights(
                insight_id INTEGER PRIMARY KEY,
                title TEXT,
                description TEXT,
                suggested_actions_json TEXT,
                corrections_json TEXT,
                generated_ms INTEGER,
                timezone TEXT,
                first_imported_ms INTEGER NOT NULL,
                local_updated_ms INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS bee_insights_generated ON bee_insights(generated_ms);
            CREATE TABLE IF NOT EXISTS bee_locations(
                visit_id TEXT PRIMARY KEY,
                start_ms INTEGER NOT NULL,
                end_ms INTEGER,
                duration_ms INTEGER,
                latitude REAL,
                longitude REAL,
                sample_count INTEGER,
                address TEXT,
                source_device_ids_json TEXT,
                first_imported_ms INTEGER NOT NULL,
                local_updated_ms INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS bee_locations_start ON bee_locations(start_ms);
            """)
    }

    private static func setMetaPairs(_ db: Connection, _ pairs: [(String, String)]) throws {
        let stmt = try db.prepare("INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value")
        defer { sqlite3_finalize(stmt) }
        for (k, v) in pairs {
            sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
            try db.bind(stmt, [k, v])
            _ = try db.step(stmt)
        }
    }

    private struct Counters {
        var conversations = 0
        var utterances = 0
        var dailies = 0
        var facts = 0
        var todos = 0
        var journals = 0
        var insights = 0
        var locations = 0
    }

    private final class ArchiveWriter {
        let db: Connection
        let upsertConvStmt: OpaquePointer
        let selectConvMetaStmt: OpaquePointer
        let markConvTranscriptStmt: OpaquePointer
        let deleteUtterancesStmt: OpaquePointer
        let upsertUtteranceStmt: OpaquePointer
        let upsertDailyStmt: OpaquePointer
        let upsertFactStmt: OpaquePointer
        let upsertTodoStmt: OpaquePointer
        let upsertJournalStmt: OpaquePointer
        let upsertInsightStmt: OpaquePointer
        let selectInsightExistsStmt: OpaquePointer
        let upsertLocationStmt: OpaquePointer

        init(db: Connection) throws {
            self.db = db
            selectConvMetaStmt = try db.prepare(
                "SELECT updated_ms, has_transcript FROM bee_conversations WHERE conversation_id = ?"
            )
            upsertConvStmt = try db.prepare("""
                INSERT INTO bee_conversations(
                    conversation_id, start_ms, end_ms, duration_ms, device_type, state,
                    short_summary, summary, primary_location_json, primary_location_address,
                    primary_location_lat, primary_location_lon, suggested_links_json,
                    utterances_count, word_count, speaker_count, has_transcript,
                    created_ms, updated_ms, first_imported_ms, local_updated_ms
                ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(conversation_id) DO UPDATE SET
                    start_ms=excluded.start_ms,
                    end_ms=COALESCE(excluded.end_ms, bee_conversations.end_ms),
                    duration_ms=COALESCE(excluded.duration_ms, bee_conversations.duration_ms),
                    device_type=COALESCE(excluded.device_type, bee_conversations.device_type),
                    state=COALESCE(excluded.state, bee_conversations.state),
                    short_summary=COALESCE(excluded.short_summary, bee_conversations.short_summary),
                    summary=COALESCE(excluded.summary, bee_conversations.summary),
                    primary_location_json=COALESCE(excluded.primary_location_json, bee_conversations.primary_location_json),
                    primary_location_address=COALESCE(excluded.primary_location_address, bee_conversations.primary_location_address),
                    primary_location_lat=COALESCE(excluded.primary_location_lat, bee_conversations.primary_location_lat),
                    primary_location_lon=COALESCE(excluded.primary_location_lon, bee_conversations.primary_location_lon),
                    suggested_links_json=COALESCE(excluded.suggested_links_json, bee_conversations.suggested_links_json),
                    utterances_count=CASE
                        WHEN excluded.has_transcript = 1 THEN excluded.utterances_count
                        WHEN excluded.utterances_count > bee_conversations.utterances_count THEN excluded.utterances_count
                        ELSE bee_conversations.utterances_count
                    END,
                    word_count=CASE
                        WHEN excluded.has_transcript = 1 THEN excluded.word_count
                        ELSE bee_conversations.word_count
                    END,
                    speaker_count=CASE
                        WHEN excluded.has_transcript = 1 THEN excluded.speaker_count
                        ELSE bee_conversations.speaker_count
                    END,
                    has_transcript=CASE
                        WHEN excluded.has_transcript = 1 THEN 1
                        WHEN COALESCE(excluded.updated_ms, 0) > COALESCE(bee_conversations.updated_ms, 0) THEN 0
                        ELSE bee_conversations.has_transcript
                    END,
                    created_ms=COALESCE(excluded.created_ms, bee_conversations.created_ms),
                    updated_ms=COALESCE(excluded.updated_ms, bee_conversations.updated_ms),
                    local_updated_ms=excluded.local_updated_ms
                WHERE bee_conversations.start_ms <> excluded.start_ms
                   OR COALESCE(bee_conversations.end_ms, -1) <> COALESCE(excluded.end_ms, bee_conversations.end_ms, -1)
                   OR COALESCE(bee_conversations.state, '') <> COALESCE(excluded.state, bee_conversations.state, '')
                   OR COALESCE(bee_conversations.short_summary, '') <> COALESCE(excluded.short_summary, bee_conversations.short_summary, '')
                   OR COALESCE(bee_conversations.summary, '') <> COALESCE(excluded.summary, bee_conversations.summary, '')
                   OR COALESCE(bee_conversations.updated_ms, -1) <> COALESCE(excluded.updated_ms, bee_conversations.updated_ms, -1)
                   OR (excluded.has_transcript = 1 AND bee_conversations.has_transcript = 0)
                   OR (excluded.has_transcript = 1 AND bee_conversations.utterances_count <> excluded.utterances_count)
                """)
            markConvTranscriptStmt = try db.prepare(
                "UPDATE bee_conversations SET has_transcript = 1 WHERE conversation_id = ?"
            )
            deleteUtterancesStmt = try db.prepare(
                "DELETE FROM bee_utterances WHERE conversation_id = ?"
            )
            upsertUtteranceStmt = try db.prepare("""
                INSERT INTO bee_utterances(
                    utterance_id, conversation_id, transcription_id, realtime,
                    start_s, end_s, spoken_at_ms, speaker, text, word_count, created_ms
                ) VALUES(?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(utterance_id) DO UPDATE SET
                    transcription_id=excluded.transcription_id,
                    realtime=excluded.realtime,
                    start_s=excluded.start_s,
                    end_s=excluded.end_s,
                    spoken_at_ms=excluded.spoken_at_ms,
                    speaker=excluded.speaker,
                    text=excluded.text,
                    word_count=excluded.word_count,
                    created_ms=excluded.created_ms
                """)
            upsertDailyStmt = try db.prepare("""
                INSERT INTO bee_daily_summaries(
                    daily_id, date_ms, date_time_ms, short_summary, summary,
                    email_summary, calendar_summary, account_summaries_json,
                    conversations_count, conversations_json, locations_json,
                    corrections_json, created_ms, first_imported_ms, local_updated_ms
                ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(daily_id) DO UPDATE SET
                    date_ms=COALESCE(excluded.date_ms, bee_daily_summaries.date_ms),
                    date_time_ms=COALESCE(excluded.date_time_ms, bee_daily_summaries.date_time_ms),
                    short_summary=COALESCE(excluded.short_summary, bee_daily_summaries.short_summary),
                    summary=COALESCE(excluded.summary, bee_daily_summaries.summary),
                    email_summary=COALESCE(excluded.email_summary, bee_daily_summaries.email_summary),
                    calendar_summary=COALESCE(excluded.calendar_summary, bee_daily_summaries.calendar_summary),
                    account_summaries_json=COALESCE(excluded.account_summaries_json, bee_daily_summaries.account_summaries_json),
                    conversations_count=COALESCE(excluded.conversations_count, bee_daily_summaries.conversations_count),
                    conversations_json=COALESCE(excluded.conversations_json, bee_daily_summaries.conversations_json),
                    locations_json=COALESCE(excluded.locations_json, bee_daily_summaries.locations_json),
                    corrections_json=COALESCE(excluded.corrections_json, bee_daily_summaries.corrections_json),
                    created_ms=COALESCE(excluded.created_ms, bee_daily_summaries.created_ms),
                    local_updated_ms=excluded.local_updated_ms
                WHERE COALESCE(bee_daily_summaries.short_summary, '') <> COALESCE(excluded.short_summary, bee_daily_summaries.short_summary, '')
                   OR COALESCE(bee_daily_summaries.summary, '') <> COALESCE(excluded.summary, bee_daily_summaries.summary, '')
                   OR COALESCE(bee_daily_summaries.conversations_count, -1) <> COALESCE(excluded.conversations_count, bee_daily_summaries.conversations_count, -1)
                   OR COALESCE(bee_daily_summaries.conversations_json, '') <> COALESCE(excluded.conversations_json, bee_daily_summaries.conversations_json, '')
                """)
            upsertFactStmt = try db.prepare("""
                INSERT INTO bee_facts(
                    fact_id, text, tags_json, confirmed, timezone, created_ms, first_imported_ms, local_updated_ms
                ) VALUES(?,?,?,?,?,?,?,?)
                ON CONFLICT(fact_id) DO UPDATE SET
                    text=excluded.text,
                    tags_json=COALESCE(excluded.tags_json, bee_facts.tags_json),
                    confirmed=excluded.confirmed,
                    timezone=COALESCE(excluded.timezone, bee_facts.timezone),
                    created_ms=COALESCE(excluded.created_ms, bee_facts.created_ms),
                    local_updated_ms=excluded.local_updated_ms
                WHERE bee_facts.text <> excluded.text
                   OR bee_facts.confirmed <> excluded.confirmed
                   OR COALESCE(bee_facts.tags_json, '') <> COALESCE(excluded.tags_json, bee_facts.tags_json, '')
                """)
            upsertTodoStmt = try db.prepare("""
                INSERT INTO bee_todos(
                    todo_id, text, completed, alarm_at_ms, created_ms, updated_ms, raw_json, first_imported_ms, local_updated_ms
                ) VALUES(?,?,?,?,?,?,?,?,?)
                ON CONFLICT(todo_id) DO UPDATE SET
                    text=excluded.text,
                    completed=excluded.completed,
                    alarm_at_ms=excluded.alarm_at_ms,
                    created_ms=COALESCE(excluded.created_ms, bee_todos.created_ms),
                    updated_ms=COALESCE(excluded.updated_ms, bee_todos.updated_ms),
                    raw_json=excluded.raw_json,
                    local_updated_ms=excluded.local_updated_ms
                WHERE bee_todos.text <> excluded.text
                   OR bee_todos.completed <> excluded.completed
                   OR COALESCE(bee_todos.alarm_at_ms, -1) <> COALESCE(excluded.alarm_at_ms, -1)
                   OR COALESCE(bee_todos.raw_json, '') <> COALESCE(excluded.raw_json, '')
                """)
            upsertJournalStmt = try db.prepare("""
                INSERT INTO bee_journals(
                    journal_id, title, text, created_ms, updated_ms, raw_json, first_imported_ms, local_updated_ms
                ) VALUES(?,?,?,?,?,?,?,?)
                ON CONFLICT(journal_id) DO UPDATE SET
                    title=COALESCE(excluded.title, bee_journals.title),
                    text=COALESCE(excluded.text, bee_journals.text),
                    created_ms=COALESCE(excluded.created_ms, bee_journals.created_ms),
                    updated_ms=COALESCE(excluded.updated_ms, bee_journals.updated_ms),
                    raw_json=excluded.raw_json,
                    local_updated_ms=excluded.local_updated_ms
                WHERE COALESCE(bee_journals.title, '') <> COALESCE(excluded.title, bee_journals.title, '')
                   OR COALESCE(bee_journals.text, '') <> COALESCE(excluded.text, bee_journals.text, '')
                   OR COALESCE(bee_journals.raw_json, '') <> COALESCE(excluded.raw_json, '')
                """)
            upsertInsightStmt = try db.prepare("""
                INSERT INTO bee_insights(
                    insight_id, title, description, suggested_actions_json, corrections_json,
                    generated_ms, timezone, first_imported_ms, local_updated_ms
                ) VALUES(?,?,?,?,?,?,?,?,?)
                ON CONFLICT(insight_id) DO UPDATE SET
                    title=COALESCE(excluded.title, bee_insights.title),
                    description=COALESCE(excluded.description, bee_insights.description),
                    suggested_actions_json=COALESCE(excluded.suggested_actions_json, bee_insights.suggested_actions_json),
                    corrections_json=COALESCE(excluded.corrections_json, bee_insights.corrections_json),
                    generated_ms=COALESCE(excluded.generated_ms, bee_insights.generated_ms),
                    timezone=COALESCE(excluded.timezone, bee_insights.timezone),
                    local_updated_ms=excluded.local_updated_ms
                WHERE COALESCE(bee_insights.title, '') <> COALESCE(excluded.title, bee_insights.title, '')
                   OR COALESCE(bee_insights.description, '') <> COALESCE(excluded.description, bee_insights.description, '')
                   OR COALESCE(bee_insights.suggested_actions_json, '') <> COALESCE(excluded.suggested_actions_json, bee_insights.suggested_actions_json, '')
                """)
            selectInsightExistsStmt = try db.prepare(
                "SELECT 1 FROM bee_insights WHERE insight_id = ? LIMIT 1"
            )
            upsertLocationStmt = try db.prepare("""
                INSERT INTO bee_locations(
                    visit_id, start_ms, end_ms, duration_ms, latitude, longitude,
                    sample_count, address, source_device_ids_json, first_imported_ms, local_updated_ms
                ) VALUES(?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(visit_id) DO UPDATE SET
                    start_ms=excluded.start_ms,
                    end_ms=COALESCE(excluded.end_ms, bee_locations.end_ms),
                    duration_ms=COALESCE(excluded.duration_ms, bee_locations.duration_ms),
                    latitude=COALESCE(excluded.latitude, bee_locations.latitude),
                    longitude=COALESCE(excluded.longitude, bee_locations.longitude),
                    sample_count=COALESCE(excluded.sample_count, bee_locations.sample_count),
                    address=COALESCE(excluded.address, bee_locations.address),
                    source_device_ids_json=COALESCE(excluded.source_device_ids_json, bee_locations.source_device_ids_json),
                    local_updated_ms=excluded.local_updated_ms
                WHERE bee_locations.start_ms <> excluded.start_ms
                   OR COALESCE(bee_locations.end_ms, -1) <> COALESCE(excluded.end_ms, bee_locations.end_ms, -1)
                   OR COALESCE(bee_locations.duration_ms, -1) <> COALESCE(excluded.duration_ms, bee_locations.duration_ms, -1)
                   OR COALESCE(bee_locations.sample_count, -1) <> COALESCE(excluded.sample_count, bee_locations.sample_count, -1)
                   OR COALESCE(bee_locations.address, '') <> COALESCE(excluded.address, bee_locations.address, '')
                """)
        }

        deinit {
            sqlite3_finalize(selectConvMetaStmt)
            sqlite3_finalize(upsertConvStmt)
            sqlite3_finalize(markConvTranscriptStmt)
            sqlite3_finalize(deleteUtterancesStmt)
            sqlite3_finalize(upsertUtteranceStmt)
            sqlite3_finalize(upsertDailyStmt)
            sqlite3_finalize(upsertFactStmt)
            sqlite3_finalize(upsertTodoStmt)
            sqlite3_finalize(upsertJournalStmt)
            sqlite3_finalize(upsertInsightStmt)
            sqlite3_finalize(selectInsightExistsStmt)
            sqlite3_finalize(upsertLocationStmt)
        }

        func pendingTranscriptConversationIDs(limit: Int) throws -> [Int64] {
            let stmt = try db.prepare(
                "SELECT conversation_id FROM bee_conversations WHERE has_transcript = 0 ORDER BY start_ms DESC LIMIT ?"
            )
            defer { sqlite3_finalize(stmt) }
            try db.bind(stmt, [Int64(limit)])
            var ids: [Int64] = []
            while try db.step(stmt) {
                ids.append(sqlite3_column_int64(stmt, 0))
            }
            return ids
        }

        func markTranscriptFetched(conversationID: Int64) throws {
            sqlite3_reset(markConvTranscriptStmt); sqlite3_clear_bindings(markConvTranscriptStmt)
            try db.bind(markConvTranscriptStmt, [conversationID])
            _ = try db.step(markConvTranscriptStmt)
        }

        func insightExists(id: Int64) throws -> Bool {
            sqlite3_reset(selectInsightExistsStmt); sqlite3_clear_bindings(selectInsightExistsStmt)
            try db.bind(selectInsightExistsStmt, [id])
            return try db.step(selectInsightExistsStmt)
        }

        func upsertConversation(_ dict: [String: Any], hasFullDetail: Bool, nowMS: Int64) throws -> (changed: Bool, utterancesSaved: Int) {
            guard let convID = int64Value(dict["id"]) else { return (false, 0) }
            let startMS = int64Value(dict["start_time"]) ?? int64Value(dict["created_at"]) ?? nowMS
            let endMS = int64Value(dict["end_time"])
            let durationMS: Int64? = endMS.map { max(0, $0 - startMS) }
            let deviceType = nonEmptyString(dict["device_type"])
            let state = nonEmptyString(dict["state"])
            let shortSummary = nonEmptyString(dict["short_summary"])
            let summary = nonEmptyString(dict["summary"])
            let createdMS = int64Value(dict["created_at"])
            let updatedMS = int64Value(dict["updated_at"])

            let primaryLoc = dict["primary_location"] as? [String: Any]
            let primaryLocJSON = primaryLoc.flatMap { encodeJSON($0) }
            let primaryLocAddr = nonEmptyString(primaryLoc?["address"] ?? primaryLoc?["name"])
            let primaryLocLat = doubleValue(primaryLoc?["latitude"] ?? primaryLoc?["lat"])
            let primaryLocLon = doubleValue(primaryLoc?["longitude"] ?? primaryLoc?["lon"] ?? primaryLoc?["lng"])
            let suggestedLinksJSON: String? = (dict["suggested_links"] as? [Any]).flatMap { $0.isEmpty ? nil : encodeJSON($0) }

            // Parse transcriptions / utterances if present.
            struct ParsedUtterance {
                let id: Int64
                let transcriptionID: Int64?
                let realtime: Int64
                let startS: Double?
                let endS: Double?
                let spokenAtMS: Int64?
                let speaker: String?
                let text: String
                let wordCount: Int64
                let createdMS: Int64?
            }

            var utterances: [ParsedUtterance] = []
            var speakers: Set<String> = []
            var totalWords: Int64 = 0
            let transcriptions = dict["transcriptions"] as? [[String: Any]]
            let detailAvailable = hasFullDetail || (transcriptions != nil)

            if let transcriptions {
                // Prefer non-realtime finalized transcriptions if both exist; still retain all unique utterance IDs.
                var seenIDs: Set<Int64> = []
                for tr in transcriptions {
                    let trID = int64Value(tr["id"])
                    let trRealtime = boolValue(tr["realtime"]) ?? false
                    let rawUtterances = tr["utterances"] as? [[String: Any]] ?? []
                    for (idx, u) in rawUtterances.enumerated() {
                        guard let text = nonEmptyString(u["text"]) else { continue }
                        let uid = int64Value(u["id"]) ?? syntheticUtteranceID(convID: convID, trID: trID ?? 0, index: idx)
                        guard seenIDs.insert(uid).inserted else { continue }
                        let rt = (boolValue(u["realtime"]) ?? trRealtime) ? Int64(1) : Int64(0)
                        let speaker = nonEmptyString(u["speaker"])
                        if let speaker { speakers.insert(speaker) }
                        let wc = Int64(countWords(text))
                        totalWords += wc
                        utterances.append(ParsedUtterance(
                            id: uid,
                            transcriptionID: trID,
                            realtime: rt,
                            startS: doubleValue(u["start"]),
                            endS: doubleValue(u["end"]),
                            spokenAtMS: int64Value(u["spoken_at"]),
                            speaker: speaker,
                            text: text,
                            wordCount: wc,
                            createdMS: int64Value(u["created_at"])
                        ))
                    }
                }
            }

            let utterancesCount = detailAvailable
                ? Int64(utterances.count)
                : (int64Value(dict["utterances_count"]) ?? 0)
            let hasTranscriptFlag: Int64 = detailAvailable ? 1 : 0

            // Check if utterances need replacing (when full detail arrived and either new or updated).
            var existingUpdatedMS: Int64?
            var existingHasTranscript: Int64 = 0
            sqlite3_reset(selectConvMetaStmt); sqlite3_clear_bindings(selectConvMetaStmt)
            try db.bind(selectConvMetaStmt, [convID])
            if try db.step(selectConvMetaStmt) {
                if sqlite3_column_type(selectConvMetaStmt, 0) != SQLITE_NULL {
                    existingUpdatedMS = sqlite3_column_int64(selectConvMetaStmt, 0)
                }
                existingHasTranscript = sqlite3_column_int64(selectConvMetaStmt, 1)
            }

            let beforeChanges = db.totalChanges
            sqlite3_reset(upsertConvStmt); sqlite3_clear_bindings(upsertConvStmt)
            try db.bind(upsertConvStmt, [
                convID,
                startMS,
                endMS as Any?,
                durationMS as Any?,
                deviceType as Any?,
                state as Any?,
                shortSummary as Any?,
                summary as Any?,
                primaryLocJSON as Any?,
                primaryLocAddr as Any?,
                primaryLocLat as Any?,
                primaryLocLon as Any?,
                suggestedLinksJSON as Any?,
                utterancesCount,
                totalWords,
                Int64(speakers.count),
                hasTranscriptFlag,
                createdMS as Any?,
                updatedMS as Any?,
                nowMS,
                nowMS,
            ])
            _ = try db.step(upsertConvStmt)
            let convChanged = db.totalChanges > beforeChanges

            var utterancesSaved = 0
            let shouldWriteUtterances = detailAvailable && (
                existingHasTranscript == 0
                || convChanged
                || (updatedMS != nil && updatedMS != existingUpdatedMS)
            )
            if shouldWriteUtterances {
                sqlite3_reset(deleteUtterancesStmt); sqlite3_clear_bindings(deleteUtterancesStmt)
                try db.bind(deleteUtterancesStmt, [convID])
                _ = try db.step(deleteUtterancesStmt)

                for u in utterances {
                    sqlite3_reset(upsertUtteranceStmt); sqlite3_clear_bindings(upsertUtteranceStmt)
                    try db.bind(upsertUtteranceStmt, [
                        u.id,
                        convID,
                        u.transcriptionID as Any?,
                        u.realtime,
                        u.startS as Any?,
                        u.endS as Any?,
                        u.spokenAtMS as Any?,
                        u.speaker as Any?,
                        u.text,
                        u.wordCount,
                        u.createdMS as Any?,
                    ])
                    _ = try db.step(upsertUtteranceStmt)
                    utterancesSaved += 1
                }
            }

            return (convChanged, utterancesSaved)
        }

        func upsertDaily(_ dict: [String: Any], nowMS: Int64) throws -> Bool {
            guard let dailyID = int64Value(dict["id"]) else { return false }
            let dateMS = int64Value(dict["date"])
            let dateTimeMS = int64Value(dict["date_time"]) ?? dateMS
            let shortSummary = nonEmptyString(dict["short_summary"])
            let summary = nonEmptyString(dict["summary"])
            let emailSummary = nonEmptyString(dict["email_summary"])
            let calendarSummary = nonEmptyString(dict["calendar_summary"])
            let accountSummariesJSON = nonNullJSON(dict["account_summaries"])
            let convArray = dict["conversations"] as? [Any]
            let convCount = int64Value(dict["conversations_count"]) ?? convArray.map { Int64($0.count) }
            let convJSON = convArray.flatMap { encodeJSON($0) }
            let locJSON = (dict["locations"] as? [Any]).flatMap { $0.isEmpty ? nil : encodeJSON($0) }
            let corrJSON = (dict["corrections"] as? [Any]).flatMap { $0.isEmpty ? nil : encodeJSON($0) }
            let createdMS = int64Value(dict["created_at"])

            let before = db.totalChanges
            sqlite3_reset(upsertDailyStmt); sqlite3_clear_bindings(upsertDailyStmt)
            try db.bind(upsertDailyStmt, [
                dailyID,
                dateMS as Any?,
                dateTimeMS as Any?,
                shortSummary as Any?,
                summary as Any?,
                emailSummary as Any?,
                calendarSummary as Any?,
                accountSummariesJSON as Any?,
                convCount as Any?,
                convJSON as Any?,
                locJSON as Any?,
                corrJSON as Any?,
                createdMS as Any?,
                nowMS,
                nowMS,
            ])
            _ = try db.step(upsertDailyStmt)
            return db.totalChanges > before
        }

        func upsertFact(_ dict: [String: Any], nowMS: Int64) throws -> Bool {
            guard let factID = int64Value(dict["id"]),
                  let text = nonEmptyString(dict["text"]) else { return false }
            let tagsJSON = (dict["tags"] as? [Any]).flatMap { encodeJSON($0) }
            let confirmed: Int64 = (boolValue(dict["confirmed"]) ?? false) ? 1 : 0
            let tz = nonEmptyString(dict["timezone"])
            let createdMS = int64Value(dict["created_at"])

            let before = db.totalChanges
            sqlite3_reset(upsertFactStmt); sqlite3_clear_bindings(upsertFactStmt)
            try db.bind(upsertFactStmt, [
                factID,
                text,
                tagsJSON as Any?,
                confirmed,
                tz as Any?,
                createdMS as Any?,
                nowMS,
                nowMS,
            ])
            _ = try db.step(upsertFactStmt)
            return db.totalChanges > before
        }

        func upsertTodo(_ dict: [String: Any], nowMS: Int64) throws -> Bool {
            guard let todoID = int64Value(dict["id"]),
                  let text = nonEmptyString(dict["text"]) else { return false }
            let completed: Int64 = (boolValue(dict["completed"]) ?? false) ? 1 : 0
            let alarmAtMS = int64Value(dict["alarm_at"])
            let createdMS = int64Value(dict["created_at"])
            let updatedMS = int64Value(dict["updated_at"])
            let rawJSON = encodeJSON(dict)

            let before = db.totalChanges
            sqlite3_reset(upsertTodoStmt); sqlite3_clear_bindings(upsertTodoStmt)
            try db.bind(upsertTodoStmt, [
                todoID,
                text,
                completed,
                alarmAtMS as Any?,
                createdMS as Any?,
                updatedMS as Any?,
                rawJSON as Any?,
                nowMS,
                nowMS,
            ])
            _ = try db.step(upsertTodoStmt)
            return db.totalChanges > before
        }

        func upsertJournal(_ dict: [String: Any], nowMS: Int64) throws -> Bool {
            guard let journalID = int64Value(dict["id"]) else { return false }
            let title = nonEmptyString(dict["title"])
            let text = nonEmptyString(dict["text"] ?? dict["content"] ?? dict["body"])
            let createdMS = int64Value(dict["created_at"])
            let updatedMS = int64Value(dict["updated_at"])
            let rawJSON = encodeJSON(dict)

            let before = db.totalChanges
            sqlite3_reset(upsertJournalStmt); sqlite3_clear_bindings(upsertJournalStmt)
            try db.bind(upsertJournalStmt, [
                journalID,
                title as Any?,
                text as Any?,
                createdMS as Any?,
                updatedMS as Any?,
                rawJSON as Any?,
                nowMS,
                nowMS,
            ])
            _ = try db.step(upsertJournalStmt)
            return db.totalChanges > before
        }

        func upsertInsight(_ dict: [String: Any], nowMS: Int64) throws -> Bool {
            guard let insightID = int64Value(dict["id"]) else { return false }
            let title = nonEmptyString(dict["title"])
            let desc = nonEmptyString(dict["description"])
            let actionsJSON = (dict["suggested_actions"] as? [Any]).flatMap { encodeJSON($0) }
            let corrJSON = (dict["corrections"] as? [Any]).flatMap { $0.isEmpty ? nil : encodeJSON($0) }
            let generatedMS = int64Value(dict["generated_at"]) ?? int64Value(dict["created_at"])
            let tz = nonEmptyString(dict["timezone"])

            let before = db.totalChanges
            sqlite3_reset(upsertInsightStmt); sqlite3_clear_bindings(upsertInsightStmt)
            try db.bind(upsertInsightStmt, [
                insightID,
                title as Any?,
                desc as Any?,
                actionsJSON as Any?,
                corrJSON as Any?,
                generatedMS as Any?,
                tz as Any?,
                nowMS,
                nowMS,
            ])
            _ = try db.step(upsertInsightStmt)
            return db.totalChanges > before
        }

        func upsertLocation(_ dict: [String: Any], nowMS: Int64) throws -> Bool {
            guard let visitID = nonEmptyString(dict["visit_id"] ?? dict["id"]),
                  let startMS = int64Value(dict["start_at"]) else { return false }
            let endMS = int64Value(dict["end_at"])
            let durationMS = int64Value(dict["duration_ms"]) ?? endMS.map { max(0, $0 - startMS) }
            let lat = doubleValue(dict["latitude"])
            let lon = doubleValue(dict["longitude"])
            let sampleCount = int64Value(dict["sample_count"])
            let address = nonEmptyString(dict["address"])
            let devicesJSON = (dict["source_device_ids"] as? [Any]).flatMap { $0.isEmpty ? nil : encodeJSON($0) }

            let before = db.totalChanges
            sqlite3_reset(upsertLocationStmt); sqlite3_clear_bindings(upsertLocationStmt)
            try db.bind(upsertLocationStmt, [
                visitID,
                startMS,
                endMS as Any?,
                durationMS as Any?,
                lat as Any?,
                lon as Any?,
                sampleCount as Any?,
                address as Any?,
                devicesJSON as Any?,
                nowMS,
                nowMS,
            ])
            _ = try db.step(upsertLocationStmt)
            return db.totalChanges > before
        }
    }

    // MARK: - Private helpers

    private struct AuthFailureError: Error { let message: String; init(_ m: String) { message = m } }
    private struct RateLimitedError: Error { let message: String; init(_ m: String) { message = m } }
    private struct NotFoundError: Error { let message: String; init(_ m: String) { message = m } }

    private static func isNotFound(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("404") || lower.contains("not found")
    }

    private static func isAuthFailure(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("not logged in")
            || lower.contains("run \"bee login\"")
            || lower.contains("unauthorized")
            || lower.contains("401")
            || lower.contains("token expired")
            || lower.contains("invalid token")
    }

    private static func isRateLimited(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("429") || lower.contains("rate limit") || lower.contains("too many requests")
    }

    private static func syntheticUtteranceID(convID: Int64, trID: Int64, index: Int) -> Int64 {
        // Negative ID space guarantees no collision with server-assigned positive utterance IDs.
        let combined = (convID & 0xFFFF_FFFF) ^ ((trID & 0xFFFF) << 16) ^ Int64(index)
        return -(abs(combined) + 1)
    }

    private static func countWords(_ text: String) -> Int {
        text.split { $0.isWhitespace || $0.isNewline }.count
    }

    private static func utcDateString(epochMS: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(epochMS) / 1000.0)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let comps = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 2020, comps.month ?? 1, comps.day ?? 1)
    }

    private static func expandPath(_ raw: String) -> String {
        (raw as NSString).expandingTildeInPath
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let s = value as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let n = value as? Int { return n }
        if let n = value as? Int64 { return Int(n) }
        if let n = value as? Double, n.isFinite { return Int(n) }
        if let s = value as? String, let n = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) { return n }
        return nil
    }

    private static func int64Value(_ value: Any?) -> Int64? {
        if let n = value as? Int64 { return n }
        if let n = value as? Int { return Int64(n) }
        if let n = value as? NSNumber, !(value is Bool), CFGetTypeID(n) != CFBooleanGetTypeID() {
            return n.int64Value
        }
        if let s = value as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if let n = Int64(trimmed) { return n }
            if let ms = parseISO8601MS(trimmed) { return ms }
        }
        return nil
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let d = value as? Double, d.isFinite { return d }
        if let n = value as? NSNumber, !(value is Bool), CFGetTypeID(n) != CFBooleanGetTypeID() {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        if let s = value as? String, let d = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)), d.isFinite {
            return d
        }
        return nil
    }

    private static func boolValue(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
        if let i = value as? Int { return i != 0 }
        return nil
    }

    private static func parseISO8601MS(_ s: String) -> Int64? {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: s) { return Int64((d.timeIntervalSince1970 * 1000.0).rounded()) }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        if let d = f2.date(from: s) { return Int64((d.timeIntervalSince1970 * 1000.0).rounded()) }
        return nil
    }

    private static func nonNullJSON(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        return encodeJSON(value)
    }

    private static func encodeJSON(_ value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Lightweight SQLite connection wrapper (matches WisprArchive / GranolaArchive)

    private struct Deadline {
        let limitNS: UInt64
        init(started: UInt64, seconds: TimeInterval) {
            let delta = UInt64(max(0, seconds) * 1_000_000_000.0)
            limitNS = started &+ delta
        }
        var expired: Bool { DispatchTime.now().uptimeNanoseconds >= limitNS }
        var remainingSeconds: TimeInterval {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < limitNS else { return 0 }
            return TimeInterval(limitNS - now) / 1_000_000_000.0
        }
    }

    private final class Connection {
        private var db: OpaquePointer?
        private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        private let deadline: Deadline

        init(_ url: URL, deadline: Deadline) throws {
            self.deadline = deadline
            let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
            guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK else {
                let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
                if let db { sqlite3_close(db) }
                throw StorageError("Bee database: \(message)")
            }
            sqlite3_busy_timeout(db, 3000)
        }

        deinit { if let db { sqlite3_close(db) } }

        var totalChanges: Int32 { sqlite3_total_changes(db) }

        func exec(_ sql: String) throws {
            var err: UnsafeMutablePointer<CChar>?
            let rc = sqlite3_exec(db, sql, nil, nil, &err)
            if rc != SQLITE_OK {
                let msg = err.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
                if let err { sqlite3_free(err) }
                throw StorageError("Bee database: \(msg) (\(rc))")
            }
        }

        func prepare(_ sql: String) throws -> OpaquePointer {
            var stmt: OpaquePointer?
            let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
            guard rc == SQLITE_OK, let stmt else {
                throw StorageError("Bee database prepare failed: \(String(cString: sqlite3_errmsg(db))) (\(rc))")
            }
            return stmt
        }

        func bind(_ stmt: OpaquePointer, _ values: [Any?]) throws {
            for (index, value) in values.enumerated() {
                let col = Int32(index + 1)
                let rc: Int32
                switch value {
                case nil:
                    rc = sqlite3_bind_null(stmt, col)
                case let s as String:
                    rc = s.withCString { sqlite3_bind_text(stmt, col, $0, -1, transient) }
                case let n as Int64:
                    rc = sqlite3_bind_int64(stmt, col, n)
                case let n as Int:
                    rc = sqlite3_bind_int64(stmt, col, Int64(n))
                case let d as Double:
                    rc = d.isFinite ? sqlite3_bind_double(stmt, col, d) : sqlite3_bind_null(stmt, col)
                default:
                    rc = sqlite3_bind_null(stmt, col)
                }
                guard rc == SQLITE_OK else {
                    throw StorageError("Bee database bind failed at \(col): \(String(cString: sqlite3_errmsg(db))) (\(rc))")
                }
            }
        }

        func step(_ stmt: OpaquePointer) throws -> Bool {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW { return true }
            if rc == SQLITE_DONE { return false }
            throw StorageError("Bee database step failed: \(String(cString: sqlite3_errmsg(db))) (\(rc))")
        }

        func integer(_ sql: String) throws -> Int64 {
            let stmt = try prepare(sql)
            defer { sqlite3_finalize(stmt) }
            guard try step(stmt) else { return 0 }
            return sqlite3_column_int64(stmt, 0)
        }

        func strings(_ sql: String) throws -> [String] {
            let stmt = try prepare(sql)
            defer { sqlite3_finalize(stmt) }
            var out: [String] = []
            while try step(stmt) {
                if let cStr = sqlite3_column_text(stmt, 0) {
                    out.append(String(cString: cStr))
                }
            }
            return out
        }
    }
}
