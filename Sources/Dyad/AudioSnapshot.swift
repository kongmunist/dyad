import AudioToolbox
import CoreAudio
import Foundation
import AudioDeviceBridge
import DyadCore

/// Selected system route, not proof that a particular app is sending audio to it.
/// No microphone, audio capture, device switching, or noise-control writes.
/// Summarizes rapid volume slides/knob turns into a single `volume_gesture` swipe event on settle.
final class AudioSnapshot {
    private let noise = NoiseControlReader()
    private let queue = DispatchQueue(label: "Dyad.audio-notifications", qos: .utility)
    private var listeners: [CoreAudioPropertyListenerToken] = []
    private var listenedDevice: AudioDeviceID?
    private var listenedDeviceInfo: (uid: String?, name: String?)?
    private var activeGestureDevice: (id: AudioDeviceID, uid: String?, name: String?)?
    private var enabled = false
    private var onSample: (([String: Any]) -> Void)?
    private var volumeGesture = VolumeGestureTracker()
    private var pendingVolumeSettle: DispatchWorkItem?
    private var pendingRouteEmit: DispatchWorkItem?

    deinit {
        pendingVolumeSettle?.cancel()
        pendingRouteEmit?.cancel()
        for token in listeners { _ = token.invalidate() }
        listeners.removeAll()
        noise.onChange = nil
        noise.invalidate()
    }

