import Foundation

/// Canonical path resolution for Dyad's local data directory and optional personal config.
///
/// Resolution order for `dataDirectory`:
/// 1. `DYAD_DATA_DIR` environment variable (if set & non-empty)
/// 2. `~/Library/Application Support/Dyad` (including symlinks)
/// 3. `~/Library/Application Support/ActivityTracker` (seamless fallback for existing upgrades)
/// 4. Default new-install path: `~/Library/Application Support/Dyad`
public enum DyadPaths {
    public static func dataDirectory(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["DYAD_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dyadDir = appSupport.appendingPathComponent("Dyad", isDirectory: true)
        if pathExists(dyadDir.path, fileManager: fileManager) {
            return dyadDir
        }
        let legacyDir = appSupport.appendingPathComponent("ActivityTracker", isDirectory: true)
        if pathExists(legacyDir.path, fileManager: fileManager) {
            return legacyDir
        }
        return dyadDir
    }

    public static func personalConfigURL(
        dataDirectory: URL? = nil,
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        if let override = environment["DYAD_PERSONAL_CONFIG"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            if fileManager.fileExists(atPath: url.path) { return url }
        }
        let dir = dataDirectory ?? self.dataDirectory(fileManager: fileManager, environment: environment)
        let inData = dir.appendingPathComponent("personal.json")
        if fileManager.fileExists(atPath: inData.path) { return inData }
        let xdg = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/dyad/personal.json")
        if fileManager.fileExists(atPath: xdg.path) { return xdg }
        return nil
    }

    private static func pathExists(_ path: String, fileManager: FileManager) -> Bool {
        if fileManager.fileExists(atPath: path) { return true }
        // Also return true for an existing symlink (even if its target is mounted later).
        return (try? fileManager.attributesOfItem(atPath: path)) != nil
    }
}

/// Optional local-only personalization loaded from `<data_dir>/personal.json` or
/// `~/.config/dyad/personal.json`. Keeps personal portals, company domains, calendar allowlists,
/// and priority messaging contacts completely out of the shared Dyad repository.
public struct PersonalConfig: Codable, Equatable {
    public struct GlobalPortal: Codable, Equatable {
        /// Slot 1..5 corresponding to `⌘⇧6`, `⌘⇧7`, `⌘⇧8`, `⌘⇧9`, `⌘⇧0`.
        public let slot: Int
        public let name: String
        public let url: String?
        public let matchSubstring: String?
        public let appPath: String?
        public let bundleID: String?

        public init(
            slot: Int,
            name: String,
            url: String? = nil,
            matchSubstring: String? = nil,
            appPath: String? = nil,
            bundleID: String? = nil
        ) {
            self.slot = slot
            self.name = name
            self.url = url
            self.matchSubstring = matchSubstring
            self.appPath = appPath
            self.bundleID = bundleID
        }
    }

    public struct PriorityMessageThread: Codable, Equatable {
        public let keyword: String
        public let label: String
        public let priority: Int?
        public let url: String?

        public init(keyword: String, label: String, priority: Int? = nil, url: String? = nil) {
            self.keyword = keyword
            self.label = label
            self.priority = priority
            self.url = url
        }
    }

    public struct FocusOverrides: Codable, Equatable {
        public let creationApps: [String]
        public let creationBundleIDs: [String]
        public let creationDomains: [String]
        public let shipApps: [String]
        public let shipDomains: [String]
        public let aiApps: [String]
        public let brandKeywords: [String]
        public let priorityMessageThreads: [PriorityMessageThread]
        public let domainTitleAliases: [String: String]
        public let passiveBookmarkIgnoreURLs: [String]
        public let phoneAppNames: [String: String]
        public let engineeringApps: [String]
        public let engineeringHosts: [String]
        public let writingHosts: [String]

        public init(
            creationApps: [String] = [],
            creationBundleIDs: [String] = [],
            creationDomains: [String] = [],
            shipApps: [String] = [],
            shipDomains: [String] = [],
            aiApps: [String] = [],
            brandKeywords: [String] = [],
            priorityMessageThreads: [PriorityMessageThread] = [],
            domainTitleAliases: [String: String] = [:],
            passiveBookmarkIgnoreURLs: [String] = [],
            phoneAppNames: [String: String] = [:],
            engineeringApps: [String] = [],
            engineeringHosts: [String] = [],
            writingHosts: [String] = []
        ) {
            self.creationApps = creationApps
            self.creationBundleIDs = creationBundleIDs
            self.creationDomains = creationDomains
            self.shipApps = shipApps
            self.shipDomains = shipDomains
            self.aiApps = aiApps
            self.brandKeywords = brandKeywords
            self.priorityMessageThreads = priorityMessageThreads
            self.domainTitleAliases = domainTitleAliases
            self.passiveBookmarkIgnoreURLs = passiveBookmarkIgnoreURLs
            self.phoneAppNames = phoneAppNames
            self.engineeringApps = engineeringApps
            self.engineeringHosts = engineeringHosts
            self.writingHosts = writingHosts
        }

