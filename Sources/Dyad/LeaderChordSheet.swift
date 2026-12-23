import AppKit
import DyadCore

/// Compact Midnight-Slate floating cheat sheet HUD triggered via `\?` (or `debug.showChordSheet`).
final class LeaderChordSheetController: NSObject {
    private var panel: NSPanel?
    private var globalMonitor: Any?
    private var localMonitor: Any?

    private static let cardSize = NSSize(width: 590, height: 344)

    var isVisible: Bool { panel?.isVisible == true }

    func show() {
        if panel == nil { buildPanel() }
        guard let panel else { return }
        let screen = NSScreen.main?.visibleFrame ?? NSScreen.screens.first?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(
            x: screen.midX - Self.cardSize.width / 2,
            y: screen.midY - Self.cardSize.height / 2 + 40
        )
        panel.setFrame(NSRect(origin: origin, size: Self.cardSize), display: true)
        panel.orderFrontRegardless()
        installMonitors()
    }

    func toggle() {
        if isVisible { hide() } else { show() }
    }

    func hide() {
        removeMonitors()
        panel?.orderOut(nil)
    }

    private func buildPanel() {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.cardSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.appearance = NSAppearance(named: .darkAqua)

        let view = LeaderChordSheetView(frame: NSRect(origin: .zero, size: Self.cardSize))
        view.onClose = { [weak self] in self?.hide() }
        panel.contentView = view
        self.panel = panel
    }

    private func installMonitors() {
        if globalMonitor == nil {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] ev in
                guard let self, let panel = self.panel, panel.isVisible else { return }
                if ev.type == .keyDown {
                    if ev.keyCode == 53 { self.hide() }
                    return
                }
                if !panel.frame.contains(NSEvent.mouseLocation) {
                    self.hide()
                }
            }
        }
        if localMonitor == nil {
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] ev in
                if ev.keyCode == 53, self?.isVisible == true {
                    self?.hide()
                    return nil
                }
                return ev
            }
        }
    }

    private func removeMonitors() {
        if let m = globalMonitor { NSEvent.removeMonitor(m); globalMonitor = nil }
        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
    }
}

private final class LeaderChordSheetView: NSView {
    var onClose: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 13
        layer?.backgroundColor = NSColor(srgbRed: 0.067, green: 0.078, blue: 0.122, alpha: 0.97).cgColor
        layer?.borderWidth = 1.15
        layer?.borderColor = NSColor(srgbRed: 0.34, green: 0.42, blue: 0.72, alpha: 0.75).cgColor
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        let title = NSTextField(labelWithString: "Leader Shortcuts")
        title.font = .systemFont(ofSize: 14, weight: .bold)
        title.textColor = NSColor(srgbRed: 0.95, green: 0.97, blue: 1.0, alpha: 1.0)
        title.translatesAutoresizingMaskIntoConstraints = false
        addSubview(title)

        let badge = NSTextField(labelWithString: "  \\ + key  ")
        badge.font = .monospacedSystemFont(ofSize: 10.5, weight: .bold)
        badge.textColor = NSColor(srgbRed: 0.78, green: 0.83, blue: 1.0, alpha: 1.0)
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 5
        badge.layer?.backgroundColor = NSColor(srgbRed: 0.388, green: 0.400, blue: 0.945, alpha: 0.25).cgColor
        badge.layer?.borderWidth = 0.8
        badge.layer?.borderColor = NSColor(srgbRed: 0.506, green: 0.549, blue: 0.973, alpha: 0.65).cgColor
        badge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(badge)

