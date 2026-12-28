import Darwin
import Foundation

/// Pure, unit-testable formatters, parsers, schedulers, quantizers, gesture summarizers,
/// and classifiers for computer-state telemetry. All timestamps use integer Unix milliseconds
/// (`epoch_ms`) or UTC offset seconds (`tz_offset_s`) for clean cross-source joining in DSWH.
public enum SystemTelemetry {
    /// Quantize a floating-point value to fixed step (e.g. 0.1 GB, 1%, 5% battery) so sub-unit noise
    /// never triggers unnecessary change-only writes or inflates compressed archive size.
    public static func quantize(_ value: Double, step: Double) -> Double {
        guard value.isFinite, step > 0 else { return 0 }
        let rounded = (value / step).rounded() * step
        let clean = (rounded * 10_000).rounded() / 10_000
        return clean == 0 ? 0 : clean
    }

    /// Format a finite Double as an exact `NSDecimalNumber` with `places` decimal places so
    /// `JSONSerialization` writes `4.1` instead of IEEE-754 binary64 noise (`4.0999999999999996`).
    public static func decimal(_ value: Double, places: Int) -> NSDecimalNumber {
        guard value.isFinite else { return NSDecimalNumber.zero }
        let p = max(0, min(6, places))
        let scale = pow(10.0, Double(p))
        let scaled = value * scale
        guard scaled.isFinite else { return NSDecimalNumber.zero }
        let rounded = scaled.rounded() / scale
        guard rounded.isFinite else { return NSDecimalNumber.zero }
        let clean = rounded == 0 ? 0.0 : rounded
        let posix = Locale(identifier: "en_US_POSIX")
        let str = String(format: "%.\(p)f", locale: posix, clean)
        let num = NSDecimalNumber(string: str, locale: posix)
        return num == NSDecimalNumber.notANumber ? NSDecimalNumber.zero : num
    }

    /// Quantize to `step` and return an exact `NSDecimalNumber` with `places` decimal places.
    public static func quantizeDecimal(_ value: Double, step: Double, places: Int) -> NSDecimalNumber {
        decimal(quantize(value, step: step), places: places)
    }

    /// Quantize logical point dimensions to the nearest multiple of `step` (default 40) so dragging/nudging
    /// a window by a few points never multiplies unique rows in the SQLite `contexts` table.
    public static func quantizePixels(_ value: Double, step: Int = 40) -> Int {
        guard value.isFinite, value > 0, step > 0 else { return 0 }
        let s = Double(step)
        return max(step, Int((value / s).rounded()) * step)
    }

    /// Classify a window's size relative to its owning display's logical bounds.
    /// Trusts `axFullScreen` when non-nil; only falls back to a tight covers-display check
    /// (verified against display intersection when coordinates are provided) when Accessibility
    /// could not report `AXFullScreen`.
    public static func classifyWindowSize(
        windowWidth: Double,
        windowHeight: Double,
        displayWidth: Double,
        displayHeight: Double,
        axFullScreen: Bool?,
        windowX: Double? = nil,
        windowY: Double? = nil,
        displayX: Double? = nil,
        displayY: Double? = nil
    ) -> (fullscreen: Bool, bucket: String, widthPx: Int, heightPx: Int) {
        let wPx = quantizePixels(windowWidth)
        let hPx = quantizePixels(windowHeight)
        let dArea = max(1.0, displayWidth * displayHeight)
        let wArea = max(0.0, windowWidth * windowHeight)
        let areaFrac = wArea / dArea
        let isFS: Bool
        if let axFullScreen {
            isFS = axFullScreen
        } else if displayWidth > 0 && displayHeight > 0 {
            if let wx = windowX, let wy = windowY, let dx = displayX, let dy = displayY {
                let ix = max(0.0, min(wx + windowWidth, dx + displayWidth) - max(wx, dx))
                let iy = max(0.0, min(wy + windowHeight, dy + displayHeight) - max(wy, dy))
                isFS = ix >= displayWidth * 0.99 && iy >= displayHeight * 0.995
            } else {
                isFS = windowWidth >= displayWidth * 0.99 && windowHeight >= displayHeight * 0.995
            }
        } else {
            isFS = false
        }
        let bucket: String
        if isFS {
            bucket = "fullscreen"
        } else if areaFrac >= 0.82 {
            bucket = "maximized"
        } else if areaFrac >= 0.52 {
            bucket = "large"
        } else if areaFrac >= 0.28 {
            bucket = "half"
        } else {
            bucket = "compact"
        }
        return (fullscreen: isFS, bucket: bucket, widthPx: wPx, heightPx: hPx)
    }

    /// Map Darwin `kern.memorystatus_vm_pressure_level` (1=normal, 2=warn, 4=critical) to a canonical string.
    public static func memoryPressureLabel(level: Int32) -> String {
        switch level {
        case 4...: return "critical"
        case 2: return "warn"
        case 1: return "normal"
        default: return "unknown"
        }
    }

    /// Map `ProcessInfo.ThermalState` raw value to a canonical string.
    public static func thermalStateLabel(rawValue: Int) -> String {
        switch rawValue {
        case 0: return "nominal"
        case 1: return "fair"
        case 2: return "serious"
        case 3: return "critical"
        default: return "unknown"
        }
    }

    /// Classify clipboard pasteboard UTIs/types into a privacy-safe metadata category without ever
    /// reading pasteboard text, URLs, or binary bytes.
    public static func classifyClipboardTypes(_ typeIdentifiers: [String]) -> String {
        let lower = typeIdentifiers.map { $0.lowercased() }
        if lower.contains(where: { $0.contains("file-url") || $0 == "public.file-url" || $0 == "nsfilenamespboardtype" }) {
            return "file"
        }
        if lower.contains(where: { $0.contains("public.png") || $0.contains("public.tiff") || $0.contains("public.jpeg") || $0.contains("public.image") }) {
            return "image"
        }
        if lower.contains(where: { $0 == "public.url" || $0.contains("url-name") }) {
            return "url"
        }
        if lower.contains(where: { $0.contains("utf8-plain-text") || $0.contains("public.text") || $0.contains("public.rtf") || $0.contains("public.html") || $0.contains("string") }) {
            return "text"
        }
        return lower.isEmpty ? "empty" : "other"
    }

