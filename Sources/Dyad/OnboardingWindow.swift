import AppKit
import DyadCore

protocol OnboardingHost: AnyObject {
    func onboardingState() -> OnboardingState
    func onboardingWillRefresh()
    func onboardingFix(_ id: PermissionRowID)
    func onboardingRevealApp()
    func onboardingRestart()
    func onboardingSuppressAutoShow() -> Bool
    func onboardingSetSuppressAutoShow(_ suppress: Bool)
}

/// Live-updating Setup & Permissions onboarding window showing:
/// 1. What is currently working vs blocked ("What's Working Right Now")
/// 2. Every macOS permission Dyad needs, grouped by Core / Automation / Optional, with 1-click actions.
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    private weak var host: OnboardingHost?
    private var window: NSWindow?
    private var timer: Timer?

    private let contentWidth: CGFloat = 560
    private let headlineLabel = NSTextField(wrappingLabelWithString: "")
    private let subheadlineLabel = NSTextField(wrappingLabelWithString: "")
    private let progressBadge = NSTextField(labelWithString: "")
    private let progressBadgeBox = NSView()

    private struct CapabilityViews {
        let dot: NSTextField
        let title: NSTextField
        let detail: NSTextField
        let pill: NSTextField
    }
    private var capabilityViews: [String: CapabilityViews] = [:]

    private struct PermissionRowViews {
        var id: PermissionRowID
        let mark: NSTextField
        let title: NSTextField
        let subtitle: NSTextField
        let statusLabel: NSTextField
        let button: NSButton
    }
    private var permRowViews: [PermissionRowViews] = []

    private let suppressCheckbox = NSButton(checkboxWithTitle: "Don't show automatically on launch", target: nil, action: nil)
    private let restartButton = NSButton(title: "Restart Dyad", target: nil, action: nil)

    init(host: OnboardingHost) {
        self.host = host
        super.init()
    }

    var isVisible: Bool { window?.isVisible == true }

    func show() {
        if window == nil { build() }
        host?.onboardingWillRefresh()
        reload()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if timer == nil {
            let t = Timer(timeInterval: 1.2, repeats: true) { [weak self] _ in
                guard let self, self.isVisible else { return }
                self.host?.onboardingWillRefresh()
                self.reload()
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    func reload() {
        guard window != nil, let host else { return }
        let state = host.onboardingState()
        headlineLabel.stringValue = state.headline
        subheadlineLabel.stringValue = state.subheadline

        progressBadge.stringValue = state.coreGrantedCount == state.coreTotalCount
            ? "✓ \(state.coreGrantedCount)/\(state.coreTotalCount) Core Ready"
            : "\(state.coreGrantedCount)/\(state.coreTotalCount) Core Ready"
        let badgeColor: NSColor = state.coreGrantedCount == state.coreTotalCount
            ? NSColor(srgbRed: 0.16, green: 0.78, blue: 0.50, alpha: 1.0)
            : (state.coreGrantedCount == 0
                ? NSColor(srgbRed: 0.94, green: 0.34, blue: 0.34, alpha: 1.0)
                : NSColor(srgbRed: 0.96, green: 0.68, blue: 0.24, alpha: 1.0))
        progressBadge.textColor = badgeColor
        progressBadgeBox.layer?.backgroundColor = badgeColor.withAlphaComponent(0.14).cgColor
        progressBadgeBox.layer?.borderColor = badgeColor.withAlphaComponent(0.45).cgColor

        for cap in state.capabilities {
            guard let views = capabilityViews[cap.id] else { continue }
            views.title.stringValue = cap.title
            views.detail.stringValue = cap.detail
            switch cap.status {
            case .working:
                views.dot.stringValue = "●"
                views.dot.textColor = .systemGreen
                views.pill.stringValue = "Working"
                views.pill.textColor = .systemGreen
            case .degraded:
                views.dot.stringValue = "●"
                views.dot.textColor = .systemOrange
                views.pill.stringValue = "Action needed"
                views.pill.textColor = .systemOrange
            case .blocked:
                views.dot.stringValue = "●"
                views.dot.textColor = .systemRed
                views.pill.stringValue = "Blocked"
                views.pill.textColor = .systemRed
            case .optionalOff:
                views.dot.stringValue = "○"
                views.dot.textColor = .secondaryLabelColor
                views.pill.stringValue = "Optional"
                views.pill.textColor = .secondaryLabelColor
            }
        }

        for (idx, item) in state.items.enumerated() where idx < permRowViews.count {
            let row = item.row
            permRowViews[idx].id = row.id
            let v = permRowViews[idx]
            v.mark.stringValue = row.mark
            v.mark.textColor = row.state.isGranted ? .systemGreen : (row.isActionable ? .systemRed : .secondaryLabelColor)
            v.title.stringValue = row.name
            v.subtitle.stringValue = item.subtitle
            if row.checking {
                v.statusLabel.stringValue = "Checking…"
                v.statusLabel.textColor = .secondaryLabelColor
            } else if row.state.isGranted {
                v.statusLabel.stringValue = "Granted"
                v.statusLabel.textColor = .systemGreen
            } else if row.state == .notRunning {
                v.statusLabel.stringValue = "Not running"
                v.statusLabel.textColor = .secondaryLabelColor
            } else if row.state == .notDetermined {
                v.statusLabel.stringValue = "Not asked"
                v.statusLabel.textColor = .systemOrange
            } else {
                v.statusLabel.stringValue = "Off"
                v.statusLabel.textColor = .systemRed
            }
            v.button.isHidden = row.fixButtonTitle == nil
            v.button.title = row.fixButtonTitle ?? ""
        }

        suppressCheckbox.state = host.onboardingSuppressAutoShow() ? .on : .off
        restartButton.bezelColor = state.needsRestartHint ? .controlAccentColor : nil
        restartButton.title = state.needsRestartHint ? "Restart Dyad to Activate" : "Restart Dyad"
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
    }

    private func build() {
        guard let host else { return }
        let initial = host.onboardingState()

        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        // --- Header ---
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .top
        headerRow.spacing = 12
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        let iconBadge = NSTextField(labelWithString: "◉")
        iconBadge.font = .systemFont(ofSize: 24, weight: .bold)
        iconBadge.textColor = NSColor(srgbRed: 0.25, green: 0.85, blue: 0.62, alpha: 1.0)

        let titleCol = NSStackView()
        titleCol.orientation = .vertical
        titleCol.alignment = .leading
        titleCol.spacing = 3
        headlineLabel.font = .systemFont(ofSize: 16, weight: .bold)
        headlineLabel.preferredMaxLayoutWidth = contentWidth - 170
        subheadlineLabel.font = .systemFont(ofSize: 12)
        subheadlineLabel.textColor = .secondaryLabelColor
        subheadlineLabel.preferredMaxLayoutWidth = contentWidth - 170
        titleCol.addArrangedSubview(headlineLabel)
        titleCol.addArrangedSubview(subheadlineLabel)

        progressBadgeBox.wantsLayer = true
        progressBadgeBox.layer?.cornerRadius = 10
        progressBadgeBox.layer?.borderWidth = 1
        progressBadgeBox.translatesAutoresizingMaskIntoConstraints = false
        progressBadge.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        progressBadge.translatesAutoresizingMaskIntoConstraints = false
        progressBadgeBox.addSubview(progressBadge)
        NSLayoutConstraint.activate([
            progressBadge.topAnchor.constraint(equalTo: progressBadgeBox.topAnchor, constant: 4),
            progressBadge.bottomAnchor.constraint(equalTo: progressBadgeBox.bottomAnchor, constant: -4),
            progressBadge.leadingAnchor.constraint(equalTo: progressBadgeBox.leadingAnchor, constant: 9),
            progressBadge.trailingAnchor.constraint(equalTo: progressBadgeBox.trailingAnchor, constant: -9),
        ])

        headerRow.addArrangedSubview(iconBadge)
        headerRow.addArrangedSubview(titleCol)
        headerRow.addArrangedSubview(NSView())
        headerRow.addArrangedSubview(progressBadgeBox)

        // --- Scrollable body ---
        let docStack = NSStackView()
        docStack.orientation = .vertical
        docStack.alignment = .leading
        docStack.spacing = 12
        docStack.translatesAutoresizingMaskIntoConstraints = false
        docStack.edgeInsets = NSEdgeInsets(top: 12, left: 18, bottom: 14, right: 18)

        // Section 1: What's Working Right Now
        docStack.addArrangedSubview(sectionHeader("WHAT'S WORKING RIGHT NOW"))
        let capCard = makeCard()
        let capStack = NSStackView()
        capStack.orientation = .vertical
        capStack.alignment = .leading
        capStack.spacing = 7
        capStack.translatesAutoresizingMaskIntoConstraints = false
        for cap in initial.capabilities {
            let dot = NSTextField(labelWithString: "●")
            dot.font = .systemFont(ofSize: 11, weight: .bold)
            dot.widthAnchor.constraint(equalToConstant: 14).isActive = true

            let title = NSTextField(labelWithString: cap.title)
            title.font = .systemFont(ofSize: 12, weight: .semibold)
            title.widthAnchor.constraint(equalToConstant: 150).isActive = true

            let detail = NSTextField(wrappingLabelWithString: cap.detail)
            detail.font = .systemFont(ofSize: 11.5)
            detail.textColor = .secondaryLabelColor
            detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let pill = NSTextField(labelWithString: "")
            pill.font = .systemFont(ofSize: 10.5, weight: .semibold)
            pill.alignment = .right
            pill.widthAnchor.constraint(equalToConstant: 86).isActive = true

            let row = NSStackView(views: [dot, title, detail, pill])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 6
            row.widthAnchor.constraint(equalToConstant: contentWidth - 28).isActive = true
            capStack.addArrangedSubview(row)
            capabilityViews[cap.id] = CapabilityViews(dot: dot, title: title, detail: detail, pill: pill)
        }
        capCard.addSubview(capStack)
        NSLayoutConstraint.activate([
            capStack.topAnchor.constraint(equalTo: capCard.topAnchor, constant: 10),
            capStack.bottomAnchor.constraint(equalTo: capCard.bottomAnchor, constant: -10),
            capStack.leadingAnchor.constraint(equalTo: capCard.leadingAnchor, constant: 12),
            capStack.trailingAnchor.constraint(equalTo: capCard.trailingAnchor, constant: -12),
        ])
        docStack.addArrangedSubview(capCard)

        // Grouped Permission Sections
        let groups: [(OnboardingPermissionTier, String)] = [
            (.core, "CORE PERMISSIONS"),
            (.automation, "BROWSER & APP AUTOMATION"),
            (.optional, "OPTIONAL SENSORS"),
        ]
        var globalIndex = 0
        for (tier, title) in groups {
            let tierItems = initial.items.enumerated().filter { $0.element.tier == tier }
            guard !tierItems.isEmpty else { continue }
            docStack.addArrangedSubview(sectionHeader(title))
            let card = makeCard()
            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 8
            stack.translatesAutoresizingMaskIntoConstraints = false

            for (pos, pair) in tierItems.enumerated() {
                if pos > 0 {
                    let sep = NSBox()
                    sep.boxType = .separator
                    sep.widthAnchor.constraint(equalToConstant: contentWidth - 28).isActive = true
                    stack.addArrangedSubview(sep)
                }
                let item = pair.element
                let mark = NSTextField(labelWithString: "")
                mark.font = .boldSystemFont(ofSize: 13)
                mark.alignment = .center
                mark.widthAnchor.constraint(equalToConstant: 18).isActive = true

                let textCol = NSStackView()
                textCol.orientation = .vertical
                textCol.alignment = .leading
                textCol.spacing = 1.5
                let nameLabel = NSTextField(labelWithString: item.row.name)
                nameLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
                let subLabel = NSTextField(wrappingLabelWithString: item.subtitle)
                subLabel.font = .systemFont(ofSize: 11)
                subLabel.textColor = .secondaryLabelColor
                subLabel.preferredMaxLayoutWidth = contentWidth - 215
                textCol.addArrangedSubview(nameLabel)
                textCol.addArrangedSubview(subLabel)

                let statusLabel = NSTextField(labelWithString: "")
                statusLabel.font = .systemFont(ofSize: 11, weight: .medium)
                statusLabel.alignment = .right
                statusLabel.widthAnchor.constraint(equalToConstant: 76).isActive = true

                let btn = NSButton(title: "", target: self, action: #selector(fixClicked(_:)))
                btn.bezelStyle = .rounded
                btn.controlSize = .small
                btn.tag = pair.offset

                let row = NSStackView(views: [mark, textCol, NSView(), statusLabel, btn])
                row.orientation = .horizontal
                row.alignment = .centerY
                row.spacing = 8
                row.widthAnchor.constraint(equalToConstant: contentWidth - 28).isActive = true
                stack.addArrangedSubview(row)

                // Keep permRowViews indexed identically to state.items
                while permRowViews.count <= pair.offset {
                    permRowViews.append(PermissionRowViews(id: item.row.id, mark: mark, title: nameLabel, subtitle: subLabel, statusLabel: statusLabel, button: btn))
                }
                permRowViews[pair.offset] = PermissionRowViews(id: item.row.id, mark: mark, title: nameLabel, subtitle: subLabel, statusLabel: statusLabel, button: btn)
                globalIndex += 1
            }
            card.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
                stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
                stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
                stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            ])
            docStack.addArrangedSubview(card)
        }
        _ = globalIndex

        let clip = FlippedClipView()
        let scroll = NSScrollView()
        scroll.contentView = clip
        scroll.documentView = docStack
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        // --- Footer ---
        suppressCheckbox.target = self
        suppressCheckbox.action = #selector(suppressClicked)
        suppressCheckbox.controlSize = .small

        let revealBtn = NSButton(title: "Reveal Dyad.app", target: self, action: #selector(revealClicked))
        revealBtn.bezelStyle = .rounded; revealBtn.controlSize = .regular

        let recheckBtn = NSButton(title: "Recheck", target: self, action: #selector(recheckClicked))
        recheckBtn.bezelStyle = .rounded; recheckBtn.controlSize = .regular

        restartButton.target = self
        restartButton.action = #selector(restartClicked)
        restartButton.bezelStyle = .rounded

        let doneBtn = NSButton(title: "Done", target: self, action: #selector(doneClicked))
        doneBtn.bezelStyle = .rounded
        doneBtn.keyEquivalent = "\r"

        let footer = NSStackView(views: [suppressCheckbox, NSView(), revealBtn, recheckBtn, restartButton, doneBtn])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8
        footer.translatesAutoresizingMaskIntoConstraints = false

        let topSep = NSBox(); topSep.boxType = .separator; topSep.translatesAutoresizingMaskIntoConstraints = false
        let botSep = NSBox(); botSep.boxType = .separator; botSep.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(headerRow)
        root.addSubview(topSep)
        root.addSubview(scroll)
        root.addSubview(botSep)
        root.addSubview(footer)

        NSLayoutConstraint.activate([
            headerRow.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            headerRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            headerRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),

            topSep.topAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: 12),
            topSep.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topSep.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            scroll.topAnchor.constraint(equalTo: topSep.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: botSep.topAnchor),

            docStack.widthAnchor.constraint(equalTo: scroll.widthAnchor),

            botSep.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            botSep.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            botSep.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -10),

            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
        ])

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: contentWidth + 40, height: 670),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Dyad — Setup & Permissions"
        win.minSize = NSSize(width: contentWidth + 32, height: 500)
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.contentView = root
        win.center()
        win.setFrameAutosaveName("DyadOnboarding")
        self.window = win
    }

    private func sectionHeader(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 10.5, weight: .bold)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func makeCard() -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 9
        box.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.55).cgColor
        box.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.6).cgColor
        box.layer?.borderWidth = 1
        box.translatesAutoresizingMaskIntoConstraints = false
        box.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
        return box
    }

    @objc private func fixClicked(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < permRowViews.count else { return }
        host?.onboardingFix(permRowViews[sender.tag].id)
        host?.onboardingWillRefresh()
        reload()
    }

    @objc private func revealClicked() { host?.onboardingRevealApp() }
    @objc private func recheckClicked() { host?.onboardingWillRefresh(); reload() }
    @objc private func restartClicked() { host?.onboardingRestart() }
    @objc private func doneClicked() { window?.close() }
    @objc private func suppressClicked() {
        host?.onboardingSetSuppressAutoShow(suppressCheckbox.state == .on)
    }
}

private final class FlippedClipView: NSClipView {
    override var isFlipped: Bool { true }
}
