import Foundation

public struct LeaderPortalTarget: Equatable {
    public let key: String
    public let title: String
    public let url: String
    public let matchSubstring: String

    public init(key: String, title: String, url: String, matchSubstring: String) {
        self.key = key
        self.title = title
        self.url = url
        self.matchSubstring = matchSubstring
    }
}

/// Commands bound to `\[letter]` outside editable inputs & terminals.
/// Typing double backslash (`\\`) immediately disarms this engine so Alfred's
/// `\\t`, `\\g`, `\\l`, `\\w`, `\\ts`, `\\ms` snippets pass through with zero collision!
public enum LeaderCommand: String, CaseIterable, Equatable {
    case translate
    case agentInbox
    case alfredText
    case alfredPortal
    case alfredFiles
    case alfredTimestamp
    case alfredAvailability
    case cheatSheet
    // Direct 2-key jump shortcuts for high-frequency work portals (focuses existing Chrome tab or opens it).
    case portalGmail
    case portalWorkMail
    case portalLinear
    case portalMercury
    case portalGitHub
    case portalStripe
    case portalDrive

    public var shortcutDisplay: String {
        switch self {
        case .translate: return "\\r"
        case .agentInbox: return "\\a"
        case .alfredText: return "\\t"
        case .alfredPortal: return "\\g"
        case .alfredFiles: return "\\f"
        case .alfredTimestamp: return "\\u"
        case .alfredAvailability: return "\\v"
        case .cheatSheet: return "\\?"
        case .portalGmail: return "\\m"
        case .portalWorkMail: return "\\w"
        case .portalLinear: return "\\l"
        case .portalMercury: return "\\b"
        case .portalGitHub: return "\\h"
        case .portalStripe: return "\\s"
        case .portalDrive: return "\\d"
        }
    }

    public var label: String {
        switch self {
        case .translate: return "Reading-First Translate Overlay"
        case .agentInbox: return "Toggle Unresponded Agents Inbox"
        case .alfredText: return "Alfred 't ' — Text Friends"
        case .alfredPortal: return "Alfred 'g ' — Portal & Tab Jumper"
        case .alfredFiles: return "Alfred 'dl ' — Recent Files"
        case .alfredTimestamp: return "Alfred 'ts ' — Unix Timestamp"
        case .alfredAvailability: return "Alfred 'avail ' — Calendar Availability"
        case .cheatSheet: return "Show \\[letter] Cheat Sheet"
        case .portalGmail: return "Gmail Personal (u/0)"
        case .portalWorkMail: return "Gmail Work (u/1)"
        case .portalLinear: return "Linear"
        case .portalMercury: return "Mercury Bank"
        case .portalGitHub: return "GitHub"
        case .portalStripe: return "Stripe Dashboard"
        case .portalDrive: return "Google Drive"
        }
    }

    public var alfredQuery: String? {
        switch self {
        case .alfredText: return "t "
        case .alfredPortal: return "g "
        case .alfredFiles: return "dl "
        case .alfredTimestamp: return "ts "
        case .alfredAvailability: return "avail "
        default: return nil
        }
    }

    public var portalTarget: LeaderPortalTarget? {
        switch self {
        case .portalGmail:
            return LeaderPortalTarget(key: "gmail", title: "Gmail Personal", url: "https://mail.google.com/mail/u/0/#inbox", matchSubstring: "mail.google.com/mail/u/0")
        case .portalWorkMail:
            return LeaderPortalTarget(key: "wmail", title: "Gmail Work", url: "https://mail.google.com/mail/u/1/#inbox", matchSubstring: "mail.google.com/mail/u/1")
        case .portalLinear:
            return LeaderPortalTarget(key: "linear", title: "Linear", url: "https://linear.app/", matchSubstring: "linear.app")
        case .portalMercury:
            return LeaderPortalTarget(key: "mercury", title: "Mercury", url: "https://app.mercury.com/dashboard", matchSubstring: "app.mercury.com")
        case .portalGitHub:
            return LeaderPortalTarget(key: "github", title: "GitHub", url: "https://github.com/", matchSubstring: "github.com")
        case .portalStripe:
            return LeaderPortalTarget(key: "stripe", title: "Stripe", url: "https://dashboard.stripe.com/", matchSubstring: "dashboard.stripe.com")
        case .portalDrive:
            return LeaderPortalTarget(key: "drive", title: "Google Drive", url: "https://drive.google.com/drive/u/0/my-drive", matchSubstring: "drive.google.com")
        default:
            return nil
        }
    }

