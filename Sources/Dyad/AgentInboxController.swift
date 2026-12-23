import AppKit
import Darwin
import DyadCore

/// Owns the dedicated Menu-Bar Status Item (with vivid `#FF3B30` red unread dot + count badge)
/// and presents the Agent Inbox inside a sleek, menu-bar-anchored, **resizable floating `NSPanel`**
/// so the user can freely drag any edge/corner to resize AND click `"Ghostty window"` to focus Ghostty
/// cleanly in the background while keeping the inbox panel open on top!
final class AgentInboxController: NSObject, NSWindowDelegate {
    let store = AgentInboxStore()
    private let dispatcher = AgentReplyDispatcher()
    private let enricher = AgentSessionEnricher()
    private var statusItem: NSStatusItem?
    private var panel: AgentInboxFloatingPanel?
    private let contentVC = AgentInboxPopoverViewController()
    private var globalClickMonitor: Any?
    private var localKeyMonitor: Any?
    private var suppressOutsideDismissUntil: Date = .distantPast

    private static let sizePrefKey = "agentInboxPanelSizeV1"
    private static let minPanelSize = NSSize(width: 390, height: 360)
    private static let maxPanelSize = NSSize(width: 980, height: 980)

    /// Callback for privacy-safe `kind=6` `agent_inbox` SQLite logging.
    var onTelemetry: ((String, AgentTurn?, String?, Int) -> Void)?
    /// Notifies live mirrors (e.g., Focus HUD waiting-agent pills) whenever the waiting list changes.
    var onTurnsChanged: (([AgentTurn]) -> Void)?
    /// Notifies live mirrors whenever the currently focused waiting turn changes.
    var onFocusedTurnChanged: ((String?) -> Void)?

    private var focusedTurnID: String?
    private var injectedDebugTurnIDs: Set<String> = []
    private var persistenceURL: URL?
    private var lastPersistedTurns: [AgentTurn]?

