import AppKit
import DyadCore

/// Always-on-screen floating, resizable, non-activating compact Focus HUD (~1/4 original footprint).
/// - Default size: 152 × 54 (shrinkable down to 124 × 44, resizable up to 540 × 240)
/// - Mouse-over transparency: fades to ~14% alpha when hovering non-interactive areas, stays 100% opaque
///   when hovering interactibles (graph bars, collapse/breakdown buttons, resize corner) or when not hovered.
/// - Hovering any 5-min bar scrubs its exact time range, score, context, and breakdown.
/// - Clicking `⌄` expands the 4-color stacked + switches breakdown drawer underneath.
final class FocusHUDController: NSObject {
    var onOpenBookmark: ((WorkBookmark) -> Void)?
    var onJumpToWaitingTurn: ((AgentTurn) -> Void)?
    var onDismissWaitingTurn: ((AgentTurn) -> Void)?
    var onChangeVectorWindow: ((FocusVectorWindow) -> Void)?

    private var panel: NSPanel?
    private var hudView: FocusHUDContentView?
    private let pillTooltip = PillHoverTooltipController()
    private var collapsed = UserDefaults.standard.bool(forKey: "focusHUDCollapsed")
    private var detailsOpen = UserDefaults.standard.bool(forKey: "focusHUDDetailsOpen")
    private var vectorsVisible: Bool = UserDefaults.standard.object(forKey: "focusHUDVectorsVisible") as? Bool ?? true
    private(set) var vectorWindow: FocusVectorWindow = {
        if let raw = UserDefaults.standard.string(forKey: "focusHUDVectorWindow"),
           let parsed = FocusVectorWindow(rawValue: raw) {
            return parsed
        }
        return .m30
    }()
    private var animationGeneration = 0
    private var isAnimatingFrame: Bool { animationGeneration > 0 }
    private var isRepositioningScreen = false
    private var targetPanelAlpha: CGFloat = 1.0
    private let followPolicy = FocusHUDFollowPolicy()
    private var pendingEdgeScreenID: CGDirectDisplayID?
    private var pendingEdgeWork: DispatchWorkItem?
    private var deferredTargetDisplayID: CGDirectDisplayID?
    private var deferredReorderFront = false
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var screenParamsObserver: NSObjectProtocol?
    private var workspaceActivateObserver: NSObjectProtocol?
    private var workspaceSpaceObserver: NSObjectProtocol?
    private var latestSnapshot: FocusSnapshot?
    private var waitingTurns: [AgentTurn] = []
    private var focusedWaitingTurnID: String?

    private static let sizePrefKey = "focusHUDExpandedSizeV2"
    private static let relativeAnchorPrefKey = "focusHUDRelativeAnchorV1"
    private static let defaultBaseSize = NSSize(width: 168, height: 54)
    private static let minBaseSize = NSSize(width: 140, height: 44)
    private static let maxBaseSize = NSSize(width: 540, height: 240)
    private static let vectorsStripHeight: CGFloat = 48
    private static let waitingStripHeight: CGFloat = 20
    private static let drawerHeight: CGFloat = 106
    private static let collapsedSize = NSSize(width: 148, height: 22)

    private var hasVectorsStrip: Bool { !collapsed && vectorsVisible }
    private var hasWaitingStrip: Bool { !collapsed && !waitingTurns.isEmpty }

    var isVisible: Bool { panel?.isVisible == true }
    var panelFrame: NSRect? { panel?.isVisible == true ? panel?.frame : nil }

    deinit {
        stopCursorScreenTracking()
    }

    func setVisible(_ visible: Bool) {
        UserDefaults.standard.set(visible, forKey: "showFocusHUD")
        if visible {
            show()
        } else {
            stopCursorScreenTracking()
            hudView?.clearHoverState()
            pillTooltip.hide()
            panel?.orderOut(nil)
        }
    }

    func show() {
        if panel == nil { buildPanel() }
        if let snapshot = latestSnapshot {
            hudView?.update(snapshot: snapshot, waitingTurns: waitingTurns, collapsed: collapsed, detailsOpen: detailsOpen, vectorsVisible: vectorsVisible)
        } else {
            hudView?.updateWaitingTurns(waitingTurns)
        }
        hudView?.updateFocusedWaitingTurnID(focusedWaitingTurnID)
        // Recompute frame & limits in case waitingTurns/vectors changed while hidden.
        resizeKeepingTopEdge(animated: false)
        panel?.orderFrontRegardless()
        if let panel {
            targetPanelAlpha = 1.0
            panel.alphaValue = 1.0
            if let scr = screenContaining(frame: panel.frame) {
                followPolicy.setCurrentDisplay(Self.displayID(for: scr))
            }
        }
        startCursorScreenTracking()
        snapToCursorScreenIfNeeded(force: false, reorderFront: true)
        hudView?.reconcileHoverWithCursor()
    }

    func updateWaitingTurns(_ turns: [AgentTurn]) {
        let hadStrip = hasWaitingStrip
        guard turns != waitingTurns else { return }
        waitingTurns = turns
        hudView?.updateWaitingTurns(turns)
        guard panel?.isVisible == true else { return }
        if hadStrip != hasWaitingStrip {
            resizeKeepingTopEdge(animated: true)
        } else {
            hudView?.reconcileHoverWithCursor()
        }
    }

    func updateFocusedWaitingTurnID(_ id: String?) {
        guard focusedWaitingTurnID != id else { return }
        focusedWaitingTurnID = id
        hudView?.updateFocusedWaitingTurnID(id)
    }

    func update(_ snapshot: FocusSnapshot) {
        let previous = latestSnapshot
        latestSnapshot = snapshot
        guard panel?.isVisible == true else { return }
        // Guard against missed mouseExited / stuck ghosting even on visually identical ticks.
        if hudView?.isCursorInside == true || targetPanelAlpha < 0.99 || (panel?.alphaValue ?? 1.0) < 0.99 {
            hudView?.reconcileHoverWithCursor()
        }
        // Skip GPU redraws when nothing visually changed (e.g. steady idle or identical tick)
        if let prev = previous, Self.visuallyEquivalent(prev, snapshot, detailsOpen: detailsOpen, vectorsVisible: vectorsVisible) {
            return
        }
        hudView?.update(snapshot: snapshot, waitingTurns: waitingTurns, collapsed: collapsed, detailsOpen: detailsOpen, vectorsVisible: vectorsVisible)
    }

    private static func visuallyEquivalent(_ a: FocusSnapshot, _ b: FocusSnapshot, detailsOpen: Bool, vectorsVisible: Bool) -> Bool {
        guard a.state == b.state,
              a.score == b.score,
              a.dominantContext == b.dominantContext,
              a.activityLevel == b.activityLevel,
              a.bookmarks == b.bookmarks,
              (!vectorsVisible || (a.vectorsWindow == b.vectorsWindow && a.liveVectors == b.liveVectors)),
              Int(a.activeSeconds15m >= 60 ? 2 : (a.activeSeconds15m >= 1 ? 1 : 0)) == Int(b.activeSeconds15m >= 60 ? 2 : (b.activeSeconds15m >= 1 ? 1 : 0)),
              Int((a.creationFraction * 100).rounded()) == Int((b.creationFraction * 100).rounded()),
              Int((a.commsFraction * 100).rounded()) == Int((b.commsFraction * 100).rounded()),
              Int((a.distractionFraction * 100).rounded()) == Int((b.distractionFraction * 100).rounded()),
              Int((a.oscPerMin * 10).rounded()) == Int((b.oscPerMin * 10).rounded()),
              a.buckets.count == b.buckets.count else {
            return false
        }
        for (ba, bb) in zip(a.buckets, b.buckets) {
            if ba.bucketIndex != bb.bucketIndex
                || ba.score != bb.score
                || (ba.activeSeconds >= 15) != (bb.activeSeconds >= 15)
                || ba.dominantContext != bb.dominantContext {
                return false
            }
            if detailsOpen {
                if Int((ba.creationFraction * 100).rounded()) != Int((bb.creationFraction * 100).rounded())
                    || Int((ba.commsFraction * 100).rounded()) != Int((bb.commsFraction * 100).rounded())
                    || Int((ba.distractionFraction * 100).rounded()) != Int((bb.distractionFraction * 100).rounded())
                    || Int((ba.oscPerMin * 10).rounded()) != Int((bb.oscPerMin * 10).rounded()) {
                    return false
                }
            }
        }
        return true
    }

    private func buildPanel() {
        let size = currentPanelSize()
        let saved = savedOrigin(size: size)
        let panel = NSPanel(
            contentRect: NSRect(origin: saved, size: size),
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true
        applySizeLimits(to: panel)

        let view = FocusHUDContentView(frame: NSRect(origin: .zero, size: size))
        view.autoresizingMask = [.width, .height]
        view.onToggleCollapse = { [weak self] in self?.toggleCollapse() }
        view.onToggleDetails = { [weak self] in self?.toggleDetails() }
        view.onToggleVectors = { [weak self] in self?.toggleVectors() }
        view.onCycleVectorWindow = { [weak self] in self?.cycleVectorWindow() }
        view.onOpenBookmark = { [weak self] bm in self?.onOpenBookmark?(bm) }
        view.onJumpToWaitingTurn = { [weak self] turn in
            self?.pillTooltip.hide()
            self?.onJumpToWaitingTurn?(turn)
        }
        view.onDismissWaitingTurn = { [weak self] turn in
            self?.pillTooltip.hide()
            self?.onDismissWaitingTurn?(turn)
        }
        view.onHoverPillPreview = { [weak self, weak panel] preview in
            guard let self, let panel, panel.isVisible else {
                self?.pillTooltip.hide()
                return
            }
            if let preview {
                let winRect = preview.anchorRectInWindow
                let screenRect = panel.convertToScreen(winRect)
                self.pillTooltip.show(preview: preview, anchorScreenRect: screenRect, hudFrame: panel.frame)
            } else {
                self.pillTooltip.hide()
            }
        }
        view.onOpacityChange = { [weak self, weak panel] targetAlpha in
            guard let self, let panel else { return }
            // Compare against BOTH targetPanelAlpha and current panel.alphaValue!
            // If mouseExited fires 15ms into a fade-out animation, panel.alphaValue is still ~0.995
            // while targetPanelAlpha is 0.14 — comparing only panel.alphaValue would skip cancelling
            // the in-flight animation and leave the HUD permanently ghosted at 0.14!
            guard abs(self.targetPanelAlpha - targetAlpha) > 0.01
                || abs(panel.alphaValue - targetAlpha) > 0.01 else { return }
            self.targetPanelAlpha = targetAlpha
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                ctx.allowsImplicitAnimation = true
                panel.animator().alphaValue = targetAlpha
            }
        }
        panel.contentView = view

        NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: panel,
            queue: .main
        ) { [weak self, weak panel] _ in
            guard let self, !self.isAnimatingFrame, !self.isRepositioningScreen, let frame = panel?.frame else { return }
            UserDefaults.standard.set(
                ["x": Double(frame.minX), "y": Double(frame.minY), "topY": Double(frame.maxY)],
                forKey: "focusHUDOrigin"
            )
            if let scr = self.screenContaining(frame: frame) {
                if let did = Self.displayID(for: scr) {
                    self.followPolicy.userDraggedHUD(toDisplayID: did)
                }
                self.saveRelativeAnchor(for: frame, on: scr)
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: panel,
            queue: .main
        ) { [weak self, weak panel] _ in
            guard let self, let size = panel?.frame.size else { return }
            self.hudView?.needsDisplay = true
            guard !self.collapsed, !self.isAnimatingFrame else { return }
            let extraH = (self.hasVectorsStrip ? Self.vectorsStripHeight : 0) + (self.hasWaitingStrip ? Self.waitingStripHeight : 0) + (self.detailsOpen ? Self.drawerHeight : 0)
            let baseH = max(Double(Self.minBaseSize.height), Double(size.height - extraH))
            UserDefaults.standard.set(["w": Double(size.width), "h": baseH], forKey: Self.sizePrefKey)
            self.hudView?.baseHeight = CGFloat(baseH)
        }

        view.baseHeight = savedBaseSize().height
        view.setVectorsVisible(vectorsVisible)
        view.updateWaitingTurns(waitingTurns)
        view.updateFocusedWaitingTurnID(focusedWaitingTurnID)
        self.panel = panel
        self.hudView = view
    }

    private func applySizeLimits(to panel: NSPanel) {
        if collapsed {
            panel.minSize = Self.collapsedSize
            panel.maxSize = NSSize(width: 360, height: Self.collapsedSize.height)
        } else {
            let extraH = (hasVectorsStrip ? Self.vectorsStripHeight : 0) + (hasWaitingStrip ? Self.waitingStripHeight : 0) + (detailsOpen ? Self.drawerHeight : 0)
            panel.minSize = NSSize(width: Self.minBaseSize.width, height: Self.minBaseSize.height + extraH)
            panel.maxSize = NSSize(width: Self.maxBaseSize.width, height: Self.maxBaseSize.height + extraH)
        }
    }