        enum CodingKeys: String, CodingKey {
            case creationApps, creationBundleIDs, creationDomains
            case shipApps, shipDomains, aiApps, brandKeywords
            case priorityMessageThreads, domainTitleAliases
            case passiveBookmarkIgnoreURLs, phoneAppNames
            case engineeringApps, engineeringHosts, writingHosts
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            creationApps = try c.decodeIfPresent([String].self, forKey: .creationApps) ?? []
            creationBundleIDs = try c.decodeIfPresent([String].self, forKey: .creationBundleIDs) ?? []
            creationDomains = try c.decodeIfPresent([String].self, forKey: .creationDomains) ?? []
            shipApps = try c.decodeIfPresent([String].self, forKey: .shipApps) ?? []
            shipDomains = try c.decodeIfPresent([String].self, forKey: .shipDomains) ?? []
            aiApps = try c.decodeIfPresent([String].self, forKey: .aiApps) ?? []
            brandKeywords = try c.decodeIfPresent([String].self, forKey: .brandKeywords) ?? []
            priorityMessageThreads = try c.decodeIfPresent([PriorityMessageThread].self, forKey: .priorityMessageThreads) ?? []
            domainTitleAliases = try c.decodeIfPresent([String: String].self, forKey: .domainTitleAliases) ?? [:]
            passiveBookmarkIgnoreURLs = try c.decodeIfPresent([String].self, forKey: .passiveBookmarkIgnoreURLs) ?? []
            phoneAppNames = try c.decodeIfPresent([String: String].self, forKey: .phoneAppNames) ?? [:]
            engineeringApps = try c.decodeIfPresent([String].self, forKey: .engineeringApps) ?? []
            engineeringHosts = try c.decodeIfPresent([String].self, forKey: .engineeringHosts) ?? []
            writingHosts = try c.decodeIfPresent([String].self, forKey: .writingHosts) ?? []
        }
    }

    public let calendarAllowlist: [String]
    public let globalPortals: [GlobalPortal]
    public let knownPortalHosts: [String]
    public let directPortalHints: [String: [String]] // host -> [name, shortcut]
    public let focus: FocusOverrides

    public static let empty = PersonalConfig()

    public init(
        calendarAllowlist: [String] = [],
        globalPortals: [GlobalPortal] = [],
        knownPortalHosts: [String] = [],
        directPortalHints: [String: [String]] = [:],
        focus: FocusOverrides = FocusOverrides()
    ) {
        self.calendarAllowlist = calendarAllowlist
        self.globalPortals = globalPortals
        self.knownPortalHosts = knownPortalHosts
        self.directPortalHints = directPortalHints
        self.focus = focus
    }

    enum CodingKeys: String, CodingKey {
        case calendarAllowlist, globalPortals, knownPortalHosts, directPortalHints, focus
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        calendarAllowlist = try c.decodeIfPresent([String].self, forKey: .calendarAllowlist) ?? []
        globalPortals = try c.decodeIfPresent([GlobalPortal].self, forKey: .globalPortals) ?? []
        knownPortalHosts = try c.decodeIfPresent([String].self, forKey: .knownPortalHosts) ?? []
        directPortalHints = try c.decodeIfPresent([String: [String]].self, forKey: .directPortalHints) ?? [:]
        focus = try c.decodeIfPresent(FocusOverrides.self, forKey: .focus) ?? FocusOverrides()
    }

    private static let lock = NSLock()
    private static var _current: PersonalConfig?

    /// Shared loaded configuration (safe to read from any queue).
    /// Returns `.empty` cleanly when no `personal.json` is installed (or in unit tests when
    /// `DYAD_PERSONAL_CONFIG=none`).
    public static var current: PersonalConfig {
        lock.lock()
        defer { lock.unlock() }
        if let existing = _current { return existing }
        let loaded = loadFromDisk()
        _current = loaded
        return loaded
    }

    public static func reload(from url: URL? = nil) -> PersonalConfig {
        let loaded = loadFromDisk(explicitURL: url)
        lock.lock()
        _current = loaded
        lock.unlock()
        return loaded
    }

    public static func setForTesting(_ config: PersonalConfig?) {
        lock.lock()
        _current = config
        lock.unlock()
    }

    public static func loadFromDisk(
        explicitURL: URL? = nil,
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> PersonalConfig {
        if let override = environment["DYAD_PERSONAL_CONFIG"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           override.lowercased() == "none" {
            return .empty
        }
        guard let url = explicitURL ?? DyadPaths.personalConfigURL(fileManager: fileManager, environment: environment),
              let data = try? Data(contentsOf: url),
              let parsed = try? JSONDecoder().decode(PersonalConfig.self, from: data) else {
            return .empty
        }
        return parsed
    }
}
