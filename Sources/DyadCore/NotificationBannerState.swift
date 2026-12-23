import Foundation

public struct NotificationAppIdentity: Equatable {
    public let name: String
    public let bundleID: String
    public let aliases: [String]
    public init(name: String, bundleID: String, aliases: [String] = []) {
        self.name = name; self.bundleID = bundleID; self.aliases = aliases
    }
}

public enum NotificationOriginResolver {
    /// Match only the leading app label against known applications. A message
    /// mentioning an app, a sender, or an arbitrary description prefix is not
    /// evidence of origin. Longer names win (including app names with commas).
    public static func resolve(description: String, apps: [NotificationAppIdentity]) -> NotificationAppIdentity? {
        let text = description.trimmingCharacters(in: .whitespacesAndNewlines)
        var matches: [(NotificationAppIdentity, Int)] = []
        for app in apps {
            for name in Set([app.name] + app.aliases) where !name.isEmpty {
                if text == name || text.hasPrefix(name + ", ") {
                    matches.append((app, name.count))
                }
            }
        }
        guard let length = matches.map(\.1).max() else { return nil }
        let best = matches.filter { $0.1 == length }
        // Two installed apps with the same displayed name are ambiguous.
        guard Set(best.map { $0.0.bundleID }).count == 1 else { return nil }
        return best.first?.0
    }
}

/// Notification Center's AX subroles are undocumented and may change with macOS.
/// Keep classification separate from the collector so widgets/history cannot
/// silently become notification-arrival evidence.
public enum NotificationBannerRole {
    public static let known: Set<String> = [
        "AXNotificationCenterBanner", "AXNotificationCenterBannerStack",
        "AXNotificationCenterAlert", "AXNotificationCenterAlertStack",
        "AXNotificationCenterNotification", "AXNotificationCenterBannerWindow"
    ]
    public static func accepts(subrole: String?, historyOpen: Bool, visible: Bool) -> Bool {
        !historyOpen && visible && known.contains(subrole ?? "")
    }
}

/// Identity is a collector-local token for an AX element, never a message ID.
public struct NotificationBannerObservation: Equatable {
    public let token: Int
    public let fingerprint: String
    public let app: String?
    public let bundleID: String?
    public init(token: Int, fingerprint: String, app: String? = nil, bundleID: String? = nil) {
        self.token = token; self.fingerprint = fingerprint; self.app = app; self.bundleID = bundleID
    }
}

public struct NotificationBannerTransition: Equatable {
    public let event: String
    public let banner: NotificationBannerObservation
}

/// A content change in a reused AX element is an update, not another arrival.
/// Fingerprints are memory-only and must not be included in emitted telemetry.
public struct NotificationBannerState {
    private var previous: [Int: NotificationBannerObservation] = [:]
    private var baseline = true
    public init() {}
    public mutating func reset() { previous = [:]; baseline = true }
    public mutating func update(_ observations: [NotificationBannerObservation], complete: Bool = true) -> [NotificationBannerTransition] {
        guard complete else { return [] }
        let current = Dictionary(observations.map { ($0.token, $0) }, uniquingKeysWith: { first, _ in first })
        var output: [NotificationBannerTransition] = []
        for token in current.keys.sorted() {
            let next = current[token]!
            if let old = previous[token] {
                if old != next { output.append(.init(event: "updated", banner: next)) }
            } else {
                output.append(.init(event: baseline ? "already_visible" : "appeared", banner: next))
            }
        }
        for token in previous.keys.sorted() where current[token] == nil {
            output.append(.init(event: "disappeared", banner: previous[token]!))
        }
        previous = current; baseline = false
        return output
    }
}

/// Time-bounded signal gate for live notification banners (`appeared` / `updated` transitions).
/// Absorbs rapid macOS banner re-creation jitter (same text within 10s) without permanently
/// blacklisting recurring notifications that reuse identical copy on later turns (e.g. ChatGPT/Codex).
public struct NotificationBannerSignalGate {
    public static let dedupeWindowMS: Int64 = 10_000
    private var lastSignaledByFingerprint: [String: Int64] = [:]

    public init() {}

    public mutating func shouldSignal(event: String, fingerprint: String, nowMS: Int64) -> Bool {
        guard event == "appeared" || event == "updated" else { return false }
        guard !fingerprint.isEmpty else { return true }
        lastSignaledByFingerprint = lastSignaledByFingerprint.filter {
            nowMS >= $0.value && (nowMS - $0.value) <= Self.dedupeWindowMS
        }
        if let last = lastSignaledByFingerprint[fingerprint],
           nowMS >= last,
           (nowMS - last) <= Self.dedupeWindowMS {
            return false
        }
        lastSignaledByFingerprint[fingerprint] = nowMS
        return true
    }

    public mutating func reset() {
        lastSignaledByFingerprint.removeAll()
    }
}
