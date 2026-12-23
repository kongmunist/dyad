import AppKit
import Carbon
import DyadCore

/// Reading-First Floating Translation Overlay (`\r`).
/// - Non-destructive: saves pasteboard, triggers `⌘C`, waits 90ms (restoring original pasteboard if changed),
///   otherwise translates existing clipboard text.
/// - Calls Google Translate `gtx` (auto → EN, auto-flipping to EN → ZH when source is English).
/// - Renders a clean Midnight-Slate floating `NSPanel` (~440px wide) with detected language pill,
///   large readable translation, collapsible original snippet, `Copy`, `Flip EN↔ZH`, and `Esc` / click-outside dismiss.
final class QuickTranslateOverlayController: NSObject {
    private var panel: NSPanel?
    private var contentView: QuickTranslateContentView?
    private var globalClickMonitor: Any?
    private var localKeyMonitor: Any?
    private var activeTask: URLSessionDataTask?
    private var autoHideToastWork: DispatchWorkItem?

    private var currentSourceText: String = ""
    private var currentDetectedLang: String = "auto"
    private var currentTargetLang: String = "en"
    private var currentTranslatedText: String = ""

    private static let panelWidth: CGFloat = 440

    var isVisible: Bool { panel?.isVisible == true }

    /// Capture currently selected text (via non-destructive `⌘C`) or fallback to clipboard, then translate.
    func trigger(preCapturedText: String? = nil) {
        if let direct = preCapturedText?.trimmingCharacters(in: .whitespacesAndNewlines), !direct.isEmpty {
            startTranslation(for: direct, target: "en", autoFlipEnglish: true)
            return
        }

        let pb = NSPasteboard.general
        let savedSnapshot = AgentReplyDispatcher.snapshotPasteboard(pb)
        let existingClipboard = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let prevCount = pb.changeCount

        SyntheticKeyboard.postKey(keyCode: CGKeyCode(kVK_ANSI_C), flags: .maskCommand)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [weak self] in
            guard let self else { return }
            let captured: String
            if pb.changeCount != prevCount {
                let copied = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                // Immediately restore the user's original clipboard so `\r` stays non-destructive!
                AgentReplyDispatcher.restorePasteboard(pb, snapshot: savedSnapshot)
                captured = copied.isEmpty ? existingClipboard : copied
            } else {
                captured = existingClipboard
            }

            guard !captured.isEmpty else {
                self.showNotice("Select or copy text first, then press \\r")
                return
            }
            self.startTranslation(for: captured, target: "en", autoFlipEnglish: true)
        }
    }

    /// Display a ready-made translation immediately (used by local UI verification hooks without network calls).
    func showSample(source: String, translated: String, detectedLang: String = "zh-CN", targetLang: String = "en") {
        activeTask?.cancel()
        autoHideToastWork?.cancel()
        currentSourceText = source
        currentTranslatedText = translated
        currentDetectedLang = detectedLang
        currentTargetLang = targetLang
        let result = TranslationResult(
            sourceText: source,
            translatedText: translated,
            detectedLanguage: detectedLang,
            targetLanguage: targetLang
        )
        presentPanel(result: result, loading: false, errorMessage: nil)
    }

    func hide() {
        activeTask?.cancel()
        activeTask = nil
        autoHideToastWork?.cancel()
        autoHideToastWork = nil
        removeDismissMonitors()
        panel?.orderOut(nil)
    }

    // MARK: - Translation

    private func startTranslation(for text: String, target: String, autoFlipEnglish: Bool) {
        activeTask?.cancel()
        autoHideToastWork?.cancel()
        currentSourceText = text
        currentTargetLang = target

        presentPanel(
            result: TranslationResult(sourceText: text, translatedText: "Translating…", detectedLanguage: "auto", targetLanguage: target),
            loading: true,
            errorMessage: nil
        )

        guard let url = GoogleTranslateParser.buildURL(text: text, source: "auto", target: target) else {
            presentPanel(result: nil, loading: false, errorMessage: "No text to translate.")
            return
        }

        var req = URLRequest(url: url, timeoutInterval: 6.0)
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")

        let task = URLSession.shared.dataTask(with: req) { [weak self] data, _, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let err = error as NSError?, err.code == NSURLErrorCancelled { return }
                guard let data, let parsed = GoogleTranslateParser.parse(data: data, sourceText: text, targetLanguage: target) else {
                    self.presentPanel(result: nil, loading: false, errorMessage: error?.localizedDescription ?? "Translation failed.")
                    return
                }
                // If user translated English text with default auto->EN, seamlessly flip to EN->ZH!
                if autoFlipEnglish && GoogleTranslateParser.isEnglish(parsed.detectedLanguage) && GoogleTranslateParser.isEnglish(target) {
                    self.startTranslation(for: text, target: "zh-CN", autoFlipEnglish: false)
                    return
                }
                self.currentDetectedLang = parsed.detectedLanguage
                self.currentTargetLang = parsed.targetLanguage
                self.currentTranslatedText = parsed.translatedText
                self.presentPanel(result: parsed, loading: false, errorMessage: nil)
            }
        }
        activeTask = task
        task.resume()
    }

    private func showNotice(_ message: String) {
        presentPanel(result: nil, loading: false, errorMessage: message)
        autoHideToastWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        autoHideToastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: work)
    }

    // MARK: - Panel presentation

    private func presentPanel(result: TranslationResult?, loading: Bool, errorMessage: String?) {
        if panel == nil { buildPanel() }
        guard let panel, let contentView else { return }
        contentView.update(result: result, loading: loading, errorMessage: errorMessage)
        resizeAndAnchor(panel: panel, contentView: contentView)
        panel.orderFrontRegardless()
        installDismissMonitors()
    }

    private func resizeAndAnchor(panel: NSPanel, contentView: QuickTranslateContentView) {
        let height = contentView.idealHeight(forWidth: Self.panelWidth)
        let size = NSSize(width: Self.panelWidth, height: height)
        let origin = preferredOrigin(for: size)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    private func preferredOrigin(for size: NSSize) -> NSPoint {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        // Anchor comfortably in upper-center of the active screen (reading-first position)
        let x = max(vf.minX + 16, min(vf.maxX - size.width - 16, vf.midX - size.width / 2))
        let y = max(vf.minY + 24, min(vf.maxY - size.height - 24, vf.maxY - size.height - 88))
        return NSPoint(x: x, y: y)
    }

    private func buildPanel() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 190),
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

        let view = QuickTranslateContentView(frame: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 190))
        view.onClose = { [weak self] in self?.hide() }
        view.onCopy = { [weak self] in
            guard let self, !self.currentTranslatedText.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(self.currentTranslatedText, forType: .string)
            self.contentView?.flashCopied()
        }
        view.onFlip = { [weak self] in
            guard let self, !self.currentSourceText.isEmpty else { return }
            let nextTarget = GoogleTranslateParser.alternateTarget(currentTarget: self.currentTargetLang)
            self.startTranslation(for: self.currentSourceText, target: nextTarget, autoFlipEnglish: false)
        }
        view.onToggleOriginal = { [weak self] in
            guard let self, let panel = self.panel, let view = self.contentView else { return }
            self.resizeAndAnchor(panel: panel, contentView: view)
        }

        panel.contentView = view
        self.panel = panel
        self.contentView = view
    }

    private func installDismissMonitors() {
        if globalClickMonitor == nil {
            globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
                guard let self, let panel = self.panel, panel.isVisible else { return }
                if event.type == .keyDown {
                    if event.keyCode == 53 { self.hide() }
                    return
                }
                let loc = NSEvent.mouseLocation
                if !panel.frame.contains(loc) {
                    self.hide()
                }
            }
        }
        if localKeyMonitor == nil {
            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
                if event.keyCode == 53, self?.isVisible == true {
                    self?.hide()
                    return nil
                }
                return event
            }
        }
    }

    private func removeDismissMonitors() {
        if let m = globalClickMonitor {
            NSEvent.removeMonitor(m)
            globalClickMonitor = nil
        }
        if let m = localKeyMonitor {
            NSEvent.removeMonitor(m)
            localKeyMonitor = nil
        }
    }
}

