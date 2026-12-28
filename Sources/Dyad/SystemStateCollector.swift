import CoreGraphics
import CoreWLAN
import Darwin
import Foundation
import IOBluetooth
import IOKit
import SystemConfiguration
import DyadCore

/// Scheduled computer-state snapshotter (zero subprocesses, zero extra timers):
/// - Every 60s (300s while idle): compact `system_health` record (CPU load delta, memory pressure & swap,
///   thermal state, per-interface 64-bit network throughput & IPv4/IPv6 type/VPN, and open window/app counts).
/// - Change-only (5-min confirmation): `bluetooth_devices` (connected devices + 5%-quantized HID batteries
///   matched by BT address first) and `focus_mode` (macOS Do Not Disturb / Focus mode).
/// All timestamps use integer Unix milliseconds (`epoch_ms`).
final class SystemStateCollector {
    private var prevCPU: (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)?
    private var prevNet: (counters: [String: (rx: UInt64, tx: UInt64)], monotonicS: Double)?
    private var prevSampleMonotonicS: Double?

    /// Reset delta baselines on resume/wake so sleep gaps don't produce skewed throughput/CPU intervals.
    func reset() {
        prevCPU = nil
        prevNet = nil
        prevSampleMonotonicS = nil
    }

    /// Captures one scheduled sample on a background utility queue.
    /// Returns `(systemHealthPayload, rawChangeOnlyStates)` — the caller applies deduplication only
    /// after `EventWriter.submit` succeeds so a rejected write never suppresses future transitions.
    func sample60s(
        epochMS: Int64,
        intervalSeconds: Int = 60,
        tapIdle: TapCategoryIdleSeconds = TapCategoryIdleSeconds(),
        input5s: [String: Any]? = nil
    ) -> (health: [String: Any], stateFields: [String: [String: Any]]) {
        let nowMono = ProcessInfo.processInfo.systemUptime
        let actualIntervalS: Int
        if let prevMono = prevSampleMonotonicS, nowMono > prevMono {
            actualIntervalS = max(1, Int((nowMono - prevMono).rounded()))
        } else {
            actualIntervalS = intervalSeconds
        }
        prevSampleMonotonicS = nowMono

        var health: [String: Any] = [
            "interval_s": actualIntervalS,
            "thermal_state": SystemTelemetry.thermalStateLabel(rawValue: ProcessInfo.processInfo.thermalState.rawValue),
            "screen_locked": Self.readScreenLocked(),
        ]
        health.merge(
            SystemTelemetry.uptimeFields(
                bootEpochS: SystemTelemetry.readBootEpochSeconds(),
                nowEpochS: Double(epochMS) / 1000.0,
                awakeUptimeS: nowMono
            )
        ) { _, new in new }
        let idleCats = Self.readIdleByCategory(tapIdle: tapIdle)
        if !idleCats.isEmpty {
            health["idle_by_category_s"] = idleCats
        }
        if let input5s {
            health["input_5s"] = input5s
        }

        // 1. CPU usage (delta over interval) + load averages
        if let currCPU = SystemTelemetry.readHostCPUTicks() {
            if let prev = prevCPU, let delta = SystemTelemetry.cpuUsageDelta(prev: prev, curr: currCPU) {
                health["cpu_pct"] = delta.totalPct
                health["cpu_user_pct"] = delta.userPct
                health["cpu_sys_pct"] = delta.systemPct
            }
            prevCPU = currCPU
        }
        var loads = [Double](repeating: 0, count: 3)
        if getloadavg(&loads, 3) >= 2 {
            health["load_1m"] = SystemTelemetry.quantizeDecimal(loads[0], step: 0.1, places: 1)
            health["load_5m"] = SystemTelemetry.quantizeDecimal(loads[1], step: 0.1, places: 1)
        }

        // 2. Memory pressure, RAM & swap
        health.merge(Self.readMemoryAndSwap()) { _, new in new }

        // 3. Per-interface 64-bit network throughput (monotonic elapsed time) & IPv4/IPv6 type / VPN
        let netNow = Self.readNetworkCountersAndType()
        health["net_type"] = netNow.netType
        health["vpn_active"] = netNow.vpnActive
        if let iface = netNow.primaryInterface {
            health["net_interface"] = iface
        }
        if let counters = netNow.counters {
            if let prev = prevNet {
                let elapsedS = nowMono - prev.monotonicS
                if let tp = SystemTelemetry.perInterfaceNetworkDelta(
                    prev: prev.counters,
                    curr: counters,
                    elapsedSeconds: elapsedS
                ) {
                    health["rx_bytes_per_s"] = tp.rxBytesPerSec
                    health["tx_bytes_per_s"] = tp.txBytesPerSec
                    let netIntS = max(1, Int(elapsedS.rounded()))
                    if abs(netIntS - actualIntervalS) <= 3 {
                        health["rx_kb"] = tp.rxKB
                        health["tx_kb"] = tp.txKB
                    } else {
                        health["net_interval_s"] = netIntS
                        health["rx_kb"] = tp.rxKB
                        health["tx_kb"] = tp.txKB
                    }
                }
            }
            prevNet = (counters: counters, monotonicS: nowMono)
        }

        // 4. Open onscreen window & app counts (fast CGWindowList read, zero AX IPC)
        let winCounts = Self.readOpenWindowCounts()
        health["onscreen_windows"] = winCounts.windows
        health["onscreen_apps"] = winCounts.apps

        // 5. Raw change-only states evaluated on the same schedule (filtered & committed on main after writer.submit)
        var stateFields: [String: [String: Any]] = [:]
        stateFields["bluetooth_devices"] = Self.readBluetoothDevicesAndBatteries()
        stateFields["focus_mode"] = Self.readFocusMode(nowEpochMS: epochMS)

        return (
            health: ["system_health": health, "observed_epoch_ms": epochMS],
            stateFields: stateFields
        )
    }