    private func resizeKeepingTopEdge(animated: Bool = true) {
        pillTooltip.hide()
        guard let panel else { return }
        let base = savedBaseSize()
        hudView?.baseHeight = base.height
        let nextSize = currentPanelSize()
        let topY = panel.frame.maxY
        // Keep exact X and topY when possible, clamping within the current screen's visibleFrame so
        // expanding near a display edge never pushes controls or drawers off-screen.
        var clampedX = panel.frame.minX
        var clampedY = topY - nextSize.height
        if let scr = screenContaining(frame: panel.frame) ?? Self.screenAtCursor() ?? NSScreen.main {
            let vf = scr.visibleFrame
            clampedX = max(vf.minX + 4, min(max(vf.minX + 4, vf.maxX - nextSize.width - 4), clampedX))
            clampedY = max(vf.minY + 4, min(max(vf.minY + 4, vf.maxY - nextSize.height - 4), clampedY))
        }
        let newFrame = NSRect(x: clampedX.rounded(), y: clampedY.rounded(), width: nextSize.width, height: nextSize.height)
        if let snapshot = latestSnapshot {
            hudView?.update(snapshot: snapshot, waitingTurns: waitingTurns, collapsed: collapsed, detailsOpen: detailsOpen, vectorsVisible: vectorsVisible)
        } else {
            hudView?.setVectorsVisible(vectorsVisible)
        }
        if animated {
            // Temporarily relax size bounds during the glide so the frame animates smoothly across the full range.
            animationGeneration += 1
            let expectedGen = animationGeneration
            panel.minSize = NSSize(width: min(panel.frame.width, nextSize.width), height: min(panel.frame.height, nextSize.height))
            panel.maxSize = NSSize(
                width: max(Self.maxBaseSize.width, nextSize.width),
                height: max(Self.maxBaseSize.height + Self.vectorsStripHeight + Self.waitingStripHeight + Self.drawerHeight, nextSize.height)
            )
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(newFrame, display: true)
            }, completionHandler: { [weak self, weak panel] in
                guard let self, let panel, self.animationGeneration == expectedGen else { return }
                self.animationGeneration = 0
                self.applySizeLimits(to: panel)
                self.hudView?.needsDisplay = true
                self.hudView?.reconcileHoverWithCursor()
                if let targetID = self.deferredTargetDisplayID {
                    let reorder = self.deferredReorderFront
                    self.deferredTargetDisplayID = nil
                    self.deferredReorderFront = false
                    self.snapToDisplay(id: targetID, reorderFront: reorder, force: false)
                }
            })
        } else {
            animationGeneration += 1
            applySizeLimits(to: panel)
            panel.setFrame(newFrame, display: true, animate: false)
            animationGeneration = 0
            hudView?.reconcileHoverWithCursor()
        }
    }

    private func toggleCollapse() {
        collapsed.toggle()
        UserDefaults.standard.set(collapsed, forKey: "focusHUDCollapsed")
        resizeKeepingTopEdge(animated: true)
    }

    private func toggleDetails() {
        guard !collapsed else { return }
        detailsOpen.toggle()
        UserDefaults.standard.set(detailsOpen, forKey: "focusHUDDetailsOpen")
        resizeKeepingTopEdge(animated: true)
    }

    private func toggleVectors() {
        guard !collapsed else { return }
        vectorsVisible.toggle()
        UserDefaults.standard.set(vectorsVisible, forKey: "focusHUDVectorsVisible")
        resizeKeepingTopEdge(animated: true)
    }

    private func cycleVectorWindow() {
        vectorWindow = vectorWindow.next
        UserDefaults.standard.set(vectorWindow.rawValue, forKey: "focusHUDVectorWindow")
        onChangeVectorWindow?(vectorWindow)
    }

    private func savedBaseSize() -> NSSize {
        if let dict = UserDefaults.standard.dictionary(forKey: Self.sizePrefKey),
           let w = dict["w"] as? Double, let h = dict["h"] as? Double {
            let clampedW = max(Double(Self.minBaseSize.width), min(Double(Self.maxBaseSize.width), w))
            let clampedH = max(Double(Self.minBaseSize.height), min(Double(Self.maxBaseSize.height), h))
            return NSSize(width: clampedW, height: clampedH)
        }
        return Self.defaultBaseSize
    }

    private func currentPanelSize() -> NSSize {
        if collapsed { return Self.collapsedSize }
        let base = savedBaseSize()
        let extraH = (hasVectorsStrip ? Self.vectorsStripHeight : 0) + (hasWaitingStrip ? Self.waitingStripHeight : 0) + (detailsOpen ? Self.drawerHeight : 0)
        return NSSize(width: base.width, height: base.height + extraH)
    }

    private func savedOrigin(size: NSSize) -> NSPoint {
        let cursorScreen = Self.screenAtCursor()
        if let anchor = loadRelativeAnchor(), let scr = cursorScreen {
            return origin(for: size, anchor: anchor, on: scr)
        }
        if let dict = UserDefaults.standard.dictionary(forKey: "focusHUDOrigin"),
           let x = dict["x"] as? Double {
            let legacyOrigin: NSPoint
            if let topY = dict["topY"] as? Double {
                legacyOrigin = NSPoint(x: x, y: topY - size.height)
            } else if let y = dict["y"] as? Double {
                legacyOrigin = NSPoint(x: x, y: y)
            } else {
                legacyOrigin = defaultOrigin(for: size, on: cursorScreen)
            }
            let legacyFrame = NSRect(origin: legacyOrigin, size: size)
            if let legacyScreen = screenContaining(frame: legacyFrame) {
                saveRelativeAnchor(for: legacyFrame, on: legacyScreen)
                if let scr = cursorScreen, Self.displayID(for: scr) != Self.displayID(for: legacyScreen),
                   let anchor = loadRelativeAnchor() {
                    return origin(for: size, anchor: anchor, on: scr)
                }
            }
            return legacyOrigin
        }
        return defaultOrigin(for: size, on: cursorScreen)
    }

    private func defaultOrigin(for size: NSSize, on screen: NSScreen?) -> NSPoint {
        let vf = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSPoint(x: vf.maxX - size.width - 18, y: vf.maxY - size.height - 18)
    }

    // MARK: - Multi-Monitor Cursor Following

    private struct RelativeAnchor {
        enum HMode: String { case left, right, frac }
        let hMode: HMode
        let hValue: CGFloat
        let anchorTop: Bool
        let vInset: CGFloat
    }

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDirectDisplayID($0.uint32Value) }
    }

    private static func screenAtCursor() -> NSScreen? {
        let pt = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(pt) }) ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func screenContaining(frame: NSRect) -> NSScreen? {
        let mid = NSPoint(x: frame.midX, y: frame.midY)
        return NSScreen.screens.first(where: { $0.frame.contains(mid) })
            ?? NSScreen.screens.first(where: { $0.frame.intersects(frame) })
            ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func saveRelativeAnchor(for frame: NSRect, on screen: NSScreen) {
        let vf = screen.visibleFrame
        guard vf.width > 0, vf.height > 0 else { return }
        let relMidX = (frame.midX - vf.minX) / vf.width
        let hMode: RelativeAnchor.HMode
        let hValue: CGFloat
        if relMidX <= 0.28 {
            hMode = .left
            hValue = max(4, frame.minX - vf.minX)
        } else if relMidX >= 0.72 {
            hMode = .right
            hValue = max(4, vf.maxX - frame.maxX)
        } else {
            hMode = .frac
            let denom = max(1, vf.width - frame.width)
            hValue = max(0, min(1, (frame.minX - vf.minX) / denom))
        }
        let anchorTop = (frame.midY >= vf.midY)
        let vInset = anchorTop ? max(4, vf.maxY - frame.maxY) : max(4, frame.minY - vf.minY)
        UserDefaults.standard.set([
            "hMode": hMode.rawValue,
            "hValue": Double(hValue),
            "anchorTop": anchorTop,
            "vInset": Double(vInset),
        ], forKey: Self.relativeAnchorPrefKey)
    }

    private func loadRelativeAnchor() -> RelativeAnchor? {
        guard let dict = UserDefaults.standard.dictionary(forKey: Self.relativeAnchorPrefKey),
              let modeStr = dict["hMode"] as? String,
              let hMode = RelativeAnchor.HMode(rawValue: modeStr),
              let hVal = dict["hValue"] as? Double,
              let anchorTop = dict["anchorTop"] as? Bool,
              let vInset = dict["vInset"] as? Double else {
            return nil
        }
        return RelativeAnchor(hMode: hMode, hValue: CGFloat(hVal), anchorTop: anchorTop, vInset: CGFloat(vInset))
    }

    private func origin(for size: NSSize, anchor: RelativeAnchor, on screen: NSScreen) -> NSPoint {
        let vf = screen.visibleFrame
        let rawX: CGFloat
        switch anchor.hMode {
        case .left:  rawX = vf.minX + anchor.hValue
        case .right: rawX = vf.maxX - size.width - anchor.hValue
        case .frac:  rawX = vf.minX + anchor.hValue * max(0, vf.width - size.width)
        }
        let rawY = anchor.anchorTop
            ? (vf.maxY - size.height - anchor.vInset)
            : (vf.minY + anchor.vInset)
        let clampedX = max(vf.minX + 4, min(max(vf.minX + 4, vf.maxX - size.width - 4), rawX))
        let clampedY = max(vf.minY + 4, min(max(vf.minY + 4, vf.maxY - size.height - 4), rawY))
        return NSPoint(x: clampedX.rounded(), y: clampedY.rounded())
    }

    private static func screen(forDisplayID id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first(where: { Self.displayID(for: $0) == id })
    }

    private func startCursorScreenTracking() {
        if globalMouseMonitor == nil {
            globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.mouseMoved, .leftMouseDragged, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] ev in
                let isClick = (ev.type == .leftMouseDown || ev.type == .rightMouseDown || ev.type == .otherMouseDown)
                self?.handleCursorEvent(isClick: isClick)
            }
        }
        if localMouseMonitor == nil {
            localMouseMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] ev in
                let isClick = (ev.type == .leftMouseDown || ev.type == .rightMouseDown || ev.type == .otherMouseDown)
                self?.handleCursorEvent(isClick: isClick)
                return ev
            }
        }
        if screenParamsObserver == nil {
            screenParamsObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.snapToCursorScreenIfNeeded(force: true, reorderFront: false)
            }
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        if workspaceActivateObserver == nil {
            workspaceActivateObserver = wsCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                self?.handleWorkspaceActivation(note)
            }
        }
        if workspaceSpaceObserver == nil {
            workspaceSpaceObserver = wsCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handleSpaceChange()
            }
        }
    }

    private func stopCursorScreenTracking() {
        pendingEdgeWork?.cancel()
        pendingEdgeWork = nil
        pendingEdgeScreenID = nil
        deferredTargetDisplayID = nil
        deferredReorderFront = false
        if let m = globalMouseMonitor { NSEvent.removeMonitor(m); globalMouseMonitor = nil }
        if let m = localMouseMonitor { NSEvent.removeMonitor(m); localMouseMonitor = nil }
        if let obs = screenParamsObserver { NotificationCenter.default.removeObserver(obs); screenParamsObserver = nil }
        let wsCenter = NSWorkspace.shared.notificationCenter
        if let obs = workspaceActivateObserver { wsCenter.removeObserver(obs); workspaceActivateObserver = nil }
        if let obs = workspaceSpaceObserver { wsCenter.removeObserver(obs); workspaceSpaceObserver = nil }
    }

    /// Event-driven active context update from `WindowTracker` (fires immediately on `⌘Tab`, `⌘~`,
    /// global portal hotkeys, or window switches — zero extra AX IPC on the HUD path).
    func observeActiveContext(_ context: WindowContext) {
        guard let panel, panel.isVisible else { return }
        guard context.state == "active" else { return }
        let selfBundle = Bundle.main.bundleIdentifier?.lowercased()
        let isSelf = (context.pid == getpid()) || (selfBundle != nil && context.bundleID?.lowercased() == selfBundle)
        let isNoise = FocusStateTracker.isTransientNoise(
            app: context.app,
            bundleID: context.bundleID,
            url: context.document,
            title: context.title,
            role: context.role
        )
        let cursorPt = NSEvent.mouseLocation
        let cursorScreenID = Self.screenAtCursor().flatMap(Self.displayID(for:))
        let action = followPolicy.observeActiveContext(
            app: context.app,
            bundleID: context.bundleID,
            pid: context.pid,
            windowToken: context.windowToken,
            displayID: context.displayID,
            isTransientNoise: isNoise,
            isSelfApp: isSelf,
            currentCursorPoint: cursorPt,
            currentCursorDisplayID: cursorScreenID
        )
        applyFollowAction(action)
    }

    /// Event-driven update while the user drags a focused window onto another display.
    func observeFocusedWindowDisplay(_ displayID: CGDirectDisplayID) {
        guard let panel, panel.isVisible else { return }
        let cursorPt = NSEvent.mouseLocation
        let cursorScreenID = Self.screenAtCursor().flatMap(Self.displayID(for:))
        let action = followPolicy.observeFocusedWindowDisplay(
            displayID: displayID,
            currentCursorPoint: cursorPt,
            currentCursorDisplayID: cursorScreenID
        )
        applyFollowAction(action)
    }

    private func handleWorkspaceActivation(_ note: Notification) {
        guard let panel, panel.isVisible else { return }
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        if app.processIdentifier == getpid() { return }
        // Keep the floating HUD cleanly ordered above newly activated/fullscreen apps without waiting.
        if hudView?.isCurrentlyDragging != true {
            panel.orderFrontRegardless()
        }
    }

    private func handleSpaceChange() {
        guard let panel, panel.isVisible else { return }
        let preferredID = (NSScreen.main ?? Self.screenAtCursor()).flatMap(Self.displayID(for:))
        let action = followPolicy.observeSpaceChange(preferredDisplayID: preferredID)
        applyFollowAction(action, force: true)
    }

    private func handleCursorEvent(isClick: Bool) {
        guard let panel, panel.isVisible else { return }
        guard hudView?.isCurrentlyDragging != true else { return }
        let pt = NSEvent.mouseLocation
        // Reconcile stuck ghosting IMMEDIATELY on any mouse movement outside the HUD (works on 1 or N screens).
        if hudView?.isCursorInside == true || targetPanelAlpha < 0.99 || panel.alphaValue < 0.99 {
            if !panel.frame.contains(pt) {
                hudView?.clearHoverState()
            }
        }
        if let pendingID = deferredTargetDisplayID, hudView?.isCursorInside != true, !isAnimatingFrame {
            let reorder = deferredReorderFront
            deferredTargetDisplayID = nil
            deferredReorderFront = false
            snapToDisplay(id: pendingID, reorderFront: reorder, force: false)
        }
        guard NSScreen.screens.count > 1 else { return }
        guard let targetScreen = Self.screenAtCursor(),
              let targetID = Self.displayID(for: targetScreen) else { return }

        let action = followPolicy.observeCursor(
            point: pt,
            screenID: targetID,
            screenFrame: targetScreen.frame,
            isClick: isClick
        )
        switch action {
        case .none:
            if pendingEdgeScreenID != nil, targetID == followPolicy.currentDisplayID {
                pendingEdgeWork?.cancel()
                pendingEdgeWork = nil
                pendingEdgeScreenID = nil
            }
        case .snap:
            pendingEdgeWork?.cancel()
            pendingEdgeWork = nil
            pendingEdgeScreenID = nil
            applyFollowAction(action)
        case .deferEdgeSettle(let displayID, let delayMS):
            guard displayID != pendingEdgeScreenID else { return }
            pendingEdgeWork?.cancel()
            pendingEdgeScreenID = displayID
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingEdgeWork = nil
                self.pendingEdgeScreenID = nil
                guard let curScr = Self.screenAtCursor(), Self.displayID(for: curScr) == displayID else { return }
                let confirmed = self.followPolicy.confirmEdgeSettle(screenID: displayID)
                self.applyFollowAction(confirmed)
            }
            pendingEdgeWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMS), execute: work)
        }
    }

    private func applyFollowAction(_ action: FocusHUDFollowPolicy.Action, force: Bool = false) {
        switch action {
        case .none, .deferEdgeSettle:
            return
        case .snap(let displayID, let reorderFront):
            pendingEdgeWork?.cancel()
            pendingEdgeWork = nil
            pendingEdgeScreenID = nil
            snapToDisplay(id: displayID, reorderFront: reorderFront, force: force)
        }
    }

    private func snapToCursorScreenIfNeeded(force: Bool, reorderFront: Bool) {
        guard let targetScreen = Self.screenAtCursor(),
              let targetID = Self.displayID(for: targetScreen) else { return }
        followPolicy.setCurrentDisplay(targetID)
        snapToDisplay(id: targetID, reorderFront: reorderFront, force: force)
    }

    private func snapToDisplay(id targetID: CGDirectDisplayID, reorderFront: Bool, force: Bool) {
        guard let panel, panel.isVisible else { return }
        if isAnimatingFrame || hudView?.isCurrentlyDragging == true || hudView?.isCursorInside == true {
            deferredTargetDisplayID = targetID
            deferredReorderFront = deferredReorderFront || reorderFront
            return
        }
        deferredTargetDisplayID = nil
        deferredReorderFront = false
        guard let targetScreen = Self.screen(forDisplayID: targetID) ?? Self.screenAtCursor() else { return }

        // Ensure we have a relative anchor saved from the HUD's current screen before hopping.
        let anchor: RelativeAnchor
        if let saved = loadRelativeAnchor() {
            anchor = saved
        } else if let curScr = screenContaining(frame: panel.frame) {
            saveRelativeAnchor(for: panel.frame, on: curScr)
            anchor = loadRelativeAnchor() ?? RelativeAnchor(hMode: .right, hValue: 18, anchorTop: true, vInset: 18)
        } else {
            anchor = RelativeAnchor(hMode: .right, hValue: 18, anchorTop: true, vInset: 18)
        }

        let targetOrigin = origin(for: panel.frame.size, anchor: anchor, on: targetScreen)
        let moved = abs(panel.frame.origin.x - targetOrigin.x) >= 1 || abs(panel.frame.origin.y - targetOrigin.y) >= 1
        if moved || force {
            pillTooltip.hide()
            isRepositioningScreen = true
            targetPanelAlpha = 1.0
            panel.alphaValue = 1.0
            panel.setFrameOrigin(targetOrigin)
            isRepositioningScreen = false
        }
        if reorderFront || moved {
            panel.orderFrontRegardless()
        }
    }
}

