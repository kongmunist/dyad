import Foundation

/// Model-scoped sensor-key facts from exelban/Stats Modules/Sensors/values.swift.
/// Processor averages describe available mapped sensors, not a package/junction sensor.
public enum TemperatureSnapshot {
    public static func keyGroups(chip: String) -> [String: [String]] {
        guard chip.hasPrefix("Apple M") else { return [:] }
        var groups = ["battery": ["TB1T", "TB2T"], "ssd_nand": ["TH0x"]]
        if chip.hasPrefix("Apple M5") {
            groups["cpu"] = ["Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K", "Tp0O", "Tp0R", "Tp0U", "Tp0X", "Tp0a", "Tp0d", "Tp0g", "Tp0j", "Tp0m", "Tp0p", "Tp0u", "Tp0y"]
            groups["gpu"] = ["Tg0U", "Tg0X", "Tg0d", "Tg0g", "Tg0j", "Tg1Y", "Tg1c", "Tg1g"]
        }
        return groups
    }
    public static func keys(chip: String) -> [String] { keyGroups(chip: chip).values.flatMap { $0 }.sorted() }
    public static func summarize(_ values: [String: Double], chip: String) -> [String: Any] {
        let mapping = keyGroups(chip: chip)
        var groups: [String: Any] = [:], available = 0, complete = true
        for name in ["cpu", "gpu", "battery", "ssd_nand"] {
            guard let keys = mapping[name] else { groups[name] = ["status": "unsupported_chip"]; complete = false; continue }
            let valid = keys.filter { key in guard let value = values[key] else { return false }; return value.isFinite && value > 0 && value <= 150 }
            if valid.count != keys.count { complete = false }
            let readings = valid.compactMap { values[$0] }
            var fields: [String: Any] = ["status": valid.isEmpty ? "unavailable" : valid.count == keys.count ? "ok" : "partial",
                                        "sensor_count": valid.count, "expected_sensor_count": keys.count, "keys": valid]
            if let maximum = readings.max() {
                available += 1
                fields["mean_c"] = (readings.reduce(0, +) / Double(readings.count) * 10).rounded() / 10
                fields["max_c"] = (maximum * 10).rounded() / 10
            }
            groups[name] = fields
        }
        return ["status": available == 4 && complete ? "ok" : available == 0 ? "unavailable" : "partial",
                "source": "smc_read_only", "chip": chip, "mapping": "stats_m5_cpu_gpu_apple_battery_nand_v1",
                "resolution_c": 0.1, "groups": groups]
    }
}
