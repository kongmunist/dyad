import Foundation

/// The plan written by `tools/hotkey_plan.py`: per app or website, up to three slots, each a
/// short chain of steps that can be replayed without a pointer. Unknown fields are ignored.
public struct HotkeyPlan: Codable, Equatable {
    public struct Step: Codable, Equatable {
        /// "press" (find an element and act on it) or "key" (post a shortcut).
        public var type: String
        /// For "press": "press" (AXPress), "focus" (keyboard focus) or "menu" (menu-bar item).
        public var action: String?
        public var role: String?
        /// Which identity `value` is: "url", "name", "inner" or "selector".
        public var match: String?
        public var value: String?
        public var label: String?
        public var combo: String?
        public var keyCode: Int?
        public var flags: UInt64?
        enum CodingKeys: String, CodingKey {
            case type, action, role, match, value, label, combo, flags
            case keyCode = "key_code"
        }
        public init(type: String, action: String? = nil, role: String? = nil, match: String? = nil,
                    value: String? = nil, label: String? = nil, combo: String? = nil,
                    keyCode: Int? = nil, flags: UInt64? = nil) {
            self.type = type; self.action = action; self.role = role; self.match = match
            self.value = value; self.label = label; self.combo = combo; self.keyCode = keyCode; self.flags = flags
        }
    }
    public struct Slot: Codable, Equatable {
        public var id: String
        public var title: String
        public var steps: [Step]
        public var stopBefore: String?
        enum CodingKeys: String, CodingKey {
            case id, title, steps
            case stopBefore = "stop_before"
        }
    }
    public struct Scope: Codable, Equatable {
        public var slots: [String: Slot]
    }
    public var version: Int
    public var scopes: [String: Scope]

    public static let supportedVersion = 1

    public static func load(_ url: URL) throws -> HotkeyPlan {
        let plan = try JSONDecoder().decode(HotkeyPlan.self, from: Data(contentsOf: url))
        guard plan.version == supportedVersion else { throw PlanError.unsupportedVersion(plan.version) }
        return plan
    }
    public enum PlanError: Error, Equatable { case unsupportedVersion(Int) }

    /// The slots for the frontmost context: the website when it has any, else the app.
    public func slots(app: String?, url: String?) -> (scope: String, slots: [String: Slot]) {
        let preferred = HotkeyMatching.scope(app: app, url: url)
        if let found = scopes[preferred], !found.slots.isEmpty { return (preferred, found.slots) }
        let fallback = HotkeyMatching.scope(app: app, url: nil)
        if let found = scopes[fallback] { return (fallback, found.slots) }
        return (preferred, [:])
    }
}

/// The same naming and matching rules as the Python planner, so that what was counted in
/// the logs is what gets found on screen.
public enum HotkeyMatching {
    public static let labelLimit = 80

    /// A label as displayed: whitespace collapsed and bounded (`clean_label` in top_actions.py).
    public static func cleanLabel(_ text: String?) -> String {
        let words = (text ?? "").split(whereSeparator: { $0.isWhitespace })
        return String(words.joined(separator: " ").prefix(labelLimit))
    }

    /// `web:<host>` for an http(s) page (leading `www.` dropped, port kept), else `app:<name>`.
    public static func scope(app: String?, url: String?) -> String {
        if let url, let parts = URLComponents(string: url), let scheme = parts.scheme?.lowercased(),
           scheme == "http" || scheme == "https", var host = parts.host?.lowercased(), !host.isEmpty {
            if host.hasPrefix("www.") { host.removeFirst(4) }
            if let port = parts.port { host += ":\(port)" }
            return "web:" + host
        }
        return "app:" + (app ?? "unknown")
    }

    /// The selectors the planner can have stored for an element: `#id`, else `.a.b.c`
    /// from its first three classes.
    public static func selector(domID: String?, classes: [String]) -> String? {
        if let domID, !domID.isEmpty { return "#" + domID }
        return classes.isEmpty ? nil : "." + classes.prefix(3).joined(separator: ".")
    }

    /// Whether an element described by these attributes is the target of a "press" step.
    /// `inner` is evaluated lazily because finding it costs extra accessibility calls.
    public static func matches(_ step: HotkeyPlan.Step, role: String, name: String?, url: String?,
                               domID: String?, classes: [String], inner: () -> String?) -> Bool {
        guard let wanted = step.value, !wanted.isEmpty, "AX" + (step.role ?? "") == role else { return false }
        switch step.match {
        case "url": return url == wanted
        case "name": return cleanLabel(name) == wanted
        case "inner": return cleanLabel(name).isEmpty && cleanLabel(inner()) == wanted
        case "selector": return selector(domID: domID, classes: classes) == wanted
        default: return false
        }
    }
}
