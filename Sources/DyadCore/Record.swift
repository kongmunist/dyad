import Foundation
import Darwin

public struct Stamp: Equatable {
    public let epochMS: Int64
    public let continuousNS: Int64
    public init(epochMS: Int64, continuousNS: Int64) {
        self.epochMS = epochMS
        self.continuousNS = continuousNS
    }
    public static func now() -> Stamp {
        Stamp(epochMS: Int64(Date().timeIntervalSince1970 * 1000),
              continuousNS: Int64(nanoseconds(mach_continuous_time())))
    }
    public static func nanoseconds(_ ticks: UInt64) -> UInt64 {
        // Divide before multiplying to avoid overflow on machines with long uptimes.
        let info = timebase
        return (ticks / UInt64(info.denom)) * UInt64(info.numer)
            + (ticks % UInt64(info.denom)) * UInt64(info.numer) / UInt64(info.denom)
    }
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()
}

public enum Kind: Int64 {
    case context = 1, keyDown = 2, modifiers = 3, lifecycle = 4, heartbeat = 5
    case metadata = 6, battery = 7, network = 8, storage = 9
    case mouseMove = 10, mouseDown = 11, mouseUp = 12
    case clickTarget = 13, imu = 14, listening = 15, keyUp = 16
}

public struct Record {
    public var sequence: Int64 = 0 // Assigned under the ingress lock, including rejected events.
    public let stamp: Stamp
    public let kind: Kind
    public let pid: Int32?
    public let payload: String?
    public let keyCode: Int64?
    public let flags: Int64?
    public let isRepeat: Bool?
    public let sourceNS: Int64?
    public var mouse: MouseSample?
    public var imu: IMUChunk?

    public init(stamp: Stamp = .now(), kind: Kind, pid: Int32? = nil,
                payload: String? = nil, keyCode: Int64? = nil, flags: Int64? = nil,
                isRepeat: Bool? = nil, sourceNS: Int64? = nil, mouse: MouseSample? = nil,
                imu: IMUChunk? = nil) {
        self.stamp = stamp; self.kind = kind; self.pid = pid
        self.payload = payload; self.keyCode = keyCode; self.flags = flags
        self.isRepeat = isRepeat; self.sourceNS = sourceNS; self.mouse = mouse
        self.imu = imu
    }
}

public struct WindowContext: Codable, Equatable {
    public var app: String?
    public var bundleID: String?
    public var appPath: String?
    public var pid: Int32?
    public var title: String?
    public var document: String?
    public var role: String?
    public var subrole: String?
    public var windowToken: Int?
    /// Set only when the focused window is not a standard window (Quick Look, sheet, dialog, AXUnknown).
    public var mainWindowTitle: String?
    /// Active display owning the focused window (from AX position/size matched to CGDisplayBounds).
    public var displayID: UInt32?
    public var displayBuiltin: Bool?
    /// Quantized window geometry (40px steps) and fullscreen/size bucket so 1px nudges don't churn contexts.
    public var windowFullscreen: Bool?
    public var windowSizeBucket: String?
    public var windowWidthPx: Int?
    public var windowHeightPx: Int?
    public var state: String
    public var accessibility: String
    public init(state: String = "active", accessibility: String = "unknown") {
        self.state = state; self.accessibility = accessibility
    }
    public func json() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
    /// Removes leading Unicode Braille spinner characters (`U+2800..U+28FF`) and any
    /// immediately following horizontal whitespace (e.g. Ghostty CLI progress spinners).
    public static func strippingLeadingBrailleSpinner(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return text }
        var scalars = text.unicodeScalars[...]
        var strippedBraille = false
        while let first = scalars.first {
            if (0x2800...0x28FF).contains(first.value) {
                strippedBraille = true
                scalars.removeFirst()
            } else if strippedBraille && (first == " " || first == "\t" || first == "\u{00A0}") {
                scalars.removeFirst()
            } else {
                break
            }
        }
        guard strippedBraille else { return text }
        return String(scalars)
    }
    /// Returns true if `text` is a transient internal Ghostty probe marker (`__dyad_probe_<pid>_<ns>__`)
    /// written briefly by `dyad-agent-stop-hook` to identify split panes.
    public static func isTransientProbeTitle(_ text: String?) -> Bool {
        guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        return raw.hasPrefix("__dyad_probe_") && raw.hasSuffix("__")
    }
    public func normalizedForFilter() -> WindowContext {
        var copy = self
        let cleanTitle = Self.strippingLeadingBrailleSpinner(title)
        copy.title = Self.isTransientProbeTitle(cleanTitle) ? nil : cleanTitle
        let cleanMain = Self.strippingLeadingBrailleSpinner(mainWindowTitle)
        copy.mainWindowTitle = Self.isTransientProbeTitle(cleanMain) ? nil : cleanMain
        return copy
    }
}

