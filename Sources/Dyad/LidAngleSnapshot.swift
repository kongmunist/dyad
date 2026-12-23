import Foundation
import IOKit
import IOKit.hid

/// Dedicated hinge sensor only. Shared, read-only feature-report access; no sensor
/// power/rate writes or keyboard devices. Wire format: samhenrigold/LidAngleSensor.
final class LidAngleSnapshot {
    private var device: IOHIDDevice?
    private var retryAfter = Date.distantPast
    private var failure = "unavailable"
    deinit { close() }
    func close() {
        if let device { IOHIDDeviceClose(device, 0) }; device = nil; retryAfter = .distantPast
    }
    func read() -> [String: Any] {
        if device == nil, Date() >= retryAfter { discover(); retryAfter = Date().addingTimeInterval(30) }
        guard let device else { return ["status": failure, "source": "hid_feature_report_1"] }
        var bytes = [UInt8](repeating: 0, count: 8), length = 8
        let result = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 1, &bytes, &length)
        guard result == kIOReturnSuccess else {
            IOHIDDeviceClose(device, 0); self.device = nil
            failure = "read_failed"; retryAfter = Date().addingTimeInterval(30)
            return ["status": failure, "source": "hid_feature_report_1", "io_return": Int(result)]
        }
        guard length >= 3, bytes[0] == 1 else { return ["status": "invalid_report", "source": "hid_feature_report_1"] }
        let degrees = Int(bytes[1]) | Int(bytes[2]) << 8
        guard degrees <= 360 else { return ["status": "invalid_angle", "source": "hid_feature_report_1"] }
        return ["status": "ok", "degrees": degrees, "source": "hid_feature_report_1"]
    }
    private func discover() {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSPUHIDDevice"), &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            func number(_ key: String) -> Int? {
                (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue
            }
            guard number("PrimaryUsagePage") == 0x20, number("PrimaryUsage") == 0x8A,
                  number("VendorID") == 0x05AC, let candidate = IOHIDDeviceCreate(kCFAllocatorDefault, service) else { continue }
            guard IOHIDDeviceOpen(candidate, 0) == kIOReturnSuccess else { failure = "open_failed"; continue }
            device = candidate; return
        }
    }
}
