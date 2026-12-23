import AppKit
import ApplicationServices
import Carbon
import DyadCore

/// Replays one slot of the hotkey plan in the frontmost app. Runs in a short-lived child
/// process (`--run-hotkey N`), so a slow or stuck accessibility call can only cost that
/// child its deadline, never the recorder.
///
/// Everything goes through accessibility actions and posted key events. The pointer is not
/// moved and no click is synthesised, so a held hotkey modifier cannot turn a press into an
/// Option-click.
enum HotkeyRunner {
    static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ActivityTracker/hotkeys", isDirectory: true)
    /// Marks posted key events so a reader can tell them from typing.
    static let eventMarker: Int64 = 0x414E4459
    private static let nodeLimit = 8000
    private static let attributes = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXURLAttribute,
                                     ClickTargetCollector.domIdentifier, ClickTargetCollector.domClassList,
                                     kAXChildrenAttribute]

    /// `slot` 1–3 runs that slot; 0 only lists what the three slots do here.
    /// Returns the JSON-ready result that the HUD shows and, for real runs, the run log keeps.
    static func run(slot: Int, dryRun: Bool, bundleID: String? = nil, windowTitle: String? = nil,
                    planURL: URL? = nil, keepAccessibility: Bool = false) -> [String: Any] {
        let started = Stamp.now()
        var result: [String: Any] = ["slot": slot, "dry_run": dryRun, "ok": false, "t": started.epochMS]
        // Chromium takes two seconds to enter its full accessibility mode. Leaving it on makes
        // every later web press immediate, at the cost of that mode staying active in the app.
        defer { if !keepAccessibility { restoreAccessibility() } }
        func finish(_ message: String, ok: Bool = false) -> [String: Any] {
            result["ok"] = ok; result["message"] = message
            result["ms"] = Int((Stamp.now().continuousNS - started.continuousNS) / 1_000_000)
            return result
        }
        guard AXIsProcessTrusted() else { return finish("Accessibility permission is required") }
        guard !IsSecureEventInputEnabled() else { return finish("Paused while a password field is focused") }
        let running = bundleID.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }
            ?? (bundleID == nil ? NSWorkspace.shared.frontmostApplication : nil)
        guard let app = running else { return finish("No frontmost app") }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.25)
        var window = element(root, kAXFocusedWindowAttribute) ?? element(root, kAXMainWindowAttribute)
        if let windowTitle {
            // Diagnostic: act on a named window instead of the focused one.
            window = (value(root, kAXWindowsAttribute) as? [AXUIElement])?.first {
                (value($0, kAXTitleAttribute) as? String)?.contains(windowTitle) == true
            }
            guard window != nil else { return finish("No window titled \(windowTitle)") }
        }
        let document = window.flatMap { value($0, kAXDocumentAttribute) as? String }
        let plan: HotkeyPlan
        do { plan = try HotkeyPlan.load(planURL ?? folder.appendingPathComponent("plan.json")) }
        catch { return finish("No hotkey plan yet") }
        let (scope, slots) = plan.slots(app: app.localizedName, url: document)
        result["scope"] = scope
        let shown = String(scope.dropFirst(4))
        if slot == 0 {
            let lines = ["1", "2", "3"].map { "\($0)  " + (slots[$0]?.title ?? "—") }
            result["slots"] = lines
            return finish(([shown] + lines).joined(separator: "\n"), ok: true)
        }
        guard let chosen = slots[String(slot)] else { return finish("\(shown): nothing on \(slot)") }
        result["id"] = chosen.id; result["title"] = chosen.title
        var outcomes: [[String: Any]] = []
        for (index, step) in chosen.steps.enumerated() {
            // Later steps wait for the previous one to take effect (a menu opening, a page loading).
            let patience: Int64 = index == 0 ? 1_500_000_000 : 4_000_000_000
            let status = perform(step, app: root, window: window, dryRun: dryRun, patienceNS: patience)
            outcomes.append(["label": step.label ?? step.combo ?? "", "status": status])
            result["steps"] = outcomes
            if status != "ok" && !(dryRun && index > 0) {
                result["failed_step"] = index
                return finish("\(step.label ?? step.combo ?? "step") — \(status)")
            }
            if !dryRun && index + 1 < chosen.steps.count { usleep(150_000) }
        }
        let tail = chosen.stopBefore.map { " → your turn: \($0)" } ?? ""
        return finish((dryRun ? "Would run: " : "") + chosen.steps.map { $0.label ?? $0.combo ?? "" }.joined(separator: " → ") + tail, ok: true)
    }

    /// One line per real run; the planner counts these as use and releases slots that keep failing.
    static func log(_ result: [String: Any]) {
        guard result["dry_run"] as? Bool != true, result["id"] != nil,
              var line = TelemetryJSON.encode(result)?.data(using: .utf8) else { return }
        line.append(0x0A)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("runs.jsonl").path
        let descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard descriptor >= 0 else { return }
        _ = line.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        close(descriptor)
    }

    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }
    private static func element(_ parent: AXUIElement, _ name: String) -> AXUIElement? {
        guard let found = value(parent, name), CFGetTypeID(found) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(found, to: AXUIElement.self)
    }

    private static func perform(_ step: HotkeyPlan.Step, app: AXUIElement, window: AXUIElement?,
                                dryRun: Bool, patienceNS: Int64) -> String {
        if step.type == "key" {
            guard let code = step.keyCode, let flags = step.flags else { return "unknown key" }
            if dryRun { return "ok" }
            let source = CGEventSource(stateID: .combinedSessionState)
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down) else {
                    return "key event failed"
                }
                event.flags = CGEventFlags(rawValue: flags)
                event.setIntegerValueField(.eventSourceUserData, value: eventMarker)
                event.post(tap: .cghidEventTap)
            }
            return "ok"
        }
        guard step.type == "press" else { return "unknown step" }
        let start: AXUIElement?
        if step.action == "menu" { start = element(app, kAXMenuBarAttribute) } else { start = window }
        guard let start else { return "no window" }
        let deadline = Stamp.now().continuousNS + patienceNS
        var target: AXUIElement?
        repeat {
            target = find(step, from: start, deadline: Stamp.now().continuousNS + 2_000_000_000)
            if target != nil || Stamp.now().continuousNS >= deadline { break }
            usleep(150_000)
        } while true
        guard var target else { return "not found" }
        if dryRun { return "ok" }
        if step.action == "focus" {
            if AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success { return "ok" }
        }
        if !canPress(target) {
            // Chromium accepts AXPress on web content only in its full accessibility mode, and
            // reports success without acting otherwise. Switch it on for this run and wait
            // for the rebuilt element to offer the action.
            enableFullAccessibility(app)
            let until = Stamp.now().continuousNS + 3_000_000_000
            var ready = false
            repeat {
                usleep(100_000)
                if let again = find(step, from: start, deadline: Stamp.now().continuousNS + 2_000_000_000) {
                    target = again; ready = canPress(again)
                }
            } while !ready && Stamp.now().continuousNS < until
            guard ready else { return "not pressable" }
        }
        // The search used a short per-call timeout; an action can take longer (the app may
        // animate before it answers), and a timeout would be reported as a failure.
        AXUIElementSetMessagingTimeout(target, 2)
        let pressed = AXUIElementPerformAction(target, kAXPressAction as CFString)
        return pressed == .success ? "ok" : "press failed (\(pressed.rawValue))"
    }

    private static func canPress(_ element: AXUIElement) -> Bool {
        var names: CFArray?
        return AXUIElementCopyActionNames(element, &names) == .success
            && (names as? [String] ?? []).contains(kAXPressAction)
    }

    private static let fullAccessibility = ["AXEnhancedUserInterface", "AXManualAccessibility"]   // Chrome, Electron
    private static var switchedOn: [(AXUIElement, String)] = []

    private static func enableFullAccessibility(_ app: AXUIElement) {
        guard switchedOn.isEmpty else { return }
        for name in fullAccessibility where (value(app, name) as? Bool) != true {
            // Chrome applies the change even though it answers "not implemented".
            AXUIElementSetAttributeValue(app, name as CFString, kCFBooleanTrue)
            switchedOn.append((app, name))
        }
    }

    /// Leave the app's accessibility mode as it was found.
    private static func restoreAccessibility() {
        for (app, name) in switchedOn { AXUIElementSetAttributeValue(app, name as CFString, kCFBooleanFalse) }
        switchedOn = []
    }

    /// Breadth-first search in display order; the first match wins.
    private static func find(_ step: HotkeyPlan.Step, from start: AXUIElement, deadline: Int64) -> AXUIElement? {
        var queue = [start]
        var next = 0
        while next < queue.count, next < nodeLimit, Stamp.now().continuousNS < deadline {
            let node = queue[next]; next += 1
            AXUIElementSetMessagingTimeout(node, 0.1)
            let copied = AXAttributes.copy(node, names: attributes, deadline: deadline)
            let role = copied[kAXRoleAttribute] as? String ?? ""
            let title = copied[kAXTitleAttribute] as? String ?? ""
            let name = title.isEmpty ? copied[kAXDescriptionAttribute] as? String : title
            let url = (copied[kAXURLAttribute] as? URL)?.absoluteString ?? copied[kAXURLAttribute] as? String
            if HotkeyMatching.matches(step, role: role, name: name, url: url,
                                      domID: copied[ClickTargetCollector.domIdentifier] as? String,
                                      classes: copied[ClickTargetCollector.domClassList] as? [String] ?? [],
                                      inner: { ClickTargetCollector.descendantText(node, deadline: deadline) }) {
                return node
            }
            if let children = copied[kAXChildrenAttribute] as? [AXUIElement] { queue.append(contentsOf: children) }
        }
        return nil
    }
}
