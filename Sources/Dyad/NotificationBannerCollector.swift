import AppKit
import ApplicationServices
import CryptoKit
import DyadCore

/// Read-only, event-driven observation of Notification Center's banner UI.
/// No notification database, screenshots, AX actions or message text on disk.
final class NotificationBannerCollector {
    var onSample: (([String: Any]) -> Void)?
    /// Ephemeral in-memory signal for task-aware bookmarks (appName, bundleID, rawDescription). Never persisted to disk.
    var onBannerSignal: ((String, String?, String) -> Void)?
    var onStatus: ((String) -> Void)?
    private let queue = DispatchQueue(label: "Dyad.notification-banners", qos: .utility)
    private var enabled = true, allowed = false
    private var pid: pid_t?
    private var application: AXUIElement?
    private var observer: AXObserver?
    private var watched: [AXUIElement] = []
    private var identities: [(AXUIElement, Int)] = []
    private var state = NotificationBannerState()
    private var nextToken = 0
    private var generation = 0
    private var pending: DispatchWorkItem?
    private var recoveryRetry: DispatchWorkItem?
    private var recoveryAttempts = 0
    private var workspaceTokens: [NSObjectProtocol] = []
    private var lastStatus = ""
    private var signalGate = NotificationBannerSignalGate()
    private var knownApps: [String: NotificationAppIdentity] = [:]
    private static let errorStatuses: Set<String> = [
        "scan_incomplete", "windows_unavailable", "visibility_unavailable", "subscriptions_unavailable"
    ]

