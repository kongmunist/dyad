import Foundation
import IOKit.ps
import DyadCore

/// Passive, read-only macOS battery & external power snapshot via IOKit Power Sources.
/// Never triggers sleep/wake/LidAwake actions or changes power settings.
enum BatterySnapshot {
    static func read() -> [String: Any] {
        let startedMS = Stamp.now().epochMS
        var fields: [String: Any] = [
            "source": "iops_power_sources",
            "interval_s": 60,
            "sample_started_ms": startedMS,
        ]

        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            fields["status"] = "unavailable"
            fields["sample_completed_ms"] = Stamp.now().epochMS
            return fields
        }

        let descriptions: [[String: Any]] = list.compactMap { source in
            IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any]
        }

        let batteryDesc = descriptions.first(where: {
            ($0[kIOPSTypeKey as String] as? String) == (kIOPSInternalBatteryType as String)
        }) ?? descriptions.first

        if let desc = batteryDesc {
            fields["status"] = "ok"
            if let cur = desc[kIOPSCurrentCapacityKey as String] as? Int,
               let maxCap = desc[kIOPSMaxCapacityKey as String] as? Int, maxCap > 0 {
                let pct = Int((Double(cur) * 100.0 / Double(maxCap)).rounded())
                fields["percent"] = max(0, min(100, pct))
            }
            let powerSource = desc[kIOPSPowerSourceStateKey as String] as? String
            if let powerSource {
                fields["power_source"] = powerSource
                fields["is_plugged_in"] = (powerSource == (kIOPSACPowerValue as String))
            }
            if let isCharging = desc[kIOPSIsChargingKey as String] as? Bool {
                fields["is_charging"] = isCharging
            }
            if let isCharged = desc[kIOPSIsChargedKey as String] as? Bool {
                fields["is_charged"] = isCharged
            }
            if let tte = desc[kIOPSTimeToEmptyKey as String] as? Int, tte > 0 {
                fields["time_to_empty_min"] = tte
            }
            if let ttf = desc[kIOPSTimeToFullChargeKey as String] as? Int, ttf > 0 {
                fields["time_to_full_min"] = ttf
            }
            if let health = desc[kIOPSBatteryHealthKey as String] as? String, !health.isEmpty {
                fields["battery_health"] = health
            }
            fields["low_power_mode"] = ProcessInfo.processInfo.isLowPowerModeEnabled
        } else {
            fields["status"] = "no_battery"
            fields["is_plugged_in"] = true
            fields["low_power_mode"] = ProcessInfo.processInfo.isLowPowerModeEnabled
        }

        if let adapter = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any] {
            if let watts = adapter[kIOPSPowerAdapterWattsKey as String] as? Int {
                fields["adapter_watts"] = watts
            }
            if let voltage = adapter["AdapterVoltage"] as? Int {
                fields["adapter_voltage_mv"] = voltage
            }
            if let current = adapter[kIOPSPowerAdapterCurrentKey as String] as? Int {
                fields["adapter_current_ma"] = current
            }
            if let name = adapter["Name"] as? String, !name.isEmpty {
                fields["adapter_name"] = name
            }
        }

        fields["sample_completed_ms"] = Stamp.now().epochMS
        return fields
    }
}
