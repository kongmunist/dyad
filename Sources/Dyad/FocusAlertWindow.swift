import AppKit
import DyadCore

/// Temporary top-right floating notification banner for:
/// 1) Focus alerts (video stall, foreground distraction, thrashing) — 7s auto-dismiss, rose/orange accent
/// 2) Behavioral Alfred Coach tips — 6s auto-dismiss, indigo accent bar + `WORKFLOW TIP` badge + Mute button
/// Slides in cleanly at the top-right corner, never steals focus, and pauses auto-dismiss on hover.
final class FocusAlertController {
    var onOpenBookmark: ((WorkBookmark, FocusAlertKind) -> Void)?
    var onBackToWork: ((FocusAlertKind) -> Void)?
    var onBreak15m: ((FocusAlertKind) -> Void)?
    var onDismiss: ((FocusAlertKind) -> Void)?
    var onAutoDismiss: ((FocusAlertKind) -> Void)?
    /// Optional frame of the Focus HUD so alerts and coach tips shift below it instead of covering it.
    var avoidFrame: (() -> NSRect?)?

    private struct CoachDisplay {
        let ruleID: String
        let title: String
        let body: String
        let actionLabel: String
        let onAction: () -> Void
        let onMute: () -> Void
        let onDismiss: (() -> Void)?
        let onAutoDismiss: (() -> Void)?
    }

    private enum Mode {
        case alert(FocusAlert)
        case coach(CoachDisplay)
    }

    private var panel: NSPanel?
    private var alertView: FocusAlertContentView?
    private var autoHideWork: DispatchWorkItem?
    private var maxLifetimeWork: DispatchWorkItem?
    private var hoverWatchdog: Timer?
    private var isHovering = false
    private var activeMode: Mode?

    private static let alertCardSize = NSSize(width: 286, height: 74)
    private static let coachCardSize = NSSize(width: 332, height: 98)
    private static let alertDisplayDuration: TimeInterval = 7.0
    private static let coachDisplayDuration: TimeInterval = 6.0
    private static let maxToastLifetime: TimeInterval = 60.0

    var currentAlert: FocusAlert? {
        if case .alert(let a) = activeMode { return a }
        return nil
    }

    var isShowingCoachTip: Bool {
        if case .coach = activeMode { return panel?.isVisible == true }
        return false
    }

    var isVisible: Bool { panel?.isVisible == true && activeMode != nil }

    func show(_ alert: FocusAlert) {
        activeMode = .alert(alert)
        if panel == nil { buildPanel() }
        guard let panel, let alertView else { return }
        let size = Self.alertCardSize
        alertView.frame = NSRect(origin: .zero, size: size)
        alertView.update(alert: alert)
        present(panel: panel, size: size, duration: Self.alertDisplayDuration)
    }

    func showCoachTip(
        ruleID: String,
        title: String,
        body: String,
        actionLabel: String,
        onAction: @escaping () -> Void,
        onMute: @escaping () -> Void,
        onDismiss: (() -> Void)? = nil,
        onAutoDismiss: (() -> Void)? = nil
    ) {
        let coach = CoachDisplay(
            ruleID: ruleID,
            title: title,
            body: body,
            actionLabel: actionLabel,
            onAction: onAction,
            onMute: onMute,
            onDismiss: onDismiss,
            onAutoDismiss: onAutoDismiss
        )
        activeMode = .coach(coach)
        if panel == nil { buildPanel() }
        guard let panel, let alertView else { return }
        let size = Self.coachCardSize
        alertView.frame = NSRect(origin: .zero, size: size)
        alertView.updateCoach(title: title, body: body, actionLabel: actionLabel)
        present(panel: panel, size: size, duration: Self.coachDisplayDuration)
    }

