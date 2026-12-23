import Foundation
import SQLite3

/// High-level behavioral bucket matching the 5-year taxonomy.
public enum ActivityCategory: String, Codable, Equatable {
    case creation
    case distraction
    case comms
    case other
}

/// Real-time operating state derived from rolling 5-min and 15-min behavioral signals.
public enum FocusState: String, Codable, Equatable {
    case flow
    case deepWork
    case comms
    case ops
    case slipping
    case working
    case thrash
    case drift
    case idle
}

/// One 5-minute summary column plotted on the live Focus HUD sparkline.
public struct FocusBucketSummary: Equatable {
    public let bucketIndex: Int64
    public let activeSeconds: Double
    public let creationFraction: Double
    public let distractionFraction: Double
    public let commsFraction: Double
    public let oscPerMin: Double
    public let score: Int
    public let dominantContext: String
    public let state: FocusState
}

/// Time horizon for the Focus HUD's 3-vector (Flow / Inward / Outward) sparkline & live readout.
/// Short windows (`15m`, `30m`, `1h`) score intensive local rolling rates so shifts in the last
/// 5–15 minutes show immediate, high-contrast movement instead of being damped by full-day averaging.
public enum FocusVectorWindow: String, CaseIterable, Codable, Equatable {
    case m15 = "15m"
    case m30 = "30m"
    case h1  = "1h"
    case day = "Day"

    public var label: String { rawValue }

    public var next: FocusVectorWindow {
        switch self {
        case .m15: return .m30
        case .m30: return .h1
        case .h1:  return .day
        case .day: return .m15
        }
    }

    public var horizonMS: Int64 {
        switch self {
        case .m15: return 15 * 60 * 1000
        case .m30: return 30 * 60 * 1000
        case .h1:  return 60 * 60 * 1000
        case .day: return 24 * 60 * 60 * 1000
        }
    }

    /// Grid step between sparkline points.
    public var stepMS: Int64 {
        switch self {
        case .m15: return 60 * 1000         // 15 points (1m step)
        case .m30: return 2 * 60 * 1000     // 15 points (2m step)
        case .h1:  return 5 * 60 * 1000     // 12 points (5m step — matches top Focus bars)
        case .day: return 15 * 60 * 1000    // 15m/30m step across today
        }
    }

    /// Rolling local kernel width evaluated at each sparkline point.
    public var kernelMS: Int64 {
        switch self {
        case .m15: return 5 * 60 * 1000
        case .m30: return 10 * 60 * 1000
        case .h1:  return 15 * 60 * 1000
        case .day: return 30 * 60 * 1000
        }
    }
}

/// One time-bucketed snapshot of the 3 orthogonal vectors (Flow, Outward/External, Inward/Research).
public struct IntradayVectorPoint: Equatable {
    public let hour: Int
    public let label: String
    public let flow: Double
    public let external: Double
    public let research: Double
    public let activeSeconds: Double
}

/// Today's live 3-Vector Founder State Space summary + intraday curve (calibrated on 67-day anchors).
public struct TodayVectorsSnapshot: Equatable {
    public let flow: Int
    public let external: Int
    public let research: Int
    public let archetype: String
    public let activeSeconds: Double
    public let points: [IntradayVectorPoint]
    /// True while activeSeconds < 5.5h and Outward/Inward reflect smooth Bayesian full-day pace projection.
    public let isOnPace: Bool

    public init(
        flow: Int,
        external: Int,
        research: Int,
        archetype: String,
        activeSeconds: Double,
        points: [IntradayVectorPoint],
        isOnPace: Bool = false
    ) {
        self.flow = flow
        self.external = external
        self.research = research
        self.archetype = archetype
        self.activeSeconds = activeSeconds
        self.points = points
        self.isOnPace = isOnPace
    }

    public static let empty = TodayVectorsSnapshot(
        flow: 0, external: 0, research: 0, archetype: "No data", activeSeconds: 0, points: [], isOnPace: false
    )
}

/// Snapshot consumed by the always-on-screen Focus HUD.
public struct FocusSnapshot: Equatable {
    public let state: FocusState
    public let fast5mState: FocusState
    public let score: Int
    public let creationFraction: Double
    public let distractionFraction: Double
    public let commsFraction: Double
    public let oscPerMin: Double
    public let contextEntropy: Double
    public let fast5mCreationFraction: Double
    public let fast5mDistractionFraction: Double
    public let fast5mOscPerMin: Double
    public let driftThreshold: Double
    public let activeSeconds15m: Double
    public let dominantContext: String
    public let reason: String
    public let keysPerMin: Double
    public let clicksPerMin: Double
    /// 0 = passive/waiting (<2 k/m & <2 c/m), 1 = light, 2 = steady, 3 = high-output (>=35 k/m)
    public let activityLevel: Int
    public let bookmarks: [WorkBookmark]
    public let buckets: [FocusBucketSummary]
    public let vectorsWindow: FocusVectorWindow
    public let liveVectors: TodayVectorsSnapshot
    public let todayVectors: TodayVectorsSnapshot
}

/// Pure in-memory classifier tracking rolling 5-min & 15-min focus dynamics with zero disk I/O.
public final class FocusStateTracker {
    private struct Span {
        let startMS: Int64
        let endMS: Int64
        let category: ActivityCategory
        let contextKey: String
    }

    public static let bucketDurationMS: Int64 = 5 * 60 * 1000
    public static let historyBuckets = 12 // 60 minutes (12 x 5-min columns)
    public static let window15mMS: Int64 = 15 * 60 * 1000
    /// Wait at least 60s of elapsed + active time before plotting a brand-new 5-min bar
    /// so freshly-spawned buckets never flash as 100% one color.
    public static let minNewBucketElapsedMS: Int64 = 60 * 1000
    public static let minNewBucketActiveSeconds: Double = 60
    /// Treat >= 60s with zero keyboard/mouse/scroll input as away from the computer.
    public static let idleThresholdSeconds: Double = 60.0
    /// Trailing grace kept after the last real input event when retroactively closing an away span.
    public static let idleGraceMS: Int64 = 20 * 1000

    /// Single 0..100 "how well am I doing?" score.
    /// Any sustained non-distraction work (creating, comms, ops) scores high;
    /// distraction and unproductive cross-mode thrashing pull the score down.
    /// High-velocity active output (>=35 keys/min) softens switching penalties so fast founder execution isn't falsely punished.
    public static func computeScore(
        creationFrac: Double,
        commsFrac: Double,
        distractionFrac: Double,
        oscPerMin: Double,
        keysPerMin: Double = 0
    ) -> Int {
        let nonDistraction = max(0.0, 1.0 - distractionFrac)
        let base = nonDistraction * 100.0
        // Penalize cross-category thrashing above 0.30 switches/min (clean single transitions = 0 penalty)
        let thrashScale: Double = keysPerMin >= 35.0 ? 0.45 : 1.0
        let thrashPenalty = min(58.0, max(0.0, (oscPerMin - 0.30) * 58.0)) * thrashScale
        // Extra drag when distraction exceeds 15%
        let driftPenalty = max(0.0, (distractionFrac - 0.15) * 50.0)
        return max(0, min(100, Int((base - thrashPenalty - driftPenalty).rounded())))
    }

    private var spans: [Span] = []
    private var daySpans: [Span] = []
    private var cachedTodayVectors: (computedAtMS: Int64, spanCount: Int, activeStart: Int64?, activeContextKey: String, value: TodayVectorsSnapshot)?
    private var cachedLiveVectors: (window: FocusVectorWindow, computedAtMS: Int64, spanCount: Int, activeStart: Int64?, activeContextKey: String, value: TodayVectorsSnapshot)?
    private var activeStartMS: Int64?
    private var activeCategory: ActivityCategory = .other
    private var activeContextKey: String = ""
    private var lastCategory: ActivityCategory?
    private var lastConfirmedActiveMS: Int64?

    public init() {}

