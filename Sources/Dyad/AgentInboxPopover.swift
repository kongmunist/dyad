import AppKit
import DyadCore

/// Midnight-Slate floating panel view controller for unresponded AI agent turns:
/// - Resizable container (driven by floating `NSPanel` + internal vertical split between Last Answer & Reply Composer)
/// - Clickable top header bar collapses/expands the agent list (showing a compact active-agent pill when collapsed)
/// - Compact local Date & Time (`Dec 8, 2:31 PM`) on both `PRIOR CONTEXT` and `LAST ANSWER` headers
/// - Toggleable compact Markdown (`MD` | `Raw`) inline in the `LAST ANSWER` header row
/// - Pixel-centered, clickable `"Ghostty window"` delivery pill that focuses the exact pane in the background
final class AgentInboxPopoverViewController: NSViewController, NSTextViewDelegate, NSSplitViewDelegate {
    static let preferredSize = NSSize(width: 480, height: 560)
    static let markdownPrefKey = "agentInboxRenderMarkdown"

    enum SendOutcome {
        case sent(String)
        case failed(String)
    }

    var onSendReply: ((AgentTurn, String, @escaping (SendOutcome) -> Void) -> Void)?
    var onJumpToWindow: ((AgentTurn) -> Void)?
    var onFocusTargetInBackground: ((AgentTurn) -> Void)?
    var onDismissTurn: ((AgentTurn) -> Void)?
    var onDismissAll: (() -> Void)?
    var onCloseRequested: (() -> Void)?

    private var turns: [AgentTurn] = []
    private var selectedTurnID: String?
    private var focusedTurnID: String?
    private var isSending = false
    private var listCollapsed = false
    private var didApplyInitialSplit = false
    private var statusResetWork: DispatchWorkItem?
    private var renderMarkdown: Bool = {
        (UserDefaults.standard.object(forKey: markdownPrefKey) as? NSNumber)?.boolValue ?? true
    }()

    // Palette matching FocusHUD / FocusAlert Midnight-Slate language
    private let bgSurface     = NSColor(srgbRed: 0.067, green: 0.078, blue: 0.118, alpha: 0.985) // #11141E
    private let cardSurface   = NSColor(srgbRed: 0.098, green: 0.114, blue: 0.169, alpha: 1.0)   // #191D2B
    private let answerSurface = NSColor(srgbRed: 0.055, green: 0.067, blue: 0.102, alpha: 1.0)   // #0E111A
    private let borderColor   = NSColor(srgbRed: 0.210, green: 0.265, blue: 0.390, alpha: 0.85)
    private let textPrimary   = NSColor(srgbRed: 0.945, green: 0.961, blue: 0.980, alpha: 1.0)
    private let textSecondary = NSColor(srgbRed: 0.620, green: 0.686, blue: 0.792, alpha: 1.0)
    private let textMuted     = NSColor(srgbRed: 0.485, green: 0.555, blue: 0.670, alpha: 1.0)
    private let redBadge      = NSColor(srgbRed: 1.000, green: 0.231, blue: 0.188, alpha: 1.0)   // #FF3B30
    private let accentBlue    = NSColor(srgbRed: 0.231, green: 0.510, blue: 0.965, alpha: 1.0)   // #3B82F6
    private let emerald       = NSColor(srgbRed: 0.204, green: 0.827, blue: 0.600, alpha: 1.0)   // #34D399
    private let rose          = NSColor(srgbRed: 0.984, green: 0.443, blue: 0.522, alpha: 1.0)

    // Header UI
    private let headerBar = ClickableHeaderBar()
    private let chevronLabel = NSTextField(labelWithString: "▾")
    private let headerTitle = NSTextField(labelWithString: "Unresponded Agents")
    private let countPill = CenteredPillBadge(font: .monospacedDigitSystemFont(ofSize: 11, weight: .bold), horizontalPadding: 7, cornerRadius: 9)
    private let collapsedActivePill = CenteredPillBadge(font: .systemFont(ofSize: 10.5, weight: .semibold), horizontalPadding: 8, cornerRadius: 6)
    private let dismissAllBtn = NSButton(title: "Dismiss All", target: nil, action: nil)

    // Collapsible agent list
    private let listScroll = NSScrollView()
    private let listStack = NSStackView()
    private var listHeightConstraint: NSLayoutConstraint?

    // Detail body
    private let detailContainer = NSView()
    private let priorCard = NSView()
    private let priorHeader = NSTextField(labelWithString: "PRIOR CONTEXT")
    private let priorTimestamp = NSTextField(labelWithString: "")
    private let priorText = NSTextField(wrappingLabelWithString: "")

    // Vertical split between Last Answer and Inline Reply Composer
    private let bodySplit = SubtleSplitView()

    private let answerCard = NSView()
    private let answerHeader = NSTextField(labelWithString: "LAST ANSWER")
    private let formatToggleContainer = NSView()
    private let mdToggleBtn = NSButton(title: "MD", target: nil, action: nil)
    private let rawToggleBtn = NSButton(title: "Raw", target: nil, action: nil)
    private let answerTimestamp = NSTextField(labelWithString: "")
    private let answerMeta = NSTextField(labelWithString: "")
    private let answerScroll = NSScrollView()
    private var answerTextView: NSTextView!

    private let composerContainer = NSView()
    private let replyInputBox = NSView()
    private let replyScroll = NSScrollView()
    private var replyTextView: InlineReplyTextView!
    private let deliveryPill = CenteredPillBadge(font: .monospacedSystemFont(ofSize: 10.5, weight: .semibold), horizontalPadding: 10, cornerRadius: 6)
    private let statusLabel = NSTextField(labelWithString: "")
    private let sendBtn = NSButton(title: "Send ⌘↩", target: nil, action: nil)

