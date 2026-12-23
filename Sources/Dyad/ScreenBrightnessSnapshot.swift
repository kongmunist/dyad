import Foundation
import CoreGraphics
import Darwin
import DyadCore

/// Private DisplayServices getter and change notifications, resolved at runtime.
/// Never changes brightness, display power, auto-brightness, gamma, or HDR settings.
final class ScreenBrightnessSnapshot {
    var onChange: (() -> Void)?
    private var display: CGDirectDisplayID?
    private var registered: CGDirectDisplayID?
    private var notificationStatus = "not_started"
    var usingNotifications: Bool { registered != nil }

    func start() {
        stop()
        var ids = [CGDirectDisplayID](repeating: 0, count: 32), count: UInt32 = 0
        if CGGetOnlineDisplayList(32, &ids, &count) == .success {
            display = ids.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
        }
        guard let display else { notificationStatus = "built_in_display_unavailable"; return }
        guard let register = DisplayServicesReadOnly.register, DisplayServicesReadOnly.unregister != nil else {
            notificationStatus = "api_unavailable"; return
        }
        BrightnessNotificationHub.attach(self)
        if register(display, display, brightnessNotification) == 0 {
            registered = display; notificationStatus = "registered"
        } else { notificationStatus = "registration_failed"; BrightnessNotificationHub.detach(self) }
    }
    func stop() {
        if let registered { _ = DisplayServicesReadOnly.unregister?(registered, registered) }
        registered = nil; BrightnessNotificationHub.detach(self); display = nil
    }
    deinit { stop() }
    func read() -> [String: Any] {
        var fields: [String: Any] = ["source": "displayservices_get_brightness", "notifications": notificationStatus]
        var externalCount = 0
        if let get = DisplayServicesReadOnly.get {
            // Read active, awake external displays that expose DisplayServices brightness (e.g. Apple Studio Display)
            var ids = [CGDirectDisplayID](repeating: 0, count: 32), count: UInt32 = 0
            if CGGetOnlineDisplayList(32, &ids, &count) == .success, count > 0 {
                var external: [[String: Any]] = []
                for extID in ids.prefix(Int(count)) where CGDisplayIsBuiltin(extID) == 0 && CGDisplayIsActive(extID) != 0 && CGDisplayIsAsleep(extID) == 0 {
                    var extVal: Float = 0
                    if get(extID, &extVal) == 0, extVal.isFinite, extVal >= 0, extVal <= 1 {
                        // Quantize external brightness to 0.5% to avoid sub-step jitter
                        let pct = SystemTelemetry.quantizeDecimal(Double(extVal) * 100.0, step: 0.5, places: 1)
                        external.append(["display_id": extID, "percent": pct])
                    }
                }
                if !external.isEmpty {
                    external.sort { (($0["display_id"] as? CGDirectDisplayID) ?? 0) < (($1["display_id"] as? CGDirectDisplayID) ?? 0) }
                    fields["external_displays"] = external
                    externalCount = external.count
                }
            }
        }
        guard let display, CGDisplayIsActive(display) != 0, CGDisplayIsAsleep(display) == 0 else {
            fields["status"] = externalCount > 0 ? "external_only" : "built_in_display_unavailable"
            return fields
        }
        fields["display_id"] = display
        guard let get = DisplayServicesReadOnly.get else { fields["status"] = "api_unavailable"; return fields }
        var value: Float = 0
        guard get(display, &value) == 0, value.isFinite, value >= 0, value <= 1 else {
            fields["status"] = externalCount > 0 ? "external_only" : "read_failed"; return fields
        }
        // Quantize at 0.1 percentage point using NSDecimalNumber to suppress binary64 JSON noise.
        fields["status"] = "ok"; fields["percent"] = SystemTelemetry.quantizeDecimal(Double(value) * 100.0, step: 0.1, places: 1)
        return fields
    }
}

private enum DisplayServicesReadOnly {
    static let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY | RTLD_LOCAL)
    typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    // Same ABI as Lunar/Lonar: the observer argument is a display ID, not a context pointer.
    typealias Register = @convention(c) (CGDirectDisplayID, CGDirectDisplayID, CFNotificationCallback?) -> Int32
    typealias Unregister = @convention(c) (CGDirectDisplayID, CGDirectDisplayID) -> Int32
    static func symbol<T>(_ name: String, _ type: T.Type) -> T? {
        guard let handle, let value = dlsym(handle, name) else { return nil }; return unsafeBitCast(value, to: type)
    }
    static let get = symbol("DisplayServicesGetBrightness", Get.self)
    static let register = symbol("DisplayServicesRegisterForBrightnessChangeNotifications", Register.self)
    static let unregister = symbol("DisplayServicesUnregisterForBrightnessChangeNotifications", Unregister.self)
}

/// DisplayServices has no per-instance pointer in registration. This app has one
/// brightness observer; a lock protects its weak target against callback/stop races.
private enum BrightnessNotificationHub {
    private static let lock = NSLock()
    private static weak var target: ScreenBrightnessSnapshot?
    static func attach(_ value: ScreenBrightnessSnapshot) { lock.lock(); target = value; lock.unlock() }
    static func detach(_ value: ScreenBrightnessSnapshot) { lock.lock(); if target === value { target = nil }; lock.unlock() }
    static func notify() { lock.lock(); let value = target; lock.unlock(); value?.onChange?() }
}
private let brightnessNotification: CFNotificationCallback = { _, _, _, _, _ in BrightnessNotificationHub.notify() }
