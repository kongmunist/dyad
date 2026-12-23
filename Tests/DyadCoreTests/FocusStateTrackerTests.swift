import SQLite3
import XCTest
@testable import DyadCore

final class FocusStateTrackerTests: XCTestCase {
    override func setUp() {
        super.setUp()
        PersonalConfig.setForTesting(PersonalConfig(
            focus: PersonalConfig.FocusOverrides(
                creationApps: ["workbench"],
                creationBundleIDs: ["org.example.workbench"],
                creationDomains: ["ops.example.com", "portal.example.com", "acme.example"],
                shipApps: ["workbench"],
                shipDomains: ["ops.example.com", "portal.example.com", "acme.example"],
                aiApps: ["workbench"],
                brandKeywords: ["acme"],
                priorityMessageThreads: [
                    PersonalConfig.PriorityMessageThread(keyword: "opsbot", label: "OpsBot", priority: 88, url: "https://ops.example.com/"),
                    PersonalConfig.PriorityMessageThread(keyword: "cofounder", label: "CoFounder", priority: 88),
                ],
                domainTitleAliases: ["opsbot": "ops.example.com"],
                passiveBookmarkIgnoreURLs: ["ops.example.com"]
            )
        ))
    }

    override func tearDown() {
        PersonalConfig.setForTesting(nil)
        super.tearDown()
    }
    func testCodingLoopStaysInFlowWhileCrossBoundaryOscillationTriggersThrash() {
        let tracker = FocusStateTracker()
        let base: Int64 = 1_796_200_000_000 // daytime
        // 10 minutes alternating rapidly between Ghostty and Chrome(github.com): both are Creation -> FLOW, NOT THRASH!
        var t = base
        for _ in 0..<20 {
            tracker.observe(category: .creation, contextKey: "app:Ghostty", epochMS: t)
            t += 15_000
            tracker.observe(category: .creation, contextKey: "web:github.com", epochMS: t)
            t += 15_000
        }
        let flowSnap = tracker.snapshot(nowMS: t, localHour: 14)
        XCTAssertEqual(flowSnap.state, .flow)
        XCTAssertEqual(flowSnap.oscPerMin, 0.0, accuracy: 0.01)
        XCTAssertGreaterThan(flowSnap.creationFraction, 0.95)
        XCTAssertEqual(flowSnap.buckets.count, 12)

        // Now spend 15 minutes bouncing across Creation <-> Comms <-> Distraction with 5 distinct contexts -> THRASH!
        let thrashTracker = FocusStateTracker()
        var t2 = base
        let seq: [(ActivityCategory, String)] = [
            (.creation, "app:Ghostty"),
            (.comms, "app:Messages"),
            (.creation, "web:ops.example.com"),
            (.comms, "web:mail.google.com"),
            (.distraction, "web:x.com"),
            (.comms, "app:Beeper"),
        ]
        for i in 0..<30 {
            let item = seq[i % seq.count]
            thrashTracker.observe(category: item.0, contextKey: item.1, epochMS: t2)
            t2 += 30_000
        }
        let thrashSnap = thrashTracker.snapshot(nowMS: t2, localHour: 14)
        XCTAssertEqual(thrashSnap.state, .thrash)
        XCTAssertGreaterThanOrEqual(thrashSnap.oscPerMin, 0.80)
        XCTAssertGreaterThanOrEqual(thrashSnap.contextEntropy, 2.0)
    }

    func testFastFiveMinuteDriftEarlyWarningAndLateNightThreshold() {
        let tracker = FocusStateTracker()
        let base: Int64 = 1_796_200_000_000
        // 10 minutes of Creation followed by 4 minutes of YouTube -> 5m drift spike should catch it early!
        tracker.observe(category: .creation, contextKey: "app:Ghostty", epochMS: base)
        tracker.observe(category: .distraction, contextKey: "web:youtube.com", epochMS: base + 10 * 60_000)
        let snapDay = tracker.snapshot(nowMS: base + 14 * 60_000, localHour: 15)
        XCTAssertEqual(snapDay.state, .drift)
        XCTAssertGreaterThan(snapDay.fast5mDistractionFraction, 0.60)
        XCTAssertEqual(snapDay.driftThreshold, 0.45, accuracy: 0.001)

        // Late-night (02:00 AM) lowers drift threshold from 45% to 30%
        let lateTracker = FocusStateTracker()
        lateTracker.observe(category: .creation, contextKey: "app:Ghostty", epochMS: base)
        lateTracker.observe(category: .distraction, contextKey: "web:youtube.com", epochMS: base + 10 * 60_000)
        let snapLate = lateTracker.snapshot(nowMS: base + 15 * 60_000, localHour: 2)
        XCTAssertEqual(snapLate.driftThreshold, 0.30, accuracy: 0.001)
        XCTAssertEqual(snapLate.state, .drift)
    }

