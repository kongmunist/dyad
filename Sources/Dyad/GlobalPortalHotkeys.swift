import AppKit
import Carbon
import DyadCore

/// Registers global `⌘⇧ + 6/7/8/9/0` Carbon hotkeys for high-frequency portals & apps
/// so they work in EVERY application — including inside terminals and text fields — while
/// cleanly consuming the keypress.
///
/// Bindings are loaded from `PersonalConfig.current.globalPortals` (in `<data_dir>/personal.json`
/// or `~/.config/dyad/personal.json`), with sensible defaults when unconfigured.
final class GlobalPortalHotkeys {
    struct Binding: Equatable {
        let id: UInt32
        let keyCode: UInt32
        let display: String
        let portal: LeaderPortalTarget
        /// Optional native macOS app target (when set, activates/launches the app instead of jumping to a browser tab).
        let appBundleID: String?
        let appPath: String?

        init(
            id: UInt32,
            keyCode: UInt32,
            display: String,
            portal: LeaderPortalTarget,
            appBundleID: String? = nil,
            appPath: String? = nil
        ) {
            self.id = id
            self.keyCode = keyCode
            self.display = display
            self.portal = portal
            self.appBundleID = appBundleID
            self.appPath = appPath
        }
    }

    // US ANSI key codes for top-row digits 6, 7, 8, 9, 0
    static let key6: UInt32 = 22
    static let key7: UInt32 = 26
    static let key8: UInt32 = 28
    static let key9: UInt32 = 25
    static let key0: UInt32 = 29

    private static let slotTable: [(slot: Int, keyCode: UInt32, display: String)] = [
        (1, key6, "⌘⇧6"),
        (2, key7, "⌘⇧7"),
        (3, key8, "⌘⇧8"),
        (4, key9, "⌘⇧9"),
        (5, key0, "⌘⇧0"),
    ]

    static var defaultBindings: [Binding] {
        [
            Binding(
                id: 1,
                keyCode: key6,
                display: "⌘⇧6",
                portal: LeaderPortalTarget(key: "mail", title: "Mail", url: "https://mail.google.com/mail/u/0/#inbox", matchSubstring: "mail.google.com/mail/u/0")
            ),
            Binding(
                id: 2,
                keyCode: key7,
                display: "⌘⇧7",
                portal: LeaderPortalTarget(key: "github", title: "GitHub", url: "https://github.com/", matchSubstring: "github.com")
            ),
            Binding(
                id: 3,
                keyCode: key8,
                display: "⌘⇧8",
                portal: LeaderPortalTarget(key: "linear", title: "Linear", url: "https://linear.app/", matchSubstring: "linear.app")
            ),
            Binding(
                id: 4,
                keyCode: key9,
                display: "⌘⇧9",
                portal: LeaderPortalTarget(key: "stripe", title: "Stripe", url: "https://dashboard.stripe.com/", matchSubstring: "dashboard.stripe.com")
            ),
        ]
    }

    static var bindings: [Binding] {
        let configured = PersonalConfig.current.globalPortals
        guard !configured.isEmpty else { return defaultBindings }
        var out: [Binding] = []
        for entry in configured {
            guard let slotInfo = slotTable.first(where: { $0.slot == entry.slot }) else { continue }
            let slug = entry.name.lowercased().filter { $0.isLetter || $0.isNumber }
            let key = slug.isEmpty ? "portal\(entry.slot)" : slug
            if let bid = entry.bundleID, !bid.isEmpty {
                out.append(Binding(
                    id: UInt32(entry.slot),
                    keyCode: slotInfo.keyCode,
                    display: slotInfo.display,
                    portal: LeaderPortalTarget(
                        key: key,
                        title: entry.name,
                        url: entry.url ?? "app://\(bid)",
                        matchSubstring: entry.matchSubstring ?? bid
                    ),
                    appBundleID: bid,
                    appPath: entry.appPath.map { ($0 as NSString).expandingTildeInPath }
                ))
            } else if let url = entry.url, !url.isEmpty {
                let match = entry.matchSubstring ?? URL(string: url)?.host ?? url
                out.append(Binding(
                    id: UInt32(entry.slot),
                    keyCode: slotInfo.keyCode,
                    display: slotInfo.display,
                    portal: LeaderPortalTarget(key: key, title: entry.name, url: url, matchSubstring: match)
                ))
            }
        }
        return out.isEmpty ? defaultBindings : out
    }

    private static let signature: OSType = 0x504F5254 // 'PORT'
    private var hotkeys: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    private(set) var running = false

    var onTrigger: ((Binding) -> Void)?

    func start() {
        guard !running else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            var id = EventHotKeyID()
            guard let event, let context,
                  GetEventParameter(
                      event,
                      EventParamName(kEventParamDirectObject),
                      EventParamType(typeEventHotKeyID),
                      nil,
                      MemoryLayout<EventHotKeyID>.size,
                      nil,
                      &id
                  ) == noErr,
                  id.signature == GlobalPortalHotkeys.signature else {
                return OSStatus(eventNotHandledErr)
            }
            Unmanaged<GlobalPortalHotkeys>.fromOpaque(context).takeUnretainedValue().handlePressed(id: id.id)
            return noErr
        }, 1, &spec, context, &handler)
        guard installStatus == noErr else { return }

        let modifiers = UInt32(cmdKey | shiftKey)
        for binding in Self.bindings {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                binding.keyCode,
                modifiers,
                EventHotKeyID(signature: Self.signature, id: binding.id),
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                hotkeys.append(ref)
            } else {
                fputs("Global portal hotkey \(binding.display) could not register (\(status)); another app may own it.\n", stderr)
            }
        }
        running = true
    }

    func stop() {
        hotkeys.forEach { UnregisterEventHotKey($0) }
        hotkeys.removeAll()
        if let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
        running = false
    }

    func setEnabled(_ enabled: Bool) {
        if enabled { start() } else { stop() }
    }

    private func handlePressed(id: UInt32) {
        guard let binding = Self.bindings.first(where: { $0.id == id }) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.onTrigger?(binding)
        }
    }
}