    /// Parse macOS `~/Library/DoNotDisturb/DB/Assertions.json` (plus optional `ModeConfigurations.json`)
    /// into a compact, Unix-timestamped Focus/DND state dictionary.
    /// Supports real macOS `DoNotDisturbServer` keys (`assertionDetailsDateIntervalLifetimeEndDateTimestamp` /
    /// `LifetimeStartDateTimestamp`), respects `storeAssertionInvalidationRecords`, filters expired/future
    /// intervals, and omits `dnd_active` on parse errors.
    public static func parseFocusMode(
        assertionsData: Data,
        modeConfigsData: Data?,
        nowEpochMS: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> [String: Any] {
        guard let root = try? JSONSerialization.jsonObject(with: assertionsData) as? [String: Any],
              let dataArr = root["data"] as? [[String: Any]] else {
            return ["status": "parse_error"]
        }
        var modeNames: [String: String] = [:]
        if let cfgData = modeConfigsData,
           let cfgRoot = try? JSONSerialization.jsonObject(with: cfgData) as? [String: Any],
           let cfgArr = cfgRoot["data"] as? [[String: Any]] {
            for entry in cfgArr {
                if let configs = entry["modeConfigurations"] as? [String: [String: Any]] {
                    for (key, cfg) in configs {
                        if let mode = cfg["mode"] as? [String: Any],
                           let name = mode["name"] as? String, !name.isEmpty {
                            modeNames[key] = name
                            if let mid = mode["modeIdentifier"] as? String {
                                modeNames[mid] = name
                            }
                        }
                    }
                }
            }
        }

        // Apple Cocoa reference date offset (2001-01-01T00:00:00Z -> Unix epoch).
        // DoNotDisturbServer stores CFAbsoluteTime seconds (values ~0..1.5e9 through 2048+).
        let cocoaEpochOffsetS: Double = 978_307_200.0
        func cocoaToUnixMS(_ raw: Double) -> Int64? {
            guard raw.isFinite, raw > 0, raw < 4_102_444_800.0 else { return nil }
            let unixS = raw >= 1_500_000_000.0 ? raw : (raw + cocoaEpochOffsetS)
            let ms = (unixS * 1000.0).rounded()
            guard ms.isFinite, ms >= 0, ms < Double(Int64.max / 2) else { return nil }
            return Int64(ms)
        }

        // 1. Collect invalidation records (explicit assertion UUIDs + store-wide invalidation timestamps).
        var invalidatedUUIDs = Set<String>()
        var latestStoreInvalidationMS: Int64?
        for entry in dataArr {
            guard let invRecords = entry["storeAssertionInvalidationRecords"] as? [[String: Any]] else { continue }
            for inv in invRecords {
                let invMS = (inv["invalidationDateTimestamp"] as? Double).flatMap(cocoaToUnixMS)
                // Ignore future-dated invalidation records that haven't taken effect yet.
                if let invMS, invMS > nowEpochMS { continue }
                let assertionObj = inv["assertion"] as? [String: Any]
                if let uuid = (assertionObj?["assertionUUID"] as? String) ?? (inv["assertionUUID"] as? String), !uuid.isEmpty {
                    invalidatedUUIDs.insert(uuid)
                } else if let invMS {
                    // Store-wide invalidation (not scoped to one UUID) invalidates strictly older assertions.
                    if latestStoreInvalidationMS == nil || invMS > latestStoreInvalidationMS! {
                        latestStoreInvalidationMS = invMS
                    }
                }
            }
        }

        // 2. Collect active, non-expired, non-invalidated assertions.
        var activeRecords: [(modeID: String, modeName: String, sinceMS: Int64?)] = []
        for entry in dataArr {
            guard let records = entry["storeAssertionRecords"] as? [[String: Any]] else { continue }
            for rec in records {
                if let uuid = rec["assertionUUID"] as? String, invalidatedUUIDs.contains(uuid) {
                    continue
                }
                let sinceMS = (rec["assertionStartDateTimestamp"] as? Double).flatMap(cocoaToUnixMS)
                if let sinceMS, sinceMS > nowEpochMS {
                    // Skip future-dated assertions that have not started yet.
                    continue
                }
                if let invMS = latestStoreInvalidationMS, let sinceMS, sinceMS < invMS {
                    // Strictly older than a store-wide invalidation (preserves same-instant Focus handoff).
                    continue
                }
                let details = rec["assertionDetails"] as? [String: Any]
                if let lifetime = details?["assertionDetailsLifetime"] as? [String: Any] {
                    // Real macOS DoNotDisturbServer key: assertionDetailsDateIntervalLifetimeEndDateTimestamp
                    let endRaw = (lifetime["assertionDetailsDateIntervalLifetimeEndDateTimestamp"] as? Double)
                        ?? (lifetime["assertionDetailsDateIntervalEndDateTimestamp"] as? Double)
                    if let endRaw, let endMS = cocoaToUnixMS(endRaw), endMS < nowEpochMS {
                        continue
                    }
                    let startRaw = (lifetime["assertionDetailsDateIntervalLifetimeStartDateTimestamp"] as? Double)
                        ?? (lifetime["assertionDetailsDateIntervalStartDateTimestamp"] as? Double)
                    if let startRaw, let startMS = cocoaToUnixMS(startRaw), startMS > nowEpochMS {
                        continue
                    }
                }
                let modeID = (details?["assertionDetailsModeIdentifier"] as? String)
                    ?? (rec["assertionDetailsModeIdentifier"] as? String)
                    ?? "com.apple.donotdisturb.mode.default"
                let modeName = modeNames[modeID]
                    ?? (modeID.contains("sleep") ? "Sleep"
                        : modeID.contains("driving") ? "Driving"
                        : modeID.contains("work") ? "Work"
                        : "Do Not Disturb")
                activeRecords.append((modeID: modeID, modeName: modeName, sinceMS: sinceMS))
            }
        }
        activeRecords.sort { lhs, rhs in
            let lSince = lhs.sinceMS ?? 0
            let rSince = rhs.sinceMS ?? 0
            if lSince != rSince { return lSince > rSince }
            return lhs.modeID < rhs.modeID
        }
        guard let primary = activeRecords.first else {
            return ["status": "ok", "dnd_active": false]
        }
        var out: [String: Any] = [
            "status": "ok",
            "dnd_active": true,
            "mode_id": primary.modeID,
            "mode_name": primary.modeName,
            "active_assertion_count": activeRecords.count,
        ]
        if let sinceMS = primary.sinceMS {
            out["since_epoch_ms"] = sinceMS
        }
        return out
    }

    /// Canonical Unix-first timezone snapshot payload (omits `observed_epoch_ms` so change-only
    /// deduplication stays stable; the enclosing event's `epoch_ms` holds the Unix timestamp).
    public static func timezoneFields(timeZone: TimeZone = .autoupdatingCurrent, epochMS: Int64) -> [String: Any] {
        let now = Date(timeIntervalSince1970: Double(epochMS) / 1000.0)
        return [
            "tz_iana": timeZone.identifier,
            "tz_offset_s": timeZone.secondsFromGMT(for: now),
            "is_dst": timeZone.isDaylightSavingTime(for: now),
        ]
    }

    // MARK: - Mach Host Telemetry (Leak-Safe, Unit-Testable)

    /// Reads Mach CPU ticks safely deallocating the `mach_host_self()` send right.
    public static func readHostCPUTicks() -> (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)? {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return (
            user: UInt64(info.cpu_ticks.0),
            system: UInt64(info.cpu_ticks.1),
            idle: UInt64(info.cpu_ticks.2),
            nice: UInt64(info.cpu_ticks.3)
        )
    }

    /// Reads Activity-Monitor-equivalent used & compressed memory bytes safely deallocating `mach_host_self()`.
    public static func readHostMemoryBytes() -> (usedBytes: Double, compressedBytes: Double)? {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        var pageSize: vm_size_t = 0
        if host_page_size(host, &pageSize) != KERN_SUCCESS || pageSize == 0 {
            pageSize = vm_kernel_page_size
        }
        guard pageSize > 0 else { return nil }
        let ps = Double(pageSize)
        let internalPages = Double(vmStats.internal_page_count)
        let purgeablePages = Double(vmStats.purgeable_count)
        let wiredPages = Double(vmStats.wire_count)
        let compressedPages = Double(vmStats.compressor_page_count)
        let usedBytes = max(0, (internalPages - purgeablePages + wiredPages + compressedPages) * ps)
        let compressedBytes = compressedPages * ps
        return (usedBytes: usedBytes, compressedBytes: compressedBytes)
    }

    /// Compute CPU percentage deltas from two consecutive `host_cpu_load_info` tick tuples.
    /// Safely handles genuine 32-bit Mach tick wraparound (~every 31–35 days on 14–16 cores)
    /// while still returning `nil` on spurious counter regressions.
    public static func cpuUsageDelta(
        prev: (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64),
        curr: (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)
    ) -> (totalPct: Int, userPct: Int, systemPct: Int)? {
        func tickDelta(_ a: UInt64, _ b: UInt64) -> UInt64? {
            if b >= a { return b - a }
            let uint32Max = UInt64(UInt32.max)
            guard a <= uint32Max, b <= uint32Max, a > 0xE000_0000, b < 0x2000_0000 else {
                return nil
            }
            return (uint32Max - a) + 1 + b
        }
        guard let du = tickDelta(prev.user, curr.user),
              let dn = tickDelta(prev.nice, curr.nice),
              let ds = tickDelta(prev.system, curr.system),
              let di = tickDelta(prev.idle, curr.idle) else { return nil }
        let dUser = du + dn
        let dSys = ds
        let dIdle = di
        let total = dUser + dSys + dIdle
        guard total > 0 else { return nil }
        let busy = dUser + dSys
        return (
            totalPct: min(100, max(0, Int((Double(busy) * 100.0 / Double(total)).rounded()))),
            userPct: min(100, max(0, Int((Double(dUser) * 100.0 / Double(total)).rounded()))),
            systemPct: min(100, max(0, Int((Double(dSys) * 100.0 / Double(total)).rounded())))
        )
    }

    // MARK: - 64-Bit Routing-Table Network Counter Parser & Per-Interface Delta

    /// Parses a raw `sysctl([CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0])` routing buffer into
    /// per-interface 64-bit `(rx, tx)` counters.
    /// - Walks using the 4-byte common routing header so interleaved `RTM_NEWADDR` (~60 B) and
    ///   `RTM_NEWMADDR2` (~24 B) messages never terminate the walk early.
    /// - Reads `sockaddr_dl` family & name length as single bytes (never over-reading 20-byte struct).
    /// - Returns `nil` if framing is malformed / truncated (never returning a partial sum).
    /// - Counts physical `en*` and cellular `pdp_ip*` interfaces (and a `bridge*` interface only when
    ///   it is the active `includeBridgeInterface` and not already covered, avoiding bridge+member double counting).
    public static func parseNetworkInterfaceCounters(
        routingBuffer: Data,
        includeBridgeInterface: String? = nil
    ) -> [String: (rx: UInt64, tx: UInt64)]? {
        let validLen = routingBuffer.count
        guard validLen > 0 else { return nil }

        let msgHdr2Size = MemoryLayout<if_msghdr2>.size
        let sdlFamilyOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_family) ?? 1
        let sdlNlenOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_nlen) ?? 5
        let sdlDataOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) ?? 8

        var counters: [String: (rx: UInt64, tx: UInt64)] = [:]
        var complete = false

        routingBuffer.withUnsafeBytes { raw in
            var offset = 0
            while offset < validLen {
                guard offset + 4 <= validLen else { return }
                let msgLen = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                let msgType = Int32(raw.loadUnaligned(fromByteOffset: offset + 3, as: UInt8.self))
                guard msgLen >= 4, offset + msgLen <= validLen else { return }
                if msgType == RTM_IFINFO2, msgLen >= msgHdr2Size {
                    let msg2 = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    let flags = msg2.ifm_flags
                    let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
                    let isLoopback = (flags & IFF_LOOPBACK) != 0
                    let sdlBase = offset + msgHdr2Size
                    if isUp, !isLoopback, msgLen >= msgHdr2Size + sdlDataOffset {
                        let family = raw.loadUnaligned(fromByteOffset: sdlBase + sdlFamilyOffset, as: UInt8.self)
                        let nlen = Int(raw.loadUnaligned(fromByteOffset: sdlBase + sdlNlenOffset, as: UInt8.self))
                        if Int32(family) == AF_LINK,
                           nlen > 0,
                           msgHdr2Size + sdlDataOffset + nlen <= msgLen {
                            let nameStart = sdlBase + sdlDataOffset
                            let name = String(decoding: raw[nameStart..<(nameStart + nlen)], as: UTF8.self)
                            // When a bridge interface is primary, count only that bridge (avoiding bridge + physical member double counting);
                            // otherwise count physical `en*` and cellular `pdp_ip*` interfaces.
                            let eligible: Bool
                            if let bridge = includeBridgeInterface {
                                eligible = (name == bridge) || name.hasPrefix("pdp_ip")
                            } else {
                                eligible = name.hasPrefix("en") || name.hasPrefix("pdp_ip")
                            }
                            if eligible {
                                counters[name] = (rx: msg2.ifm_data.ifi_ibytes, tx: msg2.ifm_data.ifi_obytes)
                            }
                        }
                    }
                }
                offset += msgLen
            }
            complete = (offset == validLen)
        }
        return complete ? counters : nil
    }

    /// Reads live 64-bit per-interface network counters via `sysctl(NET_RT_IFLIST2)` with `ENOMEM` retry.
    public static func readLiveNetworkInterfaceCounters(includeBridgeInterface: String? = nil) -> [String: (rx: UInt64, tx: UInt64)]? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        for _ in 0..<2 {
            var len: size_t = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &len, nil, 0) == 0, len > 0 else {
                return nil
            }
            var allocLen = len + 1024
            var candidate = Data(count: allocLen)
            let rc = candidate.withUnsafeMutableBytes { buf -> Int32 in
                guard let base = buf.baseAddress else { return -1 }
                return sysctl(&mib, UInt32(mib.count), base, &allocLen, nil, 0)
            }
            if rc == 0 {
                let validLen = min(allocLen, candidate.count)
                return parseNetworkInterfaceCounters(
                    routingBuffer: candidate.prefix(validLen),
                    includeBridgeInterface: includeBridgeInterface
                )
            }
            if errno != ENOMEM { return nil }
        }
        return nil
    }

    /// Compute per-interface network throughput deltas across continuing interfaces only, so plugging in
    /// an interface with 20 GiB prior history never creates a fake spike and unplugging one never discards
    /// traffic on remaining interfaces.
    public static func perInterfaceNetworkDelta(
        prev: [String: (rx: UInt64, tx: UInt64)],
        curr: [String: (rx: UInt64, tx: UInt64)],
        elapsedSeconds: Double
    ) -> (rxBytesPerSec: Int, txBytesPerSec: Int, rxKB: Int, txKB: Int)? {
        guard elapsedSeconds >= 1.0, elapsedSeconds.isFinite else { return nil }
        var totalDRx: UInt64 = 0
        var totalDTx: UInt64 = 0
        var matched = 0
        for (iface, currVal) in curr {
            guard let prevVal = prev[iface],
                  currVal.rx >= prevVal.rx,
                  currVal.tx >= prevVal.tx else { continue }
            totalDRx &+= (currVal.rx - prevVal.rx)
            totalDTx &+= (currVal.tx - prevVal.tx)
            matched += 1
        }
        guard matched > 0 else { return nil }
        return (
            rxBytesPerSec: Int((Double(totalDRx) / elapsedSeconds).rounded()),
            txBytesPerSec: Int((Double(totalDTx) / elapsedSeconds).rounded()),
            rxKB: Int((Double(totalDRx) / 1024.0).rounded()),
            txKB: Int((Double(totalDTx) / 1024.0).rounded())
        )
    }

    /// Compute network throughput delta safely handling interface counter resets.
    public static func networkThroughputDelta(
        prevRxBytes: UInt64,
        prevTxBytes: UInt64,
        currRxBytes: UInt64,
        currTxBytes: UInt64,
        elapsedSeconds: Double
    ) -> (rxBytesPerSec: Int, txBytesPerSec: Int, rxKB: Int, txKB: Int)? {
        guard elapsedSeconds >= 1.0, elapsedSeconds.isFinite,
              currRxBytes >= prevRxBytes, currTxBytes >= prevTxBytes else { return nil }
        let dRx = currRxBytes - prevRxBytes
        let dTx = currTxBytes - prevTxBytes
        return (
            rxBytesPerSec: Int((Double(dRx) / elapsedSeconds).rounded()),
            txBytesPerSec: Int((Double(dTx) / elapsedSeconds).rounded()),
            rxKB: Int((Double(dRx) / 1024.0).rounded()),
            txKB: Int((Double(dTx) / 1024.0).rounded())
        )
    }

    /// Re-normalizes float fields decoded via `JSONSerialization.jsonObject` from `--metadata-helper`
    /// stdout back into exact `NSDecimalNumber` values so binary64 pipe noise never reaches SQLite.
    public static func normalizeHelperAudioEvent(
        _ rawFields: [String: Any]
    ) -> (audioSample: [String: Any], volumeGesture: [String: Any]?) {
        var sample = rawFields
        sample.removeValue(forKey: "_event")
        sample.removeValue(forKey: "observed_continuous_ns")
        if var audio = sample["audio"] as? [String: Any],
           let rawVols = audio["volume_controls"] as? [String: Any] {
            var cleanVols: [String: Any] = [:]
            for (k, v) in rawVols {
                if let n = v as? NSNumber {
                    cleanVols[k] = decimal(n.doubleValue, places: 2)
                }
            }
            audio["volume_controls"] = cleanVols
            sample["audio"] = audio
        }
        let rawGesture = sample.removeValue(forKey: "volume_gesture") as? [String: Any]
        let volumeGesture: [String: Any]? = rawGesture.map { g in
            var clean = g
            for key in ["start_pct", "end_pct", "net_delta_pct", "total_travel_pct", "avg_speed_pct_per_s", "peak_speed_pct_per_s"] {
                if let n = clean[key] as? NSNumber {
                    clean[key] = decimal(n.doubleValue, places: 1)
                }
            }
            return clean
        }
        return (audioSample: sample, volumeGesture: volumeGesture)
    }

    // MARK: - Computer Uptime & Per-Category Idle Formatting

    /// Reads `KERN_BOOTTIME` via `sysctl` as Unix epoch seconds (or `nil` on failure).
    public static func readBootEpochSeconds() -> Double? {
        var bt = timeval()
        var sz = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &bt, &sz, nil, 0) == 0, bt.tv_sec > 0 else { return nil }
        return Double(bt.tv_sec) + Double(bt.tv_usec) / 1_000_000.0
    }

    /// Formats computer uptime fields:
    /// - `uptime_s`: total wall-clock seconds since boot (including sleep, matching macOS `uptime`)
    /// - `awake_uptime_s`: monotonic awake seconds since boot (excluding sleep, `ProcessInfo.systemUptime`)
    /// - `boot_epoch_ms`: Unix millisecond boot timestamp
    public static func uptimeFields(
        bootEpochS: Double?,
        nowEpochS: Double,
        awakeUptimeS: Double
    ) -> [String: Any] {
        var out: [String: Any] = [:]
        if awakeUptimeS.isFinite, awakeUptimeS >= 0 {
            out["awake_uptime_s"] = Int(awakeUptimeS.rounded())
        }
        if let bootEpochS, bootEpochS.isFinite, bootEpochS > 0 {
            let bootMS = Int64((bootEpochS * 1000.0).rounded())
            out["boot_epoch_ms"] = bootMS
            if nowEpochS.isFinite, nowEpochS >= bootEpochS {
                out["uptime_s"] = Int((nowEpochS - bootEpochS).rounded())
            }
        }
        return out
    }

    /// Formats per-category computer idle times (in seconds, 0.1 s precision), reconciling
    /// CoreGraphics `CGEventSource` values with event-tap observed timestamps when available.
    public static func idleCategoryFields(
        cgAnyS: Double,
        cgKeyboardS: Double,
        cgMouseMoveS: Double,
        cgMouseClickS: Double,
        cgScrollS: Double,
        hidIdleS: Double? = nil,
        tapIdle: TapCategoryIdleSeconds = TapCategoryIdleSeconds()
    ) -> [String: Any] {
        func clean(_ cg: Double, _ tap: Double?) -> NSDecimalNumber? {
            var best: Double?
            if cg.isFinite, cg >= 0, cg < 1e9 { best = cg }
            if let t = tap, t.isFinite, t >= 0, t < 1e9 {
                best = best.map { min($0, t) } ?? t
            }
            guard let v = best else { return nil }
            return decimal(v, places: 1)
        }
        var out: [String: Any] = [:]
        if let v = clean(cgAnyS, tapIdle.anyS) { out["any_s"] = v }
        if let v = clean(cgKeyboardS, tapIdle.keyboardS) { out["keyboard_s"] = v }
        if let v = clean(cgMouseMoveS, tapIdle.mouseMoveS) { out["mouse_move_s"] = v }
        if let v = clean(cgMouseClickS, tapIdle.mouseClickS) { out["mouse_click_s"] = v }
        if let v = clean(cgScrollS, tapIdle.scrollS) { out["scroll_s"] = v }
        if let hid = hidIdleS, hid.isFinite, hid >= 0, hid < 1e9 {
            out["hid_s"] = decimal(hid, places: 1)
        }
        return out
    }
}