    // MARK: - Screen Lock & Per-Category Idle Time

    private static func readScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    private static func readHIDIdleSeconds() -> Double? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let num = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber else {
            return nil
        }
        return num.doubleValue / 1_000_000_000.0
    }

    private static func readIdleByCategory(tapIdle: TapCategoryIdleSeconds) -> [String: Any] {
        let anyType = CGEventType(rawValue: UInt32.max)!
        let cgAny = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyType)
        let cgKB = min(
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyUp),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .flagsChanged)
        )
        let cgMove = min(
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDragged),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .rightMouseDragged),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .otherMouseDragged)
        )
        let cgClick = min(
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .rightMouseDown),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .otherMouseDown),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseUp),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .rightMouseUp),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .otherMouseUp)
        )
        let cgScroll = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .scrollWheel)
        return SystemTelemetry.idleCategoryFields(
            cgAnyS: cgAny,
            cgKeyboardS: cgKB,
            cgMouseMoveS: cgMove,
            cgMouseClickS: cgClick,
            cgScrollS: cgScroll,
            hidIdleS: readHIDIdleSeconds(),
            tapIdle: tapIdle
        )
    }

    // MARK: - Memory & Swap

    private static func readMemoryAndSwap() -> [String: Any] {
        var out: [String: Any] = [:]
        let totalGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
        out["mem_total_gb"] = SystemTelemetry.quantizeDecimal(totalGB, step: 0.1, places: 1)

        if let mem = SystemTelemetry.readHostMemoryBytes() {
            out["mem_used_gb"] = SystemTelemetry.quantizeDecimal(mem.usedBytes / 1_073_741_824.0, step: 0.1, places: 1)
            out["mem_compressed_gb"] = SystemTelemetry.quantizeDecimal(mem.compressedBytes / 1_073_741_824.0, step: 0.1, places: 1)
        }

        var pressureLevel: Int32 = 0
        var pSize = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &pressureLevel, &pSize, nil, 0) == 0 {
            out["mem_pressure"] = SystemTelemetry.memoryPressureLabel(level: pressureLevel)
            out["mem_pressure_level"] = Int(pressureLevel)
        }

        var swap = xsw_usage()
        var sSize = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &sSize, nil, 0) == 0 {
            out["swap_used_gb"] = SystemTelemetry.quantizeDecimal(Double(swap.xsu_used) / 1_073_741_824.0, step: 0.1, places: 1)
            out["swap_total_gb"] = SystemTelemetry.quantizeDecimal(Double(swap.xsu_total) / 1_073_741_824.0, step: 0.1, places: 1)
        }
        return out
    }

    // MARK: - 64-bit Network Throughput & IPv4/IPv6 Type / VPN

    private static func readNetworkCountersAndType() -> (counters: [String: (rx: UInt64, tx: UInt64)]?, netType: String, vpnActive: Bool, primaryInterface: String?) {
        // Determine primary default route interface via SCDynamicStore (IPv4 first, IPv6 fallback).
        var primaryIface: String?
        if let store = SCDynamicStoreCreate(nil, "Dyad.Net" as CFString, nil, nil) {
            if let dict = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
               let iface = dict["PrimaryInterface"] as? String, !iface.isEmpty {
                primaryIface = iface
            } else if let dict = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv6" as CFString) as? [String: Any],
                      let iface = dict["PrimaryInterface"] as? String, !iface.isEmpty {
                primaryIface = iface
            }
        }

        let bridgePrimary = (primaryIface?.hasPrefix("bridge") == true) ? primaryIface : nil
        let counters = SystemTelemetry.readLiveNetworkInterfaceCounters(includeBridgeInterface: bridgePrimary)

        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        var upRoutableInterfaces = Set<String>()
        var vpnActive = false

        if getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr {
            defer { freeifaddrs(first) }
            var cur: UnsafeMutablePointer<ifaddrs>? = first
            while let ptr = cur {
                let ifa = ptr.pointee
                let flags = Int32(ifa.ifa_flags)
                let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
                let isLoopback = (flags & IFF_LOOPBACK) != 0
                if isUp, !isLoopback, let namePtr = ifa.ifa_name, let addrPtr = ifa.ifa_addr {
                    let name = String(cString: namePtr)
                    let family = addrPtr.pointee.sa_family
                    let isTunnel = name.hasPrefix("utun") || name.hasPrefix("ipsec") || name.hasPrefix("ppp")
                    if family == UInt8(AF_INET) {
                        upRoutableInterfaces.insert(name)
                        if isTunnel { vpnActive = true }
                    } else if family == UInt8(AF_INET6) {
                        // Exclude link-local fe80::/10 addresses.
                        let sin6 = addrPtr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                        let b0 = sin6.sin6_addr.__u6_addr.__u6_addr8.0
                        let b1 = sin6.sin6_addr.__u6_addr.__u6_addr8.1
                        let isLinkLocal = (b0 == 0xFE) && ((b1 & 0xC0) == 0x80)
                        if !isLinkLocal {
                            upRoutableInterfaces.insert(name)
                            if isTunnel { vpnActive = true }
                        }
                    }
                }
                cur = ifa.ifa_next
            }
        }

        let wifiIface = CWWiFiClient.shared().interface()
        let wifiName = wifiIface?.interfaceName
        let wifiSSID = wifiIface?.ssid()
        let wifiConnected = (wifiIface?.powerOn() == true) && (wifiIface?.rssiValue() ?? 0) != 0

        let netType: String
        if let primary = primaryIface {
            if primary == wifiName {
                let lowerSSID = (wifiSSID ?? "").lowercased()
                if lowerSSID.contains("iphone") || lowerSSID.contains("hotspot") {
                    netType = "hotspot"
                } else {
                    netType = "wifi"
                }
            } else if primary.hasPrefix("en") {
                netType = "ethernet"
            } else if primary.hasPrefix("utun") || primary.hasPrefix("ipsec") || primary.hasPrefix("ppp") {
                vpnActive = true
                netType = wifiConnected ? "wifi" : (upRoutableInterfaces.contains(where: { $0.hasPrefix("en") && $0 != wifiName }) ? "ethernet" : "vpn")
            } else if primary.hasPrefix("bridge") || primary.hasPrefix("pdp_ip") {
                netType = "hotspot"
            } else {
                netType = "other"
            }
        } else if wifiConnected {
            netType = "wifi"
        } else if upRoutableInterfaces.contains(where: { $0.hasPrefix("en") }) {
            netType = "ethernet"
        } else {
            netType = "offline"
        }

        return (counters: counters, netType: netType, vpnActive: vpnActive, primaryInterface: primaryIface)
    }

    // MARK: - Open Onscreen Window Count

    private static func readOpenWindowCounts() -> (windows: Int, apps: Int) {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return (0, 0)
        }
        var winCount = 0
        var appPIDs = Set<Int>()
        for entry in list {
            guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            if let alpha = entry[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }
            if let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
               let w = boundsDict["Width"] as? Double,
               let h = boundsDict["Height"] as? Double,
               w >= 100, h >= 80 {
                winCount += 1
                if let pid = entry[kCGWindowOwnerPID as String] as? Int {
                    appPIDs.insert(pid)
                }
            }
        }
        return (winCount, appPIDs.count)
    }

    // MARK: - Connected Bluetooth Devices & Batteries

    private static func normalizeBTAddress(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: ":")
            .lowercased()
        return clean.isEmpty ? nil : clean
    }

    private static func readBluetoothDevicesAndBatteries() -> [String: Any] {
        // 1. Read HID Bluetooth battery percentages from IOKit (indexed by DeviceAddress first, unique name fallback).
        struct HIDBatteryEntry {
            let name: String
            let address: String?
            let pct: Int
        }
        var hidEntries: [HIDBatteryEntry] = []
        if let matching = IOServiceMatching("AppleDeviceManagementHIDEventService") {
            var iter: io_iterator_t = 0
            if IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS {
                defer { IOObjectRelease(iter) }
                var service = IOIteratorNext(iter)
                while service != 0 {
                    defer { IOObjectRelease(service); service = IOIteratorNext(iter) }
                    let transport = IORegistryEntryCreateCFProperty(service, "Transport" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
                    let product = IORegistryEntryCreateCFProperty(service, "Product" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
                    let devAddr = IORegistryEntryCreateCFProperty(service, "DeviceAddress" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
                    let batt = IORegistryEntryCreateCFProperty(service, "BatteryPercent" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
                    if let product, let batt, (transport?.lowercased().contains("bluetooth") == true) {
                        let q = min(100, max(0, Int((Double(batt) / 5.0).rounded()) * 5))
                        let trimmed = product.trimmingCharacters(in: .whitespacesAndNewlines)
                        hidEntries.append(HIDBatteryEntry(name: trimmed, address: normalizeBTAddress(devAddr), pct: q))
                    }
                }
            }
        }
        var hidByAddress: [String: HIDBatteryEntry] = [:]
        var hidNameCounts: [String: Int] = [:]
        var hidByUniqueName: [String: HIDBatteryEntry] = [:]
        for entry in hidEntries {
            if let addr = entry.address { hidByAddress[addr] = entry }
            let key = entry.name.lowercased()
            hidNameCounts[key, default: 0] += 1
        }
        for entry in hidEntries {
            let key = entry.name.lowercased()
            if hidNameCounts[key] == 1 { hidByUniqueName[key] = entry }
        }

        // 2. Read currently connected paired Bluetooth devices via IOBluetooth (read-only, no inquiry scan)
        var devices: [[String: Any]] = []
        var matchedAddresses = Set<String>()
        var matchedNames = Set<String>()
        if let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] {
            for dev in paired where dev.isConnected() {
                let name = (dev.name ?? "Unknown BT Device").trimmingCharacters(in: .whitespacesAndNewlines)
                let addr = normalizeBTAddress(dev.addressString)
                var item: [String: Any] = [
                    "name": name,
                    "connected": true,
                ]
                switch dev.deviceClassMajor {
                case 0x04: item["kind"] = "audio"
                case 0x05: item["kind"] = "peripheral"
                case 0x02: item["kind"] = "phone"
                case 0x01: item["kind"] = "computer"
                default: item["kind"] = "other"
                }
                if let addr, let hid = hidByAddress[addr] {
                    item["battery_pct"] = hid.pct
                    matchedAddresses.insert(addr)
                    matchedNames.insert(hid.name.lowercased())
                } else if let hid = hidByUniqueName[name.lowercased()] {
                    item["battery_pct"] = hid.pct
                    if let hAddr = hid.address { matchedAddresses.insert(hAddr) }
                    matchedNames.insert(name.lowercased())
                }
                devices.append(item)
            }
        }
        // Include any unmatched IOKit Bluetooth HID battery device (deduplicated by address/name)
        for entry in hidEntries {
            if let addr = entry.address, matchedAddresses.contains(addr) { continue }
            if entry.address == nil && matchedNames.contains(entry.name.lowercased()) { continue }
            devices.append(["name": entry.name, "connected": true, "kind": "peripheral", "battery_pct": entry.pct])
        }

        devices.sort { (($0["name"] as? String) ?? "") < (($1["name"] as? String) ?? "") }
        return [
            "status": "ok",
            "count": devices.count,
            "devices": devices,
        ]
    }

    // MARK: - macOS Focus / Do Not Disturb

    private static func readFocusMode(nowEpochMS: Int64) -> [String: Any] {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/DoNotDisturb/DB", isDirectory: true)
        let assertionsURL = base.appendingPathComponent("Assertions.json")
        let configsURL = base.appendingPathComponent("ModeConfigurations.json")
        do {
            let data = try Data(contentsOf: assertionsURL)
            let cfgData = try? Data(contentsOf: configsURL)
            return SystemTelemetry.parseFocusMode(assertionsData: data, modeConfigsData: cfgData, nowEpochMS: nowEpochMS)
        } catch let err as NSError {
            if err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoPermissionError {
                return ["status": "permission_denied"]
            }
            if err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoSuchFileError {
                do {
                    _ = try FileManager.default.contentsOfDirectory(atPath: base.path)
                    return ["status": "ok", "dnd_active": false]
                } catch let dirErr as NSError {
                    let underlying = (dirErr.userInfo[NSUnderlyingErrorKey] as? NSError)
                    let isPerm = (dirErr.domain == NSCocoaErrorDomain && dirErr.code == NSFileReadNoPermissionError)
                        || (underlying?.domain == NSPOSIXErrorDomain && (underlying?.code == Int(EPERM) || underlying?.code == Int(EACCES)))
                    return ["status": isPerm ? "permission_denied" : "unavailable"]
                }
            }
            return ["status": "unavailable"]
        }
    }
}
