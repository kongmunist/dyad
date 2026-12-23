import SQLite3
import XCTest
@testable import DyadCore

final class V115FeaturesTests: XCTestCase {
    override func setUp() {
        super.setUp()
        PersonalConfig.setForTesting(PersonalConfig(
            knownPortalHosts: ["portal.example.com", "ops.example.com"],
            directPortalHints: [
                "mail.google.com": ["Mail", "⌘⇧6"],
                "ops.example.com": ["Ops", "⌘⇧7"],
                "portal.example.com": ["Portal", "⌘⇧8"],
                "app.mercury.com": ["Mercury", "⌘⇧9"],
            ]
        ))
    }

    override func tearDown() {
        PersonalConfig.setForTesting(nil)
        super.tearDown()
    }

    // MARK: - AgentInboxStore

    func testAgentInboxIngestDedupeUpdateAndExpiry() throws {
        let store = AgentInboxStore()
        let base: Int64 = 1_765_000_000_000

        let ev1 = AgentStopEvent(
            agent: "claude",
            hostApp: "Ghostty",
            hostBundleID: "com.mitchellh.ghostty",
            cwd: "/Users/user/repo",
            project: "repo",
            sessionID: "sess-1",
            reason: "stop",
            tsMS: base,
            tty: "ttys004",
            pid: 4001,
            windowTitle: "repo — claude",
            priorContext: "Fix BLE sleep draw",
            lastAnswer: "Disabled UART0 before sleep.",
            transcriptPath: "/tmp/sess-1.jsonl",
            tmuxPane: "%3",
            tmuxSocket: "/tmp/tmux-501/default,1,0"
        )
        store.ingest(event: ev1, nowMS: base)
        XCTAssertEqual(store.unrespondedCount, 1)
        let first = try XCTUnwrap(store.turns.first)
        XCTAssertEqual(first.tmuxPane, "%3")
        XCTAssertEqual(first.deliveryLabel, "tmux %3")
        XCTAssertEqual(first.priorContext, "Fix BLE sleep draw")

        // Same session updating with newer answer (and nil priorContext preserves previous priorContext)
        let ev1Update = AgentStopEvent(
            agent: "claude",
            hostApp: "Ghostty",
            hostBundleID: "com.mitchellh.ghostty",
            cwd: "/Users/user/repo",
            project: "repo",
            sessionID: "sess-1",
            reason: "stop",
            tsMS: base + 60_000,
            lastAnswer: "Now verified at 19 uA."
        )
        store.ingest(event: ev1Update, nowMS: base + 60_000)
        XCTAssertEqual(store.unrespondedCount, 1)
        let updated = try XCTUnwrap(store.turns.first)
        XCTAssertEqual(updated.priorContext, "Fix BLE sleep draw")
        XCTAssertEqual(updated.lastAnswer, "Now verified at 19 uA.")
        XCTAssertEqual(updated.tmuxPane, "%3")

        // Second distinct session (Codex Desktop)
        let ev2 = AgentStopEvent(
            agent: "codex",
            hostApp: "Codex",
            hostBundleID: "com.openai.codex",
            cwd: "/Users/user/hw",
            project: "hw",
            sessionID: "codex-2",
            reason: "stop",
            tsMS: base + 120_000,
            lastAnswer: "PCB DRC clean."
        )
        store.ingest(event: ev2, nowMS: base + 120_000)
        XCTAssertEqual(store.unrespondedCount, 2)
        // Newest turn sorted first
        XCTAssertEqual(store.turns[0].agent, "codex")
        XCTAssertEqual(store.turns[1].agent, "claude")

        // Dismiss & markResponded
        XCTAssertNotNil(store.markResponded(id: updated.id))
        XCTAssertEqual(store.unrespondedCount, 1)

        // 24h expiry prunes ancient untouched turn
        let after25h = base + 120_000 + AgentInboxStore.expiryMS + 3_600_000
        XCTAssertEqual(store.pruneExpired(nowMS: after25h), 1)
        XCTAssertEqual(store.unrespondedCount, 0)
    }

    func testAgentInboxAutoClearRequiresThreeKeysAndExactHostWindow() {
        let store = AgentInboxStore()
        let base: Int64 = 1_765_000_000_000

        store.ingest(
            event: AgentStopEvent(
                agent: "claude",
                hostApp: "Ghostty",
                hostBundleID: "com.mitchellh.ghostty",
                project: "menubarapps",
                sessionID: "s-menu",
                tsMS: base,
                windowTitle: "menubarapps — claude"
            ),
            nowMS: base
        )
        store.ingest(
            event: AgentStopEvent(
                agent: "antigravity",
                hostApp: "Ghostty",
                hostBundleID: "com.mitchellh.ghostty",
                project: "firmware",
                sessionID: "s-fw",
                tsMS: base + 1_000,
                windowTitle: "firmware — agy"
            ),
            nowMS: base + 1_000
        )
        store.ingest(
            event: AgentStopEvent(
                agent: "codex",
                hostApp: "Codex",
                hostBundleID: "com.openai.codex",
                project: "hw",
                sessionID: "s-codex",
                tsMS: base + 2_000
            ),
            nowMS: base + 2_000
        )

        // < 3 keys never clears
        XCTAssertTrue(
            store.autoClearOnUserActivity(
                app: "Ghostty",
                bundleID: "com.mitchellh.ghostty",
                windowTitle: "menubarapps — claude",
                keysTyped: 2,
                nowMS: base + 5_000
            ).isEmpty
        )
        XCTAssertEqual(store.unrespondedCount, 3)

        // ChatGPT bundle must NEVER clear Codex Desktop
        XCTAssertTrue(
            store.autoClearOnUserActivity(
                app: "ChatGPT",
                bundleID: "com.openai.chat",
                windowTitle: "ChatGPT",
                keysTyped: 10,
                nowMS: base + 6_000
            ).isEmpty
        )
        XCTAssertEqual(store.unrespondedCount, 3)

        // Typing >= 3 keys in menubarapps Ghostty clears ONLY menubarapps, leaving firmware & Codex intact
        let clearedGhostty = store.autoClearOnUserActivity(
            app: "Ghostty",
            bundleID: "com.mitchellh.ghostty",
            windowTitle: "⠋ menubarapps — claude",
            keysTyped: 3,
            nowMS: base + 7_000
        )
        XCTAssertEqual(clearedGhostty.map(\.project), ["menubarapps"])
        XCTAssertEqual(store.unrespondedCount, 2)

        // Typing >= 3 keys in Codex Desktop clears Codex
        let clearedCodex = store.autoClearOnUserActivity(
            app: "Codex",
            bundleID: "com.openai.codex",
            windowTitle: "Codex",
            keysTyped: 4,
            nowMS: base + 8_000
        )
        XCTAssertEqual(clearedCodex.map(\.agent), ["codex"])
        XCTAssertEqual(store.unrespondedCount, 1)
        XCTAssertEqual(store.turns.first?.project, "firmware")

        // Privacy check on telemetry payload
        let fields = AgentInboxStore.telemetryFields(action: "reply", turn: store.turns.first, delivery: "tmux", remainingCount: 0)
        let json = TelemetryJSON.encode(fields) ?? ""
        XCTAssertTrue(json.contains("\"agent_inbox\""))
        XCTAssertTrue(json.contains("\"delivery\":\"tmux\""))
    }

