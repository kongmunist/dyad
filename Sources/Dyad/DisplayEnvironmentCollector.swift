import AppKit
import DyadCore
import AudioDeviceBridge
import Darwin

/// 1 Hz hinge reads, notification-driven brightness, display topology, and change-only records.
/// Missing notifications are covered by a 5 s check on the existing 1 Hz tick;
/// unavailable notification APIs fall back to 1 Hz brightness reads.
final class DisplayEnvironmentCollector {
    var onSample: (([String: Any]) -> Void)?
    var onDisplayTopology: (([DisplayDescriptor]) -> Void)?
    private let queue = DispatchQueue(label: "Dyad.display-environment", qos: .utility)
    private let lid = LidAngleSnapshot()
    private let brightness = ScreenBrightnessSnapshot()
    private let temperatureReader: FanSpeedReader
    private let chip = DisplayEnvironmentCollector.chipBrand()
    private var filter = EnvironmentObservationFilter(confirmationIntervalMS: 300_000)
    private var lastReportedLidDegrees: Int?
    private var lastTopology: [DisplayDescriptor] = []
    private var screenMetaByID: [CGDirectDisplayID: (name: String, scale: Double)] = [:]
    private let metaLock = NSLock()
    private var allowed = false
    private var timer: DispatchSourceTimer?
    private var pendingBrightness: DispatchWorkItem?
    private var topologyObserver: NSObjectProtocol?
    private var timezoneObserver: NSObjectProtocol?
    private var themeObserver: NSObjectProtocol?
    private var ticks = 0, generation = 0
    private static let lidPollIntervalS = 2
    private static let temperaturePollIntervalS = 30
    private static let lidHysteresisDegrees = 2