    func start() {
        // Build once, without a recurring disk/Spotlight scan. Workspace launch
        // events add newly installed apps when they first run.
        queue.async { self.indexInstalledApps() }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceTokens.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.queue.async { [weak self] in
                    self?.rememberApp(url: app.bundleURL, name: app.localizedName, bundleID: app.bundleIdentifier)
                    if app.bundleIdentifier == "com.apple.notificationcenterui" { self?.reconcile() }
                }
            })
        }
    }
    private func rememberApp(url: URL?, name: String? = nil, bundleID: String? = nil) {
        let bundle = url.flatMap(Bundle.init(url:))
        guard let id = bundleID ?? bundle?.bundleIdentifier, !id.isEmpty else { return }
        let displayName = bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        let bundleName = bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
        let fileName = url?.deletingPathExtension().lastPathComponent
        guard let canonical = [name, displayName, bundleName, fileName].compactMap({ $0 }).first(where: { !$0.isEmpty }) else { return }
        // Key by bundleID + canonical name so sibling apps sharing a bundleID (e.g. ChatGPT.app & Codex.app
        // both using `com.openai.codex`) keep separate identities instead of overwriting each other!
        let key = "\(id.lowercased())|\(canonical.lowercased())"
        let aliases = Set(([name, displayName, bundleName, fileName].compactMap { $0 }) + (knownApps[key]?.aliases ?? []) + [knownApps[key]?.name].compactMap { $0 })
        knownApps[key] = .init(name: canonical, bundleID: id, aliases: aliases.sorted())
    }
    private func indexInstalledApps() {
        let roots = [URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/System/Applications"),
                     FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        for root in roots {
            guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                        options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            var visited = 0
            for case let url as URL in entries {
                visited += 1
                if visited > 4096 { break }
                if url.pathExtension.lowercased() == "app" {
                    rememberApp(url: url); entries.skipDescendants()
                } else if url.pathComponents.count - root.pathComponents.count >= 3 {
                    entries.skipDescendants()
                }
            }
        }
        for app in NSWorkspace.shared.runningApplications {
            rememberApp(url: app.bundleURL, name: app.localizedName, bundleID: app.bundleIdentifier)
        }
    }
    func setEnabled(_ value: Bool) {
        queue.async { self.enabled = value; self.reconcile() }
    }
    /// Read-only diagnostic for the actual catalog, without observing banners.
    func probeOrigin(label: String) -> NotificationAppIdentity? {
        queue.sync { NotificationOriginResolver.resolve(description: label, apps: Array(knownApps.values)) }
    }
    /// Also called by the existing five-second permission/gate tick. With an
    /// observer attached this only checks permission/PID; it does no AX scan.
    func setAllowed(_ value: Bool) {
        queue.async { self.allowed = value; self.reconcile() }
    }
    func stop() {
        workspaceTokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceTokens = []
        queue.sync { allowed = false; detach() }
    }
    private func status(_ value: String) {
        guard value != lastStatus else { return }; lastStatus = value
        onStatus?(value)
        onSample?(["notification_banners": ["event": "collector_status", "status": value,
                    "source": "accessibility", "message_content_recorded": false]])
    }
    private func reconcile() {
        guard enabled, allowed else {
            detach(); status(enabled ? "paused" : "off"); return
        }
        guard AXIsProcessTrusted() else { detach(); status("accessibility_denied"); return }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").first else {
            detach(); status("notification_center_not_running"); return
        }
        if pid == app.processIdentifier, observer != nil {
            // Do not stay wedged in an error state when reconcile runs on the 5 s tick.
            if Self.errorStatuses.contains(lastStatus) {
                if lastStatus == "windows_unavailable" || lastStatus == "subscriptions_unavailable" {
                    detach()
                } else {
                    scan()
                    return
                }
            } else {
                return
            }
        }
        detach()
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.05)
        var created: AXObserver?
        let result = AXObserverCreate(app.processIdentifier, { source, _, _, context in
            guard let context else { return }
            let collector = Unmanaged<NotificationBannerCollector>.fromOpaque(context).takeUnretainedValue()
            // No AX IPC on the UI/input thread.
            collector.queue.async { [weak collector] in collector?.changed(source) }
        }, &created)
        guard result == .success, let created else { status("observer_error:\(result.rawValue)"); return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let registrations = [kAXWindowCreatedNotification, kAXLayoutChangedNotification, kAXFocusedWindowChangedNotification]
            .map { AXObserverAddNotification(created, element, $0 as CFString, context) }
        guard registrations[0] == .success, registrations[1] == .success else {
            status("subscriptions_unavailable"); return
        }
        application = element; observer = created; pid = app.processIdentifier
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
        status("observing")
        scan()
    }
    private func detach() {
        generation += 1; pending?.cancel(); pending = nil
        recoveryRetry?.cancel(); recoveryRetry = nil; recoveryAttempts = 0
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil; application = nil; pid = nil; watched = []; identities = []; state.reset()
    }
    private func scheduleRecoveryScan() {
        guard recoveryRetry == nil, recoveryAttempts < 3 else { return }
        let delays: [TimeInterval] = [1.0, 3.0, 10.0]
        let delay = delays[min(recoveryAttempts, delays.count - 1)]
        recoveryAttempts += 1
        let id = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == id else { return }
            self.recoveryRetry = nil
            self.scan()
        }
        recoveryRetry = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }
    private func changed(_ source: AXObserver) {
        // Destroyed elements cannot answer AXUIElementGetPid. Match the observer
        // itself so destruction still triggers a scan and old callbacks are ignored.
        guard allowed, enabled, let observer, CFEqual(source, observer) else { return }
        scheduleScan()
    }
    private func scheduleScan(attempt: Int = 0) {
        guard pending == nil else { return }
        let id = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == id else { return }
            self.pending = nil; self.scan()
            // AX creation/layout can precede the first populated, visible card.
            // Two bounded settling reads cover that race without an idle poll.
            if attempt < 2 { self.scheduleScan(attempt: attempt + 1) }
        }
        let delay = [0.05, 0.15, 0.6][attempt]
        pending = work; queue.asyncAfter(deadline: .now() + delay, execute: work)
    }
    private func scan() {
        guard allowed, enabled, AXIsProcessTrusted(), let application, let pid else { return }
        let stamp = Stamp.now(), deadline = Stamp.now().continuousNS + 300_000_000
        var complete = true, nodes = 0
        func attributes(_ element: AXUIElement, _ names: [String]) -> [String: Any] {
            guard Stamp.now().continuousNS < deadline else { complete = false; return [:] }
            AXUIElementSetMessagingTimeout(element, 0.05)
            return AXAttributes.copy(element, names: names, deadline: deadline)
        }
        var windowsValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windowsValue) == .success,
              let windows = windowsValue as? [AXUIElement], windows.count <= 32 else {
            status("windows_unavailable"); return
        }
        var focused: CFTypeRef?
        let focusResult = AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &focused)
        guard focusResult == .success || focusResult == .noValue else {
            status("visibility_unavailable"); return
        }
        // A focused Notification Center window is history/the panel. Its old
        // notification cards must never be treated as new banner deliveries.
        let historyOpen = focused != nil
        // Window metadata is available without requesting Screen Recording.
        // Desktop widget surfaces live at negative window levels. Require an
        // onscreen, nontransparent NC overlay before accepting cached AX cards.
        guard let visibleWindows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            status("visibility_unavailable"); return
        }
        let hasOverlay = visibleWindows.contains {
            ($0[kCGWindowOwnerPID as String] as? Int32) == pid &&
            ($0[kCGWindowLayer as String] as? Int ?? -1) >= 0 &&
            ($0[kCGWindowAlpha as String] as? Double ?? 0) > 0
        }
        var observations: [NotificationBannerObservation] = []
        var descriptionsByToken: [Int: String] = [:]
        var found: [(AXUIElement, Int)] = []
        var subscriptions: [AXUIElement] = []
        let apps = Array(knownApps.values)
        func visible(_ values: [String: Any]) -> Bool {
            if values["AXHidden"] as? Bool == true { return false }
            guard let p = values[kAXPositionAttribute] as CFTypeRef?, CFGetTypeID(p) == AXValueGetTypeID(),
                  let s = values[kAXSizeAttribute] as CFTypeRef?, CFGetTypeID(s) == AXValueGetTypeID() else { return false }
            var point = CGPoint.zero, size = CGSize.zero
            guard AXValueGetValue(unsafeBitCast(p, to: AXValue.self), .cgPoint, &point),
                  AXValueGetValue(unsafeBitCast(s, to: AXValue.self), .cgSize, &size),
                  [point.x, point.y, size.width, size.height].allSatisfy(\.isFinite), size.width > 1, size.height > 1 else { return false }
            var displays = [CGDirectDisplayID](repeating: 0, count: 32), count: UInt32 = 0
            guard CGGetActiveDisplayList(32, &displays, &count) == .success else { return false }
            let rect = CGRect(origin: point, size: size)
            return displays.prefix(Int(count)).contains { CGDisplayBounds($0).intersects(rect) }
        }
        func visit(_ element: AXUIElement, depth: Int) {
            guard nodes < 256, depth < 12, Stamp.now().continuousNS < deadline else { complete = false; return }
            nodes += 1
            let values = attributes(element, [kAXRoleAttribute, kAXSubroleAttribute, kAXIdentifierAttribute,
                                              kAXPositionAttribute, kAXSizeAttribute, "AXHidden", kAXChildrenAttribute])
            guard values[kAXRoleAttribute] is String else { complete = false; return }
            if (values[kAXIdentifierAttribute] as? String ?? "").hasPrefix("widget-") { return }
            let subrole = values[kAXSubroleAttribute] as? String
            let isBanner = NotificationBannerRole.known.contains(subrole ?? "") &&
                NotificationBannerRole.accepts(subrole: subrole, historyOpen: historyOpen, visible: visible(values))
            let before = observations.count
            for child in (values[kAXChildrenAttribute] as? [AXUIElement] ?? []).prefix(128) { visit(child, depth: depth + 1) }
            if (values[kAXChildrenAttribute] as? [AXUIElement] ?? []).count > 128 { complete = false }
            // Prefer individual visible cards to an enclosing stack so the same
            // card cannot generate both a stack and a card appearance.
            guard isBanner, before == observations.count else { return }
            let text = attributes(element, ["AXAttributedDescription"])["AXAttributedDescription"]
            let description = (text as? NSAttributedString)?.string ?? (text as? String) ?? ""
            let fingerprint = SHA256.hash(data: Data(description.utf8)).map { String(format: "%02x", $0) }.joined()
            // Resolve running and installed apps; never save an unrecognized
            // description prefix, which could be a sender or message subject.
            let app = NotificationOriginResolver.resolve(description: description, apps: apps)
            let token: Int
            if let existing = identities.first(where: { CFEqual($0.0, element) }) { token = existing.1 }
            else { nextToken += 1; token = nextToken }
            found.append((element, token)); subscriptions.append(element)
            observations.append(.init(token: token, fingerprint: fingerprint,
                                      app: app?.name, bundleID: app?.bundleID))
            descriptionsByToken[token] = description
        }
        if !historyOpen && hasOverlay {
            for window in windows { visit(window, depth: 0); subscriptions.append(window) }
        } else {
            subscriptions = windows
        }
        guard complete, Stamp.now().continuousNS < deadline else {
            // Keep top-level window subscriptions alive even when a deep AX scan times out,
            // and schedule a bounded retry so the observer never stalls for hours.
            refreshSubscriptions(windows)
            status("scan_incomplete")
            scheduleRecoveryScan()
            return
        }
        recoveryRetry?.cancel(); recoveryRetry = nil; recoveryAttempts = 0
        refreshSubscriptions(subscriptions)
        identities = found
        status("observing")
        for transition in state.update(observations) {
            var fields: [String: Any] = ["event": transition.event, "source": "accessibility",
                "banner_token": transition.banner.token, "observer_pid": pid,
                "observed_ms": stamp.epochMS, "history_open": historyOpen,
                "message_content_recorded": false, "source_app_status": transition.banner.app == nil ? "unknown" : "resolved",
                "observation_only": true]
            fields["app"] = transition.banner.app; fields["bundle_id"] = transition.banner.bundleID
            onSample?(["notification_banners": fields])
            if let appName = transition.banner.app, !appName.isEmpty,
               let description = descriptionsByToken[transition.banner.token],
               signalGate.shouldSignal(event: transition.event, fingerprint: transition.banner.fingerprint, nowMS: stamp.epochMS) {
                let bundleID = transition.banner.bundleID
                let signal = self.onBannerSignal
                DispatchQueue.main.async { signal?(appName, bundleID, description) }
            }
        }
        // Closing history is a fresh visibility baseline, not proof that the
        // cards exposed during that transition were just delivered.
        if historyOpen { state.reset() }
    }
    private func refreshSubscriptions(_ elements: [AXUIElement]) {
        guard let observer else { return }
        let names = [kAXUIElementDestroyedNotification, kAXLayoutChangedNotification]
        for old in watched where !elements.contains(where: { CFEqual($0, old) }) {
            for name in names { AXObserverRemoveNotification(observer, old, name as CFString) }
        }
        for element in elements where !watched.contains(where: { CFEqual($0, element) }) {
            for name in names {
                AXObserverAddNotification(observer, element, name as CFString, Unmanaged.passUnretained(self).toOpaque())
            }
        }
        watched = elements
    }
}