    func testAgentInboxNeverBulkWipesMultipleDesktopThreadsOrAmbiguousGhosttyPanes() throws {
        let store = AgentInboxStore()
        let base: Int64 = 1_796_802_000_000

        // 3 separate Codex desktop sessions + 2 Ghostty Antigravity panes BOTH in ~/Downloads!
        let c1 = try XCTUnwrap(store.ingest(event: AgentStopEvent(
            agent: "codex", hostApp: "ChatGPT", hostBundleID: "com.openai.codex",
            sessionID: "c-1", tsMS: base, windowTitle: "ChatGPT", surface: .desktop
        ), nowMS: base))
        let c2 = try XCTUnwrap(store.ingest(event: AgentStopEvent(
            agent: "codex", hostApp: "ChatGPT", hostBundleID: "com.openai.codex",
            sessionID: "c-2", tsMS: base + 1_000, windowTitle: "Thermal Model Notes", surface: .desktop
        ), nowMS: base + 1_000))
        _ = try XCTUnwrap(store.ingest(event: AgentStopEvent(
            agent: "codex", hostApp: "ChatGPT", hostBundleID: "com.openai.codex",
            sessionID: "c-3", tsMS: base + 2_000, windowTitle: "ChatGPT", surface: .desktop
        ), nowMS: base + 2_000))
        let g1 = try XCTUnwrap(store.ingest(event: AgentStopEvent(
            agent: "antigravity", hostApp: "Ghostty", hostBundleID: "com.mitchellh.ghostty",
            cwd: "/Users/user/Downloads", project: "Downloads", sessionID: "g-1",
            tsMS: base + 3_000, tty: "ttys003", windowTitle: "dagy", ghosttyTerminalID: "TERM-A", surface: .cli
        ), nowMS: base + 3_000))
        let g2 = try XCTUnwrap(store.ingest(event: AgentStopEvent(
            agent: "antigravity", hostApp: "Ghostty", hostBundleID: "com.mitchellh.ghostty",
            cwd: "/Users/user/Downloads", project: "Downloads", sessionID: "g-2",
            tsMS: base + 4_000, tty: "ttys012", windowTitle: "dagy", ghosttyTerminalID: "TERM-B", surface: .cli
        ), nowMS: base + 4_000))
        XCTAssertEqual(store.unrespondedCount, 5)

        // Focusing generic ChatGPT/Codex window MUST NOT clear ANY threads (wipe on actual input only!).
        XCTAssertTrue(store.autoClearOnFocus(
            app: "ChatGPT", bundleID: "com.openai.codex", url: nil, windowTitle: "ChatGPT", nowMS: base + 5_000
        ).isEmpty)
        XCTAssertTrue(store.autoClearOnFocus(
            app: "ChatGPT", bundleID: "com.openai.codex", url: nil, windowTitle: "Thermal Model Notes — ChatGPT", nowMS: base + 5_500
        ).isEmpty)
        XCTAssertEqual(store.unrespondedCount, 5)

        // Jumping (↗) to c1 via noteJumped MUST NOT wipe c1 yet (the user might not reply!).
        store.noteJumped(id: c1.id, nowMS: base + 6_000)
        XCTAssertEqual(store.unrespondedCount, 5)

        // Actually typing >= 3 keys in ChatGPT clears ONLY the jumped turn c1 (5 -> 4), NEVER bulk-wiping c2 & c3!
        let clearedJumped = store.autoClearOnUserActivity(
            app: "ChatGPT", bundleID: "com.openai.codex", windowTitle: "ChatGPT", keysTyped: 4, nowMS: base + 6_500
        )
        XCTAssertEqual(clearedJumped.map(\.id), [c1.id])
        XCTAssertEqual(store.unrespondedCount, 4)

        // Typing in a specific titled desktop thread clears ONLY that matching thread c2 (4 -> 3).
        let specificDesktop = store.autoClearOnUserActivity(
            app: "ChatGPT", bundleID: "com.openai.codex", windowTitle: "Thermal Model Notes — ChatGPT", keysTyped: 3, nowMS: base + 7_000
        )
        XCTAssertEqual(specificDesktop.map(\.id), [c2.id])
        XCTAssertEqual(store.unrespondedCount, 3)

        // Now only 1 Codex thread (c3) remains -> typing >= 3 keys in ChatGPT clears that sole remaining thread (3 -> 2).
        let lastDesktop = store.autoClearOnUserActivity(
            app: "ChatGPT", bundleID: "com.openai.codex", windowTitle: "ChatGPT", keysTyped: 3, nowMS: base + 7_500
        )
        XCTAssertEqual(lastDesktop.count, 1)
        XCTAssertEqual(store.unrespondedCount, 2)

        // Typing in Ghostty with ambiguous title "dagy" and no activeGhosttyTerminalID MUST NOT bulk-wipe both panes!
        XCTAssertTrue(store.autoClearOnUserActivity(
            app: "Ghostty", bundleID: "com.mitchellh.ghostty", windowTitle: "dagy", keysTyped: 5, nowMS: base + 8_000
        ).isEmpty)
        XCTAssertEqual(store.unrespondedCount, 2)

        // Typing in Ghostty WITH activeGhosttyTerminalID = "TERM-A" clears ONLY g1, leaving g2 intact (2 -> 1)!
        let exactPane = store.autoClearOnUserActivity(
            app: "Ghostty", bundleID: "com.mitchellh.ghostty", windowTitle: "dagy", keysTyped: 5,
            nowMS: base + 9_000, activeGhosttyTerminalID: "TERM-A"
        )
        XCTAssertEqual(exactPane.map(\.id), [g1.id])
        XCTAssertEqual(store.unrespondedCount, 1)
        XCTAssertEqual(store.turns.first?.id, g2.id)

        // Typing in a DIFFERENT Ghostty pane ("TERM-OTHER") must NOT clear g2 even when g2 is the sole Ghostty turn!
        XCTAssertTrue(store.autoClearOnUserActivity(
            app: "Ghostty", bundleID: "com.mitchellh.ghostty", windowTitle: "dagy", keysTyped: 5,
            nowMS: base + 9_500, activeGhosttyTerminalID: "TERM-OTHER"
        ).isEmpty)
        XCTAssertEqual(store.unrespondedCount, 1)
    }

    func testAgentInboxAutoClearKeyAndFloatingLauncherFiltering() {
        // Plain and Shift-modified text keys count toward auto-clear typing
        XCTAssertTrue(AgentInboxStore.isTypingKeyForAutoClear(keyCode: 8, flags: 0)) // 'c'
        XCTAssertTrue(AgentInboxStore.isTypingKeyForAutoClear(keyCode: 8, flags: LeaderChordEngine.maskShift)) // 'C'
        XCTAssertTrue(AgentInboxStore.isTypingKeyForAutoClear(keyCode: 49, flags: 0)) // Space
        XCTAssertTrue(AgentInboxStore.isTypingKeyForAutoClear(keyCode: 36, flags: 0)) // Return
        XCTAssertTrue(AgentInboxStore.isTypingKeyForAutoClear(keyCode: 51, flags: 0)) // Backspace

        // Function keys (F13 Alfred trigger!), Escape, Tab, arrows, PageUp/PageDown, and Cmd/Ctrl/Opt shortcuts MUST NOT count
        XCTAssertFalse(AgentInboxStore.isTypingKeyForAutoClear(keyCode: 105, flags: 0)) // F13
        XCTAssertFalse(AgentInboxStore.isTypingKeyForAutoClear(keyCode: 53, flags: 0))  // Escape
        XCTAssertFalse(AgentInboxStore.isTypingKeyForAutoClear(keyCode: 48, flags: 0))  // Tab
        XCTAssertFalse(AgentInboxStore.isTypingKeyForAutoClear(keyCode: 125, flags: 0)) // DownArrow
        XCTAssertFalse(AgentInboxStore.isTypingKeyForAutoClear(keyCode: 116, flags: 0)) // PageUp
        XCTAssertFalse(AgentInboxStore.isTypingKeyForAutoClear(keyCode: 8, flags: LeaderChordEngine.maskCommand)) // ⌘C
        XCTAssertFalse(AgentInboxStore.isTypingKeyForAutoClear(keyCode: 48, flags: LeaderChordEngine.maskControl)) // Ctrl+Tab
        XCTAssertFalse(AgentInboxStore.isTypingKeyForAutoClear(keyCode: 49, flags: LeaderChordEngine.maskOption)) // Opt+Space

        // Floating launcher detection
        XCTAssertTrue(AgentInboxStore.isFloatingLauncherApp(name: "Alfred", bundleID: nil))
        XCTAssertTrue(AgentInboxStore.isFloatingLauncherApp(name: "Alfred 5", bundleID: nil))
        XCTAssertTrue(AgentInboxStore.isFloatingLauncherApp(name: nil, bundleID: "com.runningwithcrayons.Alfred"))
        XCTAssertTrue(AgentInboxStore.isFloatingLauncherApp(name: "Spotlight", bundleID: "com.apple.Spotlight"))
        XCTAssertTrue(AgentInboxStore.isFloatingLauncherApp(name: "Raycast", bundleID: "com.raycast.macos"))
        XCTAssertFalse(AgentInboxStore.isFloatingLauncherApp(name: "Ghostty", bundleID: "com.mitchellh.ghostty"))
        XCTAssertFalse(AgentInboxStore.isFloatingLauncherApp(name: "Google Chrome", bundleID: "com.google.Chrome"))
    }

    func testAgentStopEventBackwardCompatibleDecoding() throws {
        // Legacy v1.14 JSON without new optional fields
        let legacy = #"{"agent":"claude","hostApp":"Ghostty","cwd":"/tmp","project":"tmp","sessionID":"s1","reason":"stop","tsMS":1700000000000}"#
        let decoded = try JSONDecoder().decode(AgentStopEvent.self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.agent, "claude")
        XCTAssertNil(decoded.priorContext)
        XCTAssertNil(decoded.lastAnswer)
        XCTAssertNil(decoded.tmuxPane)

        // Enriched v1.15.2 JSON with context, timestamps, tmux & exact Ghostty surface IDs
        let enriched = #"{"agent":"codex","hostApp":"Ghostty","hostBundleID":"com.mitchellh.ghostty","cwd":"/tmp","project":"tmp","sessionID":"s2","reason":"stop","tsMS":1796768325500,"priorContext":"Run tests","lastAnswer":"All green","tmuxPane":"%5","tmuxSocket":"/tmp/tmux,1,0","ghosttyWindowID":"W-1","ghosttyTabID":"T-2","ghosttyTerminalID":"TERM-3","priorContextTsMS":1796768130000,"lastAnswerTsMS":1796768325500}"#
        let decoded2 = try JSONDecoder().decode(AgentStopEvent.self, from: Data(enriched.utf8))
        XCTAssertEqual(decoded2.priorContext, "Run tests")
        XCTAssertEqual(decoded2.lastAnswer, "All green")
        XCTAssertEqual(decoded2.tmuxPane, "%5")
        XCTAssertEqual(decoded2.tmuxSocket, "/tmp/tmux,1,0")
        XCTAssertEqual(decoded2.ghosttyWindowID, "W-1")
        XCTAssertEqual(decoded2.ghosttyTabID, "T-2")
        XCTAssertEqual(decoded2.ghosttyTerminalID, "TERM-3")
        XCTAssertEqual(decoded2.priorContextTsMS, 1_796_768_130_000)
        XCTAssertEqual(decoded2.lastAnswerTsMS, 1_796_768_325_500)

        let store = AgentInboxStore()
        let turn = try XCTUnwrap(store.ingest(event: decoded2, nowMS: 1_796_768_326_000))
        XCTAssertEqual(turn.ghosttyTerminalID, "TERM-3")
        XCTAssertEqual(turn.ghosttyTabID, "T-2")
        XCTAssertEqual(turn.priorContextTsMS, 1_796_768_130_000)
        XCTAssertEqual(turn.lastAnswerTsMS, 1_796_768_325_500)

        // Verify compact local Date & Time formatter (`Dec 8, 2:15 PM` in PST = UTC-8 for 2026-12-08T22:15:30Z)
        let pst = TimeZone(secondsFromGMT: -8 * 3600)!
        XCTAssertEqual(AgentTurn.formattedDateTime(1_796_768_130_000, timeZone: pst), "Dec 8, 2:15 PM")

        // Transient Ghostty stop-hook probe titles must never enter WindowContext logs
        XCTAssertTrue(WindowContext.isTransientProbeTitle("__dyad_probe_33509_54000__"))
        XCTAssertFalse(WindowContext.isTransientProbeTitle("dagy"))
        var probeCtx = WindowContext(state: "active")
        probeCtx.app = "Ghostty"
        probeCtx.title = "__dyad_probe_49879_321000__"
        probeCtx.mainWindowTitle = "__dyad_probe_1_2__"
        let cleaned = probeCtx.normalizedForFilter()
        XCTAssertNil(cleaned.title)
        XCTAssertNil(cleaned.mainWindowTitle)
    }

    // MARK: - AlfredCoach