    private let emptyContainer = NSView()

    override func loadView() {
        let root = NSView(frame: NSRect(origin: .zero, size: Self.preferredSize))
        root.appearance = NSAppearance(named: .darkAqua)
        root.wantsLayer = true
        root.layer?.backgroundColor = bgSurface.cgColor
        root.layer?.cornerRadius = 12
        root.layer?.borderWidth = 1.0
        root.layer?.borderColor = borderColor.cgColor
        root.layer?.masksToBounds = true
        self.view = root
        buildLayout()
    }

    func update(turns: [AgentTurn]) {
        self.turns = turns
        if let sel = selectedTurnID, !turns.contains(where: { $0.id == sel }) {
            selectedTurnID = turns.first?.id
        } else if selectedTurnID == nil {
            selectedTurnID = turns.first?.id
        }
        guard isViewLoaded else { return }
        refreshUI()
    }

    func updateFocusedTurnID(_ id: String?) {
        guard focusedTurnID != id else { return }
        focusedTurnID = id
        guard isViewLoaded, !turns.isEmpty else { return }
        refreshUI()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if !didApplyInitialSplit && bodySplit.bounds.height > 220 {
            didApplyInitialSplit = true
            let targetPos = max(120, bodySplit.bounds.height - 104)
            bodySplit.setPosition(targetPos, ofDividerAt: 0)
        }
    }

    func focusComposer() {
        guard isViewLoaded, !turns.isEmpty else { return }
        view.window?.makeFirstResponder(replyTextView)
    }

    func toggleListCollapsed() {
        guard !turns.isEmpty else { return }
        listCollapsed.toggle()
        refreshUI()
    }

    func setListCollapsed(_ collapsed: Bool) {
        guard listCollapsed != collapsed else { return }
        listCollapsed = collapsed
        if isViewLoaded { refreshUI() }
    }

    // MARK: - Layout