    override init() {
        super.init()

        contentVC.onSendReply = { [weak self] turn, replyText, done in
            guard let self else { return }
            self.dispatcher.dispatch(reply: replyText, to: turn) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let delivery):
                    _ = self.store.markResponded(id: turn.id)
                    self.injectedDebugTurnIDs.remove(turn.id)
                    self.onTelemetry?("reply", turn, delivery.method, self.store.unrespondedCount)
                    self.syncUI()
                    done(.sent(delivery.badge))
                case .failure(let err):
                    done(.failed(err.localizedDescription))
                }
            }
        }
        contentVC.onJumpToWindow = { [weak self] turn in
            guard let self else { return }
            // Never wipe on jump — the user may peek without responding yet. Record jump hint so
            // actual typing (>= 3 keys) in that host app/pane clears ONLY this exact turn!
            self.store.noteJumped(id: turn.id, nowMS: Stamp.now().epochMS)
            self.onTelemetry?("jump", turn, "window", self.store.unrespondedCount)
            self.closePopover()
            self.dispatcher.jumpToWindow(turn: turn)
        }
        contentVC.onFocusTargetInBackground = { [weak self] turn in
            guard let self else { return }
            self.onTelemetry?("focus_bg", turn, turn.deliveryLabel, self.store.unrespondedCount)
            // Keep our floating Agent Inbox open on top while focusing Ghostty / target app right behind it!
            self.suppressOutsideDismissUntil = Date().addingTimeInterval(0.75)
            self.dispatcher.focusTarget(turn: turn) { [weak self] _ in
                self?.keepPanelOnTop()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { self?.keepPanelOnTop() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.40) { self?.keepPanelOnTop() }
            }
        }
        contentVC.onDismissTurn = { [weak self] turn in
            guard let self else { return }
            _ = self.store.dismiss(id: turn.id)
            self.injectedDebugTurnIDs.remove(turn.id)
            self.onTelemetry?("dismiss", turn, nil, self.store.unrespondedCount)
            self.syncUI()
        }
        contentVC.onDismissAll = { [weak self] in
            guard let self else { return }
            let cleared = self.store.dismissAll()
            self.injectedDebugTurnIDs.removeAll()
            if cleared > 0 {
                self.onTelemetry?("dismiss_all", nil, nil, 0)
            }
            self.syncUI()
        }
        contentVC.onCloseRequested = { [weak self] in
            self?.closePopover()
        }
    }

    func installStatusItem() {
        guard statusItem == nil else {
            syncUI()
            return
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = item.button {
            btn.target = self
            btn.action = #selector(statusItemClicked)
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
            btn.imagePosition = .imageOnly
            btn.toolTip = "Unresponded Agents (\\a)"
        }
        self.statusItem = item
        syncUI()
    }

    func removeStatusItem() {
        closePopover()
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    var isPopoverShown: Bool { panel?.isVisible == true }

    func ingest(event: AgentStopEvent, nowMS: Int64) {
        if event.isWorkingSignal {
            _ = markWorking(event: event, nowMS: nowMS)
            return
        }
        clearDebugSamples()
        if let turn = store.ingest(event: event, nowMS: nowMS),
           turn.transcriptSize == nil,
           let path = turn.transcriptPath, !path.isEmpty,
           let info = Self.statTranscript(path) {
            _ = store.enrich(id: turn.id, transcriptSize: info.size, transcriptMtimeMS: info.mtimeMS)
        }
        syncUI()
    }

    @discardableResult
    func markWorking(event: AgentStopEvent, nowMS: Int64) -> [AgentTurn] {
        let cleared = store.markWorking(event: event, nowMS: nowMS)
        if !cleared.isEmpty {
            for t in cleared { injectedDebugTurnIDs.remove(t.id) }
            syncUI()
        }
        return cleared
    }

    func configurePersistence(appSupportDirectory: URL, nowMS: Int64) {
        let url = appSupportDirectory
            .appendingPathComponent("runtime", isDirectory: true)
            .appendingPathComponent("agent-inbox-state.json")
        persistenceURL = url
        _ = store.load(from: url, nowMS: nowMS)
        _ = store.pruneDeadProcesses(isAlive: Self.isProcessAlive)
        _ = store.pruneActiveTranscripts(nowMS: nowMS, fileInfo: Self.statTranscript)
        syncUI()
        // Re-enrich any persisted unenriched desktop/web notification turns (e.g. ChatGPT pills
        // captured before catalog deep-link lookup existed) so they resolve to exact chats immediately.
        for turn in store.turns {
            enrichTurnIfNeeded(turn)
        }
    }

    @discardableResult
    func pruneDeadProcesses() -> [AgentTurn] {
        guard store.unrespondedCount > 0 else { return [] }
        let cleared = store.pruneDeadProcesses(isAlive: Self.isProcessAlive)
        if !cleared.isEmpty {
            for t in cleared { injectedDebugTurnIDs.remove(t.id) }
            syncUI()
        }
        return cleared
    }

    private static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    @discardableResult
    func pruneActiveTranscripts(nowMS: Int64) -> [AgentTurn] {
        guard store.unrespondedCount > 0 else { return [] }
        let cleared = store.pruneActiveTranscripts(nowMS: nowMS, fileInfo: Self.statTranscript)
        if !cleared.isEmpty {
            for t in cleared { injectedDebugTurnIDs.remove(t.id) }
            syncUI()
        }
        return cleared
    }

    private static func statTranscript(_ path: String) -> (size: Int64, mtimeMS: Int64)? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let sizeNum = attrs[.size] as? NSNumber,
              let modDate = attrs[.modificationDate] as? Date else {
            return nil
        }
        return (sizeNum.int64Value, Int64((modDate.timeIntervalSince1970 * 1000.0).rounded()))
    }

    /// Ingest a macOS Notification Center banner if it belongs to ChatGPT/Codex, Claude, or Antigravity/Gemini
    /// (desktop client OR browser web notification), deduplicating against CLI stop-hooks within 15s
    /// and asynchronously enriching with recent local session transcripts when available.
    func ingestNotification(appName: String, bundleID: String?, description: String, nowMS: Int64) {
        guard let event = AgentInboxStore.eventFromNotification(
            appName: appName,
            bundleID: bundleID,
            description: description,
            nowMS: nowMS
        ) else { return }
        clearDebugSamples()
        guard let turn = store.ingest(event: event, nowMS: nowMS) else { return }
        syncUI()
        onTelemetry?("ingest_notification", turn, nil, store.unrespondedCount)
        enrichTurnIfNeeded(turn)
    }

    private func enrichTurnIfNeeded(_ turn: AgentTurn) {
        let needsWebURL = (turn.surface == .web && !AgentInboxStore.isConversationURL(turn.sourceURL))
        let needsChatGPTDesktopURL = (
            turn.surface == .desktop
            && turn.agent.lowercased() == "chatgpt"
            && !AgentInboxStore.isConversationURL(turn.sourceURL)
        )
        guard turn.priorContext == nil || turn.sessionID.isEmpty || needsWebURL || needsChatGPTDesktopURL else {
            return
        }
        let turnID = turn.id
        enricher.enrichAsync(for: turn) { [weak self] enriched in
            guard let self, let enriched else { return }
            let info = enriched.transcriptPath.flatMap { Self.statTranscript($0) }
            if self.store.enrich(
                id: turnID,
                priorContext: enriched.priorContext,
                lastAnswer: enriched.lastAnswer,
                transcriptPath: enriched.transcriptPath,
                transcriptSize: info?.size,
                transcriptMtimeMS: info?.mtimeMS,
                sessionID: enriched.sessionID,
                windowTitle: enriched.threadTitle,
                sourceURL: enriched.sourceURL
            ) != nil {
                self.syncUI()
            }
        }
    }

    func autoClearOnFocus(app: String?, bundleID: String?, url: String?, windowTitle: String?, nowMS: Int64) {
        let beforeCount = store.unrespondedCount
        let cleared = store.autoClearOnFocus(
            app: app,
            bundleID: bundleID,
            url: url,
            windowTitle: windowTitle,
            nowMS: nowMS
        )
        if !cleared.isEmpty || store.unrespondedCount != beforeCount {
            syncUI()
            for turn in cleared {
                onTelemetry?("auto_clear_focus", turn, nil, store.unrespondedCount)
            }
        }
    }

    @discardableResult
    func autoClearOnUserActivity(
        app: String?,
        bundleID: String?,
        windowTitle: String?,
        keysTyped: Int,
        nowMS: Int64,
        url: String? = nil,
        activeGhosttyTerminalID: String? = nil
    ) -> Int {
        let beforeCount = store.unrespondedCount
        let cleared = store.autoClearOnUserActivity(
            app: app,
            bundleID: bundleID,
            windowTitle: windowTitle,
            keysTyped: keysTyped,
            nowMS: nowMS,
            url: url,
            activeGhosttyTerminalID: activeGhosttyTerminalID
        )
        if !cleared.isEmpty || store.unrespondedCount != beforeCount {
            syncUI()
            for turn in cleared {
                onTelemetry?("auto_clear_typing", turn, nil, store.unrespondedCount)
            }
        }
        return cleared.count
    }

    func queryFocusedGhosttyTerminalID(completion: @escaping (String?) -> Void) {
        dispatcher.queryFocusedGhosttyTerminalID(completion: completion)
    }

    func setFocusedTurnID(_ id: String?) {
        let validID = id.flatMap { store.turn(id: $0) != nil ? $0 : nil }
        guard focusedTurnID != validID else { return }
        focusedTurnID = validID
        contentVC.updateFocusedTurnID(validID)
        onFocusedTurnChanged?(validID)
    }

    func refreshFocusedTurn(
        app: String?,
        bundleID: String?,
        windowTitle: String?,
        url: String? = nil,
        activeGhosttyTerminalID: String? = nil
    ) {
        let matched = store.focusedTurnID(
            app: app,
            bundleID: bundleID,
            windowTitle: windowTitle,
            url: url,
            activeGhosttyTerminalID: activeGhosttyTerminalID
        )
        setFocusedTurnID(matched)
    }

    func pruneExpired(nowMS: Int64) {
        if store.pruneExpired(nowMS: nowMS) > 0 {
            syncUI()
        }
    }

    @objc func togglePopover() {
        if isPopoverShown {
            closePopover()
        } else {
            openPopover(populateSampleIfEmpty: false)
        }
    }

    func toggleCollapse() {
        contentVC.toggleListCollapsed()
    }

    func openPopover(populateSampleIfEmpty: Bool = false) {
        if statusItem == nil { installStatusItem() }
        _ = pruneDeadProcesses()
        _ = pruneActiveTranscripts(nowMS: Stamp.now().epochMS)
        if populateSampleIfEmpty && store.unrespondedCount == 0 {
            let nowMS = Stamp.now().epochMS
            for ev in AgentInboxStore.debugSampleTurns(nowMS: nowMS) {
                if let turn = store.ingest(event: ev, nowMS: ev.tsMS) {
                    injectedDebugTurnIDs.insert(turn.id)
                }
            }
        }
        if panel == nil { buildPanel() }
        syncUI()
        guard let panel else { return }
        let size = savedPanelSize()
        let origin = anchoredOrigin(for: size)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
        if !populateSampleIfEmpty {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            contentVC.focusComposer()
        }
        installDismissMonitors()
    }

    func closePopover(clearDebugSamples clearSamples: Bool = false) {
        removeDismissMonitors()
        panel?.orderOut(nil)
        if clearSamples {
            contentVC.setListCollapsed(false)
            self.clearDebugSamples()
            syncUI()
        }
    }

    private func keepPanelOnTop() {
        guard let panel, panel.isVisible else { return }
        panel.orderFrontRegardless()
    }

    private func buildPanel() {
        let size = savedPanelSize()
        let p = AgentInboxFloatingPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        p.titlebarAppearsTransparent = true
        p.titleVisibility = .hidden
        p.standardWindowButton(.closeButton)?.isHidden = true
        p.standardWindowButton(.miniaturizeButton)?.isHidden = true
        p.standardWindowButton(.zoomButton)?.isHidden = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.appearance = NSAppearance(named: .darkAqua)
        p.minSize = Self.minPanelSize
        p.maxSize = Self.maxPanelSize
        p.delegate = self
        p.contentViewController = contentVC
        self.panel = p
    }

    func windowDidResize(_ notification: Notification) {
        guard let size = panel?.frame.size,
              size.width >= Self.minPanelSize.width,
              size.height >= Self.minPanelSize.height else { return }
        UserDefaults.standard.set(["w": Double(size.width), "h": Double(size.height)], forKey: Self.sizePrefKey)
    }

    func windowWillClose(_ notification: Notification) {
        removeDismissMonitors()
    }

    private func savedPanelSize() -> NSSize {
        if let dict = UserDefaults.standard.dictionary(forKey: Self.sizePrefKey),
           let w = dict["w"] as? Double,
           let h = dict["h"] as? Double {
            return NSSize(
                width: max(Self.minPanelSize.width, min(Self.maxPanelSize.width, CGFloat(w))),
                height: max(Self.minPanelSize.height, min(Self.maxPanelSize.height, CGFloat(h)))
            )
        }
        return AgentInboxPopoverViewController.preferredSize
    }

    private func anchoredOrigin(for size: NSSize) -> NSPoint {
        if let btn = statusItem?.button, let btnWin = btn.window {
            let statusRect = btnWin.frame
            let screen = btnWin.screen ?? NSScreen.main ?? NSScreen.screens.first
            let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let rawX = statusRect.midX - size.width / 2
            let x = max(vf.minX + 10, min(vf.maxX - size.width - 10, rawX))
            let y = max(vf.minY + 12, min(vf.maxY - size.height - 6, statusRect.minY - size.height - 6))
            return NSPoint(x: x, y: y)
        }
        let vf = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSPoint(x: vf.maxX - size.width - 18, y: vf.maxY - size.height - 12)
    }

    private func installDismissMonitors() {
        if globalClickMonitor == nil {
            globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                guard let self, let panel = self.panel, panel.isVisible else { return }
                if Date() < self.suppressOutsideDismissUntil { return }
                let loc = NSEvent.mouseLocation
                if panel.frame.contains(loc) { return }
                if let btnFrame = self.statusItem?.button?.window?.frame, btnFrame.contains(loc) { return }
                self.closePopover()
            }
        }
        if localKeyMonitor == nil {
            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] ev in
                if ev.keyCode == 53, self?.isPopoverShown == true {
                    self?.closePopover()
                    return nil
                }
                return ev
            }
        }
    }

    private func removeDismissMonitors() {
        if let m = globalClickMonitor { NSEvent.removeMonitor(m); globalClickMonitor = nil }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }
    }

    private func clearDebugSamples() {
        guard !injectedDebugTurnIDs.isEmpty else { return }
        for id in injectedDebugTurnIDs {
            _ = store.dismiss(id: id)
        }
        injectedDebugTurnIDs.removeAll()
    }

    @objc private func statusItemClicked() {
        togglePopover()
    }

    func jumpToTurn(_ turn: AgentTurn) {
        store.noteJumped(id: turn.id, nowMS: Stamp.now().epochMS)
        onTelemetry?("jump_hud", turn, "window", store.unrespondedCount)
        closePopover()
        dispatcher.jumpToWindow(turn: turn)
    }

    func dismissTurn(_ turn: AgentTurn) {
        _ = store.dismiss(id: turn.id)
        injectedDebugTurnIDs.remove(turn.id)
        onTelemetry?("dismiss_hud", turn, nil, store.unrespondedCount)
        syncUI()
    }

    private func syncUI() {
        let turns = store.turns
        persistIfChanged(turns: turns)
        contentVC.update(turns: turns)
        updateStatusItemIcon(count: turns.count)
        onTurnsChanged?(turns)
    }

    private func persistIfChanged(turns: [AgentTurn]) {
        guard let url = persistenceURL else { return }
        let realTurns = turns.filter { !injectedDebugTurnIDs.contains($0.id) }
        guard realTurns != lastPersistedTurns else { return }
        if store.save(to: url, excludingIDs: injectedDebugTurnIDs, nowMS: Stamp.now().epochMS) {
            lastPersistedTurns = realTurns
        }
    }

    private func updateStatusItemIcon(count: Int) {
        guard let button = statusItem?.button else { return }
        if count <= 0 {
            button.toolTip = "Unresponded Agents — all caught up (\\a)"
            button.image = Self.makeEmptyStatusImage()
            button.image?.isTemplate = true
            button.alphaValue = 0.55
        } else {
            button.toolTip = "\(count) unresponded agent\(count == 1 ? "" : "s") waiting (\\a)"
            button.alphaValue = 1.0
            button.image = Self.makeUnreadBadgeImage(count: count)
            button.image?.isTemplate = false
        }
    }

    private static func makeEmptyStatusImage() -> NSImage {
        let size = NSSize(width: 20, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            let symbol = NSImage(systemSymbolName: "bubble.left.and.text.bubble.right", accessibilityDescription: "Agents")
                ?? NSImage(systemSymbolName: "tray", accessibilityDescription: "Agents")
            if let sym = symbol?.withSymbolConfiguration(.init(pointSize: 13.5, weight: .medium)) {
                let s = sym.size
                let dest = NSRect(x: (rect.width - s.width) / 2, y: (rect.height - s.height) / 2, width: s.width, height: s.height)
                sym.draw(in: dest)
            }
            return true
        }
        return img
    }

    /// Sharp custom menu-bar icon with monochrome bubble glyph + vivid `#FF3B30` red notification pill with white count.
    private static func makeUnreadBadgeImage(count: Int) -> NSImage {
        let countStr = count > 99 ? "99+" : "\(count)"
        let pillWidth: CGFloat = countStr.count == 1 ? 14.5 : (countStr.count == 2 ? 19.0 : 24.0)
        let size = NSSize(width: 20 + pillWidth - 3, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            let baseSymbol = NSImage(systemSymbolName: "bubble.left.and.text.bubble.right.fill", accessibilityDescription: "Unresponded Agents")
                ?? NSImage(systemSymbolName: "tray.fill", accessibilityDescription: "Unresponded Agents")
            let cfg = NSImage.SymbolConfiguration(pointSize: 13.0, weight: .medium)
                .applying(.init(paletteColors: [NSColor.labelColor]))
            if let sym = baseSymbol?.withSymbolConfiguration(cfg) {
                let s = sym.size
                let iconRect = NSRect(x: 1, y: (rect.height - s.height) / 2, width: s.width, height: s.height)
                sym.draw(in: iconRect)
            }

            let pillH: CGFloat = 13.5
            let pillRect = NSRect(x: rect.width - pillWidth - 0.5, y: (rect.height - pillH) / 2 + 0.5, width: pillWidth, height: pillH)
            let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: pillH / 2, yRadius: pillH / 2)
            NSColor(srgbRed: 1.000, green: 0.231, blue: 0.188, alpha: 1.0).setFill()
            pillPath.fill()

            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .bold),
                .foregroundColor: NSColor.white,
            ]
            let attrStr = NSAttributedString(string: countStr, attributes: attrs)
            let strSize = attrStr.size()
            let textPoint = NSPoint(
                x: pillRect.midX - strSize.width / 2,
                y: pillRect.midY - strSize.height / 2 + 0.3
            )
            attrStr.draw(at: textPoint)
            return true
        }
        return img
    }
}

private final class AgentInboxFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
