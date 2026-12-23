import AppKit
import DyadCore

/// Everything the status-item menu shows, for the Settings window (⌘,).
struct SettingsContent {
    var summary: String
    /// Recorder, collector and keyboard status lines, as in the menu.
    var lines: [String]
    var rows: [PermissionRow]
    var keys = false, mouse = false, paused = false, canPause = true, showIcon = true
    var dayStart = "07:00", excludeGameMouse = true
    var imu = false, noise = false, notifications = false
    var workflowCoach = true, leaderChords = true
    var restartTitle: String
    var device: String
    var folder: String
    var version: String
}

/// The app delegate owns all state and actions; the window only displays and forwards clicks.
protocol SettingsHost: AnyObject {
    func settingsContent() -> SettingsContent
    /// Periodic tick while visible: refresh live status (also kicks the async Automation check).
    func settingsWillRefresh()
    func settingsFix(_ id: PermissionRowID)
    func settingsToggleKeys()
    func settingsToggleMouse()
    func settingsToggleNoise()
    func settingsToggleNotifications()
    func settingsToggleIMU()
    func settingsToggleWorkflowCoach()
    func settingsToggleLeaderChords()
    func settingsTogglePause()
    func settingsSetShowIcon(_ shown: Bool)
    func settingsSetDayStart(_ start: String)
    func settingsSetExcludeGameMouse(_ excluded: Bool)
    func settingsOpenTimeline()
    func settingsOpenFolder()
    func settingsRetryMetadata()
    func settingsRetryStorage()
    func settingsRestart()
}

final class SettingsWindowController: NSObject, NSWindowDelegate {
    private weak var host: SettingsHost?
    private var window: NSWindow?
    private var timer: Timer?
    private let width: CGFloat = 520
    private let summary = NSTextField(wrappingLabelWithString: "")
    private var lineLabels: [NSTextField] = []
    private var showIcon: NSButton!, keys: NSButton!, mouse: NSButton!, imu: NSButton!, noise: NSButton!, notifications: NSButton!, workflowCoach: NSButton!, leaderChords: NSButton!, pause: NSButton!
    private var rowIDs: [PermissionRowID] = []
    private var rowMarks: [NSTextField] = [], rowTitles: [NSTextField] = [], rowButtons: [NSButton] = []
    private let dayStart = NSTextField(string: "07:00")
    private var excludeGameMouse: NSButton!
    private var restart: NSButton!
    private let device = NSTextField(labelWithString: "")
    private let folder = NSTextField(wrappingLabelWithString: "")
    private let version = NSTextField(labelWithString: "")

    init(host: SettingsHost) { self.host = host; super.init() }

    var isVisible: Bool { window?.isVisible == true }