/// Repeated notifications/reconciliation must not produce repeated context rows.
/// Strips leading Braille spinner prefixes (U+2800..U+28FF) and suppresses title-only
/// churn while `state == "idle"`.
public struct ContextFilter {
    private var previous: WindowContext?
    public init() {}
    public mutating func changed(_ context: WindowContext) -> Bool {
        let normalized = context.normalizedForFilter()
        guard normalized != previous else { return false }
        if normalized.state == "idle", let prev = previous, prev.state == "idle" {
            var prevBase = prev
            prevBase.title = nil
            prevBase.mainWindowTitle = nil
            var nextBase = normalized
            nextBase.title = nil
            nextBase.mainWindowTitle = nil
            if prevBase == nextBase {
                return false
            }
        }
        previous = normalized
        return true
    }
}

/// Quartz global display coordinates, as delivered (not converted to backing pixels).
public struct MouseSample {
    public let x: Double
    public let y: Double
    public let eventType: Int64
    public let button: Int64?
    public let clickCount: Int64?
    public var observations: Int64
    /// Present only on scroll-wheel samples (`eventType` 22).
    public var scroll: ScrollDelta?
    public init(x: Double, y: Double, eventType: Int64, button: Int64? = nil,
                clickCount: Int64? = nil, observations: Int64 = 1, scroll: ScrollDelta? = nil) {
        self.x = x; self.y = y; self.eventType = eventType; self.button = button
        self.clickCount = clickCount; self.observations = observations; self.scroll = scroll
    }
}

/// Scroll amounts in points (vertical `dy`, horizontal `dx`), summed over the coalesced samples.
/// `phase` ORs the finger phase bits (began 1, changed 2, ended 4, cancelled 8, may-begin 128);
/// `momentumPhase` is the last momentum value (0 none, 1 begin, 2 continue, 3 end).
public struct ScrollDelta: Equatable {
    public var dx: Int64
    public var dy: Int64
    public var phase: Int64
    public var momentumPhase: Int64
    public init(dx: Int64, dy: Int64, phase: Int64 = 0, momentumPhase: Int64 = 0) {
        self.dx = dx; self.dy = dy; self.phase = phase; self.momentumPhase = momentumPhase
    }
}

/// Sums scroll deltas between flushes. A finger touch-down or momentum start, or a change between
/// finger and momentum scrolling, cannot merge into the pending row: `push` returns that row to write first.
/// A merged row keeps the time and pointer position of its first sample.
public struct ScrollBuffer {
    private var pending: Record?
    public init() {}
    public var isEmpty: Bool { pending == nil }
    public mutating func push(_ record: Record) -> Record? {
        precondition(record.kind == .mouseMove && record.mouse?.scroll != nil)
        let next = record.mouse!.scroll!
        guard var merged = pending, let current = merged.mouse?.scroll,
              (current.momentumPhase != 0) == (next.momentumPhase != 0),
              next.phase & 129 == 0, next.momentumPhase != 1 else {
            let previous = pending; pending = record; return previous
        }
        merged.mouse!.scroll = ScrollDelta(dx: current.dx + next.dx, dy: current.dy + next.dy,
                                           phase: current.phase | next.phase, momentumPhase: next.momentumPhase)
        merged.mouse!.observations += record.mouse!.observations
        pending = merged
        return nil
    }
    public mutating func drain() -> Record? {
        defer { pending = nil }
        return pending
    }
}

/// Keeps the final position and counts delivered movement observations collapsed into it.
public struct MouseMotionBuffer {
    private var pending: Record?
    public init() {}
    public mutating func push(_ record: Record) {
        precondition(record.kind == .mouseMove && record.mouse != nil)
        var latest = record
        latest.mouse!.observations += pending?.mouse?.observations ?? 0
        pending = latest
    }
    public mutating func drain() -> Record? {
        defer { pending = nil }
        return pending
    }
}