    init(temperatureReader: FanSpeedReader = FanSpeedReader()) {
        self.temperatureReader = temperatureReader
        refreshScreenMetaOnMain()
        brightness.onChange = { [weak self] in self?.queue.async { [weak self] in self?.brightnessChanged() } }
        topologyObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.refreshScreenMetaOnMain()
            self.queue.async { [weak self] in
                guard let self, self.allowed else { return }
                self.brightness.start()
                self.sample(includeLid: false, includeBrightness: true, includeDisplays: true, includeNightShift: true)
            }
        }
        timezoneObserver = NotificationCenter.default.addObserver(forName: NSNotification.Name.NSSystemTimeZoneDidChange, object: nil, queue: .main) { [weak self] _ in
            NSTimeZone.resetSystemTimeZone()
            self?.queue.async { [weak self] in
                guard let self, self.allowed else { return }
                self.sample(includeLid: false, includeBrightness: false, includeTimezone: true)
            }
        }
        themeObserver = DistributedNotificationCenter.default().addObserver(forName: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self, self.allowed else { return }
                self.sample(includeLid: false, includeBrightness: false, includeNightShift: true)
            }
        }
    }
    func setAllowed(_ value: Bool) { queue.async { self.update(value) } }
    func stop() {
        if let topologyObserver { NotificationCenter.default.removeObserver(topologyObserver) }; topologyObserver = nil
        if let timezoneObserver { NotificationCenter.default.removeObserver(timezoneObserver) }; timezoneObserver = nil
        if let themeObserver { DistributedNotificationCenter.default().removeObserver(themeObserver) }; themeObserver = nil
        queue.sync { update(false) }
    }
    private func refreshScreenMetaOnMain() {
        let capture: () -> Void = { [weak self] in
            guard let self else { return }
            var map: [CGDirectDisplayID: (name: String, scale: Double)] = [:]
            for screen in NSScreen.screens {
                if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    let id = CGDirectDisplayID(num.uint32Value)
                    map[id] = (name: screen.localizedName, scale: Double(screen.backingScaleFactor))
                }
            }
            self.metaLock.lock()
            self.screenMetaByID = map
            self.metaLock.unlock()
        }
        if Thread.isMainThread { capture() }
        else { DispatchQueue.main.async(execute: capture) }
    }
    private func captureDisplays() -> [DisplayDescriptor] {
        metaLock.lock()
        let meta = screenMetaByID
        metaLock.unlock()
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(32, &ids, &count) == .success, count > 0 else { return [] }
        let mainID = CGMainDisplayID()
        let result: [DisplayDescriptor] = ids.prefix(Int(count)).map { id in
            let bounds = CGDisplayBounds(id)
            let builtin = CGDisplayIsBuiltin(id) != 0
            let info = meta[id]
            let mode = CGDisplayCopyDisplayMode(id)
            let pw = mode?.pixelWidth ?? Int(CGDisplayPixelsWide(id))
            let ph = mode?.pixelHeight ?? Int(CGDisplayPixelsHigh(id))
            let scale = info?.scale ?? (bounds.width > 0 ? Double(pw) / Double(bounds.width) : 1.0)
            let fallbackName = builtin ? "Built-in Display" : "External Display \(id)"
            return DisplayDescriptor(
                id: id,
                name: info?.name ?? fallbackName,
                builtin: builtin,
                main: id == mainID,
                vendorID: CGDisplayVendorNumber(id),
                modelID: CGDisplayModelNumber(id),
                x: Int(bounds.minX.rounded()),
                y: Int(bounds.minY.rounded()),
                width: Int(bounds.width.rounded()),
                height: Int(bounds.height.rounded()),
                pixelWidth: pw,
                pixelHeight: ph,
                scale: scale
            )
        }
        return DisplayTopology.canonicalOrder(result)
    }
    private func update(_ value: Bool) {
        guard allowed != value else { return }; allowed = value; generation += 1
        if !value {
            timer?.cancel(); timer = nil; pendingBrightness?.cancel(); pendingBrightness = nil
            brightness.stop(); lid.close(); temperatureReader.close(); return
        }
        filter = EnvironmentObservationFilter(confirmationIntervalMS: 300_000); lastReportedLidDegrees = nil; lastTopology = []; ticks = 0; brightness.start()
        sample(includeLid: true, includeBrightness: true, includeTemperatures: true, includeDisplays: true, includeNightShift: true, includeTimezone: true)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Double(Self.lidPollIntervalS), repeating: Double(Self.lidPollIntervalS), leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self, self.allowed else { return }; self.ticks += 1
            let elapsedS = self.ticks * Self.lidPollIntervalS
            let is30s = elapsedS % Self.temperaturePollIntervalS == 0
            self.sample(includeLid: true,
                        includeBrightness: !self.brightness.usingNotifications || elapsedS % 10 == 0,
                        includeTemperatures: is30s,
                        includeDisplays: is30s,
                        includeNightShift: is30s,
                        includeTimezone: is30s)
        }
        self.timer = timer; timer.resume()
    }
    private func brightnessChanged() {
        guard allowed, pendingBrightness == nil else { return }
        let id = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.allowed, self.generation == id else { return }
            self.pendingBrightness = nil; self.sample(includeLid: false, includeBrightness: true)
        }
        pendingBrightness = work; queue.asyncAfter(deadline: .now() + 0.1, execute: work)
    }
    static func chipBrand() -> String {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0, size < 4096 else { return "Unknown" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0 else { return "Unknown" }
        return String(cString: bytes)
    }
    private func sample(includeLid: Bool, includeBrightness: Bool, includeTemperatures: Bool = false, includeDisplays: Bool = false, includeNightShift: Bool = false, includeTimezone: Bool = false) {
        guard allowed else { return }
        let stamp = Stamp.now(); var fields: [String: [String: Any]] = [:]
        if includeLid {
            var lidSample = lid.read()
            if lidSample["status"] as? String == "ok", let deg = lidSample["degrees"] as? Int {
                // Suppress 1-degree hinge sensor jitter (e.g. 27 <-> 28) unless angle moves >= 2 deg or hits closed (0).
                if let prev = lastReportedLidDegrees, deg != 0, abs(deg - prev) < Self.lidHysteresisDegrees {
                    lidSample["degrees"] = prev
                } else {
                    lastReportedLidDegrees = deg
                }
            } else {
                lastReportedLidDegrees = nil
            }
            fields["lid_angle"] = lidSample
        }
        if includeBrightness { fields["screen_brightness"] = brightness.read() }
        if includeDisplays {
            let displays = captureDisplays()
            if !displays.isEmpty {
                fields["display_topology"] = DisplayTopology.telemetryFields(from: displays)
                if displays != lastTopology {
                    lastTopology = displays
                    onDisplayTopology?(displays)
                }
            }
        }
        if includeNightShift {
            fields["night_shift"] = NightShiftReadOnly.read()
        }
        if includeTimezone {
            fields["timezone"] = SystemTelemetry.timezoneFields(timeZone: .autoupdatingCurrent, epochMS: stamp.epochMS)
        }
        if includeTemperatures {
            let keys = TemperatureSnapshot.keys(chip: chip)
            let raw = keys.isEmpty ? [:] : temperatureReader.readTemperatures(keys: keys)
            var summary = TemperatureSnapshot.summarize(raw["values_c"] as? [String: Double] ?? [:], chip: chip)
            // Compact payload & quantize to 0.5 C so sub-degree sensor noise doesn't flood storage.
            if var groups = summary["groups"] as? [String: [String: Any]] {
                for (name, var group) in groups {
                    group.removeValue(forKey: "keys")
                    if let mean = group["mean_c"] as? Double { group["mean_c"] = (mean * 2).rounded() / 2 }
                    if let maxC = group["max_c"] as? Double { group["max_c"] = (maxC * 2).rounded() / 2 }
                    groups[name] = group
                }
                summary["groups"] = groups
                summary["resolution_c"] = 0.5
            }
            fields["temperatures"] = summary
        }
        guard var output = filter.prepare(fields, epochMS: stamp.epochMS) else { return }
        output["sample_started_ms"] = stamp.epochMS; output["sample_completed_ms"] = Stamp.now().epochMS
        output["lid_poll_interval_s"] = Self.lidPollIntervalS; output["temperature_poll_interval_s"] = Self.temperaturePollIntervalS
        onSample?(output)
    }
}