private final class FocusHUDContentView: NSView {
    var onToggleCollapse: (() -> Void)?
    var onToggleDetails: (() -> Void)?
    var onToggleVectors: (() -> Void)?
    var onCycleVectorWindow: (() -> Void)?
    var onOpenBookmark: ((WorkBookmark) -> Void)?
    var onJumpToWaitingTurn: ((AgentTurn) -> Void)?
    var onDismissWaitingTurn: ((AgentTurn) -> Void)?
    var onHoverPillPreview: ((PillHoverPreview?) -> Void)?
    var onOpacityChange: ((CGFloat) -> Void)?
    var baseHeight: CGFloat = 54
    var isCurrentlyDragging: Bool { isDragging }
    var isCursorInside: Bool { isMouseInside }

    private var snapshot: FocusSnapshot?
    private var waitingTurns: [AgentTurn] = []
    private var focusedWaitingTurnID: String?
    private var collapsed = false
    private var detailsOpen = false
    private var vectorsVisible = true
    private var hoveredBucketIndex: Int?
    private var hoveredVectorIndex: Int?
    private var hoveredBookmarkID: String?
    private var hoveredWaitingTurnID: String?
    private var defaultHUDToolTip: String = ""
    private var bookmarkHitRects: [(rect: NSRect, bookmark: WorkBookmark)] = []
    private var waitingHitRects: [(rect: NSRect, turn: AgentTurn)] = []
    private var topInnerPlotRect: NSRect = .zero
    private var vectorsInnerPlotRect: NSRect = .zero
    private var vectorWindowPillRect: NSRect = .zero
    private var hoveredVectorWindowPill = false
    private var bottomInnerPlotRect: NSRect = .zero
    private var isMouseInside = false
    private var isDragging = false
    private var hoverExitTimer: Timer?

    private let collapseButton = NSButton(frame: .zero)
    private let detailsButton = NSButton(frame: .zero)
    private let vectorsButton = NSButton(frame: .zero)
    private var hoverTrackingArea: NSTrackingArea?

    private static let drawerSectionH: CGFloat = 106
    private static let vectorsStripH: CGFloat = 48
    private static let waitingStripH: CGFloat = 20
    private static let ghostAlpha: CGFloat = 0.14
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private let colorGreat      = NSColor(srgbRed: 0.20, green: 0.83, blue: 0.60, alpha: 1.0) // emerald #34d399
    private let colorGood       = NSColor(srgbRed: 0.29, green: 0.87, blue: 0.50, alpha: 1.0) // green   #4ade80
    private let colorOkay       = NSColor(srgbRed: 0.98, green: 0.78, blue: 0.20, alpha: 1.0) // amber   #fac733
    private let colorWarn       = NSColor(srgbRed: 0.98, green: 0.57, blue: 0.24, alpha: 1.0) // orange  #fb923c
    private let colorBad        = NSColor(srgbRed: 0.98, green: 0.44, blue: 0.52, alpha: 1.0) // rose    #fb7185
    private let colorComms      = NSColor(srgbRed: 0.38, green: 0.75, blue: 0.98, alpha: 1.0) // sky     #60bffa
    private let colorOps        = NSColor(srgbRed: 0.58, green: 0.65, blue: 0.76, alpha: 1.0) // slate   #94a3b8
    private let colorSwitches   = NSColor(srgbRed: 0.98, green: 0.75, blue: 0.14, alpha: 1.0) // amber   #fbbf24
    private let colorIdle       = NSColor(srgbRed: 0.58, green: 0.64, blue: 0.72, alpha: 1.0)
    private let colorMuted      = NSColor(srgbRed: 0.66, green: 0.74, blue: 0.85, alpha: 0.88)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        collapseButton.isBordered = false
        collapseButton.title = "▾"
        collapseButton.font = .systemFont(ofSize: 9.5, weight: .semibold)
        collapseButton.contentTintColor = NSColor(srgbRed: 0.72, green: 0.79, blue: 0.90, alpha: 0.85)
        collapseButton.toolTip = "Collapse / expand HUD"
        collapseButton.target = self
        collapseButton.action = #selector(clickedCollapse)
        addSubview(collapseButton)

        detailsButton.isBordered = false
        detailsButton.title = "⌄"
        detailsButton.font = .systemFont(ofSize: 9.5, weight: .bold)
        detailsButton.contentTintColor = NSColor(srgbRed: 0.64, green: 0.73, blue: 0.86, alpha: 0.82)
        detailsButton.toolTip = "Show / hide breakdown graph"
        detailsButton.target = self
        detailsButton.action = #selector(clickedDetails)
        addSubview(detailsButton)

