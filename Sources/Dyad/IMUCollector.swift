import Foundation
import IOKit
import IOKit.hid
import Carbon
import DyadCore

/// Native, bounded sensor collection. Only the two IMU services are configured; no keyboard
/// HID devices, privileged helper, polling shell commands, or orientation filter are used.
/// Report layout documented by https://github.com/olvvier/apple-silicon-accelerometer.
final class IMUCollector {
    static let sampleRateHz = 10
    private let writer: EventWriter
    private let lock = NSLock()
    private var enabled = false, allowed = false, stopping = false
    private var worker: Thread?
    private var loop: CFRunLoop?
    private var completion: DispatchSemaphore?
    // Worker-thread owned below.
    private var handles: [SensorHandle] = []
    private var chunk = IMUChunk()
    private var anchor: Stamp?
    private var slots: [UInt8: Int64] = [:]
    private var lastReportNS: Int64 = 0
    private var retryAfter: Int64 = 0
    private var lastStatus = ""
    // Motion-gating state (worker-thread owned): avoids writing 59/60 identical desk-noise chunks per minute.
    private var lastMotionFlushNS: Int64 = 0
    private var lastStationaryHeartbeatNS: Int64 = 0
    private var chunkMaxGyroRaw: Int32 = 0
    private var chunkAccelSeen = false
    private var accelMinX: Int32 = 0, accelMaxX: Int32 = 0
    private var accelMinY: Int32 = 0, accelMaxY: Int32 = 0
    private var accelMinZ: Int32 = 0, accelMaxZ: Int32 = 0
    private static let stationaryGyroRawThreshold: Int32 = 65_536 // 1.0 deg/s in Q16.16
    private static let stationaryAccelSpanRawThreshold: Int32 = 1_311 // ~0.02 g in Q16.16
    private static let postMotionTailNS: Int64 = 2_000_000_000 // Keep 2 s tail after movement stops
    private static let stationaryHeartbeatNS: Int64 = 60_000_000_000 // 1 orientation chunk / 60 s when still
    var onStatus: ((String) -> Void)?