/// Optional per-category idle durations (seconds) observed directly by the Quartz event tap,
/// used to reconcile against `CGEventSource` (which can lag during some full-screen apps/games).
public struct TapCategoryIdleSeconds: Equatable {
    public var anyS: Double?
    public var keyboardS: Double?
    public var mouseMoveS: Double?
    public var mouseClickS: Double?
    public var scrollS: Double?

    public init(
        anyS: Double? = nil,
        keyboardS: Double? = nil,
        mouseMoveS: Double? = nil,
        mouseClickS: Double? = nil,
        scrollS: Double? = nil
    ) {
        self.anyS = anyS
        self.keyboardS = keyboardS
        self.mouseMoveS = mouseMoveS
        self.mouseClickS = mouseClickS
        self.scrollS = scrollS
    }
}

// MARK: - 5-Second Keyboard & Mouse Action Counter

/// Tracks keyboard and mouse action counts over 5-second windows:
/// - **Bucketed cadence (`flushBucket`)**: emits one compact `input_5s` record per 5-second tick
///   whenever `kb_actions > 0 || mouse_actions > 0`, plus a single trailing zero bucket when
///   activity stops (zero storage overhead while idle).
/// - **Rolling trailing 5 s (`rollingSnapshot`)**: instant snapshot of actions in `[now - 5s, now]`
///   for embedding inside periodic `system_health` records.
public struct InputFiveSecondTracker {
    public enum ActionKind: Equatable {
        case keyDown
        case keyUp
        case keyModifier
        case mouseClick
        case mouseMove
        case mouseScroll
    }