        vectorsButton.isBordered = false
        vectorsButton.title = "3V"
        vectorsButton.font = .monospacedSystemFont(ofSize: 7.4, weight: .bold)
        vectorsButton.contentTintColor = colorGreat.withAlphaComponent(0.90)
        vectorsButton.toolTip = "Show / hide today's 3-vector sparkline"
        vectorsButton.target = self
        vectorsButton.action = #selector(clickedVectors)
        addSubview(vectorsButton)
    }
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        hoverExitTimer?.invalidate()
    }

    private func startHoverExitWatchdogIfNeeded() {
        guard hoverExitTimer == nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.reconcileHoverWithCursor()
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverExitTimer = timer
    }

    private func stopHoverExitWatchdog() {
        hoverExitTimer?.invalidate()
        hoverExitTimer = nil
    }

    /// Ground-truth check against `NSEvent.mouseLocation` so dropped `mouseExited` events,
    /// window resizes/moves out from under the cursor, or fast corner brush-pasts never leave
    /// the HUD stuck ghosted at 14% opacity.
    func reconcileHoverWithCursor() {
        guard !isDragging else { return }
        guard let win = window, win.isVisible else {
            clearHoverState()
            return
        }
        let screenPt = NSEvent.mouseLocation
        if win.frame.contains(screenPt) {
            isMouseInside = true
            startHoverExitWatchdogIfNeeded()
            let winPt = win.convertPoint(fromScreen: screenPt)
            updateHoverState(at: convert(winPt, from: nil))
        } else {
            clearHoverState()
        }
    }

    func clearHoverState() {
        stopHoverExitWatchdog()
        isMouseInside = false
        isDragging = false
        onOpacityChange?(1.0)
        if hoveredBucketIndex != nil || hoveredVectorIndex != nil || hoveredBookmarkID != nil || hoveredWaitingTurnID != nil || hoveredVectorWindowPill {
            hoveredBucketIndex = nil
            hoveredVectorIndex = nil
            hoveredBookmarkID = nil
            hoveredWaitingTurnID = nil
            hoveredVectorWindowPill = false
            onHoverPillPreview?(nil)
            self.toolTip = defaultHUDToolTip
            NSCursor.arrow.set()
            needsDisplay = true
        }
    }

    @objc private func clickedCollapse() { onToggleCollapse?() }
    @objc private func clickedDetails() { onToggleDetails?() }
    @objc private func clickedVectors() { onToggleVectors?() }

    func setVectorsVisible(_ visible: Bool) {
        vectorsVisible = visible
        vectorsButton.contentTintColor = visible
            ? colorGreat.withAlphaComponent(0.92)
            : NSColor(srgbRed: 0.56, green: 0.64, blue: 0.76, alpha: 0.55)
        if !visible { hoveredVectorIndex = nil }
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    private func isOverInteractible(_ pt: NSPoint) -> Bool {
        if collapseButton.frame.insetBy(dx: -3, dy: -3).contains(pt) { return true }
        if !detailsButton.isHidden && detailsButton.frame.insetBy(dx: -3, dy: -3).contains(pt) { return true }
        if !vectorsButton.isHidden && vectorsButton.frame.insetBy(dx: -3, dy: -3).contains(pt) { return true }
        if !collapsed {
            if topInnerPlotRect.insetBy(dx: -2, dy: -3).contains(pt) { return true }
            if vectorsVisible && (vectorsInnerPlotRect.insetBy(dx: -2, dy: -2).contains(pt) || vectorWindowPillRect.insetBy(dx: -2, dy: -2).contains(pt)) { return true }
            if waitingHitRects.contains(where: { $0.rect.insetBy(dx: -1.5, dy: -1.5).contains(pt) }) { return true }
            if detailsOpen && bottomInnerPlotRect.insetBy(dx: -2, dy: -3).contains(pt) { return true }
            if detailsOpen && bookmarkHitRects.contains(where: { $0.rect.contains(pt) }) { return true }
            // Bottom-right resize grip
            let gripRect = NSRect(x: bounds.width - 14, y: 0, width: 14, height: 14)
            if gripRect.contains(pt) { return true }
        }
        return false
    }

    private func updateHoverState(at pt: NSPoint) {
        let overInteractible = isOverInteractible(pt)
        let targetAlpha: CGFloat = (isMouseInside && !overInteractible && !isDragging) ? Self.ghostAlpha : 1.0
        onOpacityChange?(targetAlpha)

        let hoveredBmHit = (!collapsed && detailsOpen) ? bookmarkHitRects.first(where: { $0.rect.contains(pt) }) : nil
        let nextBmID = hoveredBmHit?.bookmark.id
        let hoveredWaitingHit = !collapsed ? waitingHitRects.first(where: { $0.rect.insetBy(dx: -1, dy: -1).contains(pt) }) : nil
        let hoveredWaiting = hoveredWaitingHit?.turn
        let nextWaitingID = hoveredWaiting?.id
        if nextBmID != hoveredBookmarkID || nextWaitingID != hoveredWaitingTurnID {
            hoveredBookmarkID = nextBmID
            hoveredWaitingTurnID = nextWaitingID
            if let hit = hoveredWaitingHit {
                let turn = hit.turn
                let isFocused = (focusedWaitingTurnID == turn.id)
                let title = Self.hoverDestinationTitle(for: turn)
                let age = AgentTurn.relativeAge(from: turn.tsMS, nowMS: Stamp.now().epochMS)
                let stateTag = turn.isWaitingOnQuestion ? "Waiting on question · " : ""
                let subtitle = "\(stateTag)\(turn.sourceBadge) · \(turn.hostTag) · \(age)"
                let preview = PillHoverPreview(
                    title: title,
                    subtitle: subtitle,
                    dotColor: Self.providerDotColor(for: turn),
                    isFocused: isFocused,
                    anchorRectInWindow: convert(hit.rect, to: nil)
                )
                onHoverPillPreview?(preview)
                self.toolTip = nil
            } else if let bmHit = hoveredBmHit {
                let bm = bmHit.bookmark
                let rawDetail = bm.detail.trimmingCharacters(in: .whitespacesAndNewlines)
                let title = (!rawDetail.isEmpty && rawDetail.caseInsensitiveCompare(bm.label) != .orderedSame) ? rawDetail : bm.label
                let subtitle = bm.appName.isEmpty ? bm.label : "\(bm.label) · \(bm.appName)"
                let preview = PillHoverPreview(
                    title: title,
                    subtitle: subtitle,
                    dotColor: bm.kind == .notification ? colorComms : colorGreat,
                    isFocused: false,
                    anchorRectInWindow: convert(bmHit.rect, to: nil)
                )
                onHoverPillPreview?(preview)
                self.toolTip = nil
            } else {
                onHoverPillPreview?(nil)
                self.toolTip = defaultHUDToolTip
            }
            if nextBmID != nil || nextWaitingID != nil {
                NSCursor.pointingHand.set()
            } else {
                NSCursor.arrow.set()
            }
            needsDisplay = true
        }

        guard !collapsed, let snap = snapshot, !snap.buckets.isEmpty else {
            if hoveredBucketIndex != nil {
                hoveredBucketIndex = nil
                needsDisplay = true
            }
            return
        }
        let activeRect: NSRect?
        if topInnerPlotRect.insetBy(dx: -2, dy: -3).contains(pt) {
            activeRect = topInnerPlotRect
        } else if detailsOpen && bottomInnerPlotRect.insetBy(dx: -2, dy: -3).contains(pt) {
            activeRect = bottomInnerPlotRect
        } else {
            activeRect = nil
        }

        let newIdx: Int?
        if let rect = activeRect, rect.width > 0 {
            let rel = max(0, min(0.9999, (pt.x - rect.minX) / rect.width))
            newIdx = Int(rel * CGFloat(snap.buckets.count))
        } else {
            newIdx = nil
        }

        let overWindowPill = (!collapsed && vectorsVisible && vectorWindowPillRect.insetBy(dx: -2, dy: -2).contains(pt))
        if overWindowPill != hoveredVectorWindowPill {
            hoveredVectorWindowPill = overWindowPill
            if overWindowPill {
                NSCursor.pointingHand.set()
                self.toolTip = "Click to switch window (15m · 30m · 1h · Day)"
            } else if hoveredBookmarkID == nil && hoveredWaitingTurnID == nil {
                NSCursor.arrow.set()
                self.toolTip = defaultHUDToolTip
            }
            needsDisplay = true
        }

        let newVecIdx: Int?
        let vecPts = snap.liveVectors.points
        if vectorsVisible && !overWindowPill && !vecPts.isEmpty && vectorsInnerPlotRect.width > 0 && vectorsInnerPlotRect.insetBy(dx: -2, dy: -2).contains(pt) {
            let count = vecPts.count
            let rel = max(0, min(1.0, (pt.x - vectorsInnerPlotRect.minX) / vectorsInnerPlotRect.width))
            newVecIdx = count > 1 ? Int((rel * CGFloat(count - 1)).rounded()) : 0
        } else {
            newVecIdx = nil
        }

        if newIdx != hoveredBucketIndex || newVecIdx != hoveredVectorIndex {
            hoveredBucketIndex = newIdx
            hoveredVectorIndex = newVecIdx
            if let vi = newVecIdx, vi >= 0, vi < vecPts.count {
                let vp = vecPts[vi]
                let durStr = Self.compactActiveDuration(vp.activeSeconds)
                let winLabel = snap.vectorsWindow.label
                self.toolTip = String(
                    format: "%@ @ %@ (%@ active) · %@\nFlow %.0f · Inward %.0f · Outward %.0f",
                    winLabel, vp.label, durStr, snap.liveVectors.archetype, vp.flow, vp.research, vp.external
                )
            } else if !overWindowPill && hoveredWaitingTurnID == nil {
                self.toolTip = defaultHUDToolTip
            }
            needsDisplay = true
        }
    }

    override func mouseEntered(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard bounds.contains(pt), window?.frame.contains(NSEvent.mouseLocation) ?? false else {
            clearHoverState()
            return
        }
        isMouseInside = true
        startHoverExitWatchdogIfNeeded()
        updateHoverState(at: pt)
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard bounds.contains(pt), window?.frame.contains(NSEvent.mouseLocation) ?? false else {
            clearHoverState()
            return
        }
        isMouseInside = true
        startHoverExitWatchdogIfNeeded()
        updateHoverState(at: pt)
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseExited(with event: NSEvent) {
        clearHoverState()
    }

    override func mouseDown(with event: NSEvent) {
        onHoverPillPreview?(nil)
        let pt = convert(event.locationInWindow, from: nil)
        if !collapsed && vectorsVisible && vectorWindowPillRect.insetBy(dx: -2, dy: -2).contains(pt) {
            hoveredVectorIndex = nil
            onCycleVectorWindow?()
            return
        }
        if !collapsed, let waitingHit = waitingHitRects.first(where: { $0.rect.insetBy(dx: -1.5, dy: -1.5).contains(pt) }) {
            NSCursor.arrow.set()
            onJumpToWaitingTurn?(waitingHit.turn)
            return
        }
        if !collapsed && detailsOpen, let hit = bookmarkHitRects.first(where: { $0.rect.insetBy(dx: -2, dy: -2).contains(pt) }) {
            NSCursor.arrow.set()
            onOpenBookmark?(hit.bookmark)
            return
        }
        isDragging = true
        onOpacityChange?(0.90)
        window?.performDrag(with: event)
        isDragging = false
        reconcileHoverWithCursor()
    }

    override func mouseUp(with event: NSEvent) {
        isDragging = false
        reconcileHoverWithCursor()
        super.mouseUp(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if !collapsed && vectorsVisible && vectorWindowPillRect.insetBy(dx: -2, dy: -2).contains(pt) {
            hoveredVectorIndex = nil
            onCycleVectorWindow?()
            return
        }
        if !collapsed, let waitingHit = waitingHitRects.first(where: { $0.rect.insetBy(dx: -1.5, dy: -1.5).contains(pt) }) {
            onDismissWaitingTurn?(waitingHit.turn)
            return
        }
        super.rightMouseDown(with: event)
    }

    func updateWaitingTurns(_ turns: [AgentTurn]) {
        self.waitingTurns = turns
        if let hid = hoveredWaitingTurnID, !self.waitingTurns.contains(where: { $0.id == hid }) {
            hoveredWaitingTurnID = nil
            onHoverPillPreview?(nil)
            self.toolTip = defaultHUDToolTip
            NSCursor.arrow.set()
        }
        needsDisplay = true
    }

    func updateFocusedWaitingTurnID(_ id: String?) {
        guard focusedWaitingTurnID != id else { return }
        focusedWaitingTurnID = id
        needsDisplay = true
    }

    func update(snapshot: FocusSnapshot, waitingTurns: [AgentTurn], collapsed: Bool, detailsOpen: Bool, vectorsVisible: Bool) {
        let layoutChanged = (self.collapsed != collapsed || self.detailsOpen != detailsOpen || self.vectorsVisible != vectorsVisible)
        self.snapshot = snapshot
        self.waitingTurns = waitingTurns
        self.collapsed = collapsed
        self.detailsOpen = detailsOpen
        self.vectorsVisible = vectorsVisible
        if layoutChanged {
            if collapsed {
                bookmarkHitRects.removeAll()
                waitingHitRects.removeAll()
                hoveredBookmarkID = nil
                hoveredWaitingTurnID = nil
                hoveredBucketIndex = nil
                hoveredVectorIndex = nil
                onHoverPillPreview?(nil)
                NSCursor.arrow.set()
            }
            collapseButton.title = collapsed ? "▸" : "▾"
            detailsButton.isHidden = collapsed
            detailsButton.title = detailsOpen ? "⌃" : "⌄"
            vectorsButton.isHidden = collapsed
            if collapsed {
                hoveredBucketIndex = nil
                hoveredVectorIndex = nil
            }
            if !vectorsVisible { hoveredVectorIndex = nil }
            needsLayout = true
        }
        vectorsButton.contentTintColor = vectorsVisible
            ? colorGreat.withAlphaComponent(0.92)
            : NSColor(srgbRed: 0.56, green: 0.64, blue: 0.76, alpha: 0.55)
        let opsPct = max(0, 1.0 - snapshot.creationFraction - snapshot.commsFraction - snapshot.distractionFraction) * 100
        let tempoLabel = snapshot.activityLevel >= 3 ? "Active (high)" : (snapshot.activityLevel == 2 ? "Active" : (snapshot.activityLevel == 1 ? "Light input" : "Passive / waiting"))
        let lv = snapshot.liveVectors
        let tv = snapshot.todayVectors
        let todayDur = Self.compactActiveDuration(tv.activeSeconds)
        let paceTag = tv.isOnPace ? ", on-pace" : ""
        defaultHUDToolTip = String(
            format: "Focus Score %d/100 · %@ · %@ (%.0f k/m)\nCreating %.0f%% · Comms %.0f%% · Ops %.0f%% · Distracted %.0f%% · %.1f switches/min\nLast %@ (%@): Flow %d · Inward %d · Outward %d\nToday %@ (%@%@): Flow %d · Inward %d · Outward %d",
            snapshot.score,
            snapshot.reason,
            tempoLabel,
            snapshot.keysPerMin,
            snapshot.creationFraction * 100,
            snapshot.commsFraction * 100,
            opsPct,
            snapshot.distractionFraction * 100,
            snapshot.oscPerMin,
            snapshot.vectorsWindow.label,
            lv.archetype,
            lv.flow,
            lv.research,
            lv.external,
            todayDur,
            tv.archetype,
            paceTag,
            tv.flow,
            tv.research,
            tv.external
        )
        if hoveredWaitingTurnID == nil && hoveredVectorIndex == nil {
            self.toolTip = defaultHUDToolTip
        }
        detailsButton.contentTintColor = snapshot.bookmarks.isEmpty
            ? NSColor(srgbRed: 0.64, green: 0.73, blue: 0.86, alpha: 0.82)
            : colorComms
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let btnSize: CGFloat = 14
        let btnY = collapsed ? (bounds.height - btnSize) * 0.5 : (bounds.height - btnSize - 2)
        collapseButton.frame = NSRect(x: bounds.width - btnSize - 3, y: btnY, width: btnSize, height: btnSize)
        detailsButton.isHidden = collapsed
        detailsButton.frame = NSRect(x: bounds.width - btnSize * 2 - 4, y: btnY, width: btnSize, height: btnSize)
        vectorsButton.isHidden = collapsed
        vectorsButton.frame = NSRect(x: bounds.width - btnSize * 2 - 22, y: btnY, width: 17, height: btnSize)
    }

    private static func compactActiveDuration(_ seconds: Double) -> String {
        let mins = Int((max(0, seconds) / 60.0).rounded())
        if mins < 60 { return "\(mins)m" }
        return String(format: "%.1fh", seconds / 3600.0)
    }

    private func color(forScore score: Int) -> NSColor {
        if score >= 85 { return colorGreat }
        if score >= 70 { return colorGood }
        if score >= 52 { return colorOkay }
        if score >= 38 { return colorWarn }
        return colorBad
    }

    private func verdict(for snap: FocusSnapshot?) -> (label: String, color: NSColor) {
        guard let snap else { return ("STARTING", colorIdle) }
        switch snap.state {
        case .idle:
            if snap.activeSeconds15m >= 1 && snap.activeSeconds15m < 60 {
                return ("WARMING", colorIdle)
            }
            return ("IDLE", colorIdle)
        case .drift:
            return ("OFF TRACK", colorBad)
        case .thrash:
            return ("SCATTERED", snap.score < 40 ? colorBad : colorWarn)
        case .slipping:
            return ("SLIPPING", colorWarn)
        case .flow:
            return (snap.score >= 88 ? "LOCKED IN" : "DOING WELL", colorGreat)
        case .deepWork, .comms, .ops, .working:
            if snap.score >= 88 { return ("LOCKED IN", colorGreat) }
            if snap.score >= 70 { return ("DOING WELL", colorGood) }
            if snap.score >= 52 { return ("DOING OKAY", colorOkay) }
            if snap.score >= 38 { return ("SLIPPING", colorWarn) }
            return ("OFF TRACK", colorBad)
        }
    }

    private func primaryDriver(state: FocusState, creation: Double, comms: Double, distraction: Double, oscPerMin: Double, activeSeconds: Double, compact: Bool) -> (text: String, color: NSColor) {
        if state == .idle || activeSeconds < 15 { return ("Idle", colorIdle) }
        if state == .drift || state == .slipping || distraction >= 0.25 {
            return (String(format: compact ? "Ds %.0f%%" : "Distr %.0f%%", distraction * 100), colorBad)
        }
        if state == .thrash || oscPerMin >= 0.80 {
            return (String(format: "%.1f/m", oscPerMin), colorWarn)
        }
        let ops = max(0, 1.0 - creation - comms - distraction)
        if creation >= comms && creation >= ops {
            return (String(format: compact ? "Cr %.0f%%" : "Create %.0f%%", creation * 100), colorGreat)
        }
        if comms >= ops {
            return (String(format: compact ? "Cm %.0f%%" : "Comms %.0f%%", comms * 100), colorComms)
        }
        return (String(format: compact ? "Op %.0f%%" : "Ops %.0f%%", ops * 100), colorGood)
    }

    private func timeRangeString(for bucket: FocusBucketSummary, compact: Bool) -> String {
        let startSec = Double(bucket.bucketIndex * FocusStateTracker.bucketDurationMS) / 1000.0
        if compact {
            return Self.timeFormatter.string(from: Date(timeIntervalSince1970: startSec))
        }
        let endSec = startSec + Double(FocusStateTracker.bucketDurationMS) / 1000.0
        return "\(Self.timeFormatter.string(from: Date(timeIntervalSince1970: startSec)))–\(Self.timeFormatter.string(from: Date(timeIntervalSince1970: endSec)))"
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let snap = snapshot
        let isCompactW = bounds.width < 205
        let hoveredBucket: FocusBucketSummary? = {
            guard let snap, let idx = hoveredBucketIndex, idx >= 0, idx < snap.buckets.count else { return nil }
            return snap.buckets[idx]
        }()

        let v = verdict(for: snap)
        let accent: NSColor
        if let hb = hoveredBucket {
            accent = hb.activeSeconds >= 15 ? color(forScore: hb.score) : colorIdle
        } else {
            accent = v.color
        }

        // Rounded dark glass card with accent border
        let cardRect = bounds.insetBy(dx: 1.0, dy: 1.0)
        let cornerR: CGFloat = isCompactW ? 8 : 10
        let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: cornerR, yRadius: cornerR)
        NSColor(srgbRed: 0.067, green: 0.082, blue: 0.122, alpha: 0.94).setFill()
        cardPath.fill()

        ctx.saveGState()
        accent.withAlphaComponent(0.26).setStroke()
        let glowPath = NSBezierPath(roundedRect: cardRect.insetBy(dx: -0.4, dy: -0.4), xRadius: cornerR + 0.4, yRadius: cornerR + 0.4)
        glowPath.lineWidth = 1.6
        glowPath.stroke()
        accent.withAlphaComponent(0.82).setStroke()
        cardPath.lineWidth = 1.0
        cardPath.stroke()
        ctx.restoreGState()

        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail

        if collapsed {
            let cy = (bounds.height - 12) * 0.5
            let dotRect = NSRect(x: 6, y: (bounds.height - 5.5) * 0.5, width: 5.5, height: 5.5)
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 4, color: accent.withAlphaComponent(0.85).cgColor)
            accent.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            ctx.restoreGState()

            var cursorX: CGFloat = 14
            if let snap, snap.state != .idle {
                let scoreAttr = NSAttributedString(
                    string: "\(snap.score)",
                    attributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .bold),
                        .foregroundColor: accent
                    ]
                )
                scoreAttr.draw(at: NSPoint(x: cursorX, y: cy))
                cursorX += scoreAttr.size().width + 4
            }
            let titleAttr = NSAttributedString(
                string: v.label,
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 8.5, weight: .bold),
                    .foregroundColor: NSColor.white.withAlphaComponent(0.92)
                ]
            )
            titleAttr.draw(at: NSPoint(x: cursorX, y: cy + 0.5))
            cursorX += titleAttr.size().width + 4

            if let dom = snap?.dominantContext, !dom.isEmpty {
                let remW = bounds.width - cursorX - 20
                if remW >= 22 {
                    NSAttributedString(
                        string: "· \(dom)",
                        attributes: [
                            .font: NSFont.systemFont(ofSize: 8.0, weight: .medium),
                            .foregroundColor: colorMuted,
                            .paragraphStyle: para
                        ]
                    ).draw(in: NSRect(x: cursorX, y: cy + 0.5, width: remW, height: 12))
                }
            }
            return
        }

        // Top row: glowing dot + verdict (or hovered time) + dominant context
        let headerH: CGFloat = isCompactW ? 16 : 20
        let headerY = bounds.height - headerH + 1
        let dotSize: CGFloat = isCompactW ? 5.5 : 7.0
        let dotX: CGFloat = isCompactW ? 6 : 9
        let dotRect = NSRect(x: dotX, y: headerY + (isCompactW ? 3.0 : 3.5), width: dotSize, height: dotSize)
        let isPassive = (hoveredBucket == nil && (snap?.activityLevel ?? 0) == 0 && snap?.state != .idle)
        ctx.saveGState()
        if isPassive {
            // Hollow ring when passively waiting/reading (0 live input) so you instantly see nothing is happening
            accent.withAlphaComponent(0.80).setStroke()
            let ring = NSBezierPath(ovalIn: dotRect.insetBy(dx: 0.6, dy: 0.6))
            ring.lineWidth = 1.2
            ring.stroke()
        } else {
            ctx.setShadow(offset: .zero, blur: 4, color: accent.withAlphaComponent(0.85).cgColor)
            accent.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
        }
        ctx.restoreGState()

        let hoveredVecPt: IntradayVectorPoint? = {
            guard vectorsVisible, let snap, let vi = hoveredVectorIndex, vi >= 0, vi < snap.liveVectors.points.count else { return nil }
            return snap.liveVectors.points[vi]
        }()

        let headerLabel: String
        let headerContext: String
        if let vp = hoveredVecPt {
            headerLabel = vp.label
            headerContext = "· \(snap?.vectorsWindow.label ?? "30m") · \(snap?.liveVectors.archetype ?? "3V")"
        } else if let hb = hoveredBucket {
            headerLabel = timeRangeString(for: hb, compact: isCompactW)
            if hb.activeSeconds < 15 {
                headerContext = "· Idle"
            } else if !hb.dominantContext.isEmpty {
                headerContext = "· \(hb.dominantContext)"
            } else {
                headerContext = ""
            }
        } else {
            headerLabel = v.label
            headerContext = (snap?.dominantContext.isEmpty == false) ? "· \(snap!.dominantContext)" : ""
        }

        let stateFont = NSFont.monospacedSystemFont(ofSize: isCompactW ? 8.5 : 10.0, weight: .bold)
        let stateAttr = NSAttributedString(string: headerLabel, attributes: [.font: stateFont, .foregroundColor: accent])
        let stateX = dotX + dotSize + 4
        stateAttr.draw(at: NSPoint(x: stateX, y: headerY + 1))
        let afterStateX = stateX + stateAttr.size().width + 4

        let rightButtonsReserve: CGFloat = 52
        let maxCtxW = bounds.width - afterStateX - rightButtonsReserve
        if !headerContext.isEmpty && maxCtxW >= 20 {
            NSAttributedString(
                string: headerContext,
                attributes: [
                    .font: NSFont.systemFont(ofSize: isCompactW ? 8.0 : 9.0, weight: .medium),
                    .foregroundColor: NSColor(srgbRed: 0.84, green: 0.89, blue: 0.96, alpha: 0.86),
                    .paragraphStyle: para
                ]
            ).draw(in: NSRect(x: afterStateX, y: headerY + 1, width: maxCtxW, height: 13))
        }

        guard let snap else {
            NSAttributedString(
                string: "Starting…",
                attributes: [.font: NSFont.systemFont(ofSize: 8.5), .foregroundColor: colorMuted]
            ).draw(at: NSPoint(x: 8, y: 12))
            return
        }

        // Top section layout — anchored strictly from top edge (bounds.height) with fixed rightColW
        // so showing/hiding waiting pills or opening the breakdown drawer NEVER moves the top graph by even 1px!
        let sidePad: CGFloat = isCompactW ? 5 : 8
        let bottomPad: CGFloat = isCompactW ? 5 : 7
        let rightColW: CGFloat = isCompactW ? 36 : 68
        let colGap: CGFloat = isCompactW ? 5 : 7

        let topBodyH = max(24, baseHeight - headerH - 2 - bottomPad)
        let topSectionBottom = bounds.height - headerH - 2 - topBodyH
        let plotW = max(60, bounds.width - sidePad * 2 - rightColW - colGap)
        let topPlotRect = NSRect(x: sidePad, y: topSectionBottom, width: plotW, height: topBodyH)
        let topRightRect = NSRect(x: topPlotRect.maxX + colGap, y: topSectionBottom, width: rightColW, height: topBodyH)

        // --- TOP GRAPH: 60m Focus Score bars ---
        drawPlotWell(topPlotRect, radius: isCompactW ? 4.5 : 6)
        let topInner = topPlotRect.insetBy(dx: isCompactW ? 3 : 5, dy: isCompactW ? 3 : 5)
        topInnerPlotRect = topInner

        let goodY = topInner.minY + 0.70 * topInner.height
        let refLine = NSBezierPath()
        refLine.move(to: NSPoint(x: topInner.minX, y: goodY))
        refLine.line(to: NSPoint(x: topInner.maxX, y: goodY))
        refLine.setLineDash([2.0, 2.0], count: 2, phase: 0)
        refLine.lineWidth = 0.7
        colorGreat.withAlphaComponent(0.32).setStroke()
        refLine.stroke()

        let buckets = snap.buckets
        let count = max(1, buckets.count)
        let slotW = topInner.width / CGFloat(count)
        let barW = max(3.0, slotW - (isCompactW ? 1.8 : 2.8))

        for (i, b) in buckets.enumerated() {
            let x = topInner.minX + CGFloat(i) * slotW + (slotW - barW) * 0.5
            let isHovered = (hoveredBucketIndex == i)
            let isLatest = (i == buckets.count - 1)
            let dimOther = (hoveredBucketIndex != nil && !isHovered)

            if isHovered {
                let colBg = NSRect(x: topInner.minX + CGFloat(i) * slotW, y: topInner.minY - 1, width: slotW, height: topInner.height + 2)
                NSColor.white.withAlphaComponent(0.10).setFill()
                NSBezierPath(roundedRect: colBg, xRadius: 2.0, yRadius: 2.0).fill()
            }

            if b.activeSeconds >= 15 {
                let frac = max(0.10, CGFloat(b.score) / 100.0)
                let barH = frac * topInner.height
                let barRect = NSRect(x: x, y: topInner.minY, width: barW, height: barH)
                let barColor = color(forScore: b.score)
                let alpha: CGFloat = isHovered ? 1.0 : (dimOther ? 0.36 : (isLatest ? 0.96 : 0.78))
                barColor.withAlphaComponent(alpha).setFill()
                let barPath = NSBezierPath(roundedRect: barRect, xRadius: isCompactW ? 1.2 : 1.8, yRadius: isCompactW ? 1.2 : 1.8)
                barPath.fill()
                if isHovered {
                    NSColor.white.withAlphaComponent(0.88).setStroke()
                    barPath.lineWidth = 0.9
                    barPath.stroke()
                }
            } else {
                let idleRect = NSRect(x: x, y: topInner.minY, width: barW, height: 1.5)
                NSColor(srgbRed: 0.45, green: 0.52, blue: 0.64, alpha: isHovered ? 0.85 : 0.30).setFill()
                idleRect.fill()
            }
        }

        // --- TOP RIGHT READOUT: Score (+ driver when tall enough) ---
        let displayScoreStr: String
        let displayDriver: (text: String, color: NSColor)
        if let hb = hoveredBucket {
            displayScoreStr = hb.activeSeconds >= 15 ? "\(hb.score)" : "—"
            displayDriver = primaryDriver(
                state: hb.state,
                creation: hb.creationFraction,
                comms: hb.commsFraction,
                distraction: hb.distractionFraction,
                oscPerMin: hb.oscPerMin,
                activeSeconds: hb.activeSeconds,
                compact: isCompactW
            )
        } else {
            displayScoreStr = snap.state == .idle ? "—" : "\(snap.score)"
            displayDriver = primaryDriver(
                state: snap.state,
                creation: snap.creationFraction,
                comms: snap.commsFraction,
                distraction: snap.distractionFraction,
                oscPerMin: snap.oscPerMin,
                activeSeconds: snap.activeSeconds15m,
                compact: isCompactW
            )
        }

        let showDriver = topBodyH >= 38
        let scoreFontSize: CGFloat = showDriver
            ? min(28, max(16, topBodyH * 0.44))
            : min(19, max(13.5, topBodyH * 0.52))
        let scoreAttr = NSAttributedString(
            string: displayScoreStr,
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: scoreFontSize, weight: .bold),
                .foregroundColor: accent
            ]
        )
        let scoreSize = scoreAttr.size()

        if showDriver {
            let driverAttr = NSAttributedString(
                string: displayDriver.text,
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: isCompactW ? 8.0 : 9.0, weight: .semibold),
                    .foregroundColor: displayDriver.color.withAlphaComponent(0.92)
                ]
            )
            let driverSize = driverAttr.size()
            let blockH = scoreSize.height + driverSize.height + 7.5
            let driverY = topRightRect.midY - blockH * 0.5 + 7.5
            let scoreY = driverY + driverSize.height
            scoreAttr.draw(at: NSPoint(x: topRightRect.midX - scoreSize.width * 0.5, y: scoreY))
            driverAttr.draw(at: NSPoint(x: topRightRect.midX - driverSize.width * 0.5, y: driverY))
            drawActivityTempo(level: snap.activityLevel, centerX: topRightRect.midX, y: driverY - 7.0)
        } else {
            let blockH = scoreSize.height + 6.5
            let meterY = topRightRect.midY - blockH * 0.5
            scoreAttr.draw(at: NSPoint(
                x: topRightRect.midX - scoreSize.width * 0.5,
                y: meterY + 6.5
            ))
            drawActivityTempo(level: snap.activityLevel, centerX: topRightRect.midX, y: meterY)
        }

        // --- HIDEABLE RESPONSIVE 3-VECTOR SPARKLINE STRIP (Flow · Inward · Outward over 15m/30m/1h/Day) ---
        let activeVectorsH: CGFloat = vectorsVisible ? Self.vectorsStripH : 0
        let vectorsSectionBottom = topSectionBottom - activeVectorsH
        vectorsInnerPlotRect = .zero
        vectorWindowPillRect = .zero
        if vectorsVisible {
            let lv = snap.liveVectors
            let fullStripW = max(80, bounds.width - sidePad * 2)
            let labelsRowH: CGFloat = 13.0
            let vWellH = max(22.0, Self.vectorsStripH - labelsRowH - 4.0)
            let vLabelsY = vectorsSectionBottom + 1.0
            let vWellY = vLabelsY + labelsRowH + 1.5
            let vPlotRect = NSRect(x: sidePad, y: vWellY, width: fullStripW, height: vWellH)
            drawPlotWell(vPlotRect, radius: isCompactW ? 4.0 : 5.0)
            let vInner = vPlotRect.insetBy(dx: isCompactW ? 4.0 : 5.5, dy: 3.0)
            vectorsInnerPlotRect = vInner

            // Subtle 50-line midline reference so rises & dips read at a glance
            let refY = vInner.minY + 0.50 * vInner.height
            let vRef = NSBezierPath()
            vRef.move(to: NSPoint(x: vInner.minX, y: refY))
            vRef.line(to: NSPoint(x: vInner.maxX, y: refY))
            vRef.setLineDash([1.5, 2.5], count: 2, phase: 0)
            vRef.lineWidth = 0.65
            NSColor.white.withAlphaComponent(0.15).setStroke()
            vRef.stroke()

            let pts = lv.points
            let cFlow = colorGreat
            let cExt = colorSwitches
            let cRes = colorComms
            let activePts = pts.filter { $0.activeSeconds >= 10 }

            if pts.count >= 2 && !activePts.isEmpty {
                let xOf: (Int) -> CGFloat = { idx in
                    vInner.minX + (CGFloat(idx) / CGFloat(pts.count - 1)) * vInner.width
                }
                let yOf: (Double) -> CGFloat = { val in
                    vInner.minY + CGFloat(max(0, min(100, val)) / 100.0) * vInner.height
                }

                // Subtle translucent emerald fill beneath Flow segments for immediate visual contrast
                var runStart: Int? = nil
                func fillFlowRun(start: Int, end: Int) {
                    guard end > start else { return }
                    let area = NSBezierPath()
                    area.move(to: NSPoint(x: xOf(start), y: vInner.minY))
                    for j in start...end {
                        area.line(to: NSPoint(x: xOf(j), y: yOf(pts[j].flow)))
                    }
                    area.line(to: NSPoint(x: xOf(end), y: vInner.minY))
                    area.close()
                    cFlow.withAlphaComponent(0.13).setFill()
                    area.fill()
                }
                for (i, p) in pts.enumerated() {
                    if p.activeSeconds >= 10 {
                        if runStart == nil { runStart = i }
                    } else if let rs = runStart {
                        fillFlowRun(start: rs, end: i - 1)
                        runStart = nil
                    }
                }
                if let rs = runStart { fillFlowRun(start: rs, end: pts.count - 1) }

                let series: [(KeyPath<IntradayVectorPoint, Double>, NSColor, CGFloat)] = [
                    (\.research, cRes, 1.55),
                    (\.external, cExt, 1.55),
                    (\.flow, cFlow, 1.85),
                ]
                for (kp, col, lw) in series {
                    let path = NSBezierPath()
                    var drawing = false
                    var lastActivePt: NSPoint? = nil
                    for (i, p) in pts.enumerated() {
                        guard p.activeSeconds >= 10 else {
                            drawing = false
                            continue
                        }
                        let pt = NSPoint(x: xOf(i), y: yOf(p[keyPath: kp]))
                        if !drawing {
                            path.move(to: pt)
                            drawing = true
                        } else {
                            path.line(to: pt)
                        }
                        lastActivePt = pt
                    }
                    col.withAlphaComponent(0.95).setStroke()
                    path.lineWidth = lw
                    path.lineJoinStyle = .round
                    path.lineCapStyle = .round
                    path.stroke()

                    // Crisp endpoint dot at the latest active point so live separation is obvious at a glance
                    if hoveredVectorIndex == nil, let endPt = lastActivePt {
                        col.setFill()
                        NSBezierPath(ovalIn: NSRect(x: endPt.x - 1.9, y: endPt.y - 1.9, width: 3.8, height: 3.8)).fill()
                    }
                }

                if let vi = hoveredVectorIndex, vi >= 0, vi < pts.count {
                    let hx = xOf(vi)
                    let curLine = NSBezierPath()
                    curLine.move(to: NSPoint(x: hx, y: vInner.minY))
                    curLine.line(to: NSPoint(x: hx, y: vInner.maxY))
                    NSColor.white.withAlphaComponent(0.50).setStroke()
                    curLine.lineWidth = 0.85
                    curLine.stroke()
                    let p = pts[vi]
                    if p.activeSeconds >= 10 {
                        for (val, col) in [(p.research, cRes), (p.external, cExt), (p.flow, cFlow)] {
                            col.setFill()
                            NSBezierPath(ovalIn: NSRect(x: hx - 2.2, y: yOf(val) - 2.2, width: 4.4, height: 4.4)).fill()
                        }
                    }
                }
            } else if activePts.count == 1, let p = activePts.first {
                let vals: [(Double, NSColor)] = [(p.flow, cFlow), (p.research, cRes), (p.external, cExt)]
                let rowH = (vInner.height - 2.0) / 3.0
                for (i, (val, col)) in vals.enumerated() {
                    let y = vInner.maxY - CGFloat(i + 1) * rowH - CGFloat(i) * 1.0
                    let fw = max(2.0, CGFloat(max(0, min(100, val)) / 100.0) * vInner.width)
                    col.withAlphaComponent(0.88).setFill()
                    NSBezierPath(roundedRect: NSRect(x: vInner.minX, y: y, width: fw, height: max(3.0, rowH - 0.5)), xRadius: 1.2, yRadius: 1.2).fill()
                }
            } else {
                NSAttributedString(
                    string: "Flow · Inward · Outward…",
                    attributes: [.font: NSFont.systemFont(ofSize: 7.4, weight: .medium), .foregroundColor: colorMuted.withAlphaComponent(0.65)]
                ).draw(at: NSPoint(x: vInner.minX + 26, y: vInner.midY - 4.5))
            }

            // Clickable window-length pill in top-left of the 3-vector well (15m · 30m · 1h · Day)
            let pillAttr = NSAttributedString(
                string: snap.vectorsWindow.label,
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 6.9, weight: .bold),
                    .foregroundColor: hoveredVectorWindowPill
                        ? NSColor.white
                        : NSColor(srgbRed: 0.84, green: 0.90, blue: 0.98, alpha: 0.86),
                ]
            )
            let psz = pillAttr.size()
            let pillW = psz.width + 6.0
            let pillH = psz.height + 2.0
            let pillRect = NSRect(x: vPlotRect.minX + 2.5, y: vPlotRect.maxY - pillH - 2.0, width: pillW, height: pillH)
            vectorWindowPillRect = pillRect
            let pillBg = NSBezierPath(roundedRect: pillRect, xRadius: 3.0, yRadius: 3.0)
            NSColor(srgbRed: 0.08, green: 0.11, blue: 0.17, alpha: hoveredVectorWindowPill ? 0.96 : 0.78).setFill()
            pillBg.fill()
            NSColor.white.withAlphaComponent(hoveredVectorWindowPill ? 0.55 : 0.18).setStroke()
            pillBg.lineWidth = 0.65
            pillBg.stroke()
            pillAttr.draw(at: NSPoint(x: pillRect.minX + 3.0, y: pillRect.minY + 1.0))

            // Subtle top-right active duration badge for the visible horizon
            let badgeSec = hoveredVecPt?.activeSeconds ?? lv.activeSeconds
            if badgeSec >= 60 {
                let badgeText = Self.compactActiveDuration(badgeSec)
                let badgeAttr = NSAttributedString(
                    string: badgeText,
                    attributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 6.8, weight: .medium),
                        .foregroundColor: NSColor.white.withAlphaComponent(0.48),
                    ]
                )
                let bsz = badgeAttr.size()
                badgeAttr.draw(at: NSPoint(x: vInner.maxX - bsz.width - 1.0, y: vInner.maxY - bsz.height + 1.0))
            }

            // Full-word color-coded readout row directly beneath the sparkline
            let dispF = hoveredVecPt.map { Int($0.flow.rounded()) } ?? lv.flow
            let dispE = hoveredVecPt.map { Int($0.external.rounded()) } ?? lv.external
            let dispR = hoveredVecPt.map { Int($0.research.rounded()) } ?? lv.research
            let hasV = hoveredVecPt.map { $0.activeSeconds >= 10 } ?? (!activePts.isEmpty || lv.activeSeconds >= 30)
            let vFont = NSFont.monospacedDigitSystemFont(ofSize: isCompactW ? 7.8 : 8.6, weight: .semibold)
            let items3: [(String, NSColor)] = [
                (hasV ? "Flow \(dispF)" : "Flow —", cFlow),
                (hasV ? "Inward \(dispR)" : "Inward —", cRes),
                (hasV ? "Outward \(dispE)" : "Outward —", cExt),
            ]
            let attrs3 = items3.map { (txt, col) in
                NSAttributedString(string: txt, attributes: [.font: vFont, .foregroundColor: col.withAlphaComponent(0.95)])
            }
            let totalW = attrs3.reduce(CGFloat(0)) { $0 + $1.size().width }
            let gapW = max(4.0, (fullStripW - totalW) / 2.0)
            var curX = sidePad + max(0, (fullStripW - (totalW + gapW * 2.0)) * 0.5)
            for attr in attrs3 {
                let sz = attr.size()
                let ry = vLabelsY + (labelsRowH - sz.height) * 0.5
                attr.draw(at: NSPoint(x: curX, y: ry))
                curX += sz.width + gapW
            }
        }

        // --- DYNAMIC WAITING-AGENT PILL STRIP (ONLY shown when 1..3 agents are actually waiting!) ---
        waitingHitRects = []
        let activeWaitingH: CGFloat = waitingTurns.isEmpty ? 0 : Self.waitingStripH
        let contentBelowTopY = vectorsSectionBottom - activeWaitingH
        if !waitingTurns.isEmpty {
            let maxVisible = bounds.width >= 240 ? 4 : 3
            let shown = Array(waitingTurns.prefix(maxVisible))
            let overflowCount = max(0, waitingTurns.count - shown.count)
            let pillGap: CGFloat = isCompactW ? 3.5 : 5.0
            let pillH: CGFloat = 15.5
            let pillY = contentBelowTopY + 1.0
            let usableW = bounds.width - sidePad * 2
            let overflowBadgeW: CGFloat = overflowCount > 0 ? 22.0 : 0
            let pillsAreaW = usableW - (overflowCount > 0 ? (overflowBadgeW + pillGap) : 0)
            let pillW = (pillsAreaW - pillGap * CGFloat(shown.count - 1)) / CGFloat(shown.count)
            let pillFont = NSFont.systemFont(ofSize: isCompactW ? 8.1 : 8.8, weight: .semibold)
            let leftTrunc = NSMutableParagraphStyle()
            leftTrunc.alignment = .left
            leftTrunc.lineBreakMode = .byTruncatingTail

            for (idx, turn) in shown.enumerated() {
                let px = sidePad + CGFloat(idx) * (pillW + pillGap)
                let pillRect = NSRect(x: px, y: pillY, width: pillW, height: pillH)
                let isH = (hoveredWaitingTurnID == turn.id)
                let isFocused = (focusedWaitingTurnID == turn.id)
                let dotColor = Self.providerDotColor(for: turn)
                let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 4.5, yRadius: 4.5)
                if isFocused {
                    // Distinct emerald background highlight when the user is currently focused on this terminal/agent
                    colorGreat.withAlphaComponent(isH ? 0.44 : 0.30).setFill()
                    pillPath.fill()
                    colorGreat.withAlphaComponent(isH ? 1.0 : 0.92).setStroke()
                    pillPath.lineWidth = 1.1
                    pillPath.stroke()
                } else if isH {
                    dotColor.withAlphaComponent(0.32).setFill()
                    pillPath.fill()
                    dotColor.withAlphaComponent(0.95).setStroke()
                    pillPath.lineWidth = 0.9
                    pillPath.stroke()
                } else {
                    NSColor(srgbRed: 0.13, green: 0.16, blue: 0.25, alpha: 0.92).setFill()
                    pillPath.fill()
                    dotColor.withAlphaComponent(0.45).setStroke()
                    pillPath.lineWidth = 0.75
                    pillPath.stroke()
                }

                let dotSize: CGFloat = 4.6
                let labelStr = Self.compactWaitingLabel(for: turn, pillWidth: pillW)
                let labelAttr = NSAttributedString(
                    string: labelStr,
                    attributes: [
                        .font: pillFont,
                        .foregroundColor: NSColor.white.withAlphaComponent((isH || isFocused) ? 1.0 : 0.92),
                        .paragraphStyle: leftTrunc,
                    ]
                )
                let maxTextW = max(12, pillRect.width - dotSize - 10)
                let drawnTextW = min(maxTextW, ceil(labelAttr.size().width))
                let groupW = dotSize + 3.5 + drawnTextW
                let startX = pillRect.midX - groupW * 0.5
                let dotRect = NSRect(x: startX, y: pillRect.midY - dotSize * 0.5, width: dotSize, height: dotSize)
                dotColor.setFill()
                NSBezierPath(ovalIn: dotRect).fill()

                let textH = labelAttr.size().height
                let textRect = NSRect(
                    x: startX + dotSize + 3.5,
                    y: pillRect.midY - textH * 0.5 + 0.2,
                    width: drawnTextW + 1,
                    height: textH
                )
                labelAttr.draw(in: textRect)
                waitingHitRects.append((pillRect, turn))
            }
            if overflowCount > 0 {
                let badgeRect = NSRect(
                    x: sidePad + pillsAreaW + pillGap,
                    y: pillY,
                    width: overflowBadgeW,
                    height: pillH
                )
                let badgePath = NSBezierPath(roundedRect: badgeRect, xRadius: 4.5, yRadius: 4.5)
                NSColor(srgbRed: 0.16, green: 0.20, blue: 0.30, alpha: 0.92).setFill()
                badgePath.fill()
                NSColor.white.withAlphaComponent(0.22).setStroke()
                badgePath.lineWidth = 0.75
                badgePath.stroke()
                let badgeAttr = NSAttributedString(
                    string: "+\(overflowCount)",
                    attributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 7.8, weight: .bold),
                        .foregroundColor: NSColor.white.withAlphaComponent(0.86),
                    ]
                )
                let bs = badgeAttr.size()
                badgeAttr.draw(at: NSPoint(x: badgeRect.midX - bs.width * 0.5, y: badgeRect.midY - bs.height * 0.5 + 0.2))
            }
        }

        // --- OPTIONAL BOTTOM DRAWER: 4-color stacked breakdown + switches line + full-word legend ---
        // Draw whenever open OR mid-animation while height > baseHeight + activeWaitingH + 4, clipped cleanly inside the card
        // and anchored at fixed height below dividerY so the drawer glides out/in like a window shade (zero squish!).
        let drawerVisibleH = bounds.height - baseHeight - activeVectorsH - activeWaitingH
        if detailsOpen || drawerVisibleH > 4 {
            ctx.saveGState()
            cardPath.addClip()
            let revealAlpha = min(1.0, max(0.0, drawerVisibleH / (Self.drawerSectionH * 0.45)))
            ctx.setAlpha(revealAlpha)

            let dividerY = contentBelowTopY - 3.5
            let div = NSBezierPath()
            div.move(to: NSPoint(x: sidePad, y: dividerY))
            div.line(to: NSPoint(x: bounds.width - sidePad, y: dividerY))
            NSColor(srgbRed: 0.51, green: 0.70, blue: 1.0, alpha: 0.14).setStroke()
            div.lineWidth = 0.7
            div.stroke()

            let fixedDrawerH = Self.drawerSectionH - 8
            let fixedDrawerBottom = dividerY - 4 - fixedDrawerH
            let bookmarkStripH: CGFloat = 18
            let contentBottom = fixedDrawerBottom + bookmarkStripH + 3
            let contentH = fixedDrawerH - bookmarkStripH - 3
            let crF = hoveredBucket?.creationFraction ?? snap.creationFraction
            let cmF = hoveredBucket?.commsFraction ?? snap.commsFraction
            let dsF = hoveredBucket?.distractionFraction ?? snap.distractionFraction
            let swV = hoveredBucket?.oscPerMin ?? snap.oscPerMin
            let isIdleBar = (hoveredBucket != nil && hoveredBucket!.activeSeconds < 15)
            let opsF = isIdleBar ? 0.0 : max(0, 1.0 - crF - cmF - dsF)

            let rows: [(String, String, String, NSColor)] = [
                ("■", "Creating", isIdleBar ? "—" : String(format: "%.0f%%", crF * 100), colorGreat),
                ("■", "Comms",    isIdleBar ? "—" : String(format: "%.0f%%", cmF * 100), colorComms),
                ("■", "Ops",      isIdleBar ? "—" : String(format: "%.0f%%", opsF * 100), colorOps),
                ("■", "Distract", isIdleBar ? "—" : String(format: "%.0f%%", dsF * 100), colorBad),
                ("━", "Switches", isIdleBar ? "—" : String(format: "%.1f", swV), colorSwitches),
            ]

            // When compact, put the breakdown graph on top (exact same X/width as top graph!)
            // and a clean 2-column full-word legend underneath so width NEVER changes.
            let legendBelow = isCompactW
            let legendH: CGFloat = legendBelow ? 35 : 0
            let bottomPlotH = max(22, contentH - (legendBelow ? (legendH + 3) : 0))
            let bottomPlotY = contentBottom + (legendBelow ? (legendH + 3) : 0)
            let bottomPlotRect = NSRect(x: sidePad, y: bottomPlotY, width: plotW, height: bottomPlotH)

            drawPlotWell(bottomPlotRect, radius: isCompactW ? 4.5 : 6)
            let bottomInner = bottomPlotRect.insetBy(dx: isCompactW ? 3 : 5, dy: isCompactW ? 3 : 4)
            bottomInnerPlotRect = detailsOpen ? bottomInner : .zero

            var oscPoints: [NSPoint] = []
            for (i, b) in buckets.enumerated() {
                let x = bottomInner.minX + CGFloat(i) * slotW + (slotW - barW) * 0.5
                let isHovered = (hoveredBucketIndex == i)
                let isLatest = (i == buckets.count - 1)
                let dimOther = (hoveredBucketIndex != nil && !isHovered)

                if isHovered {
                    let colBg = NSRect(x: bottomInner.minX + CGFloat(i) * slotW, y: bottomInner.minY - 1, width: slotW, height: bottomInner.height + 2)
                    NSColor.white.withAlphaComponent(0.10).setFill()
                    NSBezierPath(roundedRect: colBg, xRadius: 2.0, yRadius: 2.0).fill()
                }

                if b.activeSeconds >= 15 {
                    let crH = CGFloat(b.creationFraction) * bottomInner.height
                    let cmH = CGFloat(b.commsFraction) * bottomInner.height
                    let dsH = CGFloat(b.distractionFraction) * bottomInner.height
                    let opsH = max(0, bottomInner.height - crH - cmH - dsH)
                    let mult: CGFloat = isHovered ? 1.0 : (dimOther ? 0.35 : (isLatest ? 0.94 : 0.72))

                    var cy = bottomInner.minY
                    if crH > 0.8 {
                        colorGreat.withAlphaComponent(mult).setFill()
                        NSBezierPath(roundedRect: NSRect(x: x, y: cy, width: barW, height: crH), xRadius: 1.0, yRadius: 1.0).fill()
                    }
                    cy += crH
                    if cmH > 0.8 {
                        colorComms.withAlphaComponent(mult * 0.92).setFill()
                        NSBezierPath(roundedRect: NSRect(x: x, y: cy, width: barW, height: cmH), xRadius: 0.8, yRadius: 0.8).fill()
                    }
                    cy += cmH
                    if opsH > 0.8 {
                        colorOps.withAlphaComponent(mult * 0.45).setFill()
                        NSBezierPath(roundedRect: NSRect(x: x, y: cy, width: barW, height: opsH), xRadius: 0.8, yRadius: 0.8).fill()
                    }
                    if dsH > 0.8 {
                        colorBad.withAlphaComponent(mult).setFill()
                        NSBezierPath(roundedRect: NSRect(x: x, y: bottomInner.maxY - dsH, width: barW, height: dsH), xRadius: 1.0, yRadius: 1.0).fill()
                    }
                } else {
                    NSColor(srgbRed: 0.45, green: 0.52, blue: 0.64, alpha: 0.30).setFill()
                    NSRect(x: x, y: bottomInner.minY, width: barW, height: 1.5).fill()
                }

                let oscNorm = min(1.0, b.oscPerMin / 1.6)
                oscPoints.append(NSPoint(x: x + barW * 0.5, y: bottomInner.minY + CGFloat(oscNorm) * bottomInner.height))
            }

            if oscPoints.count >= 2 {
                let poly = NSBezierPath()
                poly.move(to: oscPoints[0])
                for pt in oscPoints.dropFirst() { poly.line(to: pt) }
                colorSwitches.withAlphaComponent(0.92).setStroke()
                poly.lineWidth = 1.15
                poly.lineJoinStyle = .round
                poly.stroke()
            }

            if legendBelow {
                // Compact right slot beside bottom graph: live/hovered switches/m readout
                let swStr = isIdleBar ? "—" : String(format: "%.1f", swV)
                let swAttr = NSAttributedString(string: swStr, attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .bold),
                    .foregroundColor: colorSwitches
                ])
                let swLbl = NSAttributedString(string: "sw/m", attributes: [
                    .font: NSFont.systemFont(ofSize: 7.0, weight: .medium),
                    .foregroundColor: colorSwitches.withAlphaComponent(0.85)
                ])
                let rightXMid = bottomPlotRect.maxX + colGap + rightColW * 0.5
                let totalSwH = swAttr.size().height + swLbl.size().height
                let lblY = bottomPlotRect.midY - totalSwH * 0.5
                swLbl.draw(at: NSPoint(x: rightXMid - swLbl.size().width * 0.5, y: lblY))
                swAttr.draw(at: NSPoint(x: rightXMid - swAttr.size().width * 0.5, y: lblY + swLbl.size().height))

                // 2-column full-word legend across full width below the breakdown graph
                let fullW = bounds.width - sidePad * 2
                let colW = (fullW - 6) * 0.5
                let symFont = NSFont.systemFont(ofSize: 7.0, weight: .bold)
                let nameFont = NSFont.systemFont(ofSize: 7.8, weight: .medium)
                let valFont = NSFont.monospacedDigitSystemFont(ofSize: 7.8, weight: .semibold)
                let stepY: CGFloat = 11.5
                let topRowY = contentBottom + legendH - stepY

                for (idx, row) in rows.enumerated() {
                    let isRightCol = idx >= 3
                    let rIdx = isRightCol ? (idx - 3) : idx
                    let colX = sidePad + (isRightCol ? (colW + 6) : 0)
                    let colMaxX = colX + colW
                    let ry = topRowY - CGFloat(rIdx) * stepY
                    NSAttributedString(string: row.0, attributes: [.font: symFont, .foregroundColor: row.3])
                        .draw(at: NSPoint(x: colX, y: ry))
                    NSAttributedString(string: row.1, attributes: [.font: nameFont, .foregroundColor: row.3.withAlphaComponent(0.92)])
                        .draw(at: NSPoint(x: colX + 8.0, y: ry))
                    let valAttr = NSAttributedString(string: row.2, attributes: [.font: valFont, .foregroundColor: NSColor.white])
                    valAttr.draw(at: NSPoint(x: colMaxX - valAttr.size().width, y: ry))
                }
            } else {
                let bottomRightX = bottomPlotRect.maxX + colGap
                let rowStep = min(13.5, max(11.0, bottomPlotRect.height / CGFloat(rows.count)))
                let totalRowsH = rowStep * CGFloat(rows.count)
                let startY = bottomPlotRect.midY + totalRowsH * 0.5 - rowStep
                let symFont = NSFont.systemFont(ofSize: 8.5, weight: .bold)
                let nameFont = NSFont.systemFont(ofSize: 8.8, weight: .medium)
                let valFont = NSFont.monospacedDigitSystemFont(ofSize: 8.8, weight: .semibold)

                for (idx, row) in rows.enumerated() {
                    let ry = startY - CGFloat(idx) * rowStep
                    NSAttributedString(string: row.0, attributes: [.font: symFont, .foregroundColor: row.3])
                        .draw(at: NSPoint(x: bottomRightX, y: ry))
                    NSAttributedString(string: row.1, attributes: [.font: nameFont, .foregroundColor: row.3.withAlphaComponent(0.92)])
                        .draw(at: NSPoint(x: bottomRightX + 9.5, y: ry))
                    let valAttr = NSAttributedString(string: row.2, attributes: [.font: valFont, .foregroundColor: NSColor.white])
                    valAttr.draw(at: NSPoint(x: bounds.width - sidePad - valAttr.size().width - 1, y: ry))
                }
            }
            // Bottom strip inside drawer: clickable task-aware Resume Bookmarks (or clean status if none)
            bookmarkHitRects = []
            let stripY = fixedDrawerBottom
            let stripMaxX = bounds.width - sidePad - 6
            if snap.bookmarks.isEmpty {
                let quiet = NSAttributedString(
                    string: String(format: "Live: %.0f keys/m · no pending replies", snap.keysPerMin),
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 7.5, weight: .medium),
                        .foregroundColor: colorMuted.withAlphaComponent(0.68),
                        .paragraphStyle: para
                    ]
                )
                quiet.draw(in: NSRect(x: sidePad, y: stripY + 3, width: stripMaxX - sidePad, height: 12))
            } else {
                var cx = sidePad
                let chipFont = NSFont.systemFont(ofSize: 7.8, weight: .semibold)
                for bm in snap.bookmarks.prefix(2) {
                    let chipTitle = "→ \(bm.label)"
                    let titleAttr = NSAttributedString(string: chipTitle, attributes: [.font: chipFont])
                    let chipW = min(stripMaxX - cx, titleAttr.size().width + 10)
                    guard chipW >= 34 else { break }
                    let chipRect = NSRect(x: cx, y: stripY + 1, width: chipW, height: 15)
                    let isH = hoveredBookmarkID == bm.id
                    let chipColor = bm.kind == .notification ? colorComms : colorGreat
                    chipColor.withAlphaComponent(isH ? 0.30 : 0.16).setFill()
                    let chipPath = NSBezierPath(roundedRect: chipRect, xRadius: 4, yRadius: 4)
                    chipPath.fill()
                    chipColor.withAlphaComponent(isH ? 0.90 : 0.55).setStroke()
                    chipPath.lineWidth = 0.75
                    chipPath.stroke()
                    NSAttributedString(
                        string: chipTitle,
                        attributes: [
                            .font: chipFont,
                            .foregroundColor: NSColor.white.withAlphaComponent(0.95),
                            .paragraphStyle: para
                        ]
                    ).draw(in: NSRect(x: cx + 4.5, y: stripY + 3, width: chipW - 8, height: 11))
                    if detailsOpen {
                        bookmarkHitRects.append((chipRect, bm))
                    }
                    cx += chipW + 4
                }
            }
            ctx.restoreGState()
        } else {
            bottomInnerPlotRect = .zero
            bookmarkHitRects = []
        }

        // Subtle bottom-right resize grip indicator
        ctx.saveGState()
        colorMuted.withAlphaComponent(0.32).setStroke()
        for offset: CGFloat in [3.5, 6] {
            let grip = NSBezierPath()
            grip.move(to: NSPoint(x: bounds.width - 2.5 - offset, y: 2.5))
            grip.line(to: NSPoint(x: bounds.width - 2.5, y: 2.5 + offset))
            grip.lineWidth = 0.8
            grip.stroke()
        }
        ctx.restoreGState()
    }

    private func drawActivityTempo(level: Int, centerX: CGFloat, y: CGFloat) {
        // 3 ascending signal bars showing live activity tempo:
        // 0 = passive/waiting (dim), 1 = light (1 amber), 2 = steady (2 green), 3 = cooking (3 emerald)
        let segW: CGFloat = 4.2
        let gap: CGFloat = 2.0
        let heights: [CGFloat] = [2.6, 4.0, 5.4]
        let totalW = segW * 3 + gap * 2
        let startX = centerX - totalW * 0.5
        let activeColor: NSColor = level >= 3 ? colorGreat : (level == 2 ? colorGood : colorOkay)
        for idx in 0..<3 {
            let rx = startX + CGFloat(idx) * (segW + gap)
            let rect = NSRect(x: rx, y: y, width: segW, height: heights[idx])
            let path = NSBezierPath(roundedRect: rect, xRadius: 1.0, yRadius: 1.0)
            if idx < level {
                activeColor.withAlphaComponent(0.95).setFill()
            } else {
                NSColor(srgbRed: 0.58, green: 0.65, blue: 0.76, alpha: 0.24).setFill()
            }
            path.fill()
        }
    }

    private static func providerDotColor(for turn: AgentTurn) -> NSColor {
        switch turn.provider {
        case "openai":    return NSColor(srgbRed: 0.20, green: 0.83, blue: 0.60, alpha: 1.0) // emerald
        case "anthropic": return NSColor(srgbRed: 0.98, green: 0.62, blue: 0.26, alpha: 1.0) // amber-orange
        case "google":    return NSColor(srgbRed: 0.38, green: 0.75, blue: 0.98, alpha: 1.0) // sky blue
        default:          return NSColor(srgbRed: 1.00, green: 0.27, blue: 0.23, alpha: 1.0) // red
        }
    }

    private static func compactWaitingLabel(for turn: AgentTurn, pillWidth: CGFloat) -> String {
        let shortAgent: String
        switch turn.agent.lowercased() {
        case "antigravity", "agy": shortAgent = "AGY"
        case "claude": shortAgent = "Claude"
        case "codex": shortAgent = "Codex"
        case "chatgpt": shortAgent = "GPT"
        case "gemini": shortAgent = "Gemini"
        default: shortAgent = turn.displayAgent
        }
        let prefix = turn.isWaitingOnQuestion ? "? " : ""
        guard pillWidth >= 78 else { return "\(prefix)\(shortAgent)" }
        let detail = turn.project.isEmpty ? (turn.windowTitle ?? "") : turn.project
        let cleanDetail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanDetail.isEmpty && cleanDetail.caseInsensitiveCompare(shortAgent) != .orderedSame && cleanDetail.caseInsensitiveCompare(turn.hostApp) != .orderedSame {
            return "\(prefix)\(shortAgent) · \(cleanDetail)"
        }
        return "\(prefix)\(shortAgent)"
    }

    private static func hoverDestinationTitle(for turn: AgentTurn) -> String {
        let generic: Set<String> = [
            "dagy", "agy", "zsh", "bash", "fish", "sh", "ghostty", "terminal",
            "chatgpt", "codex", "claude", "antigravity", "gemini",
            turn.hostApp.lowercased(), turn.agent.lowercased(),
        ]
        if let wt = turn.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !wt.isEmpty,
           !generic.contains(wt.lowercased()),
           wt.caseInsensitiveCompare(turn.project) != .orderedSame {
            return wt
        }
        if let prior = turn.priorContext?.trimmingCharacters(in: .whitespacesAndNewlines), !prior.isEmpty {
            let firstLine = prior
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty }) ?? prior
            let cleaned = firstLine.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            if cleaned.count > 68 {
                return String(cleaned.prefix(67)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
            }
            return cleaned
        }
        return turn.titleLabel
    }

    private func drawPlotWell(_ rect: NSRect, radius: CGFloat) {
        let plotBg = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        NSColor(srgbRed: 0.10, green: 0.13, blue: 0.19, alpha: 0.88).setFill()
        plotBg.fill()
        NSColor(srgbRed: 0.51, green: 0.70, blue: 1.0, alpha: 0.14).setStroke()
        plotBg.lineWidth = 0.75
        plotBg.stroke()
    }
}