    init(writer: EventWriter) { self.writer = writer }
    func start() {
        lock.lock()
        guard worker == nil else { lock.unlock(); return }
        enabled = true; stopping = false
        let done = DispatchSemaphore(value: 0); completion = done
        let thread = Thread { [self] in run(); done.signal() }
        thread.name = "Dyad.IMU"; thread.qualityOfService = .utility
        worker = thread; lock.unlock(); thread.start()
    }
    func setEnabled(_ value: Bool) { lock.lock(); enabled = value; wake(); lock.unlock() }
    func setAllowed(_ value: Bool) {
        lock.lock()
        if allowed != value { allowed = value; wake() }
        lock.unlock()
    }
    /// Called before EventWriter.finish. The worker never waits for the main thread.
    func stop() {
        lock.lock(); stopping = true; enabled = false; wake()
        let done = completion; lock.unlock()
        _ = done?.wait(timeout: .now() + 3)
    }
    private func wake() { if let loop { CFRunLoopStop(loop); CFRunLoopWakeUp(loop) } }
    private func state() -> (stopping: Bool, enabled: Bool, allowed: Bool) {
        lock.lock(); defer { lock.unlock() }; return (stopping, enabled, allowed)
    }
    private func status(_ value: String) {
        guard value != lastStatus else { return }; lastStatus = value
        writer.submit(Record(kind: .lifecycle, payload: "imu:\(value)"))
        DispatchQueue.main.async { [weak self] in self?.onStatus?(value) }
    }
    private func run() {
        let current = CFRunLoopGetCurrent()!
        lock.lock(); loop = current; lock.unlock()
        // Keeps the run loop alive even when no HID device is scheduled, without a busy loop.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.flush() }
        RunLoop.current.add(timer, forMode: .default)
        defer {
            timer.invalidate(); closeSensors(); flush()
            lock.lock(); loop = nil; worker = nil; lock.unlock()
        }
        while true {
            let requested = state()
            if requested.stopping { break }
            let active = requested.enabled && requested.allowed && writer.error == nil
            let now = Stamp.now().continuousNS
            if active {
                if handles.isEmpty, now >= retryAfter {
                    openSensors()
                    retryAfter = now + 30_000_000_000
                    lastReportNS = now
                }
                if !handles.isEmpty, now - lastReportNS > 5_000_000_000 {
                    status("IMU unavailable — no sensor reports; retrying")
                    closeSensors(); retryAfter = now + 30_000_000_000
                }
            } else {
                if !handles.isEmpty { closeSensors(); flush() }
                slots.removeAll(); retryAfter = 0
                status(requested.enabled ? "IMU paused" : "IMU recording off")
            }
            CFRunLoopRunInMode(.defaultMode, 1, false)
        }
    }
    private func openSensors() {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSPUHIDDevice"), &iterator) == KERN_SUCCESS else {
            status("IMU unavailable — sensor enumeration failed"); return
        }
        defer { IOObjectRelease(iterator) }
        var errors: [String] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            func property(_ key: String) -> Int {
                (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue ?? -1
            }
            let usage = property("PrimaryUsage")
            guard property("PrimaryUsagePage") == 0xFF00, usage == 3 || usage == 9 else { continue }
            guard let device = IOHIDDeviceCreate(kCFAllocatorDefault, service) else { continue }
            let result = IOHIDDeviceOpen(device, 0)
            guard result == kIOReturnSuccess else {
                errors.append(String(format: "usage %d: 0x%08x", usage, UInt32(bitPattern: result))); continue
            }
            let handle = SensorHandle(owner: self, device: device, usage: UInt8(usage))
            // Request the configured rate only on this sensor's driver (interval in microseconds).
            // Restore its previous properties on close. Software rate limiting also bounds storage.
            var descendants: io_iterator_t = 0
            if IORegistryEntryCreateIterator(service, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &descendants) == KERN_SUCCESS {
                while case let driver = IOIteratorNext(descendants), driver != 0 {
                    if IOObjectConformsTo(driver, "AppleSPUHIDDriver") != 0 {
                        for (key, value) in [("SensorPropertyReportingState", 1), ("SensorPropertyPowerState", 1), ("ReportInterval", 1_000_000 / Self.sampleRateHz)] {
                            let previous = IORegistryEntryCreateCFProperty(driver, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
                            if IORegistryEntrySetCFProperty(driver, key as CFString, NSNumber(value: value)) == KERN_SUCCESS {
                                IOObjectRetain(driver)
                                handle.restore.append((driver, key, previous ?? NSNumber(value: 0)))
                            }
                        }
                    }
                    IOObjectRelease(driver)
                }
                IOObjectRelease(descendants)
            }
            IOHIDDeviceRegisterInputReportCallback(device, handle.buffer, 4096, imuReportCallback,
                                                  Unmanaged.passUnretained(handle).toOpaque())
            IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            handles.append(handle)
        }
        if handles.isEmpty {
            status(errors.isEmpty ? "IMU unavailable — sensors not found" : "IMU access denied — " + errors.joined(separator: "; "))
        } else {
            let sensors = handles.map { $0.usage == 3 ? "accelerometer" : "gyroscope" }.joined(separator: " + ")
            status("IMU recording: \(sensors), up to \(Self.sampleRateHz) Hz each")
        }
    }
    private func closeSensors() {
        for handle in handles {
            IOHIDDeviceUnscheduleFromRunLoop(handle.device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDDeviceClose(handle.device, 0)
            for (driver, key, previous) in handle.restore.reversed() {
                IORegistryEntrySetCFProperty(driver, key as CFString, previous); IOObjectRelease(driver)
            }
        }
        handles.removeAll(); slots.removeAll()
    }
    fileprivate func receive(usage: UInt8, result: IOReturn, report: UnsafeMutablePointer<UInt8>, length: Int) {
        guard result == kIOReturnSuccess, length == 22 else { return }
        let requested = state()
        guard !requested.stopping, requested.enabled, requested.allowed,
              writer.error == nil else { return }
        let stamp = Stamp.now(); lastReportNS = stamp.continuousNS
        let slot = stamp.continuousNS / (1_000_000_000 / Int64(Self.sampleRateHz))
        guard slots[usage] != slot else { return }; slots[usage] = slot
        if let anchor, stamp.continuousNS - anchor.continuousNS >= 1_000_000_000 { flush() }
        if anchor == nil { anchor = stamp }
        func axis(_ offset: Int) -> Int32 {
            let bits = UInt32(report[offset]) | UInt32(report[offset + 1]) << 8 |
                       UInt32(report[offset + 2]) << 16 | UInt32(report[offset + 3]) << 24
            return Int32(bitPattern: bits)
        }
        let x = axis(6), y = axis(10), z = axis(14)
        if usage == 9 {
            let peak = max(abs(x == Int32.min ? Int32.max : x), max(abs(y == Int32.min ? Int32.max : y), abs(z == Int32.min ? Int32.max : z)))
            if peak > chunkMaxGyroRaw { chunkMaxGyroRaw = peak }
        } else if usage == 3 {
            if !chunkAccelSeen {
                chunkAccelSeen = true
                accelMinX = x; accelMaxX = x; accelMinY = y; accelMaxY = y; accelMinZ = z; accelMaxZ = z
            } else {
                if x < accelMinX { accelMinX = x }; if x > accelMaxX { accelMaxX = x }
                if y < accelMinY { accelMinY = y }; if y > accelMaxY { accelMaxY = y }
                if z < accelMinZ { accelMinZ = z }; if z > accelMaxZ { accelMaxZ = z }
            }
        }
        let offset = UInt32((stamp.continuousNS - anchor!.continuousNS) / 1000)
        chunk.append(offsetUS: offset, usage: usage, x: x, y: y, z: z)
    }
    private func resetChunkStats() {
        chunkMaxGyroRaw = 0; chunkAccelSeen = false
        accelMinX = 0; accelMaxX = 0; accelMinY = 0; accelMaxY = 0; accelMinZ = 0; accelMaxZ = 0
    }
    private func flush() {
        guard let anchor, chunk.count > 0 else { return }
        let accelSpan = chunkAccelSeen
            ? max(Int64(accelMaxX) - Int64(accelMinX), max(Int64(accelMaxY) - Int64(accelMinY), Int64(accelMaxZ) - Int64(accelMinZ)))
            : 0
        let moving = chunkMaxGyroRaw >= Self.stationaryGyroRawThreshold || accelSpan >= Int64(Self.stationaryAccelSpanRawThreshold)
        let nowNS = anchor.continuousNS
        if moving {
            lastMotionFlushNS = nowNS
            lastStationaryHeartbeatNS = nowNS
            writer.submit(Record(stamp: anchor, kind: .imu, imu: chunk))
        } else if nowNS - lastMotionFlushNS <= Self.postMotionTailNS || nowNS - lastStationaryHeartbeatNS >= Self.stationaryHeartbeatNS {
            lastStationaryHeartbeatNS = nowNS
            writer.submit(Record(stamp: anchor, kind: .imu, imu: chunk))
        }
        self.anchor = nil; chunk = IMUChunk(); resetChunkStats()
    }
}

private final class SensorHandle {
    weak var owner: IMUCollector?
    let device: IOHIDDevice
    let usage: UInt8
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
    var restore: [(io_registry_entry_t, String, CFTypeRef)] = []
    init(owner: IMUCollector, device: IOHIDDevice, usage: UInt8) {
        self.owner = owner; self.device = device; self.usage = usage
    }
    deinit { buffer.deallocate() }
}
private let imuReportCallback: IOHIDReportCallback = { context, result, _, _, _, report, length in
    guard let context else { return }
    let handle = Unmanaged<SensorHandle>.fromOpaque(context).takeUnretainedValue()
    handle.owner?.receive(usage: handle.usage, result: result, report: report, length: length)
}