        let closeBtn = NSButton(title: "×", target: self, action: #selector(clickedClose))
        closeBtn.isBordered = false
        closeBtn.font = .systemFont(ofSize: 15, weight: .medium)
        closeBtn.contentTintColor = NSColor(srgbRed: 0.62, green: 0.69, blue: 0.80, alpha: 0.85)
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        addSubview(closeBtn)

        let actionsHeader = makeSectionHeader("ACTIONS & ALFRED")
        let portalsHeader = makeSectionHeader("GLOBAL PORTALS (⌘⇧ — WORKS IN GHOSTTY)")

        let leftStack = NSStackView()
        leftStack.orientation = .vertical
        leftStack.alignment = .leading
        leftStack.spacing = 6
        leftStack.translatesAutoresizingMaskIntoConstraints = false
        leftStack.addArrangedSubview(actionsHeader)

        let rightStack = NSStackView()
        rightStack.orientation = .vertical
        rightStack.alignment = .leading
        rightStack.spacing = 6
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        rightStack.addArrangedSubview(portalsHeader)

        for binding in GlobalPortalHotkeys.bindings {
            rightStack.addArrangedSubview(makeCustomRow(shortcut: binding.display, label: "\(binding.portal.title) (\(binding.portal.matchSubstring))"))
        }

        for cmd in LeaderCommand.allCases where !cmd.isPortalShortcut {
            leftStack.addArrangedSubview(makeChordRow(cmd))
        }

        let columns = NSStackView(views: [leftStack, rightStack])
        columns.orientation = .horizontal
        columns.alignment = .top
        columns.distribution = .fillEqually
        columns.spacing = 18
        columns.translatesAutoresizingMaskIntoConstraints = false
        addSubview(columns)

        let footer = NSTextField(wrappingLabelWithString: "Outside text inputs & terminals: single \\ + key (450ms).\nDouble \\\\ always disarms immediately so Alfred snippets (\\\\t, \\\\g, \\\\l, \\\\w) pass through untouched. Timestamps auto-expand via TSS / TSM + space. With text selected, single \\r translates immediately.")
        footer.font = .systemFont(ofSize: 10.5, weight: .regular)
        footer.textColor = NSColor(srgbRed: 0.56, green: 0.64, blue: 0.76, alpha: 0.92)
        footer.preferredMaxLayoutWidth = 556
        footer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(footer)

        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),

            badge.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            badge.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 8),
            badge.heightAnchor.constraint(equalToConstant: 19),

            closeBtn.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            closeBtn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            closeBtn.widthAnchor.constraint(equalToConstant: 22),
            closeBtn.heightAnchor.constraint(equalToConstant: 22),

            columns.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 14),
            columns.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            columns.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),

            footer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            footer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -13),
        ])
    }

    private func makeSectionHeader(_ text: String) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = .systemFont(ofSize: 9.5, weight: .bold)
        lbl.textColor = NSColor(srgbRed: 0.54, green: 0.63, blue: 0.80, alpha: 0.90)
        lbl.translatesAutoresizingMaskIntoConstraints = false
        return lbl
    }

    private func makeChordRow(_ cmd: LeaderCommand) -> NSStackView {
        makeCustomRow(shortcut: cmd.shortcutDisplay, label: cmd.label)
    }

    private func makeCustomRow(shortcut: String, label: String) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false

        let cap = NSTextField(labelWithString: shortcut)
        cap.font = .monospacedSystemFont(ofSize: 11.0, weight: .bold)
        cap.textColor = NSColor(srgbRed: 0.96, green: 0.98, blue: 1.0, alpha: 1.0)
        cap.alignment = .center
        cap.wantsLayer = true
        cap.layer?.cornerRadius = 5.5
        cap.layer?.backgroundColor = NSColor(srgbRed: 0.145, green: 0.180, blue: 0.275, alpha: 1.0).cgColor
        cap.layer?.borderWidth = 0.8
        cap.layer?.borderColor = NSColor(srgbRed: 0.32, green: 0.40, blue: 0.60, alpha: 0.65).cgColor
        cap.translatesAutoresizingMaskIntoConstraints = false
        cap.widthAnchor.constraint(equalToConstant: 44).isActive = true
        cap.heightAnchor.constraint(equalToConstant: 20).isActive = true

        let desc = NSTextField(labelWithString: label)
        desc.font = .systemFont(ofSize: 11.5, weight: .medium)
        desc.textColor = NSColor(srgbRed: 0.85, green: 0.90, blue: 0.97, alpha: 0.95)
        desc.lineBreakMode = .byTruncatingTail
        desc.translatesAutoresizingMaskIntoConstraints = false

        row.addArrangedSubview(cap)
        row.addArrangedSubview(desc)
        return row
    }

    @objc private func clickedClose() { onClose?() }
}