private final class QuickTranslateContentView: NSView {
    var onCopy: (() -> Void)?
    var onFlip: (() -> Void)?
    var onClose: (() -> Void)?
    var onToggleOriginal: (() -> Void)?

    private var originalExpanded = false
    private var copiedResetWork: DispatchWorkItem?

    private let langBadge = NSTextField(labelWithString: "ZH → EN")
    private let flipBtn = NSButton(title: "Flip EN↔ZH", target: nil, action: nil)
    private let copyBtn = NSButton(title: "Copy", target: nil, action: nil)
    private let closeBtn = NSButton(title: "×", target: nil, action: nil)

    private let translatedScroll = NSScrollView()
    private var translatedTextView: NSTextView!

    private let toggleOriginalBtn = NSButton(title: "Show original ▾", target: nil, action: nil)
    private let originalBox = NSView()
    private let originalLabel = NSTextField(wrappingLabelWithString: "")

    private var originalBoxHeightConstraint: NSLayoutConstraint?

    private let bgSurface = NSColor(srgbRed: 0.067, green: 0.080, blue: 0.125, alpha: 0.97)
    private let borderColor = NSColor(srgbRed: 0.255, green: 0.345, blue: 0.565, alpha: 0.78)
    private let textPrimary = NSColor(srgbRed: 0.965, green: 0.976, blue: 0.992, alpha: 1.0)
    private let textMuted = NSColor(srgbRed: 0.580, green: 0.655, blue: 0.780, alpha: 1.0)
    private let accentTeal = NSColor(srgbRed: 0.204, green: 0.827, blue: 0.600, alpha: 1.0)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 13
        layer?.backgroundColor = bgSurface.cgColor
        layer?.borderWidth = 1.15
        layer?.borderColor = borderColor.cgColor
        buildSubviews()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func buildSubviews() {
        langBadge.font = .monospacedSystemFont(ofSize: 10.5, weight: .bold)
        langBadge.textColor = NSColor(srgbRed: 0.62, green: 0.96, blue: 0.82, alpha: 1.0)
        langBadge.alignment = .center
        langBadge.wantsLayer = true
        langBadge.layer?.cornerRadius = 5.5
        langBadge.layer?.backgroundColor = accentTeal.withAlphaComponent(0.16).cgColor
        langBadge.layer?.borderWidth = 0.8
        langBadge.layer?.borderColor = accentTeal.withAlphaComponent(0.55).cgColor
        langBadge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(langBadge)

        stylePill(flipBtn, primary: false)
        flipBtn.target = self
        flipBtn.action = #selector(clickedFlip)
        addSubview(flipBtn)

        stylePill(copyBtn, primary: true)
        copyBtn.target = self
        copyBtn.action = #selector(clickedCopy)
        addSubview(copyBtn)

        closeBtn.isBordered = false
        closeBtn.font = .systemFont(ofSize: 15, weight: .medium)
        closeBtn.contentTintColor = textMuted
        closeBtn.target = self
        closeBtn.action = #selector(clickedClose)
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        addSubview(closeBtn)

        translatedScroll.hasVerticalScroller = true
        translatedScroll.autohidesScrollers = true
        translatedScroll.drawsBackground = false
        translatedScroll.borderType = .noBorder
        translatedScroll.translatesAutoresizingMaskIntoConstraints = false

        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 96))
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.textColor = textPrimary
        tv.font = .systemFont(ofSize: 15.0, weight: .regular)
        tv.textContainerInset = NSSize(width: 2, height: 2)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        translatedScroll.documentView = tv
        translatedTextView = tv
        addSubview(translatedScroll)

        toggleOriginalBtn.isBordered = false
        toggleOriginalBtn.font = .systemFont(ofSize: 11, weight: .medium)
        toggleOriginalBtn.contentTintColor = textMuted
        toggleOriginalBtn.target = self
        toggleOriginalBtn.action = #selector(clickedToggleOriginal)
        toggleOriginalBtn.translatesAutoresizingMaskIntoConstraints = false
        addSubview(toggleOriginalBtn)

        originalBox.wantsLayer = true
        originalBox.layer?.cornerRadius = 8
        originalBox.layer?.backgroundColor = NSColor(srgbRed: 0.045, green: 0.055, blue: 0.088, alpha: 0.92).cgColor
        originalBox.layer?.borderWidth = 0.7
        originalBox.layer?.borderColor = NSColor(srgbRed: 0.20, green: 0.25, blue: 0.37, alpha: 0.65).cgColor
        originalBox.isHidden = true
        originalBox.translatesAutoresizingMaskIntoConstraints = false
        addSubview(originalBox)

        originalLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        originalLabel.textColor = textMuted
        originalLabel.maximumNumberOfLines = 4
        originalLabel.lineBreakMode = .byTruncatingTail
        originalLabel.isSelectable = true
        originalLabel.translatesAutoresizingMaskIntoConstraints = false
        originalBox.addSubview(originalLabel)

        let origHeight = originalBox.heightAnchor.constraint(equalToConstant: 0)
        originalBoxHeightConstraint = origHeight

        NSLayoutConstraint.activate([
            langBadge.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            langBadge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            langBadge.heightAnchor.constraint(equalToConstant: 21),

            closeBtn.centerYAnchor.constraint(equalTo: langBadge.centerYAnchor),
            closeBtn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            closeBtn.widthAnchor.constraint(equalToConstant: 22),
            closeBtn.heightAnchor.constraint(equalToConstant: 22),

            copyBtn.centerYAnchor.constraint(equalTo: langBadge.centerYAnchor),
            copyBtn.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -6),
            copyBtn.heightAnchor.constraint(equalToConstant: 22),
            copyBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 58),

            flipBtn.centerYAnchor.constraint(equalTo: langBadge.centerYAnchor),
            flipBtn.trailingAnchor.constraint(equalTo: copyBtn.leadingAnchor, constant: -6),
            flipBtn.heightAnchor.constraint(equalToConstant: 22),
            flipBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),

            translatedScroll.topAnchor.constraint(equalTo: langBadge.bottomAnchor, constant: 12),
            translatedScroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            translatedScroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            translatedScroll.bottomAnchor.constraint(equalTo: toggleOriginalBtn.topAnchor, constant: -8),

            toggleOriginalBtn.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            toggleOriginalBtn.bottomAnchor.constraint(equalTo: originalBox.topAnchor, constant: -4),

            originalBox.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            originalBox.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            originalBox.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            origHeight,

            originalLabel.topAnchor.constraint(equalTo: originalBox.topAnchor, constant: 7),
            originalLabel.leadingAnchor.constraint(equalTo: originalBox.leadingAnchor, constant: 10),
            originalLabel.trailingAnchor.constraint(equalTo: originalBox.trailingAnchor, constant: -10),
            originalLabel.bottomAnchor.constraint(lessThanOrEqualTo: originalBox.bottomAnchor, constant: -7),
        ])
    }

    private func stylePill(_ btn: NSButton, primary: Bool) {
        btn.isBordered = false
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 6
        btn.font = .systemFont(ofSize: 10.5, weight: .semibold)
        btn.translatesAutoresizingMaskIntoConstraints = false
        if primary {
            btn.layer?.backgroundColor = NSColor(srgbRed: 0.231, green: 0.510, blue: 0.965, alpha: 0.26).cgColor
            btn.layer?.borderWidth = 0.8
            btn.layer?.borderColor = NSColor(srgbRed: 0.376, green: 0.647, blue: 0.980, alpha: 0.72).cgColor
            btn.contentTintColor = NSColor(srgbRed: 0.75, green: 0.88, blue: 1.0, alpha: 1.0)
        } else {
            btn.layer?.backgroundColor = NSColor(srgbRed: 0.16, green: 0.21, blue: 0.31, alpha: 0.75).cgColor
            btn.layer?.borderWidth = 0.8
            btn.layer?.borderColor = NSColor(srgbRed: 0.36, green: 0.45, blue: 0.62, alpha: 0.45).cgColor
            btn.contentTintColor = NSColor(srgbRed: 0.84, green: 0.89, blue: 0.96, alpha: 0.94)
        }
    }

    func update(result: TranslationResult?, loading: Bool, errorMessage: String?) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4.0

        if let err = errorMessage {
            langBadge.stringValue = "  TRANSLATE  "
            translatedTextView.textStorage?.setAttributedString(NSAttributedString(
                string: err,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 13.5, weight: .medium),
                    .foregroundColor: NSColor(srgbRed: 0.984, green: 0.443, blue: 0.522, alpha: 1.0),
                    .paragraphStyle: paragraph,
                ]
            ))
            originalLabel.stringValue = ""
            toggleOriginalBtn.isHidden = true
            originalBox.isHidden = true
            originalBoxHeightConstraint?.constant = 0
            copyBtn.isEnabled = false
            flipBtn.isEnabled = false
            return
        }

        guard let result else { return }
        langBadge.stringValue = "  \(result.languageBadge)  "
        translatedTextView.textStorage?.setAttributedString(NSAttributedString(
            string: result.translatedText,
            attributes: [
                .font: NSFont.systemFont(ofSize: 15.0, weight: loading ? .medium : .regular),
                .foregroundColor: loading ? textMuted : textPrimary,
                .paragraphStyle: paragraph,
            ]
        ))
        translatedTextView.scrollToBeginningOfDocument(nil)
        originalLabel.stringValue = result.sourceText
        toggleOriginalBtn.isHidden = result.sourceText.isEmpty
        toggleOriginalBtn.title = originalExpanded ? "Hide original ▴" : "Show original ▾"
        originalBox.isHidden = !originalExpanded || result.sourceText.isEmpty
        originalBoxHeightConstraint?.constant = originalBox.isHidden ? 0 : 62
        copyBtn.isEnabled = !loading
        flipBtn.isEnabled = !loading
    }

    func idealHeight(forWidth width: CGFloat) -> CGFloat {
        let text = translatedTextView.string
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 4.0
        let rect = (text as NSString).boundingRect(
            with: NSSize(width: width - 38, height: 320),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [
                .font: NSFont.systemFont(ofSize: 15.0, weight: .regular),
                .paragraphStyle: para,
            ]
        )
        let textH = max(48, min(196, ceil(rect.height) + 14))
        let origH: CGFloat = originalBox.isHidden ? 0 : 66
        let toggleH: CGFloat = toggleOriginalBtn.isHidden ? 0 : 22
        return 48 + textH + toggleH + origH + 18
    }

    func flashCopied() {
        copiedResetWork?.cancel()
        copyBtn.title = "Copied ✓"
        let work = DispatchWorkItem { [weak self] in self?.copyBtn.title = "Copy" }
        copiedResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    @objc private func clickedCopy() { onCopy?() }
    @objc private func clickedFlip() { onFlip?() }
    @objc private func clickedClose() { onClose?() }
    @objc private func clickedToggleOriginal() {
        originalExpanded.toggle()
        toggleOriginalBtn.title = originalExpanded ? "Hide original ▴" : "Show original ▾"
        originalBox.isHidden = !originalExpanded
        originalBoxHeightConstraint?.constant = originalExpanded ? 62 : 0
        onToggleOriginal?()
    }
}