/// Read-only Night Shift (CoreBrightness `CBBlueLightClient`) & Dark Mode snapshot.
/// Never modifies Night Shift schedule, strength, or appearance settings.
private enum NightShiftReadOnly {
    private static let handle = dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY | RTLD_LOCAL)
    private static let clientClass: AnyClass? = {
        _ = handle
        return NSClassFromString("CBBlueLightClient")
    }()

    static func read() -> [String: Any] {
        let darkMode = (UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleInterfaceStyle"] as? String) == "Dark"
        var out: [String: Any] = ["dark_mode": darkMode]
        guard let cls = clientClass as? NSObject.Type else {
            out["status"] = "api_unavailable"
            return out
        }
        let client = cls.init()
        let statusSel = NSSelectorFromString("getBlueLightStatus:")
        let strengthSel = NSSelectorFromString("getStrength:")
        guard client.responds(to: statusSel) else {
            out["status"] = "selector_unavailable"
            return out
        }
        typealias GetStatusIMP = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<CBBlueLightStatusData>) -> ObjCBool
        let statusIMP = unsafeBitCast(client.method(for: statusSel), to: GetStatusIMP.self)
        // Exact 40-byte C ABI struct defined in AudioDeviceBridge.h (`B@:^{?=BBBi{?={?=ii}{?=ii}}QB}`).
        var statusData = CBBlueLightStatusData()
        let ok = statusIMP(client, statusSel, &statusData).boolValue
        guard ok else {
            out["status"] = "read_failed"
            return out
        }
        out["status"] = "ok"
        // `enabled` indicates whether warm Night Shift tint is actually ON; `active` reflects schedule/service state.
        out["enabled"] = statusData.enabled.boolValue
        out["active"] = statusData.active.boolValue
        out["mode"] = Int(statusData.mode)
        if client.responds(to: strengthSel) {
            typealias GetStrengthIMP = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<Float>) -> ObjCBool
            let strengthIMP = unsafeBitCast(client.method(for: strengthSel), to: GetStrengthIMP.self)
            var strength: Float = 0
            if strengthIMP(client, strengthSel, &strength).boolValue, strength.isFinite, strength >= 0, strength <= 1 {
                out["strength"] = SystemTelemetry.decimal(Double(strength), places: 2)
            }
        }
        return out
    }
}