private struct PillHoverPreview {
    let title: String
    let subtitle: String
    let dotColor: NSColor
    let isFocused: Bool
    let anchorRectInWindow: NSRect
}

/// Instant, zero-delay floating title preview shown directly beneath (or above) a hovered Focus HUD pill.
private final class PillHoverTooltipController {
    private var panel: NSPanel?
    private var contentView: PillHoverTooltipView?

    func show(preview: PillHoverPreview, anchorScreenRect: NSRect, hudFrame: NSRect) {
        if panel == nil {
            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 220, height: 38),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.ignoresMouseEvents = true
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let v = PillHoverTooltipView(frame: p.contentRect(forFrameRect: p.frame))
            v.autoresizingMask = [.width, .height]
            p.contentView = v
            self.panel = p
            self.contentView = v
        }
        guard let panel, let contentView else { return }
        let size = contentView.update(preview: preview)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: hudFrame.midX, y: hudFrame.midY)) })
            ?? NSScreen.main ?? NSScreen.screens.first
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let desiredX = anchorScreenRect.midX - size.width * 0.5
        let x = max(vf.minX + 8, min(vf.maxX - size.width - 8, desiredX))
        let belowY = hudFrame.minY - size.height - 5
        let y = (belowY >= vf.minY + 8) ? belowY : min(vf.maxY - size.height - 8, hudFrame.maxY + 5)

        panel.setFrame(NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height), display: true)
        if !panel.isVisible {
            panel.alphaValue = 0.0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.08
                panel.animator().alphaValue = 1.0
            }
        } else {
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
        }
    }

    func hide() {
        panel?.orderOut(nil)
    }
}