    private func buildLayout() {
        let root = view

        // Clickable Header bar (clicking anywhere outside Dismiss All toggles collapsing the agent list)
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        headerBar.onClick = { [weak self] in self?.toggleListCollapsed() }
        headerBar.toolTip = "Click to collapse or expand the waiting agents list"
        root.addSubview(headerBar)

        chevronLabel.font = .systemFont(ofSize: 11, weight: .bold)
        chevronLabel.textColor = textSecondary
        chevronLabel.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(chevronLabel)

        headerTitle.font = .systemFont(ofSize: 13.5, weight: .semibold)
        headerTitle.textColor = textPrimary
        headerTitle.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(headerTitle)

        countPill.configure(text: "0", textColor: .white, background: redBadge, border: nil)
        headerBar.addSubview(countPill)

        collapsedActivePill.isHidden = true
        collapsedActivePill.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        headerBar.addSubview(collapsedActivePill)

        dismissAllBtn.isBordered = false
        dismissAllBtn.wantsLayer = true
        dismissAllBtn.layer?.cornerRadius = 6
        dismissAllBtn.layer?.backgroundColor = NSColor(srgbRed: 0.16, green: 0.20, blue: 0.29, alpha: 0.85).cgColor
        dismissAllBtn.layer?.borderWidth = 0.8
        dismissAllBtn.layer?.borderColor = borderColor.cgColor
        dismissAllBtn.font = .systemFont(ofSize: 11, weight: .medium)
        dismissAllBtn.contentTintColor = textSecondary
        dismissAllBtn.target = self
        dismissAllBtn.action = #selector(clickedDismissAll)
        dismissAllBtn.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(dismissAllBtn)

        let topDivider = makeDivider()
        root.addSubview(topDivider)

        // Agent list scroll view (collapses cleanly to 0 height when header bar is clicked)
        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 5
        listStack.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        listStack.translatesAutoresizingMaskIntoConstraints = false

        let clip = FlippedClipView()
        clip.drawsBackground = false
        listScroll.contentView = clip
        listScroll.documentView = listStack
        listScroll.hasVerticalScroller = true
        listScroll.autohidesScrollers = true
        listScroll.drawsBackground = false
        listScroll.borderType = .noBorder
        listScroll.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(listScroll)

        // Detail container
        detailContainer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(detailContainer)

        // Prior Context card (with compact Date & Time in header row!)
        priorCard.wantsLayer = true
        priorCard.layer?.backgroundColor = cardSurface.cgColor
        priorCard.layer?.cornerRadius = 9
        priorCard.layer?.borderWidth = 0.8
        priorCard.layer?.borderColor = borderColor.cgColor
        priorCard.translatesAutoresizingMaskIntoConstraints = false
        detailContainer.addSubview(priorCard)

        priorHeader.font = .systemFont(ofSize: 9.5, weight: .bold)
        priorHeader.textColor = textMuted
        priorHeader.translatesAutoresizingMaskIntoConstraints = false
        priorCard.addSubview(priorHeader)

        priorTimestamp.font = .monospacedDigitSystemFont(ofSize: 10.0, weight: .medium)
        priorTimestamp.textColor = textMuted
        priorTimestamp.alignment = .right
        priorTimestamp.translatesAutoresizingMaskIntoConstraints = false
        priorCard.addSubview(priorTimestamp)

        priorText.font = .systemFont(ofSize: 11.5, weight: .regular)
        priorText.textColor = textSecondary
        priorText.maximumNumberOfLines = 3
        priorText.lineBreakMode = .byTruncatingTail
        priorText.isSelectable = true
        priorText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        priorText.translatesAutoresizingMaskIntoConstraints = false
        priorCard.addSubview(priorText)

        // Vertical SplitView between Last Answer (top pane, grows freely on resize) and Reply Composer (bottom pane)
        bodySplit.isVertical = false
        bodySplit.dividerStyle = .thin
        bodySplit.delegate = self
        bodySplit.translatesAutoresizingMaskIntoConstraints = false
        detailContainer.addSubview(bodySplit)

        // Last Answer card (header: LAST ANSWER + MD|Raw + Date/Time + Host tag)
        answerCard.wantsLayer = true
        answerCard.layer?.backgroundColor = answerSurface.cgColor
        answerCard.layer?.cornerRadius = 9
        answerCard.layer?.borderWidth = 0.8
        answerCard.layer?.borderColor = borderColor.cgColor
        answerCard.translatesAutoresizingMaskIntoConstraints = false

        answerHeader.font = .systemFont(ofSize: 9.5, weight: .bold)
        answerHeader.textColor = textMuted
        answerHeader.setContentHuggingPriority(.required, for: .horizontal)
        answerHeader.translatesAutoresizingMaskIntoConstraints = false
        answerCard.addSubview(answerHeader)

        formatToggleContainer.wantsLayer = true
        formatToggleContainer.layer?.cornerRadius = 4.5
        formatToggleContainer.layer?.backgroundColor = NSColor(srgbRed: 0.105, green: 0.130, blue: 0.200, alpha: 0.95).cgColor
        formatToggleContainer.layer?.borderWidth = 0.7
        formatToggleContainer.layer?.borderColor = borderColor.withAlphaComponent(0.75).cgColor
        formatToggleContainer.translatesAutoresizingMaskIntoConstraints = false
        answerCard.addSubview(formatToggleContainer)

        for (btn, sel) in [(mdToggleBtn, #selector(clickedMarkdownMode)), (rawToggleBtn, #selector(clickedRawMode))] {
            btn.isBordered = false
            btn.wantsLayer = true
            btn.layer?.cornerRadius = 3.5
            btn.font = .systemFont(ofSize: 9.0, weight: .bold)
            btn.target = self
            btn.action = sel
            btn.translatesAutoresizingMaskIntoConstraints = false
            formatToggleContainer.addSubview(btn)
        }

        answerTimestamp.font = .monospacedDigitSystemFont(ofSize: 10.0, weight: .medium)
        answerTimestamp.textColor = textSecondary.withAlphaComponent(0.85)
        answerTimestamp.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        answerTimestamp.translatesAutoresizingMaskIntoConstraints = false
        answerCard.addSubview(answerTimestamp)

        answerMeta.font = .monospacedSystemFont(ofSize: 9.8, weight: .regular)
        answerMeta.textColor = textMuted
        answerMeta.alignment = .right
        answerMeta.lineBreakMode = .byTruncatingMiddle
        answerMeta.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        answerMeta.translatesAutoresizingMaskIntoConstraints = false
        answerCard.addSubview(answerMeta)

        answerScroll.hasVerticalScroller = true
        answerScroll.autohidesScrollers = true
        answerScroll.drawsBackground = false
        answerScroll.borderType = .noBorder
        answerScroll.translatesAutoresizingMaskIntoConstraints = false

        let ansTV = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 180))
        ansTV.isEditable = false
        ansTV.isSelectable = true
        ansTV.isAutomaticLinkDetectionEnabled = false
        ansTV.drawsBackground = false
        ansTV.textColor = textPrimary
        ansTV.font = .systemFont(ofSize: MarkdownCompactRenderer.baseFontSize, weight: .regular)
        ansTV.linkTextAttributes = [
            .foregroundColor: MarkdownCompactRenderer.Palette.midnightSlate.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        ansTV.textContainerInset = NSSize(width: 2, height: 4)
        ansTV.isVerticallyResizable = true
        ansTV.isHorizontallyResizable = false
        ansTV.autoresizingMask = [.width]
        ansTV.textContainer?.widthTracksTextView = true
        answerScroll.documentView = ansTV
        answerTextView = ansTV
        answerCard.addSubview(answerScroll)

        // Composer container (bottom pane of split view)
        composerContainer.translatesAutoresizingMaskIntoConstraints = false

        replyInputBox.wantsLayer = true
        replyInputBox.layer?.backgroundColor = NSColor(srgbRed: 0.047, green: 0.059, blue: 0.094, alpha: 1.0).cgColor
        replyInputBox.layer?.cornerRadius = 9
        replyInputBox.layer?.borderWidth = 1.0
        replyInputBox.layer?.borderColor = NSColor(srgbRed: 0.22, green: 0.29, blue: 0.45, alpha: 0.95).cgColor
        replyInputBox.translatesAutoresizingMaskIntoConstraints = false
        composerContainer.addSubview(replyInputBox)

        replyScroll.hasVerticalScroller = true
        replyScroll.autohidesScrollers = true
        replyScroll.drawsBackground = false
        replyScroll.borderType = .noBorder
        replyScroll.translatesAutoresizingMaskIntoConstraints = false

        let repTV = InlineReplyTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 54))
        repTV.isEditable = true
        repTV.isSelectable = true
        repTV.isRichText = false
        repTV.allowsUndo = true
        repTV.drawsBackground = false
        repTV.insertionPointColor = textPrimary
        repTV.textColor = textPrimary
        repTV.font = .systemFont(ofSize: 12.5, weight: .regular)
        repTV.textContainerInset = NSSize(width: 4, height: 5)
        repTV.isVerticallyResizable = true
        repTV.isHorizontallyResizable = false
        repTV.autoresizingMask = [.width]
        repTV.textContainer?.widthTracksTextView = true
        repTV.delegate = self
        repTV.onCommandReturn = { [weak self] in self?.triggerSend() }
        repTV.onEscape = { [weak self] in self?.onCloseRequested?() }
        replyScroll.documentView = repTV
        replyTextView = repTV
        replyInputBox.addSubview(replyScroll)

        // Clickable target pill -> focuses target Ghostty pane / app window in the background!
        deliveryPill.onClick = { [weak self] in
            guard let self, let active = self.activeTurn else { return }
            self.onFocusTargetInBackground?(active)
        }
        composerContainer.addSubview(deliveryPill)

        statusLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        statusLabel.textColor = emerald
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        composerContainer.addSubview(statusLabel)

        sendBtn.isBordered = false
        sendBtn.wantsLayer = true
        sendBtn.layer?.cornerRadius = 7
        sendBtn.layer?.backgroundColor = accentBlue.cgColor
        sendBtn.font = .systemFont(ofSize: 11.5, weight: .semibold)
        sendBtn.contentTintColor = .white
        sendBtn.target = self
        sendBtn.action = #selector(clickedSend)
        sendBtn.translatesAutoresizingMaskIntoConstraints = false
        composerContainer.addSubview(sendBtn)

        bodySplit.addArrangedSubview(answerCard)
        bodySplit.addArrangedSubview(composerContainer)
        bodySplit.setHoldingPriority(.defaultLow, forSubviewAt: 0)
        bodySplit.setHoldingPriority(.defaultHigh, forSubviewAt: 1)

        // Empty state view
        emptyContainer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(emptyContainer)
        buildEmptyState()

        let listHeight = listScroll.heightAnchor.constraint(equalToConstant: 120)
        listHeightConstraint = listHeight

        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: root.topAnchor),
            headerBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            headerBar.heightAnchor.constraint(equalToConstant: 44),

            chevronLabel.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 12),
            chevronLabel.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),

            headerTitle.leadingAnchor.constraint(equalTo: chevronLabel.trailingAnchor, constant: 5),
            headerTitle.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),

            countPill.leadingAnchor.constraint(equalTo: headerTitle.trailingAnchor, constant: 7),
            countPill.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            countPill.widthAnchor.constraint(greaterThanOrEqualToConstant: 22),
            countPill.heightAnchor.constraint(equalToConstant: 18),

            collapsedActivePill.leadingAnchor.constraint(equalTo: countPill.trailingAnchor, constant: 7),
            collapsedActivePill.trailingAnchor.constraint(lessThanOrEqualTo: dismissAllBtn.leadingAnchor, constant: -8),
            collapsedActivePill.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            collapsedActivePill.heightAnchor.constraint(equalToConstant: 20),

            dismissAllBtn.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -12),
            dismissAllBtn.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            dismissAllBtn.widthAnchor.constraint(equalToConstant: 78),
            dismissAllBtn.heightAnchor.constraint(equalToConstant: 24),

            topDivider.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            topDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 1),

            listScroll.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
            listScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            listScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            listHeight,
            listStack.widthAnchor.constraint(equalTo: listScroll.widthAnchor),

            detailContainer.topAnchor.constraint(equalTo: listScroll.bottomAnchor, constant: 6),
            detailContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            detailContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            detailContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),

            priorCard.topAnchor.constraint(equalTo: detailContainer.topAnchor),
            priorCard.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor),
            priorCard.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor),

            priorHeader.topAnchor.constraint(equalTo: priorCard.topAnchor, constant: 7),
            priorHeader.leadingAnchor.constraint(equalTo: priorCard.leadingAnchor, constant: 10),

            priorTimestamp.centerYAnchor.constraint(equalTo: priorHeader.centerYAnchor),
            priorTimestamp.leadingAnchor.constraint(greaterThanOrEqualTo: priorHeader.trailingAnchor, constant: 8),
            priorTimestamp.trailingAnchor.constraint(equalTo: priorCard.trailingAnchor, constant: -10),

            priorText.topAnchor.constraint(equalTo: priorHeader.bottomAnchor, constant: 3),
            priorText.leadingAnchor.constraint(equalTo: priorCard.leadingAnchor, constant: 10),
            priorText.trailingAnchor.constraint(equalTo: priorCard.trailingAnchor, constant: -10),
            priorText.bottomAnchor.constraint(equalTo: priorCard.bottomAnchor, constant: -7),

            bodySplit.topAnchor.constraint(equalTo: priorCard.bottomAnchor, constant: 8),
            bodySplit.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor),
            bodySplit.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor),
            bodySplit.bottomAnchor.constraint(equalTo: detailContainer.bottomAnchor),

            answerCard.heightAnchor.constraint(greaterThanOrEqualToConstant: 96),

            answerHeader.topAnchor.constraint(equalTo: answerCard.topAnchor, constant: 7),
            answerHeader.leadingAnchor.constraint(equalTo: answerCard.leadingAnchor, constant: 10),

            formatToggleContainer.centerYAnchor.constraint(equalTo: answerHeader.centerYAnchor),
            formatToggleContainer.leadingAnchor.constraint(equalTo: answerHeader.trailingAnchor, constant: 7),
            formatToggleContainer.heightAnchor.constraint(equalToConstant: 16),

            mdToggleBtn.leadingAnchor.constraint(equalTo: formatToggleContainer.leadingAnchor, constant: 1),
            mdToggleBtn.topAnchor.constraint(equalTo: formatToggleContainer.topAnchor, constant: 1),
            mdToggleBtn.bottomAnchor.constraint(equalTo: formatToggleContainer.bottomAnchor, constant: -1),
            mdToggleBtn.widthAnchor.constraint(equalToConstant: 25),

            rawToggleBtn.leadingAnchor.constraint(equalTo: mdToggleBtn.trailingAnchor, constant: 1),
            rawToggleBtn.trailingAnchor.constraint(equalTo: formatToggleContainer.trailingAnchor, constant: -1),
            rawToggleBtn.topAnchor.constraint(equalTo: formatToggleContainer.topAnchor, constant: 1),
            rawToggleBtn.bottomAnchor.constraint(equalTo: formatToggleContainer.bottomAnchor, constant: -1),
            rawToggleBtn.widthAnchor.constraint(equalToConstant: 27),

            answerTimestamp.centerYAnchor.constraint(equalTo: answerHeader.centerYAnchor),
            answerTimestamp.leadingAnchor.constraint(equalTo: formatToggleContainer.trailingAnchor, constant: 8),

            answerMeta.centerYAnchor.constraint(equalTo: answerHeader.centerYAnchor),
            answerMeta.leadingAnchor.constraint(greaterThanOrEqualTo: answerTimestamp.trailingAnchor, constant: 6),
            answerMeta.trailingAnchor.constraint(equalTo: answerCard.trailingAnchor, constant: -10),

            answerScroll.topAnchor.constraint(equalTo: answerHeader.bottomAnchor, constant: 4),
            answerScroll.leadingAnchor.constraint(equalTo: answerCard.leadingAnchor, constant: 8),
            answerScroll.trailingAnchor.constraint(equalTo: answerCard.trailingAnchor, constant: -8),
            answerScroll.bottomAnchor.constraint(equalTo: answerCard.bottomAnchor, constant: -8),

            composerContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 96),

            replyInputBox.topAnchor.constraint(equalTo: composerContainer.topAnchor, constant: 6),
            replyInputBox.leadingAnchor.constraint(equalTo: composerContainer.leadingAnchor),
            replyInputBox.trailingAnchor.constraint(equalTo: composerContainer.trailingAnchor),
            replyInputBox.bottomAnchor.constraint(equalTo: sendBtn.topAnchor, constant: -8),
            replyInputBox.heightAnchor.constraint(greaterThanOrEqualToConstant: 56),

            replyScroll.topAnchor.constraint(equalTo: replyInputBox.topAnchor, constant: 4),
            replyScroll.leadingAnchor.constraint(equalTo: replyInputBox.leadingAnchor, constant: 6),
            replyScroll.trailingAnchor.constraint(equalTo: replyInputBox.trailingAnchor, constant: -6),
            replyScroll.bottomAnchor.constraint(equalTo: replyInputBox.bottomAnchor, constant: -4),

            deliveryPill.leadingAnchor.constraint(equalTo: composerContainer.leadingAnchor),
            deliveryPill.centerYAnchor.constraint(equalTo: sendBtn.centerYAnchor),
            deliveryPill.heightAnchor.constraint(equalToConstant: 24),

            statusLabel.leadingAnchor.constraint(equalTo: deliveryPill.trailingAnchor, constant: 8),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: sendBtn.leadingAnchor, constant: -8),
            statusLabel.centerYAnchor.constraint(equalTo: sendBtn.centerYAnchor),

            sendBtn.trailingAnchor.constraint(equalTo: composerContainer.trailingAnchor),
            sendBtn.bottomAnchor.constraint(equalTo: composerContainer.bottomAnchor),
            sendBtn.widthAnchor.constraint(equalToConstant: 88),
            sendBtn.heightAnchor.constraint(equalToConstant: 26),

            emptyContainer.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
            emptyContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            emptyContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            emptyContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        refreshFormatToggleStyle()
        refreshUI()
    }

    // Keep composer height steady (~104pt) when resizing the outer window; user can still drag divider freely.
    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        max(proposedMinimumPosition, 96)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        min(proposedMaximumPosition, splitView.bounds.height - 98)
    }

    private var activeTurn: AgentTurn? {
        turns.first(where: { $0.id == selectedTurnID }) ?? turns.first
    }

    private func buildEmptyState() {
        let icon = NSImageView()
        if let sym = NSImage(systemSymbolName: "checkmark.circle", accessibilityDescription: "All caught up") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 32, weight: .light)
            icon.image = sym.withSymbolConfiguration(cfg)
        }
        icon.contentTintColor = emerald.withAlphaComponent(0.75)
        icon.translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: "All caught up")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = textPrimary
        title.translatesAutoresizingMaskIntoConstraints = false

        let sub = NSTextField(wrappingLabelWithString: "Waiting Claude, ChatGPT/Codex & Antigravity/Gemini turns across CLI, Desktop & Web appear here with inline reply.")
        sub.font = .systemFont(ofSize: 12, weight: .regular)
        sub.textColor = textSecondary
        sub.alignment = .center
        sub.preferredMaxLayoutWidth = 340
        sub.translatesAutoresizingMaskIntoConstraints = false

        let hint = NSTextField(labelWithString: "Press \\a anytime to toggle · \\? for all leader shortcuts")
        hint.font = .monospacedSystemFont(ofSize: 10.5, weight: .medium)
        hint.textColor = textMuted
        hint.translatesAutoresizingMaskIntoConstraints = false

        for v in [icon, title, sub, hint] { emptyContainer.addSubview(v) }
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: emptyContainer.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: emptyContainer.centerYAnchor, constant: -52),
            title.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 12),
            title.centerXAnchor.constraint(equalTo: emptyContainer.centerXAnchor),
            sub.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 6),
            sub.centerXAnchor.constraint(equalTo: emptyContainer.centerXAnchor),
            sub.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
            hint.topAnchor.constraint(equalTo: sub.bottomAnchor, constant: 16),
            hint.centerXAnchor.constraint(equalTo: emptyContainer.centerXAnchor),
        ])
    }

    private func makeDivider() -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = borderColor.withAlphaComponent(0.55).cgColor
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }

    private func refreshFormatToggleStyle() {
        let activeBG = accentBlue.withAlphaComponent(0.32).cgColor
        let activeText = NSColor(srgbRed: 0.78, green: 0.89, blue: 1.0, alpha: 1.0)
        let inactiveBG = NSColor.clear.cgColor
        let inactiveText = textMuted

        mdToggleBtn.layer?.backgroundColor = renderMarkdown ? activeBG : inactiveBG
        mdToggleBtn.contentTintColor = renderMarkdown ? activeText : inactiveText
        rawToggleBtn.layer?.backgroundColor = renderMarkdown ? inactiveBG : activeBG
        rawToggleBtn.contentTintColor = renderMarkdown ? inactiveText : activeText
    }

    // MARK: - Refresh

    private func refreshUI() {
        let count = turns.count
        countPill.configure(text: "\(count)", textColor: .white, background: redBadge, border: nil)
        countPill.isHidden = (count == 0)
        dismissAllBtn.isHidden = (count == 0)
        chevronLabel.isHidden = (count == 0)
        chevronLabel.stringValue = listCollapsed ? "▸" : "▾"

        let isEmpty = turns.isEmpty
        emptyContainer.isHidden = !isEmpty
        listScroll.isHidden = isEmpty || listCollapsed
        detailContainer.isHidden = isEmpty

        guard !isEmpty else {
            collapsedActivePill.isHidden = true
            listHeightConstraint?.constant = 0
            return
        }

        // Rebuild compact agent list rows when expanded
        for v in listStack.arrangedSubviews {
            listStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        let nowMS = Stamp.now().epochMS
        if !listCollapsed {
            for turn in turns {
                let row = AgentTurnRowView(
                    turn: turn,
                    selected: turn.id == selectedTurnID,
                    focused: turn.id == focusedTurnID,
                    nowMS: nowMS,
                    accent: Self.color(forTurn: turn)
                )
                row.onSelect = { [weak self] in
                    self?.selectedTurnID = turn.id
                    self?.refreshUI()
                }
                row.onJump = { [weak self] in self?.onJumpToWindow?(turn) }
                row.onDismiss = { [weak self] in self?.onDismissTurn?(turn) }
                listStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: listStack.widthAnchor, constant: -24).isActive = true
            }
            let visibleRows = min(turns.count, 3)
            listHeightConstraint?.constant = CGFloat(visibleRows * 42 + 12)
        } else {
            listHeightConstraint?.constant = 0
        }

        guard let active = activeTurn else { return }
        selectedTurnID = active.id

        // Compact active-agent pill shown inside top header bar while list is collapsed
        if listCollapsed {
            let accent = Self.color(forTurn: active)
            collapsedActivePill.configure(
                text: "\(active.sourceBadge) · \(active.titleLabel)",
                textColor: textPrimary,
                background: accent.withAlphaComponent(0.24),
                border: accent.withAlphaComponent(0.65)
            )
            collapsedActivePill.isHidden = false
        } else {
            collapsedActivePill.isHidden = true
        }

        // Prior Context + Date/Time
        if let prior = active.priorContext, !prior.isEmpty {
            priorText.stringValue = prior
            priorText.textColor = textSecondary
        } else {
            priorText.stringValue = "No prior prompt captured for this turn."
            priorText.textColor = textMuted
        }
        let priorTS = active.priorContextTsMS ?? active.tsMS
        priorTimestamp.stringValue = AgentTurn.formattedDateTime(priorTS)

        // Last Answer + Date/Time + Host tag
        renderAnswer(for: active)
        let answerTS = active.lastAnswerTsMS ?? active.tsMS
        answerTimestamp.stringValue = AgentTurn.formattedDateTime(answerTS)
        answerMeta.stringValue = active.hostTag

        replyTextView.placeholderText = "Reply directly to \(active.sourceBadge)… (⌘↩ to send)"
        replyTextView.needsDisplay = true

        styleDeliveryPill(for: active)
        deliveryPill.toolTip = "Click to focus \(active.hostApp) in background"
        sendBtn.isEnabled = !isSending
        sendBtn.title = isSending ? "Sending…" : "Send ⌘↩"
    }

    private func renderAnswer(for turn: AgentTurn) {
        let answerBody = (turn.lastAnswer?.isEmpty == false)
            ? turn.lastAnswer!
            : "(No transcript text captured — click \(turn.deliveryLabel) below to inspect \(turn.hostApp) or reply directly.)"
        let attributed = renderMarkdown
            ? MarkdownCompactRenderer.render(answerBody)
            : MarkdownCompactRenderer.renderRaw(answerBody)
        answerTextView.textStorage?.setAttributedString(attributed)
        answerTextView.scrollToBeginningOfDocument(nil)
    }

    private func styleDeliveryPill(for turn: AgentTurn) {
        if turn.tmuxPane?.isEmpty == false {
            deliveryPill.configure(
                text: turn.deliveryLabel,
                textColor: NSColor(srgbRed: 0.55, green: 0.96, blue: 0.78, alpha: 1.0),
                background: emerald.withAlphaComponent(0.16),
                border: emerald.withAlphaComponent(0.55)
            )
        } else if turn.surface == .desktop {
            let accent = Self.color(forTurn: turn)
            deliveryPill.configure(
                text: turn.deliveryLabel,
                textColor: NSColor(srgbRed: 0.92, green: 0.96, blue: 1.00, alpha: 1.0),
                background: accent.withAlphaComponent(0.20),
                border: accent.withAlphaComponent(0.60)
            )
        } else {
            deliveryPill.configure(
                text: turn.deliveryLabel,
                textColor: NSColor(srgbRed: 0.68, green: 0.84, blue: 1.00, alpha: 1.0),
                background: accentBlue.withAlphaComponent(0.16),
                border: accentBlue.withAlphaComponent(0.55)
            )
        }
    }

    static func color(forTurn turn: AgentTurn) -> NSColor {
        switch turn.provider {
        case "anthropic": return NSColor(srgbRed: 0.878, green: 0.478, blue: 0.278, alpha: 1.0) // #E07A47 Claude
        case "openai": return NSColor(srgbRed: 0.063, green: 0.639, blue: 0.498, alpha: 1.0)    // #10A37F OpenAI/Codex/ChatGPT
        case "google": return NSColor(srgbRed: 0.310, green: 0.549, blue: 1.000, alpha: 1.0)    // #4F8CFF Antigravity/Gemini
        default:
            return NSColor(srgbRed: 0.455, green: 0.522, blue: 0.635, alpha: 1.0)
        }
    }

    // MARK: - Actions

    @objc private func clickedMarkdownMode() {
        guard !renderMarkdown else { return }
        renderMarkdown = true
        UserDefaults.standard.set(true, forKey: Self.markdownPrefKey)
        refreshFormatToggleStyle()
        if let active = activeTurn { renderAnswer(for: active) }
    }

    @objc private func clickedRawMode() {
        guard renderMarkdown else { return }
        renderMarkdown = false
        UserDefaults.standard.set(false, forKey: Self.markdownPrefKey)
        refreshFormatToggleStyle()
        if let active = activeTurn { renderAnswer(for: active) }
    }

    @objc private func clickedDismissAll() {
        onDismissAll?()
    }

    @objc private func clickedSend() {
        triggerSend()
    }

    private func triggerSend() {
        guard !isSending, let active = activeTurn else { return }
        let text = replyTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            showStatus("Type a reply first", isError: true)
            return
        }
        isSending = true
        sendBtn.isEnabled = false
        sendBtn.title = "Sending…"
        onSendReply?(active, text) { [weak self] outcome in
            guard let self else { return }
            self.isSending = false
            self.sendBtn.isEnabled = true
            self.sendBtn.title = "Send ⌘↩"
            switch outcome {
            case .sent(let badge):
                self.replyTextView.string = ""
                self.replyTextView.needsDisplay = true
                self.showStatus(badge, isError: false)
            case .failed(let msg):
                self.showStatus(msg, isError: true)
            }
        }
    }

    private func showStatus(_ message: String, isError: Bool) {
        statusResetWork?.cancel()
        statusLabel.stringValue = message
        statusLabel.textColor = isError ? rose : emerald
        let work = DispatchWorkItem { [weak self] in
            self?.statusLabel.stringValue = ""
        }
        statusResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
    }
}

