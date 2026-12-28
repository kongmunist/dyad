import AppKit
import Carbon
import DyadCore

/// Dedicated run loop: accessibility calls and disk writes cannot delay this callback.
final class InputCapture {
    private let writer: EventWriter
    private let lock = NSLock()
    private var loop: CFRunLoop?
    private var worker: Thread?
    private var desiredRunning = false // Main-thread owned.
    private var stopRequested = false
    private var allowed = false
    private var keysEnabled = false
    private var mouseEnabled = false
    private var lastCapturedInputNS: Int64?
    private var lastKeyNS: Int64?
    private var lastMouseMoveNS: Int64?
    private var lastMouseClickNS: Int64?
    private var lastScrollNS: Int64?
    private var fiveSecondTracker = InputFiveSecondTracker()
    private var recentKeyNS: [Int64] = []   // Ring of recent non-repeat keyDown continuousNS (last 2m)
    private var recentClickNS: [Int64] = [] // Ring of recent mouseDown continuousNS (last 2m)
    private var keyCaptureGeneration = 0 // Lock protected; invalidates held keys across gaps.
    private var observedKeyGeneration = -1 // Worker owned.
    private var keyTiming = KeyPressTiming()
    private var mouseTiming = KeyPressTiming()
    private var previousKeyFlags: Int64?
    private var motion = MouseMotionBuffer() // Worker-thread owned.
    private var motionTimer: Timer?
    private var lastMotionWrite: Int64 = 0
    private let motionIntervalNS: Int64 = 50_000_000
    private var scroll = ScrollBuffer() // Worker-thread owned.
    private var scrollTimer: Timer?
    private var lastScrollWrite: Int64 = 0
    private var tap: CFMachPort? // Worker-thread owned.
    private var lastLeaderKeyMS: Int64 = 0 // Worker-thread owned.
    private var lastBrowserCycleDispatchMS: Int64 = 0 // Worker-thread owned.
    private var watchTypingForInbox = false // Lock protected.
    var onStatus: ((String) -> Void)?
    var onUnavailable: (() -> Void)?
    /// Runs after a mouse button down/up has been enqueued; never performs AX IPC here.
    var onButtonEvent: ((Record) -> Void)?
    /// Dispatched to main queue only for `\` leader chords (within 900ms of `\`).
    var onLeaderKeyDown: ((Int64, Int64, Int64) -> Void)?
    /// Dispatched to main queue on `⌘C` (`true`) or `⌘V` (`false`).
    var onClipboardShortcut: ((Bool, Int64) -> Void)?
    /// Dispatched to main queue on browser navigation/tab-search shortcuts (`⌘L`, `⌘T`, `⌘⇧A`) for AlfredCoach.
    var onBrowserNavShortcut: ((Int64) -> Void)?
    /// Dispatched to main queue on browser tab/window cycling shortcuts (`Ctrl+Tab`, `Ctrl+Shift+Tab`, `Ctrl+~`, `Cmd+~`) for AlfredCoach.
    var onBrowserCycleShortcut: ((Int64) -> Void)?
    /// Dispatched to main queue on left mouse button down so AlfredCoach distinguishes clicks from keyboard tab cycling.
    var onBrowserClick: ((Int64) -> Void)?
    /// Dispatched to main queue on non-repeat typing keyDown `(keyCode, epochMS)` only while Agent Inbox has unread turns.
    var onInboxTypingKey: ((Int64, Int64) -> Void)?
    var mayCollectMouse: Bool {
        lock.lock(); defer { lock.unlock() }
        return allowed && mouseEnabled && !stopRequested
    }

    func setWatchTypingForInbox(_ watching: Bool) {
        lock.lock(); watchTypingForInbox = watching; lock.unlock()
    }