    func testTaxonomyClassificationCoversBrowsersAndApps() {
        XCTAssertEqual(FocusStateTracker.classify(app: "Ghostty", bundleID: "com.mitchellh.ghostty", url: nil, title: "zsh").category, .creation)
        XCTAssertEqual(FocusStateTracker.classify(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.youtube.com/watch?v=123", title: "Video").category, .distraction)
        XCTAssertEqual(FocusStateTracker.classify(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://studio.youtube.com/channel/1", title: "Studio").category, .creation)
        XCTAssertEqual(FocusStateTracker.classify(app: "Beeper Desktop", bundleID: "im.beeper", url: nil, title: "Chat").category, .comms)
        XCTAssertEqual(FocusStateTracker.classify(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://ops.example.com/#/", title: "OpsBot").category, .creation)
    }

    func testOperatingModesAndDominantContext() {
        let base: Int64 = 1_796_200_000_000

        // DEEP WORK: 60% creation (Ghostty) + 40% comms (Messages) -> not Flow (<70%), not Thrash -> .deepWork, dominant = Ghostty
        let deep = FocusStateTracker()
        deep.observe(category: .creation, contextKey: "app:Ghostty", epochMS: base)
        deep.observe(category: .comms, contextKey: "app:Messages", epochMS: base + 9 * 60_000)
        let deepSnap = deep.snapshot(nowMS: base + 15 * 60_000, localHour: 14)
        XCTAssertEqual(deepSnap.state, .deepWork)
        XCTAssertEqual(deepSnap.dominantContext, "Ghostty")

        // COMMS: 60% comms (Beeper Desktop) + 40% ops (Finder) -> .comms, dominant = Beeper Desktop
        let comms = FocusStateTracker()
        comms.observe(category: .comms, contextKey: "app:Beeper Desktop", epochMS: base)
        comms.observe(category: .other, contextKey: "app:Finder", epochMS: base + 9 * 60_000)
        let commsSnap = comms.snapshot(nowMS: base + 15 * 60_000, localHour: 14)
        XCTAssertEqual(commsSnap.state, .comms)
        XCTAssertEqual(commsSnap.dominantContext, "Beeper Desktop")

        // OPS: 70% other (Finder) + 30% creation -> .ops, dominant = Finder
        let ops = FocusStateTracker()
        ops.observe(category: .other, contextKey: "app:Finder", epochMS: base)
        ops.observe(category: .creation, contextKey: "app:Ghostty", epochMS: base + 10 * 60_000)
        let opsSnap = ops.snapshot(nowMS: base + 15 * 60_000, localHour: 14)
        XCTAssertEqual(opsSnap.state, .ops)
        XCTAssertEqual(opsSnap.dominantContext, "Finder")

        // SLIPPING: 30% distraction (youtube.com) daytime (below 45% drift) + 70% creation -> .slipping
        // Keep last 5m clean so fast5m drift spike doesn't trigger .drift
        let slip = FocusStateTracker()
        slip.observe(category: .distraction, contextKey: "web:www.youtube.com", epochMS: base)
        slip.observe(category: .creation, contextKey: "app:Ghostty", epochMS: base + 4 * 60_000)
        let slipSnap = slip.snapshot(nowMS: base + 15 * 60_000, localHour: 14)
        XCTAssertEqual(slipSnap.state, .slipping)
        XCTAssertEqual(slipSnap.dominantContext, "Ghostty")
    }

    func testFocusScoreAndNewBarMaturityGate() {
        // Align to an exact 5-minute boundary
        let boundary: Int64 = (1_796_200_000_000 / FocusStateTracker.bucketDurationMS) * FocusStateTracker.bucketDurationMS
        let tracker = FocusStateTracker()
        // 10 minutes of pure creation before boundary
        tracker.observe(category: .creation, contextKey: "app:Ghostty", epochMS: boundary - 10 * 60_000)
        // 20 seconds into the new bucket: switch to YouTube. Should NOT flash a brand-new solid-red bar yet!
        tracker.observe(category: .distraction, contextKey: "web:youtube.com", epochMS: boundary)
        let earlySnap = tracker.snapshot(nowMS: boundary + 20_000, localHour: 14)
        let curIdx = (boundary + 20_000) / FocusStateTracker.bucketDurationMS
        XCTAssertEqual(earlySnap.buckets.last?.bucketIndex, curIdx - 1, "New bucket <60s old should be hidden to avoid startup bias")
        XCTAssertGreaterThanOrEqual(earlySnap.score, 85)

        // 70 seconds into the new bucket (all active): now the new bar matures and enters the chart
        let matureSnap = tracker.snapshot(nowMS: boundary + 70_000, localHour: 14)
        XCTAssertEqual(matureSnap.buckets.last?.bucketIndex, curIdx)
        XCTAssertEqual(matureSnap.buckets.last?.score, 0)

        // Sanity check pure score helper: sustained flow / comms / ops are all great (>=95);
        // thrashing across modes and distraction pull the score down sharply.
        let sFlow   = FocusStateTracker.computeScore(creationFrac: 0.90, commsFrac: 0.05, distractionFrac: 0.00, oscPerMin: 0.2)
        let sComms  = FocusStateTracker.computeScore(creationFrac: 0.00, commsFrac: 1.00, distractionFrac: 0.00, oscPerMin: 0.0)
        let sOps    = FocusStateTracker.computeScore(creationFrac: 0.00, commsFrac: 0.00, distractionFrac: 0.00, oscPerMin: 0.0)
        let sThrash = FocusStateTracker.computeScore(creationFrac: 0.50, commsFrac: 0.50, distractionFrac: 0.00, oscPerMin: 1.4)
        let sDrift  = FocusStateTracker.computeScore(creationFrac: 0.15, commsFrac: 0.15, distractionFrac: 0.70, oscPerMin: 0.4)
        XCTAssertEqual(sFlow, 100)
        XCTAssertEqual(sComms, 100)
        XCTAssertEqual(sOps, 100)
        XCTAssertLessThan(sThrash, 50)
        XCTAssertLessThan(sDrift, 20)

        // Sustained 100% comms over 15 min -> .flow + score 100 (persistent work is good!)
        let sustainedComms = FocusStateTracker()
        sustainedComms.observe(category: .comms, contextKey: "app:Beeper Desktop", epochMS: boundary - 15 * 60_000)
        let scSnap = sustainedComms.snapshot(nowMS: boundary, localHour: 14)
        XCTAssertEqual(scSnap.state, .flow)
        XCTAssertEqual(scSnap.score, 100)
        XCTAssertEqual(scSnap.dominantContext, "Beeper Desktop")
    }

    func testTransientBrowserFramesAndBriefBlipsDoNotInflateSwitches() {
        let tracker = FocusStateTracker()
        let base: Int64 = 1_796_200_000_000
        var t = base
        for _ in 0..<15 {
            // Working in Ghostty (20s)
            tracker.observe(category: .creation, contextKey: "app:Ghostty", epochMS: t)
            t += 20_000
            // 50ms empty-URL Chrome frame + 1s chrome://newtab/ -> ignored as transient noise
            XCTAssertTrue(FocusStateTracker.isTransientNoise(app: "Google Chrome", bundleID: "com.google.Chrome", url: nil, title: ""))
            XCTAssertTrue(FocusStateTracker.isTransientNoise(app: "Google Chrome", bundleID: "com.google.Chrome", url: "chrome://newtab/", title: "New Tab"))
            XCTAssertTrue(FocusStateTracker.isTransientNoise(app: "Alfred", bundleID: "com.runningwithcrayons.Alfred", url: nil, title: ""))
            // 2s Finder peek (< 5s dwell) -> debounced out, NOT counted as a switch!
            tracker.observe(category: .other, contextKey: "app:Finder", epochMS: t)
            t += 2_000
            // Back to ChatGPT in Chrome (20s)
            tracker.observe(category: .creation, contextKey: "web:chatgpt.com", epochMS: t)
            t += 20_000
        }
        let snap = tracker.snapshot(nowMS: t, localHour: 14)
        XCTAssertEqual(snap.oscPerMin, 0.0, accuracy: 0.01)
        XCTAssertEqual(snap.state, .flow)
        XCTAssertEqual(snap.score, 100)
    }

    func testWalkingAwayRetroactivelyTrimsAndReturnsAsWarmingUp() {
        let tracker = FocusStateTracker()
        let base: Int64 = 1_796_200_000_000
        var ghostty = WindowContext(state: "active")
        ghostty.app = "Ghostty"
        ghostty.bundleID = "com.mitchellh.ghostty"

        // Work actively for 2 minutes (base -> base + 120s)
        tracker.observe(context: ghostty, epochMS: base)
        tracker.updatePresence(secondsSinceLastInput: 0, collectorsAllowed: true, nowMS: base, activeContext: ghostty)
        tracker.updatePresence(secondsSinceLastInput: 2, collectorsAllowed: true, nowMS: base + 60_000, activeContext: ghostty)
        tracker.updatePresence(secondsSinceLastInput: 0, collectorsAllowed: true, nowMS: base + 120_000, activeContext: ghostty)

        // Walk away at base + 120s; 70s later (base + 190s), presence check sees 70s idle -> retroactively trims to 120s + 20s = 140s!
        tracker.updatePresence(secondsSinceLastInput: 70, collectorsAllowed: true, nowMS: base + 190_000, activeContext: ghostty)

        // 16 minutes later (base + 18m), user is still away -> 0s active in last 15m, state = .idle, score = 0
        let awayMS = base + 18 * 60_000
        tracker.updatePresence(secondsSinceLastInput: 16 * 60, collectorsAllowed: true, nowMS: awayMS, activeContext: ghostty)
        let awaySnap = tracker.snapshot(nowMS: awayMS, localHour: 14)
        XCTAssertEqual(awaySnap.state, .idle)
        XCTAssertEqual(awaySnap.score, 0)
        XCTAssertEqual(awaySnap.activeSeconds15m, 0, accuracy: 0.1)

        // User sits back down at awayMS + 5s and moves the mouse -> re-anchors, warming up (<60s) NOT 100 LOCKED IN!
        let backMS = awayMS + 5_000
        tracker.updatePresence(secondsSinceLastInput: 0, collectorsAllowed: true, nowMS: backMS, activeContext: ghostty)
        let justBackSnap = tracker.snapshot(nowMS: backMS + 20_000, localHour: 14)
        XCTAssertEqual(justBackSnap.state, .idle)
        XCTAssertEqual(justBackSnap.score, 0)
        XCTAssertEqual(justBackSnap.activeSeconds15m, 20.0, accuracy: 0.5)

        // After 75s of real work back at the desk -> now scores properly!
        tracker.updatePresence(secondsSinceLastInput: 1, collectorsAllowed: true, nowMS: backMS + 75_000, activeContext: ghostty)
        let workingSnap = tracker.snapshot(nowMS: backMS + 75_000, localHour: 14)
        XCTAssertGreaterThanOrEqual(workingSnap.score, 90)
        XCTAssertNotEqual(workingSnap.state, .idle)
    }

    func testAlertEvaluatorCoversMediaStallDistractionThrashSnoozeAndAutoDismiss() {
        let eval = FocusAlertEvaluator()
        let tracker = FocusStateTracker()
        let base: Int64 = 1_796_200_000_000

        // 1) Working actively while Chrome plays video in background -> NO alert!
        tracker.observe(category: .creation, contextKey: "app:Ghostty", epochMS: base)
        let workSnap = tracker.snapshot(nowMS: base + 5 * 60_000, localHour: 14)
        let workingWithVideo = eval.evaluate(
            snapshot: workSnap,
            foreground: tracker.activeForegroundSummary(nowMS: base + 5 * 60_000),
            secondsSinceLastInput: 10,
            playingMediaApp: "Chrome",
            micActive: false,
            currentlyShownKind: nil,
            nowMS: base + 5 * 60_000
        )
        XCTAssertEqual(workingWithVideo, .keepOrNone)

        // 2) Same Chrome playback, but on a mic call (Zoom/Meet) with 3m no mouse -> NO alert!
        let onCall = eval.evaluate(
            snapshot: workSnap,
            foreground: nil,
            secondsSinceLastInput: 180,
            playingMediaApp: "Chrome",
            micActive: true,
            currentlyShownKind: nil,
            nowMS: base + 6 * 60_000
        )
        XCTAssertEqual(onCall, .keepOrNone)

        // 3) Chrome video playing, NO mic, 2.5m no work input -> fires .mediaStall!
        let stallDecision = eval.evaluate(
            snapshot: workSnap,
            foreground: nil,
            secondsSinceLastInput: 150,
            playingMediaApp: "Chrome",
            micActive: false,
            currentlyShownKind: nil,
            nowMS: base + 7 * 60_000
        )
        if case .show(let alert) = stallDecision {
            XCTAssertEqual(alert.kind, .mediaStall)
            XCTAssertEqual(alert.title, "Video took over")
        } else {
            XCTFail("Expected mediaStall alert, got \(stallDecision)")
        }

        // Resuming work auto-dismisses the mediaStall popup!
        let resumeDecision = eval.evaluate(
            snapshot: workSnap,
            foreground: (.creation, "Ghostty", 10),
            secondsSinceLastInput: 2,
            playingMediaApp: "Chrome",
            micActive: false,
            currentlyShownKind: .mediaStall,
            nowMS: base + 7 * 60_000 + 10_000
        )
        XCTAssertEqual(resumeDecision, .autoDismiss)

        // 4) Foreground YouTube for 3.5m -> blocked within 10m global cap, fires once 10m elapses!
        let yt = FocusStateTracker()
        yt.observe(category: .distraction, contextKey: "web:youtube.com", epochMS: base)
        let ytNow = base + 210_000
        let blockedWithin10m = eval.evaluate(
            snapshot: yt.snapshot(nowMS: ytNow, localHour: 14),
            foreground: yt.activeForegroundSummary(nowMS: ytNow),
            secondsSinceLastInput: 5,
            playingMediaApp: "Chrome",
            micActive: false,
            currentlyShownKind: nil,
            nowMS: base + 10 * 60_000 // only 3m after stallDecision at base+7m -> MUST be blocked by 10m global cap!
        )
        XCTAssertEqual(blockedWithin10m, .keepOrNone)

        let ytDecision = eval.evaluate(
            snapshot: yt.snapshot(nowMS: ytNow, localHour: 14),
            foreground: yt.activeForegroundSummary(nowMS: ytNow),
            secondsSinceLastInput: 5,
            playingMediaApp: "Chrome",
            micActive: false,
            currentlyShownKind: nil,
            nowMS: base + 18 * 60_000 // >10m after stallDecision
        )
        if case .show(let alert) = ytDecision {
            XCTAssertEqual(alert.kind, .distraction)
            XCTAssertTrue(alert.title.contains("youtube.com"))
        } else {
            XCTFail("Expected distraction alert, got \(ytDecision)")
        }

        // 5) Thrashing -> fires .thrashing (24/7) after 10m cooldown (suppressed when typing fast >=35 k/m!), and 15m break snoozes it!
        let thrash = FocusStateTracker()
        let seq: [(ActivityCategory, String)] = [
            (.creation, "app:Ghostty"), (.comms, "app:Messages"),
            (.creation, "web:github.com"), (.comms, "web:mail.google.com"),
            (.distraction, "web:x.com"), (.comms, "app:Beeper"),
        ]
        var t = base
        for i in 0..<30 {
            thrash.observe(category: seq[i % seq.count].0, contextKey: seq[i % seq.count].1, epochMS: t)
            t += 30_000
        }
        let thrashSnapLowKeys = thrash.snapshot(nowMS: t, localHour: 15, keysPerMin: 8)
        XCTAssertEqual(thrashSnapLowKeys.state, .thrash)
        let eval3 = FocusAlertEvaluator()
        let thrashDecision = eval3.evaluate(
            snapshot: thrashSnapLowKeys,
            foreground: (.creation, "Ghostty", 20),
            secondsSinceLastInput: 3,
            playingMediaApp: nil,
            micActive: false,
            currentlyShownKind: nil,
            nowMS: t
        )
        if case .show(let alert) = thrashDecision {
            XCTAssertEqual(alert.kind, .thrashing)
            XCTAssertTrue(alert.title.contains("Thrashing"))
        } else {
            XCTFail("Expected thrashing alert, got \(thrashDecision)")
        }

        // Snooze 15m -> suppresses all alerts during break!
        let eval2 = FocusAlertEvaluator()
        eval2.snooze(minutes: 15, nowMS: t)
        let snoozed = eval2.evaluate(
            snapshot: thrashSnapLowKeys,
            foreground: (.creation, "Ghostty", 20),
            secondsSinceLastInput: 3,
            playingMediaApp: nil,
            micActive: false,
            currentlyShownKind: nil,
            nowMS: t + 5 * 60_000
        )
        XCTAssertEqual(snoozed, .keepOrNone)
    }

    func testMessagesOpsBotAndTaskAwareWorkBookmarks() {
        // Messages talking to OpsBot or CoFounder is Creation, regular Messages is Comms!
        let msgOpsBot = FocusStateTracker.classify(app: "Messages", bundleID: "com.apple.MobileSMS", url: nil, title: "OpsBot")
        XCTAssertEqual(msgOpsBot.category, .creation)
        let msgCoFounder = FocusStateTracker.classify(app: "Messages", bundleID: "com.apple.MobileSMS", url: nil, title: "CoFounder")
        XCTAssertEqual(msgCoFounder.category, .creation)
        let msgFriend = FocusStateTracker.classify(app: "Messages", bundleID: "com.apple.MobileSMS", url: nil, title: "Taylor")
        XCTAssertEqual(msgFriend.category, .comms)

        let tracker = WorkBookmarkTracker()
        let base: Int64 = 1_796_200_000_000

        // 1) Generic ChatGPT and passive ops.example.com MUST NEVER produce noisy bookmarks
        tracker.observeContext(app: "ChatGPT", bundleID: "com.openai.chat", url: nil, title: "ChatGPT", keysLast30s: 12, nowMS: base)
        tracker.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://ops.example.com/", title: "OpsBot", keysLast30s: 2, nowMS: base + 120_000)
        tracker.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.youtube.com/watch?v=1", title: "YouTube", keysLast30s: 0, nowMS: base + 240_000)
        XCTAssertTrue(tracker.activeBookmarks(nowMS: base + 245_000).isEmpty, "ChatGPT and passive OpsBot must not create bookmarks")

        // 2) Active KiCad session + interrupted Gmail draft + NEW OpsBot notification SHOULD produce bookmarks!
        tracker.observeContext(app: "pcbnew", bundleID: "org.kicad.pcbnew", url: nil, title: "BoardV1.kicad_pcb", keysLast30s: 15, nowMS: base + 300_000)
        tracker.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://mail.google.com/mail/u/1/#inbox?compose=new", title: "Compose", keysLast30s: 20, nowMS: base + 400_000)
        tracker.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.youtube.com/watch?v=2", title: "YouTube", keysLast30s: 0, nowMS: base + 460_000)
        tracker.observeNotification(appName: "Messages", bundleID: "com.apple.MobileSMS", description: "Messages, OpsBot, Decision ready", nowMS: base + 470_000)

        let bms = tracker.activeBookmarks(nowMS: base + 475_000)
        let labels = bms.map(\.label)
        XCTAssertTrue(labels.contains("New: OpsBot"))
        XCTAssertTrue(labels.contains("Gmail draft"))
        XCTAssertTrue(labels.contains("KiCad"))

        // 3) Viewing Messages (OpsBot) clears "New: OpsBot" immediately so it never nags when nothing is new!
        tracker.observeContext(app: "Messages", bundleID: "com.apple.MobileSMS", url: nil, title: "OpsBot", keysLast30s: 0, nowMS: base + 500_000)
        XCTAssertFalse(tracker.activeBookmarks(nowMS: base + 505_000).map(\.label).contains("New: OpsBot"))
    }

    func testAgentStopHookBookmarksAndWindowTargeting() {
        let tracker = WorkBookmarkTracker()
        let base: Int64 = 1_796_300_000_000

        // The user is watching YouTube while Claude (Ghostty/dyad), Codex (Codex.app/hardware), and Antigravity (Ghostty/website) finish!
        tracker.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.youtube.com/watch?v=1", title: "YouTube", keysLast30s: 0, nowMS: base)

        tracker.observeAgentStop(
            AgentStopEvent(agent: "claude", hostApp: "Ghostty", hostBundleID: "com.mitchellh.ghostty", cwd: "/Users/user/Projects/dyad", project: "dyad", sessionID: "s1", reason: "stop", tsMS: base + 10_000),
            nowMS: base + 10_000
        )
        tracker.observeAgentStop(
            AgentStopEvent(agent: "codex", hostApp: "Codex", hostBundleID: "com.openai.codex", cwd: "/Users/user/hardware", project: "hardware", sessionID: "s2", reason: "stop", tsMS: base + 20_000),
            nowMS: base + 20_000
        )
        tracker.observeAgentStop(
            AgentStopEvent(agent: "antigravity", hostApp: "Ghostty", hostBundleID: "com.mitchellh.ghostty", cwd: "/Users/user/website", project: "website", sessionID: "s3", reason: "NO_TOOL_CALL", tsMS: base + 30_000),
            nowMS: base + 30_000
        )

        let bms = tracker.activeBookmarks(nowMS: base + 35_000, excludingApp: "Google Chrome", excludingTitle: "YouTube", limit: 3)
        XCTAssertEqual(bms.count, 3)
        XCTAssertTrue(bms.contains(where: { $0.label == "Claude · dyad" && $0.windowHint == "dyad" }))
        XCTAssertTrue(bms.contains(where: { $0.label == "Codex · hardware" && $0.appName == "Codex" }))
        XCTAssertTrue(bms.contains(where: { $0.label == "Agy · website" && $0.windowHint == "website" }))

        // Switching to Ghostty window "dyad" clears ONLY Claude·dyad while keeping Agy·website!
        tracker.observeContext(app: "Ghostty", bundleID: "com.mitchellh.ghostty", url: nil, title: "zsh — dyad", keysLast30s: 5, nowMS: base + 40_000)
        let afterGhosttyA = tracker.activeBookmarks(nowMS: base + 45_000, excludingApp: "Ghostty", excludingTitle: "zsh — dyad", limit: 3)
        XCTAssertFalse(afterGhosttyA.contains(where: { $0.label == "Claude · dyad" }))
        XCTAssertTrue(afterGhosttyA.contains(where: { $0.label == "Agy · website" }), "Other Ghostty window bookmark should stay visible")
        XCTAssertTrue(afterGhosttyA.contains(where: { $0.label == "Codex · hardware" }))

        // If The user is ALREADY looking at Ghostty/dyad when Claude stops there, don't create a redundant bookmark!
        tracker.observeAgentStop(
            AgentStopEvent(agent: "claude", hostApp: "Ghostty", hostBundleID: "com.mitchellh.ghostty", cwd: "/Users/user/Projects/dyad", project: "dyad", sessionID: "s1", reason: "stop", tsMS: base + 50_000),
            nowMS: base + 50_000
        )
        XCTAssertFalse(tracker.activeBookmarks(nowMS: base + 55_000).contains(where: { $0.label == "Claude · dyad" }))

        // Visiting Codex.app clears Codex · hardware immediately
        tracker.observeContext(app: "Codex", bundleID: "com.openai.codex", url: nil, title: "Codex", keysLast30s: 0, nowMS: base + 60_000)
        XCTAssertFalse(tracker.activeBookmarks(nowMS: base + 65_000).contains(where: { $0.label == "Codex · hardware" }))
    }

    func testTaxonomyPrecedenceCodexDesktopAndAddedWorkAppsDomains() {
        // 1) AWS consoles MUST classify as Creation (never Distraction via amazon.com suffix!)
        XCTAssertEqual(FocusStateTracker.classify(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://aws.amazon.com/console/", title: "AWS").category, .creation)
        XCTAssertEqual(FocusStateTracker.classify(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://us-west-2.console.aws.amazon.com/ec2/home", title: "EC2").category, .creation)
        XCTAssertEqual(FocusStateTracker.classify(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.amazon.com/dp/B0001", title: "Amazon").category, .distraction)

        // 2) Specific comms subdomains still beat broader creation parents
        XCTAssertEqual(FocusStateTracker.classify(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://mail.google.com/mail/u/1/", title: "Inbox").category, .comms)
        XCTAssertEqual(FocusStateTracker.classify(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://meet.google.com/abc-def", title: "Meet").category, .comms)
        XCTAssertEqual(FocusStateTracker.classify(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://message.alibaba.com/chat", title: "Alibaba Chat").category, .comms)
        XCTAssertEqual(FocusStateTracker.classify(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.alibaba.com/product-detail/123.html", title: "Supplier").category, .creation)

        // 3) Codex Desktop (bundleID com.openai.codex even when macOS app name is "ChatGPT") -> Creation
        let codex = FocusStateTracker.classify(app: "ChatGPT", bundleID: "com.openai.codex", url: nil, title: "Demo PCB")
        XCTAssertEqual(codex.category, .creation)
        XCTAssertEqual(codex.contextKey, "app:Codex")

        // 4) Added Creation apps, Comms apps, and Mullvad Browser
        for (app, bid) in [
            ("PCB Editor", "org.kicad.pcbnew"),
            ("Schematic Editor", "org.kicad.eeschema"),
            ("KiCad", "org.kicad.kicad"),
            ("FreeCAD", "org.freecad.FreeCAD"),
            ("Joulescope", "com.jetperch.joulescope"),
            ("Antigravity", "com.google.antigravity"),
        ] {
            XCTAssertEqual(FocusStateTracker.classify(app: app, bundleID: bid, url: nil, title: "Project").category, .creation, "Expected \(app) to be creation")
        }
        XCTAssertEqual(FocusStateTracker.classify(app: "Zoom", bundleID: "us.zoom.xos", url: nil, title: "Meeting").category, .comms)
        XCTAssertTrue(FocusStateTracker.isBrowser(app: "Mullvad Browser", bundleID: "net.mullvad.mullvadbrowser"))
        XCTAssertEqual(FocusStateTracker.classify(app: "Mullvad Browser", bundleID: "net.mullvad.mullvadbrowser", url: "https://github.com/org/repo", title: "GitHub").category, .creation)

        // 5) Added 16 business/engineering domains
        let addedDomains = [
            "app.mercury.com", "app.mercury.com", "app.kit.com", "cousinsuk.com",
            "alibaba.com", "sunra.ai", "dashboard.stripe.com", "app.gusto.com",
            "ship.pirateship.com", "app.openseo.so", "ops.example.com", "preview.vercel.app",
            "chatgpt.site", "admin.openai.com", "us.posthog.com", "business.facebook.com",
        ]
        for host in addedDomains {
            XCTAssertEqual(
                FocusStateTracker.classify(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://\(host)/dashboard", title: "Work").category,
                .creation,
                "Expected \(host) to classify as creation"
            )
        }
    }

    func testMessagesEmptyTitlePendingFrameIsTransientNoise() {
        // Pending activation frame (empty title, nil role) -> noise (prevents Messages -> OpsBot bounces)
        XCTAssertTrue(FocusStateTracker.isTransientNoise(app: "Messages", bundleID: "com.apple.MobileSMS", url: nil, title: "", role: nil))
        XCTAssertTrue(FocusStateTracker.isTransientNoise(app: "Messages", bundleID: "com.apple.MobileSMS", url: nil, title: nil, role: nil))
        // Real Messages window with title or AXWindow role -> NOT noise
        XCTAssertFalse(FocusStateTracker.isTransientNoise(app: "Messages", bundleID: "com.apple.MobileSMS", url: nil, title: "OpsBot", role: "AXWindow"))
        XCTAssertFalse(FocusStateTracker.isTransientNoise(app: "Messages", bundleID: "com.apple.MobileSMS", url: nil, title: "Taylor", role: nil))
        XCTAssertFalse(FocusStateTracker.isTransientNoise(app: "Messages", bundleID: "com.apple.MobileSMS", url: nil, title: "", role: "AXWindow"))

        // End-to-end: switching from Ghostty -> pending Messages(nil) -> Messages("OpsBot") produces 0 mode switches!
        let tracker = FocusStateTracker()
        let base: Int64 = 1_796_400_000_000
        var ghostty = WindowContext(state: "active"); ghostty.app = "Ghostty"; ghostty.bundleID = "com.mitchellh.ghostty"; ghostty.role = "AXWindow"; ghostty.title = "zsh"
        var msgPending = WindowContext(state: "active"); msgPending.app = "Messages"; msgPending.bundleID = "com.apple.MobileSMS"; msgPending.title = nil; msgPending.role = nil
        var msgOpsBot = WindowContext(state: "active"); msgOpsBot.app = "Messages"; msgOpsBot.bundleID = "com.apple.MobileSMS"; msgOpsBot.title = "OpsBot"; msgOpsBot.role = "AXWindow"

        tracker.observe(context: ghostty, epochMS: base)
        tracker.observe(context: msgPending, epochMS: base + 60_000)
        tracker.observe(context: msgOpsBot, epochMS: base + 60_100)
        let snap = tracker.snapshot(nowMS: base + 180_000, localHour: 14)
        XCTAssertEqual(snap.creationFraction, 1.0, accuracy: 0.001)
        XCTAssertEqual(snap.commsFraction, 0.0, accuracy: 0.001)
    }

    func testCodexDesktopBookmarkAndParallelGhosttyAgentCollisions() {
        let tracker = WorkBookmarkTracker()
        let base: Int64 = 1_796_500_000_000

        // 1) Codex Desktop (app="ChatGPT", bundleID="com.openai.codex") SHOULD produce an engineering bookmark!
        tracker.observeContext(app: "ChatGPT", bundleID: "com.openai.codex", url: nil, title: "Demo PCB", keysLast30s: 15, nowMS: base, role: "AXWindow")
        tracker.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.youtube.com/watch?v=1", title: "YouTube", keysLast30s: 0, nowMS: base + 90_000, role: "AXWindow")
        let codexBms = tracker.activeBookmarks(nowMS: base + 95_000)
        XCTAssertTrue(codexBms.contains(where: { $0.id == "eng:codex" && $0.label == "Codex" && $0.bundleID == "com.openai.codex" }))

        // Visiting generic ChatGPT (com.openai.chat) must NOT clear Codex Desktop's bookmark!
        tracker.observeContext(app: "ChatGPT", bundleID: "com.openai.chat", url: nil, title: "ChatGPT", keysLast30s: 5, nowMS: base + 100_000, role: "AXWindow")
        XCTAssertTrue(tracker.activeBookmarks(nowMS: base + 105_000).contains(where: { $0.id == "eng:codex" }))

        // 2) Parallel Ghostty Antigravity sessions in ~/Downloads MUST NOT overwrite each other!
        tracker.observeContext(app: "Google Chrome", bundleID: "com.google.Chrome", url: "https://www.youtube.com/watch?v=2", title: "YouTube", keysLast30s: 0, nowMS: base + 110_000, role: "AXWindow")
        tracker.observeAgentStop(
            AgentStopEvent(agent: "antigravity", hostApp: "Ghostty", hostBundleID: "com.mitchellh.ghostty", cwd: "/Users/user/Downloads", project: "Downloads", sessionID: "ef061dc8-493e", reason: "NO_TOOL_CALL", tsMS: base + 120_000, tty: "ttys004", pid: 1001),
            nowMS: base + 120_000
        )
        tracker.observeAgentStop(
            AgentStopEvent(agent: "antigravity", hostApp: "Ghostty", hostBundleID: "com.mitchellh.ghostty", cwd: "/Users/user/Downloads", project: "Downloads", sessionID: "bd3ca98c-241d", reason: "NO_TOOL_CALL", tsMS: base + 125_000, tty: "ttys009", pid: 1002),
            nowMS: base + 125_000
        )
        let parallel = tracker.activeBookmarks(nowMS: base + 130_000, limit: 5).filter { $0.id.hasPrefix("agent:antigravity:") }
        XCTAssertEqual(parallel.count, 2, "Parallel Ghostty sessions in ~/Downloads must stay distinct")
        let labels = Set(parallel.map(\.label))
        XCTAssertEqual(labels.count, 2, "Colliding parallel sessions must have distinct disambiguated labels")
        XCTAssertTrue(labels.contains("Agy · Downloads s004"))
        XCTAssertTrue(labels.contains("Agy · Downloads s009"))

        // Clicking/clearing one parallel bookmark keeps the sibling intact!
        tracker.clear(id: parallel[0].id)
        let remaining = tracker.activeBookmarks(nowMS: base + 135_000, limit: 5).filter { $0.id.hasPrefix("agent:antigravity:") }
        XCTAssertEqual(remaining.count, 1)
    }

    func testWorkingHookAndTranscriptGrowthClearStaleWaitingTurns() {
        let store = AgentInboxStore()
        let bookmarks = WorkBookmarkTracker()
        let base: Int64 = 1_796_840_000_000

        // Two parallel Antigravity sessions in ~/Downloads stop and wait on The user
        let stopA = AgentStopEvent(
            agent: "antigravity",
            hostApp: "Ghostty",
            hostBundleID: "com.mitchellh.ghostty",
            cwd: "/Users/user/Downloads",
            project: "Downloads",
            sessionID: "91c64215-left",
            reason: "NO_TOOL_CALL",
            tsMS: base,
            tty: "ttys007",
            pid: 97621,
            transcriptPath: "/tmp/left-transcript.jsonl",
            transcriptSize: 50_000,
            transcriptMtimeMS: base
        )
        let stopB = AgentStopEvent(
            agent: "antigravity",
            hostApp: "Ghostty",
            hostBundleID: "com.mitchellh.ghostty",
            cwd: "/Users/user/Downloads",
            project: "Downloads",
            sessionID: "bd3ca98c-right",
            reason: "NO_TOOL_CALL",
            tsMS: base + 1_000,
            tty: "ttys006",
            pid: 10189,
            transcriptPath: "/tmp/right-transcript.jsonl",
            transcriptSize: 80_000,
            transcriptMtimeMS: base + 1_000
        )

        store.ingest(event: stopA, nowMS: base)
        store.ingest(event: stopB, nowMS: base + 1_000)
        bookmarks.observeAgentStop(stopA, nowMS: base)
        bookmarks.observeAgentStop(stopB, nowMS: base + 1_000)
        XCTAssertEqual(store.unrespondedCount, 2)

        // 1) Working hook fires for left session ONLY -> clears ONLY left session in both Inbox and Bookmarks!
        let workingA = AgentStopEvent(
            agent: "antigravity",
            hostApp: "Ghostty",
            hostBundleID: "com.mitchellh.ghostty",
            cwd: "/Users/user/Downloads",
            project: "Downloads",
            sessionID: "91c64215-left",
            reason: "working",
            tsMS: base + 10_000,
            tty: "ttys007",
            pid: 97621,
            phase: "working"
        )
        XCTAssertTrue(workingA.isWorkingSignal)
        let clearedByHook = store.markWorking(event: workingA, nowMS: base + 10_000)
        bookmarks.observeAgentWorking(workingA)
        XCTAssertEqual(clearedByHook.count, 1)
        XCTAssertEqual(clearedByHook.first?.sessionID, "91c64215-left")
        XCTAssertEqual(store.unrespondedCount, 1)
        XCTAssertEqual(store.turns.first?.sessionID, "bd3ca98c-right")
        XCTAssertFalse(bookmarks.activeBookmarks(nowMS: base + 10_500, limit: 5).contains(where: { $0.id.contains("91c64215-left") }))
        XCTAssertTrue(bookmarks.activeBookmarks(nowMS: base + 10_500, limit: 5).contains(where: { $0.id.contains("bd3ca98c-right") }))

        // 2) Transcript-growth check ignores writes within 5s post-stop grace period
        let withinGrace = store.pruneActiveTranscripts(nowMS: base + 4_000) { path in
            if path == "/tmp/right-transcript.jsonl" { return (size: 80_200, mtimeMS: base + 4_000) }
            return nil
        }
        XCTAssertTrue(withinGrace.isEmpty, "Post-stop flush within 5s grace must not clear waiting turn")
        XCTAssertEqual(store.unrespondedCount, 1)

        // 3) Transcript growth > 5s after stop proves right session resumed working -> clears automatically!
        let afterResume = store.pruneActiveTranscripts(nowMS: base + 30_000) { path in
            if path == "/tmp/right-transcript.jsonl" { return (size: 84_500, mtimeMS: base + 29_000) }
            return nil
        }
        XCTAssertEqual(afterResume.count, 1)
        XCTAssertEqual(afterResume.first?.sessionID, "bd3ca98c-right")
        XCTAssertEqual(store.unrespondedCount, 0)
    }

    func testFocusedTurnMatchingAcrossSplitPanesAndDesktop() {
        let store = AgentInboxStore()
        let base: Int64 = 1_796_850_000_000

        let leftPane = store.ingest(
            event: AgentStopEvent(
                agent: "antigravity",
                hostApp: "Ghostty",
                hostBundleID: "com.mitchellh.ghostty",
                cwd: "/Users/user/Downloads",
                project: "Downloads",
                sessionID: "left-sid",
                reason: "NO_TOOL_CALL",
                tsMS: base,
                tty: "ttys007",
                ghosttyTerminalID: "TERM-LEFT"
            ),
            nowMS: base
        )!
        let rightPane = store.ingest(
            event: AgentStopEvent(
                agent: "codex",
                hostApp: "Ghostty",
                hostBundleID: "com.mitchellh.ghostty",
                cwd: "/Users/user/Downloads",
                project: "Downloads",
                sessionID: "right-sid",
                reason: "stop",
                tsMS: base + 1_000,
                tty: "ttys006",
                ghosttyTerminalID: "TERM-RIGHT"
            ),
            nowMS: base + 1_000
        )!
        let claudeDesktop = store.ingest(
            event: AgentStopEvent(
                agent: "claude",
                hostApp: "Claude",
                hostBundleID: "com.anthropic.claudefordesktop",
                reason: "stop",
                tsMS: base + 2_000,
                surface: .desktop
            ),
            nowMS: base + 2_000
        )!

        // Exact Ghostty split-pane match highlights ONLY the focused pane even in the same folder!
        XCTAssertEqual(
            store.focusedTurnID(app: "Ghostty", bundleID: "com.mitchellh.ghostty", windowTitle: "/Users/user/Downloads", activeGhosttyTerminalID: "TERM-LEFT"),
            leftPane.id
        )
        XCTAssertEqual(
            store.focusedTurnID(app: "Ghostty", bundleID: "com.mitchellh.ghostty", windowTitle: "/Users/user/Downloads", activeGhosttyTerminalID: "TERM-RIGHT"),
            rightPane.id
        )
        // Focusing a third non-waiting Ghostty pane highlights NOTHING!
        XCTAssertNil(
            store.focusedTurnID(app: "Ghostty", bundleID: "com.mitchellh.ghostty", windowTitle: "/Users/user/Downloads", activeGhosttyTerminalID: "TERM-OTHER")
        )
        // Focusing Claude Desktop highlights Claude Desktop turn; focusing Chrome YouTube highlights nothing!
        XCTAssertEqual(
            store.focusedTurnID(app: "Claude", bundleID: "com.anthropic.claudefordesktop", windowTitle: "Claude"),
            claudeDesktop.id
        )
        XCTAssertNil(
            store.focusedTurnID(app: "Google Chrome", bundleID: "com.google.Chrome", windowTitle: "YouTube", url: "https://youtube.com")
        )
    }

    func testWorkingHookWithDifferentSessionIDNeverWipesSharedDaemonPID() {
        let store = AgentInboxStore()
        let bookmarks = WorkBookmarkTracker()
        let base: Int64 = 1_797_160_000_000

        // Two distinct Codex/ChatGPT sessions sharing the exact same app-server daemon PID (91680)
        let stopA = AgentStopEvent(
            agent: "codex",
            hostApp: "ChatGPT",
            hostBundleID: "com.openai.codex",
            cwd: "/Users/user/Downloads",
            project: "Downloads",
            sessionID: "01a186d8-real-a",
            reason: "stop",
            tsMS: base,
            pid: 91680,
            windowTitle: "Review acme-corp SEO audit",
            surface: .desktop
        )
        let stopB = AgentStopEvent(
            agent: "codex",
            hostApp: "Ghostty",
            hostBundleID: "com.mitchellh.ghostty",
            cwd: "/Users/user/Downloads",
            project: "Downloads",
            sessionID: "01a26a0f-cli-b",
            reason: "stop",
            tsMS: base + 1_000,
            pid: 41434,
            windowTitle: "Explain beta invite flow",
            surface: .cli
        )
        store.ingest(event: stopA, nowMS: base)
        store.ingest(event: stopB, nowMS: base + 1_000)
        bookmarks.observeAgentStop(stopA, nowMS: base)
        bookmarks.observeAgentStop(stopB, nowMS: base + 1_000)
        XCTAssertEqual(store.unrespondedCount, 2)

        // Ephemeral helper thread spawns 1.2s later with a DIFFERENT sessionID on the SAME daemon PID (91680)
        let helperWorking = AgentStopEvent(
            agent: "codex",
            hostApp: "ChatGPT",
            hostBundleID: "com.openai.codex",
            cwd: "/Users/user/Downloads",
            project: "Downloads",
            sessionID: "01a26f05-ephemeral-helper",
            reason: "working",
            tsMS: base + 1_200,
            pid: 91680,
            phase: "working"
        )
        let clearedByHelper = store.markWorking(event: helperWorking, nowMS: base + 1_200)
        bookmarks.observeAgentWorking(helperWorking)
        XCTAssertTrue(clearedByHelper.isEmpty, "Different sessionID on shared daemon PID must NEVER wipe real waiting turn")
        XCTAssertEqual(store.unrespondedCount, 2)
        XCTAssertTrue(bookmarks.activeBookmarks(nowMS: base + 1_500, limit: 5).contains(where: { $0.id.contains("01a186d8-real-a") }))

        // Another Codex CLI terminal on the SAME managed-daemon PID (41434) with a DIFFERENT sessionID must not wipe stopB
        let otherCLIWorking = AgentStopEvent(
            agent: "codex",
            hostApp: "Ghostty",
            hostBundleID: "com.mitchellh.ghostty",
            cwd: "/Users/user/Projects/dyad",
            project: "dyad",
            sessionID: "01a26fff-other-cli",
            reason: "working",
            tsMS: base + 2_000,
            pid: 41434,
            phase: "working"
        )
        XCTAssertTrue(store.markWorking(event: otherCLIWorking, nowMS: base + 2_000).isEmpty)
        XCTAssertEqual(store.unrespondedCount, 2)

        // Exact sessionID match clears ONLY stopA, keeping stopB intact
        let realWorkingA = AgentStopEvent(
            agent: "codex",
            hostApp: "ChatGPT",
            hostBundleID: "com.openai.codex",
            cwd: "/Users/user/Downloads",
            project: "Downloads",
            sessionID: "01a186d8-real-a",
            reason: "working",
            tsMS: base + 5_000,
            pid: 91680,
            phase: "working"
        )
        let clearedReal = store.markWorking(event: realWorkingA, nowMS: base + 5_000)
        bookmarks.observeAgentWorking(realWorkingA)
        XCTAssertEqual(clearedReal.map(\.sessionID), ["01a186d8-real-a"])
        XCTAssertEqual(store.unrespondedCount, 1)
        XCTAssertEqual(store.turns.first?.sessionID, "01a26a0f-cli-b")
        XCTAssertFalse(bookmarks.activeBookmarks(nowMS: base + 5_500, limit: 5).contains(where: { $0.id.contains("01a186d8-real-a") }))
        XCTAssertTrue(bookmarks.activeBookmarks(nowMS: base + 5_500, limit: 5).contains(where: { $0.id.contains("01a26a0f-cli-b") }))
    }

    func testAgentInboxPersistenceRoundTripAndDeadPIDPruning() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-inbox-persist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let stateURL = tmpDir.appendingPathComponent("agent-inbox-state.json")

        let base: Int64 = 1_797_162_000_000
        let store1 = AgentInboxStore()
        let questionTurn = try XCTUnwrap(store1.ingest(
            event: AgentStopEvent(
                agent: "antigravity",
                hostApp: "Ghostty",
                hostBundleID: "com.mitchellh.ghostty",
                cwd: "/Users/user/Dropbox/Acme/monorepo",
                project: "monorepo",
                sessionID: "92910cb9",
                reason: "ask_question",
                tsMS: base,
                tty: "ttys012",
                pid: 69917,
                windowTitle: "ProgrammerNeeds Product Submission Launch",
                lastAnswer: "Should we add the badge to the footer?",
                ghosttyTerminalID: "TERM-LIVE",
                surface: .cli,
                phase: "waiting"
            ),
            nowMS: base
        ))
        XCTAssertTrue(questionTurn.isWaitingOnQuestion)

        let deadCLITurn = try XCTUnwrap(store1.ingest(
            event: AgentStopEvent(
                agent: "codex",
                hostApp: "Ghostty",
                hostBundleID: "com.mitchellh.ghostty",
                cwd: "/tmp/dead",
                project: "dead",
                sessionID: "dead-cli",
                reason: "stop",
                tsMS: base + 1_000,
                pid: 22206,
                surface: .cli
            ),
            nowMS: base + 1_000
        ))
        let desktopTurn = try XCTUnwrap(store1.ingest(
            event: AgentStopEvent(
                agent: "codex",
                hostApp: "ChatGPT",
                hostBundleID: "com.openai.codex",
                sessionID: "desktop-1",
                reason: "stop",
                tsMS: base + 2_000,
                pid: 99999,
                surface: .desktop
            ),
            nowMS: base + 2_000
        ))
        let debugTurn = try XCTUnwrap(store1.ingest(
            event: AgentStopEvent(
                agent: "claude",
                hostApp: "Ghostty",
                sessionID: "debug-1",
                reason: "stop",
                tsMS: base + 3_000,
                surface: .cli
            ),
            nowMS: base + 3_000
        ))

        XCTAssertTrue(store1.save(to: stateURL, excludingIDs: [debugTurn.id], nowMS: base + 4_000))

        // Restore into a fresh store after simulated app restart (debug turn must be excluded)
        let store2 = AgentInboxStore()
        let restored = store2.load(from: stateURL, nowMS: base + 10_000)
        XCTAssertEqual(restored, 3)
        XCTAssertNil(store2.turn(id: debugTurn.id))
        XCTAssertEqual(store2.turn(id: questionTurn.id)?.isWaitingOnQuestion, true)
        XCTAssertEqual(store2.turn(id: questionTurn.id)?.ghosttyTerminalID, "TERM-LIVE")

        // Dead-PID pruning removes ONLY exited CLI processes (22206), never live CLI (69917) or Desktop (99999)
        let pruned = store2.pruneDeadProcesses { pid in pid == 69917 }
        XCTAssertEqual(pruned.map(\.id), [deadCLITurn.id])
        XCTAssertEqual(store2.unrespondedCount, 2)
        XCTAssertNotNil(store2.turn(id: questionTurn.id))
        XCTAssertNotNil(store2.turn(id: desktopTurn.id))
    }

    func testTodayVectorsIntradayProgressionAndTaxonomy() {
        let ch = FocusStateTracker.classify(
            app: "Google Chrome",
            bundleID: "com.google.Chrome",
            url: "https://www.youtube.com/@Acme",
            title: "youtube.com/@Acme"
        )
        XCTAssertEqual(ch.category, .creation)

        let tracker = FocusStateTracker()
        let cal = Calendar.current
        var comps = cal.dateComponents([.year, .month, .day], from: Date())
        comps.hour = 10
        comps.minute = 0
        comps.second = 0
        let t0 = Int64((cal.date(from: comps) ?? Date()).timeIntervalSince1970 * 1000)

        // Feed 3 hours of uninterrupted deep research (Docs -> arXiv -> Claude) in 8-min increments
        // (under the 10-min single-span cap)
        for i in 0..<22 {
            let ts = t0 + Int64(i) * 8 * 60 * 1000
            if i < 8 {
                tracker.observe(category: .creation, contextKey: "web:docs.google.com", epochMS: ts)
            } else if i < 15 {
                tracker.observe(category: .creation, contextKey: "web:arxiv.org", epochMS: ts)
            } else {
                tracker.observe(category: .creation, contextKey: "app:Claude", epochMS: ts)
            }
            // Brief refresh within same category so spans close cleanly
            tracker.observe(category: .creation, contextKey: "app:Ghostty", epochMS: ts + 7 * 60 * 1000)
        }
        let endMS = t0 + 22 * 8 * 60 * 1000
        let snap = tracker.snapshot(nowMS: endMS)
        let tv = snap.todayVectors

        XCTAssertGreaterThanOrEqual(tv.points.count, 3)
        XCTAssertGreaterThan(tv.flow, 60)
        XCTAssertGreaterThan(tv.research, 45)
        XCTAssertGreaterThan(tv.points.last?.research ?? 0, tv.points.first?.research ?? 0)
    }

    func testWorkbenchClassificationAndFastEarlyDayPace() {
        // Workbench is the user's primary orchestration app and must classify as creation (not .other).
        let cap = FocusStateTracker.classify(app: "Workbench", bundleID: "org.example.workbench", url: nil, title: "Workbench")
        XCTAssertEqual(cap.category, .creation)
        XCTAssertEqual(cap.contextKey, "app:Workbench")

        let tracker = FocusStateTracker()
        let cal = Calendar.current
        var comps = cal.dateComponents([.year, .month, .day], from: Date())
        comps.hour = 10
        comps.minute = 0
        comps.second = 0
        let t0 = Int64((cal.date(from: comps) ?? Date()).timeIntervalSince1970 * 1000)

        // Feed 45 minutes of focused Workbench + GitHub + Docs work with realistic 30s presence heartbeats
        for i in 0..<9 {
            let ts = t0 + Int64(i) * 5 * 60 * 1000
            let key = i % 3 == 0 ? "app:Workbench" : (i % 3 == 1 ? "web:github.com" : "web:docs.google.com")
            tracker.observe(category: .creation, contextKey: key, epochMS: ts)
            for step in 1...9 {
                tracker.updatePresence(secondsSinceLastInput: 2, collectorsAllowed: true, nowMS: ts + Int64(step) * 30_000, activeContext: nil)
            }
        }
        let endMS = t0 + 45 * 60 * 1000
        let tv = tracker.snapshot(nowMS: endMS).todayVectors
        XCTAssertTrue(tv.isOnPace)
        XCTAssertGreaterThanOrEqual(tv.points.count, 3, "15-min intraday grid should produce >=3 points within 45 min")
        XCTAssertGreaterThan(tv.flow, 60, "45 min of clean deep work should clear Flow > 60 promptly")
        XCTAssertGreaterThan(tv.external, 30, "45 min of Workbench + GitHub should clear Outward > 30 on pace")
        XCTAssertGreaterThan(tv.research, 30, "45 min of Workbench + Docs should clear Inward > 30 on pace")

        // Distraction morning must still score low even with pace scaling active!
        let distTracker = FocusStateTracker()
        for i in 0..<9 {
            let ts = t0 + Int64(i) * 5 * 60 * 1000
            distTracker.observe(category: .distraction, contextKey: "web:youtube.com", epochMS: ts)
            for step in 1...9 {
                distTracker.updatePresence(secondsSinceLastInput: 2, collectorsAllowed: true, nowMS: ts + Int64(step) * 30_000, activeContext: nil)
            }
        }
        let distTV = distTracker.snapshot(nowMS: endMS).todayVectors
        XCTAssertEqual(distTV.flow, 0)
        XCTAssertLessThan(distTV.external, 5)
        XCTAssertLessThan(distTV.research, 5)
    }

    func testHydrateDayVectorsPreservesSingleWindowDeepWorkAndURLs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("focus-hydrate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cal = Calendar.current
        var comps = cal.dateComponents([.year, .month, .day], from: Date())
        comps.hour = 11
        comps.minute = 0
        comps.second = 0
        let startDate = cal.date(from: comps) ?? Date()
        let t0 = Int64(startDate.timeIntervalSince1970 * 1000)
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM"
        let dbURL = dir.appendingPathComponent("\(fmt.string(from: startDate)).sqlite")

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let schema = """
        CREATE TABLE contexts(id INTEGER PRIMARY KEY, json TEXT NOT NULL);
        CREATE TABLE events(id INTEGER PRIMARY KEY, session_id INTEGER, seq INTEGER, epoch_ms INTEGER, kind INTEGER, context_id INTEGER, detail TEXT);
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)

        let capJSON = #"{"state":"active","app":"Workbench","bundleID":"org.example.workbench","title":"Workbench"}"#
        let chromeJSON = #"{"state":"active","app":"Google Chrome","bundleID":"com.google.Chrome","title":"Tab"}"#
        sqlite3_exec(db, "INSERT INTO contexts(id,json) VALUES (1,'\(capJSON)'),(2,'\(chromeJSON)');", nil, nil, nil)

        var seq = 1
        func insertEvent(ms: Int64, kind: Int, ctxID: Int?, detail: String?) {
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT INTO events(session_id,seq,epoch_ms,kind,context_id,detail) VALUES (1,?,?,?,?,?)", -1, &stmt, nil)
            sqlite3_bind_int64(stmt, 1, Int64(seq)); seq += 1
            sqlite3_bind_int64(stmt, 2, ms)
            sqlite3_bind_int64(stmt, 3, Int64(kind))
            if let ctxID { sqlite3_bind_int64(stmt, 4, Int64(ctxID)) } else { sqlite3_bind_null(stmt, 4) }
            if let detail { sqlite3_bind_text(stmt, 5, (detail as NSString).utf8String, -1, nil) } else { sqlite3_bind_null(stmt, 5) }
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }

        // 25 minutes continuous in Workbench with 1-min kind=5 active heartbeats + benign IMU pause & unlocked kind=4 events
        insertEvent(ms: t0, kind: 1, ctxID: 1, detail: nil)
        for m in 1...25 {
            insertEvent(ms: t0 + Int64(m) * 60_000, kind: 5, ctxID: nil, detail: "active")
            if m == 10 { insertEvent(ms: t0 + Int64(m) * 60_000 + 500, kind: 4, ctxID: nil, detail: "imu:IMU paused") }
            if m == 15 { insertEvent(ms: t0 + Int64(m) * 60_000 + 500, kind: 4, ctxID: nil, detail: "unlocked") }
        }
        // Switch to Chrome (no doc on kind=1) followed immediately by kind=6 URL metadata for docs.google.com for 15 minutes
        let tChrome = t0 + 25 * 60_000
        insertEvent(ms: tChrome, kind: 1, ctxID: 2, detail: nil)
        insertEvent(ms: tChrome + 1_000, kind: 6, ctxID: nil, detail: #"{"app":"Google Chrome","bundle_id":"com.google.Chrome","url":"https://docs.google.com/document/d/123","title":"Spec"}"#)
        for m in 1...15 {
            insertEvent(ms: tChrome + Int64(m) * 60_000, kind: 5, ctxID: nil, detail: "active")
        }

        let tracker = FocusStateTracker()
        tracker.hydrateDayVectors(fromDeviceDirectory: dir, nowMS: tChrome + 15 * 60_000)
        let tv = tracker.snapshot(nowMS: tChrome + 15 * 60_000).todayVectors

        // Previously: single-window Workbench bout was chopped to 20s and Chrome had no URL!
        // Now: full ~40 minutes (2400s) preserved, high Flow, and both Outward & Inward > 30!
        XCTAssertGreaterThan(tv.activeSeconds, 35 * 60, "Should preserve full 40-min active session via kind=5 heartbeats")
        XCTAssertGreaterThan(tv.flow, 60, "Unbroken 40m deep bout should score high Flow despite imu:IMU paused / unlocked")
        XCTAssertGreaterThanOrEqual(tv.external, 25, "25m of Workbench shipping time should register clearly on Outward")
        XCTAssertGreaterThan(tv.research, 40, "Workbench + kind=6 Google Docs URL should register on Inward")
    }

    func testRollingVectorsRespondSharplyToRecentModeShifts() {
        XCTAssertEqual(FocusVectorWindow.m15.next, .m30)
        XCTAssertEqual(FocusVectorWindow.m30.next, .h1)
        XCTAssertEqual(FocusVectorWindow.h1.next, .day)
        XCTAssertEqual(FocusVectorWindow.day.next, .m15)

        let tracker = FocusStateTracker()
        let cal = Calendar.current
        var comps = cal.dateComponents([.year, .month, .day], from: Date())
        comps.hour = 9
        comps.minute = 0
        comps.second = 0
        let t0 = Int64((cal.date(from: comps) ?? Date()).timeIntervalSince1970 * 1000)

        // 4 hours of pure Inward research (Google Docs + arXiv) — builds strong full-day cumulative inertia
        for m in 0..<240 {
            let ts = t0 + Int64(m) * 60_000
            let key = (m % 2 == 0) ? "web:docs.google.com" : "web:arxiv.org"
            tracker.observe(category: .creation, contextKey: key, epochMS: ts)
            tracker.updatePresence(secondsSinceLastInput: 2, collectorsAllowed: true, nowMS: ts + 30_000, activeContext: nil)
        }

        // Next 12 minutes: pure Outward shipping (Stripe + Superhuman)
        let tShip = t0 + 240 * 60_000
        for m in 0..<12 {
            let ts = tShip + Int64(m) * 60_000
            let key = (m % 2 == 0) ? "web:dashboard.stripe.com" : "app:Superhuman"
            let cat: ActivityCategory = (m % 2 == 0) ? .creation : .comms
            tracker.observe(category: cat, contextKey: key, epochMS: ts)
            tracker.updatePresence(secondsSinceLastInput: 2, collectorsAllowed: true, nowMS: ts + 30_000, activeContext: nil)
        }
        let afterShipMS = tShip + 12 * 60_000
        let snapShip = tracker.snapshot(nowMS: afterShipMS, vectorWindow: .m30)

        // Rolling 30m window (10m kernel) MUST immediately show high Outward and collapsed Inward!
        XCTAssertEqual(snapShip.vectorsWindow, .m30)
        XCTAssertEqual(snapShip.liveVectors.points.count, 15)
        XCTAssertGreaterThan(snapShip.liveVectors.external, 75, "12m of Stripe+Superhuman must spike rolling Outward > 75")
        XCTAssertLessThan(snapShip.liveVectors.research, 15, "Rolling Inward must drop cleanly < 15 after 12m away from research")
        // Verify contrast across the 30m curve itself (earlier point = high Inward, latest point = high Outward)
        let earlyPt = snapShip.liveVectors.points[2]
        let latestPt = snapShip.liveVectors.points.last!
        XCTAssertGreaterThan(earlyPt.research - latestPt.research, 60, "30m sparkline must clearly show the Inward drop")
        XCTAssertGreaterThan(latestPt.external - earlyPt.external, 60, "30m sparkline must clearly show the Outward surge")

        // Next 10 minutes: pure YouTube distraction -> rolling Flow must plummet cleanly!
        for m in 0..<10 {
            let ts = afterShipMS + Int64(m) * 60_000
            tracker.observe(category: .distraction, contextKey: "web:youtube.com", epochMS: ts)
            tracker.updatePresence(secondsSinceLastInput: 2, collectorsAllowed: true, nowMS: ts + 30_000, activeContext: nil)
        }
        let afterDriftMS = afterShipMS + 10 * 60_000
        let snapDrift15 = tracker.snapshot(nowMS: afterDriftMS, vectorWindow: .m15)
        XCTAssertLessThan(snapDrift15.liveVectors.flow, 15, "10m of YouTube must crash rolling Flow < 15 (even after 4h of morning deep work!)")
        XCTAssertGreaterThan(snapDrift15.todayVectors.flow, 50, "Full-day todayVectors remains anchored to the 4h deep morning")
    }

    func testPermissionDeniedBrowserAndMessagesDoNotFreezePriorCreationAppAndShortBurstsDontPeg100() {
        let tracker = FocusStateTracker()
        let base: Int64 = 1_797_980_000_000

        // 1. User briefly opens Preview (creation), then switches to Chrome and Messages while
        //    macOS Accessibility permission is still denied (empty title/url/role).
        var preview = WindowContext(state: "active", accessibility: "permission_denied")
        preview.app = "Preview"; preview.bundleID = "com.apple.Preview"
        tracker.observe(context: preview, epochMS: base)

        var chrome = WindowContext(state: "active", accessibility: "permission_denied")
        chrome.app = "Google Chrome"; chrome.bundleID = "com.google.Chrome"
        tracker.observe(context: chrome, epochMS: base + 60_000)

        var messages = WindowContext(state: "active", accessibility: "permission_denied")
        messages.app = "Messages"; messages.bundleID = "com.apple.MobileSMS"
        tracker.observe(context: messages, epochMS: base + 5 * 60_000)
        tracker.observe(context: chrome, epochMS: base + 9 * 60_000)

        let snap = tracker.snapshot(nowMS: base + 12 * 60_000, vectorWindow: .m30)
        XCTAssertNotEqual(snap.dominantContext, "Preview", "Permission-denied Chrome/Messages must not be dropped and leave Preview frozen")
        XCTAssertLessThan(snap.creationFraction, 0.15)
        XCTAssertLessThan(snap.liveVectors.flow, 30)
        XCTAssertLessThan(snap.liveVectors.research, 15)

        // 2. A short 75-second burst inside a 10-minute rolling kernel must NOT peg Flow/Inward to 100!
        let shortTracker = FocusStateTracker()
        shortTracker.observe(category: .creation, contextKey: "app:Preview", epochMS: base)
        shortTracker.markInactive(epochMS: base + 75_000)
        let shortSnap = shortTracker.snapshot(nowMS: base + 90_000, vectorWindow: .m30)
        XCTAssertLessThan(shortSnap.liveVectors.flow, 35, "75s in a 10m kernel should not peg Flow to 100")
        XCTAssertLessThan(shortSnap.liveVectors.research, 35, "75s in a 10m kernel should not peg Inward to 100")
    }
}