    private func present(panel: NSPanel, size: NSSize, duration: TimeInterval) {
        let target = topRightOrigin(for: size)
        let startOrigin = NSPoint(x: target.x + 24, y: target.y)
        panel.setFrame(NSRect(origin: startOrigin, size: size), display: true)
        panel.alphaValue = 0.0
        panel.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(NSRect(origin: target, size: size), display: true)
            panel.animator().alphaValue = 1.0
        }
        isHovering = false
        stopHoverWatchdog()
        scheduleAutoHide(after: duration)
        scheduleMaxLifetime()
    }

    func hide() {
        autoHideWork?.cancel()
        autoHideWork = nil
        maxLifetimeWork?.cancel()
        maxLifetimeWork = nil
        isHovering = false
        stopHoverWatchdog()
        activeMode = nil
        guard let panel, panel.isVisible else { return }
        let curSize = panel.frame.size
        let exitOrigin = NSPoint(x: panel.frame.origin.x + 18, y: panel.frame.origin.y)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrame(NSRect(origin: exitOrigin, size: curSize), display: true)
            panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self, weak panel] in
            if self?.activeMode == nil {
                panel?.orderOut(nil)
            }
        })
    }

    private func scheduleAutoHide(after delay: TimeInterval) {
        autoHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let mode = self.activeMode else { return }
            self.hide()
            switch mode {
            case .alert(let alert):
                self.onAutoDismiss?(alert.kind)
            case .coach(let coach):
                coach.onAutoDismiss?()
            }
        }
        autoHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleMaxLifetime() {
        maxLifetimeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let mode = self.activeMode else { return }
            self.hide()
            switch mode {
            case .alert(let alert):
                self.onAutoDismiss?(alert.kind)
            case .coach(let coach):
                coach.onAutoDismiss?()
            }
        }
        maxLifetimeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.maxToastLifetime, execute: work)
    }

    private func startHoverWatchdog() {
        guard hoverWatchdog == nil else { return }
        let timer = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard let panel = self.panel, panel.isVisible, self.activeMode != nil else {
                self.stopHoverWatchdog()
                return
            }
            if !panel.frame.contains(NSEvent.mouseLocation) {
                self.isHovering = false
                self.stopHoverWatchdog()
                self.scheduleAutoHide(after: 2.0)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverWatchdog = timer
    }

    private func stopHoverWatchdog() {
        hoverWatchdog?.invalidate()
        hoverWatchdog = nil
    }

    private func buildPanel() {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.alertCardSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let view = FocusAlertContentView(frame: NSRect(origin: .zero, size: Self.alertCardSize))
        view.onPrimary = { [weak self] in
            guard let self, let mode = self.activeMode else { return }
            self.hide()
            switch mode {
            case .alert(let alert):
                if let bm = alert.bookmark {
                    self.onOpenBookmark?(bm, alert.kind)
                } else {
                    self.onBackToWork?(alert.kind)
                }
            case .coach(let coach):
                coach.onAction()
            }
        }
        view.onSecondary = { [weak self] in
            guard let self, let mode = self.activeMode else { return }
            self.hide()
            switch mode {
            case .alert(let alert):
                self.onBreak15m?(alert.kind)
            case .coach(let coach):
                coach.onMute()
            }
        }
        view.onClose = { [weak self] in
            guard let self, let mode = self.activeMode else { return }
            self.hide()
            switch mode {
            case .alert(let alert):
                self.onDismiss?(alert.kind)
            case .coach(let coach):
                coach.onDismiss?()
            }
        }
        view.onHoverChanged = { [weak self] hovering in
            guard let self, self.activeMode != nil else { return }
            if hovering, let panel = self.panel, panel.frame.contains(NSEvent.mouseLocation) {
                self.isHovering = true
                self.autoHideWork?.cancel()
                self.autoHideWork = nil
                self.startHoverWatchdog()
            } else {
                self.isHovering = false
                self.stopHoverWatchdog()
                self.scheduleAutoHide(after: 2.5)
            }
        }
        panel.contentView = view
        self.panel = panel
        self.alertView = view
    }

    private func topRightOrigin(for size: NSSize) -> NSPoint {
        let cursor = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var origin = NSPoint(
            x: screen.maxX - size.width - 14,
            y: screen.maxY - size.height - 12
        )
        // Avoid covering the Focus HUD when both sit in the top-right corner of the same display.
        if let hudFrame = avoidFrame?() {
            let projected = NSRect(origin: origin, size: size)
            if projected.intersects(hudFrame.insetBy(dx: -6, dy: -6)) {
                let belowY = hudFrame.minY - size.height - 10
                if belowY >= screen.minY + 8 {
                    origin.y = belowY
                } else {
                    let leftX = hudFrame.minX - size.width - 10
                    if leftX >= screen.minX + 8 {
                        origin.x = leftX
                    }
                }
            }
        }
        return origin
    }
}

private final class FocusAlertContentView: NSView {
    var onPrimary: (() -> Void)?
    var onSecondary: (() -> Void)?
    var onClose: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?

    private enum VisualMode {
        case alert(FocusAlert)
        case coach(title: String, body: String, actionLabel: String)
    }

    private var mode: VisualMode?
    private var hoverArea: NSTrackingArea?
    private let closeBtn = NSButton(frame: .zero)
    private let primaryBtn = NSButton(frame: .zero)
    private let secondaryBtn = NSButton(frame: .zero)