    public struct Counts: Equatable {
        public var kbKeyDowns: Int = 0
        public var kbKeyUps: Int = 0
        public var kbModifiers: Int = 0
        public var mouseClicks: Int = 0
        public var mouseMoves: Int = 0
        public var mouseScrolls: Int = 0

        public init(
            kbKeyDowns: Int = 0,
            kbKeyUps: Int = 0,
            kbModifiers: Int = 0,
            mouseClicks: Int = 0,
            mouseMoves: Int = 0,
            mouseScrolls: Int = 0
        ) {
            self.kbKeyDowns = kbKeyDowns
            self.kbKeyUps = kbKeyUps
            self.kbModifiers = kbModifiers
            self.mouseClicks = mouseClicks
            self.mouseMoves = mouseMoves
            self.mouseScrolls = mouseScrolls
        }

        /// Total keyboard actions (`keyDown + keyUp + flagsChanged`).
        public var kbActions: Int { kbKeyDowns + kbKeyUps + kbModifiers }
        /// Total mouse actions (`button down/up + move/drag + scroll wheel`).
        public var mouseActions: Int { mouseClicks + mouseMoves + mouseScrolls }
        public var isZero: Bool { kbActions == 0 && mouseActions == 0 }

        public func dictionary(windowSeconds: Double) -> [String: Any] {
            [
                "window_s": SystemTelemetry.decimal(windowSeconds, places: 1),
                "kb_actions": kbActions,
                "kb_key_downs": kbKeyDowns,
                "kb_key_ups": kbKeyUps,
                "kb_modifiers": kbModifiers,
                "mouse_actions": mouseActions,
                "mouse_clicks": mouseClicks,
                "mouse_moves": mouseMoves,
                "mouse_scrolls": mouseScrolls,
            ]
        }
    }