// MARK: - Clickable Header Bar & Subtle Split Divider

private final class ClickableHeaderBar: NSView {
    var onClick: (() -> Void)?

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
}

private final class SubtleSplitView: NSSplitView {
    override var dividerColor: NSColor {
        NSColor(srgbRed: 0.21, green: 0.27, blue: 0.40, alpha: 0.65)
    }
    override var dividerThickness: CGFloat { 4.0 }
}

// MARK: - Pixel-Centered Clickable Pill Badge

private final class CenteredPillBadge: NSView {
    var onClick: (() -> Void)? {
        didSet { window?.invalidateCursorRects(for: self) }
    }

    private let label = NSTextField(labelWithString: "")
    private var baseBorderColor: NSColor?
    private var baseBackgroundColor: NSColor = .clear

    init(font: NSFont, horizontalPadding: CGFloat, cornerRadius: CGFloat) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        label.font = font
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        let tightWidth = widthAnchor.constraint(equalTo: label.widthAnchor, constant: horizontalPadding * 2)
        tightWidth.priority = .defaultHigh

        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: horizontalPadding),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -horizontalPadding),
            tightWidth,
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(text: String, textColor: NSColor, background: NSColor, border: NSColor?) {
        label.stringValue = text
        label.textColor = textColor
        baseBackgroundColor = background
        baseBorderColor = border
        layer?.backgroundColor = background.cgColor
        if let border {
            layer?.borderWidth = 0.85
            layer?.borderColor = border.cgColor
        } else {
            layer?.borderWidth = 0
            layer?.borderColor = nil
        }
        invalidateIntrinsicContentSize()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if onClick != nil {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard onClick != nil else {
            super.mouseDown(with: event)
            return
        }
        layer?.backgroundColor = baseBackgroundColor.blended(withFraction: 0.22, of: .white)?.cgColor ?? baseBackgroundColor.cgColor
        if let border = baseBorderColor {
            layer?.borderColor = border.blended(withFraction: 0.35, of: .white)?.cgColor ?? border.cgColor
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let onClick else {
            super.mouseUp(with: event)
            return
        }
        layer?.backgroundColor = baseBackgroundColor.cgColor
        layer?.borderColor = baseBorderColor?.cgColor
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onClick()
        }
    }
}