    func setEnabled(_ allowed: Bool, onSample: @escaping ([String: Any]) -> Void) {
        queue.async { [weak self] in
            guard let self, self.enabled != allowed else { return }
            self.enabled = allowed
            self.onSample = onSample
            if allowed {
                self.noise.onChange = { [weak self] in
                    self?.queue.async { [weak self] in self?.scheduleNonVolumeEmit() }
                }
                self.listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, isVolume: false)
                self.listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, isVolume: false)
                self.emitSnapshot(includeGesture: nil, gestureDevice: nil)
            } else {
                self.pendingVolumeSettle?.cancel(); self.pendingVolumeSettle = nil
                self.pendingRouteEmit?.cancel(); self.pendingRouteEmit = nil
                self.volumeGesture.reset()
                self.activeGestureDevice = nil
                for token in self.listeners { _ = token.invalidate() }
                self.listeners.removeAll(); self.listenedDevice = nil; self.listenedDeviceInfo = nil
                self.noise.onChange = nil
                self.noise.invalidate()
            }
        }
    }

    private func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
                        isVolume: Bool) {
        let token = CoreAudioPropertyListenerToken.register(
            onObject: object,
            selector: selector,
            scope: scope,
            element: element,
            queue: queue
        ) { [weak self] in
            guard let self, self.enabled else { return }
            if isVolume {
                self.handleVolumeChanged()
            } else {
                self.scheduleNonVolumeEmit()
            }
        }
        if let token { listeners.append(token) }
    }

    /// Lightweight per-step volume capture (zero Bluetooth KVO IPC while sliding).
    /// Queries `listenedDevice` specifically and pins `activeGestureDevice` on first sample
    /// so route-switch races can never mix or misattribute volumes across devices.
    private func handleVolumeChanged() {
        let nowMS = Stamp.now().epochMS
        if let dev = listenedDevice, dev != kAudioObjectUnknown, let pct = readFastVolumePercent(for: dev) {
            if activeGestureDevice == nil {
                activeGestureDevice = (id: dev, uid: listenedDeviceInfo?.uid, name: listenedDeviceInfo?.name)
            }
            if activeGestureDevice?.id == dev {
                volumeGesture.record(epochMS: nowMS, volumePct: pct)
            }
        }
        pendingVolumeSettle?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.enabled else { return }
            self.pendingVolumeSettle = nil
            let gestureDev = self.activeGestureDevice
            self.activeGestureDevice = nil
            let gesture = self.volumeGesture.finish()
            self.emitSnapshot(includeGesture: gesture, gestureDevice: gestureDev)
        }
        pendingVolumeSettle = work
        queue.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// Trailing 100 ms debounce for route/mute/sample-rate/noise-control bursts.
    /// Never chops an active volume swipe on non-route events (e.g. macOS volume feedback "pop");
    /// only flushes if the default output device actually switched.
    private func scheduleNonVolumeEmit() {
        pendingRouteEmit?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.enabled else { return }
            self.pendingRouteEmit = nil
            var currentDevice = AudioDeviceID(0)
            let devStatus = self.scalar(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, &currentDevice)
            let effectiveDevice = (devStatus == noErr) ? currentDevice : AudioDeviceID(kAudioObjectUnknown)
            if self.listenedDevice != nil && effectiveDevice != self.listenedDevice {
                if self.pendingVolumeSettle != nil {
                    self.pendingVolumeSettle?.cancel()
                    self.pendingVolumeSettle = nil
                    let gestureDev = self.activeGestureDevice
                    self.activeGestureDevice = nil
                    if let oldGesture = self.volumeGesture.finish() {
                        self.emitStandaloneVolumeGesture(oldGesture, device: gestureDev)
                    }
                }
            }
            self.emitSnapshot(forDevice: effectiveDevice, includeGesture: nil, gestureDevice: nil)
        }
        pendingRouteEmit = work
        queue.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    private func emitStandaloneVolumeGesture(_ gesture: [String: Any], device: (id: AudioDeviceID, uid: String?, name: String?)?) {
        var enriched = gesture
        if let uid = device?.uid { enriched["device_uid"] = uid }
        if let name = device?.name { enriched["device_name"] = name }
        let stamp = Stamp.now()
        onSample?([
            "_event": "volume_gesture",
            "volume_gesture": enriched,
            "sample_started_ms": stamp.epochMS,
            "observed_continuous_ns": stamp.continuousNS,
        ])
    }

    private func readFastVolumePercent(for device: AudioDeviceID) -> Double? {
        guard device != kAudioObjectUnknown else { return nil }
        var vol: Float32 = 0
        if property(device, AudioObjectPropertySelector(kAudioHardwareServiceDeviceProperty_VirtualMainVolume),
                    scope: kAudioObjectPropertyScopeOutput, element: kAudioObjectPropertyElementMain, value: &vol) == noErr,
           vol.isFinite, vol >= 0, vol <= 1 {
            return Double(vol) * 100.0
        }
        for element: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1, 2] {
            if property(device, kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput, element: element, value: &vol) == noErr,
               vol.isFinite, vol >= 0, vol <= 1 {
                return Double(vol) * 100.0
            }
        }
        return nil
    }

    private func updateDeviceListeners(for device: AudioDeviceID) {
        guard listenedDevice != device else { return }
        for token in listeners where token.objectID != AudioObjectID(kAudioObjectSystemObject) {
            _ = token.invalidate()
        }
        listeners.removeAll { $0.objectID != AudioObjectID(kAudioObjectSystemObject) }
        listenedDevice = device
        listenedDeviceInfo = (device != kAudioObjectUnknown)
            ? (uid: string(device, kAudioDevicePropertyDeviceUID), name: string(device, kAudioObjectPropertyName))
            : nil
        volumeGesture.reset()
        activeGestureDevice = nil
        guard device != kAudioObjectUnknown else { return }
        for selector in [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyDeviceIsRunningSomewhere] {
            listen(device, selector, isVolume: false)
        }
        listen(device, AudioObjectPropertySelector(kAudioHardwareServiceDeviceProperty_VirtualMainVolume),
               scope: kAudioObjectPropertyScopeOutput, element: kAudioObjectPropertyElementMain, isVolume: true)
        for element: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1, 2] {
            listen(device, kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput, element: element, isVolume: true)
            listen(device, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput, element: element, isVolume: false)
        }
    }

    private func emitSnapshot(forDevice preReadDevice: AudioDeviceID? = nil, includeGesture: [String: Any]?, gestureDevice: (id: AudioDeviceID, uid: String?, name: String?)?) {
        guard enabled else { return }
        let effectiveDevice: AudioDeviceID
        if let preReadDevice {
            effectiveDevice = preReadDevice
        } else {
            var currentDevice = AudioDeviceID(0)
            let devStatus = scalar(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, &currentDevice)
            effectiveDevice = (devStatus == noErr) ? currentDevice : AudioDeviceID(kAudioObjectUnknown)
        }

        // If the route changed while a gesture was still open in `volumeGesture`, flush it standalone before resetting.
        if includeGesture == nil, listenedDevice != nil, effectiveDevice != listenedDevice, pendingVolumeSettle != nil {
            pendingVolumeSettle?.cancel()
            pendingVolumeSettle = nil
            let gestureDev = activeGestureDevice
            activeGestureDevice = nil
            if let oldGesture = volumeGesture.finish() {
                emitStandaloneVolumeGesture(oldGesture, device: gestureDev)
            }
        }

        // Always enrich gesture with its originating device identity (preserved even if audio snapshot dedups).
        var enrichedGesture = includeGesture
        if var g = enrichedGesture {
            if let uid = gestureDevice?.uid { g["device_uid"] = uid }
            if let name = gestureDevice?.name { g["device_name"] = name }
            enrichedGesture = g
        }

        // If the gesture belongs to a different device than the current route, ALWAYS emit it standalone.
        var attachedGesture: [String: Any]?
        if let g = enrichedGesture {
            if let gDev = gestureDevice, gDev.id != effectiveDevice {
                emitStandaloneVolumeGesture(g, device: gDev)
                attachedGesture = nil
            } else {
                attachedGesture = g
            }
        }

        updateDeviceListeners(for: effectiveDevice)
        let stamp = Stamp.now()
        var audio = read(expectedDevice: effectiveDevice)
        // Recheck that `read` succeeded for the same device; if route changed mid-read, emit gesture standalone.
        if let g = attachedGesture, audio["status"] as? String != "ok" {
            emitStandaloneVolumeGesture(g, device: gestureDevice)
            attachedGesture = nil
        }
        if effectiveDevice != kAudioObjectUnknown, let pct = readFastVolumePercent(for: effectiveDevice) {
            volumeGesture.setBaseline(pct)
        }
        audio["notifications_status"] = listeners.filter { $0.objectID == AudioObjectID(kAudioObjectSystemObject) }.count == 2 ? "ok" : "partial"
        audio["device_property_listener_count"] = listeners.filter { $0.objectID != AudioObjectID(kAudioObjectSystemObject) }.count
        var event: [String: Any] = [
            "_event": "audio",
            "audio": audio,
            "sample_started_ms": stamp.epochMS,
            "sample_completed_ms": Stamp.now().epochMS,
            "observed_continuous_ns": stamp.continuousNS,
        ]
        if let attachedGesture {
            event["volume_gesture"] = attachedGesture
        }
        onSample?(event)
    }

    func read(expectedDevice: AudioDeviceID? = nil) -> [String: Any] {
        var device = AudioDeviceID(0)
        let status = scalar(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, &device)
        guard status == noErr, device != kAudioObjectUnknown else {
            return ["status": status == noErr ? "no_output_device" : "coreaudio_error",
                    "noise_control": ["mode": "unknown", "status": "no_output_device"]]
        }
        if let expectedDevice, expectedDevice != kAudioObjectUnknown, device != expectedDevice {
            return ["status": "route_changed_during_sample", "noise_control": ["mode": "unknown", "status": "route_changed_during_sample"]]
        }
        let uid = string(device, kAudioDevicePropertyDeviceUID)
        var transport: UInt32 = 0
        let transportStatus = scalar(device, kAudioDevicePropertyTransportType, &transport)
        let bluetooth = transportStatus == noErr && (transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE)
        let transports: [UInt32: String] = [kAudioDeviceTransportTypeBuiltIn: "built_in",
            kAudioDeviceTransportTypeBluetooth: "bluetooth", kAudioDeviceTransportTypeBluetoothLE: "bluetooth_le",
            kAudioDeviceTransportTypeUSB: "usb", kAudioDeviceTransportTypeHDMI: "hdmi",
            kAudioDeviceTransportTypeDisplayPort: "display_port", kAudioDeviceTransportTypeAirPlay: "airplay",
            kAudioDeviceTransportTypeVirtual: "virtual", kAudioDeviceTransportTypeAggregate: "aggregate"]
        var output: [String: Any] = ["status": "ok", "route_source": "coreaudio_default_output",
            "name": string(device, kAudioObjectPropertyName) ?? "Unknown output",
            "transport": transportStatus == noErr ? transports[transport] ?? "other" : "unknown"]
        output["uid"] = uid
        var rate: Float64 = 0
        if property(device, kAudioDevicePropertyNominalSampleRate, value: &rate) == noErr { output["sample_rate_hz"] = rate }
        var alive: UInt32 = 0, running: UInt32 = 0
        if scalar(device, kAudioDevicePropertyDeviceIsAlive, &alive) == noErr { output["device_alive"] = alive != 0 }
        if scalar(device, kAudioDevicePropertyDeviceIsRunningSomewhere, &running) == noErr { output["device_running_somewhere"] = running != 0 }
        var volumesRaw: [String: Double] = [:]
        var volumesJSON: [String: Any] = [:]
        var mutes: [String: Bool] = [:]
        var virtualVol: Float32 = 0
        if property(device, AudioObjectPropertySelector(kAudioHardwareServiceDeviceProperty_VirtualMainVolume),
                    scope: kAudioObjectPropertyScopeOutput, element: kAudioObjectPropertyElementMain, value: &virtualVol) == noErr,
           virtualVol.isFinite, virtualVol >= 0, virtualVol <= 1 {
            volumesRaw["virtual_main"] = Double(virtualVol)
            volumesJSON["virtual_main"] = SystemTelemetry.decimal(Double(virtualVol), places: 2)
        }
        for element: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1, 2] {
            let name = element == kAudioObjectPropertyElementMain ? "master" : "channel_\(element)"
            var volume: Float32 = 0, mute: UInt32 = 0
            if property(device, kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput, element: element, value: &volume) == noErr,
               volume.isFinite, volume >= 0, volume <= 1 {
                volumesRaw[name] = Double(volume)
                volumesJSON[name] = SystemTelemetry.decimal(Double(volume), places: 2)
            }
            if property(device, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput, element: element, value: &mute) == noErr {
                mutes[name] = mute != 0
            }
        }
        output["volume_controls"] = volumesJSON
        output["mute_controls"] = mutes
        if let scalarVol = volumesRaw["virtual_main"] ?? volumesRaw["master"] ?? volumesRaw["channel_1"] ?? volumesRaw["channel_2"] {
            output["volume_pct"] = min(100, max(0, Int((scalarVol * 100.0).rounded())))
        }
        if let scalarMute = mutes["master"] ?? mutes["channel_1"] ?? mutes["channel_2"] {
            output["muted"] = scalarMute
        }
        output["volume_status"] = volumesJSON.isEmpty ? "unavailable" : "ok"
        output["mute_status"] = mutes.isEmpty ? "unavailable" : "ok"
        if bluetooth, let uid {
            output["noise_control"] = noise.readMode(forDeviceUID: uid)
        } else {
            output["noise_control"] = ["mode": "unknown", "status": bluetooth ? "device_uid_unavailable" : "not_supported"]
        }
        // Recheck after Bluetooth IPC: never attach a mode to a route that changed mid-read.
        var current = AudioDeviceID(0)
        if scalar(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, &current) != noErr || current != device {
            return ["status": "route_changed_during_sample", "noise_control": ["mode": "unknown", "status": "route_changed_during_sample"]]
        }
        return output
    }

    private func property<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                             scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                             element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
                             value: inout T) -> OSStatus {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
    }
    private func scalar(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout UInt32) -> OSStatus {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
    }
    private func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var value: Unmanaged<CFString>?
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