    /// Classifies an observed `(app, bundleID, url, title)` into Creation / Distraction / Comms / Other.
    public static func classify(app: String?, bundleID: String?, url: String?, title: String?) -> (category: ActivityCategory, contextKey: String) {
        let appName = (app ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let bundle = (bundleID ?? "").lowercased()
        let lowerTitle = (title ?? "").lowercased()

        if isBrowser(app: appName, bundleID: bundle) {
            if let host = extractHost(url: url, title: lowerTitle) {
                let lowerURL = (url ?? "").lowercased()
                let brandKeywords = PersonalConfig.current.focus.brandKeywords.map { $0.lowercased() }.filter { !$0.isEmpty }
                if host == "studio.youtube.com" {
                    return (.creation, "web:studio.youtube.com")
                }
                if (host == "youtube.com" || host == "m.youtube.com"),
                   brandKeywords.contains(where: { lowerURL.contains("@\($0)") || lowerTitle.contains("@\($0)") || lowerTitle.contains($0) }) {
                    return (.creation, "web:youtube-brand")
                }
                if (host == "instagram.com" || host == "facebook.com"),
                   brandKeywords.contains(where: { lowerTitle.contains($0) }) {
                    return (.creation, "web:\(host)-work")
                }
                if let cat = domainCategory(host: host, title: lowerTitle) {
                    return (cat, "web:\(host)")
                }
                return (.other, "web:\(host)")
            }
            if let cat = titleFallbackCategory(lowerTitle) {
                return (cat, "web:title")
            }
            return (.other, "app:\(appName.isEmpty ? bundle : appName)")
        }

        if bundle == "com.openai.codex" {
            return (.creation, "app:Codex")
        }
        let customCreationBundles = PersonalConfig.current.focus.creationBundleIDs.map { $0.lowercased() }
        if !bundle.isEmpty && customCreationBundles.contains(bundle) {
            return (.creation, "app:\(appName.isEmpty ? bundle : appName)")
        }
        if appName.lowercased() == "messages" {
            for thread in PersonalConfig.current.focus.priorityMessageThreads {
                let kw = thread.keyword.lowercased()
                if !kw.isEmpty && lowerTitle.contains(kw) {
                    return (.creation, "app:Messages (\(thread.label))")
                }
            }
        }
        if let cat = appCategory(app: appName, bundleID: bundle) {
            return (cat, "app:\(appName.isEmpty ? bundle : appName)")
        }
        return (.other, "app:\(appName.isEmpty ? "unknown" : appName)")
    }

    /// Returns true for transient overlay/placeholder frames that should never trigger a context switch
    /// (e.g. 50ms empty-URL Chrome frame before AXDocument populates, chrome://newtab/, Alfred/Spotlight popups,
    /// or empty-title pending Messages activation frames before AX title resolves).
    /// When `accessibility` is `"permission_denied"` or `"unavailable"`, empty-title Messages and
    /// empty-URL browsers are NEVER dropped — otherwise FocusStateTracker would freeze on the prior app forever.
    public static func isTransientNoise(
        app: String?,
        bundleID: String?,
        url: String?,
        title: String?,
        role: String? = nil,
        accessibility: String? = nil
    ) -> Bool {
        let appName = (app ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerApp = appName.lowercased()
        let bundle = (bundleID ?? "").lowercased()
        let rawURL = (url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerURL = rawURL.lowercased()
        let lowerTitle = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanRole = (role ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let axUnavailable = (accessibility == "permission_denied" || accessibility == "unavailable")

        // Empty heartbeat / missing context
        if appName.isEmpty && rawURL.isEmpty {
            return true
        }
        // Quick launchers & system overlays shouldn't fracture focus into fake switches
        if lowerApp == "alfred" || lowerApp == "spotlight" || lowerApp == "raycast"
            || lowerApp == "loginwindow" || lowerApp == "screensaverengine"
            || lowerApp == "usernotificationcenter" || lowerApp == "user notification center"
            || bundle.contains("alfred") || bundle.contains("spotlight") || bundle.contains("raycast")
            || bundle.contains("loginwindow") || bundle.contains("usernotificationcenter") {
            return true
        }
        // Pending Messages activation frame (no AX title or window role yet) causes false Comms <-> Creation bounces.
        if !axUnavailable && (lowerApp == "messages" || bundle == "com.apple.mobilesms") && lowerTitle.isEmpty && cleanRole.isEmpty {
            return true
        }
        if isBrowser(app: appName, bundleID: bundle) {
            if !axUnavailable && rawURL.isEmpty && lowerTitle.isEmpty {
                return true
            }
            if lowerURL.hasPrefix("chrome://") || lowerURL.hasPrefix("chrome-extension://")
                || lowerURL.hasPrefix("about:") || lowerURL.hasPrefix("edge://")
                || lowerURL.hasPrefix("brave://") || lowerURL.hasPrefix("safari-extension://") {
                return true
            }
        }
        return false
    }

    /// Record a live WindowContext change (called directly from WindowTracker on the main thread).
    public func observe(context: WindowContext, epochMS: Int64) {
        if context.state != "active" {
            closeActiveSpan(at: epochMS)
            prune(nowMS: epochMS)
            return
        }
        if Self.isTransientNoise(
            app: context.app,
            bundleID: context.bundleID,
            url: context.document,
            title: context.title,
            role: context.role,
            accessibility: context.accessibility
        ) {
            return
        }
        let classified = Self.classify(app: context.app, bundleID: context.bundleID, url: context.document, title: context.title)
        observe(category: classified.category, contextKey: classified.contextKey, epochMS: epochMS)
    }

    /// Record a live URL update for the currently active browser window.
    public func observeBrowserURL(_ url: String, app: String?, bundleID: String?, title: String?, epochMS: Int64) {
        guard activeStartMS != nil else { return }
        if Self.isTransientNoise(app: app, bundleID: bundleID, url: url, title: title) {
            return
        }
        let classified = Self.classify(app: app, bundleID: bundleID, url: url, title: title)
        observe(category: classified.category, contextKey: classified.contextKey, epochMS: epochMS)
    }

    /// Lower-level observation entry point (also used directly in unit tests).
    public func observe(category: ActivityCategory, contextKey: String, epochMS: Int64) {
        if activeStartMS != nil {
            if contextKey == activeContextKey && category == activeCategory {
                // Same context continues; no artificial split.
                prune(nowMS: epochMS)
                return
            }
            closeActiveSpan(at: epochMS)
        }
        activeStartMS = epochMS
        activeCategory = category
        activeContextKey = contextKey
        lastCategory = category
        prune(nowMS: epochMS)
    }

    /// Mark an idle/sleep/pause boundary so inactive time is never attributed to the last app.
    public func markInactive(epochMS: Int64) {
        closeActiveSpan(at: epochMS)
        lastCategory = nil
        lastConfirmedActiveMS = nil
        prune(nowMS: epochMS)
    }

    /// Reconcile live HID presence (called on the 10s HUD timer & window events).
    /// When no keyboard/mouse/scroll input has occurred for >= 60s, retroactively trims the active
    /// span back to `lastInput + 20s` so walking away NEVER scores as 100% focus.
    public func updatePresence(
        secondsSinceLastInput: Double,
        collectorsAllowed: Bool,
        nowMS: Int64,
        activeContext: WindowContext?
    ) {
        guard collectorsAllowed else {
            markInactive(epochMS: nowMS)
            return
        }
        if secondsSinceLastInput >= Self.idleThresholdSeconds {
            let lastInputMS = nowMS - Int64((secondsSinceLastInput * 1000.0).rounded())
            let cutoffMS = min(nowMS, lastInputMS + Self.idleGraceMS)
            trimAndPause(at: cutoffMS, nowMS: nowMS)
            return
        }
        // If the timer stalled across sleep/lid-close (>90s since last live confirmation),
        // close the pre-sleep span cleanly instead of bridging the sleep gap.
        if let prevConf = lastConfirmedActiveMS, nowMS - prevConf > 90_000 {
            trimAndPause(at: prevConf + Self.idleGraceMS, nowMS: nowMS)
        }
        lastConfirmedActiveMS = nowMS
        // Roll over long uninterrupted active spans (e.g. 30-60m straight in Ghostty) every 5 min
        // so the 10-min unconfirmed-span sleep cap never erases continuous confirmed work.
        if let start = activeStartMS, nowMS - start >= 5 * 60 * 1000 {
            let sp = Span(startMS: start, endMS: nowMS, category: activeCategory, contextKey: activeContextKey)
            spans.append(sp)
            appendDaySpan(sp)
            activeStartMS = nowMS
            prune(nowMS: nowMS)
        }
        if activeStartMS == nil, let ctx = activeContext, ctx.state == "active" {
            observe(context: ctx, epochMS: nowMS)
        }
    }

    private func appendDaySpan(_ span: Span) {
        if let last = daySpans.last,
           last.category == span.category,
           last.contextKey == span.contextKey,
           span.startMS - last.endMS <= 5_000 {
            daySpans[daySpans.count - 1] = Span(
                startMS: last.startMS,
                endMS: max(last.endMS, span.endMS),
                category: last.category,
                contextKey: last.contextKey
            )
        } else {
            daySpans.append(span)
        }
        cachedTodayVectors = nil
    }

    private static func logicalDayStartMS(for nowMS: Int64, dayStartHour: Int = 7) -> Int64 {
        let nowDate = Date(timeIntervalSince1970: Double(nowMS) / 1000.0)
        let cal = Calendar.current
        var comps = cal.dateComponents([.year, .month, .day, .hour], from: nowDate)
        let hour = comps.hour ?? dayStartHour
        comps.hour = dayStartHour
        comps.minute = 0
        comps.second = 0
        var anchor = cal.date(from: comps) ?? nowDate
        if hour < dayStartHour, let prev = cal.date(byAdding: .day, value: -1, to: anchor) {
            anchor = prev
        }
        return Int64(anchor.timeIntervalSince1970 * 1000.0)
    }

    private func effectiveSpanEnd(start: Int64, targetEnd: Int64) -> Int64 {
        let capAnchor = max(start, lastConfirmedActiveMS ?? start)
        return min(targetEnd, capAnchor + 10 * 60 * 1000)
    }

    private func trimAndPause(at cutoffMS: Int64, nowMS: Int64) {
        if let start = activeStartMS {
            if cutoffMS > start {
                let cappedEnd = effectiveSpanEnd(start: start, targetEnd: cutoffMS)
                if cappedEnd > start {
                    let sp = Span(startMS: start, endMS: cappedEnd, category: activeCategory, contextKey: activeContextKey)
                    spans.append(sp)
                    appendDaySpan(sp)
                }
            }
            activeStartMS = nil
        }
        // Trim any stray tail spans produced by background title/URL ticks after the user walked away.
        var trimmed: [Span] = []
        trimmed.reserveCapacity(spans.count)
        for s in spans {
            if s.startMS >= cutoffMS { continue }
            if s.endMS > cutoffMS {
                trimmed.append(Span(startMS: s.startMS, endMS: cutoffMS, category: s.category, contextKey: s.contextKey))
            } else {
                trimmed.append(s)
            }
        }
        spans = trimmed
        var dayTrimmed: [Span] = []
        dayTrimmed.reserveCapacity(daySpans.count)
        for s in daySpans {
            if s.startMS >= cutoffMS { continue }
            if s.endMS > cutoffMS {
                dayTrimmed.append(Span(startMS: s.startMS, endMS: cutoffMS, category: s.category, contextKey: s.contextKey))
            } else {
                dayTrimmed.append(s)
            }
        }
        daySpans = dayTrimmed
        cachedTodayVectors = nil
        lastCategory = nil
        lastConfirmedActiveMS = nil
        prune(nowMS: nowMS)
    }

    /// Restore the last 60 minutes of activity from the local monthly SQLite DBs on startup
    /// so the HUD graph and 15-min state are populated immediately after app launch/update.
    @discardableResult
    public func hydrate(fromDeviceDirectory directory: URL, nowMS: Int64) -> Int {
        let cutoffMS = nowMS - Self.bucketDurationMS * Int64(Self.historyBuckets)
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM"
        let nowDate = Date(timeIntervalSince1970: Double(nowMS) / 1000.0)
        let cutDate = Date(timeIntervalSince1970: Double(cutoffMS) / 1000.0)
        var monthNames = [fmt.string(from: cutDate)]
        let curMonth = fmt.string(from: nowDate)
        if !monthNames.contains(curMonth) { monthNames.append(curMonth) }

        var replayed = 0
        for month in monthNames {
            let dbURL = directory.appendingPathComponent("\(month).sqlite")
            guard FileManager.default.fileExists(atPath: dbURL.path) else { continue }
            replayed += hydrate(fromDatabasePath: dbURL.path, cutoffMS: cutoffMS, nowMS: nowMS)
        }
        hydrateDayVectors(fromDeviceDirectory: directory, nowMS: nowMS)
        prune(nowMS: nowMS)
        return replayed
    }

    /// Exact lifecycle boundary tokens that terminate an active focus span.
    /// Avoids substring false positives such as `"imu:IMU paused"` or `"unlocked"`.
    private static let inactiveLifecycleDetails: Set<String> = [
        "stop", "pause", "sleep", "display_sleep", "locked", "idle",
        "session_inactive", "screen_locked", "quit", "resign", "secure_input_on"
    ]

    private static func isInactiveLifecycle(_ detail: String?) -> Bool {
        guard let raw = detail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return false
        }
        if raw.hasPrefix("{") || raw.hasPrefix("imu:") { return false }
        return inactiveLifecycleDetails.contains(raw)
    }

    /// Lightweight read-only replay of today's logical-day context/lifecycle/heartbeat/URL events (since 07:00 local)
    /// so the HUD's intraday 3-vector sparkline is immediately populated on app startup without dropping
    /// deep single-window bouts or Chrome tab URLs.
    public func hydrateDayVectors(fromDeviceDirectory directory: URL, nowMS: Int64) {
        let dayStartMS = Self.logicalDayStartMS(for: nowMS)
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM"
        let startDate = Date(timeIntervalSince1970: Double(dayStartMS) / 1000.0)
        let nowDate = Date(timeIntervalSince1970: Double(nowMS) / 1000.0)
        var monthNames = [fmt.string(from: startDate)]
        let curMonth = fmt.string(from: nowDate)
        if !monthNames.contains(curMonth) { monthNames.append(curMonth) }

        daySpans.removeAll(keepingCapacity: true)
        cachedTodayVectors = nil
        var curStart: Int64? = nil
        var curCat: ActivityCategory = .other
        var curKey: String = ""
        var lastActiveMS: Int64 = 0

        func closeCur(at ts: Int64) {
            guard let s = curStart else { return }
            let clampedS = max(s, dayStartMS)
            let capAnchor = max(s, lastActiveMS)
            let cappedE = min(ts, capAnchor + 5 * 60 * 1000)
            if cappedE > clampedS {
                appendDaySpan(Span(startMS: clampedS, endMS: cappedE, category: curCat, contextKey: curKey))
            }
            curStart = nil
        }

        for month in monthNames {
            let dbURL = directory.appendingPathComponent("\(month).sqlite")
            guard FileManager.default.fileExists(atPath: dbURL.path) else { continue }
            var db: OpaquePointer?
            guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                continue
            }
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 1000)
            let sql = """
            SELECT e.epoch_ms, e.kind, e.detail, c.json
            FROM events e
            LEFT JOIN contexts c ON e.context_id = c.id
            WHERE e.epoch_ms >= ? AND e.epoch_ms <= ? AND e.kind IN (1, 4, 5, 6)
            ORDER BY e.epoch_ms ASC, e.seq ASC
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { continue }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, dayStartMS - 10 * 60 * 1000)
            sqlite3_bind_int64(stmt, 2, nowMS)

            while sqlite3_step(stmt) == SQLITE_ROW {
                let ts = sqlite3_column_int64(stmt, 0)
                let kind = sqlite3_column_int64(stmt, 1)
                let detail = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
                let ctxJSON = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
                if lastActiveMS > 0 && ts - lastActiveMS > 5 * 60 * 1000 {
                    closeCur(at: lastActiveMS + Self.idleGraceMS)
                    lastActiveMS = 0
                }

                if kind == Kind.heartbeat.rawValue {
                    let d = (detail ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if d == "active" {
                        lastActiveMS = ts
                        // Roll over long uninterrupted single-window bouts every 5m so deep work is never truncated.
                        if let s = curStart, ts - s >= 5 * 60 * 1000 {
                            let clampedS = max(s, dayStartMS)
                            if ts > clampedS {
                                appendDaySpan(Span(startMS: clampedS, endMS: ts, category: curCat, contextKey: curKey))
                            }
                            curStart = ts
                        }
                    } else {
                        closeCur(at: ts)
                        lastActiveMS = 0
                    }
                    continue
                }

                if kind == Kind.lifecycle.rawValue {
                    if Self.isInactiveLifecycle(detail) {
                        closeCur(at: ts)
                        lastActiveMS = 0
                    }
                    continue
                }

                if kind == Kind.metadata.rawValue, curStart != nil, let detail,
                   detail.contains("\"url\""),
                   let data = detail.data(using: .utf8),
                   let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                   let url = obj["url"] as? String, !url.isEmpty {
                    let app = obj["app"] as? String
                    let bundleID = obj["bundle_id"] as? String
                    let title = obj["title"] as? String
                    if !Self.isTransientNoise(app: app, bundleID: bundleID, url: url, title: title) {
                        let c = Self.classify(app: app, bundleID: bundleID, url: url, title: title)
                        lastActiveMS = ts
                        if c.category != curCat || c.contextKey != curKey {
                            closeCur(at: ts)
                            curStart = ts
                            curCat = c.category
                            curKey = c.contextKey
                        }
                    }
                    continue
                }

                if kind == Kind.context.rawValue, let ctxJSON,
                   let data = ctxJSON.data(using: .utf8),
                   let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    let state = (obj["state"] as? String) ?? "active"
                    if state != "active" {
                        closeCur(at: ts)
                        lastActiveMS = 0
                    } else {
                        let app = obj["app"] as? String
                        let bundleID = obj["bundleID"] as? String
                        let title = obj["title"] as? String
                        let doc = obj["document"] as? String
                        let role = obj["role"] as? String
                        let ax = obj["accessibility"] as? String
                        if !Self.isTransientNoise(app: app, bundleID: bundleID, url: doc, title: title, role: role, accessibility: ax) {
                            let c = Self.classify(app: app, bundleID: bundleID, url: doc, title: title)
                            lastActiveMS = ts
                            if curStart != nil && c.category == curCat && c.contextKey == curKey {
                                continue
                            }
                            closeCur(at: ts)
                            curStart = ts
                            curCat = c.category
                            curKey = c.contextKey
                        }
                    }
                }
            }
        }
        if lastActiveMS > 0 {
            closeCur(at: min(nowMS, lastActiveMS + Self.idleGraceMS))
        }
    }

    /// Read-only replay of recent context/metadata/lifecycle events from one monthly SQLite file.
    @discardableResult
    public func hydrate(fromDatabasePath path: String, cutoffMS: Int64, nowMS: Int64) -> Int {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return 0
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)

        // Step 1: Read 15-second active input slices (keys/mouse/scroll) so hydration NEVER credits away time.
        let queryStart = cutoffMS - 10 * 60 * 1000
        var activeIntervals: [(start: Int64, end: Int64)] = []
        let inputSQL = """
        SELECT DISTINCT (epoch_ms / 15000) * 15000 AS slice_ms
        FROM events
        WHERE epoch_ms >= ? AND epoch_ms <= ? AND kind IN (2, 3, 10, 11, 12, 16)
        ORDER BY slice_ms ASC
        """
        var inStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, inputSQL, -1, &inStmt, nil) == SQLITE_OK, let inStmt {
            defer { sqlite3_finalize(inStmt) }
            sqlite3_bind_int64(inStmt, 1, queryStart)
            sqlite3_bind_int64(inStmt, 2, nowMS)
            while sqlite3_step(inStmt) == SQLITE_ROW {
                let sliceStart = sqlite3_column_int64(inStmt, 0)
                let sliceEnd = min(nowMS, sliceStart + 15_000 + Self.idleGraceMS)
                if let last = activeIntervals.last, sliceStart <= last.end + 45_000 {
                    activeIntervals[activeIntervals.count - 1].end = max(last.end, sliceEnd)
                } else {
                    activeIntervals.append((sliceStart, sliceEnd))
                }
            }
        }

        // Step 2: Replay context/lifecycle/metadata events (skip passive heartbeats).
        let sql = """
        SELECT e.epoch_ms, e.kind, e.detail, c.json
        FROM events e
        LEFT JOIN contexts c ON e.context_id = c.id
        WHERE e.epoch_ms >= ? AND e.epoch_ms <= ? AND e.kind IN (1, 4, 6)
        ORDER BY e.epoch_ms ASC, e.seq ASC
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, queryStart)
        sqlite3_bind_int64(stmt, 2, nowMS)

        let prevCount = spans.count
        var count = 0
        var lastEventMS: Int64 = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            let ts = sqlite3_column_int64(stmt, 0)
            let kind = sqlite3_column_int64(stmt, 1)
            let detail = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
            let ctxJSON = sqlite3_column_text(stmt, 3).map { String(cString: $0) }

            // Break across >5 minute recording gaps (sleep / app closed).
            if lastEventMS > 0 && ts - lastEventMS > 5 * 60 * 1000 {
                markInactive(epochMS: lastEventMS + Self.idleGraceMS)
            }
            lastEventMS = ts

            if kind == Kind.lifecycle.rawValue {
                if Self.isInactiveLifecycle(detail) {
                    markInactive(epochMS: ts)
                }
                count += 1
                continue
            }

            if kind == Kind.metadata.rawValue, let detail,
               let data = detail.data(using: .utf8),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let url = obj["url"] as? String, !url.isEmpty {
                let app = obj["app"] as? String
                let bundleID = obj["bundle_id"] as? String
                let title = obj["title"] as? String
                observeBrowserURL(url, app: app, bundleID: bundleID, title: title, epochMS: ts)
                count += 1
                continue
            }

            if kind == Kind.context.rawValue, let ctxJSON,
               let data = ctxJSON.data(using: .utf8),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                let state = (obj["state"] as? String) ?? "active"
                if state != "active" {
                    markInactive(epochMS: ts)
                } else {
                    let app = obj["app"] as? String
                    let bundleID = obj["bundleID"] as? String
                    let title = obj["title"] as? String
                    let doc = obj["document"] as? String
                    let role = obj["role"] as? String
                    let ax = obj["accessibility"] as? String
                    if !Self.isTransientNoise(app: app, bundleID: bundleID, url: doc, title: title, role: role, accessibility: ax) {
                        let classified = Self.classify(app: app, bundleID: bundleID, url: doc, title: title)
                        observe(category: classified.category, contextKey: classified.contextKey, epochMS: ts)
                    }
                }
                count += 1
            }
        }

