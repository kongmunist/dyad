import AudioDeviceBridge
import CoreMediaIO
import Foundation
import DyadCore

/// Read-only CoreMediaIO camera-in-use observer. Never opens a camera session,
/// touches frames, or triggers macOS camera permission prompts.
/// Emits change-only records whenever any camera turns ON or OFF.
final class CameraActivitySnapshot {
    var onSample: (([String: Any]) -> Void)?
    private let queue = DispatchQueue(label: "Dyad.camera-activity", qos: .utility)
    private var listeners: [CMIOPropertyListenerToken] = []
    private var watchedDevices: Set<CMIOObjectID> = []
    private var listenersComplete = false
    private var allowed = false
    private var pending: DispatchWorkItem?
    private var lastSignature: String?

    func setAllowed(_ value: Bool) {
        queue.async { [weak self] in
            guard let self, self.allowed != value else { return }
            self.allowed = value
            self.lastSignature = nil
            if value {
                self.updateListeners()
                self.emitIfChanged()
            } else {
                self.pending?.cancel()
                self.pending = nil
                self.removeListeners()
                self.watchedDevices.removeAll()
                self.listenersComplete = false
            }
        }
    }

    func stop() {
        queue.sync {
            allowed = false
            pending?.cancel()
            pending = nil
            removeListeners()
            watchedDevices.removeAll()
            listenersComplete = false
        }
    }

    deinit {
        pending?.cancel()
        pending = nil
        for token in listeners {
            _ = token.invalidate()
        }
        listeners.removeAll()
    }

    private func scheduleCheck() {
        guard allowed, pending == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pending = nil
            guard self.allowed else { return }
            self.updateListeners()
            self.emitIfChanged()
        }
        pending = work
        queue.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    private func removeListeners() {
        for token in listeners {
            _ = token.invalidate()
        }
        listeners.removeAll()
    }

    private func updateListeners() {
        // On transient enumeration failure, retain existing working device listeners rather than dropping them.
        guard let devices = Self.deviceIDs() else {
            if listeners.isEmpty {
                _ = listen(CMIOObjectID(kCMIOObjectSystemObject), selector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices))
            }
            listenersComplete = false
            return
        }
        let nextSet = Set(devices)
        guard nextSet != watchedDevices || listeners.isEmpty || !listenersComplete else { return }
        removeListeners()
        watchedDevices = nextSet

        let systemID = CMIOObjectID(kCMIOObjectSystemObject)
        var allOK = listen(systemID, selector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices))
        for dev in devices {
            if !listen(dev, selector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere)) {
                allOK = false
            }
        }
        listenersComplete = allOK
    }

    @discardableResult
    private func listen(_ objectID: CMIOObjectID, selector: CMIOObjectPropertySelector) -> Bool {
        if let token = CMIOPropertyListenerToken.register(
            onObject: objectID,
            selector: selector,
            scope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            element: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain),
            queue: queue,
            handler: { [weak self] in
                self?.scheduleCheck()
            }
        ) {
            listeners.append(token)
            return true
        }
        return false
    }

    private func emitIfChanged() {
        let state = Self.read()
        guard let sig = TelemetryJSON.encode(state), sig != lastSignature else { return }
        lastSignature = sig
        let nowMS = Stamp.now().epochMS
        onSample?([
            "camera_activity": state,
            "observed_epoch_ms": nowMS,
        ])
    }

    static func read() -> [String: Any] {
        guard let devices = deviceIDs() else {
            return ["status": "enumeration_error"]
        }
        var activeNames: [String] = []
        var readErrors = 0
        for dev in devices {
            switch isDeviceRunning(dev) {
            case .some(true):
                activeNames.append(deviceName(dev) ?? "Camera \(dev)")
            case .some(false):
                break
            case .none:
                readErrors += 1
            }
        }
        activeNames.sort()
        if readErrors > 0 && activeNames.isEmpty {
            return [
                "status": "read_error",
                "device_count": devices.count,
                "read_error_count": readErrors,
            ]
        }
        var out: [String: Any] = [
            "status": readErrors > 0 ? "partial" : "ok",
            "active": !activeNames.isEmpty,
            "active_devices": activeNames,
            "device_count": devices.count,
        ]
        if readErrors > 0 { out["read_error_count"] = readErrors }
        return out
    }

    private static func deviceIDs() -> [CMIOObjectID]? {
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var dataSize: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &addr, 0, nil, &dataSize) == noErr else {
            return nil
        }
        if dataSize == 0 { return [] }
        let count = Int(dataSize) / MemoryLayout<CMIOObjectID>.stride
        var ids = [CMIOObjectID](repeating: 0, count: count)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &addr, 0, nil, dataSize, &used, &ids) == noErr else {
            return nil
        }
        return Array(ids.prefix(Int(used) / MemoryLayout<CMIOObjectID>.stride))
    }

    private static func isDeviceRunning(_ deviceID: CMIOObjectID) -> Bool? {
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        guard CMIOObjectHasProperty(deviceID, &addr) else { return false }
        var running: UInt32 = 0
        var used: UInt32 = 0
        let status = CMIOObjectGetPropertyData(
            deviceID,
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &used,
            &running
        )
        guard status == noErr else { return nil }
        return running != 0
    }

    private static func deviceName(_ deviceID: CMIOObjectID) -> String? {
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOObjectPropertyName),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        guard CMIOObjectHasProperty(deviceID, &addr) else { return nil }
        var nameRef: Unmanaged<CFString>?
        var used: UInt32 = 0
        let status = withUnsafeMutablePointer(to: &nameRef) { ptr in
            CMIOObjectGetPropertyData(
                deviceID,
                &addr,
                0,
                nil,
                UInt32(MemoryLayout<Unmanaged<CFString>?>.size),
                &used,
                ptr
            )
        }
        guard status == noErr, let nameRef else { return nil }
        return nameRef.takeRetainedValue() as String
    }
}