    public var isPortalShortcut: Bool { portalTarget != nil }
}

/// Snapshot of the focused UI element used to enforce zero-collision typing safety.
public struct LeaderInputContext: Equatable {
    public static let editableAXRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXComboBox",
        "AXSearchField",
    ]

    public static let terminalAndEditorBundles: Set<String> = [
        "com.mitchellh.ghostty",
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.microsoft.vscode",
        "com.apple.dt.xcode",
    ]

    public let focusedRole: String?
    public let bundleID: String?
    public let hasSelectedText: Bool

    public init(focusedRole: String? = nil, bundleID: String? = nil, hasSelectedText: Bool = false) {
        self.focusedRole = focusedRole
        self.bundleID = bundleID
        self.hasSelectedText = hasSelectedText
    }

    public var isEditableRole: Bool {
        guard let role = focusedRole else { return false }
        return Self.editableAXRoles.contains(role)
    }

    public var isTerminalOrEditor: Bool {
        guard let bid = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !bid.isEmpty else {
            return false
        }
        return Self.terminalAndEditorBundles.contains(bid)
    }

    /// True whenever single `\` must pass through untouched so `\n`, `\t`, `\u`, LaTeX, paths, etc. never break.
    public var requiresDoubleBackslash: Bool {
        isEditableRole || isTerminalOrEditor
    }
}

public enum LeaderChordDecision: Equatable {
    case none
    /// Fire the command; `eraseBackspaces` is 0 because single-`\` chords only fire outside editable fields
    /// (or on non-empty selections for `\r`), while `\\` immediately disarms to avoid colliding with Alfred snippets.
    case fire(command: LeaderCommand, eraseBackspaces: Int)
}

/// Pure, unit-testable `\[letter]` leader chord state machine.
/// - Outside editable inputs & terminals: single `\` + command key within 450ms fires immediately.
/// - Inside editable inputs & terminals: single `\` passes through untouched (except `\r` with non-empty `AXSelectedText`).
/// - Double backslash (`\\`): IMMEDIATELY disarms and suppresses for 650ms so Alfred `\\t`/`\\g`/`\\l`/`\\w`/`\\ts`/`\\ms`
///   snippets ALWAYS pass through untouched with zero collision!
public final class LeaderChordEngine {
    // Standard macOS US ANSI virtual key codes (Carbon Events.h)
    public static let keyBackslash: Int64 = 42
    public static let keyR: Int64 = 15
    public static let keyA: Int64 = 0
    public static let keyT: Int64 = 17
    public static let keyG: Int64 = 5
    public static let keyF: Int64 = 3
    public static let keyU: Int64 = 32
    public static let keyV: Int64 = 9
    public static let keySlash: Int64 = 44
    // Direct portal key codes
    public static let keyP: Int64 = 35
    public static let keyC: Int64 = 8
    public static let keyM: Int64 = 46
    public static let keyW: Int64 = 13
    public static let keyL: Int64 = 37
    public static let keyB: Int64 = 11
    public static let keyH: Int64 = 4
    public static let keyS: Int64 = 1
    public static let keyD: Int64 = 2

    // CGEventFlags bit masks
    public static let maskShift: Int64 = 0x0002_0000
    public static let maskControl: Int64 = 0x0004_0000
    public static let maskOption: Int64 = 0x0008_0000
    public static let maskCommand: Int64 = 0x0010_0000
    private static let nonShiftModsMask: Int64 = maskControl | maskOption | maskCommand

