import AppKit
import CoreWLAN
import Darwin
import DyadCore
import AudioDeviceBridge

final class AuxiliaryCollectors {
    private let writer: EventWriter
    private let tracker: WindowTracker
    private let metadataQueue = DispatchQueue(label: "Dyad.metadata", qos: .utility)
    private let networkQueue = DispatchQueue(label: "Dyad.network", qos: .utility)
    private let environmentQueue = DispatchQueue(label: "Dyad.environment", qos: .utility)
    private let ambientLight = AmbientLightSnapshot()
    private let systemState = SystemStateCollector()
    private let fanSpeed: FanSpeedReader
    private let wisprQueue = DispatchQueue(label: "Dyad.wispr-history", qos: .utility)
    private let wisprDestination: URL
    private let screenTimeQueue = DispatchQueue(label: "Dyad.screen-time", qos: .utility)
    private let screenTimeDestination: URL
    private let calendarQueue = DispatchQueue(label: "Dyad.calendar", qos: .utility)
    private let calendarDestination: URL
    private let chromeHistoryQueue = DispatchQueue(label: "Dyad.chrome-history", qos: .utility)
    private let chromeHistoryDestination: URL
    private let granolaQueue = DispatchQueue(label: "Dyad.granola", qos: .utility)
    private let granolaDestination: URL
    private let granolaConfigURL: URL
    private let beeQueue = DispatchQueue(label: "Dyad.bee", qos: .utility)
    private let beeDestination: URL
    private let beeConfigURL: URL
    private let imessageQueue = DispatchQueue(label: "Dyad.imessage", qos: .utility)
    private let imessageDestination: URL
    private let aiPromptsQueue = DispatchQueue(label: "Dyad.ai-prompts", qos: .utility)
    private let aiPromptsDestination: URL
    private let device: DeviceIdentity
    private let documentPollingOverride: Bool?
    private var wisprBusy = false
    private var nextWispr = Date.distantPast
    private var screenTimeBusy = false
    private var nextScreenTime = Date.distantPast
    private var lastScreenTimeStatus: String?
    private var lastScreenTimeDeniedLoggedAt = Date.distantPast
    private var biomeBusy = false
    private var nextBiome = Date.distantPast
    private var lastBiomeStatus: String?
    private var lastBiomeDeniedLoggedAt = Date.distantPast
    private var calendarBusy = false
    private var nextCalendar = Date.distantPast
    private var lastCalendarStatus: String?
    private var lastCalendarDeniedLoggedAt = Date.distantPast
    private var chromeHistoryBusy = false
    private var nextChromeHistory = Date.distantPast
    private var granolaBusy = false
    private var nextGranola = Date.distantPast
    private var lastGranolaStatus: String?
    private var lastGranolaUnconfiguredLoggedAt = Date.distantPast
    private var beeBusy = false
    private var nextBee = Date.distantPast
    private var lastBeeStatus: String?
    private var lastBeeUnreadyLoggedAt = Date.distantPast
    private var imessageBusy = false
    private var nextIMessage = Date.distantPast
    private var lastIMessageStatus: String?
    private var lastIMessageDeniedLoggedAt = Date.distantPast
    private var aiPromptsBusy = false
    private var nextAIPrompts = Date.distantPast
    private var lastAIPromptsStatus: String?
    private var lastAIPromptsMissingLoggedAt = Date.distantPast
    private var timer: Timer?
    private var running = false
    private var nextForeground = Date.distantPast
    private var pendingMetadata: (([String: Any]?) -> Void)?
    private var spotifyObserver: NSObjectProtocol?
    private var spotifyWorkspaceObservers: [NSObjectProtocol] = []
    private var spotifyNeedsSample = true
    private var nextSpotifyRetry: Date?
    private var spotifyUnavailable = false
    private var listeningAllowed: Bool?
    private var audioChanges = MetadataChangeFilter()
    private var spotifyChanges = MetadataChangeFilter()
    private var batteryFilter = BatteryObservationFilter()
    private var systemStateFilter = EnvironmentObservationFilter(confirmationIntervalMS: 300_000)
    private var metadataBusy = false
    private var networkBusy = false
    private var lastMinute: Int64 = -1
    private var healthScheduler = IdleHealthScheduler()
    private var collectorsGateAllowed: Bool?
    private var envGeneration = 0
    private var lastDiskSlot: Int64 = -1
    private var nextMetadata = Date.distantPast
    private var generation = 0
    private var helper: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var timeout: DispatchWorkItem?
    private var lastHealth = ""
    private var requestMetadataPermissions = false
    private var changes = MetadataChangeFilter()
    private var lastContextIdentity = ""
    var onHealth: ((String) -> Void)?
    /// Notifies lightweight in-memory consumers (e.g. Focus HUD) whenever a live browser URL is observed.
    var onURLObserved: ((String, String?, String?, String?, Int64) -> Void)?
    // Finite diagnostic hooks; unset during normal recording.
    var onScheduledWake: (() -> Void)?
    var onMetadataRequest: (() -> Void)?
    /// Last metadata sample's health, for the menu's status line (true until the first sample).
    var urlCollectorHealthy: Bool { lastHealth.isEmpty || lastHealth == "URL/Spotify collectors running" }