private final class PillHoverTooltipView: NSView {
    private var preview: PillHoverPreview?
    private let titleFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
    private let subFont = NSFont.systemFont(ofSize: 8.6, weight: .medium)
    private let emerald = NSColor(srgbRed: 0.20, green: 0.83, blue: 0.60, alpha: 1.0)

    func update(preview: PillHoverPreview) -> NSSize {
        self.preview = preview
        let maxCardW: CGFloat = 316
        let minCardW: CGFloat = 140
        let padX: CGFloat = 9
        let dotSpace: CGFloat = 11

        let titleW = NSAttributedString(string: preview.title, attributes: [.font: titleFont]).size().width
        let subText = preview.isFocused ? "\(preview.subtitle) · Active now" : preview.subtitle
        let subW = NSAttributedString(string: subText, attributes: [.font: subFont]).size().width
        let neededW = max(titleW + dotSpace, subW) + padX * 2 + 4
        let cardW = min(maxCardW, max(minCardW, ceil(neededW)))
        needsDisplay = true
        return NSSize(width: cardW, height: 37)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let preview else { return }
        let cardRect = bounds.insetBy(dx: 1.0, dy: 1.0)
        let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: 7.5, yRadius: 7.5)
        NSColor(srgbRed: 0.068, green: 0.082, blue: 0.125, alpha: 0.96).setFill()
        cardPath.fill()

