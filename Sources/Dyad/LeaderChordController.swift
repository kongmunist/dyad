import AppKit
import ApplicationServices
import DyadCore

/// Bridges non-repeat keyDown events from `InputCapture` (dispatched off the CGEventTap thread)
/// into `LeaderChordEngine` using a fast, bounded AX focused-element inspection (50ms timeout).
final class LeaderChordController {
    let engine: LeaderChordEngine
    var onCommand: ((LeaderCommand, String?) -> Void)?

    private var cachedSelectedTextAtArm: String?

    init(enabled: Bool = true) {
        self.engine = LeaderChordEngine(enabled: enabled)
    }

    var enabled: Bool {
        get { engine.enabled }
        set { engine.enabled = newValue }
    }

    /// Inspect focused element safely on the main queue and feed `LeaderChordEngine`.
    func handleKeyDown(keyCode: Int64, flags: Int64, nowMS: Int64, frontmostBundleID: String?) {
        guard engine.enabled else { return }
        // Fast path: ignore non-backslash keys when not armed (zero AX IPC on normal typing!).
        if keyCode != LeaderChordEngine.keyBackslash && !engine.isArmed {
            return
        }

        let bundleID = frontmostBundleID ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let axInfo = Self.inspectFocusedElement()
        let ctx = LeaderInputContext(
            focusedRole: axInfo.role,
            bundleID: bundleID,
            hasSelectedText: axInfo.selectedText != nil
        )
        if keyCode == LeaderChordEngine.keyBackslash {
            cachedSelectedTextAtArm = axInfo.selectedText
        }

        let decision = engine.handleKeyDown(keyCode: keyCode, flags: flags, nowMS: nowMS, context: ctx)
        switch decision {
        case .none:
            if !engine.isArmed { cachedSelectedTextAtArm = nil }
        case .fire(let command, let eraseBackspaces):
            let selectionSnap = cachedSelectedTextAtArm
            cachedSelectedTextAtArm = nil
            if eraseBackspaces > 0 {
                SyntheticKeyboard.sendBackspaces(eraseBackspaces)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                    self?.onCommand?(command, selectionSnap)
                }
            } else {
                onCommand?(command, selectionSnap)
            }
        }
    }

    private static func inspectFocusedElement() -> (role: String?, selectedText: String?) {
        guard AXIsProcessTrusted() else { return (nil, nil) }
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.05)

        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef,
              CFGetTypeID(focused) == AXUIElementGetTypeID() else {
            return (nil, nil)
        }
        let element = unsafeBitCast(focused, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, 0.05)

        var roleRef: CFTypeRef?
        var role: String?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
           let r = roleRef as? String {
            role = r
        }

        var selectedRef: CFTypeRef?
        var selectedText: String?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selectedRef) == .success,
           let s = selectedRef as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { selectedText = trimmed }
        }
        return (role, selectedText)
    }
}
