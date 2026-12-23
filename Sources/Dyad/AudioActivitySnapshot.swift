import AudioDeviceBridge
import Foundation
import CoreAudio

/// Read-only HAL notifications. No IOProc, audio stream, device configuration, or mic access.
final class AudioActivitySnapshot {
    private let queue = DispatchQueue(label: "Dyad.audio-activity", qos: .utility)
    private var listeners: [CoreAudioPropertyListenerToken] = []
    private var objects: Set<AudioObjectID> = []
    private var listenersComplete = false
    private var enabled = false
    private var callback: (([String: Any]) -> Void)?
    private let ignoredInputPID: Int32?
    private let ignoredInputBundleID: String?
    private var lastSignature: Data?
    init(ignoredInputPID: Int32? = nil, ignoredInputBundleID: String? = nil) {
        self.ignoredInputPID = ignoredInputPID; self.ignoredInputBundleID = ignoredInputBundleID
    }
    deinit {
        pending?.cancel()
        pending = nil
        for token in listeners { _ = token.invalidate() }
        listeners.removeAll()
    }
    private var pending: DispatchWorkItem?

    func setEnabled(_ value: Bool, onSample: @escaping ([String: Any]) -> Void) {
        queue.async { [self] in
            guard enabled != value else { return }
            enabled = value; callback = onSample; lastSignature = nil
            if value { updateListeners(); emit() }
            else { pending?.cancel(); pending = nil; removeListeners(); objects = []; listenersComplete = false }
        }
    }