    func show() {
        if window == nil { build() }
        host?.settingsWillRefresh(); reload()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if timer == nil {
            let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
                guard let self, self.isVisible else { return }
                self.host?.settingsWillRefresh(); self.reload()
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    /// Re-reads the host's state; no side effects.
    func reload() {
        guard window != nil, let content = host?.settingsContent() else { return }
        summary.stringValue = content.summary
        for (label, text) in zip(lineLabels, content.lines) { label.stringValue = text }
        showIcon.state = content.showIcon ? .on : .off
        keys.state = content.keys ? .on : .off
        mouse.state = content.mouse ? .on : .off
        imu.state = content.imu ? .on : .off
        noise.state = content.noise ? .on : .off
        notifications.state = content.notifications ? .on : .off
        workflowCoach.state = content.workflowCoach ? .on : .off
        leaderChords.state = content.leaderChords ? .on : .off
        pause.state = content.paused ? .on : .off
        pause.isEnabled = content.canPause
        if dayStart.currentEditor() == nil { dayStart.stringValue = content.dayStart }
        excludeGameMouse.state = content.excludeGameMouse ? .on : .off
        for (index, row) in content.rows.enumerated() where index < rowIDs.count {
            rowIDs[index] = row.id
            rowMarks[index].stringValue = row.mark
            rowMarks[index].textColor = row.state.isGranted ? .systemGreen : (row.isActionable ? .systemRed : .secondaryLabelColor)
            rowTitles[index].stringValue = row.title
            rowButtons[index].isHidden = row.fixButtonTitle == nil
            rowButtons[index].title = row.fixButtonTitle ?? ""
        }
        restart.title = content.restartTitle
        device.stringValue = "Device: " + content.device
        folder.stringValue = content.folder
        version.stringValue = content.version
    }

    func windowWillClose(_ notification: Notification) { timer?.invalidate(); timer = nil }

    private func build() {
        guard let host else { return }
        let initial = host.settingsContent()
        let stack = NSStackView()
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        summary.font = .boldSystemFont(ofSize: 14)
        summary.preferredMaxLayoutWidth = width
        stack.addArrangedSubview(summary)
        for _ in initial.lines {
            let label = NSTextField(wrappingLabelWithString: "")
            label.textColor = .secondaryLabelColor; label.preferredMaxLayoutWidth = width
            lineLabels.append(label); stack.addArrangedSubview(label)
        }
        stack.addArrangedSubview(separator())

        showIcon = checkbox("Show menu bar icon", #selector(showIconClicked))
        keys = checkbox("Record keys (key codes + timestamps)", #selector(keysClicked))
        mouse = checkbox("Record mouse (movement + clicks)", #selector(mouseClicked))
        imu = checkbox("Record motion (IMU, \(IMUCollector.sampleRateHz) Hz)", #selector(imuClicked))
        noise = checkbox("Record ambient noise (1 second per minute)", #selector(noiseClicked))
        notifications = checkbox("Record notification banners (time + app)", #selector(notificationsClicked))
        workflowCoach = checkbox("Workflow coach tips", #selector(workflowCoachClicked))
        leaderChords = checkbox("Global portal hotkeys (⌘⇧6–0)", #selector(leaderChordsClicked))
        pause = checkbox("Pause recording", #selector(pauseClicked))
        for box in [showIcon!, keys!, mouse!, imu!, noise!, notifications!, workflowCoach!, leaderChords!, pause!] { stack.addArrangedSubview(box) }
        stack.addArrangedSubview(separator())

        stack.addArrangedSubview(header("History & charts"))
        dayStart.target = self; dayStart.action = #selector(dayStartChanged)
        dayStart.placeholderString = "HH:mm"; dayStart.widthAnchor.constraint(equalToConstant: 80).isActive = true
        dayStart.setAccessibilityLabel("Day start time")
        let dayRow = NSStackView(views: [NSTextField(labelWithString: "Day start time (24-hour HH:mm)"), dayStart])
        dayRow.orientation = .horizontal; dayRow.spacing = 12; stack.addArrangedSubview(dayRow)
        let hint = NSTextField(wrappingLabelWithString: "Days run from this time until the same time tomorrow. Press Return to save.")
        hint.textColor = .secondaryLabelColor; hint.preferredMaxLayoutWidth = width; stack.addArrangedSubview(hint)
        excludeGameMouse = checkbox("Exclude game mouse activity from charts", #selector(excludeGameMouseClicked))
        stack.addArrangedSubview(excludeGameMouse)
        stack.addArrangedSubview(separator())
        stack.addArrangedSubview(header("Permissions"))
        for (index, row) in initial.rows.enumerated() {
            if case .automation = row.id, !rowIDs.contains(where: { if case .automation = $0 { return true }; return false }) {
                stack.addArrangedSubview(header(PermissionRows.automationHeader))
            }
            let mark = NSTextField(labelWithString: "")
            mark.font = .boldSystemFont(ofSize: 13); mark.alignment = .center
            mark.widthAnchor.constraint(equalToConstant: 18).isActive = true
            let title = NSTextField(labelWithString: "")
            title.lineBreakMode = .byTruncatingTail
            title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let button = NSButton(title: "", target: self, action: #selector(fixClicked(_:)))
            button.bezelStyle = .rounded; button.controlSize = .small; button.tag = index
            let line = NSStackView(views: [mark, title, NSView(), button])
            line.orientation = .horizontal; line.spacing = 6
            if case .automation = row.id { line.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 0) }
            line.widthAnchor.constraint(equalToConstant: width).isActive = true
            rowIDs.append(row.id); rowMarks.append(mark); rowTitles.append(title); rowButtons.append(button)
            stack.addArrangedSubview(line)
        }
        stack.addArrangedSubview(buttons([("Retry URL / Spotify permissions", #selector(retryMetadataClicked)),
                                          ("Retry storage and resume", #selector(retryStorageClicked))]))
        stack.addArrangedSubview(separator())

        let actions = buttons([("Open timeline", #selector(timelineClicked)),
                               ("Open local log folder", #selector(folderClicked)),
                               (initial.restartTitle, #selector(restartClicked))])
        restart = actions.arrangedSubviews.last as? NSButton
        stack.addArrangedSubview(actions)
        stack.addArrangedSubview(separator())

        folder.textColor = .secondaryLabelColor; folder.isSelectable = true
        folder.preferredMaxLayoutWidth = width; folder.font = .systemFont(ofSize: 11)
        version.textColor = .secondaryLabelColor
        for label in [device, folder, version] { stack.addArrangedSubview(label) }

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            stack.widthAnchor.constraint(equalToConstant: width)])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width + 40, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Dyad Settings"
        window.isReleasedWhenClosed = false; window.delegate = self
        window.contentView = content
        window.setContentSize(content.fittingSize)
        window.center(); window.setFrameAutosaveName("Settings")
        self.window = window
    }
    private func checkbox(_ title: String, _ action: Selector) -> NSButton {
        NSButton(checkboxWithTitle: title, target: self, action: action)
    }
    private func header(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title); label.font = .boldSystemFont(ofSize: 13); return label
    }
    private func separator() -> NSBox {
        let box = NSBox(); box.boxType = .separator
        box.widthAnchor.constraint(equalToConstant: width).isActive = true
        return box
    }
    private func buttons(_ entries: [(String, Selector)]) -> NSStackView {
        let row = NSStackView(views: entries.map { NSButton(title: $0.0, target: self, action: $0.1) })
        row.orientation = .horizontal; row.spacing = 8
        return row
    }
    private func after(_ action: () -> Void) { action(); reload() }
    @objc private func fixClicked(_ sender: NSButton) {
        guard sender.tag < rowIDs.count else { return }
        after { host?.settingsFix(rowIDs[sender.tag]) }
    }
    @objc private func showIconClicked() { after { host?.settingsSetShowIcon(showIcon.state == .on) } }
    @objc private func keysClicked() { after { host?.settingsToggleKeys() } }
    @objc private func mouseClicked() { after { host?.settingsToggleMouse() } }
    @objc private func noiseClicked() { after { host?.settingsToggleNoise() } }
    @objc private func notificationsClicked() { after { host?.settingsToggleNotifications() } }
    @objc private func workflowCoachClicked() { after { host?.settingsToggleWorkflowCoach() } }
    @objc private func leaderChordsClicked() { after { host?.settingsToggleLeaderChords() } }
    @objc private func imuClicked() { after { host?.settingsToggleIMU() } }
    @objc private func pauseClicked() { after { host?.settingsTogglePause() } }
    @objc private func retryMetadataClicked() { after { host?.settingsRetryMetadata() } }
    @objc private func retryStorageClicked() { after { host?.settingsRetryStorage() } }
    @objc private func dayStartChanged() {
        let value = dayStart.stringValue
        guard value.range(of: #"^([01]\d|2[0-3]):[0-5]\d$"#, options: .regularExpression) != nil else {
            NSSound.beep(); dayStart.stringValue = host?.settingsContent().dayStart ?? "07:00"; return
        }
        after { host?.settingsSetDayStart(value) }
    }
    @objc private func excludeGameMouseClicked() { after { host?.settingsSetExcludeGameMouse(excludeGameMouse.state == .on) } }
    @objc private func timelineClicked() { host?.settingsOpenTimeline() }
    @objc private func folderClicked() { host?.settingsOpenFolder() }
    @objc private func restartClicked() { host?.settingsRestart() }
}