    private let colorUrgent = NSColor(srgbRed: 0.98, green: 0.44, blue: 0.52, alpha: 1.0) // rose #fb7185
    private let colorWarn   = NSColor(srgbRed: 0.98, green: 0.57, blue: 0.24, alpha: 1.0) // orange #fb923c
    private let colorIndigo = NSColor(srgbRed: 0.506, green: 0.549, blue: 0.973, alpha: 1.0) // indigo #818cf8

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        closeBtn.isBordered = false
        closeBtn.title = "×"
        closeBtn.font = .systemFont(ofSize: 13, weight: .medium)
        closeBtn.contentTintColor = NSColor(srgbRed: 0.72, green: 0.79, blue: 0.90, alpha: 0.80)
        closeBtn.target = self
        closeBtn.action = #selector(clickedClose)
        addSubview(closeBtn)

        stylePill(primaryBtn, title: "Back to work", style: .emerald)
        primaryBtn.target = self
        primaryBtn.action = #selector(clickedPrimary)
        addSubview(primaryBtn)

        stylePill(secondaryBtn, title: "15m break", style: .neutral)
        secondaryBtn.target = self
        secondaryBtn.action = #selector(clickedSecondary)
        addSubview(secondaryBtn)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { onHoverChanged?(true) }
    override func mouseExited(with event: NSEvent) { onHoverChanged?(false) }

    private enum PillStyle { case emerald, indigo, neutral }

    private func stylePill(_ btn: NSButton, title: String, style: PillStyle) {
        btn.isBordered = false
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 5.5
        btn.font = .systemFont(ofSize: 10.0, weight: .semibold)
        btn.title = title
        switch style {
        case .emerald:
            btn.layer?.backgroundColor = NSColor(srgbRed: 0.20, green: 0.83, blue: 0.60, alpha: 0.22).cgColor
            btn.layer?.borderWidth = 0.8
            btn.layer?.borderColor = NSColor(srgbRed: 0.20, green: 0.83, blue: 0.60, alpha: 0.65).cgColor
            btn.contentTintColor = NSColor(srgbRed: 0.55, green: 0.96, blue: 0.78, alpha: 1.0)
        case .indigo:
            btn.layer?.backgroundColor = NSColor(srgbRed: 0.388, green: 0.400, blue: 0.945, alpha: 0.30).cgColor
            btn.layer?.borderWidth = 0.8
            btn.layer?.borderColor = NSColor(srgbRed: 0.506, green: 0.549, blue: 0.973, alpha: 0.75).cgColor
            btn.contentTintColor = NSColor(srgbRed: 0.780, green: 0.824, blue: 0.996, alpha: 1.0)
        case .neutral:
            btn.layer?.backgroundColor = NSColor(srgbRed: 0.22, green: 0.28, blue: 0.38, alpha: 0.55).cgColor
            btn.layer?.borderWidth = 0.8
            btn.layer?.borderColor = NSColor(srgbRed: 0.51, green: 0.64, blue: 0.84, alpha: 0.28).cgColor
            btn.contentTintColor = NSColor(srgbRed: 0.84, green: 0.89, blue: 0.96, alpha: 0.92)
        }
    }

    @objc private func clickedClose() { onClose?() }
    @objc private func clickedPrimary() { onPrimary?() }
    @objc private func clickedSecondary() { onSecondary?() }

    func update(alert: FocusAlert) {
        self.mode = .alert(alert)
        let label = alert.bookmark.map { "→ \($0.label)" } ?? "Got it"
        stylePill(primaryBtn, title: label, style: .emerald)
        stylePill(secondaryBtn, title: "15m break", style: .neutral)
        needsLayout = true
        needsDisplay = true
    }

    func updateCoach(title: String, body: String, actionLabel: String) {
        self.mode = .coach(title: title, body: body, actionLabel: actionLabel)
        stylePill(primaryBtn, title: actionLabel, style: .indigo)
        stylePill(secondaryBtn, title: "Mute tip", style: .neutral)
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        closeBtn.frame = NSRect(x: bounds.width - 24, y: bounds.height - 22, width: 18, height: 18)
        switch mode {
        case .coach:
            primaryBtn.frame = NSRect(x: 15, y: 9, width: 108, height: 21)
            secondaryBtn.frame = NSRect(x: 15 + 108 + 7, y: 9, width: 72, height: 21)
        case .alert(let alert):
            let hasBookmark = alert.bookmark != nil
            let workW: CGFloat = hasBookmark ? 148 : 74
            primaryBtn.frame = NSRect(x: 10, y: 8, width: workW, height: 20)
            secondaryBtn.frame = NSRect(x: 10 + workW + 6, y: 8, width: 76, height: 20)
        case nil:
            break
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, let mode else { return }
        switch mode {
        case .alert(let alert):
            drawAlert(ctx: ctx, alert: alert)
        case .coach(let title, let body, _):
            drawCoach(ctx: ctx, title: title, body: body)
        }
    }

    private func drawAlert(ctx: CGContext, alert: FocusAlert) {
        let accent = alert.isUrgent ? colorUrgent : colorWarn
        let cardRect = bounds.insetBy(dx: 1.5, dy: 1.5)
        let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: 10, yRadius: 10)
        NSColor(srgbRed: 0.075, green: 0.088, blue: 0.132, alpha: 0.96).setFill()
        cardPath.fill()

        ctx.saveGState()
        accent.withAlphaComponent(0.32).setStroke()
        let glowPath = NSBezierPath(roundedRect: cardRect.insetBy(dx: -0.5, dy: -0.5), xRadius: 10.5, yRadius: 10.5)
        glowPath.lineWidth = 2.2
        glowPath.stroke()
        accent.withAlphaComponent(0.88).setStroke()
        cardPath.lineWidth = 1.15
        cardPath.stroke()
        ctx.restoreGState()

        let titleY = bounds.height - 21
        let dotRect = NSRect(x: 10, y: titleY + 3.5, width: 7, height: 7)
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 5, color: accent.withAlphaComponent(0.85).cgColor)
        accent.setFill()
        NSBezierPath(ovalIn: dotRect).fill()
        ctx.restoreGState()

        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail

