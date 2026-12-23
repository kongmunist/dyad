import Foundation
import IOKit

/// Reads an existing driver-published value. Never opens HID devices or writes sensor settings.
/// CurrentLux is undocumented and may be absent or stale on other hardware/macOS versions.
final class AmbientLightSnapshot {
    private var service: io_service_t = 0
    private var sensorName = ""
    deinit { if service != 0 { IOObjectRelease(service) } }

    func read() -> [String: Any] {
        if service == 0 { findSensor() }
        guard service != 0 else { return ["status": "unavailable", "source": "ioreg_current_lux"] }
        guard let raw = IORegistryEntryCreateCFProperty(service, "CurrentLux" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
              CFGetTypeID(raw) == CFNumberGetTypeID(), let value = raw as? NSNumber,
              value.doubleValue.isFinite, value.doubleValue >= 0 else {
            IOObjectRelease(service); service = 0
            return ["status": "read_failed", "source": "ioreg_current_lux"]
        }
        return ["status": "ok", "lux": value.doubleValue, "sensor": sensorName,
                "source": "ioreg_current_lux", "freshness": "driver_timestamp_unavailable"]
    }

    private func findSensor() {
        // Fast path on this Mac; the fallback discovers other drivers publishing the same property.
        if let match = IOServiceNameMatching("AppleSPUVD6286") {
            let candidate = IOServiceGetMatchingService(kIOMainPortDefault, match)
            if candidate != 0 {
                if select(candidate) { return }
                IOObjectRelease(candidate)
            }
        }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOService"), &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }
        while case let candidate = IOIteratorNext(iterator), candidate != 0 {
            if select(candidate) { return }
            IOObjectRelease(candidate)
        }
    }

    private func select(_ candidate: io_service_t) -> Bool {
        guard let value = IORegistryEntryCreateCFProperty(candidate, "CurrentLux" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
              CFGetTypeID(value) == CFNumberGetTypeID() else { return false }
        var name = [CChar](repeating: 0, count: 128)
        sensorName = IORegistryEntryGetName(candidate, &name) == KERN_SUCCESS ? String(cString: name) : "unknown"
        service = candidate // Ownership passes from the matching call/iterator to this object.
        return true
    }
}