        // Step 3: If input telemetry exists in this DB, intersect newly hydrated spans with real input intervals
        // so walking away from the desk before restart is cleanly carved out as idle.
        if !activeIntervals.isEmpty {
            closeActiveSpan(at: nowMS)
            let prefixSpans = Array(spans.prefix(prevCount))
            let newSpans = Array(spans.dropFirst(prevCount))
            var clipped: [Span] = prefixSpans
            clipped.reserveCapacity(spans.count)
            for sp in newSpans {
                for iv in activeIntervals {
                    if iv.end <= sp.startMS { continue }
                    if iv.start >= sp.endMS { break }
                    let s = max(sp.startMS, iv.start)
                    let e = min(sp.endMS, iv.end)
                    if e > s {
                        clipped.append(Span(startMS: s, endMS: e, category: sp.category, contextKey: sp.contextKey))
                    }
                }
            }
            spans = clipped
            // Re-open the last span only if real input happened within the last 60s.
            if let lastIV = activeIntervals.last, nowMS - lastIV.end <= 0, let tail = clipped.last, nowMS - tail.endMS <= 15_000 {
                activeStartMS = tail.endMS
                activeCategory = tail.category
                activeContextKey = tail.contextKey
                lastCategory = tail.category
            } else {
                activeStartMS = nil
                lastCategory = nil
            }
        }
        return count
    }

    /// Compute the live FocusSnapshot for the HUD (12 x 5-min buckets + rolling 5m/15m classifier).
    public func snapshot(
        nowMS: Int64,
        localHour: Int? = nil,
        keysPerMin: Double = 0,
        clicksPerMin: Double = 0,
        keysLast30s: Int = 0,
        bookmarks: [WorkBookmark] = [],
        vectorWindow: FocusVectorWindow = .m30
    ) -> FocusSnapshot {
        prune(nowMS: nowMS)
        let hour = localHour ?? Calendar.current.component(.hour, from: Date(timeIntervalSince1970: Double(nowMS) / 1000))
        let isLateNight = (0...4).contains(hour)
        let driftThreshold = isLateNight ? 0.30 : 0.45

        let allSpans = currentSpans(nowMS: nowMS)

        // Rolling 15-min & 5-min metrics
        let m15 = aggregate(spans: allSpans, startMS: nowMS - Self.window15mMS, endMS: nowMS)
        let m5  = aggregate(spans: allSpans, startMS: nowMS - Self.bucketDurationMS, endMS: nowMS)

        let fastState = classifyWindow(metrics: m5, driftThreshold: driftThreshold, minActiveS: 60, fastMode: true)
        let mainState: FocusState
        let reason: String

        let dominant = m15.dominantContext.isEmpty ? m5.dominantContext : m15.dominantContext
        let ctxSuffix = dominant.isEmpty ? "" : " (\(dominant))"

        if activeStartMS == nil && m5.activeSeconds < 30 {
            mainState = .idle
            reason = "Idle — away from computer"
        } else if m15.activeSeconds < 60 && m5.activeSeconds < 60 {
            mainState = .idle
            reason = "Warming up (<1m active)"
        } else {
            let base15 = classifyWindow(metrics: m15, driftThreshold: driftThreshold, minActiveS: 120, fastMode: false)
            let fastDriftCutoff = isLateNight ? 0.45 : 0.60
            if base15 == .drift {
                mainState = .drift
                reason = String(format: "Drifting%@: %.0f%% distracted (limit ≥%.0f%%) — step away 10m", ctxSuffix, m15.distractionFrac * 100, driftThreshold * 100)
            } else if m5.activeSeconds >= 90 && m5.distractionFrac >= fastDriftCutoff {
                mainState = .drift
                reason = String(format: "5-min drift spike%@ (%.0f%%) — catch it early", ctxSuffix, m5.distractionFrac * 100)
            } else if base15 == .thrash {
                mainState = .thrash
                reason = String(format: "Thrashing%@: %.1f switches/min — batch comms", ctxSuffix, m15.oscPerMin)
            } else if base15 == .flow {
                mainState = .flow
                reason = String(format: "In flow%@: %.0f%% creating · %.1f switches/min", ctxSuffix, m15.creationFrac * 100, m15.oscPerMin)
            } else if fastState == .thrash && m5.activeSeconds >= 120 {
                mainState = .thrash
                reason = String(format: "5-min switching spike%@ (%.1f/min) — protect focus", ctxSuffix, m5.oscPerMin)
            } else if base15 == .deepWork {
                mainState = .deepWork
                reason = String(format: "Deep work%@: %.0f%% creating · %.0f%% comms", ctxSuffix, m15.creationFrac * 100, m15.commsFrac * 100)
            } else if base15 == .slipping {
                mainState = .slipping
                reason = String(format: "Slipping%@: %.0f%% distracted (drift at %.0f%%)", ctxSuffix, m15.distractionFrac * 100, driftThreshold * 100)
            } else if base15 == .comms {
                mainState = .comms
                reason = String(format: "Comms%@: %.0f%% messaging · %.0f%% creating", ctxSuffix, m15.commsFrac * 100, m15.creationFrac * 100)
            } else if base15 == .ops {
                mainState = .ops
                reason = String(format: "Ops/Admin%@: %.0f%% ops · %.0f%% creating", ctxSuffix, max(0, 1 - m15.creationFrac - m15.commsFrac - m15.distractionFrac) * 100, m15.creationFrac * 100)
            } else {
                mainState = .working
                reason = String(format: "Mixed%@: %.0f%% creating · %.0f%% comms · %.0f%% distracted", ctxSuffix, m15.creationFrac * 100, m15.commsFrac * 100, m15.distractionFrac * 100)
            }
        }

        // Compute single 0..100 focus score (pull down on fast 5m drift/thrash spikes so score matches verdict)
        let score15 = m15.activeSeconds >= 15
            ? Self.computeScore(creationFrac: m15.creationFrac, commsFrac: m15.commsFrac, distractionFrac: m15.distractionFrac, oscPerMin: m15.oscPerMin, keysPerMin: keysPerMin)
            : 0
        let score5 = m5.activeSeconds >= 15
            ? Self.computeScore(creationFrac: m5.creationFrac, commsFrac: m5.commsFrac, distractionFrac: m5.distractionFrac, oscPerMin: m5.oscPerMin, keysPerMin: keysPerMin)
            : score15
        let finalScore: Int
        if mainState == .idle {
            finalScore = 0
        } else if mainState == .drift || mainState == .thrash {
            finalScore = min(score15, score5)
        } else {
            finalScore = score15
        }
        let actLevel: Int
        if mainState == .idle {
            actLevel = 0
        } else if keysPerMin >= 35.0 || keysLast30s >= 20 {
            actLevel = 3
        } else if keysPerMin >= 12.0 || clicksPerMin >= 4.0 || keysLast30s >= 6 {
            actLevel = 2
        } else if keysPerMin >= 2.0 || clicksPerMin >= 1.5 || keysLast30s >= 1 {
            actLevel = 1
        } else {
            actLevel = 0
        }

        // Build 12 x 5-minute timeline columns. Hold back a freshly-spawned current bucket until it has
        // at least 60s of elapsed and active data so a newborn bar never flashes as 100% one color.
        let currentBucket = nowMS / Self.bucketDurationMS
        let currentBucketStart = currentBucket * Self.bucketDurationMS
        let currentElapsedMS = nowMS - currentBucketStart
        let currentBucketMetrics = aggregate(spans: allSpans, startMS: currentBucketStart, endMS: nowMS)
        let includeCurrent = currentElapsedMS >= Self.minNewBucketElapsedMS
            && currentBucketMetrics.activeSeconds >= Self.minNewBucketActiveSeconds
        let endBucket = includeCurrent ? currentBucket : (currentBucket - 1)

        var buckets: [FocusBucketSummary] = []
        buckets.reserveCapacity(Self.historyBuckets)
        let cal = Calendar.current
        let tzOffsetSec = Int64(cal.timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: Double(nowMS) / 1000)))
        for offset in stride(from: Self.historyBuckets - 1, through: 0, by: -1) {
            let idx = endBucket - Int64(offset)
            let bStart = idx * Self.bucketDurationMS
            let bEnd = min(nowMS, bStart + Self.bucketDurationMS)
            let bm = (idx == currentBucket) ? currentBucketMetrics : aggregate(spans: allSpans, startMS: bStart, endMS: bEnd)
            let localSec = (bStart / 1000) + tzOffsetSec
            let bHour = Int(((localSec % 86_400) + 86_400) % 86_400) / 3600
            let bDriftThr = (0...4).contains(bHour) ? 0.30 : 0.45
            let bState: FocusState = bm.activeSeconds < 20
                ? .idle
                : classifyWindow(metrics: bm, driftThreshold: bDriftThr, minActiveS: 30, fastMode: true)
            let bScore = bm.activeSeconds >= 15
                ? Self.computeScore(creationFrac: bm.creationFrac, commsFrac: bm.commsFrac, distractionFrac: bm.distractionFrac, oscPerMin: bm.oscPerMin)
                : 0
            buckets.append(FocusBucketSummary(
                bucketIndex: idx,
                activeSeconds: bm.activeSeconds,
                creationFraction: bm.creationFrac,
                distractionFraction: bm.distractionFrac,
                commsFraction: bm.commsFrac,
                oscPerMin: bm.oscPerMin,
                score: bScore,
                dominantContext: bm.dominantContext,
                state: bState
            ))
        }

        let todayVec = computeTodayVectors(nowMS: nowMS)
        let liveVec = computeRollingVectors(window: vectorWindow, nowMS: nowMS, todayOverall: todayVec)

        return FocusSnapshot(
            state: mainState,
            fast5mState: fastState,
            score: finalScore,
            creationFraction: m15.creationFrac,
            distractionFraction: m15.distractionFrac,
            commsFraction: m15.commsFrac,
            oscPerMin: m15.oscPerMin,
            contextEntropy: m15.entropy,
            fast5mCreationFraction: m5.creationFrac,
            fast5mDistractionFraction: m5.distractionFrac,
            fast5mOscPerMin: m5.oscPerMin,
            driftThreshold: driftThreshold,
            activeSeconds15m: m15.activeSeconds,
            dominantContext: dominant,
            reason: reason,
            keysPerMin: keysPerMin,
            clicksPerMin: clicksPerMin,
            activityLevel: actLevel,
            bookmarks: bookmarks,
            buckets: buckets,
            vectorsWindow: vectorWindow,
            liveVectors: liveVec,
            todayVectors: todayVec
        )
    }

    /// Computes responsive local rolling-window 3-vector scores (`Flow`, `Inward`, `Outward`) over
    /// the requested `FocusVectorWindow` (`15m`, `30m`, `1h`, or `Day`) so shifts in the last
    /// 5–15 minutes show immediate, high-contrast differences rather than flattening over a full day.
    public func vectorsSnapshot(for window: FocusVectorWindow, nowMS: Int64) -> TodayVectorsSnapshot {
        let todayVec = computeTodayVectors(nowMS: nowMS)
        return computeRollingVectors(window: window, nowMS: nowMS, todayOverall: todayVec)
    }

    private func computeRollingVectors(
        window: FocusVectorWindow,
        nowMS: Int64,
        todayOverall: TodayVectorsSnapshot
    ) -> TodayVectorsSnapshot {
        if let cached = cachedLiveVectors,
           cached.window == window,
           cached.spanCount == daySpans.count,
           cached.activeStart == activeStartMS,
           cached.activeContextKey == activeContextKey,
           nowMS - cached.computedAtMS < 5_000 {
            return cached.value
        }

        let dayStartMS = Self.logicalDayStartMS(for: nowMS)
        let minNeededMS: Int64 = (window == .day)
            ? dayStartMS
            : (nowMS - window.horizonMS - window.kernelMS)
        var all = daySpans.filter { $0.endMS > minNeededMS }
        if let start = activeStartMS, nowMS > start {
            let cappedEnd = effectiveSpanEnd(start: start, targetEnd: nowMS)
            if cappedEnd > max(start, minNeededMS) {
                all.append(Span(startMS: max(start, minNeededMS), endMS: cappedEnd, category: activeCategory, contextKey: activeContextKey))
            }
        }
        guard !all.isEmpty else {
            let res = TodayVectorsSnapshot.empty
            cachedLiveVectors = (window, nowMS, daySpans.count, activeStartMS, activeContextKey, res)
            return res
        }

        let sorted = all.sorted { $0.startMS < $1.startMS }
        let cal = Calendar.current

        func scoreLocalKernel(startMS: Int64, endMS: Int64) -> (flow: Double, external: Double, research: Double, activeSec: Double, archetype: String) {
            var actMS: Double = 0
            var crMS: Double = 0
            var distMS: Double = 0
            var curCr: Double = 0
            var curCrEnd: Int64? = nil
            var longestCr: Double = 0
            var shipMS: Double = 0
            var outCommsMS: Double = 0
            var pchatMS: Double = 0
            var readMS: Double = 0
            var writeMS: Double = 0
            var aiMS: Double = 0
            var catRuns: [(start: Int64, end: Int64, cat: ActivityCategory)] = []

            let shipApps = Self.effectiveVectorShipApps()
            let shipDomains = Self.effectiveVectorShipDomains()
            let aiApps = Self.effectiveVectorAIApps()

            for sp in sorted {
                if sp.endMS <= startMS { continue }
                if sp.startMS >= endMS { break }
                let s = max(sp.startMS, startMS)
                let e = min(sp.endMS, endMS)
                let dur = Double(e - s)
                if dur <= 0 { continue }
                actMS += dur

                if let last = catRuns.last, last.cat == sp.category, s - last.end <= 5_000 {
                    catRuns[catRuns.count - 1].end = max(last.end, e)
                } else {
                    catRuns.append((s, e, sp.category))
                }

                let key = sp.contextKey
                let isWeb = key.hasPrefix("web:")
                let rawName = isWeb ? String(key.dropFirst(4)).lowercased() : (key.hasPrefix("app:") ? String(key.dropFirst(4)).lowercased() : key.lowercased())

                switch sp.category {
                case .creation:
                    crMS += dur
                    if let ce = curCrEnd, s - ce <= 90_000 {
                        curCr += dur
                    } else {
                        curCr = dur
                    }
                    curCrEnd = e
                    if curCr > longestCr { longestCr = curCr }
                case .distraction:
                    distMS += dur
                    if dur >= 15_000 { curCr = 0; curCrEnd = nil }
                case .comms, .other:
                    if let ce = curCrEnd, s - ce > 120_000 { curCr = 0; curCrEnd = nil }
                }

                if (isWeb && (Self.longestMatchingDomain(rawName, in: shipDomains) > 0 || rawName == "youtube-brand"))
                    || (!isWeb && (shipApps.contains(rawName) || rawName.hasPrefix("messages ("))) {
                    shipMS += dur
                }
                if (isWeb && Self.longestMatchingDomain(rawName, in: Self.vectorOutboundCommsDomains) > 0)
                    || (!isWeb && Self.vectorOutboundCommsApps.contains(rawName)) {
                    outCommsMS += dur
                } else if sp.category == .comms {
                    pchatMS += dur
                }

                if isWeb && Self.longestMatchingDomain(rawName, in: Self.vectorReadDomains) > 0 {
                    readMS += dur
                }
                if (isWeb && Self.longestMatchingDomain(rawName, in: Self.vectorWriteDomains) > 0)
                    || (!isWeb && Self.vectorWriteApps.contains(rawName)) {
                    writeMS += dur
                }
                if (isWeb && Self.longestMatchingDomain(rawName, in: Self.vectorAIDomains) > 0)
                    || (!isWeb && aiApps.contains(rawName)) {
                    aiMS += dur
                }
            }

            guard actMS >= 10_000 else {
                return (0, 0, 0, actMS / 1000.0, "Idle")
            }

            // Debounce <5s pass-through blips before counting category switches
            var debounced: [(start: Int64, end: Int64, cat: ActivityCategory)] = []
            for r in catRuns {
                guard r.end - r.start >= 5_000 else { continue }
                if let last = debounced.last, last.cat == r.cat, r.start - last.end <= 15_000 {
                    debounced[debounced.count - 1].end = max(last.end, r.end)
                } else {
                    debounced.append(r)
                }
            }
            var switches = 0
            if debounced.count >= 2 {
                for i in 1..<debounced.count {
                    if debounced[i].cat != debounced[i - 1].cat && (debounced[i].start - debounced[i - 1].end) <= 120_000 {
                        switches += 1
                    }
                }
            }

            // Scale coverage against the actual rolling kernel width so a 60s burst inside a
            // 10-min kernel never pegs to 100 — sustained active work across the kernel earns full range.
            let kernelDenom = max(60_000.0, Double(endMS - startMS))
            let density = min(1.0, actMS / max(60_000.0, 0.55 * kernelDenom))
            let crShare = crMS / actMS
            let distShare = distMS / actMS
            let boutDepth = min(1.0, longestCr / max(60_000.0, 0.85 * kernelDenom))
            let switchesPerMin = Double(switches) / max(1.0, actMS / 60_000.0)
            let stability = 1.0 - min(1.0, switchesPerMin / 1.5)

            let flowRaw = max(0.0, min(1.0, 0.50 * crShare + 0.30 * boutDepth + 0.20 * stability - 0.85 * distShare))
            let scF = density * 100.0 * flowRaw

            let inwardShare = min(1.0, (1.0 * writeMS + 0.90 * readMS + 1.0 * aiMS) / actMS)
            let scR = density * 100.0 * inwardShare

            let outwardShare = min(1.0, (1.0 * shipMS + 0.95 * outCommsMS + 0.30 * pchatMS) / actMS)
            let scE = density * 100.0 * outwardShare

            let hiF = scF >= 60, hiE = scE >= 60, hiR = scR >= 60
            let arch: String
            if actMS < 60_000 { arch = "Warming Up" }
            else if distShare >= 0.45 { arch = "Drifting" }
            else if hiF && hiE && hiR { arch = "Triple-Threat" }
            else if hiF && hiE { arch = "Locked-In Shipper" }
            else if hiF && hiR { arch = "Deep Researcher" }
            else if hiE && hiR { arch = "High-Output Crunch" }
            else if hiE { arch = "Outward Sprint" }
            else if hiR { arch = "Inward Focus" }
            else if hiF { arch = "Clean Builder" }
            else { arch = "Mixed" }

            return (scF, scE, scR, actMS / 1000.0, arch)
        }

        let kernelMS = window.kernelMS
        var points: [IntradayVectorPoint] = []

        if window == .day {
            let firstTS = max(dayStartMS, sorted[0].startMS)
            let lastTS = sorted[sorted.count - 1].endMS
            let spanMS = max(0, lastTS - firstTS)
            let stepMS: Int64 = spanMS <= 6 * 60 * 60 * 1000 ? 15 * 60 * 1000 : 30 * 60 * 1000
            var t = (firstTS / stepMS) * stepMS + stepMS
            let endGrid = ((lastTS + stepMS - 1) / stepMS) * stepMS
            while t <= endGrid {
                let cutTS = min(t, lastTS)
                let s = scoreLocalKernel(startMS: max(dayStartMS, cutTS - kernelMS), endMS: cutTS)
                let slotDate = Date(timeIntervalSince1970: Double(cutTS) / 1000.0)
                let hr = cal.component(.hour, from: slotDate)
                let minPart = cal.component(.minute, from: slotDate)
                points.append(IntradayVectorPoint(
                    hour: hr,
                    label: String(format: "%02d:%02d", hr, minPart),
                    flow: s.flow,
                    external: s.external,
                    research: s.research,
                    activeSeconds: s.activeSec
                ))
                if cutTS >= lastTS { break }
                t += stepMS
            }
            let res = TodayVectorsSnapshot(
                flow: todayOverall.flow,
                external: todayOverall.external,
                research: todayOverall.research,
                archetype: todayOverall.archetype,
                activeSeconds: todayOverall.activeSeconds,
                points: points,
                isOnPace: todayOverall.isOnPace
            )
            cachedLiveVectors = (window, nowMS, daySpans.count, activeStartMS, activeContextKey, res)
            return res
        }

        // Short rolling horizon (`15m`, `30m`, `1h`): evenly spaced grid ending right at `nowMS`.
        let stepMS = window.stepMS
        let gridCount = Int(window.horizonMS / stepMS)
        points.reserveCapacity(gridCount)
        let horizonStart = nowMS - window.horizonMS
        for i in 1...gridCount {
            let cutTS = horizonStart + Int64(i) * stepMS
            let s = scoreLocalKernel(startMS: cutTS - kernelMS, endMS: cutTS)
            let slotDate = Date(timeIntervalSince1970: Double(cutTS) / 1000.0)
            let hr = cal.component(.hour, from: slotDate)
            let minPart = cal.component(.minute, from: slotDate)
            points.append(IntradayVectorPoint(
                hour: hr,
                label: String(format: "%02d:%02d", hr, minPart),
                flow: s.flow,
                external: s.external,
                research: s.research,
                activeSeconds: s.activeSec
            ))
        }

        // Total active time inside the visible horizon
        var horizonActiveMS: Double = 0
        for sp in sorted {
            if sp.endMS <= horizonStart { continue }
            if sp.startMS >= nowMS { break }
            horizonActiveMS += Double(max(0, min(sp.endMS, nowMS) - max(sp.startMS, horizonStart)))
        }
        let latest = scoreLocalKernel(startMS: nowMS - kernelMS, endMS: nowMS)
        let res = TodayVectorsSnapshot(
            flow: Int(latest.flow.rounded()),
            external: Int(latest.external.rounded()),
            research: Int(latest.research.rounded()),
            archetype: latest.archetype,
            activeSeconds: horizonActiveMS / 1000.0,
            points: points,
            isOnPace: false
        )
        cachedLiveVectors = (window, nowMS, daySpans.count, activeStartMS, activeContextKey, res)
        return res
    }

    private func computeTodayVectors(nowMS: Int64) -> TodayVectorsSnapshot {
        if let cached = cachedTodayVectors,
           cached.spanCount == daySpans.count,
           cached.activeStart == activeStartMS,
           cached.activeContextKey == activeContextKey,
           nowMS - cached.computedAtMS < 10_000 {
            return cached.value
        }
        let dayStartMS = Self.logicalDayStartMS(for: nowMS)
        var all = daySpans.filter { $0.endMS > dayStartMS }
        if let start = activeStartMS, nowMS > start {
            let cappedEnd = effectiveSpanEnd(start: start, targetEnd: nowMS)
            if cappedEnd > max(start, dayStartMS) {
                all.append(Span(startMS: max(start, dayStartMS), endMS: cappedEnd, category: activeCategory, contextKey: activeContextKey))
            }
        }
        guard !all.isEmpty else {
            let res = TodayVectorsSnapshot.empty
            cachedTodayVectors = (nowMS, daySpans.count, activeStartMS, activeContextKey, res)
            return res
        }

        let sorted = all.sorted { $0.startMS < $1.startMS }
        let cal = Calendar.current
        func scaleAnchored(_ val: Double?, mn: Double, lo: Double, hi: Double, mx: Double, zeroFloor: Bool) -> Double {
            guard let v = val else { return 0 }
            if zeroFloor && v <= lo { return 0 }
            if v <= lo {
                guard lo > mn else { return 0 }
                return max(0, min(8.0, 8.0 * (v - mn) / (lo - mn)))
            }
            if v <= hi {
                let baseLo = zeroFloor ? 0.0 : 8.0
                return baseLo + (92.0 - baseLo) * (v - lo) / max(1e-9, hi - lo)
            }
            let extra = (v - hi) / max(1e-9, mx - hi)
            return min(100.0, 92.0 + 8.0 * (extra / (1.0 + 0.25 * max(0.0, extra - 1.0))))
        }

        func boutWeight(_ durationMS: Double) -> Double {
            let mins = durationMS / 60_000.0
            if mins >= 15.0 { return 1.0 }
            if mins <= 5.0 { return 0.0 }
            return (mins - 5.0) / 10.0
        }

        func scoreSlice(_ items: [Span]) -> (flow: Double, external: Double, research: Double, archetype: String, activeSec: Double, isOnPace: Bool) {
            var crBouts: [Double] = []
            var curCr: Double = 0
            var curCrEnd: Int64? = nil
            let firstAct = items[0].startMS
            var firstDeep: Int64? = nil

            var hardBouts: [Double] = []
            var curH: Double = 0
            var curHEnd: Int64? = nil
            var hardTotMS: Double = 0
            var hardCoreMS: Double = 0
            var ytTetBreaks = 0
            var crStreak: Double = 0

            var shipMS: Double = 0
            var outCommsMS: Double = 0
            var pchatMS: Double = 0
            var readMS: Double = 0
            var writeMS: Double = 0
            var aiMS: Double = 0
            var shipHosts: Set<String> = []
            var resHosts: Set<String> = []
            var catRuns: [(start: Int64, end: Int64, cat: ActivityCategory)] = []
            var prev: Span? = nil
            var actMS: Double = 0

            for sp in items {
                let dur = Double(max(0, sp.endMS - sp.startMS))
                if dur <= 0 { continue }
                actMS += dur
                if let last = catRuns.last, last.cat == sp.category, sp.startMS - last.end <= 5_000 {
                    catRuns[catRuns.count - 1].end = max(last.end, sp.endMS)
                } else {
                    catRuns.append((sp.startMS, sp.endMS, sp.category))
                }

                let midDate = Date(timeIntervalSince1970: Double((sp.startMS + sp.endMS) / 2) / 1000.0)
                let midHr = cal.component(.hour, from: midDate)
                let key = sp.contextKey
                let isWeb = key.hasPrefix("web:")
                let rawName = isWeb ? String(key.dropFirst(4)).lowercased() : (key.hasPrefix("app:") ? String(key.dropFirst(4)).lowercased() : key.lowercased())

                if sp.category == .distraction {
                    hardTotMS += dur
                    if midHr >= 5 && midHr < 23 { hardCoreMS += dur }
                    if let he = curHEnd, sp.startMS - he <= 20_000 {
                        curH += dur
                    } else {
                        if curH > 0 { hardBouts.append(curH) }
                        curH = dur
                        if dur >= 3_000 && Self.vectorImpulseHosts.contains(rawName) && crStreak >= 180_000 {
                            ytTetBreaks += 1
                        }
                    }
                    curHEnd = sp.endMS
                } else if curH > 0, let he = curHEnd, sp.endMS - he > 20_000 {
                    hardBouts.append(curH)
                    curH = 0
                    curHEnd = nil
                }

                if sp.category == .creation {
                    if let ce = curCrEnd, sp.startMS - ce <= 90_000 {
                        curCr += dur
                    } else {
                        if curCr > 0 { crBouts.append(curCr) }
                        curCr = dur
                    }
                    curCrEnd = sp.endMS
                    if let p = prev, sp.startMS - p.endMS <= 60_000 { crStreak += dur } else { crStreak = dur }
                    if firstDeep == nil && curCr >= 10 * 60_000 { firstDeep = sp.startMS }
                } else {
                    if sp.category == .distraction && dur >= 15_000 {
                        if curCr > 0 { crBouts.append(curCr); curCr = 0; curCrEnd = nil }
                    } else if let ce = curCrEnd, sp.endMS - ce > 120_000 {
                        if curCr > 0 { crBouts.append(curCr); curCr = 0; curCrEnd = nil }
                    }
                    if dur >= 30_000 || sp.category == .distraction || sp.category == .comms {
                        crStreak = 0
                    }
                }

                if (isWeb && (Self.longestMatchingDomain(rawName, in: Self.effectiveVectorShipDomains()) > 0 || rawName == "youtube-brand"))
                    || (!isWeb && (Self.effectiveVectorShipApps().contains(rawName) || rawName.hasPrefix("messages ("))) {
                    shipMS += dur
                    shipHosts.insert(rawName)
                }
                if (isWeb && Self.longestMatchingDomain(rawName, in: Self.vectorOutboundCommsDomains) > 0)
                    || (!isWeb && Self.vectorOutboundCommsApps.contains(rawName)) {
                    outCommsMS += dur
                } else if sp.category == .comms {
                    pchatMS += dur
                }

                if isWeb && Self.longestMatchingDomain(rawName, in: Self.vectorReadDomains) > 0 {
                    readMS += dur
                    resHosts.insert(rawName)
                }
                if (isWeb && Self.longestMatchingDomain(rawName, in: Self.vectorWriteDomains) > 0)
                    || (!isWeb && Self.vectorWriteApps.contains(rawName)) {
                    writeMS += dur
                }
                if (isWeb && Self.longestMatchingDomain(rawName, in: Self.vectorAIDomains) > 0)
                    || (!isWeb && Self.effectiveVectorAIApps().contains(rawName)) {
                    aiMS += dur
                }

                prev = sp
            }
            if curCr > 0 { crBouts.append(curCr) }
            if curH > 0 { hardBouts.append(curH) }

            // Debounce transient <5s micro-blips (Cmd-Tab pass-throughs, quick peeks) before counting thrash switches.
            var debouncedRuns: [(start: Int64, end: Int64, cat: ActivityCategory)] = []
            for run in catRuns {
                guard run.end - run.start >= 5_000 else { continue }
                if let last = debouncedRuns.last, last.cat == run.cat, run.start - last.end <= 15_000 {
                    debouncedRuns[debouncedRuns.count - 1].end = max(last.end, run.end)
                } else {
                    debouncedRuns.append(run)
                }
            }
            var switches = 0
            if debouncedRuns.count >= 2 {
                for i in 1..<debouncedRuns.count {
                    let prevRun = debouncedRuns[i - 1]
                    let curRun = debouncedRuns[i]
                    if curRun.cat != prevRun.cat && (curRun.start - prevRun.end) <= 120_000 {
                        switches += 1
                    }
                }
            }

            let totCrMS = crBouts.reduce(0, +)
            let actH = actMS / 3_600_000.0
            let crH = totCrMS / 3_600_000.0
            let deepEffMS = crBouts.reduce(0.0) { $0 + $1 * boutWeight($1) }
            let deepShare = totCrMS > 60_000 ? (deepEffMS / totCrMS) : 0.0
            let longestM = (crBouts.max() ?? 0.0) / 60_000.0
            let elapsedM = min(180.0, max(1.0, actMS / 60_000.0))
            let startupM = firstDeep.map { min(180.0, max(0.0, Double($0 - firstAct) / 60_000.0)) } ?? elapsedM
            let derailsN = Double(hardBouts.filter { $0 >= 300_000 }.count)
            let coreHardPct = 100.0 * hardCoreMS / max(actMS, 1.0)
            let derailsH = derailsN / max(actH, 0.5)
            let impH = Double(ytTetBreaks) / max(crH, 0.25)
            let thrashH = Double(switches) / max(actH, 0.25)

            let longestTarget = min(55.0, max(15.0, crH * 35.0))
            let flowRaw: Double? = (actH < 0.05 || crH < (2.0 / 60.0)) ? nil : (
                0.42 * (0.65 * deepShare + 0.35 * min(1.0, longestM / longestTarget))
                + 0.38 * (1.0 - min(1.0, coreHardPct / 22.0) * 0.45 - min(1.0, derailsH / 0.85) * 0.30 - min(1.0, impH / 0.70) * 0.25)
                + 0.20 * (1.0 - 0.65 * min(1.0, thrashH / 60.0) - 0.35 * (startupM / 180.0))
            )
            let extRaw = (
                1.15 * (shipMS / 3_600_000.0)
                + 0.90 * (outCommsMS / 3_600_000.0)
                + 0.35 * log1p(Double(shipHosts.count))
                + 0.25 * log1p((pchatMS / 3_600_000.0) * 2.0)
                + 0.22 * crH
            )
            let resRaw = (
                1.40 * (writeMS / 3_600_000.0)
                + 1.00 * (readMS / 3_600_000.0)
                + 1.15 * (aiMS / 3_600_000.0)
                + 0.25 * log1p(Double(resHosts.count))
            )

            // Smooth Bayesian live-day pace scaling for extensive axes (Outward & Inward):
            // Projects current workday pace toward a 7.0h reference day with a 1.5h prior so early
            // focused work immediately clears 30% while 5m bursts never spike to 100 and >=5.5h converges 1:1.
            let paceMult = max(1.0, 7.0 / (actH + 1.5))
            let isOnPace = paceMult > 1.001

            let scF = scaleAnchored(flowRaw, mn: 0.28, lo: 0.409, hi: 0.838, mx: 0.938, zeroFloor: false)
            let scE = scaleAnchored(extRaw * paceMult, mn: 0.0, lo: 0.0, hi: 8.931, mx: 11.609, zeroFloor: true)
            let scR = scaleAnchored(resRaw * paceMult, mn: 0.0, lo: 0.0, hi: 5.926, mx: 9.646, zeroFloor: true)
            let hardM = hardTotMS / 60_000.0

            let hiF = scF >= 60, hiE = scE >= 60, hiR = scR >= 60
            let arch: String
            if actH < 0.25 || (scF < 35 && scE < 35 && scR < 35) || (scF < 20 && scR < 25 && hardM >= 120) {
                arch = actH < 0.25 ? "Warming Up" : "Rest / Leisure"
            } else if hiF && hiE && hiR { arch = "Triple-Threat" }
            else if hiF && hiE { arch = "Locked-In Shipper" }
            else if hiF && hiR { arch = "Deep Researcher" }
            else if hiE && hiR { arch = "High-Output Crunch" }
            else if hiE { arch = "Messy Shipper" }
            else if hiR { arch = "Scattered Explorer" }
            else if hiF { arch = "Clean Builder" }
            else { arch = "Moderate Grind" }
            return (scF, scE, scR, arch, actMS / 1000.0, isOnPace)
        }

        let overall = scoreSlice(sorted)
        let firstTS = sorted[0].startMS
        let lastTS = sorted[sorted.count - 1].endMS
        let spanMS = max(0, lastTS - firstTS)
        // 15-min intraday resolution for the first 6h of the day, 30-min thereafter, so the sparkline
        // visibly tracks progress within minutes instead of waiting an hour per point.
        let stepMS: Int64 = spanMS <= 6 * 60 * 60 * 1000 ? 15 * 60 * 1000 : 30 * 60 * 1000
        var t = (firstTS / stepMS) * stepMS + stepMS
        let endGrid = ((lastTS + stepMS - 1) / stepMS) * stepMS
        var points: [IntradayVectorPoint] = []
        while t <= endGrid {
            let cutTS = min(t, lastTS)
            var clipped: [Span] = []
            for sp in sorted {
                if sp.startMS >= cutTS { break }
                clipped.append(Span(startMS: sp.startMS, endMS: min(sp.endMS, cutTS), category: sp.category, contextKey: sp.contextKey))
            }
            if !clipped.isEmpty {
                let s = scoreSlice(clipped)
                let slotDate = Date(timeIntervalSince1970: Double(cutTS) / 1000.0)
                let hr = cal.component(.hour, from: slotDate)
                let minPart = cal.component(.minute, from: slotDate)
                points.append(IntradayVectorPoint(
                    hour: hr,
                    label: String(format: "%02d:%02d", hr, minPart),
                    flow: s.flow,
                    external: s.external,
                    research: s.research,
                    activeSeconds: s.activeSec
                ))
            }
            if cutTS >= lastTS { break }
            t += stepMS
        }

        let res = TodayVectorsSnapshot(
            flow: Int(overall.flow.rounded()),
            external: Int(overall.external.rounded()),
            research: Int(overall.research.rounded()),
            archetype: overall.archetype,
            activeSeconds: overall.activeSec,
            points: points,
            isOnPace: overall.isOnPace
        )
        cachedTodayVectors = (nowMS, daySpans.count, activeStartMS, activeContextKey, res)
        return res
    }

    private struct WindowMetrics {
        let activeSeconds: Double
        let creationFrac: Double
        let distractionFrac: Double
        let commsFrac: Double
        let oscPerMin: Double
        let entropy: Double
        let dominantContext: String
    }

    private static func displayName(for contextKey: String) -> String {
        if contextKey.hasPrefix("web:") {
            var host = String(contextKey.dropFirst(4))
            if host.hasPrefix("www.") { host = String(host.dropFirst(4)) }
            return host == "title" ? "Browser" : host
        }
        if contextKey.hasPrefix("app:") {
            let name = String(contextKey.dropFirst(4))
            return name == "unknown" ? "" : name
        }
        return contextKey
    }

    private func classifyWindow(metrics m: WindowMetrics, driftThreshold: Double, minActiveS: Double, fastMode: Bool) -> FocusState {
        guard m.activeSeconds >= minActiveS else { return .working }
        if m.distractionFrac >= driftThreshold {
            return .drift
        }
        let oscCutoff = fastMode ? 1.00 : 0.80
        let entCutoff = fastMode ? 1.80 : 2.00
        if m.oscPerMin >= oscCutoff && m.entropy >= entCutoff {
            return .thrash
        }
        let opsFrac = max(0, 1.0 - m.creationFrac - m.commsFrac - m.distractionFrac)
        let dominantWorkFrac = max(m.creationFrac, max(m.commsFrac, opsFrac))
        // Sustained focus on ANY single non-distraction mode (creating, comms, or ops) is flow!
        if dominantWorkFrac >= 0.75 && m.distractionFrac <= 0.10 && m.oscPerMin <= 0.45 {
            return .flow
        }
        if m.distractionFrac >= 0.20 {
            return .slipping
        }
        if m.creationFrac >= 0.50 {
            return .deepWork
        }
        if m.commsFrac >= 0.40 {
            return .comms
        }
        if opsFrac >= 0.40 {
            return .ops
        }
        return .working
    }

    private func aggregate(spans: [Span], startMS: Int64, endMS: Int64) -> WindowMetrics {
        guard endMS > startMS else {
            return WindowMetrics(activeSeconds: 0, creationFrac: 0, distractionFrac: 0, commsFrac: 0, oscPerMin: 0, entropy: 0, dominantContext: "")
        }
        var totalMS: Double = 0
        var crMS: Double = 0, dsMS: Double = 0, cmMS: Double = 0
        var ctxMS: [String: Double] = [:]

        for span in spans {
            let s = max(span.startMS, startMS)
            let e = min(span.endMS, endMS)
            guard e > s else { continue }
            let dur = Double(e - s)
            totalMS += dur
            switch span.category {
            case .creation: crMS += dur
            case .distraction: dsMS += dur
            case .comms: cmMS += dur
            case .other: break
            }
            ctxMS[span.contextKey, default: 0] += dur
        }

        let activeS = totalMS / 1000.0
        guard activeS > 0.1 else {
            return WindowMetrics(activeSeconds: 0, creationFrac: 0, distractionFrac: 0, commsFrac: 0, oscPerMin: 0, entropy: 0, dominantContext: "")
        }

        // Compute debounced cross-category switches directly from spans:
        // 1) Merge contiguous same-category spans (so Ghostty <-> ChatGPT <-> GitHub = one continuous run)
        // 2) Ignore transient micro-blips < 5s (Cmd-Tab pass-throughs, quick file grabs, unresolved frames)
        // 3) Re-merge adjacent same-category runs after dropping blips, then count real mode switches.
        var catRuns: [(start: Int64, end: Int64, cat: ActivityCategory)] = []
        for span in spans {
            let s = max(span.startMS, startMS)
            let e = min(span.endMS, endMS)
            guard e > s else { continue }
            if let last = catRuns.last, last.cat == span.category, s - last.end <= 5_000 {
                catRuns[catRuns.count - 1].end = max(last.end, e)
            } else {
                catRuns.append((s, e, span.category))
            }
        }
        let minSwitchDwellMS: Int64 = 5_000
        var debouncedRuns: [(start: Int64, end: Int64, cat: ActivityCategory)] = []
        for run in catRuns {
            guard run.end - run.start >= minSwitchDwellMS else { continue }
            if let last = debouncedRuns.last, last.cat == run.cat, run.start - last.end <= 15_000 {
                debouncedRuns[debouncedRuns.count - 1].end = max(last.end, run.end)
            } else {
                debouncedRuns.append(run)
            }
        }
        var crossCount = 0
        if debouncedRuns.count >= 2 {
            for i in 1..<debouncedRuns.count {
                let prev = debouncedRuns[i - 1]
                let cur = debouncedRuns[i]
                if cur.cat != prev.cat && (cur.start - prev.end) <= 120_000 {
                    crossCount += 1
                }
            }
        }
        let activeMin = max(activeS / 60.0, 0.5)
        var entropy = 0.0
        var bestKey = ""
        var bestDur = -1.0
        for (key, dur) in ctxMS {
            let p = dur / totalMS
            if p > 0 { entropy -= p * log2(p) }
            if dur > bestDur {
                bestDur = dur
                bestKey = key
            }
        }
        return WindowMetrics(
            activeSeconds: activeS,
            creationFrac: min(1.0, crMS / totalMS),
            distractionFrac: min(1.0, dsMS / totalMS),
            commsFrac: min(1.0, cmMS / totalMS),
            oscPerMin: Double(crossCount) / activeMin,
            entropy: entropy,
            dominantContext: Self.displayName(for: bestKey)
        )
    }

    private func currentSpans(nowMS: Int64) -> [Span] {
        var result = spans
        if let start = activeStartMS, nowMS > start {
            // Cap unconfirmed open spans at 10 min past lastConfirmedActiveMS so sleep gaps never fabricate focus.
            let cappedEnd = effectiveSpanEnd(start: start, targetEnd: nowMS)
            if cappedEnd > start {
                result.append(Span(startMS: start, endMS: cappedEnd, category: activeCategory, contextKey: activeContextKey))
            }
        }
        return result
    }

    private func closeActiveSpan(at epochMS: Int64) {
        guard let start = activeStartMS else { return }
        if epochMS > start {
            let cappedEnd = effectiveSpanEnd(start: start, targetEnd: epochMS)
            if cappedEnd > start {
                let sp = Span(startMS: start, endMS: cappedEnd, category: activeCategory, contextKey: activeContextKey)
                spans.append(sp)
                appendDaySpan(sp)
            }
        }
        activeStartMS = nil
    }

    private func prune(nowMS: Int64) {
        let keepAfter = nowMS - Int64(Self.historyBuckets + 2) * Self.bucketDurationMS
        if spans.count > 128 {
            spans.removeAll { $0.endMS < keepAfter }
        }
        let dayStartMS = Self.logicalDayStartMS(for: nowMS)
        if daySpans.count > 64, let first = daySpans.first, first.endMS < dayStartMS {
            daySpans.removeAll { $0.endMS < dayStartMS }
            cachedTodayVectors = nil
        }
    }

    // MARK: - Taxonomy (aligned with 5-year analysis)

    private static let browserBundles: Set<String> = [
        "com.google.chrome", "com.google.chrome.canary", "org.chromium.chromium",
        "com.apple.safari", "com.brave.browser", "company.thebrowser.browser",
        "com.operasoftware.operagx", "org.mozilla.firefox", "com.microsoft.edgemac",
        "net.mullvad.mullvadbrowser"
    ]
    private static let browserNames: Set<String> = [
        "google chrome", "safari", "arc", "firefox", "brave browser", "orion", "zen", "chromium", "opera",
        "mullvad browser"
    ]

    private static let creationApps: Set<String> = [
        "ghostty", "pycharm", "cursor", "vs code", "code", "kicad", "pcbnew", "eeschema",
        "pcb editor", "schematic editor", "freecad", "joulescope", "antigravity",
        "arduino", "arduino ide", "python", "python3", "iterm2", "terminal", "xcode",
        "sublime text", "blender", "github desktop", "bambu studio", "lycheeslicer", "plasticity",
        "coolterm", "prusaslicer", "nrf connect for desktop", "codex", "chatgpt", "claude",
        "intellij idea", "clion", "webstorm", "script editor", "screen sharing",
        "obsidian", "notes", "keynote", "preview", "imovie", "final cut pro",
        "granola", "freeform", "pages", "numbers", "inkscape", "obs", "textedit",
        "timing", "wispr flow", "dyad"
    ]
    private static let commsApps: Set<String> = [
        "messages", "beeper", "beeper desktop", "superhuman", "wechat", "facetime",
        "zoom.us", "zoom", "signal", "slack", "discord", "telegram", "mail", "whatsapp"
    ]
    private static let distractionApps: Set<String> = [
        "steam", "steam_osx", "ftl", "muck", "starbound", "game.macos",
        "vlc", "quicktime player", "spotify", "iphone mirroring", "music", "tv"
    ]

    private static let creationDomains: Set<String> = [
        "github.com", "gist.github.com", "gitlab.com", "127.0.0.1", "localhost",
        "stackoverflow.com", "cad.onshape.com", "digikey.com", "mouser.com", "ti.com",
        "analog.com", "chatgpt.com", "chat.openai.com", "chatgpt.site", "admin.openai.com",
        "claude.ai", "sunra.ai", "jlcpcb.com", "lcsc.com", "cousinsuk.com", "alibaba.com",
        "devzone.nordicsemi.com", "developer.apple.com", "vercel.com", "vercel.app",
        "cloudflare.com", "dash.cloudflare.com", "aws.amazon.com", "console.cloud.google.com",
        "docs.google.com", "overleaf.com", "figma.com", "miro.com", "airtable.com",
        "drive.google.com", "notion.so",
        "canva.com", "excalidraw.com", "linear.app", "runpod.io", "studio.youtube.com",
        "app.mercury.com", "app.kit.com", "dashboard.stripe.com",
        "app.gusto.com", "ship.pirateship.com", "tools.usps.com", "app.openseo.so", "semrush.com",
        "us.posthog.com",
        "business.facebook.com", "accountscenter.instagram.com", "accountscenter.facebook.com",
        "wikipedia.org", "en.wikipedia.org", "google.com", "arxiv.org", "nature.com",
        "scholar.google.com", "perplexity.ai", "developer.spotify.com", "substack.com", "medium.com",
        "taobao.com", "item.taobao.com", "world.taobao.com", "1688.com",
        "expo.dev", "appstoreconnect.apple.com", "play.google.com", "shippo.com",
        "apps.goshippo.com", "calendly.com", "luma.com", "lu.ma", "partiful.com"
    ]
    private static let commsDomains: Set<String> = [
        "mail.google.com", "mail.superhuman.com", "meet.google.com", "messenger.com", "app.slack.com",
        "discord.com", "web.whatsapp.com", "message.alibaba.com", "teams.microsoft.com"
    ]
    private static let distractionDomains: Set<String> = [
        "youtube.com", "m.youtube.com", "youtu.be", "x.com", "twitter.com",
        "reddit.com", "old.reddit.com", "instagram.com", "tiktok.com", "facebook.com",
        "netflix.com", "twitch.tv", "hulu.com", "max.com", "disneyplus.com", "primevideo.com",
        "jstris.jezevec10.com", "tetr.io", "openfront.io",
        "chess.com", "lichess.org", "news.ycombinator.com", "amazon.com",
        "bilibili.com", "espn.com", "cosmos.so", "pinterest.com"
    ]

    private static let vectorShipApps: Set<String> = [
        "kicad", "pcbnew", "eeschema", "pcb editor", "schematic editor", "freecad",
        "joulescope", "bambu studio", "lycheeslicer", "prusaslicer", "nrf connect for desktop",
        "keynote", "granola", "xcode", "github desktop"
    ]
    private static let vectorShipDomains: Set<String> = [
        "github.com", "gitlab.com",
        "expo.dev", "appstoreconnect.apple.com", "play.google.com", "vercel.com", "vercel.app",
        "cloudflare.com", "dash.cloudflare.com", "aws.amazon.com", "console.cloud.google.com",
        "dashboard.stripe.com", "app.mercury.com", "app.kit.com", "app.gusto.com",
        "ship.pirateship.com", "tools.usps.com", "shippo.com", "apps.goshippo.com",
        "app.openseo.so", "semrush.com", "us.posthog.com",
        "business.facebook.com", "studio.youtube.com", "youtube-brand",
        "cad.onshape.com", "jlcpcb.com", "lcsc.com",
        "alibaba.com", "digikey.com", "mouser.com", "canva.com", "linear.app", "runpod.io"
    ]
    private static let vectorOutboundCommsApps: Set<String> = [
        "superhuman", "wechat", "mail", "slack", "zoom", "zoom.us", "beeper", "beeper desktop"
    ]
    private static let vectorOutboundCommsDomains: Set<String> = [
        "mail.google.com", "mail.superhuman.com", "meet.google.com", "app.slack.com", "message.alibaba.com",
        "teams.microsoft.com", "calendly.com", "luma.com", "lu.ma"
    ]
    private static let vectorReadDomains: Set<String> = [
        "arxiv.org", "scholar.google.com", "nature.com", "wikipedia.org", "en.wikipedia.org",
        "perplexity.ai", "developer.spotify.com", "substack.com", "medium.com", "lesswrong.com",
        "stackoverflow.com", "devzone.nordicsemi.com", "developer.apple.com",
        "digikey.com", "mouser.com", "ti.com", "analog.com", "lcsc.com",
        "cousinsuk.com", "taobao.com", "item.taobao.com", "world.taobao.com", "1688.com",
        "google.com", "github.com", "gist.github.com"
    ]
    private static let vectorWriteApps: Set<String> = ["obsidian", "notes", "freeform", "preview", "pages"]
    private static let vectorWriteDomains: Set<String> = [
        "docs.google.com", "overleaf.com", "notion.so", "figma.com", "miro.com",
        "excalidraw.com", "airtable.com"
    ]
    private static let vectorAIApps: Set<String> = ["claude", "chatgpt", "codex", "antigravity"]
    private static let vectorAIDomains: Set<String> = ["claude.ai", "chatgpt.com", "chat.openai.com", "perplexity.ai", "sunra.ai"]
    private static let vectorImpulseHosts: Set<String> = ["youtube.com", "m.youtube.com", "youtu.be", "jstris.jezevec10.com", "tetr.io"]

    private static func effectiveCreationApps() -> Set<String> {
        var set = creationApps
        for app in PersonalConfig.current.focus.creationApps { set.insert(app.lowercased()) }
        return set
    }

    private static func effectiveCreationDomains() -> Set<String> {
        var set = creationDomains
        for dom in PersonalConfig.current.focus.creationDomains { set.insert(dom.lowercased()) }
        return set
    }

    private static func effectiveVectorShipApps() -> Set<String> {
        var set = vectorShipApps
        for app in PersonalConfig.current.focus.shipApps { set.insert(app.lowercased()) }
        return set
    }

    private static func effectiveVectorShipDomains() -> Set<String> {
        var set = vectorShipDomains
        for dom in PersonalConfig.current.focus.shipDomains { set.insert(dom.lowercased()) }
        return set
    }

    private static func effectiveVectorAIApps() -> Set<String> {
        var set = vectorAIApps
        for app in PersonalConfig.current.focus.aiApps { set.insert(app.lowercased()) }
        return set
    }

    internal static func isBrowser(app: String, bundleID: String) -> Bool {
        browserBundles.contains(bundleID) || browserNames.contains(app.lowercased())
    }

    private static func appCategory(app: String, bundleID: String) -> ActivityCategory? {
        let lower = app.lowercased()
        let customBundles = PersonalConfig.current.focus.creationBundleIDs.map { $0.lowercased() }
        if bundleID == "com.openai.codex"
            || (!bundleID.isEmpty && customBundles.contains(bundleID))
            || bundleID.hasPrefix("org.kicad.")
            || bundleID == "com.jetperch.joulescope"
            || bundleID.contains("freecad")
            || bundleID.contains("antigravity") {
            return .creation
        }
        if bundleID == "us.zoom.xos" {
            return .comms
        }
        if effectiveCreationApps().contains(lower) { return .creation }
        if commsApps.contains(lower) { return .comms }
        if distractionApps.contains(lower) { return .distraction }
        if bundleID.contains("xcode") || bundleID.contains("vscode") || bundleID.contains("cursor") || bundleID.contains("ghostty") {
            return .creation
        }
        return nil
    }

    private static func extractHost(url: String?, title: String) -> String? {
        if let raw = url, !raw.isEmpty {
            if let parsed = URL(string: raw), let host = parsed.host?.lowercased() {
                return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            }
        }
        // Lightweight fallback for browser tabs whose AXDocument hasn't populated yet
        if title.contains("youtube") { return "youtube.com" }
        for (needle, mappedHost) in PersonalConfig.current.focus.domainTitleAliases {
            if !needle.isEmpty && title.contains(needle.lowercased()) {
                return mappedHost.lowercased()
            }
        }
        if title.contains("gmail") || title.contains(" - mail") { return "mail.google.com" }
        if title.contains("github") { return "github.com" }
        if title.contains("google docs") || title.contains("google sheets") || title.contains("google slides") { return "docs.google.com" }
        if title.contains("chatgpt") { return "chatgpt.com" }
        if title.contains("jstris") { return "jstris.jezevec10.com" }
        if title.contains("reddit") { return "reddit.com" }
        if title.contains(" / x") || title.contains("twitter") { return "x.com" }
        return nil
    }

    private static func longestMatchingDomain(_ host: String, in domains: Set<String>) -> Int {
        var best = 0
        for domain in domains {
            if host == domain || host.hasSuffix("." + domain) {
                if domain.count > best { best = domain.count }
            }
        }
        return best
    }

    private static func domainCategory(host: String, title: String) -> ActivityCategory? {
        if host == "studio.youtube.com" { return .creation }
        // Most-specific (longest matching) domain wins; on ties creation precedes distraction
        // so aws.amazon.com beats amazon.com while mail.google.com/message.alibaba.com stay comms.
        let crLen = longestMatchingDomain(host, in: effectiveCreationDomains())
        let cmLen = longestMatchingDomain(host, in: commsDomains)
        let dsLen = longestMatchingDomain(host, in: distractionDomains)
        let best = max(crLen, max(cmLen, dsLen))
        if best > 0 {
            if cmLen == best { return .comms }
            if crLen == best { return .creation }
            return .distraction
        }
        return titleFallbackCategory(title)
    }

    /// Returns the currently active category, friendly display name, and continuous duration in that category.
    public func activeForegroundSummary(nowMS: Int64) -> (category: ActivityCategory, displayName: String, continuousSeconds: Double)? {
        guard let start = activeStartMS else { return nil }
        var runStart = start
        // Walk backwards across contiguous same-category spans (e.g. clicking between two YouTube tabs)
        for sp in spans.reversed() {
            if sp.category == activeCategory && runStart - sp.endMS <= 10_000 {
                runStart = sp.startMS
            } else {
                break
            }
        }
        let durS = max(0, Double(nowMS - runStart) / 1000.0)
        return (activeCategory, Self.displayName(for: activeContextKey), durS)
    }

    private static func titleFallbackCategory(_ lowerTitle: String) -> ActivityCategory? {
        if lowerTitle.contains("123movies") || lowerTitle.contains("youtube") { return .distraction }
        if lowerTitle.contains("overleaf") || lowerTitle.contains("onshape") { return .creation }
        return nil
    }
}