    public static let windowNS: Int64 = 5_000_000_000
    private var bucket = Counts()
    private var bucketStartNS: Int64?
    private var previousBucketWasNonZero = false
    private var rollingRing: [(ns: Int64, kind: ActionKind)] = []

    public init() {}

    public mutating func record(_ kind: ActionKind, continuousNS: Int64) {
        if bucketStartNS == nil {
            bucketStartNS = continuousNS
        }
        switch kind {
        case .keyDown: bucket.kbKeyDowns += 1
        case .keyUp: bucket.kbKeyUps += 1
        case .keyModifier: bucket.kbModifiers += 1
        case .mouseClick: bucket.mouseClicks += 1
        case .mouseMove: bucket.mouseMoves += 1
        case .mouseScroll: bucket.mouseScrolls += 1
        }
        rollingRing.append((continuousNS, kind))
        if rollingRing.count > 4096 {
            pruneRolling(nowNS: continuousNS)
        }
    }

    private mutating func pruneRolling(nowNS: Int64) {
        let cutoff = nowNS - Self.windowNS
        rollingRing.removeAll { $0.ns < cutoff }
    }

    /// Returns exact counts observed during the trailing 5 seconds `[nowNS - 5s, nowNS]`.
    public mutating func rollingSnapshot(nowNS: Int64) -> Counts {
        pruneRolling(nowNS: nowNS)
        let cutoff = nowNS - Self.windowNS
        var out = Counts()
        for entry in rollingRing where entry.ns >= cutoff && entry.ns <= nowNS {
            switch entry.kind {
            case .keyDown: out.kbKeyDowns += 1
            case .keyUp: out.kbKeyUps += 1
            case .keyModifier: out.kbModifiers += 1
            case .mouseClick: out.mouseClicks += 1
            case .mouseMove: out.mouseMoves += 1
            case .mouseScroll: out.mouseScrolls += 1
            }
        }
        return out
    }