    private func changed() {
        // Coalesce topology/running-state notification bursts without a periodic timer.
        guard enabled, pending == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }; self.pending = nil
            guard self.enabled else { return }
            self.updateListeners(); self.emit()
        }
        pending = work; queue.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    private func removeListeners() {
        for token in listeners {
            _ = token.invalidate()
        }
        listeners.removeAll()
    }

    private func updateListeners() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let devices = Self.ids(system, kAudioHardwarePropertyDevices)
        let processes = Self.ids(system, kAudioHardwarePropertyProcessObjectList)
        guard let devices, let processes else {
            // Never drop working device/process listeners on transient enumeration failure; ensure system listeners exist.
            if listeners.isEmpty {
                for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice,
                                 kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyProcessObjectList] {
                    _ = listen(system, selector)
                }
            }
            listenersComplete = false
            return
        }
        let next = Set(devices.prefix(256) + processes.prefix(512))
        guard next != objects || listeners.isEmpty || !listenersComplete else { return }
        removeListeners(); objects = next
        var allOK = true
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice,
                         kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyProcessObjectList] {
            if !listen(system, selector) { allOK = false }
        }
        for device in devices.prefix(256) {
            for selector in [kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioDevicePropertyDeviceIsAlive,
                             kAudioDevicePropertyNominalSampleRate] {
                if !listen(device, selector) { allOK = false }
            }
        }
        for process in processes.prefix(512) {
            for selector in [kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyIsRunningOutput] {
                if !listen(process, selector) { allOK = false }
            }
        }
        listenersComplete = allOK
    }

    @discardableResult
    private func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
        var address = Self.address(selector)
        guard AudioObjectHasProperty(object, &address) else { return true }
        if let token = CoreAudioPropertyListenerToken.register(
            onObject: object,
            selector: selector,
            scope: kAudioObjectPropertyScopeGlobal,
            element: kAudioObjectPropertyElementMain,
            queue: queue,
            handler: { [weak self] in self?.changed() }
        ) {
            listeners.append(token)
            return true
        }
        return false
    }

    private func emit() {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var fields = Self.read()
        fields["listener_count"] = listeners.count
        // The level meter itself must not generate two full activity snapshots every
        // minute. Keep raw observations in emitted records, but compare external
        // clients; their flags still detect input/output changes on shared devices.
        var semantic = fields
        semantic.removeValue(forKey: "listener_count")
        semantic.removeValue(forKey: "total_process_count")
        if let ignoredInputPID, fields["process_status"] as? String == "ok",
           fields["processes_truncated"] as? Bool == false,
           let processes = fields["processes"] as? [[String: Any]],
           processes.allSatisfy({ $0["pid"] != nil && $0["running_input"] != nil && $0["running_output"] != nil }) {
            // Disposable noise workers have a new PID each minute but share the
            // recorder's bundle ID. Their arrival/departure is not external audio.
            let own = processes.filter {
                ($0["pid"] as? UInt32) == UInt32(bitPattern: ignoredInputPID) ||
                    (ignoredInputBundleID != nil && $0["bundle_id"] as? String == ignoredInputBundleID)
            }
            let ownPIDs = Set(own.compactMap { $0["pid"] as? UInt32 })
            fields["level_meter_pid"] = own.first(where: { $0["running_input"] as? Bool == true })?["pid"] ?? ignoredInputPID
            semantic["processes"] = processes.filter { !ownPIDs.contains(($0["pid"] as? UInt32) ?? 0) }
            semantic["devices"] = (fields["devices"] as? [[String: Any]])?.map { device -> [String: Any] in
                var device = device
                if (device["input_stream_count"] as? Int ?? 0) > 0 { device.removeValue(forKey: "running_somewhere") }
                return device
            }
        }
        let signature = try? JSONSerialization.data(withJSONObject: semantic, options: [.sortedKeys])
        if let signature, signature == lastSignature { return }
        lastSignature = signature
        callback?(["_event": "audio_activity", "audio_activity": fields,
                   "sample_started_ms": now, "sample_completed_ms": Int64(Date().timeIntervalSince1970 * 1000)])
    }

    static func read() -> [String: Any] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard let ids = ids(system, kAudioHardwarePropertyDevices) else { return ["status": "device_list_unavailable"] }
        var result: [String: Any] = ["status": "ok", "source": "coreaudio_property_notifications",
                                   "devices_truncated": ids.count > 256]
        result["default_input_id"] = uint(system, kAudioHardwarePropertyDefaultInputDevice)
        result["default_output_id"] = uint(system, kAudioHardwarePropertyDefaultOutputDevice)
        result["devices"] = ids.prefix(256).map { device -> [String: Any] in
            var fields: [String: Any] = ["device_id": device]
            fields["name"] = string(device, kAudioObjectPropertyName)
            fields["uid"] = string(device, kAudioDevicePropertyDeviceUID)
            fields["transport_code"] = uint(device, kAudioDevicePropertyTransportType)
            fields["running_somewhere"] = uint(device, kAudioDevicePropertyDeviceIsRunningSomewhere).map { $0 != 0 }
            fields["alive"] = uint(device, kAudioDevicePropertyDeviceIsAlive).map { $0 != 0 }
            fields["input_stream_count"] = Self.ids(device, kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput)?.count
            fields["output_stream_count"] = Self.ids(device, kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput)?.count
            var rate: Float64 = 0
            if scalar(device, kAudioDevicePropertyNominalSampleRate, &rate) { fields["sample_rate_hz"] = rate }
            return fields
        }
        if let processes = Self.ids(system, kAudioHardwarePropertyProcessObjectList) {
            result["process_status"] = "ok"; result["processes_truncated"] = processes.count > 512
            result["total_process_count"] = processes.count
            // Only serialize active CoreAudio clients (running input or output); idle browser renderers
            // and system daemons otherwise bloat each snapshot from ~0.6 KB to >11 KB.
            result["processes"] = processes.prefix(512).compactMap { process -> [String: Any]? in
                let runningInput = uint(process, kAudioProcessPropertyIsRunningInput).map { $0 != 0 }
                let runningOutput = uint(process, kAudioProcessPropertyIsRunningOutput).map { $0 != 0 }
                guard runningInput == true || runningOutput == true else { return nil }
                var fields: [String: Any] = ["process_object_id": process]
                fields["pid"] = uint(process, kAudioProcessPropertyPID)
                fields["bundle_id"] = string(process, kAudioProcessPropertyBundleID)
                fields["running_input"] = runningInput
                fields["running_output"] = runningOutput
                fields["input_device_ids"] = Self.ids(process, kAudioProcessPropertyDevices, scope: kAudioDevicePropertyScopeInput)
                fields["output_device_ids"] = Self.ids(process, kAudioProcessPropertyDevices, scope: kAudioDevicePropertyScopeOutput)
                return fields
            }
        } else { result["process_status"] = "unavailable" }
        return result
    }

    /// nil means activity cannot be established safely; callers must not assume it is idle.
    static func otherInputActive(excluding pid: Int32 = ProcessInfo.processInfo.processIdentifier) -> Bool? {
        guard let processes = ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) else { return nil }
        var unknown = false
        for process in processes {
            guard let owner = uint(process, kAudioProcessPropertyPID),
                  let running = uint(process, kAudioProcessPropertyIsRunningInput) else { unknown = true; continue }
            if owner != UInt32(bitPattern: pid), running != 0 { return true }
        }
        return unknown ? nil : false
    }

    /// Returns a friendly app name if a browser or video player is currently playing audio output
    /// (excluding music apps like Spotify/Music so stepping away with music doesn't look like watching video).
    static func activeVideoPlaybackApp() -> String? {
        guard let processes = ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) else { return nil }
        let mediaBundles: [(String, String)] = [
            ("com.google.chrome", "Chrome"),
            ("com.apple.safari", "Safari"),
            ("company.thebrowser.browser", "Arc"),
            ("org.mozilla.firefox", "Firefox"),
            ("com.brave.browser", "Brave"),
            ("org.videolan.vlc", "VLC"),
            ("com.apple.quicktimeplayerx", "QuickTime"),
            ("com.apple.tv", "Apple TV"),
            ("com.colliderli.iina", "IINA"),
        ]
        for process in processes.prefix(256) {
            guard uint(process, kAudioProcessPropertyIsRunningOutput) == 1 else { continue }
            guard let bundle = string(process, kAudioProcessPropertyBundleID)?.lowercased() else { continue }
            for (prefix, name) in mediaBundles {
                if bundle.hasPrefix(prefix) { return name }
            }
        }
        return nil
    }

    static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    static func ids(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID]? {
        var address = address(selector, scope: scope), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr,
              size <= 65536, size % 4 == 0 else { return nil }
        if size == 0 { return [] }
        var values = [AudioObjectID](repeating: 0, count: Int(size) / 4)
        let status = values.withUnsafeMutableBytes { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0.baseAddress!) }
        guard status == noErr else { return nil }
        return Array(values.prefix(Int(size) / 4))
    }
    static func scalar<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) -> Bool {
        var address = address(selector), size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) == noErr }
    }
    static func uint(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var value: UInt32 = 0; return scalar(object, selector, &value) ? value : nil
    }
    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var value: Unmanaged<CFString>?
        guard scalar(object, selector, &value) else { return nil }
        return value?.takeRetainedValue() as String?
    }
}