public enum WorkBookmarkKind: String, Equatable {
    case notification // New incoming message/decision/finished-agent banner since you last looked
    case draft        // Email compose or doc/note interrupted while actively typing
    case conversation // Active chat thread interrupted mid-reply
    case engineering  // Interrupted CAD / KiCad / Ghostty / IDE session with real work
}

public enum AgentClientSurface: String, Codable, Equatable {
    case cli
    case desktop
    case web
}

public struct AgentStopEvent: Codable, Equatable {
    public let agent: String        // "claude", "codex", "chatgpt", "antigravity", "gemini"
    public let hostApp: String      // "Ghostty", "Claude", "Codex", "ChatGPT", "Cursor", "Terminal", ...
    public let hostBundleID: String?
    public let cwd: String
    public let project: String
    public let sessionID: String
    public let reason: String
    public let tsMS: Int64
    public let tty: String?
    public let pid: Int32?
    public let windowTitle: String?
    public let priorContext: String?
    public let lastAnswer: String?
    public let transcriptPath: String?
    public let tmuxPane: String?
    public let tmuxSocket: String?
    public let ghosttyWindowID: String?
    public let ghosttyTabID: String?
    public let ghosttyTerminalID: String?
    public let priorContextTsMS: Int64?
    public let lastAnswerTsMS: Int64?
    public let surface: AgentClientSurface?
    public let sourceURL: String?
    public let phase: String?
    public let transcriptSize: Int64?
    public let transcriptMtimeMS: Int64?