    /// Drains the current 5-second bucket and returns a telemetry dictionary if active OR on the
    /// single trailing zero transition after activity stops (returns `nil` during sustained idle).
    public mutating func flushBucket(nowNS: Int64, nominalWindowS: Double = 5.0) -> [String: Any]? {
        let counts = bucket
        let start = bucketStartNS
        bucket = Counts()
        bucketStartNS = nowNS

        if counts.isZero {
            guard previousBucketWasNonZero else { return nil }
            previousBucketWasNonZero = false
        } else {
            previousBucketWasNonZero = true
        }

        let elapsedS: Double
        if let start, nowNS > start {
            elapsedS = min(60.0, max(0.1, Double(nowNS - start) / 1_000_000_000.0))
        } else {
            elapsedS = nominalWindowS
        }
        return counts.dictionary(windowSeconds: elapsedS)
    }

    /// Resets transient bucket & ring state across sleep/lock/pause boundaries.
    public mutating func reset() {
        bucket = Counts()
        bucketStartNS = nil
        previousBucketWasNonZero = false
        rollingRing.removeAll(keepingCapacity: false)
    }
}

// MARK: - Monotonic Idle-Aware Health Scheduler

/// Schedules `system_health` / Bluetooth / Focus sampling at 60 s when active and 300 s when idle.
/// Edge-triggered on `setAllowed(_:)` so repeated 30-second `WindowTracker.refresh()` calls never
/// reset the idle cadence and starve idle collection.
public struct IdleHealthScheduler {
    private var allowed = false
    private var lastSampleMonotonicS: Double?

    public init() {}

    /// Returns `true` only on an actual allowed-state transition (caller can bump generation / reset baselines).
    @discardableResult
    public mutating func setAllowed(_ newAllowed: Bool) -> Bool {
        guard allowed != newAllowed else { return false }
        allowed = newAllowed
        lastSampleMonotonicS = nil
        return true
    }

    public mutating func reset() {
        lastSampleMonotonicS = nil
    }

    /// Evaluates whether a scheduled health sample is due at `nowMonotonicS`.
    public mutating func shouldSample(nowMonotonicS: Double, isIdle: Bool) -> (shouldRun: Bool, nominalIntervalS: Int) {
        guard allowed, nowMonotonicS.isFinite else { return (false, isIdle ? 300 : 60) }
        let nominal = isIdle ? 300 : 60
        // 5-second tolerance so minute-boundary jitter never skips a 60s or 300s tick.
        let threshold = Double(nominal) - 5.0
        guard let last = lastSampleMonotonicS else {
            lastSampleMonotonicS = nowMonotonicS
            return (true, nominal)
        }
        if nowMonotonicS - last >= threshold {
            lastSampleMonotonicS = nowMonotonicS
            return (true, nominal)
        }
        return (false, nominal)
    }
}

// MARK: - Volume Swipe / Step Gesture Summarizer

/// Accumulates intermediate CoreAudio volume notifications during a slider drag, knob twist, or
/// volume-key hold using incremental O(1) running stats (no trajectory loss on long gestures) and
/// condenses them into one compact swipe/step summary when settled.
public struct VolumeGestureTracker {
    private var baselinePct: Double?
    private var firstEpochMS: Int64?
    private var firstPct: Double = 0
    private var lastEpochMS: Int64 = 0
    private var lastPct: Double = 0
    private var totalTravel: Double = 0
    private var timedTravel: Double = 0
    private var timedDurationMS: Int64 = 0
    private var peakSpeed: Double = 0
    private var reversals = 0
    private var lastSign = 0
    private var stepCount = 0

    public init() {}

    public var isActive: Bool { firstEpochMS != nil }

    /// Update the known settled volume baseline (used to anchor the start of the next single-step or drag gesture).
    public mutating func setBaseline(_ volumePct: Double?) {
        guard let v = volumePct, v.isFinite else { return }
        if firstEpochMS == nil {
            baselinePct = v
        }
    }

    /// Record a volume sample during an active adjustment. Deduplicates simultaneous stereo-channel callbacks.
    public mutating func record(epochMS: Int64, volumePct: Double) {
        guard volumePct.isFinite else { return }
        if firstEpochMS == nil {
            if let base = baselinePct, abs(volumePct - base) >= 0.05 {
                firstEpochMS = epochMS
                firstPct = base
                lastEpochMS = epochMS
                lastPct = base
                accumulate(epochMS: epochMS, volumePct: volumePct)
            } else {
                firstEpochMS = epochMS
                firstPct = volumePct
                lastEpochMS = epochMS
                lastPct = volumePct
            }
            return
        }
        accumulate(epochMS: epochMS, volumePct: volumePct)
    }

