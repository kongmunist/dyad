import AppKit
import ApplicationServices
import Carbon
import DyadCore

final class WindowTracker {
    private let writer: EventWriter
    private let keyboard: InputCapture
    private var workspaceTokens: [NSObjectProtocol] = []
    private var defaultTokens: [NSObjectProtocol] = []
    private var distributedTokens: [NSObjectProtocol] = []
    private var timer: Timer?
    private var observer: AXObserver?
    private var appElement: AXUIElement?
    private var window: AXUIElement?
    private var currentPID: pid_t?
    private var windowToken = 0
    private var nextWindowToken = 0
    private var knownWindows: [(pid: pid_t, element: AXUIElement, token: Int)] = []
    private var filter = ContextFilter()
    private var pendingRefresh: DispatchWorkItem?
    private var pendingTitleRefresh: DispatchWorkItem?
    private var pendingGeometrySettle: DispatchWorkItem?
    private var pendingGeometryThrottle: DispatchWorkItem?
    private var pendingGeometrySuppressionEnd: DispatchWorkItem?
    private var pendingGeometryIsResize = false
    private var lastGeometrySampleAt: TimeInterval = 0
    private var geometryThrottleInterval: TimeInterval = 0.04
    private var suppressGeometryUntil: TimeInterval = 0
    private var cachedDisplays: [DisplayDescriptor] = []
    private var displayCacheDirty = true
    private var windowGesture = WindowGestureTracker()
    private var activeGestureMeta: (pid: pid_t, app: String?, bundleID: String?, windowToken: Int)?
    private var lastWindowFrame: (key: String, frame: WindowGestureTracker.Frame)?
    private var titleRetry: DispatchWorkItem?
    private var titleRetryGate = TitleRetryGate()
    private var paused = false
    private var sleeping = false
    private var displayAsleep = false
    private var sessionInactive = false
    private var locked = false
    private var secure = false
    private var secureSince: Date?
    private var keysEnabled = false
    private var mouseEnabled = false
    private var lastHeartbeat = Date.distantPast
    private var lastReconcile = Date.distantPast
    private var lastTrust = false
    private var lastClipboardChangeCount = NSPasteboard.general.changeCount
    private var observerStatus = "unknown"
    private(set) var latestContext: WindowContext?
    var collectorsAllowed: Bool { inactiveReason == nil }
    /// True when SecureEventInput has remained continuously active for >2 minutes (often a leaked flag).
    var isSecureInputStuck: Bool {
        guard secure, let since = secureSince else { return false }
        return Date().timeIntervalSince(since) >= 120
    }
    var onStatus: ((String) -> Void)?
    var onContext: ((WindowContext) -> Void)?
    var onFocusedDisplayChange: ((CGDirectDisplayID) -> Void)?
    private var lastDraggedDisplayID: CGDirectDisplayID?
    var onInputUnavailable: (() -> Void)?
    var onIMUAllowed: ((Bool) -> Void)?
    var onEnvironmentAllowed: ((Bool) -> Void)?
    var onCollectorsAllowed: ((Bool) -> Void)?

