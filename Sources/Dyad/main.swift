import AppKit
import ApplicationServices
import DyadCore
import Darwin
import CoreLocation
import Carbon
import AudioDeviceBridge
import AVFoundation
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation, SettingsHost, OnboardingHost {
    /// nil while "Show menu bar icon" is off; the menu itself always exists (Settings mirrors it).
    private var item: NSStatusItem?
    private var statusMenu: NSMenu!
    private var statusTitle = "◉ Dyad" { didSet { item?.button?.title = statusTitle } }
    private var settings: SettingsWindowController!
    private var onboarding: OnboardingWindowController!
    private var onboardingItem: NSMenuItem!
    private var deviceName = ""
    private var deviceFolder: URL?
    private var summaryItem: NSMenuItem!
    private var accessibilityItem: NSMenuItem!
    private var inputMonitoringItem: NSMenuItem!
    private var fullDiskAccessItem: NSMenuItem!
    private var noiseItem: NSMenuItem!
    private var noiseStatus: NSMenuItem!
    private var microphoneItem: NSMenuItem!
    private var noise: AmbientNoiseCollector!
    private var displayEnvironment: DisplayEnvironmentCollector!
    private var cameraActivity: CameraActivitySnapshot!
    private var notificationBanners: NotificationBannerCollector!
    private var notificationItem: NSMenuItem!
    private var notificationStatus: NSMenuItem!
    private var locationItem: NSMenuItem!
    private var automationItems: [String: NSMenuItem] = [:]
    private var automationStates: [String: PermissionState] = [:]
    private var automationCheckBusy = false
    private var inertRows: Set<ObjectIdentifier> = []
    private let automationQueue = DispatchQueue(label: "Dyad.automation-status", qos: .userInitiated)
    private var status: NSMenuItem!
    private var keyStatus: NSMenuItem!
    private var pauseItem: NSMenuItem!
    private var keysItem: NSMenuItem!
    private var mouseItem: NSMenuItem!
    private var imuItem: NSMenuItem!
    private var imuStatus: NSMenuItem!
    private var motion: IMUCollector!
    private var writer: EventWriter!
    private var tracker: WindowTracker!
    private var keyboard: InputCapture!
    private var clickTargets: ClickTargetCollector!
    private var collectors: AuxiliaryCollectors!
    private var viewer: TimelineViewer!
    private let focusState = FocusStateTracker()
    private let workBookmarks = WorkBookmarkTracker()
    private let agentInbox = AgentInboxController()
    private var alfredCoach: AlfredCoach!
    private let quickTranslate = QuickTranslateOverlayController()
    private let leaderChordSheet = LeaderChordSheetController()
    private var leaderChords: LeaderChordController!
    private let portalHotkeys = GlobalPortalHotkeys()
    private var agentHookWatcher: AgentHookWatcher?
    private var alfredEventWatcher: AlfredEventWatcher?
    private var keysTypedInCurrentContext: Int = 0
    private var lastPasteInContextMS: Int64?
    private var lastTypingContextSignature: String = ""
    private var lastGhosttyIDProbeMS: Int64 = 0
    private var lastGhosttyFocusProbeMS: Int64 = 0
    private var ghosttyFocusGeneration: Int = 0
    private var cachedGhosttyTerminalID: String?
    private let portalJumpQueue = DispatchQueue(label: "Dyad.portal-jump", qos: .userInitiated)
    private var portalJumpGeneration: Int = 0
    private var debugObservers: [NSObjectProtocol] = []
    private let focusHUD = FocusHUDController()
    private let focusAlertEval = FocusAlertEvaluator()
    private let focusAlertUI = FocusAlertController()
    private var lastLoggedFocusBucket: Int64 = -1
    private var focusHUDItem: NSMenuItem!
    private var focusAlertsItem: NSMenuItem!
    private var workflowCoachItem: NSMenuItem!
    private var leaderChordsItem: NSMenuItem!
    private var focusHUDTimer: Timer?
    private var archives: ArchiveMaintenance?
    private var hotkeys: HotkeyController?
    private let locationManager = CLLocationManager()
    private var collectorStatus: NSMenuItem!
    private var signalSources: [DispatchSourceSignal] = []
    private var paused = false
    private var storageInterrupted = false
    private var resumeAfterStorageRecovery = false
    private var keysEnabled = false
    private var mouseEnabled = false
    private var lockFD: Int32 = -1
    private let directory = DyadPaths.dataDirectory()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // New installations record input by default; an explicit off preference stays off.
        UserDefaults.standard.register(defaults: [
            "recordKeys": true,
            "recordMouse": true,
            "recordIMU": true,
            "recordNotificationBanners": true,
            "showFocusHUD": true,
            "showFocusAlerts": true,
            "showWorkflowCoachTips": true,
            "enableLeaderChords": true,
        ])
        let mutedRaw = UserDefaults.standard.stringArray(forKey: "mutedCoachRules") ?? []
        let mutedSet = Set(mutedRaw.compactMap(CoachRuleID.init(rawValue:)))
        alfredCoach = AlfredCoach(
            enabled: UserDefaults.standard.bool(forKey: "showWorkflowCoachTips"),
            mutedRules: mutedSet
        )
        if let savedAdoption = UserDefaults.standard.data(forKey: "alfredCoachAdoptionStateV1"),
           let snapshot = try? JSONDecoder().decode(AlfredCoach.AdoptionSnapshot.self, from: savedAdoption) {
            alfredCoach.importAdoptionSnapshot(snapshot, nowMS: Stamp.now().epochMS)
        }
        // Backslash leader chords do not work uniformly across terminals & text fields, so keep them disabled
        // and use true global Carbon hotkeys (`⌘⇧6–0`) everywhere instead.
        leaderChords = LeaderChordController(enabled: false)
        NSApp.setActivationPolicy(.regular)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            lockFD = open(directory.appendingPathComponent("writer.lock").path, O_CREAT | O_RDWR, 0o600)
            guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
                throw StorageError("Dyad is already running, or its data folder cannot be locked.")
            }
            // Each Mac records into its own devices/<name>-<uuid8>/ folder so synced data never collides.
            let device = DeviceIdentity.current()
            let folder = try device.directory(in: directory)
            deviceName = device.name; deviceFolder = folder
            writer = try EventWriter(directory: folder, device: device)
            keyboard = InputCapture(writer: writer)
            motion = IMUCollector(writer: writer)
            let smcReader = FanSpeedReader()
            displayEnvironment = DisplayEnvironmentCollector(temperatureReader: smcReader)
            displayEnvironment.onSample = { [weak self] fields in
                guard let payload = TelemetryJSON.encode(fields) else { return }
                self?.writer.submit(Record(kind: .metadata, payload: payload))
            }
            let baseDir = self.directory
            displayEnvironment.onDisplayTopology = { displays in
                let layout = DisplayTopology.layoutFileFields(from: displays, capturedAtMS: Stamp.now().epochMS)
                let runtime = baseDir.appendingPathComponent("runtime", isDirectory: true)
                do {
                    try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
                    let file = runtime.appendingPathComponent("display-layout.json")
                    try JSONSerialization.data(withJSONObject: layout).write(to: file, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                } catch {}
            }
            cameraActivity = CameraActivitySnapshot()
            cameraActivity.onSample = { [weak self] fields in
                guard let payload = TelemetryJSON.encode(fields) else { return }
                self?.writer.submit(Record(kind: .metadata, payload: payload))
            }
            noise = AmbientNoiseCollector()
            noise.onSample = { [weak self] fields in
                guard let payload = TelemetryJSON.encode(fields) else { return }
                self?.writer.submit(Record(kind: .metadata, payload: payload))
            }
            noise.onStatus = { [weak self] text in DispatchQueue.main.async { self?.noiseStatus?.title = text } }
            notificationBanners = NotificationBannerCollector()
            notificationBanners.onSample = { [weak self] fields in
                guard let payload = TelemetryJSON.encode(fields) else { return }
                self?.writer.submit(Record(kind: .metadata, payload: payload))
            }
            notificationBanners.onBannerSignal = { [weak self] appName, bundleID, desc in
                guard let self else { return }
                let nowMS = Stamp.now().epochMS
                self.workBookmarks.observeNotification(appName: appName, bundleID: bundleID, description: desc, nowMS: nowMS)
                self.agentInbox.ingestNotification(appName: appName, bundleID: bundleID, description: desc, nowMS: nowMS)
                self.keyboard.setWatchTypingForInbox(self.agentInbox.store.unrespondedCount > 0)
                if self.focusHUD.isVisible {
                    self.focusHUD.update(self.currentFocusSnapshot(nowMS: nowMS))
                }
            }
            notificationBanners.onStatus = { [weak self] text in
                DispatchQueue.main.async { self?.notificationStatus?.title = "Notification banners: " + text }
            }
            agentInbox.configurePersistence(appSupportDirectory: directory, nowMS: Stamp.now().epochMS)
            keyboard.setWatchTypingForInbox(agentInbox.store.unrespondedCount > 0)
            let hookWatcher = AgentHookWatcher(appSupportDirectory: directory)
            hookWatcher.onEvent = { [weak self] event in
                guard let self else { return }
                let nowMS = Stamp.now().epochMS
                if event.isWorkingSignal {
                    let cleared = self.agentInbox.markWorking(event: event, nowMS: nowMS)
                    self.workBookmarks.observeAgentWorking(event)
                    self.keyboard.setWatchTypingForInbox(self.agentInbox.store.unrespondedCount > 0)
                    if let first = cleared.first {
                        let fields = AgentInboxStore.telemetryFields(
                            action: "auto_clear_working_hook",
                            turn: first,
                            remainingCount: self.agentInbox.store.unrespondedCount
                        )
                        if let payload = TelemetryJSON.encode(fields) {
                            self.writer.submit(Record(kind: .metadata, payload: payload))
                        }
                    }
                    if self.focusHUD.isVisible {
                        self.focusHUD.update(self.currentFocusSnapshot(nowMS: nowMS))
                    }
                    return
                }
                var agentPayload: [String: Any] = [
                    "agent": event.agent,
                    "host_app": event.hostApp,
                    "host_bundle_id": event.hostBundleID ?? "",
                    "project": event.project,
                    "cwd": event.cwd,
                    "session_id": event.sessionID,
                    "reason": event.reason,
                    "ts_ms": event.tsMS,
                    "has_context": (event.priorContext?.isEmpty == false),
                    "has_answer": (event.lastAnswer?.isEmpty == false),
                    "has_tmux": (event.tmuxPane?.isEmpty == false),
                ]
                if let tty = event.tty, !tty.isEmpty { agentPayload["tty"] = tty }
                if let pid = event.pid { agentPayload["pid"] = pid }
                if let winTitle = event.windowTitle, !winTitle.isEmpty { agentPayload["window_title"] = winTitle }
                let fields: [String: Any] = ["agent_stop": agentPayload]
                if let payload = TelemetryJSON.encode(fields) {
                    self.writer.submit(Record(kind: .metadata, payload: payload))
                }
                self.agentInbox.ingest(event: event, nowMS: nowMS)
                self.keyboard.setWatchTypingForInbox(self.agentInbox.store.unrespondedCount > 0)
                self.workBookmarks.observeAgentStop(event, nowMS: nowMS)
                if self.focusHUD.isVisible {
                    self.focusHUD.update(self.currentFocusSnapshot(nowMS: nowMS))
                }
            }
            hookWatcher.start()
            agentHookWatcher = hookWatcher
            agentInbox.onTelemetry = { [weak self] action, turn, delivery, remaining in
                guard let self else { return }
                if action.hasPrefix("jump") {
                    self.alfredCoach.observeProgrammaticJump(nowMS: Stamp.now().epochMS)
                }
                let fields = AgentInboxStore.telemetryFields(
                    action: action,
                    turn: turn,
                    delivery: delivery,
                    remainingCount: remaining
                )
                if let payload = TelemetryJSON.encode(fields) {
                    self.writer.submit(Record(kind: .metadata, payload: payload))
                }
                self.keyboard.setWatchTypingForInbox(remaining > 0)
            }
            agentInbox.onTurnsChanged = { [weak self] turns in
                guard let self else { return }
                self.focusHUD.updateWaitingTurns(turns)
                self.refreshFocusedAgentHighlight(probeGhostty: !turns.isEmpty)
            }
            agentInbox.onFocusedTurnChanged = { [weak self] focusedID in
                self?.focusHUD.updateFocusedWaitingTurnID(focusedID)
            }
            let alfredWatcher = AlfredEventWatcher(appSupportDirectory: directory)
            alfredWatcher.onEvent = { [weak self] event in
                guard let self else { return }
                self.alfredCoach.observeWorkflowUse(workflow: event.workflow, nowMS: event.tsMS)
                self.persistAlfredCoachAdoption(nowMS: event.tsMS)
                if let payload = TelemetryJSON.encode(event.telemetryFields()) {
                    let stamp = Stamp(epochMS: event.tsMS, continuousNS: Stamp.now().continuousNS)
                    self.writer.submit(Record(stamp: stamp, kind: .metadata, payload: payload))
                }
            }
            alfredWatcher.start()
            alfredEventWatcher = alfredWatcher
            tracker = WindowTracker(writer: writer, keyboard: keyboard)
            tracker.onIMUAllowed = { [weak self] allowed in self?.motion.setAllowed(allowed) }
            tracker.onEnvironmentAllowed = { [weak self] allowed in
                self?.noise.setAllowed(allowed); self?.displayEnvironment.setAllowed(allowed)
                self?.cameraActivity.setAllowed(allowed)
                self?.notificationBanners.setAllowed(allowed)
            }
            tracker.onCollectorsAllowed = { [weak self] allowed in
                self?.collectors?.setAllowed(allowed)
            }
            clickTargets = ClickTargetCollector(writer: writer, input: keyboard)
            keyboard.onButtonEvent = { [weak self] record in
                guard let self else { return }
                self.clickTargets.capture(record)
                // All agentInbox / tracker / NSWorkspace inspection MUST happen on main (never the event-tap thread!).
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.agentInbox.store.unrespondedCount > 0 else { return }
                    let ctx = self.tracker.latestContext
                    let app = ctx?.app ?? NSWorkspace.shared.frontmostApplication?.localizedName
                    let bid = ctx?.bundleID ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                    if (bid?.lowercased() == "com.mitchellh.ghostty") || (app?.lowercased() == "ghostty") {
                        self.ghosttyFocusGeneration += 1
                        self.keysTypedInCurrentContext = 0
                        self.lastPasteInContextMS = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                            self?.refreshFocusedAgentHighlight(probeGhostty: true)
                        }
                    }
                }
            }
            keyboard.onClipboardShortcut = { [weak self] isCopy, epochMS in
                guard let self else { return }
                if !isCopy && !self.isFloatingLauncherOrOverlayActive() {
                    self.lastPasteInContextMS = epochMS
                }
                let ctx = self.tracker.latestContext
                let app = ctx?.app ?? NSWorkspace.shared.frontmostApplication?.localizedName
                let bid = ctx?.bundleID ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                if let tip = self.alfredCoach.observeClipboardShortcut(
                    isCopy: isCopy,
                    app: app,
                    bundleID: bid,
                    nowMS: epochMS,
                    focusAlertSuppressed: self.isCoachSuppressed(nowMS: epochMS)
                ) {
                    self.presentCoachTip(tip)
                }
            }
            keyboard.onBrowserNavShortcut = { [weak self] epochMS in
                guard let self else { return }
                let ctx = self.tracker.latestContext
                let app = ctx?.app ?? NSWorkspace.shared.frontmostApplication?.localizedName
                let bid = ctx?.bundleID ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                self.alfredCoach.observeBrowserNavShortcut(app: app, bundleID: bid, nowMS: epochMS)
            }
            keyboard.onBrowserCycleShortcut = { [weak self] epochMS in
                guard let self else { return }
                let ctx = self.tracker.latestContext
                let app = ctx?.app ?? NSWorkspace.shared.frontmostApplication?.localizedName
                let bid = ctx?.bundleID ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                self.alfredCoach.observeBrowserCycleShortcut(app: app, bundleID: bid, nowMS: epochMS)
            }
            keyboard.onBrowserClick = { [weak self] epochMS in
                guard let self else { return }
                let ctx = self.tracker.latestContext
                let app = ctx?.app ?? NSWorkspace.shared.frontmostApplication?.localizedName
                let bid = ctx?.bundleID ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                self.alfredCoach.observeBrowserClick(app: app, bundleID: bid, nowMS: epochMS)
            }
            keyboard.onInboxTypingKey = { [weak self] keyCode, epochMS in
                guard let self, self.agentInbox.store.unrespondedCount > 0 else { return }
                // Non-activating floating launchers (Alfred, Spotlight, Raycast) keep the underlying
                // Ghostty/ChatGPT window as `frontmostApplication` while capturing all typing!
                if self.isFloatingLauncherOrOverlayActive() {
                    self.keysTypedInCurrentContext = 0
                    self.lastPasteInContextMS = nil
                    return
                }
                self.keysTypedInCurrentContext += 1
                // Paste-only (`⌘V`) or Wispr Flow paste-dictation followed by Return/Enter within 15s
                // counts as a complete reply submission so web/desktop notification pills clear cleanly.
                let isReturnOrEnter = (keyCode == 36 || keyCode == 76)
                if isReturnOrEnter,
                   let pasteMS = self.lastPasteInContextMS,
                   epochMS >= pasteMS,
                   (epochMS - pasteMS) <= 15_000 {
                    self.keysTypedInCurrentContext = max(self.keysTypedInCurrentContext, AgentInboxStore.autoClearKeyThreshold)
                }
                if self.keysTypedInCurrentContext >= AgentInboxStore.autoClearKeyThreshold {
                    let ctx = self.tracker.latestContext
                    let app = ctx?.app ?? NSWorkspace.shared.frontmostApplication?.localizedName
                    let bid = ctx?.bundleID ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                    let isGhostty = (bid?.lowercased() == "com.mitchellh.ghostty") || (app?.lowercased() == "ghostty")
                    let hasGhosttyTurn = self.agentInbox.store.turns.contains {
                        $0.hostBundleID?.lowercased() == "com.mitchellh.ghostty" || $0.hostApp.lowercased() == "ghostty"
                    }
                    if isGhostty && hasGhosttyTurn {
                        // Never fall through to the non-Ghostty branch when throttled — otherwise
                        // keystroke #4 would clear without an exact Ghostty split-pane terminal ID!
                        guard (epochMS - self.lastGhosttyIDProbeMS) >= 1200 else { return }
                        self.lastGhosttyIDProbeMS = epochMS
                        let typedCount = self.keysTypedInCurrentContext
                        let titleSnap = ctx?.title
                        let urlSnap = ctx?.document
                        let expectedGen = self.ghosttyFocusGeneration
                        self.agentInbox.queryFocusedGhosttyTerminalID { [weak self] tid in
                            guard let self else { return }
                            // Reject stale or failed probes so typing in pane A can NEVER clear pane B!
                            guard self.ghosttyFocusGeneration == expectedGen else { return }
                            guard let tid, !tid.isEmpty else { return }
                            guard !self.isFloatingLauncherOrOverlayActive() else {
                                self.keysTypedInCurrentContext = 0
                                self.lastPasteInContextMS = nil
                                return
                            }
                            let liveFrontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased()
                            guard liveFrontBundle == "com.mitchellh.ghostty" else { return }
                            self.cachedGhosttyTerminalID = tid
                            let clearedCount = self.agentInbox.autoClearOnUserActivity(
                                app: app,
                                bundleID: bid,
                                windowTitle: titleSnap,
                                keysTyped: typedCount,
                                nowMS: epochMS,
                                url: urlSnap,
                                activeGhosttyTerminalID: tid
                            )
                            if clearedCount > 0 {
                                self.keysTypedInCurrentContext = 0
                                self.lastPasteInContextMS = nil
                            }
                            self.keyboard.setWatchTypingForInbox(self.agentInbox.store.unrespondedCount > 0)
                            self.refreshFocusedAgentHighlight(probeGhostty: false)
                        }
                    } else {
                        let clearedCount = self.agentInbox.autoClearOnUserActivity(
                            app: app,
                            bundleID: bid,
                            windowTitle: ctx?.title,
                            keysTyped: self.keysTypedInCurrentContext,
                            nowMS: epochMS,
                            url: ctx?.document
                        )
                        if clearedCount > 0 {
                            self.keysTypedInCurrentContext = 0
                            self.lastPasteInContextMS = nil
                        }
                        self.keyboard.setWatchTypingForInbox(self.agentInbox.store.unrespondedCount > 0)
                    }
                }
            }
            portalHotkeys.onTrigger = { [weak self] binding in
                guard let self else { return }
                let nowMS = Stamp.now().epochMS
                self.recordPortalHotkeyUse(binding: binding, nowMS: nowMS)
                self.alfredCoach.observeWorkflowUse(workflow: AlfredCoach.portalAdoptionKey(forURL: binding.portal.url), nowMS: nowMS)
                self.persistAlfredCoachAdoption(nowMS: nowMS)
                self.alfredCoach.observeProgrammaticJump(nowMS: nowMS)
                if let bundleID = binding.appBundleID {
                    self.jumpToNativeApp(bundleID: bundleID, appPath: binding.appPath)
                } else {
                    self.jumpToChromePortal(binding.portal)
                }
            }
            portalHotkeys.setEnabled(UserDefaults.standard.bool(forKey: "enableLeaderChords"))
            tracker.onContext = { [weak self] context in
                guard let self else { return }
                self.clickTargets.setContext(context)
                self.collectors?.contextChanged(context)
                let ctxSig = "\(context.bundleID ?? "")|\(context.app ?? "")|\(context.windowToken ?? -1)|\(WindowContext.strippingLeadingBrailleSpinner(context.title) ?? "")"
                if ctxSig != self.lastTypingContextSignature {
                    self.lastTypingContextSignature = ctxSig
                    self.keysTypedInCurrentContext = 0
                    self.lastPasteInContextMS = nil
                    self.ghosttyFocusGeneration += 1
                }
                let nowMS = Stamp.now().epochMS
                if context.state == "active" {
                    self.agentInbox.autoClearOnFocus(
                        app: context.app,
                        bundleID: context.bundleID,
                        url: context.document,
                        windowTitle: context.title,
                        nowMS: nowMS
                    )
                    self.keyboard.setWatchTypingForInbox(self.agentInbox.store.unrespondedCount > 0)
                }
                self.refreshFocusedAgentHighlight(probeGhostty: true)
                let idleS = self.tracker.secondsSinceLastInput
                if !self.tracker.collectorsAllowed || self.tracker.isIdle || idleS >= FocusStateTracker.idleThresholdSeconds {
                    self.focusState.updatePresence(secondsSinceLastInput: idleS, collectorsAllowed: self.tracker.collectorsAllowed && !self.tracker.isIdle, nowMS: nowMS, activeContext: nil)
                } else {
                    self.focusState.observe(context: context, epochMS: nowMS)
                    self.focusState.updatePresence(secondsSinceLastInput: idleS, collectorsAllowed: true, nowMS: nowMS, activeContext: context)
                    let act = self.tracker.recentInputActivity
                    self.workBookmarks.observeContext(app: context.app, bundleID: context.bundleID, url: context.document, title: context.title, keysLast30s: act.keysLast30s, nowMS: nowMS, role: context.role)
                    if let tip = self.alfredCoach.observeContext(
                        app: context.app,
                        bundleID: context.bundleID,
                        url: context.document,
                        title: context.title,
                        nowMS: nowMS,
                        focusAlertSuppressed: self.isCoachSuppressed(nowMS: nowMS)
                    ) {
                        self.presentCoachTip(tip)
                    }
                }
                if self.focusHUD.isVisible {
                    self.focusHUD.observeActiveContext(context)
                    self.focusHUD.update(self.currentFocusSnapshot(nowMS: nowMS))
                }
            }
            tracker.onFocusedDisplayChange = { [weak self] displayID in
                guard let self, self.focusHUD.isVisible else { return }
                self.focusHUD.observeFocusedWindowDisplay(displayID)
            }
            collectors = AuxiliaryCollectors(writer: writer, tracker: tracker, deviceDirectory: folder, device: device, fanSpeed: smcReader)
            collectors.onURLObserved = { [weak self] url, app, bundleID, title, epochMS in
                guard let self else { return }
                self.agentInbox.autoClearOnFocus(app: app, bundleID: bundleID, url: url, windowTitle: title, nowMS: epochMS)
                self.keyboard.setWatchTypingForInbox(self.agentInbox.store.unrespondedCount > 0)
                if self.agentInbox.store.unrespondedCount > 0 {
                    self.agentInbox.refreshFocusedTurn(app: app, bundleID: bundleID, windowTitle: title, url: url, activeGhosttyTerminalID: nil)
                }
                let idleS = self.tracker.secondsSinceLastInput
                if !self.tracker.collectorsAllowed || self.tracker.isIdle || idleS >= FocusStateTracker.idleThresholdSeconds {
                    self.focusState.updatePresence(secondsSinceLastInput: idleS, collectorsAllowed: self.tracker.collectorsAllowed && !self.tracker.isIdle, nowMS: epochMS, activeContext: nil)
                } else {
                    self.focusState.observeBrowserURL(url, app: app, bundleID: bundleID, title: title, epochMS: epochMS)
                    let act = self.tracker.recentInputActivity
                    self.workBookmarks.observeContext(app: app, bundleID: bundleID, url: url, title: title, keysLast30s: act.keysLast30s, nowMS: epochMS)
                    let focusedWindowMissing = self.tracker.latestContext?.accessibility.hasPrefix("focused_window_error") == true
                    if !focusedWindowMissing,
                       let tip = self.alfredCoach.observeContext(
                        app: app,
                        bundleID: bundleID,
                        url: url,
                        title: title,
                        nowMS: epochMS,
                        focusAlertSuppressed: self.isCoachSuppressed(nowMS: epochMS)
                    ) {
                        self.presentCoachTip(tip)
                    }
                }
                if self.focusHUD.isVisible {
                    self.focusHUD.update(self.currentFocusSnapshot(nowMS: epochMS))
                }
            }
            viewer = TimelineViewer(directory: directory)
            archives = ArchiveMaintenance(directory: folder, deviceUUID: device.uuid)
            archives?.start()
            hotkeys = HotkeyController(directory: directory)
            hotkeys?.start()
            setupMenu()
            setupMainMenu()
            agentInbox.installStatusItem()
            installDebugNotificationHooks()
            DispatchQueue.global(qos: .utility).async {
                let bundledHook = Bundle.main.url(forResource: "dyad-agent-stop-hook", withExtension: nil)
                _ = StopHookInstaller.syncIfNeeded(bundledHook: bundledHook)
            }
            settings = SettingsWindowController(host: self)
            onboarding = OnboardingWindowController(host: self)
            viewer.onOpenSettings = { [weak self] in self?.showSettings() }
            // Ignore SIGPIPE so a broken helper pipe throws into Swift's catch block instead of terminating the recorder.
            signal(SIGPIPE, SIG_IGN)
            for number in [SIGTERM, SIGINT] {
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
                source.setEventHandler { NSApp.terminate(nil) }
                source.resume(); signalSources.append(source)
            }
            writer.onFailure = { [weak self] message in
                DispatchQueue.main.async { self?.storageFailed(message) }
            }
            writer.onRecovery = { [weak self] in
                DispatchQueue.main.async { self?.storageRecovered() }
            }
            tracker.onStatus = { [weak self] text in
                guard let self, !self.storageInterrupted else { return }
                self.notificationBanners.setAllowed(self.tracker.collectorsAllowed && self.writer.error == nil)
                self.status.title = text
                self.updateInputIndicator()
                if !self.tracker.collectorsAllowed || self.tracker.isIdle {
                    let nowMS = Stamp.now().epochMS
                    self.focusState.markInactive(epochMS: nowMS)
                    if self.focusHUD.isVisible {
                        self.focusHUD.update(self.currentFocusSnapshot(nowMS: nowMS))
                    }
                }
            }
            keyboard.onStatus = { [weak self] text in self?.keyStatus.title = text }
            keyboard.onUnavailable = { [weak self] in self?.keyboardUnavailable() }
            tracker.onInputUnavailable = { [weak self] in self?.keyboardUnavailable() }
            collectors.onHealth = { [weak self] text in self?.collectorStatus.title = text }
            viewer.onError = { [weak self] text in self?.status.title = text }
            motion.onStatus = { [weak self] text in self?.imuStatus.title = text }
            motion.start()
            motion.setEnabled(UserDefaults.standard.bool(forKey: "recordIMU"))
            noise.setEnabled(UserDefaults.standard.bool(forKey: "recordAmbientNoise"))
            notificationBanners.start()
            notificationBanners.setEnabled(UserDefaults.standard.bool(forKey: "recordNotificationBanners"))
            tracker.start()
            collectors.start()
            let startupMS = Stamp.now().epochMS
            _ = focusState.hydrate(fromDeviceDirectory: folder, nowMS: startupMS)
            focusState.updatePresence(
                secondsSinceLastInput: tracker.secondsSinceLastInput,
                collectorsAllowed: tracker.collectorsAllowed && !tracker.isIdle,
                nowMS: startupMS,
                activeContext: tracker.latestContext
            )
            focusHUD.onOpenBookmark = { [weak self] bm in
                guard let self else { return }
                self.alfredCoach.observeProgrammaticJump(nowMS: Stamp.now().epochMS)
                self.openWorkBookmark(bm, source: "focus_hud")
            }
            focusHUD.onJumpToWaitingTurn = { [weak self] turn in
                guard let self else { return }
                self.alfredCoach.observeProgrammaticJump(nowMS: Stamp.now().epochMS)
                self.agentInbox.setFocusedTurnID(turn.id)
                self.agentInbox.jumpToTurn(turn)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.refreshFocusedAgentHighlight(probeGhostty: true)
                }
            }
            focusHUD.onDismissWaitingTurn = { [weak self] turn in
                self?.agentInbox.dismissTurn(turn)
            }
            focusHUD.onChangeVectorWindow = { [weak self] _ in
                guard let self, self.focusHUD.isVisible else { return }
                self.focusHUD.update(self.currentFocusSnapshot(nowMS: Stamp.now().epochMS))
            }
            focusHUD.updateWaitingTurns(agentInbox.store.turns)
            if UserDefaults.standard.bool(forKey: "showFocusHUD") {
                focusHUD.show()
                focusHUD.update(currentFocusSnapshot(nowMS: startupMS))
            }
            focusAlertUI.avoidFrame = { [weak self] in
                self?.focusHUD.panelFrame
            }
            focusAlertUI.onOpenBookmark = { [weak self] bm, kind in
                guard let self else { return }
                let nowMS = Stamp.now().epochMS
                self.alfredCoach.observeProgrammaticJump(nowMS: nowMS)
                self.focusAlertEval.acknowledgeBackToWork(kind: kind, nowMS: nowMS)
                self.recordFocusAlert(action: "back_to_work", kind: kind, reason: "bookmark", bookmark: bm)
                self.openWorkBookmark(bm, source: "focus_alert")
            }
            focusAlertUI.onBackToWork = { [weak self] kind in
                guard let self else { return }
                self.focusAlertEval.acknowledgeBackToWork(kind: kind, nowMS: Stamp.now().epochMS)
                self.recordFocusAlert(action: "back_to_work", kind: kind)
            }
            focusAlertUI.onBreak15m = { [weak self] kind in
                guard let self else { return }
                self.focusAlertEval.snooze(minutes: 15, nowMS: Stamp.now().epochMS)
                self.recordFocusAlert(action: "break_15m", kind: kind, snoozeMinutes: 15)
            }
            focusAlertUI.onDismiss = { [weak self] kind in
                guard let self else { return }
                self.focusAlertEval.dismiss(kind: kind, nowMS: Stamp.now().epochMS)
                self.recordFocusAlert(action: "dismissed", kind: kind)
            }
            focusAlertUI.onAutoDismiss = { [weak self] kind in
                self?.recordFocusAlert(action: "auto_dismissed", kind: kind, reason: "timeout")
            }
            focusHUDTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                guard let self else { return }
                let nowMS = Stamp.now().epochMS
                self.agentInbox.pruneExpired(nowMS: nowMS)
                let deadTurns = self.agentInbox.pruneDeadProcesses()
                if !deadTurns.isEmpty {
                    for turn in deadTurns {
                        self.workBookmarks.clearAgentSession(
                            agent: turn.agent,
                            sessionID: turn.sessionID,
                            tty: turn.tty,
                            pid: turn.pid,
                            hostApp: turn.hostApp,
                            hostBundleID: turn.hostBundleID
                        )
                    }
                    self.keyboard.setWatchTypingForInbox(self.agentInbox.store.unrespondedCount > 0)
                    if let first = deadTurns.first {
                        let fields = AgentInboxStore.telemetryFields(
                            action: "auto_clear_process_exited",
                            turn: first,
                            remainingCount: self.agentInbox.store.unrespondedCount
                        )
                        if let payload = TelemetryJSON.encode(fields) {
                            self.writer.submit(Record(kind: .metadata, payload: payload))
                        }
                    }
                }
                let resumedTurns = self.agentInbox.pruneActiveTranscripts(nowMS: nowMS)
                if !resumedTurns.isEmpty {
                    for turn in resumedTurns {
                        self.workBookmarks.clearAgentSession(
                            agent: turn.agent,
                            sessionID: turn.sessionID,
                            tty: turn.tty,
                            pid: turn.pid,
                            hostApp: turn.hostApp,
                            hostBundleID: turn.hostBundleID
                        )
                    }
                    self.keyboard.setWatchTypingForInbox(self.agentInbox.store.unrespondedCount > 0)
                    if let first = resumedTurns.first {
                        let fields = AgentInboxStore.telemetryFields(
                            action: "auto_clear_transcript_active",
                            turn: first,
                            remainingCount: self.agentInbox.store.unrespondedCount
                        )
                        if let payload = TelemetryJSON.encode(fields) {
                            self.writer.submit(Record(kind: .metadata, payload: payload))
                        }
                    }
                }
                let idleS = self.tracker.secondsSinceLastInput
                let allowed = self.tracker.collectorsAllowed && !self.tracker.isIdle
                self.focusState.updatePresence(
                    secondsSinceLastInput: idleS,
                    collectorsAllowed: allowed,
                    nowMS: nowMS,
                    activeContext: self.tracker.latestContext
                )
                if allowed, idleS < FocusStateTracker.idleThresholdSeconds, let ctx = self.tracker.latestContext, ctx.state == "active" {
                    let act = self.tracker.recentInputActivity
                    self.workBookmarks.observeContext(app: ctx.app, bundleID: ctx.bundleID, url: ctx.document, title: ctx.title, keysLast30s: act.keysLast30s, nowMS: nowMS, role: ctx.role)
                }
                let alertsEnabled = UserDefaults.standard.bool(forKey: "showFocusAlerts")
                self.refreshFocusedAgentHighlight(probeGhostty: true)
                let snap = self.currentFocusSnapshot(nowMS: nowMS)
                // Persist one compact focus_score record per completed 5-minute bucket (~12 rows/hr, ~2 KB/hr)
                if allowed, let latestBucket = snap.buckets.last,
                   latestBucket.bucketIndex > self.lastLoggedFocusBucket,
                   latestBucket.activeSeconds >= 60 {
                    let completedBucket = snap.buckets.dropLast().last
                    if let cb = completedBucket, cb.bucketIndex > self.lastLoggedFocusBucket, cb.activeSeconds >= 30 {
                        self.lastLoggedFocusBucket = cb.bucketIndex
                        let fields: [String: Any] = [
                            "focus_score": [
                                "bucket_index": cb.bucketIndex,
                                "bucket_start_ms": cb.bucketIndex * FocusStateTracker.bucketDurationMS,
                                "bucket_end_ms": (cb.bucketIndex + 1) * FocusStateTracker.bucketDurationMS,
                                "score": cb.score,
                                "state": cb.state.rawValue,
                                "active_seconds": Int(cb.activeSeconds.rounded()),
                                "creation_frac": (cb.creationFraction * 1000).rounded() / 1000,
                                "comms_frac": (cb.commsFraction * 1000).rounded() / 1000,
                                "distraction_frac": (cb.distractionFraction * 1000).rounded() / 1000,
                                "osc_per_min": (cb.oscPerMin * 100).rounded() / 100,
                                "dominant_context": cb.dominantContext,
                                "rolling_score": snap.score,
                                "rolling_state": snap.state.rawValue,
                            ]
                        ]
                        if let payload = TelemetryJSON.encode(fields) {
                            self.writer.submit(Record(kind: .metadata, payload: payload))
                        }
                    }
                }
                guard self.focusHUD.isVisible || alertsEnabled else { return }
                if self.focusHUD.isVisible {
                    self.focusHUD.update(snap)
                }
                if alertsEnabled && allowed {
                    // Only query CoreAudio playback when input has actually stalled >= 2m (or while a mediaStall alert is shown).
                    let needAudioCheck = idleS >= FocusAlertEvaluator.mediaStallThresholdSeconds || self.focusAlertUI.currentAlert?.kind == .mediaStall
                    let playingApp = needAudioCheck ? AudioActivitySnapshot.activeVideoPlaybackApp() : nil
                    let micActive = (needAudioCheck && playingApp != nil) ? (AudioActivitySnapshot.otherInputActive() == true) : false
                    let topBookmark = snap.bookmarks.first
                    let decision = self.focusAlertEval.evaluate(
                        snapshot: snap,
                        foreground: self.focusState.activeForegroundSummary(nowMS: nowMS),
                        secondsSinceLastInput: idleS,
                        playingMediaApp: playingApp,
                        micActive: micActive,
                        currentlyShownKind: self.focusAlertUI.currentAlert?.kind,
                        topBookmark: topBookmark,
                        nowMS: nowMS
                    )
                    switch decision {
                    case .show(let alert):
                        // Do not clobber an actively visible workflow coach tip mid-read.
                        guard !self.focusAlertUI.isShowingCoachTip else { break }
                        self.focusAlertUI.show(alert)
                        self.recordFocusAlert(
                            action: "shown",
                            kind: alert.kind,
                            title: alert.title,
                            isUrgent: alert.isUrgent,
                            bookmark: alert.bookmark,
                            score: snap.score,
                            focusState: snap.state
                        )
                    case .autoDismiss:
                        if let prevKind = self.focusAlertUI.currentAlert?.kind {
                            self.recordFocusAlert(action: "auto_dismissed", kind: prevKind, reason: "resolved")
                            self.focusAlertUI.hide()
                        }
                    case .keepOrNone:
                        break
                    }
                } else if let prevKind = self.focusAlertUI.currentAlert?.kind {
                    // Only hide Focus Alerts when nudges are disabled/suspended — never wipe an active coach tip!
                    self.recordFocusAlert(action: "auto_dismissed", kind: prevKind, reason: "suspended")
                    self.focusAlertUI.hide()
                }
            }
            focusHUDTimer?.tolerance = 2.5
            // Restoring preferences must never display OS permission prompts.
            // Permission requests belong to explicit menu actions only.
            if UserDefaults.standard.bool(forKey: "recordKeys") { changeKeyRecording(requestPermission: false) }
            if UserDefaults.standard.bool(forKey: "recordMouse") { changeMouseRecording(requestPermission: false) }
            refreshAutomation()
            let wantsInput = UserDefaults.standard.bool(forKey: "recordKeys") || UserDefaults.standard.bool(forKey: "recordMouse")
            let suppressOnboarding = UserDefaults.standard.bool(forKey: OnboardingModel.suppressAutoShowKey)
            if OnboardingModel.shouldAutoPresent(
                accessibility: AXIsProcessTrusted(),
                inputMonitoring: CGPreflightListenEventAccess(),
                inputTapRunning: keyboard.isTapRunning,
                keysOrMouseWanted: wantsInput,
                suppressAutoShow: suppressOnboarding
            ) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    self?.onboarding.show()
                }
            }
        } catch {
            let alert = NSAlert(); alert.messageText = "Dyad could not start"
            alert.informativeText = String(describing: error); alert.runModal()
            NSApp.terminate(nil)
        }
    }
    /// Opening the running app shows activity history; Settings remains an explicit action.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if viewer != nil { openTimeline() }
        return true
    }
    @objc private func showSettings() { settings.show() }
    @objc private func showOnboarding() { onboarding.show() }
    /// Adds or removes the status item per the "Show menu bar icon" preference (default on).
    private func applyMenuBarIcon() {
        let shown = MenuBarIconSetting.isShown(.standard)
        if shown, item == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item.button?.title = statusTitle
            item.button?.toolTip = "Dyad — local activity recording"
            item.menu = statusMenu
            self.item = item
        } else if !shown, let item {
            NSStatusBar.system.removeStatusItem(item)
            self.item = nil
        }
    }
    private func setupMenu() {
        let menu = NSMenu()
        menu.delegate = self
        // Live summary of what is being recorded right now; refreshed in menuWillOpen.
        summaryItem = NSMenuItem(title: "Recording: …", action: nil, keyEquivalent: "")
        menu.addItem(summaryItem)
        status = NSMenuItem(title: "Recording activity", action: nil, keyEquivalent: "")
        menu.addItem(status)
        collectorStatus = NSMenuItem(title: "Starting URL / Spotify collectors", action: nil, keyEquivalent: "")
        menu.addItem(collectorStatus)
        keyStatus = NSMenuItem(title: "Keyboard recording off", action: nil, keyEquivalent: "")
        menu.addItem(keyStatus)
        imuStatus = NSMenuItem(title: "Starting IMU collector", action: nil, keyEquivalent: "")
        menu.addItem(imuStatus)
        noiseStatus = NSMenuItem(title: "Ambient noise off", action: nil, keyEquivalent: "")
        menu.addItem(noiseStatus)
        notificationStatus = NSMenuItem(title: "Starting notification banner observer", action: nil, keyEquivalent: "")
        menu.addItem(notificationStatus); menu.addItem(.separator())
        _ = add("Open timeline", #selector(openTimeline), menu)
        onboardingItem = add("Setup & Permissions…", #selector(showOnboarding), menu)
        _ = add("Unresponded Agents", #selector(openAgentInboxMenu), menu)
        menu.addItem(.separator())
        focusHUDItem = add("Show live focus HUD", #selector(toggleFocusHUD), menu)
        focusHUDItem.state = UserDefaults.standard.bool(forKey: "showFocusHUD") ? .on : .off
        focusAlertsItem = add("Focus nudge popups (video / thrash)", #selector(toggleFocusAlerts), menu)
        focusAlertsItem.state = UserDefaults.standard.bool(forKey: "showFocusAlerts") ? .on : .off
        workflowCoachItem = add("Workflow coach tips", #selector(toggleWorkflowCoach), menu)
        workflowCoachItem.state = UserDefaults.standard.bool(forKey: "showWorkflowCoachTips") ? .on : .off
        leaderChordsItem = add("Global portal hotkeys (⌘⇧6–0)", #selector(toggleLeaderChords), menu)
        leaderChordsItem.state = UserDefaults.standard.bool(forKey: "enableLeaderChords") ? .on : .off
        pauseItem = add("Pause recording", #selector(togglePause), menu)
        keysItem = add("Record keys (key codes + timestamps)", #selector(toggleKeys), menu)
        mouseItem = add("Record mouse (movement + clicks)", #selector(toggleMouse), menu)
        imuItem = add("Record motion (IMU, \(IMUCollector.sampleRateHz) Hz)", #selector(toggleIMU), menu)
        imuItem.state = UserDefaults.standard.bool(forKey: "recordIMU") ? .on : .off
        noiseItem = add("Record ambient noise (1 second per minute)", #selector(toggleNoise), menu)
        noiseItem.state = UserDefaults.standard.bool(forKey: "recordAmbientNoise") ? .on : .off
        notificationItem = add("Record notification banners (time + app)", #selector(toggleNotifications), menu)
        notificationItem.state = UserDefaults.standard.bool(forKey: "recordNotificationBanners") ? .on : .off
        menu.addItem(.separator())
        // Permission rows: ✓ (menu state on) when granted; rows that need action stay clickable.
        menu.addItem(NSMenuItem(title: "Permissions", action: nil, keyEquivalent: ""))
        accessibilityItem = add("Accessibility (window titles)", #selector(requestAccessibility), menu)
        inputMonitoringItem = add("Input Monitoring (keys + mouse)", #selector(inputSettings), menu)
        fullDiskAccessItem = add(PermissionRows.fullDiskAccessName, #selector(fullDiskAccessSettings), menu)
        microphoneItem = add("Microphone (ambient noise level)", #selector(microphoneClicked), menu)
        locationItem = add("Location (Wi-Fi network name)", #selector(locationClicked), menu)
        menu.addItem(NSMenuItem(title: "Automation (URLs / documents / Spotify)", action: nil, keyEquivalent: ""))
        for target in AutomationTargets.all {
            let row = add(target.name, #selector(automationClicked(_:)), menu)
            row.indentationLevel = 1; row.representedObject = target.bundleID
            automationItems[target.bundleID] = row
        }
        _ = add("Retry URL / Spotify permissions", #selector(retryMetadata), menu)
        _ = add("Open local log folder", #selector(openFolder), menu)
        _ = add("Retry storage and resume", #selector(retryStorage), menu)
        menu.addItem(.separator())
        _ = add(quitTitle, #selector(quit), menu)
        statusMenu = menu
        applyMenuBarIcon()
    }
    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        refreshMenuStatus()
    }
    private func recordingSnapshot() -> RecordingSnapshot {
        var snapshot = RecordingSnapshot()
        snapshot.storageError = writer.error != nil
        snapshot.inactiveReason = tracker.inactiveReason
        snapshot.idle = tracker.isIdle
        snapshot.accessibility = AXIsProcessTrusted()
        snapshot.urlCollectorHealthy = collectors.urlCollectorHealthy
        snapshot.keysEnabled = keysEnabled; snapshot.mouseEnabled = mouseEnabled
        snapshot.inputMonitoring = CGPreflightListenEventAccess()
        snapshot.inputTapRunning = keyboard.isTapRunning
        snapshot.secureInput = IsSecureEventInputEnabled()
        return snapshot
    }
    /// One source for the menu rows and the Settings rows.
    private func permissionRows(_ snapshot: RecordingSnapshot) -> [PermissionRow] {
        PermissionRows.all(accessibility: snapshot.accessibility, inputMonitoring: snapshot.inputMonitoring,
                           location: locationState(), microphone: microphoneState(),
                           fullDiskAccess: ScreenTimeArchive.hasFullDiskAccess(), automation: automationStates)
    }
    private func refreshMenuStatus() {
        let snapshot = recordingSnapshot()
        summaryItem.title = snapshot.summary
        let rows = permissionRows(snapshot)
        for row in rows { setPermission(row) }
        let ob = onboardingState()
        onboardingItem?.title = ob.isCoreReady
            ? "Setup & Permissions…"
            : "⚠ Setup & Permissions… (\(ob.coreGrantedCount)/\(ob.coreTotalCount) ready)"
        refreshAutomation()
    }
    private func menuItem(_ id: PermissionRowID) -> NSMenuItem? {
        switch id {
        case .accessibility: return accessibilityItem
        case .inputMonitoring: return inputMonitoringItem
        case .fullDiskAccess: return fullDiskAccessItem
        case .microphone: return microphoneItem
        case .location: return locationItem
        case .automation(let bundle): return automationItems[bundle]
        }
    }
    /// Granted rows show ✓ and are inert; other rows keep their action (request, retry or Settings).
    private func setPermission(_ permission: PermissionRow) {
        guard let row = menuItem(permission.id) else { return }
        row.title = permission.title
        row.state = permission.state.isGranted ? .on : .off
        if permission.isActionable { inertRows.remove(ObjectIdentifier(row)) }
        else { inertRows.insert(ObjectIdentifier(row)) }
    }
    /// The menu auto-enables items; granted and not-running permission rows are shown disabled.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { !inertRows.contains(ObjectIdentifier(menuItem)) }
    private func microphoneState() -> PermissionState {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }
    @objc private func toggleNoise() {
        let enabled = !UserDefaults.standard.bool(forKey: "recordAmbientNoise")
        UserDefaults.standard.set(enabled, forKey: "recordAmbientNoise")
        noiseItem.state = enabled ? .on : .off
        noise.setEnabled(enabled)
        if enabled { microphoneClicked() }
    }
    @objc private func microphoneClicked() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.noise.setEnabled(UserDefaults.standard.bool(forKey: "recordAmbientNoise"))
                    self.refreshMenuStatus()
                }
            }
        case .authorized: break
        default:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
        }
    }
    private func locationState() -> PermissionState {
        switch locationManager.authorizationStatus {
        case .notDetermined: return .notDetermined
        case .denied, .restricted: return .denied
        default: return .granted
        }
    }
    /// Non-prompting Automation status per target app (askUserIfNeeded = false). Runs off the
    /// main thread so a slow Apple Event daemon never stalls the menu; rows update when done.
    private func refreshAutomation() {
        guard !automationCheckBusy else { return }
        automationCheckBusy = true
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        automationQueue.async { [weak self] in
            var states: [String: PermissionState] = [:]
            for target in AutomationTargets.all {
                let isRunning = running.contains(target.bundleID)
                var status = -600
                if isRunning {
                    let descriptor = NSAppleEventDescriptor(bundleIdentifier: target.bundleID)
                    status = Int(AEDeterminePermissionToAutomateTarget(descriptor.aeDesc, typeWildCard, typeWildCard, false))
                }
                states[target.bundleID] = AutomationTargets.state(osStatus: status, running: isRunning)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.automationCheckBusy = false
                self.automationStates = states
                for target in AutomationTargets.all {
                    if let state = states[target.bundleID] {
                        self.setPermission(PermissionRow(id: .automation(bundleID: target.bundleID), name: target.name, state: state))
                    }
                }
                if self.settings?.isVisible == true { self.settings.reload() }
                if self.onboarding?.isVisible == true { self.onboarding.reload() }
            }
        }
    }
    @objc private func automationClicked(_ sender: NSMenuItem) {
        guard let bundle = sender.representedObject as? String else { return }
        fixAutomation(bundle)
    }
    private func fixAutomation(_ bundle: String) {
        if automationStates[bundle] == .denied {
            // macOS never re-asks after a denial; the switch is in System Settings.
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
        } else { retryMetadata() }
    }
    @objc private func locationClicked() {
        if locationManager.authorizationStatus == .notDetermined { requestLocation() }
        else { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")!) }
    }
    private func setupMainMenu() {
        let main = NSMenu()
        func group(_ title: String, _ entries: [(String, Selector, String)]) {
            let root = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: title)
            for (label, action, shortcut) in entries {
                let command = NSMenuItem(title: label, action: action, keyEquivalent: shortcut)
                if label == quitTitle || label == "Settings…" { command.target = self }
                submenu.addItem(command)
            }
            main.addItem(root)
            main.setSubmenu(submenu, for: root)
        }
        group("Dyad", [("Setup & Permissions…", #selector(showOnboarding), ""), ("Settings…", #selector(showSettings), ","), (quitTitle, #selector(quit), "q")])
        group("File", [("Close Window", #selector(NSWindow.performClose(_:)), "w")])
        group("Edit", [("Cut", #selector(NSText.cut(_:)), "x"),
                       ("Copy", #selector(NSText.copy(_:)), "c"),
                       ("Paste", #selector(NSText.paste(_:)), "v"),
                       ("Select All", #selector(NSText.selectAll(_:)), "a")])
        group("Window", [("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")])
        NSApp.mainMenu = main
    }
    /// Under the LaunchAgent (KeepAlive) quitting only restarts the recorder; say so. To really
    /// stop it: launchctl bootout gui/$(id -u)/com.dyad.app
    private let quitTitle = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == (Bundle.main.bundleIdentifier ?? "com.dyad.app")
        ? "Restart Dyad" : "Quit Dyad"
    private func add(_ title: String, _ selector: Selector, _ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self; menu.addItem(item); return item
    }
    @objc private func togglePause() {
        guard writer.error == nil else { return }
        paused.toggle(); tracker.setPaused(paused)
        pauseItem.title = paused ? "Resume recording" : "Pause recording"
        updateInputIndicator()
        status.title = paused ? "Paused" : "Recording activity"
    }
    @objc private func toggleNotifications() {
        let enabled = !UserDefaults.standard.bool(forKey: "recordNotificationBanners")
        UserDefaults.standard.set(enabled, forKey: "recordNotificationBanners")
        notificationItem.state = enabled ? .on : .off
        notificationBanners.setEnabled(enabled)
    }
    @objc private func toggleKeys() {
        changeKeyRecording(requestPermission: true)
    }
    private func changeKeyRecording(requestPermission: Bool) {
        UserDefaults.standard.set(!keysEnabled, forKey: "recordKeys")
        if !keysEnabled && !CGPreflightListenEventAccess() {
            if requestPermission { _ = CGRequestListenEventAccess() }
            keyStatus.title = "Grant Input Monitoring, then relaunch or enable recording again"
            return
        }
        keysEnabled.toggle()
        tracker.setKeysEnabled(keysEnabled)
        keyboard.configure(keys: keysEnabled, mouse: mouseEnabled)
        keysItem.state = keysEnabled ? .on : .off
        keyStatus.title = keysEnabled ? "Keyboard enabled — protected input is skipped" : "Keyboard recording off"
        updateInputIndicator()
    }
    @objc private func toggleMouse() {
        changeMouseRecording(requestPermission: true)
    }
    @objc private func toggleIMU() {
        let enabled = !UserDefaults.standard.bool(forKey: "recordIMU")
        UserDefaults.standard.set(enabled, forKey: "recordIMU")
        motion.setEnabled(enabled)
        imuItem.state = enabled ? .on : .off
    }
    private func changeMouseRecording(requestPermission: Bool) {
        UserDefaults.standard.set(!mouseEnabled, forKey: "recordMouse")
        if !mouseEnabled && !CGPreflightListenEventAccess() {
            if requestPermission { _ = CGRequestListenEventAccess() }
            keyStatus.title = "Grant Input Monitoring, then relaunch or enable recording again"
            return
        }
        mouseEnabled.toggle(); tracker.setMouseEnabled(mouseEnabled)
        keyboard.configure(keys: keysEnabled, mouse: mouseEnabled)
        mouseItem.state = mouseEnabled ? .on : .off
        updateInputIndicator()
    }
    private func updateInputIndicator() {
        let lockBadge = (tracker?.isSecureInputStuck == true && (keysEnabled || mouseEnabled)) ? "🔒" : ""
        statusTitle = paused ? "Ⅱ Dyad" : "◉ Dyad" + (keysEnabled ? "⌨" : "") + (mouseEnabled ? "↖" : "") + lockBadge
        keyStatus.title = "Keyboard \(keysEnabled ? "on" : "off") · Mouse \(mouseEnabled ? "on" : "off")" + (lockBadge.isEmpty ? "" : " (Secure Input stuck)")
    }
    @objc private func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if !AXIsProcessTrusted() {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
        tracker.refresh()
    }
    private func keyboardUnavailable() {
        keysEnabled = false; keysItem.state = .off
        mouseEnabled = false; mouseItem.state = .off
        tracker.setMouseEnabled(false)
        tracker.setKeysEnabled(false)
        keyStatus.title = "Input off — check Input Monitoring permission"
        statusTitle = paused ? "Ⅱ Dyad" : "◉ Dyad"
    }
    private func tryReenableInputIfGranted() {
        guard CGPreflightListenEventAccess(), !keyboard.isTapRunning else { return }
        if UserDefaults.standard.bool(forKey: "recordKeys") && !keysEnabled {
            changeKeyRecording(requestPermission: false)
        }
        if UserDefaults.standard.bool(forKey: "recordMouse") && !mouseEnabled {
            changeMouseRecording(requestPermission: false)
        }
    }
    @objc private func inputSettings() {
        _ = CGRequestListenEventAccess()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
    }
    @objc private func fullDiskAccessSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }
    @objc private func openTimeline() { viewer.open() }

    /// True when a non-activating floating launcher (Alfred, Spotlight, Raycast) or our own
    /// Dyad overlay currently owns keyboard focus / is visible on screen, so keystrokes
    /// typed into it are never attributed to the underlying Ghostty or chat window.
    private func isFloatingLauncherOrOverlayActive() -> Bool {
        if let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for info in rawList {
                let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
                guard alpha > 0.01 else { continue }
                let owner = info[kCGWindowOwnerName as String] as? String
                guard AgentInboxStore.isFloatingLauncherApp(name: owner, bundleID: nil) else { continue }
                if let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                   let w = boundsDict["Width"] as? Double,
                   let h = boundsDict["Height"] as? Double,
                   w >= 150, h >= 36 {
                    return true
                }
            }
        }
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focusedObj = focusedRef,
           CFGetTypeID(focusedObj) == AXUIElementGetTypeID() {
            let focusedEl = focusedObj as! AXUIElement
            var focusedPID: pid_t = 0
            if AXUIElementGetPid(focusedEl, &focusedPID) == .success, focusedPID > 0 {
                if focusedPID == ProcessInfo.processInfo.processIdentifier {
                    return true
                }
                if let app = NSRunningApplication(processIdentifier: focusedPID),
                   AgentInboxStore.isFloatingLauncherApp(name: app.localizedName, bundleID: app.bundleIdentifier) {
                    return true
                }
            }
        }
        return false
    }

    private func refreshFocusedAgentHighlight(probeGhostty: Bool) {
        guard agentInbox.store.unrespondedCount > 0 else {
            cachedGhosttyTerminalID = nil
            agentInbox.setFocusedTurnID(nil)
            return
        }
        let ctx = tracker.latestContext
        let app = ctx?.app ?? NSWorkspace.shared.frontmostApplication?.localizedName
        let bid = ctx?.bundleID ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let title = ctx?.title
        let url = ctx?.document
        let isGhostty = (bid?.lowercased() == "com.mitchellh.ghostty") || (app?.lowercased() == "ghostty")
        let hasGhosttyTurn = agentInbox.store.turns.contains {
            $0.hostBundleID?.lowercased() == "com.mitchellh.ghostty" || $0.hostApp.lowercased() == "ghostty"
        }

        if isGhostty && hasGhosttyTurn {
            agentInbox.refreshFocusedTurn(
                app: app,
                bundleID: bid,
                windowTitle: title,
                url: url,
                activeGhosttyTerminalID: cachedGhosttyTerminalID
            )
            let nowMS = Stamp.now().epochMS
            guard probeGhostty, (nowMS - lastGhosttyFocusProbeMS) >= 350 else { return }
            lastGhosttyFocusProbeMS = nowMS
            agentInbox.queryFocusedGhosttyTerminalID { [weak self] tid in
                guard let self else { return }
                let liveCtx = self.tracker.latestContext
                let liveApp = liveCtx?.app ?? NSWorkspace.shared.frontmostApplication?.localizedName
                let liveBid = liveCtx?.bundleID ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                let stillGhostty = (liveBid?.lowercased() == "com.mitchellh.ghostty") || (liveApp?.lowercased() == "ghostty")
                guard stillGhostty else {
                    self.cachedGhosttyTerminalID = nil
                    return
                }
                self.cachedGhosttyTerminalID = tid
                self.agentInbox.refreshFocusedTurn(
                    app: liveApp,
                    bundleID: liveBid,
                    windowTitle: liveCtx?.title,
                    url: liveCtx?.document,
                    activeGhosttyTerminalID: tid
                )
            }
        } else {
            cachedGhosttyTerminalID = nil
            agentInbox.refreshFocusedTurn(
                app: app,
                bundleID: bid,
                windowTitle: title,
                url: url,
                activeGhosttyTerminalID: nil
            )
        }
    }

    private func currentFocusSnapshot(nowMS: Int64) -> FocusSnapshot {
        let act = tracker.recentInputActivity
        let curApp = tracker.latestContext?.app
        let curBundle = tracker.latestContext?.bundleID
        let curTitle = tracker.latestContext?.title
        let bms = workBookmarks.activeBookmarks(nowMS: nowMS, excludingApp: curApp, excludingBundleID: curBundle, excludingTitle: curTitle, limit: 3)
        return focusState.snapshot(
            nowMS: nowMS,
            keysPerMin: act.keysPerMin,
            clicksPerMin: act.clicksPerMin,
            keysLast30s: act.keysLast30s,
            bookmarks: bms,
            vectorWindow: focusHUD.vectorWindow
        )
    }

    private func recordFocusAlert(
        action: String,
        kind: FocusAlertKind,
        reason: String? = nil,
        title: String? = nil,
        isUrgent: Bool? = nil,
        bookmark: WorkBookmark? = nil,
        score: Int? = nil,
        focusState: FocusState? = nil,
        snoozeMinutes: Int? = nil
    ) {
        let fields = FocusTelemetry.alertEventFields(
            action: action,
            kind: kind,
            reason: reason,
            title: title,
            isUrgent: isUrgent,
            bookmark: bookmark,
            score: score,
            focusState: focusState,
            snoozeMinutes: snoozeMinutes
        )
        if let payload = TelemetryJSON.encode(fields) {
            writer.submit(Record(kind: .metadata, payload: payload))
        }
    }

    private func openWorkBookmark(_ bm: WorkBookmark, source: String) {
        let nowMS = Stamp.now().epochMS
        if let payload = TelemetryJSON.encode(FocusTelemetry.bookmarkClickedFields(bookmark: bm, source: source, nowMS: nowMS)) {
            writer.submit(Record(kind: .metadata, payload: payload))
        }
        workBookmarks.clear(id: bm.id)
        if let urlStr = bm.url, let url = URL(string: urlStr) {
            NSWorkspace.shared.open(url)
        } else {
            let running = NSWorkspace.shared.runningApplications
            let matchedApp: NSRunningApplication? =
                running.first(where: {
                    if let bid = bm.bundleID, $0.bundleIdentifier == bid {
                        return $0.localizedName?.caseInsensitiveCompare(bm.appName) == .orderedSame
                    }
                    return false
                })
                ?? running.first(where: { $0.localizedName?.caseInsensitiveCompare(bm.appName) == .orderedSame })
                ?? bm.bundleID.flatMap { bid in running.first(where: { $0.bundleIdentifier == bid }) }

            if let app = matchedApp {
                let pid = app.processIdentifier
                let hint = bm.windowHint
                if let appURL = app.bundleURL {
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = true
                    NSWorkspace.shared.openApplication(at: appURL, configuration: config) { [weak self] _, _ in
                        DispatchQueue.main.async {
                            if let hint, !hint.isEmpty {
                                self?.raiseMatchingWindow(pid: pid, hint: hint)
                            }
                        }
                    }
                }
                if let hint, !hint.isEmpty {
                    raiseMatchingWindow(pid: pid, hint: hint)
                }
                app.activate(options: [.activateIgnoringOtherApps])
            }
        }
        if focusHUD.isVisible {
            focusHUD.update(currentFocusSnapshot(nowMS: Stamp.now().epochMS))
        }
    }

    private func raiseMatchingWindow(pid: pid_t, hint: String) {
        guard AXIsProcessTrusted() else { return }
        let needle = hint.lowercased()
        let axApp = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else {
            return
        }
        for win in windows {
            var titleRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success,
                  let title = titleRef as? String else {
                continue
            }
            if title.lowercased().contains(needle) {
                AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                return
            }
        }
    }

    @objc private func toggleFocusHUD() {
        let next = !UserDefaults.standard.bool(forKey: "showFocusHUD")
        focusHUD.setVisible(next)
        focusHUDItem.state = next ? .on : .off
        if next { focusHUD.update(currentFocusSnapshot(nowMS: Stamp.now().epochMS)) }
    }
    @objc private func toggleFocusAlerts() {
        let next = !UserDefaults.standard.bool(forKey: "showFocusAlerts")
        UserDefaults.standard.set(next, forKey: "showFocusAlerts")
        focusAlertsItem.state = next ? .on : .off
        if !next { focusAlertUI.hide() }
    }
    @objc private func toggleWorkflowCoach() {
        let next = !UserDefaults.standard.bool(forKey: "showWorkflowCoachTips")
        UserDefaults.standard.set(next, forKey: "showWorkflowCoachTips")
        alfredCoach.enabled = next
        workflowCoachItem.state = next ? .on : .off
        if !next && focusAlertUI.isShowingCoachTip { focusAlertUI.hide() }
    }
    @objc private func toggleLeaderChords() {
        let next = !UserDefaults.standard.bool(forKey: "enableLeaderChords")
        UserDefaults.standard.set(next, forKey: "enableLeaderChords")
        leaderChords.enabled = false
        portalHotkeys.setEnabled(next)
        leaderChordsItem.state = next ? .on : .off
    }
    @objc private func openAgentInboxMenu() { agentInbox.openPopover(populateSampleIfEmpty: false) }
    @objc private func triggerTranslateMenu() { quickTranslate.trigger() }
    @objc private func showChordSheetMenu() { leaderChordSheet.show() }

    private func isCoachSuppressed(nowMS: Int64) -> Bool {
        focusAlertUI.isVisible || focusAlertEval.isSnoozed(nowMS: nowMS)
    }

    private func recordCoachEvent(action: String, ruleID: CoachRuleID) {
        if let payload = TelemetryJSON.encode(AlfredCoach.telemetryFields(action: action, ruleID: ruleID)) {
            writer.submit(Record(kind: .metadata, payload: payload))
        }
    }

    private func presentCoachTip(_ tip: CoachTip, logTelemetry: Bool = true) {
        if logTelemetry { recordCoachEvent(action: "shown", ruleID: tip.ruleID) }
        focusAlertUI.showCoachTip(
            ruleID: tip.ruleID.rawValue,
            title: tip.title,
            body: tip.body,
            actionLabel: tip.actionLabel,
            onAction: { [weak self] in
                guard let self else { return }
                if logTelemetry { self.recordCoachEvent(action: "action", ruleID: tip.ruleID) }
                if let query = tip.alfredQuery {
                    AlfredLauncher.open(query: query)
                } else {
                    self.quickTranslate.trigger()
                }
            },
            onMute: { [weak self] in
                guard let self else { return }
                self.alfredCoach.mute(tip.ruleID)
                UserDefaults.standard.set(self.alfredCoach.mutedRuleRawValues(), forKey: "mutedCoachRules")
                if logTelemetry { self.recordCoachEvent(action: "muted", ruleID: tip.ruleID) }
            },
            onDismiss: { [weak self] in
                if logTelemetry { self?.recordCoachEvent(action: "dismissed", ruleID: tip.ruleID) }
            },
            onAutoDismiss: { [weak self] in
                if logTelemetry { self?.recordCoachEvent(action: "auto_dismissed", ruleID: tip.ruleID) }
            }
        )
    }

    private func dispatchLeaderCommand(_ command: LeaderCommand, selectedText: String?) {
        switch command {
        case .translate:
            quickTranslate.trigger(preCapturedText: selectedText)
        case .agentInbox:
            agentInbox.togglePopover()
        case .cheatSheet:
            leaderChordSheet.toggle()
        case .alfredText, .alfredPortal, .alfredFiles, .alfredTimestamp, .alfredAvailability:
            if let query = command.alfredQuery {
                AlfredLauncher.open(query: query)
            }
        default:
            if let portal = command.portalTarget {
                let nowMS = Stamp.now().epochMS
                alfredCoach.observeWorkflowUse(workflow: AlfredCoach.portalAdoptionKey(forURL: portal.url), nowMS: nowMS)
                persistAlfredCoachAdoption(nowMS: nowMS)
                alfredCoach.observeProgrammaticJump(nowMS: nowMS)
                jumpToChromePortal(portal)
            }
        }
    }

    /// Fast direct Chrome portal jump for global `⌘⇧7/8/9/0` shortcuts (and `\p`, `\c`, etc.).
    /// 1. Targets only the real visible Chrome PID (skipping headless/automated Chrome instances).
    /// 2. Strongly prefers LIVE (unsuspended) tabs over Great Suspender tabs, prefers non-login/non-settings
    ///    and rightmost (newest) tabs in the front Chrome window, and auto-unsuspends if only suspended tabs match.
    /// 3. Switches the tab in JXA WITHOUT calling subprocess `app.activate()`, then raises the target Chrome
    ///    window via AX + activates Chrome directly via `NSRunningApplication.activate` so macOS never bounces
    ///    focus through a background app (like Obsidian) and `⌘Tab` always jumps cleanly back to Ghostty!
    private func recordPortalHotkeyUse(binding: GlobalPortalHotkeys.Binding, nowMS: Int64) {
        let fields: [String: Any] = [
            "portal_hotkey": [
                "shortcut": binding.display,
                "key": binding.portal.key,
                "title": binding.portal.title,
                "url": binding.portal.url,
            ]
        ]
        if let payload = TelemetryJSON.encode(fields) {
            let stamp = Stamp(epochMS: nowMS, continuousNS: Stamp.now().continuousNS)
            writer.submit(Record(stamp: stamp, kind: .metadata, payload: payload))
        }
    }

    /// Direct global-hotkey jump to a native macOS app, raising its main window
    /// cleanly while preserving `⌘Tab` MRU, or launching it if not currently running.
    private func jumpToNativeApp(bundleID: String, appPath: String?) {
        portalJumpGeneration += 1
        let expectedGen = portalJumpGeneration
        let originPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: { !$0.isTerminated }) {
            let pid = running.processIdentifier
            activateChromeWindowPreservingMRU(
                pid: pid,
                preferredTitle: nil,
                fallbackWindowIndex: 0,
                expectedGen: expectedGen,
                originPID: originPID
            )
            return
        }
        let targetURL: URL? = {
            if let p = appPath, FileManager.default.fileExists(atPath: p) {
                return URL(fileURLWithPath: p)
            }
            return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        }()
        guard let targetURL else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: targetURL, configuration: config, completionHandler: nil)
    }

    private func persistAlfredCoachAdoption(nowMS: Int64) {
        let snap = alfredCoach.exportAdoptionSnapshot(nowMS: nowMS)
        if let data = try? JSONEncoder().encode(snap) {
            UserDefaults.standard.set(data, forKey: "alfredCoachAdoptionStateV1")
        }
    }

    private func jumpToChromePortal(_ portal: LeaderPortalTarget) {
        portalJumpGeneration += 1
        let expectedGen = portalJumpGeneration
        let originPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        portalJumpQueue.async {
            let pid = Self.findRealChromePID()
            if let pid {
                let jxa = """
                ObjC.import('stdlib');
                function run(argv) {
                    const pid = parseInt(argv[0], 10);
                    const targetUrl = argv[1];
                    const matchSub = argv[2].toLowerCase();
                    const app = Application(pid);
                    const slashIdx = matchSub.indexOf("/");
                    const targetHost = (slashIdx >= 0 ? matchSub.slice(0, slashIdx) : matchSub).replace(/^www\\./, "");
                    const targetPathPrefix = slashIdx >= 0 ? matchSub.slice(slashIdx).replace(/\\/+$/, "") : "";
                    function isSuspended(u) {
                        if (!u) return false;
                        const h = u.indexOf("suspended.html#");
                        if (h < 0) return false;
                        return /(?:^|&)uri=/.test(u.slice(h + 15));
                    }
                    function unwrap(u) {
                        if (!u) return "";
                        const h = u.indexOf("suspended.html#");
                        if (h >= 0) {
                            const frag = u.slice(h + 15);
                            const m = frag.match(/(?:^|&)uri=(.*)$/);
                            if (m) {
                                const raw = m[1];
                                try { return decodeURIComponent(raw); } catch (e) { return raw; }
                            }
                        }
                        return u;
                    }
                    function matchesPortal(realUrl) {
                        const m = String(realUrl || "").match(/^https?:\\/\\/([^\\/?#]+)(\\/[^?#]*)?/i);
                        if (!m) return false;
                        const host = m[1].toLowerCase().replace(/:\\d+$/, "").replace(/^www\\./, "");
                        const path = (m[2] || "/").toLowerCase();
                        if (host !== targetHost) return false;
                        if (targetPathPrefix.length > 0) {
                            return path === targetPathPrefix || path.startsWith(targetPathPrefix + "/");
                        }
                        return true;
                    }
                    function scoreTab(rawUrl, realUrl, wi, ti, totalTabs) {
                        const low = realUrl.toLowerCase();
                        let s = 0;
                        // 1. Live tabs ALWAYS beat Great Suspender suspended tabs.
                        if (!isSuspended(rawUrl)) s += 10000;
                        // 2. Real app pages ALWAYS beat Cloudflare Access / login / settings (even across windows!).
                        if (low.indexOf("cloudflareaccess.com") < 0) s += 2000;
                        if (low.indexOf("/login") < 0 && low.indexOf("/signin") < 0) s += 1500;
                        if (low.indexOf("/settings") < 0 && low.indexOf("#/settings") < 0) s += 1000;
                        // 3. Prefer primary Chrome window (wi == 0).
                        if (wi === 0) s += 400;
                        // 4. Among equally live tabs, prefer the rightmost (most recently opened) tab!
                        s += ti;
                        return s;
                    }
                    const wins = app.windows();
                    const urls = app.windows.tabs.url();
                    let best = null;
                    for (let wi = 0; wi < urls.length && wi < wins.length; wi++) {
                        const wu = urls[wi] || [];
                        for (let ti = 0; ti < wu.length; ti++) {
                            const raw = wu[ti] || "";
                            const real = unwrap(raw);
                            if (matchesPortal(real)) {
                                const sc = scoreTab(raw, real, wi, ti, wu.length);
                                if (!best || sc > best.score) {
                                    best = { wi: wi, ti: ti, raw: raw, real: real, suspended: isSuspended(raw), score: sc };
                                }
                            }
                        }
                    }
                    if (best && best.wi < wins.length) {
                        const w = wins[best.wi];
                        // Revalidate tab index in case tabs shifted while scanning.
                        let targetIdx = best.ti;
                        try {
                            const liveUrls = w.tabs.url();
                            if (targetIdx >= liveUrls.length || !matchesPortal(unwrap(liveUrls[targetIdx] || ""))) {
                                targetIdx = -1;
                                for (let j = 0; j < liveUrls.length; j++) {
                                    if (matchesPortal(unwrap(liveUrls[j] || ""))) { targetIdx = j; break; }
                                }
                            }
                        } catch (e) {}
                        if (targetIdx >= 0) {
                            if (best.suspended && best.real.startsWith("http")) {
                                try { w.tabs[targetIdx].url = best.real; } catch (e) {}
                            }
                            w.activeTabIndex = targetIdx + 1;
                            let winTitle = "";
                            try { winTitle = String(w.title() || ""); } catch (e) {}
                            return JSON.stringify({ status: "focused", wi: best.wi, title: winTitle });
                        }
                    }
                    if (wins.length > 0) {
                        const t = app.Tab({url: targetUrl});
                        wins[0].tabs.push(t);
                        wins[0].activeTabIndex = wins[0].tabs.length;
                        let winTitle = "";
                        try { winTitle = String(wins[0].title() || ""); } catch (e) {}
                        return JSON.stringify({ status: "opened", wi: 0, title: winTitle });
                    }
                    return JSON.stringify({ status: "no_window" });
                }
                """
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = ["-l", "JavaScript", "-e", jxa, "--", "\(pid)", portal.url, portal.matchSubstring]
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = FileHandle.nullDevice
                let done = DispatchSemaphore(value: 0)
                proc.terminationHandler = { _ in done.signal() }
                if (try? proc.run()) != nil {
                    let completed = done.wait(timeout: .now() + 3.5) == .success
                    if !completed {
                        proc.terminate()
                        _ = done.wait(timeout: .now() + 0.5)
                    }
                    let rawOut = completed
                        ? (String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
                        : ""
                    if completed,
                       proc.terminationStatus == 0,
                       let data = rawOut.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let status = obj["status"] as? String,
                       (status == "focused" || status == "opened") {
                        let winTitle = obj["title"] as? String
                        let winIndex = obj["wi"] as? Int
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.portalJumpGeneration == expectedGen else { return }
                            let currentFront = NSWorkspace.shared.frontmostApplication?.processIdentifier
                            // If the user switched to a third app while Chrome JXA was slow, do not steal focus back!
                            if let originPID, let currentFront, currentFront != originPID && currentFront != pid {
                                return
                            }
                            self.activateChromeWindowPreservingMRU(
                                pid: pid,
                                preferredTitle: winTitle,
                                fallbackWindowIndex: winIndex,
                                expectedGen: expectedGen,
                                originPID: originPID
                            )
                        }
                        return
                    }
                }
            }
            if let url = URL(string: portal.url) {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.portalJumpGeneration == expectedGen else { return }
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    /// Raises the target Chrome window via AX and activates the exact Chrome PID (never Agent Chrome)
    /// cleanly so macOS transitions atomically (`PreviousApp -> Google Chrome`) and `⌘Tab` jumps straight back.
    private func activateChromeWindowPreservingMRU(
        pid: Int32,
        preferredTitle: String?,
        fallbackWindowIndex: Int?,
        expectedGen: Int,
        originPID: pid_t?
    ) {
        var targetWin: AXUIElement?
        var appEl: AXUIElement?
        if AXIsProcessTrusted() {
            let el = AXUIElementCreateApplication(pid)
            appEl = el
            AXUIElementSetMessagingTimeout(el, 0.25)
            var windowsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let windows = windowsRef as? [AXUIElement], !windows.isEmpty {
                let targetTitle = (preferredTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !targetTitle.isEmpty {
                    for w in windows {
                        var tRef: CFTypeRef?
                        if AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &tRef) == .success,
                           let t = (tRef as? String)?.lowercased(),
                           t.contains(targetTitle) || targetTitle.contains(t) {
                            targetWin = w
                            break
                        }
                    }
                }
                if targetWin == nil, let idx = fallbackWindowIndex, idx >= 0, idx < windows.count {
                    targetWin = windows[idx]
                }
                targetWin = targetWin ?? windows.first
                if let win = targetWin {
                    AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                    AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
                    AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                }
            }
            AXUIElementSetAttributeValue(el, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.activate(options: [.activateIgnoringOtherApps])
        }
        if let win = targetWin {
            AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        }
        // On macOS 14+, cooperative activation can ignore `NSRunningApplication.activate` from a background hotkey
        // handler (e.g. while Ghostty is frontmost). Verify after 80ms ONLY if the user hasn't intentionally
        // switched elsewhere, and bound the subprocess wait so it can never hang!
        let sawChromeFrontImmediately = (NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, self.portalJumpGeneration == expectedGen else { return }
            let nowFront = NSWorkspace.shared.frontmostApplication?.processIdentifier
            guard nowFront != pid else { return }
            // If Chrome already came forward and then the user ⌘Tabbed away within 80ms, respect their switch!
            if sawChromeFrontImmediately { return }
            if let originPID, let nowFront, nowFront != originPID { return }
            if let el = appEl {
                AXUIElementSetAttributeValue(el, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            }
            DispatchQueue.global(qos: .userInteractive).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = ["-l", "JavaScript", "-e", "Application(\(pid)).activate()"]
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                let done = DispatchSemaphore(value: 0)
                proc.terminationHandler = { _ in done.signal() }
                if (try? proc.run()) != nil {
                    if done.wait(timeout: .now() + 1.5) != .success {
                        proc.terminate()
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.portalJumpGeneration == expectedGen else { return }
                    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                    if let win = targetWin {
                        AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
                        AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                    }
                }
            }
        }
    }

    private static func findRealChromePID() -> Int32? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["-eo", "pid=,args="]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var candidates: [(hasCustomProfile: Bool, pid: Int32)] = []
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let spaceIdx = line.firstIndex(of: " "),
                  let pid = Int32(line[..<spaceIdx]) else { continue }
            let cmd = String(line[line.index(after: spaceIdx)...])
            guard cmd.contains("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome") else { continue }
            if cmd.contains("--type=")
                || cmd.contains("--headless")
                || cmd.contains("--user-data-dir=/tmp/")
                || cmd.contains(".chrome-agent-profile")
                || cmd.contains("--remote-debugging-port=9223") {
                continue
            }
            candidates.append((cmd.contains("--user-data-dir="), pid))
        }
        candidates.sort { lhs, rhs in
            if lhs.hasCustomProfile != rhs.hasCustomProfile { return !lhs.hasCustomProfile }
            return lhs.pid < rhs.pid
        }
        return candidates.first?.pid
    }

    /// Local-only DistributedNotificationCenter hooks for clean desktop screenshot verification.
    private func installDebugNotificationHooks() {
        let dnc = DistributedNotificationCenter.default()
        let openInbox = dnc.addObserver(
            forName: Notification.Name("com.dyad.app.debug.openAgentInbox"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.agentInbox.openPopover(populateSampleIfEmpty: true)
        }
        let toggleCollapse = dnc.addObserver(
            forName: Notification.Name("com.dyad.app.debug.toggleAgentInboxCollapse"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.agentInbox.toggleCollapse()
        }
        let showTranslate = dnc.addObserver(
            forName: Notification.Name("com.dyad.app.debug.showTranslate"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let info = note.userInfo
            let source = (info?["source"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let translated = (info?["translated"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let lang = (info?["lang"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            self?.quickTranslate.showSample(
                source: (source?.isEmpty == false ? source! : "新的传感器固件已经完成低功耗测试，待机电流降至19微安，准备发版。"),
                translated: (translated?.isEmpty == false ? translated! : "The new sensor firmware has finished low-power testing — standby current dropped to 19 uA, ready to ship."),
                detectedLang: (lang?.isEmpty == false ? lang! : "zh-CN"),
                targetLang: "en"
            )
        }
        let showCoach = dnc.addObserver(
            forName: Notification.Name("com.dyad.app.debug.showCoach"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let rawRule = note.userInfo?["rule"] as? String
            let rule = rawRule.flatMap(CoachRuleID.init(rawValue:)) ?? .chromeToMessagesPaste
            self?.presentCoachTip(CoachTip(ruleID: rule), logTelemetry: false)
        }
        let showChord = dnc.addObserver(
            forName: Notification.Name("com.dyad.app.debug.showChordSheet"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.leaderChordSheet.show()
        }
        let dismissAll = dnc.addObserver(
            forName: Notification.Name("com.dyad.app.debug.dismissAll"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.agentInbox.closePopover(clearDebugSamples: true)
            self?.quickTranslate.hide()
            self?.focusAlertUI.hide()
            self?.leaderChordSheet.hide()
        }
        let syncArchives = dnc.addObserver(
            forName: Notification.Name("com.dyad.app.debug.syncArchives"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self else { return }
            let fullScan = (note.userInfo?["full_scan"] as? Bool) ?? false
            let runtimeDir = self.directory.appendingPathComponent("runtime", isDirectory: true)
            self.collectors?.syncArchivesNow(runtimeDirectory: runtimeDir, fullScan: fullScan)
        }
        debugObservers = [openInbox, toggleCollapse, showTranslate, showCoach, showChord, dismissAll, syncArchives]
    }
    @objc private func requestLocation() { locationManager.requestWhenInUseAuthorization() }
    @objc private func retryMetadata() { collectors.retryPermissions() }
    @objc private func openFolder() { NSWorkspace.shared.open(directory) }
    private func storageFailed(_ message: String) {
        if !storageInterrupted {
            resumeAfterStorageRecovery = !paused
            fputs("Dyad: storage failed: \(message); retrying every 30 seconds\n", stderr)
        }
        storageInterrupted = true
        paused = true; tracker.setPaused(true); keyboard.setAllowed(false)
        status.title = "Storage error: \(message)"
        pauseItem.title = "Resume recording"; statusTitle = "! Dyad"
    }
    @objc private func retryStorage() {
        guard writer.error != nil else { return }
        resumeAfterStorageRecovery = true
        writer.retry()
    }
    private func storageRecovered() {
        guard writer.error == nil else { return }
        storageInterrupted = false
        paused = !resumeAfterStorageRecovery
        tracker.setPaused(paused)
        pauseItem.title = paused ? "Resume recording" : "Pause recording"
        status.title = paused ? "Paused" : "Recording activity"
        updateInputIndicator()
        fputs("Dyad: storage recovered\n", stderr)
    }
    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Settings window (⌘,): same state and actions as the menu.
    func settingsContent() -> SettingsContent {
        let snapshot = recordingSnapshot()
        let info = Bundle.main.infoDictionary
        var content = SettingsContent(summary: snapshot.summary,
            lines: [status.title, collectorStatus.title, keyStatus.title, imuStatus.title, noiseStatus.title, notificationStatus.title],
            rows: permissionRows(snapshot), restartTitle: quitTitle, device: deviceName,
            folder: deviceFolder?.path ?? directory.path,
            version: SettingsText.version(short: info?["CFBundleShortVersionString"] as? String,
                                          build: info?["CFBundleVersion"] as? String, schema: Database.schemaVersion))
        content.keys = keysEnabled; content.mouse = mouseEnabled; content.paused = paused
        content.imu = UserDefaults.standard.bool(forKey: "recordIMU")
        content.noise = UserDefaults.standard.bool(forKey: "recordAmbientNoise")
        content.notifications = UserDefaults.standard.bool(forKey: "recordNotificationBanners")
        content.workflowCoach = UserDefaults.standard.bool(forKey: "showWorkflowCoachTips")
        content.leaderChords = UserDefaults.standard.bool(forKey: "enableLeaderChords")
        content.canPause = writer.error == nil
        content.showIcon = MenuBarIconSetting.isShown(.standard)
        content.dayStart = UserDefaults.standard.string(forKey: "dayStartTime") ?? "07:00"
        content.excludeGameMouse = UserDefaults.standard.object(forKey: "excludeGameMouse") as? Bool ?? true
        return content
    }
    func settingsWillRefresh() { refreshMenuStatus() }
    func settingsFix(_ id: PermissionRowID) {
        switch id {
        case .accessibility: requestAccessibility()
        case .inputMonitoring: inputSettings()
        case .fullDiskAccess: fullDiskAccessSettings()
        case .microphone: microphoneClicked()
        case .location: locationClicked()
        case .automation(let bundle): fixAutomation(bundle)
        }
    }
    func settingsToggleKeys() { toggleKeys() }
    func settingsToggleMouse() { toggleMouse() }
    func settingsToggleIMU() { toggleIMU() }
    func settingsToggleNoise() { toggleNoise() }
    func settingsTogglePause() { togglePause() }
    func settingsToggleNotifications() { toggleNotifications() }
    func settingsToggleWorkflowCoach() { toggleWorkflowCoach() }
    func settingsToggleLeaderChords() { toggleLeaderChords() }
    func settingsSetShowIcon(_ shown: Bool) { MenuBarIconSetting.set(shown, .standard); applyMenuBarIcon() }
    func settingsSetDayStart(_ start: String) {
        guard start.range(of: #"^([01]\d|2[0-3]):[0-5]\d$"#, options: .regularExpression) != nil else { return }
        UserDefaults.standard.set(start, forKey: "dayStartTime"); viewer.updateSettings()
    }
    func settingsSetExcludeGameMouse(_ excluded: Bool) {
        UserDefaults.standard.set(excluded, forKey: "excludeGameMouse"); viewer.updateSettings()
    }
    func settingsOpenTimeline() { openTimeline() }
    func settingsOpenFolder() { openFolder() }
    func settingsRetryMetadata() { retryMetadata() }
    func settingsRetryStorage() { retryStorage() }
    func settingsRestart() { quit() }

    // MARK: Onboarding / Setup & Permissions window
    func onboardingState() -> OnboardingState {
        let snapshot = recordingSnapshot()
        let fda = ScreenTimeArchive.hasFullDiskAccess()
        let rows = PermissionRows.all(
            accessibility: snapshot.accessibility,
            inputMonitoring: snapshot.inputMonitoring,
            location: locationState(),
            microphone: microphoneState(),
            fullDiskAccess: fda,
            automation: automationStates
        )
        return OnboardingModel.build(
            snapshot: snapshot,
            rows: rows,
            fullDiskAccess: fda,
            imuEnabled: UserDefaults.standard.bool(forKey: "recordIMU"),
            noiseEnabled: UserDefaults.standard.bool(forKey: "recordAmbientNoise"),
            locationState: locationState(),
            microphoneState: microphoneState(),
            automationStates: automationStates
        )
    }
    func onboardingWillRefresh() {
        tryReenableInputIfGranted()
        tracker.refresh()
        refreshMenuStatus()
    }
    func onboardingFix(_ id: PermissionRowID) { settingsFix(id) }
    func onboardingRevealApp() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }
    func onboardingRestart() { quit() }
    func onboardingSuppressAutoShow() -> Bool {
        UserDefaults.standard.bool(forKey: OnboardingModel.suppressAutoShowKey)
    }
    func onboardingSetSuppressAutoShow(_ suppress: Bool) {
        UserDefaults.standard.set(suppress, forKey: OnboardingModel.suppressAutoShowKey)
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard writer != nil else { return .terminateNow }
        for obs in debugObservers { DistributedNotificationCenter.default().removeObserver(obs) }
        debugObservers.removeAll()
        agentInbox.removeStatusItem(); quickTranslate.hide(); leaderChordSheet.hide(); focusAlertUI.hide()
        alfredEventWatcher?.stop(); agentHookWatcher?.stop(); notificationBanners?.stop(); cameraActivity?.stop(); displayEnvironment?.stop(); noise?.stop(); archives?.stop(); hotkeys?.stop(); portalHotkeys.stop(); collectors?.stop(); viewer?.stop(); tracker?.stop(); keyboard?.stop(); motion?.stop()
        writer.submit(Record(kind: .lifecycle, payload: "stop"))
        if let error = writer.finish() {
            // Error is already visible during capture; report unsuccessful final flush as well.
            fputs("Dyad: final flush failed: \(error)\n", stderr)
        }
        if lockFD >= 0 { close(lockFD); lockFD = -1 }
        return .terminateNow
    }
}

// Build/verification entry points never install event taps. Audio probing may request Bluetooth access.
if CommandLine.arguments.contains("--version") {
    let info = Bundle.main.infoDictionary
    let version = SettingsText.version(short: info?["CFBundleShortVersionString"] as? String,
                                       build: info?["CFBundleVersion"] as? String,
                                       schema: Database.schemaVersion)
    print("Dyad · \(version)")
} else if CommandLine.arguments.contains("--device-info") {
    // Read-only: reports this Mac's identity and data folder without creating anything.
    let device = DeviceIdentity.current()
    let root = DyadPaths.dataDirectory()
    let folder = root.appendingPathComponent(DeviceIdentity.devicesFolder).appendingPathComponent(device.directoryName(in: root))
    let info: [String: Any] = ["device_uuid": device.uuid, "device_name": device.name,
                               "computer_name": device.computerName ?? NSNull(), "local_host_name": device.localHostName ?? NSNull(),
                               "directory": folder.path, "schema": Database.schemaVersion]
    if let data = try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys]) {
        FileHandle.standardOutput.write(data); print("")
    }
} else if let index = CommandLine.arguments.firstIndex(of: "--probe-auxiliary-scheduler") {
    umask(0o077)
    NSApplication.shared.setActivationPolicy(.accessory)
    let args = CommandLine.arguments
    let seconds = index + 1 < args.count ? Int(args[index + 1]) ?? 30 : 30
    do { try CollectorBenchmark.runScheduler(seconds: min(60, max(6, seconds)), simulateNoDocumentPoll: args.contains("--simulate-no-document-poll")) }
    catch { fputs("Scheduler probe failed: \(error)\n", stderr); exit(1) }
} else if let index = CommandLine.arguments.firstIndex(of: "--describe-click-target") {
    // Read-only diagnostic: the click description the recorder would store. Nothing is
    // written; the caller needs Accessibility permission. Give a screen point (X Y), or a
    // bundle identifier to describe up to 400 elements of that app's focused window, which
    // also works while the window is covered.
    let args = Array(CommandLine.arguments[(index + 1)...])
    guard AXIsProcessTrusted() else { fputs("Accessibility permission is required\n", stderr); exit(1) }
    func report(_ described: ([String: Any], pid_t?), _ started: Stamp) {
        var (fields, pid) = described
        if let pid { fields["element_pid"] = pid }
        fields["query_ms"] = Double(Stamp.now().continuousNS - started.continuousNS) / 1e6
        if let payload = TelemetryJSON.encode(fields) { print(payload) }
    }
    if args.count == 2, let x = Double(args[0]), let y = Double(args[1]) {
        let started = Stamp.now()
        report(ClickTargetCollector.describe(x: x, y: y, started: started), started)
    } else if args.count == 1, let app = NSRunningApplication.runningApplications(withBundleIdentifier: args[0]).first {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.5)
        func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var result: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
        }
        var queue: [AXUIElement] = []
        if let window = value(root, kAXFocusedWindowAttribute) ?? value(root, kAXMainWindowAttribute),
           CFGetTypeID(window) == AXUIElementGetTypeID() {
            queue.append(unsafeBitCast(window, to: AXUIElement.self))
        }
        var described = 0, visited = 0
        while !queue.isEmpty, described < 400, visited < 20_000 {
            let element = queue.removeFirst()
            visited += 1
            let children = value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
            queue.append(contentsOf: children)
            // Leaves and near-leaves are what a hit test returns.
            guard children.count <= 2 else { continue }
            let started = Stamp.now()
            report(ClickTargetCollector.describe(element: element, started: started), started)
            described += 1
        }
    } else {
        fputs("Usage: --describe-click-target X Y | BUNDLE_ID\n", stderr); exit(1)
    }
} else if let index = CommandLine.arguments.firstIndex(of: "--run-hotkey") {
    // Replay slot 1–3 of the hotkey plan in the frontmost app (0 lists the slots), print the
    // result as JSON and exit. `--dry-run` finds the targets without acting; `--app BUNDLE_ID`
    // targets that app instead of the frontmost one, `--window TITLE` one of its windows by
    // title; `--plan FILE` reads another plan. `--keep-accessibility` leaves a Chromium app in
    // its full accessibility mode afterwards, so later web presses skip its two-second switch.
    umask(0o077)
    let args = CommandLine.arguments
    guard index + 1 < args.count, let slot = Int(args[index + 1]), (0...3).contains(slot) else {
        fputs("Usage: --run-hotkey 0|1|2|3 [--dry-run] [--keep-accessibility] [--app BUNDLE_ID] [--window TITLE] [--plan FILE]\n", stderr); exit(1)
    }
    func option(_ name: String) -> String? {
        guard let at = args.firstIndex(of: name), at + 1 < args.count else { return nil }
        return args[at + 1]
    }
    let result = HotkeyRunner.run(slot: slot, dryRun: args.contains("--dry-run"), bundleID: option("--app"), windowTitle: option("--window"),
                                  planURL: option("--plan").map { URL(fileURLWithPath: $0) },
                                  keepAccessibility: args.contains("--keep-accessibility"))
    // Runs against another plan are experiments, not use of the real one.
    if option("--plan") == nil { HotkeyRunner.log(result) }
    if let payload = TelemetryJSON.encode(result) { print(payload) }
    exit(result["ok"] as? Bool == true ? 0 : 2)
} else if let index = CommandLine.arguments.firstIndex(of: "--benchmark-collectors") {
    umask(0o077)
    NSApplication.shared.setActivationPolicy(.accessory)
    let args = CommandLine.arguments
    let rounds = index + 1 < args.count ? Int(args[index + 1]) ?? 20 : 20
    guard (3...60).contains(rounds) else { fputs("Collector benchmark duration must be 3–60 seconds\n", stderr); exit(1) }
    do { try CollectorBenchmark.run(rounds: rounds) }
    catch { fputs("Collector benchmark failed: \(error)\n", stderr); exit(1) }
} else if let index = CommandLine.arguments.firstIndex(of: "--probe-imu") {
    // Finite sensor/storage benchmark, independent of the running recorder and its live data.
    umask(0o077)
    let args = CommandLine.arguments
    let seconds = index + 1 < args.count ? Double(args[index + 1]) ?? 15 : 15
    guard seconds >= 1 && seconds <= 60 else { fputs("Probe duration must be 1–60 seconds\n", stderr); exit(1) }
    do {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DyadIMUProbe-\(UUID().uuidString)")
        let writer = try EventWriter(directory: folder)
        let motion = IMUCollector(writer: writer)
        motion.onStatus = { fputs("\($0)\n", stderr) }
        var before = rusage(); getrusage(RUSAGE_SELF, &before)
        let started = Date()
        motion.setAllowed(true); motion.start()
        if args.contains("--check-imu-gates") {
            // Exercise both pause and the persisted recording toggle without desktop input capture.
            for (fraction, action) in [(0.2, 0), (0.4, 1), (0.6, 2), (0.8, 3)] {
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds * fraction) {
                    switch action {
                    case 0: motion.setAllowed(false)
                    case 1: motion.setAllowed(true)
                    case 2: motion.setEnabled(false)
                    default: motion.setEnabled(true)
                    }
                }
            }
        }
        RunLoop.main.run(until: started.addingTimeInterval(seconds))
        motion.stop()
        if let error = writer.finish() { throw StorageError(error) }
        var after = rusage(); getrusage(RUSAGE_SELF, &after)
        func cpu(_ usage: rusage) -> Double {
            Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) +
                Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        }
        let elapsed = Date().timeIntervalSince(started)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        let bytes = try files.reduce(0) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        let result: [String: Any] = ["directory": folder.path, "elapsed_s": elapsed,
            "cpu_percent_one_core": (cpu(after) - cpu(before)) / elapsed * 100, "bytes": bytes]
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])); print("")
    } catch { fputs("IMU probe failed: \(error)\n", stderr); exit(1) }
} else if CommandLine.arguments.contains("--import-screentime") {
    // Explicit one-shot read-only CoreDuet / iPhone Screen Time archive refresh.
    umask(0o077)
    do {
        let device = DeviceIdentity.current()
        let root = DyadPaths.dataDirectory()
        let destination = try device.directory(in: root).appendingPathComponent("phone/screentime.sqlite")
        let fullScan = CommandLine.arguments.contains("--full-scan")
        let report = try ScreenTimeArchive.sync(destination: destination, device: device, fullScan: fullScan)
        FileHandle.standardOutput.write(try JSONEncoder().encode(report)); print("")
    } catch {
        fputs("Screen Time import failed: \(error)\n", stderr); exit(1)
    }
} else if CommandLine.arguments.contains("--probe-biome") {
    // Strictly read-only diagnostic summary of ~/Library/Biome/streams/restricted/.
    do {
        let biomeRoot: URL
        if let idx = CommandLine.arguments.firstIndex(of: "--biome-root"), idx + 1 < CommandLine.arguments.count {
            biomeRoot = URL(fileURLWithPath: CommandLine.arguments[idx + 1], isDirectory: true)
        } else {
            biomeRoot = BiomeScreenTimeArchive.defaultRoot
        }
        let report = BiomeScreenTimeArchive.probe(root: biomeRoot)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(report)); print("")
    } catch {
        fputs("Biome probe failed: \(error)\n", stderr); exit(1)
    }
} else if CommandLine.arguments.contains("--import-biome") {
    // Explicit one-shot read-only Apple Biome SEGB Screen Time archive refresh.
    umask(0o077)
    do {
        let device = DeviceIdentity.current()
        let appSupport = DyadPaths.dataDirectory()
        let destination = try device.directory(in: appSupport).appendingPathComponent("phone/screentime.sqlite")
        let fullScan = CommandLine.arguments.contains("--full-scan")
        let biomeRoot: URL
        if let idx = CommandLine.arguments.firstIndex(of: "--biome-root"), idx + 1 < CommandLine.arguments.count {
            biomeRoot = URL(fileURLWithPath: CommandLine.arguments[idx + 1], isDirectory: true)
        } else {
            biomeRoot = BiomeScreenTimeArchive.defaultRoot
        }
        let report = try BiomeScreenTimeArchive.sync(root: biomeRoot, destination: destination, device: device, fullScan: fullScan)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(report)); print("")
    } catch {
        fputs("Biome Screen Time import failed: \(error)\n", stderr); exit(1)
    }
} else if CommandLine.arguments.contains("--import-calendar") {
    // Explicit one-shot read-only scoped Apple Calendar archive refresh.
    umask(0o077)
    do {
        let device = DeviceIdentity.current()
        let appSupport = DyadPaths.dataDirectory()
        let destination = try device.directory(in: appSupport).appendingPathComponent("calendar/calendar.sqlite")
        let fullScan = CommandLine.arguments.contains("--full-scan")
        let allowlist = CalendarAllowlistSetting.calendars(.standard)
        let report = try CalendarArchive.sync(destination: destination, device: device, allowlist: allowlist, fullScan: fullScan)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(report)); print("")
    } catch {
        fputs("Calendar import failed: \(error)\n", stderr); exit(1)
    }
} else if CommandLine.arguments.contains("--import-chrome") {
    // Explicit one-shot read-only incremental Chrome History archive refresh.
    umask(0o077)
    do {
        let device = DeviceIdentity.current()
        let appSupport = DyadPaths.dataDirectory()
        let destination = try device.directory(in: appSupport).appendingPathComponent("browser/chrome_history.sqlite")
        let fullScan = CommandLine.arguments.contains("--full-scan")
        let report = try ChromeHistoryArchive.sync(destination: destination, device: device, fullScan: fullScan)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(report)); print("")
    } catch {
        fputs("Chrome History import failed: \(error)\n", stderr); exit(1)
    }
} else if CommandLine.arguments.contains("--import-bee") {
    // Explicit one-shot Bee (by Amazon) wearable archive refresh via official Bee CLI.
    umask(0o077)
    do {
        let args = CommandLine.arguments
        let device = DeviceIdentity.current()
        let appSupport = DyadPaths.dataDirectory()
        let destination = try device.directory(in: appSupport).appendingPathComponent("bee/bee.sqlite")
        let fullScan = args.contains("--full-scan")
        let drainAll = args.contains("--all")
        let noTranscript = args.contains("--no-transcript")
        let noLocations = args.contains("--no-locations")
        let configURL: URL
        if let idx = args.firstIndex(of: "--config"), idx + 1 < args.count {
            configURL = URL(fileURLWithPath: args[idx + 1])
        } else {
            configURL = appSupport.appendingPathComponent("runtime/bee-config.json")
        }
        let cliPathOverride: String?
        if let idx = args.firstIndex(of: "--cli-path"), idx + 1 < args.count {
            cliPathOverride = args[idx + 1]
        } else {
            cliPathOverride = nil
        }
        let timeBudget: TimeInterval
        if let idx = args.firstIndex(of: "--time-budget"), idx + 1 < args.count,
           let parsed = Double(args[idx + 1]), parsed > 0 {
            timeBudget = parsed
        } else {
            timeBudget = 30.0
        }
        let config = BeeArchive.loadConfig(
            configURL: configURL,
            cliPathOverride: cliPathOverride,
            includeTranscriptsOverride: noTranscript ? false : nil,
            includeLocationsOverride: noLocations ? false : nil
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var nextFull = fullScan
        var lastReport: BeeArchive.Report?
        let maxPasses = drainAll ? 200 : 1
        for _ in 0..<maxPasses {
            let report = try BeeArchive.sync(
                config: config,
                destination: destination,
                device: device,
                timeBudget: timeBudget,
                fullScan: nextFull
            )
            lastReport = report
            nextFull = false
            if !report.hasMore || report.status != "imported" { break }
        }
        if let lastReport {
            FileHandle.standardOutput.write(try encoder.encode(lastReport)); print("")
        }
    } catch {
        fputs("Bee import failed: \(error)\n", stderr); exit(1)
    }
} else if CommandLine.arguments.contains("--import-granola") {
    // Explicit one-shot Granola archive refresh (official Public API v1 + CSV/Markdown export folders).
    umask(0o077)
    do {
        let args = CommandLine.arguments
        let device = DeviceIdentity.current()
        let appSupport = DyadPaths.dataDirectory()
        let destination = try device.directory(in: appSupport).appendingPathComponent("granola/notes.sqlite")
        let fullScan = args.contains("--full-scan")
        let noTranscript = args.contains("--no-transcript")
        let configURL: URL
        if let idx = args.firstIndex(of: "--config"), idx + 1 < args.count {
            configURL = URL(fileURLWithPath: args[idx + 1])
        } else {
            configURL = appSupport.appendingPathComponent("runtime/granola-config.json")
        }
        var extraExportDirs: [URL] = []
        var i = 0
        while i < args.count {
            if args[i] == "--export-dir", i + 1 < args.count {
                extraExportDirs.append(URL(fileURLWithPath: args[i + 1], isDirectory: true))
                i += 2
            } else {
                i += 1
            }
        }
        let config = GranolaArchive.loadConfig(
            configURL: configURL,
            extraExportDirs: extraExportDirs,
            includeTranscriptOverride: noTranscript ? false : nil
        )
        let report = try GranolaArchive.sync(
            config: config,
            destination: destination,
            device: device,
            fullScan: fullScan
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(report)); print("")
    } catch {
        let cfg = GranolaArchive.loadConfig()
        fputs("Granola import failed: \(GranolaArchive.redactToken(String(describing: error), token: cfg.apiKey))\n", stderr); exit(1)
    }
} else if CommandLine.arguments.contains("--import-imessage") {
    // Explicit one-shot read-only incremental iMessage archive refresh.
    umask(0o077)
    do {
        let device = DeviceIdentity.current()
        let appSupport = DyadPaths.dataDirectory()
        let destination = try device.directory(in: appSupport).appendingPathComponent("messages/imessage.sqlite")
        let fullScan = CommandLine.arguments.contains("--full-scan")
        let report = try IMessageArchive.sync(destination: destination, device: device, fullScan: fullScan)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(report)); print("")
    } catch {
        fputs("iMessage import failed: \(error)\n", stderr); exit(1)
    }
} else if CommandLine.arguments.contains("--import-wispr") {
    // Explicit one-shot archive refresh; no event taps or microphone/Automation access.
    umask(0o077)
    do {
        let device = DeviceIdentity.current()
        let root = DyadPaths.dataDirectory()
        let destination = try device.directory(in: root).appendingPathComponent("wispr/history.sqlite")
        let fullScan = CommandLine.arguments.contains("--full-scan")
        let report = try WisprArchive.sync(destination: destination, device: device, fullScan: fullScan)
        FileHandle.standardOutput.write(try JSONEncoder().encode(report)); print("")
    } catch {
        fputs("Wispr history import failed: \(error)\n", stderr); exit(1)
    }
} else if let index = CommandLine.arguments.firstIndex(of: "--probe-notification-origin") {
    guard index + 1 < CommandLine.arguments.count else { fputs("Provide an app label\n", stderr); exit(1) }
    NSApplication.shared.setActivationPolicy(.accessory)
    let collector = NotificationBannerCollector()
    collector.start()
    var fields: [String: Any] = ["status": "unknown"]
    if let origin = collector.probeOrigin(label: CommandLine.arguments[index + 1]) {
        fields = ["status": "resolved", "app": origin.name, "bundle_id": origin.bundleID,
                  "app_running": !NSRunningApplication.runningApplications(withBundleIdentifier: origin.bundleID).isEmpty]
    }
    if let line = TelemetryJSON.encode(fields) { print(line) }
    collector.stop()
} else if CommandLine.arguments.contains("--test-notification-banner") {
    // Local fixture only; never asks for or changes notification authorization.
    NSApplication.shared.setActivationPolicy(.accessory)
    let center = UNUserNotificationCenter.current()
    center.getNotificationSettings { settings in
        guard settings.authorizationStatus == .authorized else {
            print("Test banner skipped: no existing notification permission"); fflush(stdout); return
        }
        let content = UNMutableNotificationContent()
        content.title = "Dyad banner logging test"
        content.body = "Local test notification"
        let request = UNNotificationRequest(identifier: "dyad-banner-test-" + UUID().uuidString, content: content, trigger: nil)
        center.add(request) { error in
            print(error.map { "Test banner error: " + $0.localizedDescription } ?? "Local test notification submitted (appearance depends on macOS settings)")
            fflush(stdout)
        }
    }
    RunLoop.main.run(until: Date().addingTimeInterval(3))
} else if let index = CommandLine.arguments.firstIndex(of: "--probe-notification-banners") {
    let args = CommandLine.arguments
    let seconds = index + 1 < args.count ? Double(args[index + 1]) ?? 60 : 60
    guard seconds >= 1 && seconds <= 600 else { fputs("Banner probe duration must be 1–600 seconds\n", stderr); exit(1) }
    NSApplication.shared.setActivationPolicy(.accessory)
    let collector = NotificationBannerCollector()
    collector.onSample = { fields in
        if let line = TelemetryJSON.encode(fields) { print(line); fflush(stdout) }
    }
    collector.start(); collector.setAllowed(true)
    if args.contains("--check-banner-gates") {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds / 4) { collector.setAllowed(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds * 3 / 4) { collector.setAllowed(true) }
    }
    RunLoop.main.run(until: Date().addingTimeInterval(seconds)); collector.stop()
} else if let index = CommandLine.arguments.firstIndex(of: "--probe-display-environment") {
    let args = CommandLine.arguments
    let seconds = index + 1 < args.count ? Double(args[index + 1]) ?? 15 : 15
    guard seconds >= 1 && seconds <= 120 else { fputs("Display probe duration must be 1–120 seconds\n", stderr); exit(1) }
    NSApplication.shared.setActivationPolicy(.accessory)
    let collector = DisplayEnvironmentCollector()
    collector.onSample = { fields in
        if let line = TelemetryJSON.encode(fields) { print(line); fflush(stdout) }
    }
    collector.setAllowed(true)
    if args.contains("--check-display-gates") {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds / 4) { collector.setAllowed(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds * 3 / 4) { collector.setAllowed(true) }
    }
    RunLoop.main.run(until: Date().addingTimeInterval(seconds)); collector.stop()
} else if let index = CommandLine.arguments.firstIndex(of: "--ambient-noise-worker") {
    let args = CommandLine.arguments
    guard index + 1 < args.count, let parent = Int32(args[index + 1]) else { exit(2) }
    AmbientNoiseWorker.run(parentPID: parent)
} else if let index = CommandLine.arguments.firstIndex(of: "--probe-noise") {
    let args = CommandLine.arguments
    let seconds = index + 1 < args.count ? Double(args[index + 1]) ?? 65 : 65
    guard seconds >= 1 && seconds <= 185 else { fputs("Noise probe duration must be 1–185 seconds\n", stderr); exit(1) }
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
        fputs("Noise probe needs existing Microphone permission\n", stderr); exit(2)
    }
    let meter = AmbientNoiseCollector()
    let outputLock = NSLock()
    meter.onSample = { fields in
        guard let line = TelemetryJSON.encode(fields) else { return }
        outputLock.lock(); print(line); fflush(stdout); outputLock.unlock()
    }
    meter.onStatus = { text in fputs("\(text)\n", stderr) }
    meter.setAllowed(true); meter.setEnabled(true)
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    meter.stop()
} else if CommandLine.arguments.contains("--probe-environment") {
    let fields: [String: Any] = ["ambient_light": AmbientLightSnapshot().read(),
                               "fan_speed": FanSpeedReader().readSnapshot(),
                               "audio_activity": AudioActivitySnapshot.read(),
                               "battery": BatterySnapshot.read()]
    if let line = TelemetryJSON.encode(fields) { print(line) }
} else if CommandLine.arguments.contains("--probe-audio") {
    NSApplication.shared.setActivationPolicy(.accessory)
    let audio = AudioSnapshot()
    for _ in 0..<5 {
        if let line = TelemetryJSON.encode(audio.read()) { print(line) }
        Thread.sleep(forTimeInterval: 1)
    }
} else if CommandLine.arguments.contains("--probe-spotify") {
    NSApplication.shared.setActivationPolicy(.accessory)
    SpotifyDiagnostics.run()
} else if CommandLine.arguments.contains("--metadata-helper") {
    signal(SIGTERM, SIG_DFL); signal(SIGINT, SIG_DFL)
    // The recorder opts into regular activation; its child must stay out of Dock / Cmd-Tab.
    NSApplication.shared.setActivationPolicy(.accessory)
    MetadataHelper.run()
} else if CommandLine.arguments.contains("--app-icons") {
    NSApplication.shared.setActivationPolicy(.accessory)
    let input = FileHandle.standardInput.readDataToEndOfFile()
    let paths = (try? JSONSerialization.jsonObject(with: input)) as? [String] ?? []
    var icons: [String: String] = [:]
    for path in paths.prefix(64) where path.hasSuffix(".app") && FileManager.default.fileExists(atPath: path) {
        autoreleasepool {
            let icon = NSWorkspace.shared.icon(forFile: path)
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return }
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
            icon.draw(in: NSRect(x: 0, y: 0, width: 32, height: 32), from: .zero, operation: .copy, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            if let png = bitmap.representation(using: .png, properties: [:]) {
                icons[path] = "data:image/png;base64," + png.base64EncodedString()
            }
        }
    }
    if let output = try? JSONSerialization.data(withJSONObject: icons) { FileHandle.standardOutput.write(output) }
} else {
    umask(0o077)
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