// MARK: - Compact Agent Turn Row View

private final class AgentTurnRowView: NSView {
    var onSelect: (() -> Void)?
    var onJump: (() -> Void)?
    var onDismiss: (() -> Void)?

    private let accent: NSColor
    private let isSelected: Bool
    private let isFocused: Bool

    init(turn: AgentTurn, selected: Bool, focused: Bool, nowMS: Int64, accent: NSColor) {
        self.accent = accent
        self.isSelected = selected
        self.isFocused = focused
        super.init(frame: NSRect(x: 0, y: 0, width: 456, height: 38))
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        let emeraldFocus = NSColor(srgbRed: 0.204, green: 0.827, blue: 0.600, alpha: 1.0)
        if focused {
            layer?.backgroundColor = selected
                ? NSColor(srgbRed: 0.130, green: 0.285, blue: 0.240, alpha: 1.0).cgColor
                : NSColor(srgbRed: 0.105, green: 0.235, blue: 0.200, alpha: 0.96).cgColor
            layer?.borderWidth = selected ? 1.25 : 1.0
            layer?.borderColor = emeraldFocus.withAlphaComponent(selected ? 0.95 : 0.78).cgColor
        } else {
            layer?.backgroundColor = selected
                ? NSColor(srgbRed: 0.145, green: 0.176, blue: 0.259, alpha: 1.0).cgColor
                : NSColor(srgbRed: 0.094, green: 0.110, blue: 0.161, alpha: 0.85).cgColor
            layer?.borderWidth = selected ? 1.1 : 0.7
            layer?.borderColor = selected
                ? accent.withAlphaComponent(0.80).cgColor
                : NSColor(srgbRed: 0.20, green: 0.25, blue: 0.36, alpha: 0.55).cgColor
        }

        let bar = NSView()
        bar.wantsLayer = true
        bar.layer?.backgroundColor = (focused ? emeraldFocus : accent).cgColor
        bar.layer?.cornerRadius = 1.5
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)