    init(writer: EventWriter, keyboard: InputCapture) {
        self.writer = writer; self.keyboard = keyboard
    }
    func start() {
        // Bound each AX IPC call so an unresponsive app cannot stall us for seconds per attribute.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.05)
        let center = NSWorkspace.shared.notificationCenter
        observe(center, NSWorkspace.didActivateApplicationNotification) { [weak self] note in
            guard let self else { return }
            let stamp = Stamp.now()
            // The notification app preserves rapid switches even before a window can be queried.
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self.activation(app, stamp: stamp)
            }
        }
        for (name, event) in [(NSWorkspace.didLaunchApplicationNotification, "app_launch"),
                              (NSWorkspace.didTerminateApplicationNotification, "app_terminate"),
                              (NSWorkspace.didDeactivateApplicationNotification, "app_deactivate")] {
            observe(center, name) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                if event == "app_terminate" {
                    let terminatedPID = app.processIdentifier
                    self?.knownWindows.removeAll { $0.pid == terminatedPID }
                }
                self?.applicationEvent(event, app: app)
            }
        }
        observe(center, NSWorkspace.activeSpaceDidChangeNotification) { [weak self] _ in self?.refresh() }
        observe(center, NSWorkspace.willSleepNotification) { [weak self] _ in
            self?.sleeping = true; self?.boundary("sleep")
        }
        observe(center, NSWorkspace.didWakeNotification) { [weak self] _ in
            self?.sleeping = false; self?.boundary("wake")
        }
        observe(center, NSWorkspace.screensDidSleepNotification) { [weak self] _ in
            self?.displayAsleep = true; self?.boundary("display_sleep")
        }
        observe(center, NSWorkspace.screensDidWakeNotification) { [weak self] _ in
            self?.displayAsleep = false; self?.boundary("display_wake")
        }
        observe(center, NSWorkspace.sessionDidResignActiveNotification) { [weak self] _ in
            self?.sessionInactive = true; self?.boundary("session_inactive")
        }
        observe(center, NSWorkspace.sessionDidBecomeActiveNotification) { [weak self] _ in
            self?.sessionInactive = false; self?.boundary("session_active")
        }
        // Supplemental lock notifications. Screen/session notifications remain independent gates.
        refreshCachedDisplays()
        defaultTokens.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            // Suppress macOS display-rearrangement window repositioning animations from logging as user drags,
            // and reseed baseline once suppression expires so post-rearrangement frames are accurate.
            self.suppressGeometryUntil = ProcessInfo.processInfo.systemUptime + 0.6
            self.pendingGeometrySettle?.cancel(); self.pendingGeometrySettle = nil
            self.pendingGeometryThrottle?.cancel(); self.pendingGeometryThrottle = nil
            self.pendingGeometrySuppressionEnd?.cancel(); self.pendingGeometrySuppressionEnd = nil
            self.windowGesture.reset(); self.activeGestureMeta = nil
            self.displayCacheDirty = true
            self.refreshCachedDisplays()
            let reseed = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingGeometrySuppressionEnd = nil
                self.refresh()
            }
            self.pendingGeometrySuppressionEnd = reseed
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: reseed)
            self.scheduleRefresh()
        })
        let distributed = DistributedNotificationCenter.default()
        for (name, isLocked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            distributedTokens.append(distributed.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                self?.updateScreenLock(isLocked, source: "distributed_notification")
            })
        }
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        sessionInactive = !(session?[kCGSessionOnConsoleKey as String] as? Bool ?? true)
        locked = session?["CGSSessionScreenIsLocked"] as? Bool ?? false
        lastTrust = AXIsProcessTrusted()
        secure = IsSecureEventInputEnabled()
        secureSince = secure ? Date() : nil
        writer.submit(Record(kind: .lifecycle, payload: "start"))
        emitScreenLockMetadata(locked: locked, source: "startup")
        if locked { writer.submit(Record(kind: .lifecycle, payload: "locked")) }
        if secure { writer.submit(Record(kind: .lifecycle, payload: "secure_input_on")) }
        refresh()
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.tick() }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common); self.timer = timer
    }
    func stop() {
        keyboard.setAllowed(false)
        timer?.invalidate(); timer = nil
        pendingRefresh?.cancel(); pendingRefresh = nil
        pendingTitleRefresh?.cancel(); pendingTitleRefresh = nil
        pendingGeometrySuppressionEnd?.cancel(); pendingGeometrySuppressionEnd = nil
        titleRetry?.cancel(); titleRetry = nil
        // detach() -> unobserveWindow() captures any pending throttled snap frame and finalizes active gestures cleanly.
        detach()
        knownWindows.removeAll()
        workspaceTokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        defaultTokens.forEach { NotificationCenter.default.removeObserver($0) }
        distributedTokens.forEach { DistributedNotificationCenter.default().removeObserver($0) }
        workspaceTokens = []; defaultTokens = []; distributedTokens = []
    }
    func setPaused(_ value: Bool) { paused = value; boundary(value ? "pause" : "resume") }
    func setKeysEnabled(_ value: Bool) {
        keysEnabled = value
        writer.submit(Record(kind: .lifecycle, payload: value ? "keyboard_requested_on" : "keyboard_off"))
        updateKeyboardGate()
    }
    func setMouseEnabled(_ value: Bool) {
        mouseEnabled = value
        writer.submit(Record(kind: .lifecycle, payload: value ? "mouse_requested_on:20hz" : "mouse_off"))
        updateKeyboardGate()
    }
    /// Read by the menu's live status line.
    var inactiveReason: String? {
        if paused { return "paused" }
        if sleeping { return "sleeping" }
        if displayAsleep { return "display_asleep" }
        if locked { return "locked" }
        if sessionInactive { return "session_inactive" }
        // Secure Input is not a collection gate: it pauses key and mouse capture only
        // (InputCapture checks it per input event). Its markers come from syncSecureInput().
        return nil
    }
    private func updateKeyboardGate() {
        let allowed = inactiveReason == nil && writer.error == nil
        keyboard.setAllowed((keysEnabled || mouseEnabled) && allowed)
        // IMU (accelerometer/gyroscope) cannot capture passwords; do not black it out when a third-party app leaks Secure Input.
        onIMUAllowed?(allowed)
        onEnvironmentAllowed?(allowed)
        onCollectorsAllowed?(allowed)
    }
    private func boundary(_ name: String) {
        updateKeyboardGate()
        if inactiveReason == nil {
            // Avoid attributing Universal Clipboard syncs that arrived while locked/asleep to the first app on unlock.
            lastClipboardChangeCount = NSPasteboard.general.changeCount
        }
        writer.submit(Record(kind: .lifecycle, payload: name))
        refresh(); writer.flushSoon()
    }
    private func emitScreenLockMetadata(locked: Bool, source: String, stamp: Stamp = .now()) {
        let fields: [String: Any] = [
            "screen_lock": ["locked": locked, "source": source],
            "observed_epoch_ms": stamp.epochMS,
        ]
        if let payload = TelemetryJSON.encode(fields) {
            writer.submit(Record(stamp: stamp, kind: .metadata, payload: payload))
        }
    }
    private func updateScreenLock(_ isLocked: Bool, source: String) {
        guard locked != isLocked else { return }
        locked = isLocked
        emitScreenLockMetadata(locked: isLocked, source: source)
        boundary(isLocked ? "locked" : "unlocked")
    }
    private func reconcileScreenLock() {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return }
        let sessionLocked = session["CGSSessionScreenIsLocked"] as? Bool ?? false
        if sessionLocked != locked {
            updateScreenLock(sessionLocked, source: "session_reconcile")
        }
    }
    private func flushFiveSecondInputCadence() {
        guard inactiveReason == nil, writer.error == nil else { return }
        guard let bucket = keyboard.flushCompletedFiveSecondBucket() else { return }
        let stamp = Stamp.now()
        if let payload = TelemetryJSON.encode(["input_5s": bucket, "observed_epoch_ms": stamp.epochMS]) {
            writer.submit(Record(stamp: stamp, kind: .metadata, pid: latestContext?.pid, payload: payload))
        }
    }
    private func tick() {
        reconcileScreenLock()
        if (keysEnabled || mouseEnabled) && !CGPreflightListenEventAccess() {
            keysEnabled = false; mouseEnabled = false; keyboard.stop()
            writer.submit(Record(kind: .lifecycle, payload: "input_monitoring_lost"))
            onInputUnavailable?()
        }
        let trust = AXIsProcessTrusted()
        if trust != lastTrust {
            lastTrust = trust; detach()
            writer.submit(Record(kind: .lifecycle, payload: trust ? "accessibility_granted" : "accessibility_lost"))
        }
        syncSecureInput()
        pollClipboardCadence()
        flushFiveSecondInputCadence()
        let now = Date()
        if now.timeIntervalSince(lastReconcile) >= 30 || !trust {
            lastReconcile = now; refresh()
        } else {
            // Cheap idle-state sampling, no AX IPC unless the state changed.
            let idle = inputIsIdle
            if idle != isIdle { isIdle = idle; refresh() }
        }
        if now.timeIntervalSince(lastHeartbeat) >= 60 {
            lastHeartbeat = now
            writer.submit(Record(kind: .heartbeat, payload: inactiveReason ?? (isIdle ? "idle" : "active")))
        }
        onStatus?(writer.error == nil ? (inactiveReason ?? (isSecureInputStuck ? "Recording windows — Secure Input stuck (keys/mouse paused)" : (isIdle ? "Idle — activity time paused" : trust ? "Recording activity" : "Recording apps — Accessibility needed for titles"))) : "Storage error — recording paused")
    }
    /// Metadata-only clipboard cadence: inspects `changeCount` and pasteboard type UTIs ONLY —
    /// never reads clipboard text, URLs, or binary bytes (0% content exposure, zero macOS paste prompts).
    private func pollClipboardCadence() {
        guard inactiveReason == nil else { return }
        let pb = NSPasteboard.general
        let current = pb.changeCount
        guard current != lastClipboardChangeCount else { return }
        let delta = max(1, current - lastClipboardChangeCount)
        lastClipboardChangeCount = current
        let types = (pb.types ?? []).map(\.rawValue)
        let kind = SystemTelemetry.classifyClipboardTypes(types)
        let stamp = Stamp.now()
        var fields: [String: Any] = [
            "change_count": current,
            "delta": delta,
            "kind": kind,
        ]
        if let app = latestContext?.app ?? NSWorkspace.shared.frontmostApplication?.localizedName {
            fields["app"] = app
        }
        if let bid = latestContext?.bundleID ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier {
            fields["bundle_id"] = bid
        }
        if let payload = TelemetryJSON.encode(["clipboard_cadence": fields, "observed_epoch_ms": stamp.epochMS]) {
            writer.submit(Record(stamp: stamp, kind: .metadata, pid: latestContext?.pid, payload: payload))
        }
    }

    /// Records every Secure Input transition as a lifecycle marker, whichever path observes it.
    private func syncSecureInput() {
        let secureNow = IsSecureEventInputEnabled()
        guard secureNow != secure else { return }
        secure = secureNow
        secureSince = secure ? Date() : nil
        keyboard.invalidatePresses()
        updateKeyboardGate()
        writer.submit(Record(kind: .lifecycle, payload: secure ? "secure_input_on" : "secure_input_off"))
        writer.flushSoon()
    }
    private let idleTimeout: TimeInterval = 10 * 60
    // Core Graphics does not expose kCGAnyInputEventType to Swift. Its documented
    // value is ~0; .null means event type 0 and does not measure general input.
    private let anyInputEventType = CGEventType(rawValue: UInt32.max)!
    /// Live seconds since any keyboard, mouse, click, or scroll event (combines CGEventSource + event tap).
    var secondsSinceLastInput: TimeInterval {
        let cgIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInputEventType)
        if let tapIdle = keyboard.secondsSinceLastInput {
            return min(cgIdle, tapIdle)
        }
        return cgIdle
    }
    /// Live rolling input rate (keys/min, clicks/min, keys in last 30s) from InputCapture.
    var recentInputActivity: (keysPerMin: Double, clicksPerMin: Double, keysLast30s: Int) {
        keyboard.recentActivity(windowSeconds: 120.0)
    }
    /// Per-category idle seconds observed by the event tap (for `system_health`).
    var perCategoryTapIdleSeconds: TapCategoryIdleSeconds {
        keyboard.perCategoryIdleSeconds()
    }
    /// Trailing 5-second keyboard & mouse action snapshot (for `system_health`).
    var rollingInput5sSnapshot: [String: Any] {
        keyboard.rollingInput5s()
    }
    private var inputIsIdle: Bool {
        // The event tap is direct evidence of activity. Core Graphics' session idle
        // clock can disagree with it (notably during full-screen browser games).
        !keyboard.hadInput(within: idleTimeout) &&
            CGEventSource.secondsSinceLastEventType(.combinedSessionState,
                                                    eventType: anyInputEventType) >= idleTimeout
    }
    private(set) var isIdle = false
    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ block: @escaping (Notification) -> Void) {
        workspaceTokens.append(center.addObserver(forName: name, object: nil, queue: .main, using: block))
    }
    private func applicationEvent(_ event: String, app: NSRunningApplication, stamp: Stamp = .now()) {
        guard inactiveReason == nil, app.processIdentifier > 0 else { return }
        var fields: [String: Any] = ["event": event, "source": "nsworkspace_notification", "pid": app.processIdentifier]
        fields["app"] = app.localizedName
        fields["bundle_id"] = app.bundleIdentifier
        fields["app_path"] = app.bundleURL?.path
        if let json = TelemetryJSON.encode(fields) {
            writer.submit(Record(stamp: stamp, kind: .lifecycle, pid: app.processIdentifier, payload: json))
        }
    }
    private func activation(_ app: NSRunningApplication, stamp: Stamp) {
        updateKeyboardGate()
        if inactiveReason != nil { refresh(); return }
        applicationEvent("app_activate", app: app, stamp: stamp)
        isIdle = inputIsIdle
        // App activation gets its own immediate observation; AX metadata arrives separately.
        var context = base(app)
        context.accessibility = "pending"
        emit(context, stamp: stamp)
        // Only query the app still in front; never attribute a later window to an earlier switch.
        refresh()
    }
    private func base(_ app: NSRunningApplication) -> WindowContext {
        var context = WindowContext(state: isIdle ? "idle" : "active")
        context.app = app.localizedName.map { String(decoding: $0.utf8.prefix(1024), as: UTF8.self) }
        context.bundleID = app.bundleIdentifier.map { String(decoding: $0.utf8.prefix(1024), as: UTF8.self) }
        context.appPath = app.bundleURL?.path.mapUTF8Prefix(4096)
        context.pid = app.processIdentifier
        return context
    }
    private func emit(_ context: WindowContext, stamp: Stamp = .now()) {
        let clean = context.normalizedForFilter()
        var candidate = filter
        guard candidate.changed(clean), let json = try? clean.json() else { return }
        if writer.submit(Record(stamp: stamp, kind: .context, pid: clean.pid, payload: json)) {
            filter = candidate; latestContext = clean
            onContext?(clean)
        }
    }
    func refresh() {
        pendingRefresh?.cancel(); pendingRefresh = nil
        pendingTitleRefresh?.cancel(); pendingTitleRefresh = nil
        syncSecureInput()
        updateKeyboardGate()
        if let reason = inactiveReason {
            detach(); emit(WindowContext(state: reason, accessibility: "not_queried")); return
        }
        guard let app = NSWorkspace.shared.frontmostApplication else {
            detach(); emit(WindowContext(state: "no_frontmost_app", accessibility: "not_queried")); return
        }
        isIdle = inputIsIdle
        var context = base(app)
        guard AXIsProcessTrusted() else {
            detach(); context.accessibility = "permission_denied"; emit(context); return
        }
        if currentPID != app.processIdentifier || observer == nil { attach(app.processIdentifier) }
        guard let appElement else { context.accessibility = "unavailable"; emit(context); return }
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &value)
        if result == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() {
            let focused = unsafeBitCast(value, to: AXUIElement.self)
            if window == nil || !CFEqual(window!, focused) { observeWindow(focused) }
            context.windowToken = windowToken
            let names = [
                kAXTitleAttribute,
                kAXDocumentAttribute,
                kAXRoleAttribute,
                kAXSubroleAttribute,
                kAXPositionAttribute,
                kAXSizeAttribute,
                "AXFullScreen",
            ]
            var values: CFArray?
            let readResult = AXUIElementCopyMultipleAttributeValues(focused, names as CFArray, [], &values)
            if readResult == .success, let values = values as? [Any], values.count == names.count {
                func string(_ index: Int) -> String? { (values[index] as? String)?.mapUTF8Prefix(4096) }
                let rawTitle = string(0)
                if WindowContext.isTransientProbeTitle(rawTitle) {
                    // Never record transient Ghostty stop-hook probe titles into contexts; keep prior title if same window.
                    if let prev = latestContext,
                       prev.pid == app.processIdentifier,
                       prev.windowToken == windowToken,
                       !WindowContext.isTransientProbeTitle(prev.title) {
                        context.title = prev.title
                    } else {
                        context.title = nil
                    }
                } else {
                    context.title = rawTitle
                }
                context.document = string(1)
                context.role = string(2); context.subrole = string(3)
                let axFS = values[6] as? Bool
                if let geom = resolveWindowDisplayAndGeometry(positionValue: values[4], sizeValue: values[5], axFullScreen: axFS) {
                    context.displayID = geom.display.id
                    context.displayBuiltin = geom.display.builtin
                    context.windowFullscreen = geom.fullscreen
                    context.windowSizeBucket = geom.bucket
                    context.windowWidthPx = geom.widthPx
                    context.windowHeightPx = geom.heightPx
                    let winKey = "\(app.processIdentifier):\(windowToken)"
                    // If AXFullScreen toggled on the same window, suppress macOS fullscreen zoom animation.
                    if let prev = latestContext,
                       prev.pid == app.processIdentifier,
                       prev.windowToken == windowToken,
                       prev.windowFullscreen != nil,
                       prev.windowFullscreen != geom.fullscreen {
                        suppressGeometryUntil = ProcessInfo.processInfo.systemUptime + 0.6
                        pendingGeometrySettle?.cancel(); pendingGeometrySettle = nil
                        pendingGeometryThrottle?.cancel(); pendingGeometryThrottle = nil
                        windowGesture.reset(); activeGestureMeta = nil
                    }
                    // Never clobber baseline frame while a live drag/snap settle is in progress.
                    if pendingGeometrySettle == nil {
                        lastWindowFrame = (key: winKey, frame: geom.frame)
                    } else if let prev = latestContext,
                              prev.pid == app.processIdentifier,
                              prev.windowToken == windowToken {
                        // Avoid emitting intermediate mid-drag size/display buckets into the permanent contexts table.
                        context.displayID = prev.displayID
                        context.displayBuiltin = prev.displayBuiltin
                        context.windowFullscreen = prev.windowFullscreen
                        context.windowSizeBucket = prev.windowSizeBucket
                        context.windowWidthPx = prev.windowWidthPx
                        context.windowHeightPx = prev.windowHeightPx
                    }
                }
                context.accessibility = observerStatus
                if !WindowPolicy.isStandard(role: context.role, subrole: context.subrole) {
                    let mainTitle = mainWindowTitle(appElement, focused: focused)
                    context.mainWindowTitle = WindowContext.isTransientProbeTitle(mainTitle) ? nil : mainTitle
                }
            } else { context.accessibility = "metadata_error:\(readResult.rawValue)" }
        } else {
            unobserveWindow()
            context.accessibility = "focused_window_error:\(result.rawValue)"
        }
        // AX IPC may have yielded stale data during an application switch.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { scheduleRefresh(); return }
        // A failed or empty title read is re-read once, 500 ms later, without blocking this loop.
        let retryKey = "\(app.processIdentifier):\(context.windowToken.map(String.init) ?? "none")"
        if titleRetryGate.shouldRetry(title: context.title, key: retryKey) { scheduleTitleRetry() }
        else if context.title?.isEmpty == false { titleRetry?.cancel(); titleRetry = nil }
        emit(context)
    }
    private func scheduleTitleRetry() {
        titleRetry?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.titleRetry = nil; self?.refresh() }
        titleRetry = item
        DispatchQueue.main.asyncAfter(deadline: .now() + WindowPolicy.titleRetryDelay, execute: item)
    }
    /// Title of the app's main window when it differs from the (non-standard) focused window.
    private func mainWindowTitle(_ appElement: AXUIElement, focused: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXMainWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let main = unsafeBitCast(value, to: AXUIElement.self)
        guard !CFEqual(main, focused) else { return nil }
        var title: CFTypeRef?
        guard AXUIElementCopyAttributeValue(main, kAXTitleAttribute as CFString, &title) == .success else { return nil }
        return (title as? String)?.mapUTF8Prefix(4096)
    }
    private func scheduleRefresh() {
        guard pendingRefresh == nil else { return }
        let item = DispatchWorkItem { [weak self] in self?.refresh() }
        pendingRefresh = item
        // Coalesce AX storms, but never delay NSWorkspace activation records.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.075, execute: item)
    }
    /// Immediate next-turn refresh for explicit focused/main window switches (`⌘~`, clicking another window)
    /// so Focus HUD display-following reacts instantaneously instead of waiting 75 ms.
    private func scheduleImmediateRefresh() {
        pendingRefresh?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.pendingRefresh = nil
            self?.refresh()
        }
        pendingRefresh = item
        DispatchQueue.main.async(execute: item)
    }
    /// Coalesces rapid title animations (e.g., 10 Hz terminal spinners or oscillating browser memory alerts)
    /// while still capturing genuine title/tab transitions promptly.
    private func scheduleTitleRefresh() {
        guard pendingTitleRefresh == nil else { return }
        let delay: TimeInterval = isIdle ? 2.0 : 0.25
        let item = DispatchWorkItem { [weak self] in
            self?.pendingTitleRefresh = nil
            self?.refresh()
        }
        pendingTitleRefresh = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
    private func attach(_ pid: pid_t) {
        detach(); currentPID = pid
        let element = AXUIElementCreateApplication(pid); appElement = element
        let callback: AXObserverCallback = { obs, elem, notification, pointer in
            guard let pointer else { return }
            let tracker = Unmanaged<WindowTracker>.fromOpaque(pointer).takeUnretainedValue()
            let name = notification as String
            if name == kAXTitleChangedNotification {
                tracker.scheduleTitleRefresh()
            } else if name == kAXWindowMovedNotification {
                tracker.handleWindowGeometryNotification(observer: obs, element: elem, isResize: false)
            } else if name == kAXWindowResizedNotification {
                tracker.handleWindowGeometryNotification(observer: obs, element: elem, isResize: true)
            } else if name == kAXFocusedWindowChangedNotification || name == kAXMainWindowChangedNotification {
                tracker.scheduleImmediateRefresh()
            } else {
                tracker.scheduleRefresh()
            }
        }
        var newObserver: AXObserver?
        let result = AXObserverCreate(pid, callback, &newObserver)
        guard result == .success, let newObserver else { observerStatus = "observer_error:\(result.rawValue)"; return }
        observer = newObserver
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(newObserver), .commonModes)
        observerStatus = "observed"
        for name in [kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification, kAXWindowCreatedNotification] {
            let status = AXObserverAddNotification(newObserver, element, name as CFString, Unmanaged.passUnretained(self).toOpaque())
            if status != .success && status != .notificationAlreadyRegistered { observerStatus = "partial_notifications:\(status.rawValue)" }
        }
    }
    /// Captures move/resize drag trajectory at <= 25 Hz (position+size only, no `contexts` bloat),
    /// verifying observer & element identity so late notifications from prior windows are never misattributed.
    /// Checks `AXFullScreen` BEFORE committing so fullscreen zoom animations are never logged as user drags.
    private func handleWindowGeometryNotification(observer obs: AXObserver, element: AXUIElement, isResize: Bool) {
        guard inactiveReason == nil else { return }
        guard let currentObs = self.observer, CFEqual(obs, currentObs),
              let currentWin = self.window, CFEqual(element, currentWin) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= suppressGeometryUntil else { return }
        let expectedPID = currentPID
        let expectedToken = windowToken
        pendingGeometryIsResize = pendingGeometryIsResize || isResize
        if now - lastGeometrySampleAt >= geometryThrottleInterval {
            pendingGeometryThrottle?.cancel(); pendingGeometryThrottle = nil
            sampleWindowGestureFrame(isResize: pendingGeometryIsResize)
        } else if pendingGeometryThrottle == nil {
            let delay = max(0.01, geometryThrottleInterval - (now - lastGeometrySampleAt))
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.currentPID == expectedPID, self.windowToken == expectedToken else { return }
                self.pendingGeometryThrottle = nil
                self.sampleWindowGestureFrame(isResize: self.pendingGeometryIsResize)
            }
            pendingGeometryThrottle = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }

        pendingGeometrySettle?.cancel()
        let settle = DispatchWorkItem { [weak self] in
            guard let self, self.currentPID == expectedPID, self.windowToken == expectedToken else { return }
            self.pendingGeometrySettle = nil
            self.pendingGeometryThrottle?.cancel(); self.pendingGeometryThrottle = nil
            // Check AXFullScreen BEFORE committing so macOS fullscreen zoom animations are suppressed cleanly.
            if self.didObservedWindowToggleFullScreen() {
                self.suppressGeometryUntil = ProcessInfo.processInfo.systemUptime + 0.6
                self.windowGesture.reset()
                self.activeGestureMeta = nil
                self.pendingGeometryIsResize = false
                self.geometryThrottleInterval = 0.04
                self.refresh()
                return
            }
            self.sampleWindowGestureFrame(isResize: self.pendingGeometryIsResize)
            self.finalizeWindowGesture()
            self.refresh()
        }
        pendingGeometrySettle = settle
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: settle)
    }

    private func didObservedWindowToggleFullScreen() -> Bool {
        guard let window, let pid = currentPID,
              let prev = latestContext,
              prev.pid == pid,
              prev.windowToken == windowToken,
              let prevFS = prev.windowFullscreen else { return false }
        var fsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &fsRef) == .success,
              let currentFS = fsRef as? Bool else { return false }
        return currentFS != prevFS
    }

    private func sampleWindowGestureFrame(isResize: Bool) {
        guard inactiveReason == nil, let window, let pid = currentPID else { return }
        let startUptime = ProcessInfo.processInfo.systemUptime
        lastGeometrySampleAt = startUptime
        let names = [kAXPositionAttribute, kAXSizeAttribute]
        var values: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(window, names as CFArray, [], &values)
        let elapsed = ProcessInfo.processInfo.systemUptime - startUptime
        // Dynamically back off to 10 Hz for this drag if an unresponsive app slows AX IPC > 15 ms.
        if elapsed > 0.015 {
            geometryThrottleInterval = 0.10
        }
        guard status == .success,
              let values = values as? [Any], values.count == 2,
              let frame = extractWindowFrame(positionValue: values[0], sizeValue: values[1]) else {
            return
        }
        let winKey = "\(pid):\(windowToken)"
        if activeGestureMeta == nil || activeGestureMeta?.pid != pid || activeGestureMeta?.windowToken != windowToken {
            let matchingContext = (latestContext?.pid == pid) ? latestContext : nil
            let runningApp = NSRunningApplication(processIdentifier: pid)
            activeGestureMeta = (
                pid: pid,
                app: matchingContext?.app ?? runningApp?.localizedName,
                bundleID: matchingContext?.bundleID ?? runningApp?.bundleIdentifier,
                windowToken: windowToken
            )
        }
        let baseline = (lastWindowFrame?.key == winKey) ? lastWindowFrame?.frame : nil
        windowGesture.record(
            windowKey: winKey,
            epochMS: Stamp.now().epochMS,
            frame: frame,
            baseline: baseline,
            isResize: isResize
        )
        lastWindowFrame = (key: winKey, frame: frame)
        if !isResize, let did = frame.displayID, did != lastDraggedDisplayID {
            lastDraggedDisplayID = did
            onFocusedDisplayChange?(did)
        }
    }

    private func finalizeWindowGesture() {
        pendingGeometryIsResize = false
        geometryThrottleInterval = 0.04
        let meta = activeGestureMeta
        activeGestureMeta = nil
        guard var summary = windowGesture.finish() else { return }
        let stamp = Stamp.now()
        // Never borrow app/bundle metadata from a different newly focused app when meta fields are nil.
        if let meta {
            if let app = meta.app { summary["app"] = app }
            if let bid = meta.bundleID { summary["bundle_id"] = bid }
            summary["window_token"] = meta.windowToken
            if let payload = TelemetryJSON.encode(["window_gesture": summary, "observed_epoch_ms": stamp.epochMS]) {
                writer.submit(Record(stamp: stamp, kind: .metadata, pid: meta.pid, payload: payload))
            }
        } else {
            summary["window_token"] = windowToken
            if let payload = TelemetryJSON.encode(["window_gesture": summary, "observed_epoch_ms": stamp.epochMS]) {
                writer.submit(Record(stamp: stamp, kind: .metadata, pid: currentPID, payload: payload))
            }
        }
    }

    private func refreshCachedDisplays() {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(32, &ids, &count) == .success, count > 0 else {
            displayCacheDirty = true
            return
        }
        let mainID = CGMainDisplayID()
        cachedDisplays = ids.prefix(Int(count)).map { id in
            let b = CGDisplayBounds(id)
            return DisplayDescriptor(
                id: id,
                name: "",
                builtin: CGDisplayIsBuiltin(id) != 0,
                main: id == mainID,
                x: Int(b.minX.rounded()),
                y: Int(b.minY.rounded()),
                width: Int(b.width.rounded()),
                height: Int(b.height.rounded())
            )
        }
        displayCacheDirty = false
    }

    private func extractWindowFrame(
        positionValue: Any,
        sizeValue: Any
    ) -> WindowGestureTracker.Frame? {
        let posRef = positionValue as AnyObject
        let sizeRef = sizeValue as AnyObject
        guard CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        let posAX = unsafeBitCast(posRef, to: AXValue.self)
        let sizeAX = unsafeBitCast(sizeRef, to: AXValue.self)
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posAX, .cgPoint, &origin),
              AXValueGetValue(sizeAX, .cgSize, &size),
              origin.x.isFinite, origin.y.isFinite,
              size.width.isFinite, size.height.isFinite else { return nil }
        let displayID = resolveDisplay(origin: origin, size: size)?.id
        return WindowGestureTracker.Frame(
            x: Double(origin.x),
            y: Double(origin.y),
            width: Double(size.width),
            height: Double(size.height),
            displayID: displayID
        )
    }

    private func resolveDisplay(origin: CGPoint, size: CGSize) -> DisplayDescriptor? {
        if cachedDisplays.isEmpty || displayCacheDirty { refreshCachedDisplays() }
        return DisplayTopology.displayForWindow(
            x: Double(origin.x),
            y: Double(origin.y),
            width: Double(size.width),
            height: Double(size.height),
            displays: cachedDisplays
        )
    }

    private func resolveWindowDisplayAndGeometry(
        positionValue: Any,
        sizeValue: Any,
        axFullScreen: Bool?
    ) -> (display: DisplayDescriptor, frame: WindowGestureTracker.Frame, fullscreen: Bool, bucket: String, widthPx: Int, heightPx: Int)? {
        let posRef = positionValue as AnyObject
        let sizeRef = sizeValue as AnyObject
        guard CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        let posAX = unsafeBitCast(posRef, to: AXValue.self)
        let sizeAX = unsafeBitCast(sizeRef, to: AXValue.self)
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posAX, .cgPoint, &origin),
              AXValueGetValue(sizeAX, .cgSize, &size),
              origin.x.isFinite, origin.y.isFinite,
              size.width.isFinite, size.height.isFinite else { return nil }
        guard let display = resolveDisplay(origin: origin, size: size) else { return nil }
        let cls = SystemTelemetry.classifyWindowSize(
            windowWidth: Double(size.width),
            windowHeight: Double(size.height),
            displayWidth: Double(display.width),
            displayHeight: Double(display.height),
            axFullScreen: axFullScreen,
            windowX: Double(origin.x),
            windowY: Double(origin.y),
            displayX: Double(display.x),
            displayY: Double(display.y)
        )
        let frame = WindowGestureTracker.Frame(
            x: Double(origin.x),
            y: Double(origin.y),
            width: Double(size.width),
            height: Double(size.height),
            displayID: display.id
        )
        return (display: display, frame: frame, fullscreen: cls.fullscreen, bucket: cls.bucket, widthPx: cls.widthPx, heightPx: cls.heightPx)
    }

    private let windowNotifications = [kAXTitleChangedNotification, kAXValueChangedNotification,
        kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification]
    /// Best-effort notifications that should not downgrade `observerStatus` if an app declines them.
    private let optionalWindowNotifications = [kAXWindowMovedNotification, kAXWindowResizedNotification]
    private func stableWindowToken(pid: pid_t, element: AXUIElement) -> Int {
        if let index = knownWindows.firstIndex(where: { $0.pid == pid && CFEqual($0.element, element) }) {
            let entry = knownWindows.remove(at: index)
            knownWindows.append(entry)
            return entry.token
        }
        nextWindowToken += 1
        let token = nextWindowToken
        knownWindows.append((pid: pid, element: element, token: token))
        if knownWindows.count > 128 { knownWindows.removeFirst(knownWindows.count - 128) }
        return token
    }
    private func observeWindow(_ element: AXUIElement) {
        unobserveWindow(); window = element
        if let pid = currentPID {
            windowToken = stableWindowToken(pid: pid, element: element)
        } else {
            nextWindowToken += 1; windowToken = nextWindowToken
        }
        guard let observer else { return }
        for name in windowNotifications {
            let result = AXObserverAddNotification(observer, element, name as CFString, Unmanaged.passUnretained(self).toOpaque())
            if result != .success && result != .notificationAlreadyRegistered { observerStatus = "partial_notifications:\(result.rawValue)" }
        }
        for name in optionalWindowNotifications {
            _ = AXObserverAddNotification(observer, element, name as CFString, Unmanaged.passUnretained(self).toOpaque())
        }
    }
    private func unobserveWindow() {
        let hadPendingSample = pendingGeometryThrottle != nil
        pendingGeometrySettle?.cancel(); pendingGeometrySettle = nil
        pendingGeometryThrottle?.cancel(); pendingGeometryThrottle = nil
        if didObservedWindowToggleFullScreen() {
            // Do not commit macOS fullscreen zoom animation when focus changes or stops mid-zoom.
            windowGesture.reset(); activeGestureMeta = nil; pendingGeometryIsResize = false
        } else {
            if hadPendingSample {
                // Capture the final resting position/size before switching away so quick snaps aren't dropped.
                sampleWindowGestureFrame(isResize: pendingGeometryIsResize)
            }
            finalizeWindowGesture()
        }
        if let observer, let window {
            for name in windowNotifications + optionalWindowNotifications { AXObserverRemoveNotification(observer, window, name as CFString) }
        }
        window = nil
    }
    private func detach() {
        unobserveWindow()
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil; appElement = nil; currentPID = nil
    }
}

private extension String {
    func mapUTF8Prefix(_ count: Int) -> String { String(decoding: utf8.prefix(count), as: UTF8.self) }
}