    public init(
        agent: String,
        hostApp: String,
        hostBundleID: String? = nil,
        cwd: String = "",
        project: String = "",
        sessionID: String = "",
        reason: String = "stop",
        tsMS: Int64,
        tty: String? = nil,
        pid: Int32? = nil,
        windowTitle: String? = nil,
        priorContext: String? = nil,
        lastAnswer: String? = nil,
        transcriptPath: String? = nil,
        tmuxPane: String? = nil,
        tmuxSocket: String? = nil,
        ghosttyWindowID: String? = nil,
        ghosttyTabID: String? = nil,
        ghosttyTerminalID: String? = nil,
        priorContextTsMS: Int64? = nil,
        lastAnswerTsMS: Int64? = nil,
        surface: AgentClientSurface? = nil,
        sourceURL: String? = nil,
        phase: String? = nil,
        transcriptSize: Int64? = nil,
        transcriptMtimeMS: Int64? = nil
    ) {
        self.agent = agent
        self.hostApp = hostApp
        self.hostBundleID = hostBundleID
        self.cwd = cwd
        self.project = project
        self.sessionID = sessionID
        self.reason = reason
        self.tsMS = tsMS
        self.tty = tty
        self.pid = pid
        self.windowTitle = windowTitle
        self.priorContext = priorContext
        self.lastAnswer = lastAnswer
        self.transcriptPath = transcriptPath
        self.tmuxPane = tmuxPane
        self.tmuxSocket = tmuxSocket
        self.ghosttyWindowID = ghosttyWindowID
        self.ghosttyTabID = ghosttyTabID
        self.ghosttyTerminalID = ghosttyTerminalID
        self.priorContextTsMS = priorContextTsMS
        self.lastAnswerTsMS = lastAnswerTsMS
        self.surface = surface
        self.sourceURL = sourceURL
        self.phase = phase
        self.transcriptSize = transcriptSize
        self.transcriptMtimeMS = transcriptMtimeMS
    }