    init(writer: EventWriter, tracker: WindowTracker, deviceDirectory: URL, device: DeviceIdentity, documentPollingOverride: Bool? = nil, fanSpeed: FanSpeedReader = FanSpeedReader()) {
        self.writer = writer; self.tracker = tracker; self.device = device
        self.documentPollingOverride = documentPollingOverride; self.fanSpeed = fanSpeed
        wisprDestination = deviceDirectory.appendingPathComponent("wispr/history.sqlite")
        screenTimeDestination = deviceDirectory.appendingPathComponent("phone/screentime.sqlite")
        calendarDestination = deviceDirectory.appendingPathComponent("calendar/calendar.sqlite")
        chromeHistoryDestination = deviceDirectory.appendingPathComponent("browser/chrome_history.sqlite")
        granolaDestination = deviceDirectory.appendingPathComponent("granola/notes.sqlite")
        beeDestination = deviceDirectory.appendingPathComponent("bee/bee.sqlite")
        imessageDestination = deviceDirectory.appendingPathComponent("messages/imessage.sqlite")
        aiPromptsDestination = deviceDirectory.appendingPathComponent("prompts/prompts.sqlite")
        let runtimeDirectory = deviceDirectory
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("runtime", isDirectory: true)
        granolaConfigURL = runtimeDirectory.appendingPathComponent("granola-config.json")
        beeConfigURL = runtimeDirectory.appendingPathComponent("bee-config.json")
        if let beeState = BeeArchive.readSyncState(at: beeDestination),
           beeState.isBackfillComplete,
           let lastSyncMS = beeState.lastSyncMS {
            let nextDue = Date(timeIntervalSince1970: Double(lastSyncMS) / 1000.0 + 24 * 3600)
            if nextDue > Date() {
                nextBee = nextDue
            }
        }
    }
    func start() {
        spotifyObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.spotify.client.PlaybackStateChanged"), object: nil, queue: .main
        ) { [weak self] note in
            guard let self, self.tracker.collectorsAllowed, self.writer.error == nil else { return }
            if let playback = SpotifyNotification.playback(note.userInfo ?? [:]) {
                self.spotifyUnavailable = false
                self.nextSpotifyRetry = nil
                self.recordSpotify(["spotify": playback, "spotify_source": "distributed_notification"], stamp: .now())
            } else { self.requestSpotifySample() }
        }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            spotifyWorkspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == "com.spotify.client" else { return }
                self?.requestSpotifySample()
            })
        }
        running = true
        tick()
    }
    func stop() {
        running = false; generation += 1; envGeneration += 1
        collectorsGateAllowed = nil; healthScheduler.reset(); metadataBusy = false
        timer?.invalidate(); timer = nil
        timeout?.cancel(); timeout = nil; helper?.terminate(); helper = nil
        pendingMetadata = nil
        if let spotifyObserver { DistributedNotificationCenter.default().removeObserver(spotifyObserver) }
        spotifyObserver = nil
        spotifyWorkspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        spotifyWorkspaceObservers.removeAll()
    }
    func retryPermissions() {
        requestMetadataPermissions = true
        nextMetadata = .distantPast
        tick()
    }
    /// Headless on-demand refresh of passive local archives (Screen Time, Biome, Calendar, Chrome History).
    /// Runs strictly on existing background archive queues and writes a compact JSON diagnostic report
    /// to `<runtimeDirectory>/archive-sync-status.json` so live FDA-authorized verification works even while locked.
    func syncArchivesNow(runtimeDirectory: URL, fullScan: Bool = false) {
        let stDest = screenTimeDestination
        let calDest = calendarDestination
        let chromeDest = chromeHistoryDestination
        let granolaDest = granolaDestination
        let granolaCfgURL = runtimeDirectory.appendingPathComponent("granola-config.json")
        let beeDest = beeDestination
        let beeCfgURL = runtimeDirectory.appendingPathComponent("bee-config.json")
        let dev = device
        let allowlist = CalendarAllowlistSetting.calendars(.standard)
        let group = DispatchGroup()
        let lock = NSLock()
        var summary: [String: Any] = [
            "started_ms": Stamp.now().epochMS,
            "full_scan": fullScan,
            "collectors_allowed": tracker.collectorsAllowed,
            "inactive_reason": tracker.inactiveReason ?? NSNull(),
        ]
        func encodeObject<T: Encodable>(_ value: T) -> Any {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(value),
                  let obj = try? JSONSerialization.jsonObject(with: data) else {
                return String(describing: value)
            }
            return obj
        }

        group.enter()
        screenTimeQueue.async {
            var stResult: [String: Any] = [:]
            do {
                let r = try ScreenTimeArchive.sync(destination: stDest, device: dev, fullScan: fullScan)
                stResult = ["ok": true, "report": encodeObject(r)]
            } catch {
                stResult = ["ok": false, "error": String(describing: error)]
            }

            let probe = BiomeScreenTimeArchive.probe()
            var biomeReports: [Any] = []
            var biomeError: String?
            var biomeFull = fullScan
            for _ in 0..<6 {
                do {
                    let r = try BiomeScreenTimeArchive.sync(destination: stDest, device: dev, timeBudget: 10.0, fullScan: biomeFull)
                    biomeReports.append(encodeObject(r))
                    biomeFull = false
                    if !r.hasMore { break }
                } catch {
                    biomeError = String(describing: error)
                    break
                }
            }

            lock.lock()
            summary["screen_time"] = stResult
            summary["biome_probe"] = encodeObject(probe)
            summary["biome_batches"] = biomeReports
            if let biomeError { summary["biome_error"] = biomeError }
            lock.unlock()
            group.leave()
        }

        group.enter()
        calendarQueue.async {
            var calReports: [Any] = []
            var calError: String?
            var calFull = fullScan
            for _ in 0..<6 {
                do {
                    let r = try CalendarArchive.sync(destination: calDest, device: dev, allowlist: allowlist, timeBudget: 10.0, fullScan: calFull)
                    calReports.append(encodeObject(r))
                    calFull = false
                    if !r.hasMore { break }
                } catch {
                    calError = String(describing: error)
                    break
                }
            }
            lock.lock()
            summary["calendar_batches"] = calReports
            if let calError { summary["calendar_error"] = calError }
            lock.unlock()
            group.leave()
        }

        group.enter()
        chromeHistoryQueue.async {
            var chromeReports: [Any] = []
            var chromeError: String?
            var chromeFull = fullScan
            for _ in 0..<6 {
                do {
                    let r = try ChromeHistoryArchive.sync(destination: chromeDest, device: dev, timeBudget: 10.0, fullScan: chromeFull)
                    chromeReports.append(encodeObject(r))
                    chromeFull = false
                    if !r.hasMore { break }
                } catch {
                    chromeError = String(describing: error)
                    break
                }
            }
            lock.lock()
            summary["chrome_history_batches"] = chromeReports
            if let chromeError { summary["chrome_history_error"] = chromeError }
            lock.unlock()
            group.leave()
        }

        group.enter()
        granolaQueue.async {
            var granolaReports: [Any] = []
            var granolaError: String?
            var granolaFull = fullScan
            let cfg = GranolaArchive.loadConfig(configURL: granolaCfgURL)
            for _ in 0..<12 {
                do {
                    let r = try GranolaArchive.sync(
                        config: cfg,
                        destination: granolaDest,
                        device: dev,
                        timeBudget: 10.0,
                        fullScan: granolaFull
                    )
                    granolaReports.append(encodeObject(r))
                    granolaFull = false
                    if !r.hasMore || r.status != "imported" { break }
                } catch {
                    granolaError = GranolaArchive.redactToken(String(describing: error), token: cfg.apiKey)
                    break
                }
            }
            lock.lock()
            summary["granola_batches"] = granolaReports
            if let granolaError { summary["granola_error"] = granolaError }
            lock.unlock()
            group.leave()
        }

        let imessageDest = imessageDestination
        group.enter()
        imessageQueue.async {
            var imessageReports: [Any] = []
            var imessageError: String?
            var imessageFull = fullScan
            for _ in 0..<32 {
                do {
                    let r = try IMessageArchive.sync(
                        destination: imessageDest,
                        device: dev,
                        timeBudget: 5.0,
                        fullScan: imessageFull
                    )
                    imessageReports.append(encodeObject(r))
                    imessageFull = false
                    if !r.hasMore || r.status != "imported" { break }
                } catch {
                    imessageError = String(describing: error)
                    break
                }
            }
            lock.lock()
            summary["imessage_batches"] = imessageReports
            if let imessageError { summary["imessage_error"] = imessageError }
            lock.unlock()
            group.leave()
        }

        group.enter()
        beeQueue.async {
            var beeReports: [Any] = []
            var beeError: String?
            var beeFull = fullScan
            let cfg = BeeArchive.loadConfig(configURL: beeCfgURL)
            for _ in 0..<16 {
                do {
                    let r = try BeeArchive.sync(
                        config: cfg,
                        destination: beeDest,
                        device: dev,
                        timeBudget: 15.0,
                        fullScan: beeFull
                    )
                    beeReports.append(encodeObject(r))
                    beeFull = false
                    if !r.hasMore || r.status != "imported" { break }
                } catch {
                    beeError = String(describing: error)
                    break
                }
            }
            lock.lock()
            summary["bee_batches"] = beeReports
            if let beeError { summary["bee_error"] = beeError }
            lock.unlock()
            group.leave()
        }

        let aiPromptsDest = aiPromptsDestination
        group.enter()
        aiPromptsQueue.async {
            var promptReports: [Any] = []
            var promptError: String?
            var promptFull = fullScan
            for _ in 0..<8 {
                do {
                    let r = try AIPromptArchive.sync(
                        destination: aiPromptsDest,
                        device: dev,
                        timeBudget: 5.0,
                        fullScan: promptFull
                    )
                    promptReports.append(encodeObject(r))
                    promptFull = false
                    if !r.hasMore || r.status != "imported" { break }
                } catch {
                    promptError = String(describing: error)
                    break
                }
            }
            lock.lock()
            summary["ai_prompts_batches"] = promptReports
            if let promptError { summary["ai_prompts_error"] = promptError }
            lock.unlock()
            group.leave()
        }

        group.notify(queue: DispatchQueue.global(qos: .utility)) {
            lock.lock()
            summary["completed_ms"] = Stamp.now().epochMS
            let finalSummary = summary
            lock.unlock()
            do {
                try FileManager.default.createDirectory(at: runtimeDirectory, withIntermediateDirectories: true)
                let data = try JSONSerialization.data(withJSONObject: finalSummary, options: [.prettyPrinted, .sortedKeys])
                let target = runtimeDirectory.appendingPathComponent("archive-sync-status.json")
                try data.write(to: target, options: .atomic)
                chmod(target.path, 0o600)
            } catch {
                fputs("Failed to write archive-sync-status.json: \(error)\n", stderr)
            }
        }
    }
    /// Directly invoked when WindowTracker's collection gate changes so AuxiliaryCollectors
    /// never stays stalled waiting for a distinct window change after wake or storage recovery.
    /// Edge-triggered on `collectorsGateAllowed` so 30s `WindowTracker.refresh()` calls never
    /// reset `healthScheduler` or starve idle `system_health` / Bluetooth / Focus sampling.
    func setAllowed(_ allowed: Bool) {
        guard running else { return }
        syncListeningGate()
        let transitioned = healthScheduler.setAllowed(allowed) || (collectorsGateAllowed != allowed)
        collectorsGateAllowed = allowed
        guard transitioned else { return }
        envGeneration += 1
        if allowed {
            nextMetadata = min(nextMetadata, Date())
            tick()
        } else {
            systemStateFilter = EnvironmentObservationFilter(confirmationIntervalMS: 300_000)
            environmentQueue.async { [weak self] in self?.systemState.reset() }
            scheduleTick()
        }
    }
    /// Native AX / focus notifications trigger immediate checks; the timer is a fallback.
    func contextChanged(_ context: WindowContext) {
        guard running else { return }
        syncListeningGate()
        defer { scheduleTick() }
        let identity = "\(context.pid ?? 0):\(context.windowToken ?? 0):\(context.document ?? ""):\(context.state)"
        guard identity != lastContextIdentity else { return }
        lastContextIdentity = identity
        guard tracker.collectorsAllowed else { return }
        // A new foreground context must not inherit another app's next deadline.
        nextMetadata = min(nextMetadata, Date())
        if BrowserSupport.browserIDs.contains(context.bundleID ?? ""),
           let url = context.document, !url.isEmpty {
            let stamp = Stamp.now()
            var fields: [String: Any] = ["url": url, "url_source": "ax_document_notification",
                "document_status": "ok", "stale": false, "sample_started_ms": stamp.epochMS,
                "sample_completed_ms": stamp.epochMS]
            fields["pid"] = context.pid; fields["window_token"] = context.windowToken
            fields["window_title"] = context.title; fields["bundle_id"] = context.bundleID
            fields["app"] = context.app; fields["app_path"] = context.appPath
            recordMetadata(fields, stamp: stamp, pid: context.pid)
        }
        if !metadataBusy && Date() >= nextMetadata { sampleMetadata() }
    }
    private func recordMetadata(_ fields: [String: Any], stamp: Stamp, pid: Int32?) {
        if let url = fields["url"] as? String, !url.isEmpty, fields["stale"] as? Bool != true {
            onURLObserved?(url, fields["app"] as? String, fields["bundle_id"] as? String, fields["window_title"] as? String, stamp.epochMS)
        }
        // Skip empty no-op polls on non-document apps that carry no URL, error, Spotify, or permission status.
        if fields["document_status"] as? String == "not_applicable",
           fields["url"] == nil,
           fields["document_error"] == nil,
           fields["status"] == nil,
           fields["spotify"] == nil,
           fields["spotify_error"] == nil,
           fields["permission_requests"] == nil {
            return
        }
        var candidate = changes
        guard let changed = candidate.prepare(fields, epochMS: stamp.epochMS) else { return }
        if record(.metadata, changed, stamp: stamp, pid: pid) {
            changes = candidate
        }
    }
    @discardableResult
    private func record(_ kind: Kind, _ fields: [String: Any], stamp: Stamp = .now(), pid: Int32? = nil) -> Bool {
        guard let payload = TelemetryJSON.encode(fields) else { return false }
        return writer.submit(Record(stamp: stamp, kind: kind, pid: pid, payload: payload))
    }
    private func recordSpotify(_ fields: [String: Any], stamp: Stamp) {
        var candidate = spotifyChanges
        guard let changed = candidate.prepare(fields, epochMS: stamp.epochMS) else { return }
        if record(.listening, changed, stamp: stamp) {
            spotifyChanges = candidate
        }
    }
    private func requestSpotifySample() {
        spotifyNeedsSample = true
        nextMetadata = min(nextMetadata, Date())
        if tracker.collectorsAllowed, !metadataBusy, Date() >= nextMetadata { sampleMetadata() }
        scheduleTick()
    }
    private func syncListeningGate() {
        let allowed = tracker.collectorsAllowed && writer.error == nil
        if listeningAllowed != allowed {
            listeningAllowed = allowed
            if allowed { spotifyNeedsSample = true; nextMetadata = .distantPast }
            if let input, helper?.isRunning == true,
               let json = TelemetryJSON.encode(["listening_allowed": allowed, "control_only": true]) {
                do {
                    try input.write(contentsOf: Data((json + "\n").utf8))
                } catch {
                    // Pipe broke silently: recycle helper AND fail any in-flight request so `metadataBusy` never wedges.
                    helper?.terminate(); helper = nil; self.input = nil; self.output = nil
                    listeningAllowed = nil
                    timeout?.cancel(); timeout = nil
                    if let completion = pendingMetadata {
                        pendingMetadata = nil
                        metadataBusy = false
                        completion(nil)
                    } else {
                        metadataBusy = false
                    }
                    scheduleTick()
                }
            }
        }
    }
    /// True when the frontmost Chromium window already exposes its active tab URL natively via AXDocument.
    private var chromiumAXDocumentAvailable: Bool {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let bundle = app.bundleIdentifier, BrowserSupport.isChromium(bundle),
              let ctx = tracker.latestContext, ctx.pid == app.processIdentifier,
              let doc = ctx.document, !doc.isEmpty else { return false }
        return true
    }
    private var documentPollingNeeded: Bool {
        if let override = documentPollingOverride { return override }
        guard let bundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              MetadataHelper.documentIDs.contains(bundle) else { return false }
        // Chromium browsers expose the focused tab URL natively via AXDocument (preferred by MetadataPolicy).
        // Skip 1 Hz AppleScript polling when AXDocument is already populated.
        return !chromiumAXDocumentAvailable
    }
    private var foregroundPollingNeeded: Bool {
        let isBrowserOrDoc = documentPollingOverride ?? MetadataHelper.documentIDs.contains(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "")
        return WindowPolicy.needsFrequentReconciliation(documentPolling: isBrowserOrDoc,
            accessibility: tracker.latestContext?.accessibility ?? "unknown")
    }
    private var metadataNeeded: Bool {
        documentPollingNeeded || spotifyNeedsSample || requestMetadataPermissions || helper == nil
    }
    /// One-shot scheduling: jobs and retries wake at their actual deadlines.
    /// Supported document apps retain 1 Hz reconciliation; other windows already
    /// have AX/workspace events plus WindowTracker's 30-second recovery check.
    private func scheduleTick() {
        timer?.invalidate(); timer = nil
        guard running, tracker.collectorsAllowed, writer.error == nil else { return }
        let now = Date()
        var deadlines: [Date] = []
        if foregroundPollingNeeded { deadlines.append(nextForeground) }
        if metadataNeeded && !metadataBusy { deadlines.append(nextMetadata) }
        if !metadataBusy, let retry = nextSpotifyRetry { deadlines.append(retry) }
        if !wisprBusy { deadlines.append(nextWispr) }
        if !screenTimeBusy { deadlines.append(nextScreenTime) }
        if !biomeBusy { deadlines.append(nextBiome) }
        if !calendarBusy { deadlines.append(nextCalendar) }
        if !chromeHistoryBusy { deadlines.append(nextChromeHistory) }
        if !granolaBusy { deadlines.append(nextGranola) }
        if !beeBusy { deadlines.append(nextBee) }
        if !imessageBusy { deadlines.append(nextIMessage) }
        if !aiPromptsBusy { deadlines.append(nextAIPrompts) }
        let seconds = Int64(now.timeIntervalSince1970)
        if !networkBusy {
            deadlines.append(lastMinute == seconds / 60 ? Date(timeIntervalSince1970: Double((seconds / 60 + 1) * 60)) : now)
        }
        let calendar = Calendar.current
        let slot = diskSlot(now, calendar: calendar)
        if slot != lastDiskSlot { deadlines.append(now) }
        else {
            let hour = (calendar.component(.hour, from: now) / 2 + 1) * 2 % 24
            if let boundary = calendar.nextDate(after: now, matching: DateComponents(hour: hour, minute: 0, second: 0), matchingPolicy: .nextTime) {
                deadlines.append(boundary)
            }
        }
        guard let due = deadlines.min() else { return }
        let timer = Timer(fire: max(due, now.addingTimeInterval(0.01)), interval: 0, repeats: false) { [weak self] _ in
            self?.onScheduledWake?()
            self?.tick()
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common); self.timer = timer
    }
    private func diskSlot(_ now: Date, calendar: Calendar) -> Int64 {
        Int64(calendar.startOfDay(for: now).timeIntervalSince1970) + Int64(calendar.component(.hour, from: now) / 2) * 7200
    }
    private func tick() {
        guard running else { return }
        defer { scheduleTick() }
        syncListeningGate()
        guard tracker.collectorsAllowed, writer.error == nil else { return }
        if foregroundPollingNeeded && Date() >= nextForeground {
            // Native AX reconciliation: 1 s when AppleScript polling or broken AX, 2 s for AXDocument browsers, 15 s when idle.
            let interval: TimeInterval = tracker.isIdle ? 15 : (documentPollingNeeded ? 1 : 2)
            nextForeground = Date().addingTimeInterval(interval)
            tracker.refresh()
        }
        if let retry = nextSpotifyRetry, Date() >= retry {
            spotifyNeedsSample = true
            nextMetadata = min(nextMetadata, retry)
            nextSpotifyRetry = nil
        }
        if metadataNeeded && !metadataBusy && Date() >= nextMetadata { sampleMetadata() }
        if !wisprBusy && Date() >= nextWispr { sampleWispr() }
        if !screenTimeBusy && Date() >= nextScreenTime { sampleScreenTime() }
        if !biomeBusy && Date() >= nextBiome { sampleBiomeScreenTime() }
        if !calendarBusy && Date() >= nextCalendar { sampleCalendar() }
        if !chromeHistoryBusy && Date() >= nextChromeHistory { sampleChromeHistory() }
        if !granolaBusy && Date() >= nextGranola { sampleGranola() }
        if !beeBusy && Date() >= nextBee { sampleBee() }
        if !imessageBusy && Date() >= nextIMessage { sampleIMessage() }
        if !aiPromptsBusy && Date() >= nextAIPrompts { sampleAIPrompts() }
        let seconds = Int64(Date().timeIntervalSince1970)
        if seconds / 60 != lastMinute {
            lastMinute = seconds / 60
            sampleEnvironment()
            if !networkBusy { sampleNetwork() }
        }
        let now = Date(), calendar = Calendar.current
        let slot = diskSlot(now, calendar: calendar)
        if slot != lastDiskSlot {
            lastDiskSlot = slot; sampleDisk()
        }
    }
    private func sampleScreenTime() {
        screenTimeBusy = true; nextScreenTime = Date().addingTimeInterval(20 * 60)
        let currentGeneration = generation
        let destination = screenTimeDestination, device = device
        screenTimeQueue.async { [weak self] in
            var fields: [String: Any] = ["collector": "screen_time", "interval_s": 20 * 60]
            var status = "error"
            var hasMore = false
            do {
                let report = try ScreenTimeArchive.sync(destination: destination, device: device)
                status = report.status
                hasMore = report.hasMore
                fields["status"] = report.status
                fields["scanned"] = report.scanned
                fields["changed"] = report.changed
                fields["remote_changed"] = report.remoteChanged
                fields["batches"] = report.batches
                fields["has_more"] = report.hasMore
                fields["sync_peer_count"] = report.syncPeerCount
                fields["elapsed_ms"] = report.elapsedMS
                if report.status == "imported" {
                    fields["archive"] = "phone/screentime.sqlite"
                }
            } catch {
                let failure = String(describing: error)
                fields["status"] = "error"; fields["error"] = failure
                fputs("Screen Time import failed: \(failure)\n", stderr)
            }
            DispatchQueue.main.async {
                guard let self, self.generation == currentGeneration else { return }
                self.screenTimeBusy = false
                if hasMore {
                    // Catch up remaining batches rapidly without blocking startup.
                    self.nextScreenTime = Date().addingTimeInterval(15)
                }
                defer { self.scheduleTick() }
                let now = Date()
                // Avoid spamming metadata when Full Disk Access hasn't been granted yet:
                // record immediately on state change or at most once every 4 hours.
                let isDenied = (status == "full_disk_access_required")
                let shouldEmit: Bool
                if isDenied {
                    shouldEmit = (self.lastScreenTimeStatus != status) || now.timeIntervalSince(self.lastScreenTimeDeniedLoggedAt) >= 4 * 3600
                    if shouldEmit { self.lastScreenTimeDeniedLoggedAt = now }
                } else {
                    shouldEmit = true
                }
                self.lastScreenTimeStatus = status
                if shouldEmit && self.tracker.collectorsAllowed {
                    self.record(.metadata, fields)
                }
            }
        }
    }
    private func sampleBiomeScreenTime() {
        biomeBusy = true; nextBiome = Date().addingTimeInterval(20 * 60)
        let currentGeneration = generation
        let destination = screenTimeDestination, device = device
        // Serialized on screenTimeQueue because both share phone/screentime.sqlite.
        screenTimeQueue.async { [weak self] in
            var fields: [String: Any] = ["collector": "biome_screen_time", "interval_s": 20 * 60]
            var status = "error"
            var hasMore = false
            do {
                let report = try BiomeScreenTimeArchive.sync(destination: destination, device: device, timeBudget: 5.0)
                status = report.status
                hasMore = report.hasMore
                fields["status"] = report.status
                fields["segments_scanned"] = report.segmentsScanned
                fields["segments_parsed"] = report.segmentsParsed
                fields["events_inserted"] = report.eventsInserted
                fields["remote_events_inserted"] = report.remoteEventsInserted
                fields["remote_devices"] = report.remoteDevices
                fields["has_more"] = report.hasMore
                fields["elapsed_ms"] = report.elapsedMS
                if report.status == "imported" {
                    fields["archive"] = "phone/screentime.sqlite"
                }
            } catch {
                let failure = String(describing: error)
                fields["status"] = "error"; fields["error"] = failure
                fputs("Biome Screen Time import failed: \(failure)\n", stderr)
            }
            DispatchQueue.main.async {
                guard let self, self.generation == currentGeneration else { return }
                self.biomeBusy = false
                if hasMore {
                    self.nextBiome = Date().addingTimeInterval(15)
                }
                defer { self.scheduleTick() }
                let now = Date()
                let isDenied = (status == "full_disk_access_required")
                let shouldEmit: Bool
                if isDenied {
                    shouldEmit = (self.lastBiomeStatus != status) || now.timeIntervalSince(self.lastBiomeDeniedLoggedAt) >= 4 * 3600
                    if shouldEmit { self.lastBiomeDeniedLoggedAt = now }
                } else {
                    shouldEmit = true
                }
                self.lastBiomeStatus = status
                if shouldEmit && self.tracker.collectorsAllowed {
                    self.record(.metadata, fields)
                }
            }
        }
    }
    private func sampleCalendar() {
        calendarBusy = true; nextCalendar = Date().addingTimeInterval(15 * 60)
        let currentGeneration = generation
        let destination = calendarDestination, device = device
        let allowlist = CalendarAllowlistSetting.calendars(.standard)
        calendarQueue.async { [weak self] in
            var fields: [String: Any] = ["collector": "calendar", "interval_s": 15 * 60]
            var status = "error"
            var hasMore = false
            do {
                let report = try CalendarArchive.sync(
                    destination: destination,
                    device: device,
                    allowlist: allowlist,
                    timeBudget: 5.0
                )
                status = report.status
                hasMore = report.hasMore
                fields["status"] = report.status
                fields["matched_calendars"] = report.matchedCalendars
                fields["scanned"] = report.scanned
                fields["changed"] = report.changed
                fields["doses_parsed"] = report.dosesParsed
                fields["completed_todos"] = report.completedTodos
                fields["luma_events"] = report.lumaEvents
                fields["has_more"] = report.hasMore
                fields["elapsed_ms"] = report.elapsedMS
                if report.status == "imported" {
                    fields["archive"] = "calendar/calendar.sqlite"
                }
            } catch {
                let failure = String(describing: error)
                fields["status"] = "error"; fields["error"] = failure
                fputs("Calendar import failed: \(failure)\n", stderr)
            }
            DispatchQueue.main.async {
                guard let self, self.generation == currentGeneration else { return }
                self.calendarBusy = false
                if hasMore {
                    self.nextCalendar = Date().addingTimeInterval(15)
                }
                defer { self.scheduleTick() }
                let now = Date()
                let isDenied = (status == "full_disk_access_required")
                let shouldEmit: Bool
                if isDenied {
                    shouldEmit = (self.lastCalendarStatus != status) || now.timeIntervalSince(self.lastCalendarDeniedLoggedAt) >= 4 * 3600
                    if shouldEmit { self.lastCalendarDeniedLoggedAt = now }
                } else {
                    shouldEmit = true
                }
                self.lastCalendarStatus = status
                if shouldEmit && self.tracker.collectorsAllowed {
                    self.record(.metadata, fields)
                }
            }
        }
    }
    private func sampleChromeHistory() {
        chromeHistoryBusy = true; nextChromeHistory = Date().addingTimeInterval(10 * 60)
        let currentGeneration = generation
        let destination = chromeHistoryDestination, device = device
        chromeHistoryQueue.async { [weak self] in
            var fields: [String: Any] = ["collector": "chrome_history", "interval_s": 10 * 60]
            var hasMore = false
            var failed = false
            do {
                let report = try ChromeHistoryArchive.sync(destination: destination, device: device, timeBudget: 5.0)
                hasMore = report.hasMore
                fields["status"] = report.status
                fields["scanned"] = report.scanned
                fields["inserted"] = report.inserted
                fields["batches"] = report.batches
                fields["has_more"] = report.hasMore
                fields["last_visit_id"] = report.lastVisitID
                fields["elapsed_ms"] = report.elapsedMS
                if report.status == "imported" {
                    fields["archive"] = "browser/chrome_history.sqlite"
                }
            } catch {
                failed = true
                let failure = String(describing: error)
                fields["status"] = "error"; fields["error"] = failure
                fputs("Chrome History import failed: \(failure)\n", stderr)
            }
            DispatchQueue.main.async {
                guard let self, self.generation == currentGeneration else { return }
                self.chromeHistoryBusy = false
                if hasMore {
                    self.nextChromeHistory = Date().addingTimeInterval(15)
                } else if failed {
                    self.nextChromeHistory = Date().addingTimeInterval(5 * 60)
                }
                defer { self.scheduleTick() }
                if self.tracker.collectorsAllowed {
                    self.record(.metadata, fields)
                }
            }
        }
    }
    private func sampleGranola() {
        granolaBusy = true; nextGranola = Date().addingTimeInterval(15 * 60)
        let currentGeneration = generation
        let destination = granolaDestination, configURL = granolaConfigURL, device = device
        granolaQueue.async { [weak self] in
            var fields: [String: Any] = ["collector": "granola", "interval_s": 15 * 60]
            var status = "error"
            var hasMore = false
            var failed = false
            let config = GranolaArchive.loadConfig(configURL: configURL)
            do {
                let report = try GranolaArchive.sync(
                    config: config,
                    destination: destination,
                    device: device,
                    timeBudget: 5.0
                )
                status = report.status
                hasMore = report.hasMore
                fields["status"] = report.status
                fields["source_mode"] = report.sourceMode
                fields["notes_scanned"] = report.notesScanned
                fields["notes_changed"] = report.notesChanged
                fields["action_items_saved"] = report.actionItemsSaved
                fields["files_scanned"] = report.filesScanned
                fields["has_more"] = report.hasMore
                fields["elapsed_ms"] = report.elapsedMS
                if report.status == "imported" {
                    fields["archive"] = "granola/notes.sqlite"
                }
            } catch {
                failed = true
                let failure = GranolaArchive.redactToken(String(describing: error), token: config.apiKey)
                fields["status"] = "error"; fields["error"] = failure
                fputs("Granola import failed: \(failure)\n", stderr)
            }
            DispatchQueue.main.async {
                guard let self, self.generation == currentGeneration else { return }
                self.granolaBusy = false
                if hasMore && status != "rate_limited" {
                    self.nextGranola = Date().addingTimeInterval(15)
                } else if failed {
                    self.nextGranola = Date().addingTimeInterval(5 * 60)
                }
                defer { self.scheduleTick() }
                let now = Date()
                let isUnconfigured = (status == "unconfigured")
                let shouldEmit: Bool
                if isUnconfigured {
                    shouldEmit = (self.lastGranolaStatus != status) || now.timeIntervalSince(self.lastGranolaUnconfiguredLoggedAt) >= 4 * 3600
                    if shouldEmit { self.lastGranolaUnconfiguredLoggedAt = now }
                } else {
                    shouldEmit = true
                }
                self.lastGranolaStatus = status
                if shouldEmit && self.tracker.collectorsAllowed {
                    self.record(.metadata, fields)
                }
            }
        }
    }
    private func sampleBee() {
        let dailyInterval: TimeInterval = 24 * 3600
        beeBusy = true; nextBee = Date().addingTimeInterval(dailyInterval)
        let currentGeneration = generation
        let destination = beeDestination, configURL = beeConfigURL, device = device
        beeQueue.async { [weak self] in
            var fields: [String: Any] = ["collector": "bee", "interval_s": Int(dailyInterval)]
            var status = "error"
            var hasMore = false
            var failed = false
            let config = BeeArchive.loadConfig(configURL: configURL)
            do {
                let report = try BeeArchive.sync(
                    config: config,
                    destination: destination,
                    device: device,
                    timeBudget: 15.0
                )
                status = report.status
                hasMore = report.hasMore
                fields["status"] = report.status
                fields["mode"] = report.mode
                fields["stage"] = report.stage
                fields["conversations_saved"] = report.conversationsSaved
                fields["utterances_saved"] = report.utterancesSaved
                fields["dailies_saved"] = report.dailiesSaved
                fields["facts_saved"] = report.factsSaved
                fields["todos_saved"] = report.todosSaved
                fields["journals_saved"] = report.journalsSaved
                fields["insights_saved"] = report.insightsSaved
                fields["locations_saved"] = report.locationsSaved
                fields["has_more"] = report.hasMore
                fields["elapsed_ms"] = report.elapsedMS
                if report.status == "imported" {
                    fields["archive"] = "bee/bee.sqlite"
                }
            } catch {
                failed = true
                let failure = String(describing: error)
                fields["status"] = "error"; fields["error"] = failure
                fputs("Bee import failed: \(failure)\n", stderr)
            }
            DispatchQueue.main.async {
                guard let self, self.generation == currentGeneration else { return }
                self.beeBusy = false
                if hasMore && status == "imported" {
                    // Catch up remaining initial backfill batches rapidly without blocking startup.
                    self.nextBee = Date().addingTimeInterval(15)
                } else if status == "rate_limited" {
                    self.nextBee = Date().addingTimeInterval(30 * 60)
                } else if failed {
                    self.nextBee = Date().addingTimeInterval(15 * 60)
                }
                defer { self.scheduleTick() }
                let now = Date()
                let isUnready = (status == "cli_missing" || status == "unauthenticated")
                let shouldEmit: Bool
                if isUnready {
                    shouldEmit = (self.lastBeeStatus != status) || now.timeIntervalSince(self.lastBeeUnreadyLoggedAt) >= 4 * 3600
                    if shouldEmit { self.lastBeeUnreadyLoggedAt = now }
                } else {
                    shouldEmit = true
                }
                self.lastBeeStatus = status
                if shouldEmit && self.tracker.collectorsAllowed {
                    self.record(.metadata, fields)
                }
            }
        }
    }
    private func sampleIMessage() {
        imessageBusy = true; nextIMessage = Date().addingTimeInterval(30 * 60)
        let currentGeneration = generation
        let destination = imessageDestination, device = device
        imessageQueue.async { [weak self] in
            var fields: [String: Any] = ["collector": "imessage", "interval_s": 30 * 60]
            var status = "error"
            var hasMore = false
            var failed = false
            do {
                let report = try IMessageArchive.sync(
                    destination: destination,
                    device: device,
                    timeBudget: 5.0
                )
                status = report.status
                hasMore = report.hasMore
                fields["status"] = report.status
                fields["scanned"] = report.scanned
                fields["inserted"] = report.inserted
                fields["total_archived"] = report.totalArchived
                fields["batches"] = report.batches
                fields["has_more"] = report.hasMore
                fields["last_rowid"] = report.lastRowID
                fields["elapsed_ms"] = report.elapsedMS
                if report.status == "imported" {
                    fields["archive"] = "messages/imessage.sqlite"
                }
            } catch {
                failed = true
                let failure = String(describing: error)
                fields["status"] = "error"; fields["error"] = failure
                fputs("iMessage import failed: \(failure)\n", stderr)
            }
            DispatchQueue.main.async {
                guard let self, self.generation == currentGeneration else { return }
                self.imessageBusy = false
                if hasMore {
                    self.nextIMessage = Date().addingTimeInterval(15)
                } else if failed {
                    self.nextIMessage = Date().addingTimeInterval(5 * 60)
                }
                defer { self.scheduleTick() }
                let now = Date()
                let isDenied = (status == "full_disk_access_required")
                let shouldEmit: Bool
                if isDenied {
                    shouldEmit = (self.lastIMessageStatus != status) || now.timeIntervalSince(self.lastIMessageDeniedLoggedAt) >= 4 * 3600
                    if shouldEmit { self.lastIMessageDeniedLoggedAt = now }
                } else {
                    shouldEmit = true
                }
                self.lastIMessageStatus = status
                if shouldEmit && self.tracker.collectorsAllowed {
                    self.record(.metadata, fields)
                }
            }
        }
    }
    private func sampleAIPrompts() {
        aiPromptsBusy = true; nextAIPrompts = Date().addingTimeInterval(10 * 60)
        let currentGeneration = generation
        let destination = aiPromptsDestination, device = device
        aiPromptsQueue.async { [weak self] in
            var fields: [String: Any] = ["collector": "ai_prompts", "interval_s": 10 * 60]
            var status = "error"
            var hasMore = false
            var failed = false
            do {
                let report = try AIPromptArchive.sync(
                    destination: destination,
                    device: device,
                    timeBudget: 5.0
                )
                status = report.status
                hasMore = report.hasMore
                fields["status"] = report.status
                fields["scanned"] = report.scanned
                fields["inserted"] = report.inserted
                fields["total_archived"] = report.totalArchived
                fields["has_more"] = report.hasMore
                fields["elapsed_ms"] = report.elapsedMS
                var sourceSummary: [String: [String: Any]] = [:]
                for (name, st) in report.bySource {
                    sourceSummary[name] = [
                        "status": st.status,
                        "scanned": st.scanned,
                        "inserted": st.inserted,
                        "has_more": st.hasMore,
                    ]
                }
                fields["by_source"] = sourceSummary
                if report.status == "imported" {
                    fields["archive"] = "prompts/prompts.sqlite"
                }
            } catch {
                failed = true
                let failure = String(describing: error)
                fields["status"] = "error"; fields["error"] = failure
                fputs("AI Prompt Archive import failed: \(failure)\n", stderr)
            }
            DispatchQueue.main.async {
                guard let self, self.generation == currentGeneration else { return }
                self.aiPromptsBusy = false
                if hasMore && status == "imported" {
                    self.nextAIPrompts = Date().addingTimeInterval(15)
                } else if failed {
                    self.nextAIPrompts = Date().addingTimeInterval(5 * 60)
                }
                defer { self.scheduleTick() }
                let now = Date()
                let isMissing = (status == "source_missing")
                let shouldEmit: Bool
                if isMissing {
                    shouldEmit = (self.lastAIPromptsStatus != status) || now.timeIntervalSince(self.lastAIPromptsMissingLoggedAt) >= 4 * 3600
                    if shouldEmit { self.lastAIPromptsMissingLoggedAt = now }
                } else {
                    shouldEmit = true
                }
                self.lastAIPromptsStatus = status
                if shouldEmit && self.tracker.collectorsAllowed {
                    self.record(.metadata, fields)
                }
            }
        }
    }
    private func sampleWispr() {
        wisprBusy = true; nextWispr = Date().addingTimeInterval(4 * 3600)
        let currentGeneration = generation
        let destination = wisprDestination, device = device
        wisprQueue.async { [weak self] in
            var fields: [String: Any] = ["collector": "wispr_history", "interval_s": 4 * 3600]
            var failure: String?
            do {
                let report = try WisprArchive.sync(destination: destination, device: device)
                fields["status"] = report.status; fields["scanned"] = report.scanned
                fields["changed"] = report.changed; fields["elapsed_ms"] = report.elapsedMS
                fields["archive"] = "wispr/history.sqlite"
            } catch {
                failure = String(describing: error)
                fields["status"] = "error"; fields["error"] = failure
                fputs("Wispr history import failed: \(failure!)\n", stderr)
            }
            DispatchQueue.main.async {
                guard let self, self.generation == currentGeneration else { return }
                self.wisprBusy = false
                defer { self.scheduleTick() }
                if failure != nil { self.nextWispr = Date().addingTimeInterval(300) }
                if self.tracker.collectorsAllowed { self.record(.metadata, fields) }
            }
        }
    }
    private func launchHelper() throws {
        if helper?.isRunning == true { return }
        let process = Process(); let stdin = Pipe(); let stdout = Pipe()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--metadata-helper"]
        process.standardInput = stdin; process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        helper = process; input = stdin.fileHandleForWriting; output = stdout.fileHandleForReading
        spotifyNeedsSample = true
        listeningAllowed = nil
        let reader = stdout.fileHandleForReading
        let currentGeneration = generation
        metadataQueue.async { [weak self] in
            var frames = MetadataFrames()
            do {
                while true {
                    let data = reader.availableData
                    guard !data.isEmpty else { break }
                    for line in try frames.append(data) {
                        guard let fields = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.generation == currentGeneration, self.helper === process else { return }
                            let eventType = fields["_event"] as? String ?? ""
                            if ["audio", "audio_activity", "volume_gesture"].contains(eventType) {
                                guard self.tracker.collectorsAllowed, self.writer.error == nil else { return }
                                let stamp = Stamp(epochMS: fields["sample_started_ms"] as? Int64 ?? Stamp.now().epochMS,
                                                  continuousNS: fields["observed_continuous_ns"] as? Int64 ?? Stamp.now().continuousNS)
                                let normalized = SystemTelemetry.normalizeHelperAudioEvent(fields)
                                let sample = normalized.audioSample
                                let volumeGesture = normalized.volumeGesture
                                if eventType == "volume_gesture", let volumeGesture {
                                    self.record(.listening, ["volume_gesture": volumeGesture, "observed_epoch_ms": stamp.epochMS], stamp: stamp)
                                } else {
                                    var candidate = self.audioChanges
                                    if var changed = candidate.prepare(sample, epochMS: stamp.epochMS) {
                                        if let volumeGesture { changed["volume_gesture"] = volumeGesture }
                                        if self.record(.listening, changed, stamp: stamp) {
                                            self.audioChanges = candidate
                                        }
                                    } else if let volumeGesture {
                                        // Preserve zero-net-delta volume swipes (e.g. up-then-back-down) without polluting audio dedup state.
                                        self.record(.listening, ["volume_gesture": volumeGesture, "observed_epoch_ms": stamp.epochMS], stamp: stamp)
                                    }
                                }
                            } else {
                                let completion = self.pendingMetadata
                                self.pendingMetadata = nil
                                completion?(fields)
                            }
                        }
                    }
                }
            } catch { process.terminate() }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == currentGeneration, self.helper === process else { return }
                self.helper = nil; self.input = nil; self.output = nil
                defer { self.scheduleTick() }
                let completion = self.pendingMetadata
                self.pendingMetadata = nil
                completion?(nil)
            }
        }
    }
    private func sampleMetadata() {
        nextMetadata = Date().addingTimeInterval(documentPollingNeeded ? 1 : 30)
        if documentPollingNeeded { nextForeground = nextMetadata }
        defer { scheduleTick() }
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        let stamp = Stamp.now(); let pid = app.processIdentifier
        let token = tracker.latestContext?.windowToken
        let title = tracker.latestContext?.title
        // Same AXDocument the kind-1 context recorded for this window; Chromium URL fallback.
        let axDocument = tracker.latestContext?.pid == pid ? tracker.latestContext?.document : nil
        let bundle = app.bundleIdentifier ?? ""
        do { try launchHelper() } catch {
            record(.metadata, ["status": "helper_start_failed", "error": String(describing: error)], stamp: stamp)
            nextMetadata = Date().addingTimeInterval(30); return
        }
        guard let input else { return }
        let samplingSpotify = spotifyNeedsSample || requestMetadataPermissions
        let spotify = samplingSpotify && !NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client").isEmpty
        var request: [String: Any] = ["bundle_id": bundle, "spotify_running": spotify,
                                      "sample_spotify": samplingSpotify, "listening_allowed": true,
                                      "request_permissions": requestMetadataPermissions]
        let requestingPermissions = requestMetadataPermissions
        if requestingPermissions {
            let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
            request["permission_targets"] = (MetadataHelper.documentIDs + ["com.spotify.client"]).filter(running.contains)
        }
        guard var data = try? JSONSerialization.data(withJSONObject: request) else { return }
        requestMetadataPermissions = false
        data.append(10); metadataBusy = true
        onMetadataRequest?()
        let currentGeneration = generation
        let process = helper
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.metadataBusy else { return }
            process?.terminate()
        }
        self.timeout = timeout
        // Allows explicitly requested Automation prompts (one per running target app);
        // Apple Events have their own 2s timeout.
        DispatchQueue.main.asyncAfter(deadline: .now() + (requestingPermissions ? 180 : 30), execute: timeout)
        if samplingSpotify { spotifyNeedsSample = false }
        pendingMetadata = { [weak self] result in
            guard let self, self.generation == currentGeneration else { return }
            timeout.cancel(); self.metadataBusy = false
            defer { self.scheduleTick() }
            guard self.tracker.collectorsAllowed else { return }
            var fields = result ?? ["status": "helper_failed_or_timed_out"]
            MetadataPolicy.applyURLFallback(&fields, bundleID: bundle, axDocument: axDocument)
            fields["app"] = app.localizedName ?? ""; fields["bundle_id"] = bundle
            fields["pid"] = pid; fields["window_token"] = token
            fields["window_title"] = title; fields["app_path"] = app.bundleURL?.path
            fields["sample_started_ms"] = stamp.epochMS; fields["sample_completed_ms"] = Stamp.now().epochMS
            fields["stale"] = NSWorkspace.shared.frontmostApplication?.processIdentifier != pid || self.tracker.latestContext?.windowToken != token || self.tracker.latestContext?.title != title || self.tracker.latestContext?.document != axDocument
            if result == nil {
                self.helper?.terminate(); self.helper = nil
                self.nextMetadata = Date().addingTimeInterval(30)
            }
            let documentUnavailable = fields["document_error"] != nil && fields["url"] == nil
            if samplingSpotify {
                self.spotifyUnavailable = result == nil || fields["spotify_error"] != nil
                let permissionUnavailable = fields["spotify_status"] as? String == "automation_consent_required" || fields["spotify_status"] as? String == "automation_permission_denied"
                self.nextSpotifyRetry = self.spotifyUnavailable ? Date().addingTimeInterval(permissionUnavailable ? 300 : 30) : nil
            }
            let health = result == nil ? "Metadata helper failed — retrying" : ((documentUnavailable || self.spotifyUnavailable) ? "URL/Spotify needs Automation permission or app response" : "URL/Spotify collectors running")
            if health != self.lastHealth { self.lastHealth = health; self.onHealth?(health) }
            if fields["spotify"] != nil || fields["spotify_error"] != nil {
                var playback: [String: Any] = ["spotify_source": "initial_or_recovery_read",
                    "sample_started_ms": stamp.epochMS, "sample_completed_ms": Stamp.now().epochMS]
                for key in ["spotify", "spotify_error", "spotify_status", "spotify_retry_after_ms", "spotify_query_ms"] {
                    playback[key] = fields.removeValue(forKey: key)
                }
                self.recordSpotify(playback, stamp: stamp)
            }
            self.recordMetadata(fields, stamp: stamp, pid: pid)
            if self.spotifyNeedsSample, self.tracker.collectorsAllowed, Date() >= self.nextMetadata { self.sampleMetadata() }
        }
        listeningAllowed = true
        do { try input.write(contentsOf: data) }
        catch {
            let completion = pendingMetadata
            pendingMetadata = nil
            helper?.terminate()
            completion?(nil)
        }
    }
    private func sampleDisk() {
        do {
            let attributes = try FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
            record(.storage, ["interval_s": 7200, "path": NSHomeDirectory(), "status": "ok",
                              "total_bytes": attributes[.systemSize] ?? 0,
                              "free_bytes": attributes[.systemFreeSize] ?? 0])
        } catch { record(.storage, ["status": "error", "error": String(describing: error)]) }
    }
    private func sampleEnvironment() {
        let currentGeneration = generation
        let currentEnvGen = envGeneration
        let isIdle = tracker.isIdle
        if collectorsGateAllowed == nil {
            let allowed = tracker.collectorsAllowed && writer.error == nil
            collectorsGateAllowed = allowed
            _ = healthScheduler.setAllowed(allowed)
        }
        let healthDecision = healthScheduler.shouldSample(
            nowMonotonicS: ProcessInfo.processInfo.systemUptime,
            isIdle: isIdle
        )
        let tapIdle = tracker.perCategoryTapIdleSeconds
        let input5s = tracker.rollingInput5sSnapshot
        environmentQueue.async { [weak self] in
            guard let self else { return }
            let stamp = Stamp.now()
            let fields: [String: Any] = ["ambient_light": self.ambientLight.read(), "fan_speed": self.fanSpeed.readSnapshot(), "interval_s": 60,
                "sample_started_ms": stamp.epochMS, "sample_completed_ms": Stamp.now().epochMS]
            let battery = BatterySnapshot.read()
            let sysSample = healthDecision.shouldRun
                ? self.systemState.sample60s(
                    epochMS: stamp.epochMS,
                    intervalSeconds: healthDecision.nominalIntervalS,
                    tapIdle: tapIdle,
                    input5s: input5s
                )
                : nil
            DispatchQueue.main.async {
                guard self.running, self.generation == currentGeneration, self.envGeneration == currentEnvGen,
                      self.tracker.collectorsAllowed, self.writer.error == nil else { return }
                self.record(.metadata, fields, stamp: stamp)
                if let sysSample {
                    self.record(.metadata, sysSample.health, stamp: stamp)
                    var stateCandidate = self.systemStateFilter
                    if var changeOnly = stateCandidate.prepare(sysSample.stateFields, epochMS: stamp.epochMS) {
                        changeOnly["observed_epoch_ms"] = stamp.epochMS
                        if self.record(.metadata, changeOnly, stamp: stamp) {
                            self.systemStateFilter = stateCandidate
                        }
                    }
                }
                var batteryCandidate = self.batteryFilter
                if let filteredBattery = batteryCandidate.prepare(battery, epochMS: stamp.epochMS) {
                    if self.record(.battery, filteredBattery, stamp: stamp) {
                        self.batteryFilter = batteryCandidate
                    }
                }
            }
        }
    }
    private func sampleNetwork() {
        networkBusy = true; let currentGeneration = generation; let stamp = Stamp.now()
        let idle = tracker.isIdle
        networkQueue.async { [weak self] in
            var fields: [String: Any] = ["interval_s": 60, "ping_host": "8.8.8.8"]
            if let interface = CWWiFiClient.shared().interface() {
                fields["interface"] = interface.interfaceName
                let ssid = interface.ssid()
                fields["ssid"] = ssid
                fields["ssid_status"] = ssid == nil ? "unavailable_or_location_permission_needed" : "ok"
                fields["rssi_dbm"] = interface.rssiValue(); fields["noise_dbm"] = interface.noiseMeasurement()
                fields["transmit_rate_mbps"] = interface.transmitRate(); fields["wifi_power_on"] = interface.powerOn()
            }
            if idle {
                fields["ping_skipped"] = "idle"
            } else {
                let ping = Process(); let pipe = Pipe()
                ping.executableURL = URL(fileURLWithPath: "/sbin/ping")
                ping.arguments = ["-n", "-c", "1", "-t", "1", "8.8.8.8"]
                ping.standardOutput = pipe; ping.standardError = FileHandle.nullDevice
                do {
                    try ping.run(); let data = pipe.fileHandleForReading.readDataToEndOfFile(); ping.waitUntilExit()
                    fields["ping_exit_status"] = ping.terminationStatus
                    let text = String(decoding: data, as: UTF8.self)
                    if let line = text.split(separator: "\n").first(where: { $0.contains("min/avg/max") }),
                       let values = line.split(separator: "=").last?.trimmingCharacters(in: .whitespaces).split(separator: "/"), values.count == 4 {
                        fields["ping_min_ms"] = Double(values[0]); fields["ping_avg_ms"] = Double(values[1]); fields["ping_max_ms"] = Double(values[2])
                        fields["ping_stddev_ms"] = Double(values[3].replacingOccurrences(of: " ms", with: ""))
                    }
                } catch { fields["ping_error"] = String(describing: error) }
            }
            DispatchQueue.main.async {
                guard let self, self.generation == currentGeneration else { return }
                self.networkBusy = false
                self.scheduleTick()
                if self.tracker.collectorsAllowed { self.record(.network, fields, stamp: stamp) }
            }
        }
    }
}