        NSAttributedString(
            string: alert.title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .bold),
                .foregroundColor: accent,
                .paragraphStyle: para
            ]
        ).draw(in: NSRect(x: 22, y: titleY, width: bounds.width - 50, height: 16))

        NSAttributedString(
            string: alert.subtitle,
            attributes: [
                .font: NSFont.systemFont(ofSize: 10.0, weight: .medium),
                .foregroundColor: NSColor(srgbRed: 0.84, green: 0.89, blue: 0.96, alpha: 0.90),
                .paragraphStyle: para
            ]
        ).draw(in: NSRect(x: 10, y: bounds.height - 39, width: bounds.width - 20, height: 15))
    }

    private func drawCoach(ctx: CGContext, title: String, body: String) {
        let accent = colorIndigo
        let cardRect = bounds.insetBy(dx: 1.5, dy: 1.5)
        let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: 11, yRadius: 11)
        NSColor(srgbRed: 0.075, green: 0.088, blue: 0.140, alpha: 0.97).setFill()
        cardPath.fill()

        // Subtle indigo border glow
        ctx.saveGState()
        accent.withAlphaComponent(0.28).setStroke()
        let glowPath = NSBezierPath(roundedRect: cardRect.insetBy(dx: -0.5, dy: -0.5), xRadius: 11.5, yRadius: 11.5)
        glowPath.lineWidth = 2.0
        glowPath.stroke()
        accent.withAlphaComponent(0.82).setStroke()
        cardPath.lineWidth = 1.1
        cardPath.stroke()
        ctx.restoreGState()

        // Distinct left indigo accent bar
        let barRect = NSRect(x: 5.5, y: 10, width: 3.5, height: bounds.height - 20)
        accent.setFill()
        NSBezierPath(roundedRect: barRect, xRadius: 1.75, yRadius: 1.75).fill()

        // `WORKFLOW TIP` micro-badge pill + title
        let badgeY = bounds.height - 22
        let badgeRect = NSRect(x: 15, y: badgeY + 1, width: 78, height: 14)
        let badgePath = NSBezierPath(roundedRect: badgeRect, xRadius: 4, yRadius: 4)
        accent.withAlphaComponent(0.22).setFill()
        badgePath.fill()
        accent.withAlphaComponent(0.55).setStroke()
        badgePath.lineWidth = 0.7
        badgePath.stroke()

        let badgeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 8.5, weight: .bold),
            .foregroundColor: NSColor(srgbRed: 0.78, green: 0.82, blue: 1.0, alpha: 1.0),
        ]
        let badgeStr = NSAttributedString(string: "WORKFLOW TIP", attributes: badgeAttrs)
        let bs = badgeStr.size()
        badgeStr.draw(at: NSPoint(x: badgeRect.midX - bs.width / 2, y: badgeRect.midY - bs.height / 2 + 0.5))

        let titlePara = NSMutableParagraphStyle()
        titlePara.lineBreakMode = .byTruncatingTail
        NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .bold),
                .foregroundColor: NSColor(srgbRed: 0.945, green: 0.961, blue: 0.985, alpha: 1.0),
                .paragraphStyle: titlePara,
            ]
        ).draw(in: NSRect(x: 99, y: badgeY, width: bounds.width - 124, height: 16))

        let bodyPara = NSMutableParagraphStyle()
        bodyPara.lineBreakMode = .byWordWrapping
        bodyPara.lineSpacing = 1.5
        NSAttributedString(
            string: body,
            attributes: [
                .font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
                .foregroundColor: NSColor(srgbRed: 0.82, green: 0.87, blue: 0.96, alpha: 0.92),
                .paragraphStyle: bodyPara,
            ]
        ).draw(in: NSRect(x: 15, y: 34, width: bounds.width - 28, height: 34))
    }
}