    /// True when this hook event signals the agent has started/resumed working (not waiting on user).
    public var isWorkingSignal: Bool {
        (phase ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "working"
            || reason.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "working"
    }

    public var displayAgent: String {
        switch agent.lowercased() {
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "chatgpt": return "ChatGPT"
        case "antigravity", "agy": return "Antigravity"
        case "gemini": return "Gemini"
        default: return agent.isEmpty ? "Agent" : agent.prefix(1).uppercased() + agent.dropFirst()
        }
    }

    /// Compact label used inside the mini Focus HUD bookmark pill.
    public var compactAgentLabel: String {
        switch agent.lowercased() {
        case "antigravity", "agy": return "Agy"
        default: return displayAgent
        }
    }
}

public struct WorkBookmark: Equatable {
    public let id: String
    public let kind: WorkBookmarkKind
    public let label: String
    public let detail: String
    public let appName: String
    public let bundleID: String?
    public let url: String?
    public let windowHint: String?
    public let updatedMS: Int64
    public let priority: Int

    public init(id: String, kind: WorkBookmarkKind, label: String, detail: String, appName: String, bundleID: String? = nil, url: String? = nil, windowHint: String? = nil, updatedMS: Int64, priority: Int) {
        self.id = id; self.kind = kind; self.label = label; self.detail = detail
        self.appName = appName; self.bundleID = bundleID; self.url = url; self.windowHint = windowHint
        self.updatedMS = updatedMS; self.priority = priority
    }
}

/// Maintains a fresh, zero-noise list of task-aware recovery bookmarks:
/// - Interrupted drafts (Gmail compose / Superhuman), active chat replies, and CAD/editor/terminal work
/// - NEW incoming notifications (priority threads, Claude/agent finished, Messages, Beeper, Slack) since last viewed
/// - Explicitly NEVER bookmarks generic ChatGPT or passively viewed ignored URLs.
public final class WorkBookmarkTracker {
    public static let expiryMS: Int64 = 45 * 60 * 1000

    private struct ActiveSession {
        var app: String
        var bundleID: String?
        var url: String?
        var title: String
        var startMS: Int64
        var hadTyping: Bool
    }

    private struct AgentBookmarkMeta {
        let baseLabel: String
        let shortTag: String
    }

    private var bookmarks: [String: WorkBookmark] = [:]
    private var agentMeta: [String: AgentBookmarkMeta] = [:]
    private var current: ActiveSession?
    private var lastViewedMS: [String: Int64] = [:]

    private static let singleWindowAgentApps: Set<String> = ["claude", "codex", "chatgpt", "antigravity"]
    private static let singleWindowAgentBundles: Set<String> = [
        "com.anthropic.claudefordesktop", "com.openai.codex", "com.openai.chat"
    ]
    private static let engApps: Set<String> = [
        "kicad", "pcbnew", "eeschema", "pcb editor", "schematic editor",
        "freecad", "joulescope", "antigravity", "codex",
        "ghostty", "cursor", "xcode", "vs code", "code", "pycharm",
        "obsidian", "bambu studio", "plasticity", "blender", "figma", "keynote"
    ]

    public init() {}