    private mutating func accumulate(epochMS: Int64, volumePct: Double) {
        let dv = volumePct - lastPct
        guard abs(dv) >= 0.05 else { return }
        stepCount += 1
        totalTravel += abs(dv)
        let sign = dv > 0 ? 1 : -1
        if lastSign != 0 && sign != lastSign {
            reversals += 1
        }
        lastSign = sign
        let dtMS = epochMS - lastEpochMS
        if dtMS >= 5 {
            // Only include timed segments >= 5 ms (matching peakSpeed) so avg_speed <= peak_speed always holds.
            timedTravel += abs(dv)
            timedDurationMS += dtMS
            let speed = abs(dv) / (Double(dtMS) / 1000.0)
            if speed > peakSpeed { peakSpeed = speed }
        }
        lastEpochMS = epochMS
        lastPct = volumePct
    }

    public mutating func reset(baseline: Double? = nil) {
        clearActive()
        if let baseline, baseline.isFinite {
            baselinePct = baseline
        } else {
            baselinePct = nil
        }
    }

    private mutating func clearActive() {
        firstEpochMS = nil
        firstPct = 0
        lastEpochMS = 0
        lastPct = 0
        totalTravel = 0
        timedTravel = 0
        timedDurationMS = 0
        peakSpeed = 0
        reversals = 0
        lastSign = 0
        stepCount = 0
    }

    /// Finalize the active gesture into a compact telemetry dictionary (or `nil` if no meaningful change).
    public mutating func finish() -> [String: Any]? {
        let hadActive = (firstEpochMS != nil)
        let finalPct = lastPct
        defer {
            if hadActive { baselinePct = finalPct }
            clearActive()
        }
        guard let startMS = firstEpochMS, stepCount >= 1, totalTravel >= 0.05 else {
            return nil
        }

        let netDelta = lastPct - firstPct
        let durationMS = max(0, lastEpochMS - startMS)
        let direction: String
        if reversals > 0 && abs(netDelta) < totalTravel * 0.4 {
            direction = "oscillate"
        } else if netDelta > 0.05 {
            direction = "up"
        } else if netDelta < -0.05 {
            direction = "down"
        } else {
            direction = "oscillate"
        }
        let gestureKind = (stepCount >= 2 && durationMS >= 80) ? "swipe" : "step"

        var out: [String: Any] = [
            "gesture_kind": gestureKind,
            "direction": direction,
            "start_pct": SystemTelemetry.decimal(firstPct, places: 1),
            "end_pct": SystemTelemetry.decimal(lastPct, places: 1),
            "net_delta_pct": SystemTelemetry.decimal(netDelta, places: 1),
            "total_travel_pct": SystemTelemetry.decimal(totalTravel, places: 1),
            "duration_ms": durationMS,
            "step_count": stepCount,
            "reversals": reversals,
            "started_epoch_ms": startMS,
            "ended_epoch_ms": lastEpochMS,
        ]
        if timedDurationMS > 0 && timedTravel > 0 {
            let avgSpeed = timedTravel / (Double(timedDurationMS) / 1000.0)
            out["avg_speed_pct_per_s"] = SystemTelemetry.decimal(avgSpeed, places: 1)
        }
        if peakSpeed > 0 {
            out["peak_speed_pct_per_s"] = SystemTelemetry.decimal(peakSpeed, places: 1)
        }
        return out
    }
}

// MARK: - Window Move / Resize Gesture Summarizer

/// Accumulates intermediate Accessibility window move/resize frames during a drag or keyboard snap
/// using O(1) incremental trajectory totals (never truncates long drags, tracks round-trip display
/// crossings) and emits a single compact gesture summary when the window settles.
public struct WindowGestureTracker {
    public struct Frame: Equatable {
        public let x: Double
        public let y: Double
        public let width: Double
        public let height: Double
        public let displayID: UInt32?