    func testAlfredCoachDetectsAllFiveBehavioralHabits() {
        let day0: Int64 = 1_765_100_000_000
        let step = AlfredCoach.globalCooldownMS + 60_000 // > 30m between each test case

        // 1. chrome_to_messages_paste
        do {
            let coach = AlfredCoach()
            XCTAssertNil(coach.observeClipboardShortcut(isCopy: true, app: "Google Chrome", bundleID: "com.google.Chrome", nowMS: day0))
            let tip = coach.observeClipboardShortcut(isCopy: false, app: "Messages", bundleID: "com.apple.MobileSMS", nowMS: day0 + 5_000)
            XCTAssertEqual(tip?.ruleID, .chromeToMessagesPaste)
            XCTAssertEqual(tip?.workflow, "text-friends")
        }

        // 2. finder_downloads_grab
        do {
            let coach = AlfredCoach()
            XCTAssertNil(coach.observeContext(app: "Finder", bundleID: "com.apple.finder", url: "file:///Users/user/Downloads/", title: "Downloads", nowMS: day0))
            let tip = coach.observeContext(app: "WeChat", bundleID: "com.tencent.xinWeChat", url: nil, title: "WeChat", nowMS: day0 + 8_000)
            XCTAssertEqual(tip?.ruleID, .finderDownloadsGrab)
            XCTAssertEqual(tip?.workflow, "downloads-actioner")
        }

        // 3. manual_portal_nav — NEVER triggers on plain ⌘Tab back to an already-open portal tab!
        do {
            let coach = AlfredCoach()
            // Switching straight into Chrome on Portal (e.g. ⌘Tab back after agent focus steal) MUST NOT trigger
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: nil, title: "Portal", nowMS: day0))
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://portal.example.com/", title: "Portal", nowMS: day0 + 200))
            // Leaving to Ghostty and ⌘Tabbing straight back to Portal MUST NOT trigger either!
            XCTAssertNil(coach.observeContext(app: "Ghostty", bundleID: "com.mitchellh.ghostty", url: nil, title: "dagy", nowMS: day0 + 5_000))
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://portal.example.com/", title: "Portal", nowMS: day0 + 7_000))