    init(writer: EventWriter) { self.writer = writer }
    /// True while the listen-only event tap is installed and its run loop is live.
    var isTapRunning: Bool { lock.lock(); defer { lock.unlock() }; return loop != nil }
    var secondsSinceLastInput: TimeInterval? {
        lock.lock(); let last = lastCapturedInputNS; lock.unlock()
        guard let last else { return nil }
        let elapsed = Stamp.now().continuousNS - last
        return elapsed >= 0 ? Double(elapsed) / 1_000_000_000.0 : nil
    }
    /// Per-category idle seconds observed by the event tap (for reconciling against CGEventSource).
    func perCategoryIdleSeconds() -> TapCategoryIdleSeconds {
        let nowNS = Stamp.now().continuousNS
        lock.lock()
        let any = lastCapturedInputNS
        let kb = lastKeyNS
        let mv = lastMouseMoveNS
        let ck = lastMouseClickNS
        let sc = lastScrollNS
        lock.unlock()
        func sec(_ ts: Int64?) -> Double? {
            guard let ts, nowNS >= ts else { return nil }
            return Double(nowNS - ts) / 1_000_000_000.0
        }
        return TapCategoryIdleSeconds(
            anyS: sec(any),
            keyboardS: sec(kb),
            mouseMoveS: sec(mv),
            mouseClickS: sec(ck),
            scrollS: sec(sc)
        )
    }
    /// Rolling trailing 5-second keyboard & mouse action counts for `system_health`.
    func rollingInput5s() -> [String: Any] {
        let nowNS = Stamp.now().continuousNS
        lock.lock()
        let counts = fiveSecondTracker.rollingSnapshot(nowNS: nowNS)
        lock.unlock()
        return counts.dictionary(windowSeconds: 5.0)
    }
    /// Drains the completed 5-second cadence bucket (returns `nil` during sustained idle).
    func flushCompletedFiveSecondBucket() -> [String: Any]? {
        let nowNS = Stamp.now().continuousNS
        lock.lock()
        let out = fiveSecondTracker.flushBucket(nowNS: nowNS, nominalWindowS: 5.0)
        lock.unlock()
        return out
    }
    /// Live rolling input rate (keys/min, clicks/min, keys in last 30s) from the in-memory ring buffer.
    func recentActivity(windowSeconds: Double = 120.0) -> (keysPerMin: Double, clicksPerMin: Double, keysLast30s: Int) {
        let nowNS = Stamp.now().continuousNS
        let cutoff = nowNS - Int64(windowSeconds * 1_000_000_000.0)
        let cutoff30 = nowNS - 30_000_000_000
        lock.lock()
        if recentKeyNS.count > 2048 { recentKeyNS.removeAll { $0 < cutoff } }
        if recentClickNS.count > 1024 { recentClickNS.removeAll { $0 < cutoff } }
        var kWin = 0, k30 = 0
        for ts in recentKeyNS where ts >= cutoff {
            kWin += 1
            if ts >= cutoff30 { k30 += 1 }
        }
        var cWin = 0
        for ts in recentClickNS where ts >= cutoff { cWin += 1 }
        lock.unlock()
        let mins = max(0.5, windowSeconds / 60.0)
        return (Double(kWin) / mins, Double(cWin) / mins, k30)
    }
    func hadInput(within seconds: TimeInterval) -> Bool {
        lock.lock(); let last = lastCapturedInputNS; lock.unlock()
        guard let last else { return false }
        let elapsed = Stamp.now().continuousNS - last
        return elapsed >= 0 && Double(elapsed) < seconds * 1_000_000_000
    }
    func invalidatePresses() {
        lock.lock(); keyCaptureGeneration += 1; lock.unlock()
    }
    func setAllowed(_ allowed: Bool) {
        lock.lock()
        if self.allowed != allowed {
            keyCaptureGeneration += 1
            if !allowed { fiveSecondTracker.reset() }
        }
        self.allowed = allowed
        lock.unlock()
    }
    func configure(keys: Bool, mouse: Bool) {
        lock.lock(); if keysEnabled != keys || mouseEnabled != mouse { keyCaptureGeneration += 1 }; keysEnabled = keys; mouseEnabled = mouse; lock.unlock()
        if keys || mouse { start() } else { stop() }
    }
    private func start() {
        desiredRunning = true
        guard worker == nil else { return }
        lock.lock(); stopRequested = false; lock.unlock()
        let thread = Thread { [self] in run() }
        thread.name = "ActivityTracker.input"
        thread.qualityOfService = .userInteractive
        worker = thread; thread.start()
    }
    func stop() {
        desiredRunning = false
        lock.lock(); allowed = false; stopRequested = true
        let currentLoop = loop; lock.unlock()
        if let currentLoop { CFRunLoopStop(currentLoop); CFRunLoopWakeUp(currentLoop) }
        // No join on main: callback never dispatches synchronously to main.
    }
    private func run() {
        keyTiming.reset(); mouseTiming.reset(); previousKeyFlags = nil
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .mouseMoved,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .rightMouseDown, .otherMouseDown,
            .leftMouseUp, .rightMouseUp, .otherMouseUp, .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, pointer in
            guard let pointer else { return Unmanaged.passUnretained(event) }
            let capture = Unmanaged<InputCapture>.fromOpaque(pointer).takeUnretainedValue()
            capture.receive(type, event)
            return Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap,
                                           options: .listenOnly, eventsOfInterest: mask, callback: callback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            report("Input unavailable — grant Input Monitoring, then toggle on again")
            DispatchQueue.main.async {
                self.worker = nil; self.desiredRunning = false; self.onUnavailable?()
            }
            return
        }
        tap = port
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)!
        let current = CFRunLoopGetCurrent()!
        CFRunLoopAddSource(current, source, .commonModes)
        lock.lock(); loop = current; let shouldStop = stopRequested; lock.unlock()
        var watchdogTimer: Timer?
        if !shouldStop {
            CGEvent.tapEnable(tap: port, enable: true)
            report("Input recording enabled")
            // Watchdog catches silent OS tap disablements across sleep/wake when no disable callback fires.
            let watchdog = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
                guard let self, let activeTap = self.tap else { return }
                self.lock.lock(); let stopping = self.stopRequested; self.lock.unlock()
                if !stopping, !CGEvent.tapIsEnabled(tap: activeTap) {
                    self.keyTiming.reset(); self.mouseTiming.reset(); self.previousKeyFlags = nil
                    CGEvent.tapEnable(tap: activeTap, enable: true)
                    self.writer.submit(Record(kind: .lifecycle, payload: "input_tap_reenabled_by_watchdog"))
                    DispatchQueue.main.async { self.onStatus?("Input recording enabled") }
                }
            }
            watchdog.tolerance = 5
            RunLoop.current.add(watchdog, forMode: .common)
            watchdogTimer = watchdog
            CFRunLoopRun()
        }
        watchdogTimer?.invalidate(); watchdogTimer = nil
        motionTimer?.invalidate(); motionTimer = nil; _ = motion.drain()
        scrollTimer?.invalidate(); scrollTimer = nil; _ = scroll.drain()
        CGEvent.tapEnable(tap: port, enable: false)
        CFMachPortInvalidate(port)
        CFRunLoopRemoveSource(current, source, .commonModes)
        tap = nil
        lock.lock(); loop = nil; lock.unlock()
        DispatchQueue.main.async {
            self.worker = nil
            if self.desiredRunning { self.start() }
        }
    }
    private func report(_ message: String) {
        writer.submit(Record(kind: .lifecycle, payload: message))
        DispatchQueue.main.async { self.onStatus?(message) }
    }
    private func receive(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            keyTiming.reset(); mouseTiming.reset(); previousKeyFlags = nil
            writer.submit(Record(kind: .lifecycle, payload: "input_tap_disabled:\(type.rawValue)"))
            lock.lock(); let stopping = stopRequested; lock.unlock()
            if !stopping, let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
                let restored = CGEvent.tapIsEnabled(tap: tap)
                DispatchQueue.main.async { self.onStatus?(restored ? "Input recording enabled" : "Input tap disabled — retrying") }
            }
            return
        }
        let isKey = type == .keyDown || type == .keyUp || type == .flagsChanged
        lock.lock(); let observing = allowed && !stopRequested
        let capture = observing && (isKey ? keysEnabled : mouseEnabled)
        let keyGeneration = keyCaptureGeneration; lock.unlock()
        if observedKeyGeneration != keyGeneration {
            keyTiming.reset(); mouseTiming.reset(); previousKeyFlags = nil; observedKeyGeneration = keyGeneration
        }
        // Secure Input pauses keys and mouse: no key code, modifier, pointer or timing is recorded.
        guard observing, InputPolicy.mayRecord(isKey: isKey, secureInput: IsSecureEventInputEnabled()) else {
            keyTiming.reset(); mouseTiming.reset(); previousKeyFlags = nil; return
        }
        let now = Stamp.now()
        // Every observed movement is activity, even when mouse storage is off.
        let actionKind: InputFiveSecondTracker.ActionKind
        if type == .keyDown {
            actionKind = .keyDown
        } else if type == .keyUp {
            actionKind = .keyUp
        } else if type == .flagsChanged {
            actionKind = .keyModifier
        } else if type == .scrollWheel {
            actionKind = .mouseScroll
        } else if [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged].contains(type) {
            actionKind = .mouseMove
        } else {
            actionKind = .mouseClick
        }
        lock.lock()
        lastCapturedInputNS = now.continuousNS
        switch actionKind {
        case .keyDown, .keyUp, .keyModifier: lastKeyNS = now.continuousNS
        case .mouseMove: lastMouseMoveNS = now.continuousNS
        case .mouseClick: lastMouseClickNS = now.continuousNS
        case .mouseScroll: lastScrollNS = now.continuousNS
        }
        if capture {
            fiveSecondTracker.record(actionKind, continuousNS: now.continuousNS)
        }
        lock.unlock()
        guard capture else { return }
        let absoluteNS = Stamp.nanoseconds(mach_absolute_time())
        let source = event.timestamp
        // Preserve native event time independently. Estimate epoch time by subtracting delivery delay.
        let delay = absoluteNS >= source ? absoluteNS - source : UInt64.max
        let epoch = delay < 60_000_000_000 ? now.epochMS - Int64(delay / 1_000_000) : now.epochMS
        let stamp = Stamp(epochMS: epoch, continuousNS: now.continuousNS)
        if type == .scrollWheel {
            flushMotion() // Keep the pointer position that preceded the scroll.
            let delta = ScrollDelta(dx: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2),
                                    dy: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1),
                                    phase: event.getIntegerValueField(.scrollWheelEventScrollPhase),
                                    momentumPhase: event.getIntegerValueField(.scrollWheelEventMomentumPhase))
            let location = event.location
            let record = Record(stamp: stamp, kind: .mouseMove,
                pid: Int32(clamping: event.getIntegerValueField(.eventTargetUnixProcessID)),
                payload: delay < 60_000_000_000 ? nil : "event_clock_unmapped",
                flags: Int64(bitPattern: event.flags.rawValue), sourceNS: Int64(clamping: source),
                mouse: MouseSample(x: location.x, y: location.y, eventType: Int64(type.rawValue), scroll: delta))
            if let boundary = scroll.push(record) { submitInput(boundary); lastScrollWrite = Stamp.now().continuousNS }
            let elapsed = now.continuousNS - lastScrollWrite
            if elapsed >= motionIntervalNS { flushScroll() }
            else if scrollTimer == nil {
                let timer = Timer(timeInterval: Double(motionIntervalNS - elapsed) / 1_000_000_000,
                                  repeats: false) { [weak self] _ in self?.flushScroll() }
                scrollTimer = timer; RunLoop.current.add(timer, forMode: .common)
            }
            return
        }
        if !isKey {
            flushScroll() // Scroll rows keep their order relative to movement and clicks.
            let moving = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged].contains(type)
            let down = [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type)
            let location = event.location
            let sample = MouseSample(x: location.x, y: location.y, eventType: Int64(type.rawValue),
                button: type == .mouseMoved ? nil : event.getIntegerValueField(.mouseEventButtonNumber),
                clickCount: moving ? nil : event.getIntegerValueField(.mouseEventClickState))
            var buttonDetails: [String: Any] = [:]
            if !moving {
                buttonDetails = ["pressure": event.getDoubleValueField(.mouseEventPressure),
                    "source_pid": event.getIntegerValueField(.eventSourceUnixProcessID),
                    "source_state_id": event.getIntegerValueField(.eventSourceStateID)]
                if delay >= 60_000_000_000 { buttonDetails["event_clock_unmapped"] = true }
                buttonDetails.merge(mouseTiming.observe(code: sample.button ?? 0,
                    sourceNS: Int64(clamping: source), down: down, repeatEvent: false)) { _, new in new }
            }
            let record = Record(stamp: stamp, kind: moving ? .mouseMove : (down ? .mouseDown : .mouseUp),
                pid: Int32(clamping: event.getIntegerValueField(.eventTargetUnixProcessID)),
                payload: moving ? (delay < 60_000_000_000 ? nil : "event_clock_unmapped") : TelemetryJSON.encode(buttonDetails),
                flags: Int64(bitPattern: event.flags.rawValue), sourceNS: Int64(clamping: source), mouse: sample)
            if moving {
                motion.push(record)
                let elapsed = now.continuousNS - lastMotionWrite
                if elapsed >= motionIntervalNS { flushMotion() }
                else if motionTimer == nil {
                    let timer = Timer(timeInterval: Double(motionIntervalNS - elapsed) / 1_000_000_000,
                                      repeats: false) { [weak self] _ in self?.flushMotion() }
                    motionTimer = timer; RunLoop.current.add(timer, forMode: .common)
                }
            } else {
                if down {
                    lock.lock(); recentClickNS.append(now.continuousNS); lock.unlock()
                    if type == .leftMouseDown, let clickHandler = onBrowserClick {
                        DispatchQueue.main.async { clickHandler(epoch) }
                    }
                }
                flushMotion() // Keep the last drag/move point before a button boundary.
                if writer.submit(record) { onButtonEvent?(record) }
                else { mouseTiming.reset() }
            }
            return
        }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = Int64(bitPattern: event.flags.rawValue)
        let repeated = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if type == .keyDown {
            let cmdHeld = (flags & LeaderChordEngine.maskCommand) != 0
            let ctrlHeld = (flags & LeaderChordEngine.maskControl) != 0
            let optHeld = (flags & LeaderChordEngine.maskOption) != 0
            let ctrlOrOptHeld = ctrlHeld || optHeld
            let shiftHeld = (flags & LeaderChordEngine.maskShift) != 0

            // Browser tab/window cycling, closing, direct tab selection (`⌘1..9`), reopen (`⌘⇧T`),
            // and Back/Forward (`⌘[`/`⌘]`/`⌘←`/`⌘→`) for AlfredCoach so normal keyboard browser navigation
            // never pops up a manual portal-hunting warning.
            if let cycleHandler = onBrowserCycleShortcut {
                let isCtrlCycle = ctrlHeld && !cmdHeld && !optHeld
                    && (code == Int64(kVK_Tab) || code == Int64(kVK_ANSI_Grave))
                let isCmdCycleOrClose = cmdHeld && !ctrlHeld && !optHeld
                    && (code == Int64(kVK_ANSI_Grave) || code == Int64(kVK_ANSI_W))
                let isCmdDigitTab = cmdHeld && !ctrlHeld && !optHeld && !shiftHeld && (
                    code == Int64(kVK_ANSI_1) || code == Int64(kVK_ANSI_2) || code == Int64(kVK_ANSI_3)
                    || code == Int64(kVK_ANSI_4) || code == Int64(kVK_ANSI_5) || code == Int64(kVK_ANSI_6)
                    || code == Int64(kVK_ANSI_7) || code == Int64(kVK_ANSI_8) || code == Int64(kVK_ANSI_9)
                )
                let isCmdReopenTab = cmdHeld && shiftHeld && !ctrlHeld && !optHeld && code == Int64(kVK_ANSI_T)
                let isCmdHistoryNav = cmdHeld && !ctrlHeld && !optHeld && !shiftHeld && (
                    code == Int64(kVK_ANSI_LeftBracket) || code == Int64(kVK_ANSI_RightBracket)
                    || code == Int64(kVK_LeftArrow) || code == Int64(kVK_RightArrow)
                )
                if (isCtrlCycle || isCmdCycleOrClose || isCmdDigitTab || isCmdReopenTab || isCmdHistoryNav)
                    && (!repeated || (epoch - lastBrowserCycleDispatchMS) >= 150 || epoch < lastBrowserCycleDispatchMS) {
                    lastBrowserCycleDispatchMS = epoch
                    DispatchQueue.main.async { cycleHandler(epoch) }
                }
            }

            if !repeated {
                lock.lock()
                recentKeyNS.append(now.continuousNS)
                let watchInbox = watchTypingForInbox
                lock.unlock()

                // Leader chords (`\` keyCode 42 and follow-up within 900ms) — zero overhead on normal typing.
                if let leaderHandler = onLeaderKeyDown {
                    if code == LeaderChordEngine.keyBackslash {
                        lastLeaderKeyMS = epoch
                        DispatchQueue.main.async { leaderHandler(code, flags, epoch) }
                    } else if lastLeaderKeyMS > 0 && (epoch - lastLeaderKeyMS) <= 900 {
                        DispatchQueue.main.async { leaderHandler(code, flags, epoch) }
                    }
                }
                // Clipboard shortcuts (`⌘C` keyCode 8, `⌘V`/`⌘⇧V` keyCode 9) for AlfredCoach & paste+Enter auto-clear.
                if let clipHandler = onClipboardShortcut {
                    if cmdHeld && !ctrlOrOptHeld && ((code == 8 && !shiftHeld) || code == 9) {
                        let isCopy = (code == 8)
                        DispatchQueue.main.async { clipHandler(isCopy, epoch) }
                    }
                }
                // Browser nav/tab-search shortcuts (`⌘L` 37, `⌘T` 17, `⌘⇧A` 0+Shift) for AlfredCoach portal coaching.
                if let navHandler = onBrowserNavShortcut, cmdHeld && !ctrlOrOptHeld {
                    let isOmniboxOrNewTab = !shiftHeld && (code == 37 || code == 17)
                    let isChromeTabSearch = shiftHeld && code == 0
                    if isOmniboxOrNewTab || isChromeTabSearch {
                        DispatchQueue.main.async { navHandler(epoch) }
                    }
                }
                let isCmdSubmit = cmdHeld && !ctrlOrOptHeld && !shiftHeld && (code == 36 || code == 76)
                if watchInbox,
                   let inboxHandler = onInboxTypingKey,
                   (AgentInboxStore.isTypingKeyForAutoClear(keyCode: code, flags: flags) || isCmdSubmit) {
                    DispatchQueue.main.async { inboxHandler(code, epoch) }
                }
            }
        }
        var details: [String: Any] = ["event_type": type.rawValue,
            "keyboard_type": event.getIntegerValueField(.keyboardEventKeyboardType),
            "source_pid": event.getIntegerValueField(.eventSourceUnixProcessID),
            "source_state_id": event.getIntegerValueField(.eventSourceStateID)]
        if delay >= 60_000_000_000 { details["event_clock_unmapped"] = true }
        if type == .flagsChanged {
            details["flags_before"] = previousKeyFlags
            details["flags_after"] = flags
        } else {
            details.merge(keyTiming.observe(code: code, sourceNS: Int64(clamping: source),
                down: type == .keyDown, repeatEvent: repeated)) { _, new in new }
        }
        previousKeyFlags = flags
        let accepted = writer.submit(Record(stamp: stamp,
                             kind: type == .keyDown ? .keyDown : (type == .keyUp ? .keyUp : .modifiers),
                             pid: Int32(clamping: event.getIntegerValueField(.eventTargetUnixProcessID)),
                             payload: TelemetryJSON.encode(details), keyCode: code, flags: flags,
                             isRepeat: repeated, sourceNS: Int64(clamping: source)))
        if !accepted { keyTiming.reset(); mouseTiming.reset(); previousKeyFlags = nil }

    }
    private func flushScroll() {
        scrollTimer?.invalidate(); scrollTimer = nil
        guard let record = scroll.drain() else { return }
        submitInput(record); lastScrollWrite = Stamp.now().continuousNS
    }
    /// Writes a buffered pointer row unless mouse recording stopped or Secure Input began meanwhile.
    private func submitInput(_ record: Record) {
        lock.lock(); let capture = allowed && mouseEnabled && !stopRequested; lock.unlock()
        guard capture, InputPolicy.mayRecord(isKey: false, secureInput: IsSecureEventInputEnabled()) else { return }
        writer.submit(record)
    }
    private func flushMotion() {
        motionTimer?.invalidate(); motionTimer = nil
        guard let record = motion.drain() else { return }
        lock.lock(); let capture = allowed && mouseEnabled && !stopRequested; lock.unlock()
        // A point buffered just before Secure Input began is dropped, like the live events.
        guard capture, InputPolicy.mayRecord(isKey: false, secureInput: IsSecureEventInputEnabled()) else { return }
        writer.submit(record); lastMotionWrite = Stamp.now().continuousNS
    }

}
