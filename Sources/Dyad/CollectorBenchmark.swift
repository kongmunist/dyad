import AppKit
import ApplicationServices
import CoreWLAN
import Darwin
import DyadCore

/// Explicit finite diagnostic. Never installs an input tap or changes sensor settings.
enum CollectorBenchmark {
    /// Actual one-shot scheduler, with a private pause/resume interval. No input tap.
    static func runScheduler(seconds: Int, simulateNoDocumentPoll: Bool = false) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DyadSchedulerProbe-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = try EventWriter(directory: folder)
        let input = InputCapture(writer: writer)
        let tracker = WindowTracker(writer: writer, keyboard: input)
        let auxiliary = AuxiliaryCollectors(writer: writer, tracker: tracker,
            deviceDirectory: folder, device: DeviceIdentity.current(), documentPollingOverride: simulateNoDocumentPoll ? false : nil)
        var wakes = 0, pausedWakes = 0, requests = 0, documentWakes = 0
        auxiliary.onScheduledWake = {
            wakes += 1
            if !tracker.collectorsAllowed { pausedWakes += 1 }
            if MetadataHelper.documentIDs.contains(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "") { documentWakes += 1 }
        }
        auxiliary.onMetadataRequest = { requests += 1 }
        tracker.onContext = { [weak auxiliary] in auxiliary?.contextChanged($0) }
        defer { auxiliary.stop(); tracker.stop(); _ = writer.finish() }
        tracker.start(); auxiliary.start()
        let began = Date()
        RunLoop.main.run(until: began.addingTimeInterval(Double(seconds) / 3))
        tracker.setPaused(true)
        RunLoop.main.run(until: began.addingTimeInterval(Double(seconds) * 2 / 3))
        tracker.setPaused(false)
        RunLoop.main.run(until: began.addingTimeInterval(Double(seconds)))
        auxiliary.stop(); tracker.stop()
        if let error = writer.finish() { throw StorageError(error) }
        let result: [String: Any] = ["seconds": seconds, "simulated_no_document_poll": simulateNoDocumentPoll, "scheduled_wakes": wakes,
            "scheduled_wakes_while_paused": pausedWakes, "document_app_wakes": documentWakes,
            "metadata_requests": requests, "old_nominal_active_ticks": Double(seconds) * 2 / 3,
            "limitations": "Actual auxiliary scheduler only, not total process wakeups or CPU. Middle third pauses the private probe only. Normal recorder and user input remain unchanged. Supported document apps retain 1 Hz recovery. No input tap or sensors enabled; temporary observations removed."]
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])); print("")
    }

    static func run(rounds: Int) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DyadCollectorProbe-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = try EventWriter(directory: folder)
        let input = InputCapture(writer: writer)
        let tracker = WindowTracker(writer: writer, keyboard: input)
        defer { tracker.stop(); _ = writer.finish() }
        var results: [String: [[String: Double]]] = [:]
        var statuses: [String: Int] = [:]
        var matched = 0, mismatched = 0, parentMatched = 0, parentMismatched = 0, clickNodes = 0
        var pingStatuses: [Int32] = []
        func measure<T>(_ name: String, _ action: () throws -> T) rethrows -> T {
            let wall = DispatchTime.now().uptimeNanoseconds
            let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let value = try action()
            let cpuMS = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu) / 1e6
            let wallMS = Double(DispatchTime.now().uptimeNanoseconds - wall) / 1e6
            results[name, default: []].append(["wall_ms": wallMS, "thread_cpu_ms": cpuMS])
            return value
        }
        let trusted = AXIsProcessTrusted()
        tracker.refresh() // Warm observer attachment and framework caches.
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.05)
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute,
                     kAXDescriptionAttribute, kAXIdentifierAttribute, kAXURLAttribute]
        func readDescriptions(_ nodes: [AXUIElement], batched: Bool) -> [[String: String]] {
            let deadline = Stamp.now().continuousNS + 250_000_000
            return nodes.map { node in
                let values = AXAttributes.copy(node, names: names, deadline: deadline, batched: batched)
                var strings: [String: String] = [:]
                for name in names {
                    if let value = values[name] as? String { strings[name] = value }
                    else if let value = values[name] as? URL { strings[name] = value.absoluteString }
                }
                return strings
            }
        }
        func readDescriptionsAndParents(_ nodes: [AXUIElement], batchedParent: Bool)
            -> ([[String: String]], [AXUIElement?]) {
            let deadline = Stamp.now().continuousNS + 250_000_000
            var descriptions: [[String: String]] = []
            var parents: [AXUIElement?] = []
            for node in nodes {
                let requested = batchedParent ? names + [kAXParentAttribute] : names
                let values = AXAttributes.copy(node, names: requested, deadline: deadline)
                var strings: [String: String] = [:]
                for name in names {
                    if let value = values[name] as? String { strings[name] = value }
                    else if let value = values[name] as? URL { strings[name] = value.absoluteString }
                }
                descriptions.append(strings)
                if batchedParent {
                    if let reference = values[kAXParentAttribute] as? CFTypeRef,
                       CFGetTypeID(reference) == AXUIElementGetTypeID() {
                        parents.append(unsafeBitCast(reference, to: AXUIElement.self))
                    } else { parents.append(nil) }
                } else {
                    var parent: CFTypeRef?
                    guard Stamp.now().continuousNS < deadline,
                          AXUIElementCopyAttributeValue(node, kAXParentAttribute as CFString, &parent) == .success,
                          let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else {
                        parents.append(nil); continue
                    }
                    parents.append(unsafeBitCast(parent, to: AXUIElement.self))
                }
            }
            return (descriptions, parents)
        }
        func wifi(duplicateSSID: Bool) {
            guard let interface = CWWiFiClient.shared().interface() else { return }
            _ = interface.interfaceName
            _ = interface.ssid()
            if duplicateSSID { _ = interface.ssid() }
            _ = interface.rssiValue(); _ = interface.noiseMeasurement()
            _ = interface.transmitRate(); _ = interface.powerOn()
        }
        wifi(duplicateSSID: false)
        for round in 0..<rounds {
            let began = Date()
            let bundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unknown"
            measure("window_fallback:" + bundle) { tracker.refresh() }
            statuses[tracker.latestContext?.accessibility ?? "no_context", default: 0] += 1
            if trusted, let point = CGEvent(source: nil)?.location {
                var hit: AXUIElement?
                let hitStatus = AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit)
                if hitStatus == .success, let hit {
                    var nodes: [AXUIElement] = [], node: AXUIElement? = hit
                    for _ in 0..<5 {
                        guard let current = node else { break }
                        AXUIElementSetMessagingTimeout(current, 0.05)
                        nodes.append(current)
                        var parent: CFTypeRef?
                        guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parent) == .success,
                              let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
                        let next = unsafeBitCast(parent, to: AXUIElement.self)
                        guard !CFEqual(next, current) else { break }
                        node = next
                    }
                    clickNodes += nodes.count
                    let a: [[String: String]], b: [[String: String]]
                    // Alternate order to reduce warm-cache bias.
                    if round % 2 == 0 {
                        a = measure("click_attributes_individual") { readDescriptions(nodes, batched: false) }
                        b = measure("click_attributes_batched") { readDescriptions(nodes, batched: true) }
                    } else {
                        b = measure("click_attributes_batched") { readDescriptions(nodes, batched: true) }
                        a = measure("click_attributes_individual") { readDescriptions(nodes, batched: false) }
                    }
                    if a == b { matched += 1 } else { mismatched += 1 }
                    let old: ([[String: String]], [AXUIElement?])
                    let new: ([[String: String]], [AXUIElement?])
                    if round % 2 == 0 {
                        old = measure("click_attributes_plus_parent_separate") { readDescriptionsAndParents(nodes, batchedParent: false) }
                        new = measure("click_attributes_plus_parent_batched") { readDescriptionsAndParents(nodes, batchedParent: true) }
                    } else {
                        new = measure("click_attributes_plus_parent_batched") { readDescriptionsAndParents(nodes, batchedParent: true) }
                        old = measure("click_attributes_plus_parent_separate") { readDescriptionsAndParents(nodes, batchedParent: false) }
                    }
                    let equal = old.0 == new.0 && zip(old.1, new.1).allSatisfy { lhs, rhs in
                        switch (lhs, rhs) {
                        case (nil, nil): return true
                        case let (lhs?, rhs?): return CFEqual(lhs, rhs)
                        default: return false
                        }
                    }
                    if equal { parentMatched += 1 } else { parentMismatched += 1 }
                } else { statuses["hit_test:\(hitStatus.rawValue)", default: 0] += 1 }
            }
            if round % 2 == 0 {
                measure("wifi_before") { wifi(duplicateSSID: true) }
                measure("wifi_after") { wifi(duplicateSSID: false) }
            } else {
                measure("wifi_after") { wifi(duplicateSSID: false) }
                measure("wifi_before") { wifi(duplicateSSID: true) }
            }
            // Keep the real AX observer run loop available between one-second probes.
            RunLoop.main.run(until: began.addingTimeInterval(1))
        }
        for _ in 0..<5 {
            var before = rusage(); getrusage(RUSAGE_CHILDREN, &before)
            try measure("ping_parent_and_wait") {
                let process = Process(); let pipe = Pipe()
                process.executableURL = URL(fileURLWithPath: "/sbin/ping")
                process.arguments = ["-n", "-c", "1", "-t", "1", "8.8.8.8"]
                process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
                try process.run(); _ = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit(); pingStatuses.append(process.terminationStatus)
            }
            var after = rusage(); getrusage(RUSAGE_CHILDREN, &after)
            func cpuMS(_ r: rusage) -> Double {
                Double(r.ru_utime.tv_sec + r.ru_stime.tv_sec) * 1000 + Double(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1000
            }
            results["ping_child", default: []].append(["cpu_ms": cpuMS(after) - cpuMS(before)])
        }
        var aggregate: [String: Any] = [:]
        for (name, samples) in results {
            var fields: [String: Any] = ["n": samples.count]
            for key in samples.first!.keys {
                let values = samples.compactMap { $0[key] }.sorted()
                fields[key] = ["median": values[values.count / 2],
                               "mean": values.reduce(0, +) / Double(values.count),
                               "p95": values[max(0, Int(ceil(Double(values.count) * 0.95)) - 1)], "max": values.last!]
            }
            aggregate[name] = fields
        }
        tracker.stop()
        if let error = writer.finish() { throw StorageError(error) }
        let output: [String: Any] = ["accessibility_trusted": trusted, "measurements": aggregate,
            "window_statuses": statuses, "click_attribute_comparisons_equal": matched,
            "click_attribute_comparisons_different": mismatched, "click_nodes_total": clickNodes,
            "click_parent_comparisons_equal": parentMatched, "click_parent_comparisons_different": parentMismatched,
            "ping_exit_statuses": pingStatuses,
            "limitations": "Window fallback is actual WindowTracker.refresh including AX and gates. CPU is calling-thread CPU, excluding target apps, OS services and asynchronous writer work. click_attributes_* timings cover six descriptive attributes on already discovered hit-test ancestors; click_attributes_plus_parent_* timings add AXParent to that batch and compare it with a separate parent read. Both click phases exclude hit-testing, initial ancestor discovery, actions, static text and enqueue work. No text, titles, URLs or coordinates are retained."]
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys])); print("")
    }
}