        public init(x: Double, y: Double, width: Double, height: Double, displayID: UInt32?) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
            self.displayID = displayID
        }
    }

    private var activeWindowKey: String?
    private var firstEpochMS: Int64?
    private var firstFrame: Frame?
    private var lastEpochMS: Int64 = 0
    private var lastFrame: Frame?
    private var sampleCount = 0
    private var sawMove = false
    private var sawResize = false
    private var everCrossedDisplay = false
    private var pathLen: Double = 0
    private var resizePathLen: Double = 0
    private var timedMovePathLen: Double = 0
    private var timedMoveDurationMS: Int64 = 0
    private var timedResizePathLen: Double = 0
    private var timedResizeDurationMS: Int64 = 0
    private var peakMoveSpeed: Double = 0
    private var peakResizeSpeed: Double = 0
    private var moveReversals = 0
    private var resizeReversals = 0
    private var prevMoveVec: (Double, Double)?
    private var prevResizeVec: (Double, Double)?

    public init() {}

    public var isActive: Bool { firstFrame != nil }

    /// Record a geometry observation during a drag/resize. Pass `baseline` (the window's frame before
    /// the gesture started) so even a single-notification snap captures start -> end delta cleanly.
    public mutating func record(
        windowKey: String,
        epochMS: Int64,
        frame: Frame,
        baseline: Frame?,
        isResize: Bool
    ) {
        if activeWindowKey != nil && activeWindowKey != windowKey {
            reset()
        }
        activeWindowKey = windowKey
        if isResize { sawResize = true } else { sawMove = true }

        if firstFrame == nil {
            if let base = baseline,
               (abs(frame.x - base.x) >= 1 || abs(frame.y - base.y) >= 1 ||
                abs(frame.width - base.width) >= 1 || abs(frame.height - base.height) >= 1) {
                firstEpochMS = epochMS
                firstFrame = base
                lastEpochMS = epochMS
                lastFrame = base
                sampleCount = 1
                accumulate(epochMS: epochMS, frame: frame)
            } else {
                firstEpochMS = epochMS
                firstFrame = frame
                lastEpochMS = epochMS
                lastFrame = frame
                sampleCount = 1
            }
            return
        }
        accumulate(epochMS: epochMS, frame: frame)
    }

    private mutating func accumulate(epochMS: Int64, frame: Frame) {
        guard let prev = lastFrame else { return }
        let sdx = frame.x - prev.x
        let sdy = frame.y - prev.y
        let sdw = frame.width - prev.width
        let sdh = frame.height - prev.height
        let moved = abs(sdx) >= 1 || abs(sdy) >= 1
        let resized = abs(sdw) >= 1 || abs(sdh) >= 1
        guard moved || resized else { return }

        sampleCount += 1
        let segMove = hypot(sdx, sdy)
        let segResize = hypot(sdw, sdh)
        pathLen += segMove
        resizePathLen += segResize

        if let prevD = prev.displayID, let currD = frame.displayID, prevD != currD {
            everCrossedDisplay = true
        }
        if segMove >= 3 {
            if let p = prevMoveVec, (p.0 * sdx + p.1 * sdy) < 0 {
                moveReversals += 1
            }
            prevMoveVec = (sdx, sdy)
        }
        if segResize >= 3 {
            if let p = prevResizeVec, (p.0 * sdw + p.1 * sdh) < 0 {
                resizeReversals += 1
            }
            prevResizeVec = (sdw, sdh)
        }
        let dtMS = epochMS - lastEpochMS
        if dtMS >= 10 {
            let dtS = Double(dtMS) / 1000.0
            if segMove > 0 {
                timedMovePathLen += segMove
                timedMoveDurationMS += dtMS
                let spd = segMove / dtS
                if spd > peakMoveSpeed { peakMoveSpeed = spd }
            }
            if segResize > 0 {
                timedResizePathLen += segResize
                timedResizeDurationMS += dtMS
                let spd = segResize / dtS
                if spd > peakResizeSpeed { peakResizeSpeed = spd }
            }
        }
        lastEpochMS = epochMS
        lastFrame = frame
    }

    public mutating func reset() {
        activeWindowKey = nil
        firstEpochMS = nil
        firstFrame = nil
        lastEpochMS = 0
        lastFrame = nil
        sampleCount = 0
        sawMove = false
        sawResize = false
        everCrossedDisplay = false
        pathLen = 0
        resizePathLen = 0
        timedMovePathLen = 0
        timedMoveDurationMS = 0
        timedResizePathLen = 0
        timedResizeDurationMS = 0
        peakMoveSpeed = 0
        peakResizeSpeed = 0
        moveReversals = 0
        resizeReversals = 0
        prevMoveVec = nil
        prevResizeVec = nil
    }

    /// Finalize the active window gesture into a compact telemetry dictionary (or `nil` if < 4pt movement/resize).
    public mutating func finish() -> [String: Any]? {
        defer { reset() }
        guard let startMS = firstEpochMS, let first = firstFrame, let last = lastFrame, sampleCount >= 2 else {
            return nil
        }
        let dx = last.x - first.x
        let dy = last.y - first.y
        let dw = last.width - first.width
        let dh = last.height - first.height
        let netDist = hypot(dx, dy)
        let netResize = hypot(dw, dh)

        // Ignore sub-4pt noise (e.g. window chrome rounding on focus/toolbar toggle).
        guard max(pathLen, resizePathLen, netDist, netResize) >= 4.0 else { return nil }

        let didMove = pathLen >= 4.0 || netDist >= 4.0
        let didResize = resizePathLen >= 4.0 || netResize >= 4.0
        let gesture: String
        if didMove && didResize {
            gesture = "move_resize"
        } else if didResize || (sawResize && !didMove) {
            gesture = "resize"
        } else {
            gesture = "move"
        }

        let durationMS = max(0, lastEpochMS - startMS)
        let motionKind = (sampleCount >= 3 && durationMS >= 80) ? "drag" : "snap"

        var out: [String: Any] = [
            "gesture": gesture,
            "motion_kind": motionKind,
            "started_epoch_ms": startMS,
            "ended_epoch_ms": lastEpochMS,
            "duration_ms": durationMS,
            "sample_count": sampleCount,
            "reversals": moveReversals + resizeReversals,
            "start_x": Int(first.x.rounded()),
            "start_y": Int(first.y.rounded()),
            "end_x": Int(last.x.rounded()),
            "end_y": Int(last.y.rounded()),
            "start_w": Int(first.width.rounded()),
            "start_h": Int(first.height.rounded()),
            "end_w": Int(last.width.rounded()),
            "end_h": Int(last.height.rounded()),
            "dx": Int(dx.rounded()),
            "dy": Int(dy.rounded()),
            "dw": Int(dw.rounded()),
            "dh": Int(dh.rounded()),
            "coord_units": "pt",
        ]
        if didMove {
            out["net_distance_px"] = Int(netDist.rounded())
            out["path_length_px"] = Int(pathLen.rounded())
            if pathLen >= 1.0 {
                out["straightness"] = SystemTelemetry.decimal(min(1.0, netDist / pathLen), places: 2)
            }
            if timedMoveDurationMS > 0 && timedMovePathLen > 0 {
                out["avg_speed_px_per_s"] = Int((timedMovePathLen / (Double(timedMoveDurationMS) / 1000.0)).rounded())
            }
            if peakMoveSpeed > 0 {
                out["peak_speed_px_per_s"] = Int(peakMoveSpeed.rounded())
            }
        }
        if didResize {
            let startArea = max(1.0, first.width * first.height)
            let endArea = max(0.0, last.width * last.height)
            out["area_delta_pct"] = SystemTelemetry.decimal(((endArea - startArea) / startArea) * 100.0, places: 1)
            if timedResizeDurationMS > 0 && timedResizePathLen > 0 {
                out["avg_resize_px_per_s"] = Int((timedResizePathLen / (Double(timedResizeDurationMS) / 1000.0)).rounded())
            }
            if peakResizeSpeed > 0 {
                out["peak_resize_px_per_s"] = Int(peakResizeSpeed.rounded())
            }
        }
        if let startDisp = first.displayID {
            out["start_display_id"] = startDisp
        }
        if let endDisp = last.displayID {
            out["end_display_id"] = endDisp
        }
        if first.displayID != nil || last.displayID != nil {
            out["crossed_display"] = everCrossedDisplay || (first.displayID != nil && last.displayID != nil && first.displayID != last.displayID)
        }
        return out
    }
}
