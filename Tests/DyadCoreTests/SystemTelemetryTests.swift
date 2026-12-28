import AudioDeviceBridge
import CoreAudio
import CoreMediaIO
import CSQLite
import Darwin
import ObjectiveC.runtime
import XCTest
@testable import DyadCore

final class SystemTelemetryTests: XCTestCase {
    // MARK: - Quantization, Decimals & Window Size Classification

    func testQuantizationDecimalAndWindowSizeClassification() {
        XCTAssertEqual(SystemTelemetry.quantize(10.74, step: 0.1), 10.7)
        XCTAssertEqual(SystemTelemetry.quantizePixels(1438, step: 40), 1440)
        XCTAssertEqual(SystemTelemetry.quantizePixels(1421, step: 40), 1440)

        // Exact decimal serialization eliminates IEEE-754 binary64 float noise (`4.0999999999999996`)
        let encoded = TelemetryJSON.encode([
            "load_1m": SystemTelemetry.quantizeDecimal(4.1, step: 0.1, places: 1),
            "percent": SystemTelemetry.quantizeDecimal(68.8, step: 0.1, places: 1),
        ])
        XCTAssertEqual(encoded, #"{"load_1m":4.1,"percent":68.8}"#)
        XCTAssertEqual(SystemTelemetry.decimal(Double.greatestFiniteMagnitude, places: 2), NSDecimalNumber.zero)
        XCTAssertEqual(SystemTelemetry.decimal(.nan, places: 2), NSDecimalNumber.zero)
        XCTAssertEqual(SystemTelemetry.decimal(-0.0, places: 2), NSDecimalNumber.zero)

        let fs = SystemTelemetry.classifyWindowSize(
            windowWidth: 1800, windowHeight: 1169, displayWidth: 1800, displayHeight: 1169, axFullScreen: true
        )
        XCTAssertTrue(fs.fullscreen)
        XCTAssertEqual(fs.bucket, "fullscreen")
        XCTAssertEqual(fs.widthPx, 1800)
        XCTAssertEqual(fs.heightPx, 1160)

        // Maximized window on 1440p monitor (25pt menu bar => 1415/1440 = 98.3%) with axFullScreen == false
        let max1440 = SystemTelemetry.classifyWindowSize(
            windowWidth: 3440, windowHeight: 1415, displayWidth: 3440, displayHeight: 1440, axFullScreen: false
        )
        XCTAssertFalse(max1440.fullscreen)
        XCTAssertEqual(max1440.bucket, "maximized")

        // Fallback when axFullScreen == nil requires >= 99.5% height AND owning-display intersection
        let nilMax1440 = SystemTelemetry.classifyWindowSize(
            windowWidth: 3440, windowHeight: 1415, displayWidth: 3440, displayHeight: 1440, axFullScreen: nil
        )
        XCTAssertFalse(nilMax1440.fullscreen)
        XCTAssertEqual(nilMax1440.bucket, "maximized")

        // Display-sized window pushed half offscreen must NOT be misclassified as fullscreen
        let offscreen = SystemTelemetry.classifyWindowSize(
            windowWidth: 3440, windowHeight: 1440, displayWidth: 3440, displayHeight: 1440, axFullScreen: nil,
            windowX: 1720, windowY: 0, displayX: 0, displayY: 0
        )
        XCTAssertFalse(offscreen.fullscreen)
        XCTAssertEqual(offscreen.bucket, "maximized")

        let nilFull1440 = SystemTelemetry.classifyWindowSize(
            windowWidth: 3440, windowHeight: 1440, displayWidth: 3440, displayHeight: 1440, axFullScreen: nil,
            windowX: 0, windowY: 0, displayX: 0, displayY: 0
        )
        XCTAssertTrue(nilFull1440.fullscreen)
        XCTAssertEqual(nilFull1440.bucket, "fullscreen")
    }

    // MARK: - Mach Port Leak Regression Test

    func testMachHostTelemetryZeroPortLeak() {
        let probeHost = mach_host_self()
        var refsBefore: mach_port_urefs_t = 0
        XCTAssertEqual(mach_port_get_refs(mach_task_self_, probeHost, MACH_PORT_RIGHT_SEND, &refsBefore), KERN_SUCCESS)
        mach_port_deallocate(mach_task_self_, probeHost)

        for _ in 0..<50 {
            XCTAssertNotNil(SystemTelemetry.readHostCPUTicks())
            XCTAssertNotNil(SystemTelemetry.readHostMemoryBytes())
        }

        let probeAfter = mach_host_self()
        var refsAfter: mach_port_urefs_t = 0
        XCTAssertEqual(mach_port_get_refs(mach_task_self_, probeAfter, MACH_PORT_RIGHT_SEND, &refsAfter), KERN_SUCCESS)
        mach_port_deallocate(mach_task_self_, probeAfter)

        // Fails immediately if mach_host_self() leaks even 1 send-right user reference.
        XCTAssertEqual(refsAfter, refsBefore)
    }

    // MARK: - CPU Wraparound & NET_RT_IFLIST2 Routing Parser + Per-Interface Deltas

    func testCPUDeltasWraparoundAndSpuriousRegression() {
        let cpu = SystemTelemetry.cpuUsageDelta(
            prev: (user: 1000, system: 500, idle: 8500, nice: 0),
            curr: (user: 1200, system: 600, idle: 9200, nice: 0)
        )
        XCTAssertEqual(cpu?.totalPct, 30)
        XCTAssertEqual(cpu?.userPct, 20)
        XCTAssertEqual(cpu?.systemPct, 10)

        // True 32-bit wraparound near UInt32.max (~31-35 days uptime)
        let wrapped = SystemTelemetry.cpuUsageDelta(
            prev: (user: 1000, system: 500, idle: UInt64(UInt32.max) - 300, nice: 0),
            curr: (user: 1200, system: 600, idle: 399, nice: 0)
        )
        XCTAssertEqual(wrapped?.totalPct, 30)
        XCTAssertEqual(wrapped?.userPct, 20)
        XCTAssertEqual(wrapped?.systemPct, 10)

        // Spurious counter regression returns nil safely
        XCTAssertNil(SystemTelemetry.cpuUsageDelta(
            prev: (user: 200, system: 100, idle: 500, nice: 0),
            curr: (user: 100, system: 100, idle: 500, nice: 0)
        ))
    }

    private func makeRoutingRecord(type: Int32, length: Int) -> Data {
        var d = Data(count: length)
        var len16 = UInt16(length)
        withUnsafeBytes(of: &len16) { d.replaceSubrange(0..<2, with: $0) }
        d[2] = UInt8(RTM_VERSION)
        d[3] = UInt8(type)
        return d
    }

    private func makeIfInfo2Record(name: String, flags: Int32, rx: UInt64, tx: UInt64, shortSDL: Bool = false) -> Data {
        let hdr2Size = MemoryLayout<if_msghdr2>.size
        let nameBytes = Array(name.utf8)
        let sdlDataOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) ?? 8
        let sdlFamilyOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_family) ?? 1
        let sdlNlenOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_nlen) ?? 5
        // shortSDL simulates a 12-byte sockaddr_dl (< 20-byte struct size) with no link-layer address
        let sdlLen = shortSDL ? max(12, ((sdlDataOffset + nameBytes.count + 3) / 4) * 4) : 20
        let msgLen = hdr2Size + sdlLen
        var d = Data(count: msgLen)
        var msg = if_msghdr2()
        msg.ifm_msglen = UInt16(msgLen)
        msg.ifm_version = UInt8(RTM_VERSION)
        msg.ifm_type = UInt8(RTM_IFINFO2)
        msg.ifm_flags = flags
        msg.ifm_data.ifi_ibytes = rx
        msg.ifm_data.ifi_obytes = tx
        withUnsafeBytes(of: &msg) { d.replaceSubrange(0..<hdr2Size, with: $0) }
        d[hdr2Size] = UInt8(sdlLen)
        d[hdr2Size + sdlFamilyOffset] = UInt8(AF_LINK)
        d[hdr2Size + sdlNlenOffset] = UInt8(nameBytes.count)
        d.replaceSubrange((hdr2Size + sdlDataOffset)..<(hdr2Size + sdlDataOffset + nameBytes.count), with: nameBytes)
        return d
    }

    func testNETRTIFList2InterleavedParserShortSDLAndLiveCounters() throws {
        let upFlags = IFF_UP | IFF_RUNNING
        var buf = Data()
        // 1. lo0 loopback (must be skipped)
        buf.append(makeIfInfo2Record(name: "lo0", flags: upFlags | IFF_LOOPBACK, rx: 999, tx: 999))
        // 2. Interleaved 60-byte RTM_NEWADDR & 24-byte RTM_NEWMADDR2 (caught v1.19.2 regression!)
        buf.append(makeRoutingRecord(type: RTM_NEWADDR, length: 60))
        buf.append(makeRoutingRecord(type: RTM_NEWMADDR2, length: 24))
        // 3. utun4 tunnel (must be excluded to avoid VPN double-counting)
        buf.append(makeIfInfo2Record(name: "utun4", flags: upFlags, rx: 5_000_000, tx: 5_000_000))
        // 4. bridge0 (excluded unless primary)
        buf.append(makeIfInfo2Record(name: "bridge0", flags: upFlags, rx: 777_000, tx: 888_000))
        // 5. Final record: en0 with >4 GiB 64-bit counters AND a short 12-byte sockaddr_dl at buffer end!
        buf.append(makeIfInfo2Record(name: "en0", flags: upFlags, rx: 14_500_000_000, tx: 8_300_000_000, shortSDL: true))

        let parsed = try XCTUnwrap(SystemTelemetry.parseNetworkInterfaceCounters(routingBuffer: buf))
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed["en0"]?.rx, 14_500_000_000)
        XCTAssertEqual(parsed["en0"]?.tx, 8_300_000_000)
        XCTAssertNil(parsed["lo0"])
        XCTAssertNil(parsed["utun4"])
        XCTAssertNil(parsed["bridge0"])

        // When bridge0 IS primary, count bridge0 (not en0) so bridge + physical member never double-count
        let withBridge = try XCTUnwrap(SystemTelemetry.parseNetworkInterfaceCounters(routingBuffer: buf, includeBridgeInterface: "bridge0"))
        XCTAssertEqual(withBridge.count, 1)
        XCTAssertEqual(withBridge["bridge0"]?.rx, 777_000)
        XCTAssertNil(withBridge["en0"])

        // Truncated/malformed buffer MUST return nil (never partial sums)
        XCTAssertNil(SystemTelemetry.parseNetworkInterfaceCounters(routingBuffer: buf.dropLast(5)))

        // Live macOS sysctl smoke check: must parse cleanly and find active interface(s)
        let live = try XCTUnwrap(SystemTelemetry.readLiveNetworkInterfaceCounters())
        XCTAssertFalse(live.isEmpty)
    }

    func testPerInterfaceNetworkDeltaHandlesJoinAndLeaveWithoutSpikes() throws {
        let t0: [String: (rx: UInt64, tx: UInt64)] = [
            "en0": (rx: 10_000_000, tx: 2_000_000),
        ]
        // Ethernet en5 plugs in with 20 GiB prior history while en0 transfers 600 KB rx / 120 KB tx
        let t1: [String: (rx: UInt64, tx: UInt64)] = [
            "en0": (rx: 10_000_000 + 600 * 1024, tx: 2_000_000 + 120 * 1024),
            "en5": (rx: 20_000_000_000, tx: 5_000_000_000),
        ]
        let deltaJoin = try XCTUnwrap(SystemTelemetry.perInterfaceNetworkDelta(prev: t0, curr: t1, elapsedSeconds: 60.0))
        XCTAssertEqual(deltaJoin.rxKB, 600)
        XCTAssertEqual(deltaJoin.txKB, 120)
        XCTAssertEqual(deltaJoin.rxBytesPerSec, 10240)

        // Ethernet en5 unplugs while en0 transfers another 300 KB rx / 60 KB tx (no traffic discarded!)
        let t2: [String: (rx: UInt64, tx: UInt64)] = [
            "en0": (rx: 10_000_000 + 900 * 1024, tx: 2_000_000 + 180 * 1024),
        ]
        let deltaLeave = try XCTUnwrap(SystemTelemetry.perInterfaceNetworkDelta(prev: t1, curr: t2, elapsedSeconds: 60.0))
        XCTAssertEqual(deltaLeave.rxKB, 300)
        XCTAssertEqual(deltaLeave.txKB, 60)
    }

    // MARK: - Focus / DND (Real macOS DoNotDisturbServer Keys + Invalidations)

    func testFocusModeOSFormatExpiryInvalidationsAndErrorOmission() throws {
        // 787104000s since 2001-01-01 = 2025-12-11T00:00:00Z -> Unix 1765411200000ms
        let nowMS: Int64 = 1_765_415_000_000
        let assertionsJSON = """
        {
          "data": [{
            "storeAssertionInvalidationRecords": [
              {
                "invalidationDateTimestamp": 787103500.0,
                "assertion": { "assertionUUID": "uuid-explicit-inv" }
              },
              {
                "invalidationDateTimestamp": 787199999.0,
                "assertion": { "assertionUUID": "uuid-same-instant-handoff" }
              },
              {
                "invalidationDateTimestamp": 787104000.0
              }
            ],
            "storeAssertionRecords": [
              {
                "assertionUUID": "uuid-future-start",
                "assertionStartDateTimestamp": 787199999.0,
                "assertionDetails": {
                  "assertionDetailsModeIdentifier": "com.apple.focus.future"
                }
              },
              {
                "assertionUUID": "uuid-expired-os-key",
                "assertionStartDateTimestamp": 787104000.0,
                "assertionDetails": {
                  "assertionDetailsModeIdentifier": "com.apple.focus.expired",
                  "assertionDetailsLifetime": {
                    "assertionDetailsDateIntervalLifetimeStartDateTimestamp": 787100000.0,
                    "assertionDetailsDateIntervalLifetimeEndDateTimestamp": 787104100.0
                  }
                }
              },
              {
                "assertionUUID": "uuid-explicit-inv",
                "assertionStartDateTimestamp": 787104500.0,
                "assertionDetails": {
                  "assertionDetailsModeIdentifier": "com.apple.focus.invalidated"
                }
              },
              {
                "assertionUUID": "uuid-older-than-store-inv",
                "assertionStartDateTimestamp": 787103999.0,
                "assertionDetails": {
                  "assertionDetailsModeIdentifier": "com.apple.focus.old"
                }
              },
              {
                "assertionUUID": "uuid-same-instant-handoff",
                "assertionStartDateTimestamp": 787104000.0,
                "assertionDetails": {
                  "assertionDetailsModeIdentifier": "com.apple.focus.work"
                }
              },
              {
                "assertionUUID": "uuid-tie-break",
                "assertionStartDateTimestamp": 787104000.0,
                "assertionDetails": {
                  "assertionDetailsModeIdentifier": "com.apple.donotdisturb.mode.default"
                }
              }
            ]
          }]
        }
        """
        let configsJSON = """
        {
          "data": [{
            "modeConfigurations": {
              "com.apple.focus.work": {
                "mode": { "name": "Deep Work", "modeIdentifier": "com.apple.focus.work" }
              }
            }
          }]
        }
        """
        let parsed = SystemTelemetry.parseFocusMode(
            assertionsData: Data(assertionsJSON.utf8),
            modeConfigsData: Data(configsJSON.utf8),
            nowEpochMS: nowMS
        )
        XCTAssertEqual(parsed["status"] as? String, "ok")
        XCTAssertEqual(parsed["dnd_active"] as? Bool, true)
        // Expired OS-format assertion, UUID-invalidated, and strictly-older assertion are all excluded;
        // both same-instant handoff assertions survive and deterministically tie-break by modeID.
        XCTAssertEqual(parsed["active_assertion_count"] as? Int, 2)
        XCTAssertEqual(parsed["mode_id"] as? String, "com.apple.donotdisturb.mode.default")
        XCTAssertEqual(parsed["since_epoch_ms"] as? Int64, 1_765_411_200_000)

        // Parse error MUST omit `dnd_active` (never manufacture false off state)
        let bad = SystemTelemetry.parseFocusMode(assertionsData: Data("not-json".utf8), modeConfigsData: nil, nowEpochMS: nowMS)
        XCTAssertEqual(bad["status"] as? String, "parse_error")
        XCTAssertNil(bad["dnd_active"])
    }

    // MARK: - Idle Health Scheduler (30-Second Refresh Storm Regression Test)

    func testIdleHealthSchedulerSurvives30SecondRefreshStorms() {
        var scheduler = IdleHealthScheduler()
        XCTAssertTrue(scheduler.setAllowed(true))
        // Repeated setAllowed(true) from 30s WindowTracker.refresh() MUST NOT reset or report a transition!
        XCTAssertFalse(scheduler.setAllowed(true))

        var firedMinutes: [Int] = []
        for minute in 0...11 {
            let t = Double(minute * 60)
            // Simulate two 30s WindowTracker.refresh() -> setAllowed(true) calls every minute
            XCTAssertFalse(scheduler.setAllowed(true))
            XCTAssertFalse(scheduler.setAllowed(true))
            let decision = scheduler.shouldSample(nowMonotonicS: t, isIdle: true)
            if decision.shouldRun {
                firedMinutes.append(minute)
                XCTAssertEqual(decision.nominalIntervalS, 300)
            }
        }
        // Must fire at 0, 5, 10 — never starved by 30s refresh calls!
        XCTAssertEqual(firedMinutes, [0, 5, 10])

        // Actual pause -> resume transition DOES reset cleanly
        XCTAssertTrue(scheduler.setAllowed(false))
        XCTAssertFalse(scheduler.shouldSample(nowMonotonicS: 720, isIdle: false).shouldRun)
        XCTAssertTrue(scheduler.setAllowed(true))
        let resumed = scheduler.shouldSample(nowMonotonicS: 725, isIdle: false)
        XCTAssertTrue(resumed.shouldRun)
        XCTAssertEqual(resumed.nominalIntervalS, 60)
    }

    // MARK: - Helper Pipe Float Round-Trip & Zero-Net Volume Swipe

    func testHelperPipeDecimalRoundTripAndZeroNetVolumeSwipe() throws {
        var tracker = VolumeGestureTracker()
        tracker.setBaseline(40.0)
        // Up to 65%, then back down to 40% (zero net delta oscillate swipe) + a 3ms sub-threshold sample
        tracker.record(epochMS: 1_000, volumePct: 45.0)
        tracker.record(epochMS: 1_003, volumePct: 50.0) // 3 ms < 5 ms cutoff!
        tracker.record(epochMS: 1_100, volumePct: 65.0)
        tracker.record(epochMS: 1_250, volumePct: 40.0)

        let rawGesture = try XCTUnwrap(tracker.finish())
        XCTAssertEqual(rawGesture["gesture_kind"] as? String, "swipe")
        XCTAssertEqual(rawGesture["direction"] as? String, "oscillate")
        let avgS = try XCTUnwrap((rawGesture["avg_speed_pct_per_s"] as? NSNumber)?.doubleValue)
        let peakS = try XCTUnwrap((rawGesture["peak_speed_pct_per_s"] as? NSNumber)?.doubleValue)
        // Even with a 3 ms sub-threshold sample, avg_speed MUST NEVER exceed peak_speed!
        XCTAssertLessThanOrEqual(avgS, peakS)

        // Simulate --metadata-helper stdout -> parent JSONSerialization.jsonObject round-trip with tricky floats
        let helperPayload: [String: Any] = [
            "_event": "audio",
            "audio": [
                "volume_pct": 14,
                "volume_controls": [
                    "virtual_main": SystemTelemetry.decimal(0.14, places: 2),
                    "channel_1": SystemTelemetry.decimal(0.57, places: 2),
                    "channel_2": SystemTelemetry.decimal(0.06, places: 2),
                ],
            ],
            "volume_gesture": [
                "start_pct": SystemTelemetry.decimal(71.3, places: 1),
                "end_pct": SystemTelemetry.decimal(71.3, places: 1),
                "avg_speed_pct_per_s": SystemTelemetry.decimal(150.7, places: 1),
            ],
            "sample_started_ms": Int64(2_000),
            "observed_continuous_ns": Int64(12345),
        ]
        let wireJSON = try XCTUnwrap(TelemetryJSON.encode(helperPayload))
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(wireJSON.utf8)) as? [String: Any])
        let normalized = SystemTelemetry.normalizeHelperAudioEvent(decoded)

        let reEncodedAudio = try XCTUnwrap(TelemetryJSON.encode(normalized.audioSample))
        XCTAssertTrue(reEncodedAudio.contains(#""virtual_main":0.14"#), reEncodedAudio)
        XCTAssertTrue(reEncodedAudio.contains(#""channel_1":0.57"#), reEncodedAudio)
        XCTAssertTrue(reEncodedAudio.contains(#""channel_2":0.06"#), reEncodedAudio)
        XCTAssertFalse(reEncodedAudio.contains("0.14000000000000001"), reEncodedAudio)

        let reEncodedGesture = try XCTUnwrap(TelemetryJSON.encode(try XCTUnwrap(normalized.volumeGesture)))
        XCTAssertTrue(reEncodedGesture.contains(#""start_pct":71.3"#), reEncodedGesture)
        XCTAssertTrue(reEncodedGesture.contains(#""avg_speed_pct_per_s":150.7"#), reEncodedGesture)
        XCTAssertFalse(reEncodedGesture.contains("71.299999999999997"), reEncodedGesture)

        // Reset with nil baseline MUST clear previous baselinePct (no cross-device bleed)
        tracker.reset()
        tracker.record(epochMS: 9_000, volumePct: 20.0)
        XCTAssertNil(tracker.finish())
    }

    // MARK: - Window Gestures (Sub-10ms Speed Invariant, Long Drag, Round-Trip Display Cross)

    func testWindowGestureSubThresholdLongDragAndRoundTripDisplayCrossing() throws {
        var tracker = WindowGestureTracker()
        let start = WindowGestureTracker.Frame(x: 100, y: 100, width: 1200, height: 800, displayID: 1)
        let fast4ms = WindowGestureTracker.Frame(x: 300, y: 100, width: 1200, height: 800, displayID: 1)
        let otherDisp = WindowGestureTracker.Frame(x: 2000, y: 100, width: 1400, height: 900, displayID: 5)
        let backHome = WindowGestureTracker.Frame(x: 500, y: 100, width: 1400, height: 900, displayID: 1)

        // Baseline + 4ms sub-threshold sample + two timed segments crossing 1 -> 5 -> 1
        tracker.record(windowKey: "42:1", epochMS: 10_000, frame: start, baseline: nil, isResize: false)
        tracker.record(windowKey: "42:1", epochMS: 10_004, frame: fast4ms, baseline: nil, isResize: false)
        tracker.record(windowKey: "42:1", epochMS: 10_204, frame: otherDisp, baseline: nil, isResize: true)
        tracker.record(windowKey: "42:1", epochMS: 10_404, frame: backHome, baseline: nil, isResize: false)

        let summary = try XCTUnwrap(tracker.finish())
        XCTAssertEqual(summary["gesture"] as? String, "move_resize")
        XCTAssertEqual(summary["motion_kind"] as? String, "drag")
        XCTAssertEqual(summary["start_display_id"] as? UInt32, 1)
        XCTAssertEqual(summary["end_display_id"] as? UInt32, 1)
        // Round-trip 1 -> 5 -> 1 MUST still report crossed_display == true!
        XCTAssertEqual(summary["crossed_display"] as? Bool, true)
        XCTAssertEqual(summary["reversals"] as? Int, 1)
        let avgMove = try XCTUnwrap(summary["avg_speed_px_per_s"] as? Int)
        let peakMove = try XCTUnwrap(summary["peak_speed_px_per_s"] as? Int)
        XCTAssertLessThanOrEqual(avgMove, peakMove)

        // Long 700-sample drag (> old 512 cap) preserves full travel without truncation
        for i in 0..<700 {
            let f = WindowGestureTracker.Frame(x: Double(i * 2), y: 100, width: 800, height: 600, displayID: 1)
            tracker.record(windowKey: "42:2", epochMS: Int64(20_000 + i * 20), frame: f, baseline: nil, isResize: false)
        }
        let longSummary = try XCTUnwrap(tracker.finish())
        XCTAssertEqual(longSummary["sample_count"] as? Int, 700)
        XCTAssertEqual(longSummary["net_distance_px"] as? Int, 1398)
        XCTAssertEqual(longSummary["path_length_px"] as? Int, 1398)
    }

    // MARK: - Memory Pressure, Thermal, Clipboard, Timezone & C Bridge ABI / Listeners

    func testMemoryPressureThermalClipboardTimezoneAndContextRoundTrip() throws {
        XCTAssertEqual(SystemTelemetry.memoryPressureLabel(level: 1), "normal")
        XCTAssertEqual(SystemTelemetry.memoryPressureLabel(level: 2), "warn")
        XCTAssertEqual(SystemTelemetry.memoryPressureLabel(level: 4), "critical")
        XCTAssertEqual(SystemTelemetry.thermalStateLabel(rawValue: 0), "nominal")
        XCTAssertEqual(SystemTelemetry.thermalStateLabel(rawValue: 2), "serious")
        XCTAssertEqual(SystemTelemetry.thermalStateLabel(rawValue: 3), "critical")
        XCTAssertEqual(SystemTelemetry.classifyClipboardTypes(["public.file-url", "public.utf8-plain-text"]), "file")
        XCTAssertEqual(SystemTelemetry.classifyClipboardTypes(["public.png"]), "image")
        XCTAssertEqual(SystemTelemetry.classifyClipboardTypes(["public.url", "public.utf8-plain-text"]), "url")
        XCTAssertEqual(SystemTelemetry.classifyClipboardTypes(["public.utf8-plain-text"]), "text")
        XCTAssertEqual(SystemTelemetry.classifyClipboardTypes([]), "empty")

        let tz = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let fields = SystemTelemetry.timezoneFields(timeZone: tz, epochMS: 1_796_978_220_000)
        XCTAssertEqual(fields["tz_iana"] as? String, "America/Los_Angeles")
        XCTAssertEqual(fields["tz_offset_s"] as? Int, -28_800)
        XCTAssertEqual(fields["is_dst"] as? Bool, false)
        XCTAssertNil(fields["observed_epoch_ms"])

        var ctx = WindowContext(state: "active", accessibility: "observed")
        ctx.app = "Ghostty"
        ctx.displayID = 1
        ctx.displayBuiltin = true
        ctx.windowFullscreen = false
        ctx.windowSizeBucket = "large"
        ctx.windowWidthPx = 1440
        ctx.windowHeightPx = 920
        let decoded = try JSONDecoder().decode(WindowContext.self, from: Data(try ctx.json().utf8))
        XCTAssertEqual(decoded.windowFullscreen, false)
        XCTAssertEqual(decoded.windowSizeBucket, "large")
        XCTAssertEqual(decoded.windowWidthPx, 1440)
        XCTAssertEqual(decoded.windowHeightPx, 920)
    }

    func testCBridgeStructLayoutOffsetsAndPropertyListenerTokens() {
        // CBBlueLightStatusData MUST match CoreBrightness's 40-byte, 8-byte-aligned C ABI layout & exact field offsets
        XCTAssertEqual(MemoryLayout<CBBlueLightStatusData>.size, 40)
        XCTAssertEqual(MemoryLayout<CBBlueLightStatusData>.alignment, 8)
        XCTAssertEqual(MemoryLayout<CBBlueLightStatusData>.offset(of: \.active), 0)
        XCTAssertEqual(MemoryLayout<CBBlueLightStatusData>.offset(of: \.enabled), 1)
        XCTAssertEqual(MemoryLayout<CBBlueLightStatusData>.offset(of: \.sunSchedulePermitted), 2)
        XCTAssertEqual(MemoryLayout<CBBlueLightStatusData>.offset(of: \.mode), 4)
        XCTAssertEqual(MemoryLayout<CBBlueLightStatusData>.offset(of: \.schedule), 8)
        XCTAssertEqual(MemoryLayout<CBBlueLightStatusData>.offset(of: \.disableFlags), 24)
        XCTAssertEqual(MemoryLayout<CBBlueLightStatusData>.offset(of: \.available), 32)

        // Verify live CoreBrightness method encoding matches when available on this macOS host
        if let handle = dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY | RTLD_LOCAL),
           let cls = NSClassFromString("CBBlueLightClient"),
           let method = class_getInstanceMethod(cls, NSSelectorFromString("getBlueLightStatus:")),
           let encPtr = method_getTypeEncoding(method) {
            _ = handle
            let enc = String(cString: encPtr)
            XCTAssertTrue(enc.contains("^{?=BBBi{?={?=ii}{?=ii}}QB}"), "Unexpected CoreBrightness ABI: \(enc)")
        }

        let q = DispatchQueue(label: "test.bridge.listeners")
        let audioToken = CoreAudioPropertyListenerToken.register(
            onObject: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice,
            scope: kAudioObjectPropertyScopeGlobal,
            element: kAudioObjectPropertyElementMain,
            queue: q,
            handler: {}
        )
        XCTAssertNotNil(audioToken)
        XCTAssertEqual(audioToken?.invalidate(), noErr)
        XCTAssertEqual(audioToken?.invalidate(), noErr)

        // Invalid CoreAudio object returns nil cleanly (failed-add cleanup path)
        XCTAssertNil(CoreAudioPropertyListenerToken.register(
            onObject: AudioObjectID(0xDEAD_BEEF),
            selector: kAudioHardwarePropertyDefaultOutputDevice,
            scope: kAudioObjectPropertyScopeGlobal,
            element: kAudioObjectPropertyElementMain,
            queue: q,
            handler: {}
        ))

        let cmioToken = CMIOPropertyListenerToken.register(
            onObject: CMIOObjectID(kCMIOObjectSystemObject),
            selector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            scope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            element: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain),
            queue: q,
            handler: {}
        )
        XCTAssertNotNil(cmioToken)
        XCTAssertEqual(cmioToken?.invalidate(), noErr)
        XCTAssertEqual(cmioToken?.invalidate(), noErr)

        XCTAssertNil(CMIOPropertyListenerToken.register(
            onObject: CMIOObjectID(0xDEAD_BEEF),
            selector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            scope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            element: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain),
            queue: q,
            handler: {}
        ))
    }

    // MARK: - Pass 2 Storage & Importer Regression Tests

    func testNewMonthlyDatabaseEnablesIncrementalAutoVacuum() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AutoVacuumTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbPath = dir.appendingPathComponent("2026-12.sqlite").path
        let db = try Database(path: dbPath, session: "test-av", device: DeviceIdentity(uuid: "dev-av", name: "mac"))
        db.close()

        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbPath, &raw, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { if let raw { sqlite3_close(raw) } }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(raw, "PRAGMA auto_vacuum", -1, &stmt, nil), SQLITE_OK)
        defer { if let stmt { sqlite3_finalize(stmt) } }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        // 2 == SQLite INCREMENTAL auto_vacuum
        XCTAssertEqual(sqlite3_column_int64(stmt, 0), 2)
    }

    func testBiomeSEGBv2NonZeroCRCMismatchHoldsCursorInsteadOfSkipping() {
        // Build a synthetic SEGB v2 file with 2 entries: entry 0 has valid CRC, entry 1 has a corrupted non-zero CRC.
        func u32LE(_ v: UInt32) -> Data { var le = v.littleEndian; return Data(bytes: &le, count: 4) }
        func dblLE(_ v: Double) -> Data { var bits = v.bitPattern.littleEndian; return Data(bytes: &bits, count: 8) }

        let goodPayload = Data([0x08, 0x01]) // valid minimal proto3 varint field 1 = 1
        var body = Data()
        // Entry 0: valid inline CRC + dataVersion=1
        body.append(u32LE(BiomeScreenTimeArchive.crc32(goodPayload)))
        body.append(u32LE(1))
        body.append(goodPayload)
        let end0 = UInt32(body.count)
        while body.count % 4 != 0 { body.append(0) }
        // Entry 1: corrupted non-zero CRC + non-protobuf garbage (simulates in-place mmap write tear)
        let badPayload = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        body.append(u32LE(BiomeScreenTimeArchive.crc32(goodPayload) ^ 0xDEAD_BEEF))
        body.append(u32LE(1))
        body.append(badPayload)
        let end1 = UInt32(body.count)

        var file = Data()
        file.append(contentsOf: BiomeScreenTimeArchive.segbMagic)
        file.append(u32LE(2))
        file.append(dblLE(818_416_800.0))
        file.append(Data(count: 16))
        file.append(body)
        // Trailers in reverse order (entry 1 then entry 0)
        file.append(u32LE(end1)); file.append(u32LE(1)); file.append(dblLE(818_416_810.0))
        file.append(u32LE(end0)); file.append(u32LE(1)); file.append(dblLE(818_416_800.0))

        let parsed = BiomeScreenTimeArchive.parseSEGB(file, startingCursor: 0)
        XCTAssertEqual(parsed.records.count, 1)
        XCTAssertEqual(parsed.records[0].index, 0)
        // MUST hold cursor at index 1 so entry 1 is retried on the next sync instead of skipped forever!
        XCTAssertEqual(parsed.nextOffset, 1)

        // Headerless raw protobuf starting with a zero-valued fixed64 field (bytes 4-7 == 0 <= 64)
        // MUST still be accepted (never falsely stalled by the inline-header CRC heuristic!).
        let headerlessFixed64 = Data([0x09, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x08, 0x01])
        var f2 = Data()
        f2.append(contentsOf: BiomeScreenTimeArchive.segbMagic)
        f2.append(u32LE(1))
        f2.append(dblLE(818_416_800.0))
        f2.append(Data(count: 16))
        f2.append(headerlessFixed64)
        f2.append(u32LE(UInt32(headerlessFixed64.count))); f2.append(u32LE(1)); f2.append(dblLE(818_416_800.0))
        let parsedHeaderless = BiomeScreenTimeArchive.parseSEGB(f2, startingCursor: 0)
        XCTAssertEqual(parsedHeaderless.records.count, 1)
        XCTAssertEqual(parsedHeaderless.nextOffset, 1)
    }

    func testIMessageArchiveNULSafeTextTailZeroDateAndSourceReplacement() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("IMessageRegTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let srcURL = dir.appendingPathComponent("chat.db")
        let dstURL = dir.appendingPathComponent("imessage.sqlite")
        let device = DeviceIdentity(uuid: "dev-imsg", name: "mac")

        func buildSourceDB(
            messages: [(rowid: Int64, guid: String, date: Int64, text: String)],
            attachments: [(attRowID: Int64, msgRowID: Int64, name: String)] = [],
            at url: URL
        ) throws {
            try? FileManager.default.removeItem(at: url)
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
            defer { if let db { sqlite3_close(db) } }
            let ddl = """
                CREATE TABLE handle(ROWID INTEGER PRIMARY KEY, id TEXT);
                CREATE TABLE chat(ROWID INTEGER PRIMARY KEY, guid TEXT, chat_identifier TEXT, display_name TEXT, style INTEGER);
                CREATE TABLE message(ROWID INTEGER PRIMARY KEY, guid TEXT, date INTEGER, is_from_me INTEGER, service TEXT, handle_id INTEGER, text TEXT, attributedBody BLOB, cache_has_attachments INTEGER, associated_message_type INTEGER, thread_originator_guid TEXT, is_audio_message INTEGER);
                CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER);
                CREATE TABLE attachment(ROWID INTEGER PRIMARY KEY, guid TEXT, filename TEXT, transfer_name TEXT, mime_type TEXT, uti TEXT, total_bytes INTEGER, is_outgoing INTEGER);
                CREATE TABLE message_attachment_join(message_id INTEGER, attachment_id INTEGER);
                INSERT INTO handle(ROWID, id) VALUES (1, '+15551234567');
                INSERT INTO chat(ROWID, guid, chat_identifier, display_name, style) VALUES (1, 'iMessage;-;+15551234567', '+15551234567', '', 45);
                """
            XCTAssertEqual(sqlite3_exec(db, ddl, nil, nil, nil), SQLITE_OK)
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO message(ROWID,guid,date,is_from_me,service,handle_id,text,cache_has_attachments,associated_message_type,is_audio_message) VALUES (?,?,?,0,'iMessage',1,?,0,0,0)", -1, &stmt, nil), SQLITE_OK)
            defer { if let stmt { sqlite3_finalize(stmt) } }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for m in messages {
                sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
                sqlite3_bind_int64(stmt, 1, m.rowid)
                sqlite3_bind_text(stmt, 2, m.guid, -1, transient)
                sqlite3_bind_int64(stmt, 3, m.date)
                let utf8 = Array(m.text.utf8)
                utf8.withUnsafeBytes { buf in
                    sqlite3_bind_text(stmt, 4, buf.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(utf8.count), transient)
                }
                XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
            }
            for a in attachments {
                XCTAssertEqual(sqlite3_exec(db, "INSERT INTO attachment(ROWID,guid,filename,transfer_name,mime_type,uti,total_bytes,is_outgoing) VALUES (\(a.attRowID),'att-\(a.attRowID)','/tmp/\(a.name)','\(a.name)','image/png','public.png',100,0);", nil, nil, nil), SQLITE_OK)
                XCTAssertEqual(sqlite3_exec(db, "INSERT INTO message_attachment_join(message_id,attachment_id) VALUES (\(a.msgRowID),\(a.attRowID));", nil, nil, nil), SQLITE_OK)
            }
        }

        // Apple nanoseconds since 2001-01-01 (~Dec 2026)
        let validDate: Int64 = 787_104_000_000_000_000
        // Row 1 has embedded NUL + attachment; Row 2 is a tail zero-date row; Row 3 is valid AFTER row 2!
        try buildSourceDB(
            messages: [
                (1, "guid-a-1", validDate, "hello\0world"),
                (2, "guid-a-2", 0, "pending"),
                (3, "guid-a-3", validDate + 1_000_000_000, "after-zero"),
            ],
            attachments: [(10, 1, "photo.png")],
            at: srcURL
        )

        let r1 = try IMessageArchive.sync(source: srcURL, destination: dstURL, device: device)
        XCTAssertEqual(r1.status, "imported")
        // Cursor holds at 1 (before tail zero-date row 2), YET valid row 3 behind it WAS imported!
        XCTAssertEqual(r1.lastRowID, 1)

        func readStored(rowid: Int64) -> (guid: String?, text: String?, attCount: Int) {
            var db: OpaquePointer?
            sqlite3_open_v2(dstURL.path, &db, SQLITE_OPEN_READONLY, nil)
            defer { if let db { sqlite3_close(db) } }
            var s: OpaquePointer?
            sqlite3_prepare_v2(db, "SELECT guid, text FROM imessage_messages WHERE source_rowid=?", -1, &s, nil)
            defer { if let s { sqlite3_finalize(s) } }
            sqlite3_bind_int64(s, 1, rowid)
            var g: String?
            var t: String?
            if sqlite3_step(s) == SQLITE_ROW {
                g = sqlite3_column_text(s, 0).map { String(cString: $0) }
                let tPtr = sqlite3_column_text(s, 1)
                let tLen = Int(sqlite3_column_bytes(s, 1))
                t = tPtr.map { String(decoding: UnsafeBufferPointer(start: $0, count: tLen), as: UTF8.self) }
            }
            var aStmt: OpaquePointer?
            sqlite3_prepare_v2(db, "SELECT count(*) FROM imessage_attachments WHERE message_rowid=?", -1, &aStmt, nil)
            defer { if let aStmt { sqlite3_finalize(aStmt) } }
            sqlite3_bind_int64(aStmt, 1, rowid)
            let cnt = sqlite3_step(aStmt) == SQLITE_ROW ? Int(sqlite3_column_int64(aStmt, 0)) : 0
            return (g, t, cnt)
        }
        let stored1 = readStored(rowid: 1)
        XCTAssertEqual(stored1.guid, "guid-a-1")
        XCTAssertEqual(stored1.text, "hello\0world")
        XCTAssertEqual(stored1.attCount, 1)
        XCTAssertEqual(readStored(rowid: 3).text, "after-zero")

        // Replace chat.db with attachment-free message B reusing ROWID 1:
        // Must detect replacement, update BOTH guid & text, AND delete stale attachment from message A!
        try buildSourceDB(messages: [
            (1, "guid-b-1", validDate + 60_000_000_000, "restored text"),
        ], attachments: [], at: srcURL)
        let r2 = try IMessageArchive.sync(source: srcURL, destination: dstURL, device: device)
        XCTAssertEqual(r2.status, "imported")
        let storedReplaced = readStored(rowid: 1)
        XCTAssertEqual(storedReplaced.guid, "guid-b-1")
        XCTAssertEqual(storedReplaced.text, "restored text")
        XCTAssertEqual(storedReplaced.attCount, 0, "Stale attachment from old message A must be removed on source replacement")
    }

    // MARK: - Computer Uptime, Per-Category Idle & 5-Second Input Action Cadence

    func testComputerUptimeFieldsAndLiveBootTime() {
        let fields = SystemTelemetry.uptimeFields(
            bootEpochS: 1_798_000_000.25,
            nowEpochS: 1_798_100_000.75,
            awakeUptimeS: 72_345.6
        )
        XCTAssertEqual(fields["uptime_s"] as? Int, 100_001)
        XCTAssertEqual(fields["awake_uptime_s"] as? Int, 72_346)
        XCTAssertEqual(fields["boot_epoch_ms"] as? Int64, 1_798_000_000_250)

        // Live kernel boottime must be positive and plausible on macOS
        let liveBoot = SystemTelemetry.readBootEpochSeconds()
        XCTAssertNotNil(liveBoot)
        XCTAssertGreaterThan(liveBoot ?? 0, 1_600_000_000)
    }

    func testIdleCategoryFieldsReconcileCGAndTap() {
        let fields = SystemTelemetry.idleCategoryFields(
            cgAnyS: 45.24,
            cgKeyboardS: 120.76,
            cgMouseMoveS: 600.0,
            cgMouseClickS: 615.49,
            cgScrollS: 590.12,
            hidIdleS: 45.3,
            tapIdle: TapCategoryIdleSeconds(
                anyS: 12.04,
                keyboardS: 12.04,
                mouseMoveS: 700.0, // CG is smaller -> CG wins
                mouseClickS: nil,
                scrollS: 40.56
            )
        )
        XCTAssertEqual((fields["any_s"] as? NSDecimalNumber)?.stringValue, "12")
        XCTAssertEqual((fields["keyboard_s"] as? NSDecimalNumber)?.stringValue, "12")
        XCTAssertEqual((fields["mouse_move_s"] as? NSDecimalNumber)?.stringValue, "600")
        XCTAssertEqual((fields["mouse_click_s"] as? NSDecimalNumber)?.stringValue, "615.5")
        XCTAssertEqual((fields["scroll_s"] as? NSDecimalNumber)?.stringValue, "40.6")
        XCTAssertEqual((fields["hid_s"] as? NSDecimalNumber)?.stringValue, "45.3")

        // Non-finite or negative values are dropped cleanly
        let partial = SystemTelemetry.idleCategoryFields(
            cgAnyS: .nan,
            cgKeyboardS: -1.0,
            cgMouseMoveS: .infinity,
            cgMouseClickS: 3.44,
            cgScrollS: 0.0,
            hidIdleS: .nan
        )
        XCTAssertNil(partial["any_s"])
        XCTAssertNil(partial["keyboard_s"])
        XCTAssertNil(partial["mouse_move_s"])
        XCTAssertNil(partial["hid_s"])
        XCTAssertEqual((partial["mouse_click_s"] as? NSDecimalNumber)?.stringValue, "3.4")
        XCTAssertEqual((partial["scroll_s"] as? NSDecimalNumber)?.stringValue, "0")
    }

    func testFiveSecondInputTrackerBucketAndRollingWindow() {
        var tracker = InputFiveSecondTracker()
        let t0: Int64 = 100_000_000_000 // 100 s

        // Idle initially -> no emission
        XCTAssertNil(tracker.flushBucket(nowNS: t0))

        // Record keyboard + mouse events inside a 5s window
        tracker.record(.keyDown, continuousNS: t0 + 1_000_000_000)
        tracker.record(.keyUp, continuousNS: t0 + 1_100_000_000)
        tracker.record(.keyModifier, continuousNS: t0 + 2_000_000_000)
        tracker.record(.mouseMove, continuousNS: t0 + 3_000_000_000)
        tracker.record(.mouseClick, continuousNS: t0 + 3_500_000_000)
        tracker.record(.mouseScroll, continuousNS: t0 + 4_000_000_000)

        // Rolling 5s snapshot at t0 + 5s includes all 6 events
        let snap1 = tracker.rollingSnapshot(nowNS: t0 + 5_000_000_000)
        XCTAssertEqual(snap1.kbActions, 3)
        XCTAssertEqual(snap1.kbKeyDowns, 1)
        XCTAssertEqual(snap1.kbKeyUps, 1)
        XCTAssertEqual(snap1.kbModifiers, 1)
        XCTAssertEqual(snap1.mouseActions, 3)
        XCTAssertEqual(snap1.mouseClicks, 1)
        XCTAssertEqual(snap1.mouseMoves, 1)
        XCTAssertEqual(snap1.mouseScrolls, 1)

        // Bucket flush at t0 + 5s emits active counts
        let flushed1 = tracker.flushBucket(nowNS: t0 + 5_000_000_000)
        XCTAssertNotNil(flushed1)
        XCTAssertEqual(flushed1?["kb_actions"] as? Int, 3)
        XCTAssertEqual(flushed1?["mouse_actions"] as? Int, 3)

        // Next 5s bucket is idle -> emits ONE trailing zero row
        let flushed2 = tracker.flushBucket(nowNS: t0 + 10_000_000_000)
        XCTAssertNotNil(flushed2)
        XCTAssertEqual(flushed2?["kb_actions"] as? Int, 0)
        XCTAssertEqual(flushed2?["mouse_actions"] as? Int, 0)

        // Subsequent idle 5s buckets emit nil (zero idle bloat)
        XCTAssertNil(tracker.flushBucket(nowNS: t0 + 15_000_000_000))

        // Rolling 5s snapshot at t0 + 8.2s drops events older than t0 + 3.2s (keeps only click + scroll)
        let snapLater = tracker.rollingSnapshot(nowNS: t0 + 8_200_000_000)
        XCTAssertEqual(snapLater.kbActions, 0)
        XCTAssertEqual(snapLater.mouseActions, 2)
        XCTAssertEqual(snapLater.mouseClicks, 1)
        XCTAssertEqual(snapLater.mouseScrolls, 1)

        // Reset clears rolling + trailing state
        tracker.record(.keyDown, continuousNS: t0 + 20_000_000_000)
        tracker.reset()
        XCTAssertEqual(tracker.rollingSnapshot(nowNS: t0 + 20_500_000_000).kbActions, 0)
        XCTAssertNil(tracker.flushBucket(nowNS: t0 + 25_000_000_000))
    }
}