    public static let singleChordWindowMS: Int64 = 450
    public static let doubleLeaderDisarmWindowMS: Int64 = 500
    public static let doubleBackslashSuppressionMS: Int64 = 650

    public var enabled: Bool = true

    private enum State {
        case idle
        case armedSingle(atMS: Int64, suppressSingle: Bool, hasSelection: Bool)
        case suppressedDoubleBackslash(untilMS: Int64)
    }

    private var state: State = .idle

    public init(enabled: Bool = true) {
        self.enabled = enabled
    }

    public func reset() {
        state = .idle
    }

    public var isArmed: Bool {
        if case .armedSingle = state { return true }
        return false
    }

    /// Process a single non-repeat keyDown event.
    public func handleKeyDown(
        keyCode: Int64,
        flags: Int64,
        nowMS: Int64,
        context: LeaderInputContext
    ) -> LeaderChordDecision {
        guard enabled else {
            state = .idle
            return .none
        }

        // Ignore any shortcut with Command, Option, or Control held
        if (flags & Self.nonShiftModsMask) != 0 {
            state = .idle
            return .none
        }
        let shiftHeld = (flags & Self.maskShift) != 0

        // Backslash (`\` without Shift — Shift+\ is `|`)
        if keyCode == Self.keyBackslash && !shiftHeld {
            switch state {
            case .armedSingle(let firstMS, _, _):
                // Double backslash `\\` -> IMMEDIATELY disarm so Alfred `\\t`/`\\g`/`\\l`/`\\w`/`\\ts`/`\\ms` pass through!
                if nowMS >= firstMS && (nowMS - firstMS) <= Self.doubleLeaderDisarmWindowMS {
                    state = .suppressedDoubleBackslash(untilMS: nowMS + Self.doubleBackslashSuppressionMS)
                    return .none
                }
            case .suppressedDoubleBackslash(let untilMS):
                if nowMS <= untilMS {
                    state = .suppressedDoubleBackslash(untilMS: nowMS + Self.doubleBackslashSuppressionMS)
                    return .none
                }
            case .idle:
                break
            }
            state = .armedSingle(
                atMS: nowMS,
                suppressSingle: context.requiresDoubleBackslash,
                hasSelection: context.hasSelectedText
            )
            return .none
        }

        let currentState = state
        switch currentState {
        case .idle:
            return .none
        case .suppressedDoubleBackslash(let untilMS):
            // Let the Alfred snippet characters (e.g. `t`, `g`, `l`, `w`, `ts`, `ms`) pass through cleanly.
            if nowMS > untilMS {
                state = .idle
            }
            return .none
        case .armedSingle(let armedMS, let suppressSingle, let hasSelection):
            state = .idle
            guard let command = Self.command(for: keyCode, shiftHeld: shiftHeld) else {
                return .none
            }
            guard nowMS >= armedMS && (nowMS - armedMS) <= Self.singleChordWindowMS else {
                return .none
            }
            if !suppressSingle {
                return .fire(command: command, eraseBackspaces: 0)
            }
            // Inside editable inputs or terminals: single `\r` still triggers translation on non-empty selection.
            if hasSelection && command == .translate {
                return .fire(command: .translate, eraseBackspaces: 0)
            }
            return .none
        }
    }

    public static func command(for keyCode: Int64, shiftHeld: Bool) -> LeaderCommand? {
        if keyCode == keySlash && shiftHeld {
            return .cheatSheet
        }
        guard !shiftHeld else { return nil }
        switch keyCode {
        case keyR: return .translate
        case keyA: return .agentInbox
        case keyT: return .alfredText
        case keyG: return .alfredPortal
        case keyF: return .alfredFiles
        case keyU: return .alfredTimestamp
        case keyV: return .alfredAvailability
        case keyM: return .portalGmail
        case keyW: return .portalWorkMail
        case keyL: return .portalLinear
        case keyB: return .portalMercury
        case keyH: return .portalGitHub
        case keyS: return .portalStripe
        case keyD: return .portalDrive
        default: return nil
        }
    }
}
