import AppKit
import Carbon
import DyadCore

/// Best-effort click descriptions. AX IPC never runs on the input tap or UI thread.
/// A bounded queue and per-call / per-click deadlines protect recording from slow apps.
final class ClickTargetCollector {
    private let writer: EventWriter
    private let input: InputCapture
    private let queue = DispatchQueue(label: "Dyad.click-targets", qos: .userInitiated)
    private let lock = NSLock()
    private var context: WindowContext?
    private var pending = 0
    init(writer: EventWriter, input: InputCapture) { self.writer = writer; self.input = input }
    func setContext(_ value: WindowContext) {
        lock.lock(); context = value; lock.unlock()
    }
    func capture(_ click: Record) {
        // Describe the release target once; raw down/up events remain independently recorded.
        guard click.kind == .mouseUp, let point = click.mouse else { return }
        lock.lock()
        let observed = context
        guard pending < 16 else {
            lock.unlock()
            write(click, ["status": "queue_full"])
            return
        }
        pending += 1; lock.unlock()
        queue.async { [self] in
            defer { lock.lock(); pending -= 1; lock.unlock() }
            guard input.mayCollectMouse, !IsSecureEventInputEnabled() else { return }
            let started = Stamp.now()
            var fields: [String: Any] = ["status": "unavailable",
                "query_started_ms": started.epochMS,
                "query_delay_ms": max(0, started.epochMS - click.stamp.epochMS)]
            if let observed, let json = try? observed.json(), let data = json.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) {
                fields["context_at_click"] = object
            }
            guard AXIsProcessTrusted() else {
                fields["status"] = "accessibility_denied"; write(click, fields); return
            }
            // Do not claim to describe a historical element after a long queue delay.
            guard started.epochMS - click.stamp.epochMS < 250 else {
                fields["status"] = "query_delayed"; write(click, fields); return
            }
            let (described, hitPID) = Self.describe(x: point.x, y: point.y, started: started)
            fields.merge(described) { _, new in new }
            guard let pid = hitPID else { write(click, fields); return }
            fields["element_pid"] = pid
            fields["target_pid_matches"] = click.pid == nil || click.pid == 0 || click.pid == pid
            fields["query_completed_ms"] = Stamp.now().epochMS
            // Detect focus/navigation changes while the async query was running.
            lock.lock(); let latest = context; lock.unlock()
            fields["context_changed_during_query"] = latest != observed
            write(click, fields, pid: pid)
        }
    }
    static let domIdentifier = "AXDOMIdentifier"
    static let domClassList = "AXDOMClassList"
    static let editableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSecureTextField"]

    /// One bounded accessibility description of whatever is at a screen point. Returns the
    /// element fields and the owning PID, or only an error status when the hit test fails.
    static func describe(x: Double, y: Double, started: Stamp) -> ([String: Any], pid_t?) {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.05)
        var hit: AXUIElement?
        let result = AXUIElementCopyElementAtPosition(system, Float(x), Float(y), &hit)
        guard result == .success, let hit else {
            return (["status": "hit_test_error:\(result.rawValue)"], nil)
        }
        return describe(element: hit, started: started)
    }

    /// The description stored for a click whose hit test returned `hit`.
    static func describe(element hit: AXUIElement, started: Stamp) -> ([String: Any], pid_t?) {
        var fields: [String: Any] = [:]
        var pid: pid_t = 0
        AXUIElementGetPid(hit, &pid)
        let deadline = started.continuousNS + 250_000_000
        func attribute(_ element: AXUIElement, _ name: String) -> Any? {
            guard Stamp.now().continuousNS < deadline else { return nil }
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
            return value
        }
        func description(_ element: AXUIElement) -> ([String: Any], AXUIElement?) {
            AXUIElementSetMessagingTimeout(element, 0.05)
            var value: [String: Any] = [:]
            let attributes = [(kAXRoleAttribute, "role"), (kAXSubroleAttribute, "subrole"),
                                (kAXTitleAttribute, "title"), (kAXDescriptionAttribute, "description"),
                                (kAXIdentifierAttribute, "identifier")]
            // Fetch the parent with the description fields so each ancestor costs
            // one AX round trip instead of a description batch plus a parent call.
            let copied = AXAttributes.copy(element, names: attributes.map(\.0) + [kAXURLAttribute, kAXParentAttribute, Self.domIdentifier, Self.domClassList], deadline: deadline)
            for (name, key) in attributes {
                if let text = copied[name] as? String, !text.isEmpty {
                    value[key] = String(text.prefix(512))
                }
            }
            // Static text is a displayed label. Editable controls' AXValue is never read.
            if value["role"] as? String == "AXStaticText",
               let text = attribute(element, kAXValueAttribute) as? String, !text.isEmpty {
                value["text"] = String(text.prefix(512))
            }
            // Web content (Chrome, Safari, Electron) often has no title or description;
            // its DOM id and classes still identify the element across visits.
            if let id = copied[Self.domIdentifier] as? String, !id.isEmpty {
                value["dom_id"] = String(id.prefix(128))
            }
            if let classes = copied[Self.domClassList] as? [String], !classes.isEmpty {
                value["dom_classes"] = classes.prefix(8).map { String($0.prefix(64)) }
            }
            if let url = copied[kAXURLAttribute] as? URL { value["url"] = String(url.absoluteString.prefix(4096)) }
            else if let url = copied[kAXURLAttribute] as? String { value["url"] = String(url.prefix(4096)) }
            var names: CFArray?
            if Stamp.now().continuousNS < deadline,
               AXUIElementCopyActionNames(element, &names) == .success {
                value["actions"] = (names as? [String] ?? []).prefix(8).map { $0 }
            }
            let parent: AXUIElement?
            if let reference = copied[kAXParentAttribute] as? CFTypeRef,
               CFGetTypeID(reference) == AXUIElementGetTypeID() {
                parent = unsafeBitCast(reference, to: AXUIElement.self)
            } else { parent = nil }
            return (value, parent)
        }
        var chain: [[String: Any]] = []
        var current: AXUIElement? = hit
        for _ in 0..<5 {
            guard let element = current, Stamp.now().continuousNS < deadline else { break }
            let (details, parent) = description(element)
            chain.append(details)
            guard let next = parent else { break }
            guard !CFEqual(next, element) else { break }
            current = next
        }
        // An unnamed hit element takes the first displayed label beneath it. Never inside
        // an editable control, where that text is what the user typed.
        if var first = chain.first, first["title"] == nil, first["description"] == nil, first["text"] == nil,
           !chain.contains(where: { Self.editableRoles.contains($0["role"] as? String ?? "") }),
           let text = Self.descendantText(hit, deadline: deadline) {
            first["descendant_text"] = text
            chain[0] = first
        }
        let actionable = Set(["AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuItem"])
        fields["element"] = chain.first ?? [:]
        fields["ancestors"] = Array(chain.dropFirst())
        fields["target"] = chain.first { actionable.contains($0["role"] as? String ?? "") || ($0["actions"] as? [String] ?? []).contains(kAXPressAction) } ?? chain.first ?? [:]
        fields["status"] = Stamp.now().continuousNS >= deadline ? "partial_timeout" : "ok"
        return (fields, pid)
    }
    /// Breadth-first search for a displayed label: at most 12 nodes, three levels and
    /// six children per node. Reads AXValue of static text only; editable subtrees are skipped.
    static func descendantText(_ root: AXUIElement, deadline: Int64) -> String? {
        func attribute(_ element: AXUIElement, _ name: String) -> Any? {
            guard Stamp.now().continuousNS < deadline else { return nil }
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
            return value
        }
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0
        while !queue.isEmpty, visited < 12, Stamp.now().continuousNS < deadline {
            let (node, depth) = queue.removeFirst()
            guard let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] else { continue }
            for child in children.prefix(6) {
                guard visited < 12, Stamp.now().continuousNS < deadline else { return nil }
                visited += 1
                AXUIElementSetMessagingTimeout(child, 0.05)
                let copied = AXAttributes.copy(child, names: [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute], deadline: deadline)
                let role = copied[kAXRoleAttribute] as? String ?? ""
                if Self.editableRoles.contains(role) { continue }
                let candidates = [copied[kAXTitleAttribute] as? String, copied[kAXDescriptionAttribute] as? String,
                                  role == "AXStaticText" ? attribute(child, kAXValueAttribute) as? String : nil]
                for candidate in candidates {
                    let text = (candidate ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    // Zero-width and object-replacement characters are not a label.
                    let visible = text.unicodeScalars.contains {
                        $0 != "\u{FFFC}" && (CharacterSet.alphanumerics.contains($0)
                            || CharacterSet.punctuationCharacters.contains($0) || CharacterSet.symbols.contains($0))
                    }
                    if visible { return String(text.prefix(200)) }
                }
                if depth < 2 { queue.append((child, depth + 1)) }
            }
        }
        return nil
    }
    private func write(_ click: Record, _ fields: [String: Any], pid: pid_t? = nil) {
        guard input.mayCollectMouse, !IsSecureEventInputEnabled(), let point = click.mouse else { return }
        var fields = fields
        fields["button_phase"] = click.kind == .mouseUp ? "up" : "down"
        fields["source_event_kind"] = click.kind.rawValue
        fields["click_source_ns"] = click.sourceNS
        fields["x"] = point.x; fields["y"] = point.y; fields["button"] = point.button
        if let payload = TelemetryJSON.encode(fields) {
            writer.submit(Record(stamp: click.stamp, kind: .clickTarget, pid: pid ?? click.pid,
                                 payload: payload, sourceNS: click.sourceNS))
        }
    }
}