        let strokeColor = preview.isFocused
            ? emerald.withAlphaComponent(0.75)
            : preview.dotColor.withAlphaComponent(0.55)
        strokeColor.setStroke()
        cardPath.lineWidth = 0.9
        cardPath.stroke()

        let padX: CGFloat = 9
        let dotSize: CGFloat = 5.5
        let titleY: CGFloat = bounds.height - 17.5
        let dotRect = NSRect(x: padX, y: titleY + 3.5, width: dotSize, height: dotSize)
        preview.dotColor.setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        let trunc = NSMutableParagraphStyle()
        trunc.lineBreakMode = .byTruncatingTail
        trunc.alignment = .left

        let titleX = padX + dotSize + 5.0
        NSAttributedString(
            string: preview.title,
            attributes: [
                .font: titleFont,
                .foregroundColor: NSColor.white.withAlphaComponent(0.96),
                .paragraphStyle: trunc,
            ]
        ).draw(in: NSRect(x: titleX, y: titleY, width: bounds.width - titleX - padX, height: 14))

        let subAttr = NSMutableAttributedString(
            string: preview.subtitle,
            attributes: [
                .font: subFont,
                .foregroundColor: NSColor(srgbRed: 0.62, green: 0.70, blue: 0.82, alpha: 0.88),
                .paragraphStyle: trunc,
            ]
        )
        if preview.isFocused {
            subAttr.append(NSAttributedString(
                string: " · Active now",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 8.6, weight: .semibold),
                    .foregroundColor: emerald,
                ]
            ))
        }
        subAttr.draw(in: NSRect(x: padX, y: 5.5, width: bounds.width - padX * 2, height: 12))
    }
}