    private static func isCodexDesktop(app: String, bundleID: String?) -> Bool {
        let lb = (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let la = app.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lb == "com.openai.codex" || la == "codex"
    }

    private static func sameHost(appA: String, bundleA: String?, appB: String, bundleB: String?) -> Bool {
        let ba = (bundleA ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let bb = (bundleB ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !ba.isEmpty && !bb.isEmpty {
            return ba == bb
        }
        return appA.lowercased() == appB.lowercased()
    }

    private static func isSingleWindowHost(app: String, bundleID: String?) -> Bool {
        let lb = (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !lb.isEmpty {
            return singleWindowAgentBundles.contains(lb) || lb.contains("antigravity")
        }
        return singleWindowAgentApps.contains(app.lowercased())
    }

    /// Called on window/URL changes and periodic presence ticks.
    public func observeContext(
        app: String?,
        bundleID: String?,
        url: String?,
        title: String?,
        keysLast30s: Int,
        nowMS: Int64,
        role: String? = nil
    ) {
        prune(nowMS: nowMS)
        let appName = (app ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !appName.isEmpty else { return }
        if FocusStateTracker.isTransientNoise(app: appName, bundleID: bundleID, url: url, title: title, role: role) {
            return
        }
        let cleanTitle = (WindowContext.strippingLeadingBrailleSpinner(title) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanURL = (url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerApp = appName.lowercased()
        let lowerTitle = cleanTitle.lowercased()
        let lowerURL = cleanURL.lowercased()

        // Mark viewed & auto-clear any pending bookmark the moment the user actually visits that context!
        for thread in PersonalConfig.current.focus.priorityMessageThreads {
            let key = thread.keyword.lowercased()
            guard !key.isEmpty else { continue }
            let urlMatch = thread.url.map { !$0.isEmpty && lowerURL.contains($0.lowercased()) } ?? false
            if urlMatch || (lowerApp == "messages" && lowerTitle.contains(key)) {
                lastViewedMS[key] = nowMS
                bookmarks.removeValue(forKey: "notif:\(key)")
                bookmarks.removeValue(forKey: "chat:\(key)")
            }
        }
        if lowerApp == "messages" && !cleanTitle.isEmpty {
            bookmarks.removeValue(forKey: "chat:messages:\(lowerTitle)")
            bookmarks.removeValue(forKey: "notif:messages")
        }
        bookmarks.removeValue(forKey: "notif:\(lowerApp)")
        if lowerApp == "claude" || lowerURL.contains("claude.ai") {
            bookmarks.removeValue(forKey: "notif:claude")
        }
        if let candidateID = Self.bookmarkID(app: appName, bundleID: bundleID, url: cleanURL, title: cleanTitle) {
            bookmarks.removeValue(forKey: candidateID)
        }
        // Auto-clear agent completion bookmarks when the user switches back to that exact host app/window
        // (matching by bundleID first so ChatGPT com.openai.chat never clears Codex com.openai.codex).
        let matchingAgentIDs: [String] = bookmarks.compactMap { key, bm in
            guard key.hasPrefix("agent:") else { return nil }
            guard Self.sameHost(appA: bm.appName, bundleA: bm.bundleID, appB: appName, bundleB: bundleID) else { return nil }
            if Self.isSingleWindowHost(app: bm.appName, bundleID: bm.bundleID) { return key }
            guard let hint = bm.windowHint, !hint.isEmpty else { return key }
            return lowerTitle.contains(hint.lowercased()) ? key : nil
        }
        if matchingAgentIDs.count == 1 {
            clear(id: matchingAgentIDs[0])
        } else if matchingAgentIDs.count > 1 {
            // Multiple parallel sessions share this host/project; clear all if single-window host,
            // or only clear those whose disambiguating tag appears in the active window title.
            for id in matchingAgentIDs {
                guard let bm = bookmarks[id] else { continue }
                if Self.isSingleWindowHost(app: bm.appName, bundleID: bm.bundleID) {
                    clear(id: id)
                } else if let tag = agentMeta[id]?.shortTag, !tag.isEmpty, lowerTitle.contains(tag.lowercased()) {
                    clear(id: id)
                }
            }
        }

        // Check if staying in the same logical workspace session
        if var cur = current, Self.sameLogicalSession(cur, app: appName, bundleID: bundleID, url: cleanURL, title: cleanTitle) {
            if !cleanURL.isEmpty { cur.url = cleanURL }
            if !cleanTitle.isEmpty { cur.title = cleanTitle }
            if keysLast30s >= 6 { cur.hadTyping = true }
            current = cur
            return
        }

        // Leaving previous session -> decide whether it deserves a task-aware resume bookmark!
        if let prev = current {
            maybeBookmarkInterrupted(prev, nowMS: nowMS)
        }
        current = ActiveSession(
            app: appName,
            bundleID: bundleID,
            url: cleanURL.isEmpty ? nil : cleanURL,
            title: cleanTitle,
            startMS: nowMS,
            hadTyping: keysLast30s >= 6
        )
    }

    /// Called when macOS displays a NEW Notification Center banner (in-memory only, never written to disk).
    public func observeNotification(appName: String, bundleID: String?, description: String, nowMS: Int64) {
        prune(nowMS: nowMS)
        let lowerApp = appName.lowercased()
        let lowerDesc = description.lowercased()
        // Never create a bookmark if the user is already looking right at that app
        if let cur = current, cur.app.lowercased() == lowerApp {
            let curTitle = cur.title.lowercased()
            let priorityMismatch = PersonalConfig.current.focus.priorityMessageThreads.contains { thread in
                let kw = thread.keyword.lowercased()
                return !kw.isEmpty && curTitle.contains(kw) != lowerDesc.contains(kw)
            }
            if lowerApp != "messages" || !priorityMismatch {
                return
            }
        }
        // Priority message threads configured in personal.json -> ONLY if newer than last viewed!
        for thread in PersonalConfig.current.focus.priorityMessageThreads {
            let key = thread.keyword.lowercased()
            guard !key.isEmpty, lowerDesc.contains(key) else { continue }
            let lastSeen = lastViewedMS[key] ?? 0
            if nowMS > lastSeen + 5_000 {
                bookmarks["notif:\(key)"] = WorkBookmark(
                    id: "notif:\(key)",
                    kind: .notification,
                    label: "New: \(thread.label)",
                    detail: "New \(thread.label) update waiting",
                    appName: lowerApp == "messages" ? "Messages" : appName,
                    bundleID: bundleID,
                    url: lowerApp.contains("chrome") ? thread.url : nil,
                    updatedMS: nowMS,
                    priority: 95
                )
            }
            return
        }
        // Claude / Ghostty / Cursor / Terminal / KiCad finished-task notification
        if lowerApp == "claude" || lowerApp == "ghostty" || lowerApp == "cursor" || lowerApp == "terminal" || lowerApp == "kicad" {
            let id = "notif:\(lowerApp)"
            bookmarks[id] = WorkBookmark(
                id: id,
                kind: .notification,
                label: "\(appName) ready",
                detail: "Session update waiting",
                appName: appName,
                bundleID: bundleID,
                url: nil,
                updatedMS: nowMS,
                priority: 92
            )
            return
        }
        // Incoming comms needing reply (Messages, Beeper, Superhuman, WeChat, Slack, Mail)
        if ["messages", "beeper", "beeper desktop", "superhuman", "wechat", "slack", "mail"].contains(lowerApp) {
            let id = "notif:\(lowerApp)"
            let shortApp = lowerApp == "beeper desktop" ? "Beeper" : appName
            bookmarks[id] = WorkBookmark(
                id: id,
                kind: .notification,
                label: "Reply: \(shortApp)",
                detail: "New message waiting",
                appName: appName,
                bundleID: bundleID,
                url: nil,
                updatedMS: nowMS,
                priority: 82
            )
        }
    }

    /// Called when an agent resumes working (PreInvocation / UserPromptSubmit) so any stale waiting bookmark clears immediately.
    public func observeAgentWorking(_ event: AgentStopEvent) {
        clearAgentSession(
            agent: event.agent,
            sessionID: event.sessionID,
            tty: event.tty,
            pid: event.pid,
            hostApp: event.hostApp,
            hostBundleID: event.hostBundleID
        )
    }

    public func clearAgentSession(
        agent: String,
        sessionID: String,
        tty: String? = nil,
        pid: Int32? = nil,
        hostApp: String? = nil,
        hostBundleID: String? = nil
    ) {
        let lowerAgent = agent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let sid = sessionID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rawTTY = (tty ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTTY = (rawTTY.isEmpty || rawTTY == "??" || rawTTY == "?") ? "" : rawTTY.lowercased()
        let pidToken = (pid ?? 0) > 0 ? ":pid:\(pid!)" : ""

        bookmarks = bookmarks.filter { key, bm in
            guard key.hasPrefix("agent:") else { return true }
            if !lowerAgent.isEmpty && !key.hasPrefix("agent:\(lowerAgent):") {
                return true
            }
            if !sid.isEmpty && key.contains(":sid:") {
                return !key.contains(":sid:\(sid)")
            }
            if !cleanTTY.isEmpty && key.contains(":tty:\(cleanTTY)") {
                return false
            }
            if !pidToken.isEmpty && key.hasSuffix(pidToken) {
                return false
            }
            if let hostApp, !hostApp.isEmpty,
               Self.isSingleWindowHost(app: hostApp, bundleID: hostBundleID),
               Self.sameHost(appA: bm.appName, bundleA: bm.bundleID, appB: hostApp, bundleB: hostBundleID) {
                return false
            }
            return true
        }
    }

    /// Called when a Claude Code / Codex / Antigravity Stop hook fires (CLI or Desktop).
    public func observeAgentStop(_ event: AgentStopEvent, nowMS: Int64) {
        if event.isWorkingSignal {
            observeAgentWorking(event)
            return
        }
        prune(nowMS: nowMS)
        let hostApp = event.hostApp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hostApp.isEmpty else { return }
        let lowerHost = hostApp.lowercased()
        let cleanBundle = (event.hostBundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerBundle = cleanBundle.lowercased()
        let project = event.project.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerProject = project.lowercased()
        let winTitle = (WindowContext.strippingLeadingBrailleSpinner(event.windowTitle) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sessionID = event.sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTTY = (event.tty ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let tty = (rawTTY.isEmpty || rawTTY == "??" || rawTTY == "?") ? "" : rawTTY
        let effectiveHint = !winTitle.isEmpty ? winTitle : project

        // Skip if the user is already looking directly at this agent's window
        if let cur = current, Self.sameHost(appA: cur.app, bundleA: cur.bundleID, appB: hostApp, bundleB: cleanBundle.isEmpty ? nil : cleanBundle) {
            let curLowerTitle = cur.title.lowercased()
            if Self.isSingleWindowHost(app: hostApp, bundleID: cleanBundle.isEmpty ? nil : cleanBundle) {
                if winTitle.isEmpty || curLowerTitle.contains(winTitle.lowercased()) {
                    return
                }
            } else if effectiveHint.isEmpty || curLowerTitle.contains(effectiveHint.lowercased()) {
                // Only suppress if no sibling session is already waiting on the same project/window hint
                let hasSibling = bookmarks.values.contains { bm in
                    bm.id.hasPrefix("agent:")
                        && Self.sameHost(appA: bm.appName, bundleA: bm.bundleID, appB: hostApp, bundleB: cleanBundle.isEmpty ? nil : cleanBundle)
                        && (bm.windowHint ?? "").lowercased() == effectiveHint.lowercased()
                }
                if !hasSibling { return }
            }
        }

        let agentKey = event.agent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let niceAgent = event.compactAgentLabel
        let topic = !winTitle.isEmpty ? winTitle : project
        let shortTopic = topic.count > 12 ? String(topic.prefix(11)) + "…" : topic
        let baseLabel = shortTopic.isEmpty ? "\(niceAgent) done" : "\(niceAgent) · \(shortTopic)"

        let shortTag: String
        if !tty.isEmpty {
            shortTag = tty.hasPrefix("ttys") ? String(tty.dropFirst(3)) : tty
        } else if !sessionID.isEmpty {
            shortTag = "#\(String(sessionID.prefix(4)))"
        } else if let pid = event.pid, pid > 0 {
            shortTag = "#\(pid)"
        } else {
            shortTag = ""
        }

        let sessionDiscriminator: String
        if !sessionID.isEmpty {
            sessionDiscriminator = "sid:\(sessionID.lowercased())"
        } else if !tty.isEmpty {
            sessionDiscriminator = "tty:\(tty.lowercased())"
        } else if let pid = event.pid, pid > 0 {
            sessionDiscriminator = "pid:\(pid)"
        } else {
            sessionDiscriminator = "proj:\(lowerProject.isEmpty ? lowerHost : lowerProject)"
        }
        let hostKey = lowerBundle.isEmpty ? lowerHost : lowerBundle
        let id = "agent:\(agentKey.isEmpty ? "agent" : agentKey):\(hostKey):\(sessionDiscriminator)"

        let displayHost = lowerBundle == "com.openai.codex" ? "Codex" : hostApp
        let detailSuffix = !tty.isEmpty ? " · \(tty)" : (!sessionID.isEmpty ? " · #\(sessionID.prefix(4))" : "")
        let detail = "Finished in \(displayHost)\(detailSuffix)"

        // Disambiguate readable labels whenever multiple parallel sessions share the same baseLabel
        // (e.g., two parallel Ghostty tabs both in ~/Downloads).
        let collidingIDs = bookmarks.keys.filter { otherID in
            otherID != id && otherID.hasPrefix("agent:") && agentMeta[otherID]?.baseLabel == baseLabel
        }
        var label = baseLabel
        if !collidingIDs.isEmpty {
            if !shortTag.isEmpty {
                label = "\(baseLabel) \(shortTag)"
            }
            for otherID in collidingIDs {
                if let existing = bookmarks[otherID], let meta = agentMeta[otherID], !meta.shortTag.isEmpty {
                    let disambiguated = "\(meta.baseLabel) \(meta.shortTag)"
                    if existing.label != disambiguated {
                        bookmarks[otherID] = WorkBookmark(
                            id: existing.id,
                            kind: existing.kind,
                            label: disambiguated,
                            detail: existing.detail,
                            appName: existing.appName,
                            bundleID: existing.bundleID,
                            url: existing.url,
                            windowHint: existing.windowHint,
                            updatedMS: existing.updatedMS,
                            priority: existing.priority
                        )
                    }
                }
            }
        }

        agentMeta[id] = AgentBookmarkMeta(baseLabel: baseLabel, shortTag: shortTag)
        bookmarks[id] = WorkBookmark(
            id: id,
            kind: .notification,
            label: label,
            detail: detail,
            appName: hostApp,
            bundleID: cleanBundle.isEmpty ? nil : cleanBundle,
            url: nil,
            windowHint: effectiveHint.isEmpty ? nil : effectiveHint,
            updatedMS: nowMS,
            priority: 94
        )
    }

    public func activeBookmarks(nowMS: Int64, excludingApp: String? = nil, excludingBundleID: String? = nil, excludingTitle: String? = nil, limit: Int = 3) -> [WorkBookmark] {
        prune(nowMS: nowMS)
        let ex = excludingApp?.trimmingCharacters(in: .whitespacesAndNewlines)
        let exBundle = excludingBundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let exTitle = (WindowContext.strippingLeadingBrailleSpinner(excludingTitle) ?? "").lowercased()
        let filtered = bookmarks.values.filter { bm in
            if let ex, !ex.isEmpty, bm.url == nil,
               Self.sameHost(appA: bm.appName, bundleA: bm.bundleID, appB: ex, bundleB: exBundle) {
                if let hint = bm.windowHint, !hint.isEmpty, !Self.isSingleWindowHost(app: bm.appName, bundleID: bm.bundleID) {
                    // Hide only if the user is already on the matching window AND it's not a multi-session collision!
                    if exTitle.contains(hint.lowercased()) {
                        if bm.id.hasPrefix("agent:"), let meta = agentMeta[bm.id] {
                            let siblings = bookmarks.values.filter {
                                $0.id != bm.id && $0.id.hasPrefix("agent:") && agentMeta[$0.id]?.baseLabel == meta.baseLabel
                            }
                            if !siblings.isEmpty && (meta.shortTag.isEmpty || !exTitle.contains(meta.shortTag.lowercased())) {
                                return true
                            }
                        }
                        return false
                    }
                    return true
                }
                return false
            }
            return true
        }
        return Array(filtered.sorted {
            if $0.priority != $1.priority { return $0.priority > $1.priority }
            return $0.updatedMS > $1.updatedMS
        }.prefix(limit))
    }

    public func clear(id: String) {
        bookmarks.removeValue(forKey: id)
        agentMeta.removeValue(forKey: id)
    }

    private func prune(nowMS: Int64) {
        let kept = bookmarks.filter { nowMS - $0.value.updatedMS <= Self.expiryMS }
        if kept.count != bookmarks.count {
            bookmarks = kept
            agentMeta = agentMeta.filter { kept[$0.key] != nil }
        }
    }

    private func maybeBookmarkInterrupted(_ prev: ActiveSession, nowMS: Int64) {
        let durS = Double(nowMS - prev.startMS) / 1000.0
        let lowerApp = prev.app.lowercased()
        let lowerURL = (prev.url ?? "").lowercased()
        let lowerTitle = prev.title.lowercased()
        let isCodex = Self.isCodexDesktop(app: prev.app, bundleID: prev.bundleID)

        // Explicit anti-annoyance blocklist: NEVER bookmark generic ChatGPT (except Codex Desktop com.openai.codex!)
        // or passively viewed ignored URLs from personal.json.
        if (!isCodex && lowerApp == "chatgpt") || lowerURL.contains("chatgpt.com") || lowerURL.contains("chat.openai.com") {
            return
        }
        if PersonalConfig.current.focus.passiveBookmarkIgnoreURLs.contains(where: { !$0.isEmpty && lowerURL.contains($0.lowercased()) }) {
            return
        }
        // Never bookmark distractions!
        if FocusStateTracker.classify(app: prev.app, bundleID: prev.bundleID, url: prev.url, title: prev.title).category == .distraction {
            return
        }

        // 1. Active email draft (Gmail compose or Superhuman with active typing)
        if lowerURL.contains("mail.google.com") && (lowerURL.contains("compose") || (prev.hadTyping && durS >= 25)) {
            bookmarks["draft:gmail"] = WorkBookmark(
                id: "draft:gmail",
                kind: .draft,
                label: "Gmail draft",
                detail: "Unfinished email in Chrome",
                appName: "Google Chrome",
                bundleID: prev.bundleID,
                url: prev.url,
                updatedMS: nowMS,
                priority: 90
            )
            return
        }
        if lowerApp == "superhuman" && prev.hadTyping && durS >= 20 {
            bookmarks["draft:superhuman"] = WorkBookmark(
                id: "draft:superhuman",
                kind: .draft,
                label: "Superhuman draft",
                detail: "Interrupted while writing email",
                appName: "Superhuman",
                bundleID: prev.bundleID,
                url: nil,
                updatedMS: nowMS,
                priority: 90
            )
            return
        }

        // 2. Active mid-reply conversation (only when actually typing!)
        if lowerApp == "messages" && prev.hadTyping && durS >= 20 {
            let thread = prev.title.isEmpty ? "Messages" : prev.title
            let matchedPriority = PersonalConfig.current.focus.priorityMessageThreads.first {
                !$0.keyword.isEmpty && lowerTitle.contains($0.keyword.lowercased())
            }
            let id = matchedPriority.map { "chat:\($0.keyword.lowercased())" } ?? "chat:messages:\(lowerTitle)"
            let shortThread = thread.count > 14 ? String(thread.prefix(13)) + "…" : thread
            let label = matchedPriority.map { "\($0.label) chat" } ?? "Chat: \(shortThread)"
            bookmarks[id] = WorkBookmark(
                id: id,
                kind: .conversation,
                label: label,
                detail: "Interrupted mid-conversation",
                appName: "Messages",
                bundleID: prev.bundleID,
                url: nil,
                windowHint: prev.title.isEmpty ? nil : prev.title,
                updatedMS: nowMS,
                priority: matchedPriority?.priority ?? 84
            )
            return
        }
        if ["beeper", "beeper desktop", "wechat", "slack"].contains(lowerApp) && prev.hadTyping && durS >= 25 {
            let shortApp = lowerApp == "beeper desktop" ? "Beeper" : prev.app
            let id = "chat:\(lowerApp)"
            bookmarks[id] = WorkBookmark(
                id: id,
                kind: .conversation,
                label: "\(shortApp) reply",
                detail: "Interrupted mid-conversation",
                appName: prev.app,
                bundleID: prev.bundleID,
                url: nil,
                updatedMS: nowMS,
                priority: 82
            )
            return
        }

        // 3. Real engineering / CAD / writing / Codex Desktop work interrupted after >= 60s (or >= 25s with active typing)
        if (isCodex || Self.engApps.contains(lowerApp)) && (durS >= 60 || (prev.hadTyping && durS >= 25)) {
            let id = isCodex ? "eng:codex" : "eng:\(lowerApp)"
            let niceApp: String
            if isCodex {
                niceApp = "Codex"
            } else if lowerApp == "pcbnew" || lowerApp == "eeschema" {
                niceApp = "KiCad"
            } else {
                niceApp = prev.app
            }
            bookmarks[id] = WorkBookmark(
                id: id,
                kind: .engineering,
                label: niceApp,
                detail: prev.title.isEmpty ? "Resume active session" : String(prev.title.prefix(32)),
                appName: prev.app,
                bundleID: prev.bundleID,
                url: nil,
                windowHint: prev.title.isEmpty ? nil : prev.title,
                updatedMS: nowMS,
                priority: 76
            )
            return
        }
        if (lowerURL.contains("cad.onshape.com") || lowerURL.contains("docs.google.com") || lowerURL.contains("overleaf.com") || lowerURL.contains("figma.com"))
            && (durS >= 60 || (prev.hadTyping && durS >= 25)) {
            let label: String
            if lowerURL.contains("onshape") { label = "Onshape CAD" }
            else if lowerURL.contains("overleaf") { label = "Overleaf" }
            else if lowerURL.contains("figma") { label = "Figma" }
            else { label = "Google Doc" }
            let id = "eng:\(label.lowercased())"
            bookmarks[id] = WorkBookmark(
                id: id,
                kind: .engineering,
                label: label,
                detail: prev.title.isEmpty ? "Resume browser workspace" : String(prev.title.prefix(32)),
                appName: "Google Chrome",
                bundleID: prev.bundleID,
                url: prev.url,
                updatedMS: nowMS,
                priority: 75
            )
        }
    }

    private static func sameLogicalSession(_ s: ActiveSession, app: String, bundleID: String?, url: String, title: String) -> Bool {
        if !sameHost(appA: s.app, bundleA: s.bundleID, appB: app, bundleB: bundleID) { return false }
        if app.lowercased() == "messages" {
            return s.title.lowercased() == title.lowercased()
        }
        if FocusStateTracker.isBrowser(app: app, bundleID: (s.bundleID ?? bundleID ?? "").lowercased()) {
            let h1 = (s.url.flatMap { URL(string: $0)?.host } ?? "").lowercased()
            let h2 = (URL(string: url)?.host ?? "").lowercased()
            return !h1.isEmpty && h1 == h2
        }
        return true
    }

    private static func bookmarkID(app: String, bundleID: String?, url: String, title: String) -> String? {
        let la = app.lowercased()
        let lu = url.lowercased()
        if lu.contains("mail.google.com") { return "draft:gmail" }
        if la == "superhuman" { return "draft:superhuman" }
        if lu.contains("cad.onshape.com") { return "eng:onshape cad" }
        if lu.contains("docs.google.com") { return "eng:google doc" }
        if lu.contains("overleaf.com") { return "eng:overleaf" }
        if lu.contains("figma.com") { return "eng:figma" }
        if ["beeper", "beeper desktop", "wechat", "slack"].contains(la) { return "chat:\(la)" }
        if isCodexDesktop(app: app, bundleID: bundleID) { return "eng:codex" }
        if engApps.contains(la) {
            return "eng:\(la)"
        }
        return nil
    }
}

public enum FocusAlertKind: String, Equatable {
    case distraction // Focused foreground distraction (YouTube / Netflix / X / VLC / etc.) >= 3m or drifting
    case mediaStall  // Video/browser playing audio while work input stalled >= 2m (e.g. PiP took over)
    case thrashing   // High cross-mode context switching (.thrash)
}

public struct FocusAlert: Equatable {
    public let kind: FocusAlertKind
    public let title: String
    public let subtitle: String
    public let isUrgent: Bool
    public let bookmark: WorkBookmark?

    public init(kind: FocusAlertKind, title: String, subtitle: String, isUrgent: Bool, bookmark: WorkBookmark? = nil) {
        self.kind = kind; self.title = title; self.subtitle = subtitle
        self.isUrgent = isUrgent; self.bookmark = bookmark
    }
}

public enum FocusAlertDecision: Equatable {
    case show(FocusAlert)
    case autoDismiss
    case keepOrNone
}

/// Pure, 24/7 (no time-of-day restriction) popup alert evaluator with:
/// - Strict global cap: at most ONE popup per 10-minute window across ALL triggers
/// - 15-minute intentional break snooze
/// - Task-aware WorkBookmark attached when a genuine interrupted task/reply exists
public final class FocusAlertEvaluator {
    public static let globalCooldownMS: Int64 = 10 * 60 * 1000
    public static let defaultCooldownMS: Int64 = 10 * 60 * 1000
    public static let backToWorkCooldownMS: Int64 = 10 * 60 * 1000
    public static let mediaStallThresholdSeconds: Double = 120.0
    public static let mediaStallMaxSeconds: Double = 25 * 60.0
    public static let foregroundDistractionThresholdSeconds: Double = 180.0

    private var snoozedUntilMS: Int64 = 0
    private var globalCooldownUntilMS: Int64 = 0
    private var cooldownUntilMS: [FocusAlertKind: Int64] = [:]

    public init() {}

    /// True while a Focus Alert cooldown or 15-minute snooze is active.
    public func isInCooldown(nowMS: Int64) -> Bool {
        nowMS < snoozedUntilMS || nowMS < globalCooldownUntilMS
    }

    /// True only while the user has explicitly snoozed Focus Alerts (intentional break).
    /// Used for workflow coach suppression so routine 10-minute thrashing cooldowns never mute coaching.
    public func isSnoozed(nowMS: Int64) -> Bool {
        nowMS < snoozedUntilMS
    }

    public func snooze(minutes: Int = 15, nowMS: Int64) {
        snoozedUntilMS = max(snoozedUntilMS, nowMS + Int64(minutes) * 60 * 1000)
    }

    public func acknowledgeBackToWork(kind: FocusAlertKind, nowMS: Int64) {
        globalCooldownUntilMS = max(globalCooldownUntilMS, nowMS + Self.backToWorkCooldownMS)
        cooldownUntilMS[kind] = max(cooldownUntilMS[kind] ?? 0, nowMS + Self.backToWorkCooldownMS)
    }

    public func dismiss(kind: FocusAlertKind, nowMS: Int64) {
        globalCooldownUntilMS = max(globalCooldownUntilMS, nowMS + Self.globalCooldownMS)
        cooldownUntilMS[kind] = max(cooldownUntilMS[kind] ?? 0, nowMS + Self.defaultCooldownMS)
    }

    public func evaluate(
        snapshot: FocusSnapshot,
        foreground: (category: ActivityCategory, displayName: String, continuousSeconds: Double)?,
        secondsSinceLastInput: Double,
        playingMediaApp: String?,
        micActive: Bool,
        currentlyShownKind: FocusAlertKind?,
        topBookmark: WorkBookmark? = nil,
        nowMS: Int64
    ) -> FocusAlertDecision {
        // Auto-dismiss an active popup as soon as the user resolves the trigger.
        if let shown = currentlyShownKind {
            switch shown {
            case .distraction:
                let stillDistracted = (foreground?.category == .distraction) || (snapshot.state == .drift && snapshot.fast5mDistractionFraction >= 0.45)
                if !stillDistracted { return .autoDismiss }
            case .mediaStall:
                let resumedWork = secondsSinceLastInput < 15.0 && foreground?.category != .distraction
                if playingMediaApp == nil || micActive || resumedWork { return .autoDismiss }
            case .thrashing:
                if snapshot.state != .thrash { return .autoDismiss }
            }
            return .keepOrNone
        }

        // Strict global 10-minute cap: never fire more than once per 10-minute window!
        guard nowMS >= snoozedUntilMS, nowMS >= globalCooldownUntilMS else { return .keepOrNone }

        // 1. Foreground distraction / video rabbit-hole (>= 3m continuous OR active drift while on distraction).
        if let fg = foreground, fg.category == .distraction,
           (fg.continuousSeconds >= Self.foregroundDistractionThresholdSeconds || snapshot.state == .drift) {
            if nowMS >= (cooldownUntilMS[.distraction] ?? 0) {
                globalCooldownUntilMS = nowMS + Self.globalCooldownMS
                cooldownUntilMS[.distraction] = nowMS + Self.defaultCooldownMS
                let mins = max(1, Int((fg.continuousSeconds / 60.0).rounded()))
                let ctx = fg.displayName.isEmpty ? "distraction" : fg.displayName
                let title = fg.continuousSeconds >= Self.foregroundDistractionThresholdSeconds
                    ? "\(mins)m on \(ctx)"
                    : "Drifting · \(ctx)"
                let sub = topBookmark.map { "Waiting: \($0.label) — \($0.detail)" }
                    ?? "Back to work or take an intentional break?"
                return .show(FocusAlert(
                    kind: .distraction,
                    title: title,
                    subtitle: sub,
                    isUrgent: true,
                    bookmark: topBookmark
                ))
            }
        }

        // 2. Video/movie stall (PiP / 2nd monitor playing audio while work input stopped for >= 2m, not on a mic call).
        if let app = playingMediaApp, !micActive,
           secondsSinceLastInput >= Self.mediaStallThresholdSeconds,
           secondsSinceLastInput < Self.mediaStallMaxSeconds {
            if nowMS >= (cooldownUntilMS[.mediaStall] ?? 0) {
                globalCooldownUntilMS = nowMS + Self.globalCooldownMS
                cooldownUntilMS[.mediaStall] = nowMS + Self.defaultCooldownMS
                let mins = max(2, Int((secondsSinceLastInput / 60.0).rounded()))
                let sub = topBookmark.map { "\(app) playing (\(mins)m) · Waiting: \($0.label)" }
                    ?? "\(app) playing · \(mins)m without work input"
                return .show(FocusAlert(
                    kind: .mediaStall,
                    title: "Video took over",
                    subtitle: sub,
                    isUrgent: true,
                    bookmark: topBookmark
                ))
            }
        }

        // 3. Thrashing / rapid cross-mode bouncing (skip when high-velocity typing >= 35 k/m!).
        if snapshot.state == .thrash && secondsSinceLastInput < 60.0 && snapshot.keysPerMin < 35.0 {
            if nowMS >= (cooldownUntilMS[.thrashing] ?? 0) {
                globalCooldownUntilMS = nowMS + Self.globalCooldownMS
                cooldownUntilMS[.thrashing] = nowMS + Self.defaultCooldownMS
                let rate = max(snapshot.oscPerMin, snapshot.fast5mOscPerMin)
                let sub = topBookmark.map { "Pick one lane — \($0.label) waiting" }
                    ?? "Bouncing across modes — pick one lane"
                return .show(FocusAlert(
                    kind: .thrashing,
                    title: String(format: "Thrashing · %.1f sw/m", rate),
                    subtitle: sub,
                    isUrgent: false,
                    bookmark: topBookmark
                ))
            }
        }

        return .keepOrNone
    }
}