            // Switching from a DIFFERENT host inside Chrome (e.g. google.com -> mercury) DOES trigger!
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.google.com/", title: "Google", nowMS: day0 + 10_000))
            let tip = coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://app.mercury.com/dashboard", title: "Mercury", nowMS: day0 + 14_000)
            XCTAssertEqual(tip?.ruleID, .manualPortalNav)
            XCTAssertEqual(tip?.workflow, "portal-jumper")
            XCTAssertEqual(tip?.title, "Jump straight to Mercury with ⌘⇧9")
            // Staying on same host does not re-fire even after cooldown
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://app.mercury.com/cards", title: "Cards", nowMS: day0 + 14_000 + step))
        }

        // 3b. manual_portal_nav via explicit browser nav shortcut (⌘⇧A / ⌘L / ⌘T) after switching to Chrome
        do {
            let coach = AlfredCoach()
            XCTAssertNil(coach.observeContext(app: "Ghostty", bundleID: "com.mitchellh.ghostty", url: nil, title: "dagy", nowMS: day0))
            // Switch to Chrome, press ⌘⇧A (tab search) or ⌘L (omnibox), then land on Portal -> SHOULD trigger!
            coach.observeBrowserNavShortcut(app: "Google Chrome", bundleID: "com.google.Chrome", nowMS: day0 + 2_000)
            let tip = coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://portal.example.com/", title: "Portal", nowMS: day0 + 4_500)
            XCTAssertEqual(tip?.ruleID, .manualPortalNav)
            XCTAssertEqual(tip?.title, "Jump straight to Portal with ⌘⇧8")
        }

        // 3c. Clicking a Focus HUD / Agent Inbox jump button suppresses bogus coach toasts during the app switch
        do {
            let coach = AlfredCoach()
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://jstris.jezevec10.com/", title: "Jstris", nowMS: day0))
            coach.observeProgrammaticJump(nowMS: day0 + 5_000)
            // Transient Chrome fallback URL arriving 30ms after HUD pill click MUST NOT pop up a teaching toast!
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://app.mercury.com/login", title: nil, nowMS: day0 + 5_030))
        }

        // 3d. Switching to Chrome via ⌘⇧G / ⌘Tab when Mail is the front Chrome window MUST NOT fire
        // even if a secondary Chrome window URL is sampled briefly during activation settle!
        do {
            let coach = AlfredCoach()
            XCTAssertNil(coach.observeContext(app: "Ghostty", bundleID: "com.mitchellh.ghostty", url: nil, title: "dagy", nowMS: day0))
            // Chrome activates, secondary window URL arrives at +166ms, front Mail window settles at +602ms
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: nil, title: "Chrome", nowMS: day0 + 1_000))
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "http://127.0.0.1:62861/ray-mosaic.html", title: "Preview", nowMS: day0 + 1_166))
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://mail.google.com/mail/u/1/#inbox", title: "Inbox", nowMS: day0 + 1_602))
            // Genuine later tab switch inside Chrome (>1.5s after entering) STILL triggers normally!
            let tip = coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://portal.example.com/", title: "Portal", nowMS: day0 + 5_000)
            XCTAssertEqual(tip?.ruleID, .manualPortalNav)
            XCTAssertEqual(tip?.title, "Jump straight to Portal with ⌘⇧8")
        }

        // 3e. In-browser Ctrl+Tab / Ctrl+~ / Cmd+~ cycling onto Ops suppresses the toast,
        // while clicking onto Ops inside Chrome (even shortly after a cycle) still fires!
        do {
            let coach = AlfredCoach()
            // Already settled in Chrome on Google
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.google.com/", title: "Google", nowMS: day0))
            // Cycle with Ctrl+Tab / Ctrl+~ onto Ops -> suppressed!
            coach.observeBrowserCycleShortcut(app: "Google Chrome", bundleID: "com.google.Chrome", nowMS: day0 + 5_000)
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://ops.example.com/", title: "Ops", nowMS: day0 + 5_400))
            // Cycle back to Google, then cycle to Ops again even after a stale ⌘L -> still suppressed!
            coach.observeBrowserNavShortcut(app: "Google Chrome", bundleID: "com.google.Chrome", nowMS: day0 + 9_000)
            coach.observeBrowserCycleShortcut(app: "Google Chrome", bundleID: "com.google.Chrome", nowMS: day0 + 10_000)
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.google.com/", title: "Google", nowMS: day0 + 10_200))
            coach.observeBrowserCycleShortcut(app: "Google Chrome", bundleID: "com.google.Chrome", nowMS: day0 + 11_000)
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://ops.example.com/", title: "Ops", nowMS: day0 + 12_800))

            // Cycle to Google, then 500ms later CLICK onto Ops -> click clears cycle suppression & fires!
            coach.observeBrowserCycleShortcut(app: "Google Chrome", bundleID: "com.google.Chrome", nowMS: day0 + 20_000)
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.google.com/", title: "Google", nowMS: day0 + 20_100))
            coach.observeBrowserClick(app: "Google Chrome", bundleID: "com.google.Chrome", nowMS: day0 + 20_500)
            let clickTip = coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://ops.example.com/", title: "Ops", nowMS: day0 + 20_650)
            XCTAssertEqual(clickTip?.ruleID, .manualPortalNav)
            XCTAssertEqual(clickTip?.title, "Jump straight to Ops with ⌘⇧7")

            // Cycle to Google, then >3s later switch to Ops without cycling -> fires!
            coach.observeBrowserCycleShortcut(app: "Google Chrome", bundleID: "com.google.Chrome", nowMS: day0 + 30_000)
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.google.com/", title: "Google", nowMS: day0 + 30_100))
            let laterTip = coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://ops.example.com/", title: "Ops", nowMS: day0 + 34_000)
            XCTAssertEqual(laterTip?.ruleID, .manualPortalNav)
            XCTAssertEqual(laterTip?.title, "Jump straight to Ops with ⌘⇧7")

            // Cycle to Google, then immediately use ⌘L/⌘⇧A nav shortcut -> clears cycle suppression & fires!
            coach.observeBrowserCycleShortcut(app: "Google Chrome", bundleID: "com.google.Chrome", nowMS: day0 + 40_000)
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.google.com/", title: "Google", nowMS: day0 + 40_100))
            coach.observeBrowserNavShortcut(app: "Google Chrome", bundleID: "com.google.Chrome", nowMS: day0 + 40_500)
            let navTip = coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://ops.example.com/", title: "Ops", nowMS: day0 + 40_900)
            XCTAssertEqual(navTip?.ruleID, .manualPortalNav)
            XCTAssertEqual(navTip?.title, "Jump straight to Ops with ⌘⇧7")
        }

        // 4. manual_translate_hop
        do {
            let coach = AlfredCoach()
            XCTAssertNil(coach.observeClipboardShortcut(isCopy: true, app: "WeChat", bundleID: "com.tencent.xinWeChat", nowMS: day0))
            let tip = coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://translate.google.com/?sl=auto&tl=en", title: "Google Translate", nowMS: day0 + 9_000)
            XCTAssertEqual(tip?.ruleID, .manualTranslateHop)
            XCTAssertEqual(tip?.workflow, "quick-translate")
        }

        // 5. calendar_messages_pingpong
        do {
            let coach = AlfredCoach()
            XCTAssertNil(coach.observeContext(app: "Messages", bundleID: "com.apple.MobileSMS", url: nil, title: "Alex", nowMS: day0))
            XCTAssertNil(coach.observeContext(app: "Calendar", bundleID: "com.apple.iCal", url: nil, title: "December 2026", nowMS: day0 + 10_000))
            let tip = coach.observeContext(app: "Messages", bundleID: "com.apple.MobileSMS", url: nil, title: "Alex", nowMS: day0 + 20_000)
            XCTAssertEqual(tip?.ruleID, .calendarMessagesPingpong)
            XCTAssertEqual(tip?.workflow, "calendar-avail")
        }
    }

    func testAlfredCoachThrottlingRecentUseAdoptionSilenceAndMute() {
        let coach = AlfredCoach()
        let base: Int64 = 1_765_100_000_000

        // Recent workflow use within 30s suppresses matching rule (including Alfred 'g' grace for portals)
        coach.observeWorkflowUse(workflow: "portal-jumper", nowMS: base)
        XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.google.com/", title: "Google", nowMS: base + 10_000))
        XCTAssertNil(
            coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://github.com/org/repo", title: "GitHub", nowMS: base + 15_000)
        )

        // Active Focus Alert / snooze suppression blocks tip
        XCTAssertNil(
            coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://portal.example.com/", title: "Portal", nowMS: base + 40_000, focusAlertSuppressed: true)
        )

        // First allowed portal tip fires (in-Chrome navigation from portal -> ops)
        let tip1 = coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://ops.example.com/", title: "Ops", nowMS: base + 45_000)
        XCTAssertEqual(tip1?.ruleID, .manualPortalNav)
        XCTAssertEqual(tip1?.title, "Jump straight to Ops with ⌘⇧7")

        // No global cooldown: a different rule fires immediately after
        XCTAssertNil(coach.observeClipboardShortcut(isCopy: true, app: "Google Chrome", bundleID: "com.google.Chrome", nowMS: base + 60_000))
        let clipTip = coach.observeClipboardShortcut(isCopy: false, app: "Messages", bundleID: "com.apple.MobileSMS", nowMS: base + 65_000)
        XCTAssertEqual(clipTip?.ruleID, .chromeToMessagesPaste)

        // Uncapped per-day and no cooldown: 2nd, 3rd, and 4th portal tips on the same day all fire!
        XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.google.com/", title: "Google", nowMS: base + 70_000))
        let tip2 = coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://dashboard.stripe.com/", title: "Stripe", nowMS: base + 75_000)
        XCTAssertEqual(tip2?.ruleID, .manualPortalNav)
        XCTAssertEqual(tip2?.title, "Jump straight with Alfred 'g'")

        let tip3 = coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://mail.google.com/mail/u/0/", title: "Gmail", nowMS: base + 80_000)
        XCTAssertEqual(tip3?.ruleID, .manualPortalNav)
        XCTAssertEqual(tip3?.title, "Jump straight to Mail with ⌘⇧6")

        let tip4 = coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://portal.example.com/", title: "Portal", nowMS: base + 85_000)
        XCTAssertEqual(tip4?.ruleID, .manualPortalNav)
        XCTAssertEqual(tip4?.title, "Jump straight to Portal with ⌘⇧8")

        // Per-portal adoption isolation: adopting Mail (⌘⇧6) 3x silences Mail only, NOT Portal!
        let tPortal = base + 120_000
        let mailKey = AlfredCoach.portalAdoptionKey(forURL: "https://mail.google.com/mail/u/0/#inbox")
        let portalKey = AlfredCoach.portalAdoptionKey(forURL: "https://portal.example.com/")
        XCTAssertEqual(mailKey, "portal:mail.google.com")
        XCTAssertEqual(portalKey, "portal:portal.example.com")
        coach.observeWorkflowUse(workflow: mailKey, nowMS: tPortal)
        coach.observeWorkflowUse(workflow: mailKey, nowMS: tPortal + 60_000)
        coach.observeWorkflowUse(workflow: mailKey, nowMS: tPortal + 120_000)
        XCTAssertTrue(coach.isAutoSilenced(workflow: mailKey, nowMS: tPortal + 180_000))
        XCTAssertFalse(coach.isAutoSilenced(workflow: portalKey, nowMS: tPortal + 180_000))

        // Mail is now silenced, while Portal still coaches!
        XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.google.com/", title: "Google", nowMS: tPortal + 180_000))
        XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://mail.google.com/mail/u/0/", title: "Gmail", nowMS: tPortal + 185_000))
        let portalStillCoaches = coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://portal.example.com/", title: "Portal", nowMS: tPortal + 190_000)
        XCTAssertEqual(portalStillCoaches?.title, "Jump straight to Portal with ⌘⇧8")

        // Using Alfred 'g' ("portal-jumper") 3x silences generic portals (Stripe), NOT direct-hotkey Portal!
        coach.observeWorkflowUse(workflow: "portal-jumper", nowMS: tPortal + 200_000)
        coach.observeWorkflowUse(workflow: "portal-jumper", nowMS: tPortal + 210_000)
        // Already had 1 use at `base`, so total is now 3 -> portal-jumper auto-silenced
        XCTAssertTrue(coach.isAutoSilenced(workflow: "portal-jumper", nowMS: tPortal + 260_000))
        XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://dashboard.stripe.com/", title: "Stripe", nowMS: tPortal + 260_000))
        let portalAfterAlfredG = coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://portal.example.com/", title: "Portal", nowMS: tPortal + 265_000)
        XCTAssertEqual(portalAfterAlfredG?.title, "Jump straight to Portal with ⌘⇧8")

        // Adopting Portal (⌘⇧8) 3x silences Portal for 14d
        coach.observeWorkflowUse(workflow: portalKey, nowMS: tPortal + 300_000)
        coach.observeWorkflowUse(workflow: portalKey, nowMS: tPortal + 310_000)
        coach.observeWorkflowUse(workflow: portalKey, nowMS: tPortal + 320_000)
        XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.google.com/", title: "Google", nowMS: tPortal + 370_000))
        XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://portal.example.com/", title: "Portal", nowMS: tPortal + 375_000))

        // Auto-silence for 14 days once >= 3 uses in rolling 7-day window (non-portal workflow)
        let tUse = tPortal + 400_000
        coach.observeWorkflowUse(workflow: "text-friends", nowMS: tUse)
        coach.observeWorkflowUse(workflow: "text-friends", nowMS: tUse + 60_000)
        XCTAssertFalse(coach.isAutoSilenced(workflow: "text-friends", nowMS: tUse + 120_000))
        coach.observeWorkflowUse(workflow: "text-friends", nowMS: tUse + 120_000)
        XCTAssertTrue(coach.isAutoSilenced(workflow: "text-friends", nowMS: tUse + 180_000))
        // Even 10 days later still silenced
        let tenDaysLater = tUse + 10 * 24 * 60 * 60 * 1000
        XCTAssertNil(coach.observeClipboardShortcut(isCopy: true, app: "Google Chrome", bundleID: "com.google.Chrome", nowMS: tenDaysLater))
        XCTAssertNil(coach.observeClipboardShortcut(isCopy: false, app: "Messages", bundleID: "com.apple.MobileSMS", nowMS: tenDaysLater + 3_000))
        // After 14 days + 1 min, silence expires
        let fifteenDaysLater = tUse + 15 * 24 * 60 * 60 * 1000
        XCTAssertFalse(coach.isAutoSilenced(workflow: "text-friends", nowMS: fifteenDaysLater))

        // Permanent mute
        coach.mute(.finderDownloadsGrab)
        XCTAssertNil(coach.observeContext(app: "Finder", bundleID: "com.apple.finder", url: "file:///Users/user/Downloads/", title: "Downloads", nowMS: fifteenDaysLater))
        XCTAssertNil(coach.observeContext(app: "Messages", bundleID: "com.apple.MobileSMS", url: nil, title: "Alex", nowMS: fifteenDaysLater + 4_000))
    }

    func testFocusAlertCooldownDoesNotCountAsSnoozeForCoachSuppression() {
        let eval = FocusAlertEvaluator()
        let base: Int64 = 1_765_100_000_000
        // Routine thrashing dismissal puts evaluator in 10-min cooldown, NOT snoozed
        eval.dismiss(kind: .thrashing, nowMS: base)
        XCTAssertTrue(eval.isInCooldown(nowMS: base + 60_000))
        XCTAssertFalse(eval.isSnoozed(nowMS: base + 60_000))

        // Explicit 15-min snooze sets isSnoozed == true
        eval.snooze(minutes: 15, nowMS: base + 120_000)
        XCTAssertTrue(eval.isSnoozed(nowMS: base + 180_000))
        XCTAssertFalse(eval.isSnoozed(nowMS: base + 120_000 + 16 * 60 * 1000))
    }

    // MARK: - GoogleTranslateParser

    func testGoogleTranslateParserMultiSegmentAndFlip() throws {
        let json = """
        [
          [
            ["Hello world! ", "你好世界！", null, null, 10],
            ["How are you?", "你好吗？", null, null, 10]
          ],
          null,
          "zh-CN",
          null, null, null, 1.0
        ]
        """
        let parsed = try XCTUnwrap(GoogleTranslateParser.parse(data: Data(json.utf8), sourceText: "你好世界！你好吗？", targetLanguage: "en"))
        XCTAssertEqual(parsed.translatedText, "Hello world! How are you?")
        XCTAssertEqual(parsed.detectedLanguage, "zh-CN")
        XCTAssertEqual(parsed.languageBadge, "ZH → EN")
        XCTAssertEqual(GoogleTranslateParser.alternateTarget(currentTarget: "en"), "zh-CN")
        XCTAssertEqual(GoogleTranslateParser.alternateTarget(currentTarget: "zh-CN"), "en")

        XCTAssertNil(GoogleTranslateParser.parse(data: Data("{}".utf8), sourceText: "abc"))
        XCTAssertNil(GoogleTranslateParser.buildURL(text: "   "))
        let url = try XCTUnwrap(GoogleTranslateParser.buildURL(text: "测试", source: "auto", target: "en"))
        XCTAssertTrue(url.absoluteString.contains("translate.googleapis.com/translate_a/single"))
        XCTAssertTrue(url.absoluteString.contains("client=gtx"))
    }

    // MARK: - LeaderChordEngine

    func testLeaderChordEngineNonEditableSingleBackslashAndTimeouts() {
        let engine = LeaderChordEngine(enabled: true)
        let readingCtx = LeaderInputContext(focusedRole: "AXStaticText", bundleID: "com.google.Chrome", hasSelectedText: false)
        let t0: Int64 = 10_000

        // Single `\r` fires immediately with 0 backspaces
        XCTAssertEqual(engine.handleKeyDown(keyCode: LeaderChordEngine.keyBackslash, flags: 0, nowMS: t0, context: readingCtx), .none)
        XCTAssertEqual(engine.handleKeyDown(keyCode: LeaderChordEngine.keyR, flags: 0, nowMS: t0 + 180, context: readingCtx), .fire(command: .translate, eraseBackspaces: 0))

        // `\?` (Shift + /) fires cheatSheet
        XCTAssertEqual(engine.handleKeyDown(keyCode: LeaderChordEngine.keyBackslash, flags: 0, nowMS: t0 + 1000, context: readingCtx), .none)
        XCTAssertEqual(
            engine.handleKeyDown(keyCode: LeaderChordEngine.keySlash, flags: LeaderChordEngine.maskShift, nowMS: t0 + 1200, context: readingCtx),
            .fire(command: .cheatSheet, eraseBackspaces: 0)
        )

        // All remaining single-letter bindings (actions + direct portal shortcuts)
        let pairs: [(Int64, LeaderCommand)] = [
            (LeaderChordEngine.keyA, .agentInbox),
            (LeaderChordEngine.keyT, .alfredText),
            (LeaderChordEngine.keyG, .alfredPortal),
            (LeaderChordEngine.keyF, .alfredFiles),
            (LeaderChordEngine.keyU, .alfredTimestamp),
            (LeaderChordEngine.keyV, .alfredAvailability),
            (LeaderChordEngine.keyM, .portalGmail),
            (LeaderChordEngine.keyW, .portalWorkMail),
            (LeaderChordEngine.keyL, .portalLinear),
            (LeaderChordEngine.keyB, .portalMercury),
            (LeaderChordEngine.keyH, .portalGitHub),
            (LeaderChordEngine.keyS, .portalStripe),
            (LeaderChordEngine.keyD, .portalDrive),
        ]
        for (i, pair) in pairs.enumerated() {
            let ts = t0 + Int64(2000 + i * 1000)
            XCTAssertEqual(engine.handleKeyDown(keyCode: LeaderChordEngine.keyBackslash, flags: 0, nowMS: ts, context: readingCtx), .none)
            XCTAssertEqual(engine.handleKeyDown(keyCode: pair.0, flags: 0, nowMS: ts + 100, context: readingCtx), .fire(command: pair.1, eraseBackspaces: 0))
        }
        XCTAssertEqual(LeaderCommand.portalLinear.portalTarget?.matchSubstring, "linear.app")
        XCTAssertEqual(LeaderCommand.portalGitHub.portalTarget?.matchSubstring, "github.com")

        // Timeout > 450ms does not fire
        XCTAssertEqual(engine.handleKeyDown(keyCode: LeaderChordEngine.keyBackslash, flags: 0, nowMS: t0 + 20_000, context: readingCtx), .none)
        XCTAssertEqual(engine.handleKeyDown(keyCode: LeaderChordEngine.keyG, flags: 0, nowMS: t0 + 20_500, context: readingCtx), .none)

        // Pipe (`Shift + \`) never arms
        XCTAssertEqual(engine.handleKeyDown(keyCode: LeaderChordEngine.keyBackslash, flags: LeaderChordEngine.maskShift, nowMS: t0 + 30_000, context: readingCtx), .none)
        XCTAssertEqual(engine.handleKeyDown(keyCode: LeaderChordEngine.keyR, flags: 0, nowMS: t0 + 30_100, context: readingCtx), .none)
    }

    func testLeaderChordEngineEditableAndTerminalCollisionSafety() {
        let engine = LeaderChordEngine(enabled: true)
        let ghosttyCtx = LeaderInputContext(focusedRole: "AXTextArea", bundleID: "com.mitchellh.ghostty", hasSelectedText: false)
        let textFieldCtx = LeaderInputContext(focusedRole: "AXTextField", bundleID: "com.apple.MobileSMS", hasSelectedText: false)
        let selectedInFieldCtx = LeaderInputContext(focusedRole: "AXTextArea", bundleID: "com.apple.Notes", hasSelectedText: true)
        let t0: Int64 = 50_000

        // Single `\t`, `\u`, `\r` inside terminal/editable field pass through untouched!
        for code in [LeaderChordEngine.keyT, LeaderChordEngine.keyU, LeaderChordEngine.keyR] {
            XCTAssertEqual(engine.handleKeyDown(keyCode: LeaderChordEngine.keyBackslash, flags: 0, nowMS: t0, context: ghosttyCtx), .none)
            XCTAssertEqual(engine.handleKeyDown(keyCode: code, flags: 0, nowMS: t0 + 120, context: ghosttyCtx), .none)
        }

        // Double `\\` IMMEDIATELY disarms so Alfred `\\t`, `\\g`, `\\l`, `\\w`, `\\ts`, `\\ms` snippets pass through untouched!
        let readingCtx = LeaderInputContext(focusedRole: "AXStaticText", bundleID: "com.google.Chrome", hasSelectedText: false)
        for ctx in [readingCtx, textFieldCtx, ghosttyCtx] {
            for (offset, code) in [
                LeaderChordEngine.keyT, LeaderChordEngine.keyG, LeaderChordEngine.keyR,
                LeaderChordEngine.keyA, LeaderChordEngine.keyL, LeaderChordEngine.keyW,
                LeaderChordEngine.keyP, LeaderChordEngine.keyC,
            ].enumerated() {
                let ts = t0 + Int64(1000 + offset * 1500)
                XCTAssertEqual(engine.handleKeyDown(keyCode: LeaderChordEngine.keyBackslash, flags: 0, nowMS: ts, context: ctx), .none)
                XCTAssertEqual(engine.handleKeyDown(keyCode: LeaderChordEngine.keyBackslash, flags: 0, nowMS: ts + 120, context: ctx), .none)
                XCTAssertEqual(engine.handleKeyDown(keyCode: code, flags: 0, nowMS: ts + 240, context: ctx), .none)
            }
        }

        // Non-empty selection allows single `\r` for translation even in editable area!
        XCTAssertEqual(engine.handleKeyDown(keyCode: LeaderChordEngine.keyBackslash, flags: 0, nowMS: t0 + 15_000, context: selectedInFieldCtx), .none)
        XCTAssertEqual(
            engine.handleKeyDown(keyCode: LeaderChordEngine.keyR, flags: 0, nowMS: t0 + 15_150, context: selectedInFieldCtx),
            .fire(command: .translate, eraseBackspaces: 0)
        )
        // Other letters still blocked on single `\` even with selection
        XCTAssertEqual(engine.handleKeyDown(keyCode: LeaderChordEngine.keyBackslash, flags: 0, nowMS: t0 + 16_000, context: selectedInFieldCtx), .none)
        XCTAssertEqual(engine.handleKeyDown(keyCode: LeaderChordEngine.keyT, flags: 0, nowMS: t0 + 16_150, context: selectedInFieldCtx), .none)

        // Disabled engine never fires
        engine.enabled = false
        let nonEdit = LeaderInputContext(focusedRole: nil, bundleID: "com.apple.Preview", hasSelectedText: false)
        XCTAssertEqual(engine.handleKeyDown(keyCode: LeaderChordEngine.keyBackslash, flags: 0, nowMS: t0 + 17_000, context: nonEdit), .none)
        XCTAssertEqual(engine.handleKeyDown(keyCode: LeaderChordEngine.keyR, flags: 0, nowMS: t0 + 17_100, context: nonEdit), .none)
    }

    // MARK: - MarkdownCompactRenderer (v1.15.1)

    func testMarkdownCompactRendererHeadingsStylesCodeListsLinksAndBlockquotes() throws {
        let md = """
        # Top Heading
        ## Sub Heading
        Normal line with **bold text**, *italic text*, `inline_code`, snake_case_var, and [Open Docs](https://example.com/docs).
        - First bullet item
        1. First numbered item
        > Quoted callout line
        ```swift
        let answer = 42
        ```
        """
        let rendered = MarkdownCompactRenderer.render(md)
        let plain = rendered.string

        // Syntax delimiters stripped cleanly; content preserved
        XCTAssertTrue(plain.contains("Top Heading"))
        XCTAssertTrue(plain.contains("Sub Heading"))
        XCTAssertTrue(plain.contains("bold text"))
        XCTAssertTrue(plain.contains("italic text"))
        XCTAssertTrue(plain.contains("inline_code"))
        XCTAssertTrue(plain.contains("snake_case_var"))
        XCTAssertTrue(plain.contains("Open Docs"))
        XCTAssertTrue(plain.contains("• First bullet item"))
        XCTAssertTrue(plain.contains("1. First numbered item"))
        XCTAssertTrue(plain.contains("▎ Quoted callout line"))
        XCTAssertTrue(plain.contains("let answer = 42"))
        XCTAssertFalse(plain.contains("**bold text**"))
        XCTAssertFalse(plain.contains("```swift"))

        let ns = plain as NSString
        // Heading size & tight spacing
        let h1Attrs = rendered.attributes(at: ns.range(of: "Top Heading").location, effectiveRange: nil)
        let h1Font = try XCTUnwrap(h1Attrs[.font] as? NSFont)
        XCTAssertGreaterThan(h1Font.pointSize, MarkdownCompactRenderer.baseFontSize)

        // Bold trait
        let boldAttrs = rendered.attributes(at: ns.range(of: "bold text").location, effectiveRange: nil)
        let boldFont = try XCTUnwrap(boldAttrs[.font] as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: boldFont).contains(.boldFontMask))

        // Italic trait (and snake_case_var must NOT become italic!)
        let italicAttrs = rendered.attributes(at: ns.range(of: "italic text").location, effectiveRange: nil)
        let italicFont = try XCTUnwrap(italicAttrs[.font] as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: italicFont).contains(.italicFontMask))

        let snakeAttrs = rendered.attributes(at: ns.range(of: "snake_case_var").location, effectiveRange: nil)
        let snakeFont = try XCTUnwrap(snakeAttrs[.font] as? NSFont)
        XCTAssertFalse(NSFontManager.shared.traits(of: snakeFont).contains(.italicFontMask))

        // Inline code gets monospace + background tint
        let codeAttrs = rendered.attributes(at: ns.range(of: "inline_code").location, effectiveRange: nil)
        let codeFont = try XCTUnwrap(codeAttrs[.font] as? NSFont)
        XCTAssertTrue(codeFont.isFixedPitch)
        XCTAssertNotNil(codeAttrs[.backgroundColor])

        // Fenced code block gets compact monospace + background
        let blockAttrs = rendered.attributes(at: ns.range(of: "let answer = 42").location, effectiveRange: nil)
        let blockFont = try XCTUnwrap(blockAttrs[.font] as? NSFont)
        XCTAssertTrue(blockFont.isFixedPitch)
        XCTAssertLessThanOrEqual(blockFont.pointSize, 11.0)
        XCTAssertNotNil(blockAttrs[.backgroundColor])

        // Link URL attribute
        let linkAttrs = rendered.attributes(at: ns.range(of: "Open Docs").location, effectiveRange: nil)
        XCTAssertEqual(linkAttrs[.link] as? URL, URL(string: "https://example.com/docs"))

        // Bullet hanging indent
        let bulletPara = try XCTUnwrap(rendered.attributes(at: ns.range(of: "First bullet item").location, effectiveRange: nil)[.paragraphStyle] as? NSParagraphStyle)
        XCTAssertGreaterThan(bulletPara.headIndent, bulletPara.firstLineHeadIndent)

        // Raw mode preserves original markdown literally
        let raw = MarkdownCompactRenderer.renderRaw(md)
        XCTAssertEqual(raw.string, md)
    }

    // MARK: - All-Client Agent Inbox Coverage (v1.15.1)

    func testAgentInboxCoversAllThreeEcosystemsDesktopWebCLIAndDeduplicates() throws {
        let store = AgentInboxStore()
        let t0: Int64 = 1_765_200_000_000

        // 1. Desktop notifications across OpenAI (ChatGPT & Codex), Anthropic (Claude), Google (Antigravity)
        let chatgptEv = try XCTUnwrap(AgentInboxStore.eventFromNotification(
            appName: "ChatGPT",
            bundleID: "com.openai.codex", // Note: the user's ChatGPT.app shares com.openai.codex!
            description: "ChatGPT, Thermal simulation finished.",
            nowMS: t0
        ))
        let chatgptTurn = try XCTUnwrap(store.ingest(event: chatgptEv, nowMS: t0))
        XCTAssertEqual(chatgptTurn.surface, .desktop)
        XCTAssertEqual(chatgptTurn.sourceBadge, "ChatGPT")
        XCTAssertEqual(chatgptTurn.deliveryLabel, "ChatGPT app")
        XCTAssertEqual(chatgptTurn.lastAnswer, "Thermal simulation finished.")

        let claudeDesktopEv = try XCTUnwrap(AgentInboxStore.eventFromNotification(
            appName: "Claude",
            bundleID: "com.anthropic.claudefordesktop",
            description: "Claude, Draft ready for review.",
            nowMS: t0 + 1_000
        ))
        let claudeDesktopTurn = try XCTUnwrap(store.ingest(event: claudeDesktopEv, nowMS: t0 + 1_000))
        XCTAssertEqual(claudeDesktopTurn.surface, .desktop)
        XCTAssertEqual(claudeDesktopTurn.sourceBadge, "Claude App")
        XCTAssertEqual(claudeDesktopTurn.deliveryLabel, "Claude app")

        let geminiWebEv = try XCTUnwrap(AgentInboxStore.eventFromNotification(
            appName: "Google Chrome",
            bundleID: "com.google.Chrome",
            description: "Google Chrome, gemini.google.com — Deep Research report complete",
            nowMS: t0 + 2_000
        ))
        let geminiTurn = try XCTUnwrap(store.ingest(event: geminiWebEv, nowMS: t0 + 2_000))
        XCTAssertEqual(geminiTurn.surface, .web)
        XCTAssertEqual(geminiTurn.sourceBadge, "Gemini")
        XCTAssertEqual(geminiTurn.sourceURL, "https://gemini.google.com/")

        // Unrelated app notification must NOT enter Agent Inbox
        XCTAssertNil(AgentInboxStore.eventFromNotification(
            appName: "Calendar",
            bundleID: "com.apple.iCal",
            description: "Calendar, Standup in 10 minutes",
            nowMS: t0 + 3_000
        ))
        XCTAssertEqual(store.unrespondedCount, 3)

        // 2. Cross-surface 15s deduplication: Claude CLI stop-hook arriving 5s after Claude Desktop banner replaces/dedupes!
        let claudeCLIEv = AgentStopEvent(
            agent: "claude",
            hostApp: "Ghostty",
            hostBundleID: "com.mitchellh.ghostty",
            cwd: "/Users/user/repo",
            project: "repo",
            sessionID: "cli-1",
            tsMS: t0 + 6_000,
            priorContext: "Run tests",
            lastAnswer: "All green!",
            surface: .cli
        )
        let cliTurn = try XCTUnwrap(store.ingest(event: claudeCLIEv, nowMS: t0 + 6_000))
        XCTAssertEqual(cliTurn.sourceBadge, "Claude Code")
        XCTAssertEqual(cliTurn.deliveryLabel, "Ghostty window")
        XCTAssertEqual(store.unrespondedCount, 3) // Deduped against Claude desktop banner within 15s!

        // Duplicate macOS notification 4s AFTER CLI stop-hook must NOT double-count either!
        let dupBanner = try XCTUnwrap(AgentInboxStore.eventFromNotification(
            appName: "Claude",
            bundleID: "com.anthropic.claudefordesktop",
            description: "Claude, All green!",
            nowMS: t0 + 10_000
        ))
        _ = store.ingest(event: dupBanner, nowMS: t0 + 10_000)
        XCTAssertEqual(store.unrespondedCount, 3)

        // 3. Never clear on mere focus (the user may peek without responding); ONLY clear on actual typing (>= 3 keys)!
        XCTAssertTrue(store.autoClearOnFocus(app: "Codex", bundleID: "com.openai.codex", url: nil, windowTitle: "Codex", nowMS: t0 + 20_000).isEmpty)
        XCTAssertTrue(store.autoClearOnFocus(app: "ChatGPT", bundleID: "com.openai.codex", url: nil, windowTitle: "ChatGPT", nowMS: t0 + 20_500).isEmpty)
        XCTAssertTrue(store.autoClearOnFocus(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://gemini.google.com/app", windowTitle: "Gemini", nowMS: t0 + 21_000).isEmpty)
        XCTAssertTrue(store.autoClearOnFocus(app: "Ghostty", bundleID: "com.mitchellh.ghostty", url: nil, windowTitle: "repo — claude", nowMS: t0 + 21_500).isEmpty)
        XCTAssertEqual(store.unrespondedCount, 3)

        // Typing in Codex.app (sharing com.openai.codex!) must NOT clear ChatGPT.app!
        XCTAssertTrue(store.autoClearOnUserActivity(app: "Codex", bundleID: "com.openai.codex", windowTitle: "Codex", keysTyped: 5, nowMS: t0 + 22_000).isEmpty)
        XCTAssertEqual(store.unrespondedCount, 3)

        // Typing >= 3 keys in ChatGPT.app clears ChatGPT turn
        let clearedChatGPT = store.autoClearOnUserActivity(app: "ChatGPT", bundleID: "com.openai.codex", windowTitle: "ChatGPT", keysTyped: 3, nowMS: t0 + 23_000)
        XCTAssertEqual(clearedChatGPT.map(\.sourceBadge), ["ChatGPT"])
        XCTAssertEqual(store.unrespondedCount, 2)

        // Typing >= 3 keys in Chrome on gemini.google.com clears Gemini Web turn
        let clearedGemini = store.autoClearOnUserActivity(app: "Google Chrome", bundleID: "com.google.Chrome", windowTitle: "Gemini", keysTyped: 3, nowMS: t0 + 24_000, url: "https://gemini.google.com/app")
        XCTAssertEqual(clearedGemini.map(\.sourceBadge), ["Gemini"])
        XCTAssertEqual(store.unrespondedCount, 1)

        // Typing >= 3 keys in Ghostty on matching repo clears CLI turn
        let clearedCLI = store.autoClearOnUserActivity(app: "Ghostty", bundleID: "com.mitchellh.ghostty", windowTitle: "repo — claude", keysTyped: 3, nowMS: t0 + 25_000)
        XCTAssertEqual(clearedCLI.map(\.sourceBadge), ["Claude Code"])
        XCTAssertEqual(store.unrespondedCount, 0)
    }

    func testNotificationBannerSignalGateAndDistinctDesktopThreads() throws {
        var gate = NotificationBannerSignalGate()
        let t0: Int64 = 1_797_338_436_000

        // Baseline / disappeared banners never signal
        XCTAssertFalse(gate.shouldSignal(event: "already_visible", fingerprint: "fp-fill", nowMS: t0))
        XCTAssertFalse(gate.shouldSignal(event: "disappeared", fingerprint: "fp-fill", nowMS: t0 + 1_000))

        // First appearance fires; rapid 2s animation replacement with identical text is deduped
        XCTAssertTrue(gate.shouldSignal(event: "appeared", fingerprint: "fp-fill", nowMS: t0 + 2_000))
        XCTAssertFalse(gate.shouldSignal(event: "appeared", fingerprint: "fp-fill", nowMS: t0 + 4_000))
        // Distinct banner text arriving 2s later still fires immediately
        XCTAssertTrue(gate.shouldSignal(event: "appeared", fingerprint: "fp-packaging", nowMS: t0 + 4_000))
        // Identical banner text on a later turn (>10s later, e.g. 4 minutes later) MUST fire again!
        XCTAssertTrue(gate.shouldSignal(event: "appeared", fingerprint: "fp-fill", nowMS: t0 + 240_000))

        // Two distinct ChatGPT/Codex desktop notification threads arriving 2s apart stay separate!
        let store = AgentInboxStore()
        let ev1 = try XCTUnwrap(AgentInboxStore.eventFromNotification(
            appName: "ChatGPT",
            bundleID: "com.openai.codex",
            description: "ChatGPT, Fill Vendor Form, Turn complete",
            nowMS: t0
        ))
        let ev2 = try XCTUnwrap(AgentInboxStore.eventFromNotification(
            appName: "ChatGPT",
            bundleID: "com.openai.codex",
            description: "ChatGPT, Compare Packaging Quotes, Turn complete",
            nowMS: t0 + 2_000
        ))
        let turn1 = try XCTUnwrap(store.ingest(event: ev1, nowMS: t0))
        let turn2 = try XCTUnwrap(store.ingest(event: ev2, nowMS: t0 + 2_000))
        XCTAssertNotEqual(turn1.id, turn2.id)
        XCTAssertEqual(store.unrespondedCount, 2)

        // Typing in "Fill Vendor Form" clears ONLY that thread, leaving "Compare Packaging Quotes" intact!
        let cleared = store.autoClearOnUserActivity(
            app: "ChatGPT",
            bundleID: "com.openai.codex",
            windowTitle: "Fill Vendor Form",
            keysTyped: 4,
            nowMS: t0 + 60_000
        )
        XCTAssertEqual(cleared.map(\.id), [turn1.id])
        XCTAssertEqual(store.unrespondedCount, 1)
        XCTAssertEqual(store.turns.first?.id, turn2.id)

        // Later turn on "Fill Vendor Form" re-enters cleanly!
        let ev1Again = try XCTUnwrap(AgentInboxStore.eventFromNotification(
            appName: "ChatGPT",
            bundleID: "com.openai.codex",
            description: "ChatGPT, Fill Vendor Form, Turn complete",
            nowMS: t0 + 300_000
        ))
        XCTAssertNotNil(store.ingest(event: ev1Again, nowMS: t0 + 300_000))
        XCTAssertEqual(store.unrespondedCount, 2)

        // Browser notifications must match the actual AI domain, never bare words in unrelated sites!
        XCTAssertNil(AgentInboxStore.eventFromNotification(
            appName: "Google Chrome",
            bundleID: "com.google.Chrome",
            description: "Google Chrome, business.facebook.com, New comment mentioning ChatGPT",
            nowMS: t0 + 310_000
        ))
        XCTAssertNil(AgentInboxStore.eventFromNotification(
            appName: "Google Chrome",
            bundleID: "com.google.Chrome",
            description: "Google Chrome, mail.google.com, Your Claude invoice is ready",
            nowMS: t0 + 311_000
        ))
        let webGPT = try XCTUnwrap(AgentInboxStore.eventFromNotification(
            appName: "Google Chrome",
            bundleID: "com.google.Chrome",
            description: "Google Chrome, chatgpt.com, Thermal Model Notes, Response ready",
            nowMS: t0 + 312_000
        ))
        let webTurn = try XCTUnwrap(store.ingest(event: webGPT, nowMS: t0 + 312_000))
        XCTAssertFalse(AgentInboxStore.isConversationURL(webTurn.sourceURL))
        let enriched = try XCTUnwrap(store.enrich(
            id: webTurn.id,
            windowTitle: "Thermal Model Notes",
            sourceURL: "https://chatgpt.com/c/00000000-0000-4000-8000-000000000101"
        ))
        XCTAssertEqual(enriched.sourceURL, "https://chatgpt.com/c/00000000-0000-4000-8000-000000000101")
        XCTAssertTrue(AgentInboxStore.isConversationURL(enriched.sourceURL))
        // Chrome notification extracts real thread title ("Thermal Model Notes"), NOT "chatgpt.com"!
        XCTAssertEqual(webTurn.windowTitle, "Thermal Model Notes")
        // Second distinct Chrome ChatGPT notification stays separate (not collapsed onto "chatgpt.com")!
        let webGPT2 = try XCTUnwrap(AgentInboxStore.eventFromNotification(
            appName: "Google Chrome",
            bundleID: "com.google.Chrome",
            description: "Google Chrome, chatgpt.com, Website Redesign, Response ready",
            nowMS: t0 + 380_000
        ))
        let webTurn2 = try XCTUnwrap(store.ingest(event: webGPT2, nowMS: t0 + 380_000))
        XCTAssertNotEqual(webTurn.id, webTurn2.id)
        XCTAssertEqual(webTurn2.windowTitle, "Website Redesign")
        // Gmail tab titled "ChatGPT invoice" MUST NOT clear ChatGPT Web turns!
        XCTAssertTrue(store.autoClearOnUserActivity(
            app: "Google Chrome",
            bundleID: "com.google.Chrome",
            windowTitle: "ChatGPT invoice - Gmail",
            keysTyped: 5,
            nowMS: t0 + 390_000,
            url: "https://mail.google.com/mail/u/0/#inbox/123"
        ).isEmpty)
        XCTAssertNotNil(store.turn(id: webTurn.id))
        XCTAssertNotNil(store.turn(id: webTurn2.id))
    }

    func testAstraAuditRegressionsContinuousFocusAutoClearDedupeAndCoach() throws {
        let base: Int64 = 1_797_400_000_000

        // 1. HUD H7: 30 minutes of uninterrupted Ghostty work stays fully credited (not capped at 10m!)
        do {
            let tracker = FocusStateTracker()
            var ctx = WindowContext(state: "active")
            ctx.app = "Ghostty"
            ctx.bundleID = "com.mitchellh.ghostty"
            ctx.title = "/Users/user/Projects/dyad"
            tracker.observe(context: ctx, epochMS: base)
            for minute in 1...30 {
                let ts = base + Int64(minute) * 60_000
                tracker.updatePresence(secondsSinceLastInput: 2.0, collectorsAllowed: true, nowMS: ts, activeContext: ctx)
            }
            let snap = tracker.snapshot(nowMS: base + 30 * 60_000)
            XCTAssertGreaterThanOrEqual(snap.activeSeconds15m, 14 * 60, "30m continuous Ghostty work must not drop to 0m after 10m")
            XCTAssertTrue(snap.state == .flow || snap.state == .deepWork)
        }

        // 2. Inbox H10: Typing 4 chars in ChatGPT "Thermal Sim" clears ONLY Thermal Sim, NOT "Build report"!
        do {
            let store = AgentInboxStore()
            let t1 = try XCTUnwrap(store.ingest(event: AgentStopEvent(
                agent: "chatgpt", hostApp: "ChatGPT", hostBundleID: "com.openai.codex",
                sessionID: "s-1", reason: "notification", tsMS: base, windowTitle: "Thermal Sim", surface: .desktop
            ), nowMS: base))
            let t2 = try XCTUnwrap(store.ingest(event: AgentStopEvent(
                agent: "chatgpt", hostApp: "ChatGPT", hostBundleID: "com.openai.codex",
                sessionID: "s-2", reason: "notification", tsMS: base + 20_000, windowTitle: "Build report", surface: .desktop
            ), nowMS: base + 20_000))
            let c1 = store.autoClearOnUserActivity(app: "ChatGPT", bundleID: "com.openai.codex", windowTitle: "Thermal Sim", keysTyped: 3, nowMS: base + 40_000)
            XCTAssertEqual(c1.map(\.id), [t1.id])
            // Key #4 in "Thermal Sim" MUST NOT clear unrelated sole remaining thread "Build report"!
            let c2 = store.autoClearOnUserActivity(app: "ChatGPT", bundleID: "com.openai.codex", windowTitle: "Thermal Sim", keysTyped: 4, nowMS: base + 40_200)
            XCTAssertTrue(c2.isEmpty)
            XCTAssertEqual(store.turns.map(\.id), [t2.id])
        }

        // 3. Inbox H6: Codex CLI completion 6s after 2 ChatGPT desktop banners MUST NOT wipe those ChatGPT pills!
        do {
            let store = AgentInboxStore()
            let b1 = try XCTUnwrap(AgentInboxStore.eventFromNotification(appName: "ChatGPT", bundleID: "com.openai.codex", description: "ChatGPT, Alpha Task, Ready", nowMS: base))
            let b2 = try XCTUnwrap(AgentInboxStore.eventFromNotification(appName: "ChatGPT", bundleID: "com.openai.codex", description: "ChatGPT, Beta Task, Ready", nowMS: base + 2_000))
            _ = store.ingest(event: b1, nowMS: base)
            _ = store.ingest(event: b2, nowMS: base + 2_000)
            XCTAssertEqual(store.unrespondedCount, 2)
            _ = store.ingest(event: AgentStopEvent(
                agent: "codex", hostApp: "Ghostty", hostBundleID: "com.mitchellh.ghostty",
                project: "repo", sessionID: "cli-codex-1", reason: "stop", tsMS: base + 6_000, surface: .cli
            ), nowMS: base + 6_000)
            XCTAssertEqual(store.unrespondedCount, 3)
        }

        // 4. Inbox M5 & M6: working hook matches chatgpt->codex UUID, refuses shared-PID wipe, rejects older timestamps
        do {
            let store = AgentInboxStore()
            let tA = try XCTUnwrap(store.ingest(event: AgentStopEvent(
                agent: "chatgpt", hostApp: "ChatGPT", hostBundleID: "com.openai.codex",
                sessionID: "uuid-1", reason: "notification", tsMS: base + 10_000, pid: 999, windowTitle: "Thread A", surface: .desktop
            ), nowMS: base + 10_000))
            let tB = try XCTUnwrap(store.ingest(event: AgentStopEvent(
                agent: "codex", hostApp: "ChatGPT", hostBundleID: "com.openai.codex",
                sessionID: "uuid-2", reason: "stop", tsMS: base + 10_000, pid: 999, windowTitle: "Thread B", surface: .desktop
            ), nowMS: base + 10_000))
            // Working event 500ms OLDER than completion must NOT clear it
            XCTAssertTrue(store.markWorking(event: AgentStopEvent(
                agent: "codex", hostApp: "ChatGPT", hostBundleID: "com.openai.codex",
                sessionID: "uuid-1", reason: "working", tsMS: base + 9_500, pid: 999, surface: .desktop
            ), nowMS: base + 11_000).isEmpty)
            // PID-only working event with 2 sessions on same PID must NOT wipe either
            XCTAssertTrue(store.markWorking(event: AgentStopEvent(
                agent: "codex", hostApp: "ChatGPT", hostBundleID: "com.openai.codex",
                sessionID: "", reason: "working", tsMS: base + 11_000, pid: 999, surface: .desktop
            ), nowMS: base + 11_000).isEmpty)
            // Newer working event with matching UUID clears ONLY tA across chatgpt->codex!
            let cleared = store.markWorking(event: AgentStopEvent(
                agent: "codex", hostApp: "ChatGPT", hostBundleID: "com.openai.codex",
                sessionID: "uuid-1", reason: "working", tsMS: base + 12_000, pid: 999, surface: .desktop
            ), nowMS: base + 12_000)
            XCTAssertEqual(cleared.map(\.id), [tA.id])
            XCTAssertEqual(store.turns.map(\.id), [tB.id])
        }

        // 5. HUD M9, M10, M13: Fast in-page click after Ctrl+Tab stays suppressed, Work Gmail falls back to Alfred 'g', adoption persists
        do {
            let coach = AlfredCoach()
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.google.com/", title: "Google", nowMS: base))
            coach.observeBrowserCycleShortcut(app: "Google Chrome", bundleID: "com.google.Chrome", nowMS: base + 5_000)
            // Click inside page 120ms later BEFORE the 250ms coalesced AX URL arrives -> still suppressed!
            coach.observeBrowserClick(app: "Google Chrome", bundleID: "com.google.Chrome", nowMS: base + 5_120)
            XCTAssertNil(coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://ops.example.com/", title: "Ops", nowMS: base + 5_260))

            // Work Gmail (/mail/u/1/) has no global hotkey so it recommends Alfred 'g' instead of personal ⌘⇧6!
            let workTip = coach.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://mail.google.com/mail/u/1/#inbox", title: "Work Mail", nowMS: base + 12_000)
            XCTAssertEqual(workTip?.title, "Jump straight with Alfred 'g'")

            // Adoption snapshot survives restart!
            let portalKey = AlfredCoach.portalAdoptionKey(forURL: "https://portal.example.com/")
            coach.observeWorkflowUse(workflow: portalKey, nowMS: base + 20_000)
            coach.observeWorkflowUse(workflow: portalKey, nowMS: base + 21_000)
            coach.observeWorkflowUse(workflow: portalKey, nowMS: base + 22_000)
            let snap = coach.exportAdoptionSnapshot(nowMS: base + 23_000)
            let restarted = AlfredCoach()
            restarted.importAdoptionSnapshot(snap, nowMS: base + 24_000)
            XCTAssertTrue(restarted.isAutoSilenced(workflow: portalKey, nowMS: base + 25_000))
        }
    }

    // MARK: - StopHookInstaller (v1.15.1)

    func testStopHookInstallerInstallsAtomicallyIsIdempotentAndUpdates() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("StopHookInstaller-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let bundled = dir.appendingPathComponent("bundled-hook")
        let dest = dir.appendingPathComponent("bin/dyad-agent-stop-hook")

        XCTAssertEqual(StopHookInstaller.syncIfNeeded(bundledHook: bundled, destination: dest), .bundledMissing)

        try "#!/usr/bin/env python3\nprint('v1')\n".write(to: bundled, atomically: true, encoding: .utf8)
        XCTAssertEqual(StopHookInstaller.syncIfNeeded(bundledHook: bundled, destination: dest), .installed)
        let mode1 = try (FileManager.default.attributesOfItem(atPath: dest.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(mode1 & 0o777, 0o755)

        // Identical bytes + executable bit -> no-op upToDate
        XCTAssertEqual(StopHookInstaller.syncIfNeeded(bundledHook: bundled, destination: dest), .upToDate)

        // Updated script -> atomically replaced
        try "#!/usr/bin/env python3\nprint('v2')\n".write(to: bundled, atomically: true, encoding: .utf8)
        XCTAssertEqual(StopHookInstaller.syncIfNeeded(bundledHook: bundled, destination: dest), .updated)
        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8), "#!/usr/bin/env python3\nprint('v2')\n")
        let mode2 = try (FileManager.default.attributesOfItem(atPath: dest.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(mode2 & 0o777, 0o755)
    }

    func testChatGPTDesktopCatalogLookupDeepLinksAndRenamedDuplicateCollapse() throws {
        // 1. Deep-link URL formatting for ChatGPT project/regular chats vs local/remote Codex threads
        XCTAssertEqual(
            AgentInboxStore.codexThreadDeepLinkURL(
                threadID: "00000000-0000-4000-8000-000000000201",
                hostID: "chatgpt:acct:user",
                sourceKind: "chatgpt",
                projectID: "g-p-00000000000000000000000000000001"
            ),
            "https://chatgpt.com/g/g-p-00000000000000000000000000000001/c/00000000-0000-4000-8000-000000000201"
        )
        XCTAssertEqual(
            AgentInboxStore.codexThreadDeepLinkURL(
                threadID: "00000000-0000-4000-8000-000000000202",
                hostID: "chatgpt:acct:user",
                sourceKind: "chatgpt",
                projectID: nil
            ),
            "https://chatgpt.com/c/00000000-0000-4000-8000-000000000202"
        )
        XCTAssertEqual(
            AgentInboxStore.codexThreadDeepLinkURL(
                threadID: "00000000-0000-4000-8000-000000000301",
                hostID: "local",
                sourceKind: "vscode",
                projectID: nil
            ),
            "codex://threads/00000000-0000-4000-8000-000000000301"
        )
        XCTAssertEqual(
            AgentInboxStore.codexThreadDeepLinkURL(
                threadID: "00000000-0000-4000-8000-000000000301",
                hostID: "ssh:box",
                sourceKind: "vscode",
                projectID: nil
            ),
            "codex://threads/00000000-0000-4000-8000-000000000301?hostId=ssh:box"
        )

        // 2. SQLite lookup against unified `local_thread_catalog` (exact, renamed-prefix, missing_candidate ignored)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("codex-catalog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbPath = dir.appendingPathComponent("codex.db").path

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let schema = """
        CREATE TABLE local_thread_catalog(
            host_id TEXT NOT NULL,
            thread_id TEXT NOT NULL,
            display_title TEXT NOT NULL,
            source_created_at REAL NOT NULL,
            source_updated_at REAL NOT NULL,
            source_kind TEXT NOT NULL,
            missing_candidate INTEGER NOT NULL DEFAULT 0,
            source_recency_at REAL NOT NULL DEFAULT 0,
            project_id TEXT
        );
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
        let tSec: Double = 1_797_774_067
        let inserts = """
        INSERT INTO local_thread_catalog VALUES
            ('chatgpt:acct:u1','00000000-0000-4000-8000-000000000201','Summarize Compliance Checklist',\(tSec - 3600),\(tSec),'chatgpt',0,\(tSec),'g-p-00000000000000000000000000000001'),
            ('chatgpt:acct:u1','00000000-0000-4000-8000-000000000202','Literature review notes',\(tSec - 7200),\(tSec - 5000),'chatgpt',0,\(tSec - 5000),NULL),
            ('chatgpt:acct:u1','dead-missing-id','Summarize Compliance',\(tSec - 10),\(tSec - 10),'chatgpt',1,\(tSec - 10),NULL),
            ('local','00000000-0000-4000-8000-000000000301','Audit site performance metrics',\(tSec - 9000),\(tSec - 8000),'vscode',0,\(tSec - 8000),NULL);
        """
        XCTAssertEqual(sqlite3_exec(db, inserts, nil, nil, nil), SQLITE_OK)

        let nowMS = Int64(tSec * 1000) + 3_000
        let m1 = try XCTUnwrap(AgentInboxStore.lookupLocalThreadCatalog(
            hintTitle: "Summarize Compliance Checklist",
            nearTsMS: nowMS,
            preferChatGPT: true,
            dbPath: dbPath
        ))
        XCTAssertEqual(m1.threadID, "00000000-0000-4000-8000-000000000201")
        XCTAssertEqual(m1.deepLinkURL, "https://chatgpt.com/g/g-p-00000000000000000000000000000001/c/00000000-0000-4000-8000-000000000201")

        // Pre-rename prefix title ("Summarize Compliance") still resolves to the live thread (and skips missing_candidate=1)
        let m2 = try XCTUnwrap(AgentInboxStore.lookupLocalThreadCatalog(
            hintTitle: "Summarize Compliance",
            nearTsMS: nowMS - 1_000_000,
            preferChatGPT: true,
            dbPath: dbPath
        ))
        XCTAssertEqual(m2.threadID, "00000000-0000-4000-8000-000000000201")
        XCTAssertEqual(m2.deepLinkURL, "https://chatgpt.com/g/g-p-00000000000000000000000000000001/c/00000000-0000-4000-8000-000000000201")

        let m3 = try XCTUnwrap(AgentInboxStore.lookupLocalThreadCatalog(
            hintTitle: "Literature review notes",
            nearTsMS: nowMS - 5_000_000,
            preferChatGPT: true,
            dbPath: dbPath
        ))
        XCTAssertEqual(m3.deepLinkURL, "https://chatgpt.com/c/00000000-0000-4000-8000-000000000202")

        let mCodex = try XCTUnwrap(AgentInboxStore.lookupLocalThreadCatalog(
            hintTitle: "Audit site performance metrics",
            nearTsMS: nowMS - 8_000_000,
            preferChatGPT: false,
            dbPath: dbPath
        ))
        XCTAssertEqual(mCodex.deepLinkURL, "codex://threads/00000000-0000-4000-8000-000000000301")

        // 3. Enriching two desktop ChatGPT pills that resolve to the same conversation sessionID collapses the stale older title
        let store = AgentInboxStore()
        let oldEv = try XCTUnwrap(AgentInboxStore.eventFromNotification(
            appName: "ChatGPT",
            bundleID: "com.openai.codex",
            description: "ChatGPT, Summarize Compliance, Initial draft outline ready",
            nowMS: nowMS - 1_000_000
        ))
        let newEv = try XCTUnwrap(AgentInboxStore.eventFromNotification(
            appName: "ChatGPT",
            bundleID: "com.openai.codex",
            description: "ChatGPT, Summarize Compliance Checklist, Updated checklist with final notes",
            nowMS: nowMS
        ))
        let oldTurn = try XCTUnwrap(store.ingest(event: oldEv, nowMS: nowMS - 1_000_000))
        let newTurn = try XCTUnwrap(store.ingest(event: newEv, nowMS: nowMS))
        XCTAssertEqual(store.unrespondedCount, 2)

        _ = store.enrich(id: oldTurn.id, sessionID: m2.threadID, windowTitle: m2.displayTitle, sourceURL: m2.deepLinkURL)
        _ = store.enrich(id: newTurn.id, sessionID: m1.threadID, windowTitle: m1.displayTitle, sourceURL: m1.deepLinkURL)
        XCTAssertEqual(store.unrespondedCount, 1, "Two notifications for the same renamed ChatGPT thread should collapse to the newest turn")
        let survivor = try XCTUnwrap(store.turns.first)
        XCTAssertEqual(survivor.id, newTurn.id)
        XCTAssertEqual(survivor.sourceURL, m1.deepLinkURL)
        XCTAssertEqual(survivor.sessionID, m1.threadID)
    }
}