        let badge = CenteredPillBadge(font: .systemFont(ofSize: 9.8, weight: .bold), horizontalPadding: 6, cornerRadius: 4.5)
        badge.configure(text: turn.sourceBadge, textColor: .white, background: accent.withAlphaComponent(0.88), border: nil)
        addSubview(badge)

        var leadingAfterBadge: NSLayoutXAxisAnchor = badge.trailingAnchor
        if focused {
            let hereBadge = CenteredPillBadge(font: .systemFont(ofSize: 8.6, weight: .bold), horizontalPadding: 5, cornerRadius: 4.0)
            hereBadge.configure(
                text: "HERE",
                textColor: NSColor(srgbRed: 0.86, green: 1.0, blue: 0.94, alpha: 1.0),
                background: emeraldFocus.withAlphaComponent(0.32),
                border: emeraldFocus.withAlphaComponent(0.85)
            )
            addSubview(hereBadge)
            NSLayoutConstraint.activate([
                hereBadge.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 5),
                hereBadge.centerYAnchor.constraint(equalTo: centerYAnchor),
                hereBadge.heightAnchor.constraint(equalToConstant: 16),
            ])
            leadingAfterBadge = hereBadge.trailingAnchor
        }

        let title = NSTextField(labelWithString: turn.titleLabel)
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = NSColor(srgbRed: 0.945, green: 0.961, blue: 0.980, alpha: 1.0)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.translatesAutoresizingMaskIntoConstraints = false
        addSubview(title)

        let age = NSTextField(labelWithString: AgentTurn.relativeAge(from: turn.tsMS, nowMS: nowMS))
        age.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        age.textColor = NSColor(srgbRed: 0.56, green: 0.63, blue: 0.75, alpha: 1.0)
        age.translatesAutoresizingMaskIntoConstraints = false
        addSubview(age)

        let jumpBtn = NSButton(title: "↗", target: self, action: #selector(clickedJump))
        jumpBtn.isBordered = false
        jumpBtn.font = .systemFont(ofSize: 12.5, weight: .semibold)
        jumpBtn.contentTintColor = NSColor(srgbRed: 0.65, green: 0.80, blue: 0.98, alpha: 0.92)
        jumpBtn.toolTip = "Focus \(turn.hostApp)"
        jumpBtn.translatesAutoresizingMaskIntoConstraints = false
        addSubview(jumpBtn)

        let closeBtn = NSButton(title: "×", target: self, action: #selector(clickedDismiss))
        closeBtn.isBordered = false
        closeBtn.font = .systemFont(ofSize: 13.5, weight: .medium)
        closeBtn.contentTintColor = NSColor(srgbRed: 0.62, green: 0.69, blue: 0.80, alpha: 0.78)
        closeBtn.toolTip = "Dismiss"
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        addSubview(closeBtn)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 38),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            bar.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            bar.widthAnchor.constraint(equalToConstant: 3),

            badge.leadingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 7),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.heightAnchor.constraint(equalToConstant: 18),

            title.leadingAnchor.constraint(equalTo: leadingAfterBadge, constant: 7),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: age.leadingAnchor, constant: -6),

            age.trailingAnchor.constraint(equalTo: jumpBtn.leadingAnchor, constant: -6),
            age.centerYAnchor.constraint(equalTo: centerYAnchor),

            jumpBtn.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -2),
            jumpBtn.centerYAnchor.constraint(equalTo: centerYAnchor),
            jumpBtn.widthAnchor.constraint(equalToConstant: 22),
            jumpBtn.heightAnchor.constraint(equalToConstant: 24),

            closeBtn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            closeBtn.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeBtn.widthAnchor.constraint(equalToConstant: 20),
            closeBtn.heightAnchor.constraint(equalToConstant: 24),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {
        onSelect?()
    }

    @objc private func clickedJump() { onJump?() }
    @objc private func clickedDismiss() { onDismiss?() }
}

// MARK: - Helpers

private final class FlippedClipView: NSClipView {
    override var isFlipped: Bool { true }
}

private final class InlineReplyTextView: NSTextView {
    var placeholderText: String = ""
    var onCommandReturn: (() -> Void)?
    var onEscape: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 && event.modifierFlags.contains(.command) {
            onCommandReturn?()
            return
        }
        if event.keyCode == 53 {
            onEscape?()
            return
        }
        super.keyDown(with: event)
        needsDisplay = true
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty && !placeholderText.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12.0, weight: .regular),
                .foregroundColor: NSColor(srgbRed: 0.48, green: 0.55, blue: 0.67, alpha: 0.78),
            ]
            NSAttributedString(string: placeholderText, attributes: attrs)
                .draw(at: NSPoint(x: textContainerInset.width + 5, y: textContainerInset.height))
        }
    }
}
