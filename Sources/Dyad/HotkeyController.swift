import AppKit
import Carbon
import DyadCore

/// Global hotkeys for the plan's three slots, plus one that shows what they do here.
/// Off unless the `hotkeysEnabled` preference is set. The recorder only registers the keys
/// and shows the result; each run happens in a bounded child process.
final class HotkeyController {
    private let directory: URL
    private var hotkeys: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    private var run: BoundedChildProcess?
    private var planTimer: DispatchSourceTimer?
    private var planner: Process?
    private var panel: NSPanel?
    private var hide: DispatchWorkItem?
    private static let signature: OSType = 0x44594144   // 'DYAD'
    /// Physical keys 1, 2, 3 and 0 (overview).
    private static let keys: [(code: UInt32, slot: UInt32)] = [(18, 1), (19, 2), (20, 3), (29, 0)]
    private static let planInterval: TimeInterval = 6 * 60 * 60

    init(directory: URL) { self.directory = directory }

    static var enabled: Bool { UserDefaults.standard.bool(forKey: "hotkeysEnabled") }

    /// Carbon modifier mask from the `hotkeyModifiers` preference ("alt", "ctrl+alt", …); Option by default.
    static func modifiers(_ setting: String?) -> UInt32 {
        let names = ["alt": optionKey, "option": optionKey, "ctrl": controlKey, "control": controlKey,
                     "shift": shiftKey, "cmd": cmdKey, "command": cmdKey]
        let mask = (setting ?? "alt").lowercased().split(separator: "+").reduce(0) { $0 | (names[String($1)] ?? 0) }
        return UInt32(mask == 0 ? optionKey : mask)
    }

    func start() {
        guard Self.enabled, handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            var id = EventHotKeyID()
            guard let event, let context,
                  GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == HotkeyController.signature else { return OSStatus(eventNotHandledErr) }
            Unmanaged<HotkeyController>.fromOpaque(context).takeUnretainedValue().pressed(Int(id.id))
            return noErr
        }, 1, &spec, context, &handler)
        let mask = Self.modifiers(UserDefaults.standard.string(forKey: "hotkeyModifiers"))
        for key in Self.keys {
            var reference: EventHotKeyRef?
            let status = RegisterEventHotKey(key.code, mask, EventHotKeyID(signature: Self.signature, id: key.slot),
                                             GetApplicationEventTarget(), 0, &reference)
            if status == noErr, let reference { hotkeys.append(reference) }
            else { fputs("Hotkey for slot \(key.slot) could not be registered (\(status)); another app may own it.\n", stderr) }
        }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 120, repeating: Self.planInterval, leeway: .seconds(600))
        timer.setEventHandler { [weak self] in self?.refreshPlan() }
        timer.resume(); planTimer = timer
    }

    func stop() {
        hotkeys.forEach { UnregisterEventHotKey($0) }; hotkeys = []
        if let handler { RemoveEventHandler(handler) }; handler = nil
        planTimer?.cancel(); planTimer = nil
        run?.cancel(); run = nil
        if planner?.isRunning == true { planner?.terminate() }; planner = nil
    }

    private func pressed(_ slot: Int) {
        // One chain at a time: a second press while one is running would interleave steps.
        guard run == nil, let executable = Bundle.main.executableURL else { return }
        var arguments = ["--run-hotkey", String(slot)]
        if UserDefaults.standard.bool(forKey: "hotkeysKeepWebAccessibility") { arguments.append("--keep-accessibility") }
        let child = BoundedChildProcess(executable: executable, arguments: arguments, timeout: 15)
        run = child
        child.start { [weak self] outcome in
            var message = "Hotkey did not finish"
            var ok = false
            if case .exited(_, let data) = outcome,
               let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                message = result["message"] as? String ?? message
                ok = result["ok"] as? Bool ?? false
            } else if case .timedOut = outcome { message = "Hotkey timed out" }
            DispatchQueue.main.async {
                self?.run = nil
                self?.show(message, ok: ok, seconds: slot == 0 ? 4 : 1.6)
            }
        }
    }

    /// Re-plan from the logs when the plan is older than the interval.
    private func refreshPlan() {
        guard planner?.isRunning != true, let resources = Bundle.main.resourceURL else { return }
        let plan = directory.appendingPathComponent("hotkeys/plan.json")
        if let modified = (try? FileManager.default.attributesOfItem(atPath: plan.path))?[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) < Self.planInterval { return }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-B", resources.appendingPathComponent("tools/hotkey_plan.py").path, "--directory", directory.path]
        child.qualityOfService = .background
        child.standardOutput = FileHandle.nullDevice
        child.terminationHandler = { child in
            if child.terminationStatus != 0 { fputs("Hotkey planning stopped (\(child.terminationStatus)); the previous plan stays in use.\n", stderr) }
        }
        do { try child.run(); planner = child }
        catch { fputs("Hotkey planning could not start: \(error)\n", stderr) }
    }

    /// A transient, click-through note near the top of the main screen. It never takes focus.
    private func show(_ message: String, ok: Bool, seconds: TimeInterval) {
        hide?.cancel()
        let label = NSTextField(wrappingLabelWithString: (ok ? "" : "✕ ") + message)
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.textColor = .labelColor
        label.maximumNumberOfLines = 6
        label.preferredMaxLayoutWidth = 520
        let size = label.fittingSize
        let panel = self.panel ?? {
            let made = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            made.level = .statusBar; made.isOpaque = false; made.backgroundColor = .clear
            made.ignoresMouseEvents = true; made.hasShadow = true
            made.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
            self.panel = made
            return made
        }()
        // Size the panel first: installing a content view resizes that view to the window.
        let width = size.width + 32, height = size.height + 20
        let screen = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        panel.setFrame(NSRect(x: screen.midX - width / 2, y: screen.maxY - height - 24, width: width, height: height),
                       display: false)
        let background = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        background.material = .hudWindow; background.state = .active
        background.wantsLayer = true; background.layer?.cornerRadius = 10
        label.frame = NSRect(x: 16, y: 10, width: size.width, height: size.height)
        background.addSubview(label)
        panel.contentView = background
        panel.orderFrontRegardless()
        let work = DispatchWorkItem { [weak self] in self?.panel?.orderOut(nil) }
        hide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}
