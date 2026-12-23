import AppKit
import AVFoundation
import AudioToolbox
import Accelerate
import CoreAudio
import Darwin

/// Finite, command-driven experiment. No audio files, playback, global route writes, or launch agent.
/// Built with the production read-only sensor sources by benchmark_environment.py.
@main struct EnvironmentProbe {
    static func main() {
        NSApplication.shared.setActivationPolicy(.accessory)
        let probe = Probe()
        probe.emit(["event": "ready", "permission": AVCaptureDevice.authorizationStatus(for: .audio).rawValue,
                    "pid": ProcessInfo.processInfo.processIdentifier])
        Thread {
            while let line = readLine() {
                guard let data = line.data(using: .utf8),
                      let command = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                DispatchQueue.main.async { probe.command(command) }
            }
            DispatchQueue.main.async { probe.stop(); exit(0) }
        }.start()
        NSApplication.shared.run()
    }
}

private final class Probe: NSObject {
    let activity = AudioActivitySnapshot()
    let light = AmbientLightSnapshot()
    var engine: AVAudioEngine?
    var idleEngine: AVAudioEngine?
    var watchdog: Timer?
    var session: Meter?
    var testClient = false
    var requestID: Any = NSNull()
    var stopItem: NSStatusItem?
    let outputLock = NSLock()
    var overloads = 0, abnormalStops = 0
    var diagnosticListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    var configurationObserver: NSObjectProtocol?
    var externalInputObservations = 0
    var lastOtherInput: Bool?

    func emit(_ fields: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return }
        outputLock.lock(); defer { outputLock.unlock() }
        FileHandle.standardOutput.write(data + Data([10]))
    }
    func reply(_ fields: [String: Any]) {
        var fields = fields; fields["id"] = requestID; emit(fields)
    }
    func command(_ fields: [String: Any]) {
        requestID = fields["id"] ?? NSNull()
        switch fields["command"] as? String {
        case "permission":
            let id = requestID
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    self.emit(["id": id, "granted": granted])
                }
            } else { reply(["granted": AVCaptureDevice.authorizationStatus(for: .audio) == .authorized]) }
        case "snapshot": reply(["audio_activity": AudioActivitySnapshot.read(), "ambient_light": light.read(),
                                 "other_input_active": AudioActivitySnapshot.otherInputActive() as Any? ?? NSNull()])
        case "listen":
            activity.setEnabled(fields["enabled"] as? Bool ?? false) { sample in
                // The production notification source is also the meeting guard under test.
                DispatchQueue.main.async {
                    let other = AudioActivitySnapshot.otherInputActive()
                    self.lastOtherInput = other
                    if other != false { self.externalInputObservations += 1 }
                    if self.engine != nil, !self.testClient, other != false {
                        self.stop(); self.emit(["event": "auto_stopped_other_input", "at_ms": Int64(Date().timeIntervalSince1970 * 1000)])
                    }
                }
                if fields["verbose"] as? Bool == true { self.emit(sample) }
            }
            reply(["ok": true])
        case "start":
            do {
                try start(testClient: fields["test_client"] as? Bool ?? false)
                reply(["ok": true, "audio_activity": AudioActivitySnapshot.read()])
            } catch { reply(["ok": false, "error": String(describing: error)]) }
        case "stop": stop(); reply(stats())
        case "stats": reply(stats())
        case "light_benchmark":
            let rounds = min(10000, max(1, fields["rounds"] as? Int ?? 1000))
            let began = ProcessInfo.processInfo.systemUptime, before = cpu()
            var unavailable = 0
            for _ in 0..<rounds { if light.read()["status"] as? String != "ok" { unavailable += 1 } }
            reply(["rounds": rounds, "wall_s": ProcessInfo.processInfo.systemUptime - began,
                   "cpu_s": cpu() - before, "unavailable": unavailable])
        case "quit": stop(); reply(["ok": true]); exit(0)
        default: reply(["error": "unknown_command"])
        }
    }
    func cpu() -> Double {
        var u = rusage(); getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }
    func start(testClient: Bool) throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw Failure("microphone_permission_needed") }
        guard testClient || AudioActivitySnapshot.otherInputActive() == false else { throw Failure("other_input_active_or_unknown") }
        guard engine == nil else { return }
        let snapshot = AudioActivitySnapshot.read()
        guard let devices = snapshot["devices"] as? [[String: Any]],
              let device = devices.first(where: { ($0["transport_code"] as? UInt32) == kAudioDeviceTransportTypeBuiltIn && ($0["input_stream_count"] as? Int ?? 0) > 0 }),
              var deviceID = device["device_id"] as? UInt32 else { throw Failure("built_in_microphone_unavailable") }
        // Reuse the stopped graph across off/on measurements; validity checks still
        // reject any interval in which CoreAudio stops delivering samples.
        let engine = idleEngine ?? AVAudioEngine(), meter = Meter()
        idleEngine = nil
        let input = engine.inputNode
        guard let unit = input.audioUnit else { throw Failure("no_input_audio_unit") }
        var current = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                   0, &current, &size) == noErr else { throw Failure("cannot_verify_input_device") }
        if current != deviceID {
            guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                       0, &deviceID, UInt32(MemoryLayout<UInt32>.size)) == noErr else { throw Failure("cannot_select_builtin_input") }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0, format.commonFormat == .pcmFormatFloat32 else { throw Failure("invalid_input_format") }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, time in meter.consume(buffer, time) }
        do { try engine.start() }
        catch { input.removeTap(onBus: 0); engine.stop(); throw error }
        self.engine = engine; session = meter; self.testClient = testClient
        configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            self?.emit(["event": "engine_configuration_changed", "at_ms": Int64(Date().timeIntervalSince1970 * 1000),
                        "active": self?.engine?.isRunning ?? false])
            self?.recoverIfStopped()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self, weak engine] in
            guard let self, let engine, self.engine === engine else { return }
            self.recoverIfStopped()
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "Mic test · Stop"
        item.button?.target = self; item.button?.action = #selector(stopFromMenu)
        item.button?.toolTip = "Stop temporary acoustic measurement immediately"
        stopItem = item
        for selector in [kAudioDeviceProcessorOverload, kAudioDevicePropertyIOStoppedAbnormally] {
            var address = AudioActivitySnapshot.address(selector)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self else { return }
                if selector == kAudioDeviceProcessorOverload { self.overloads += 1 } else { self.abnormalStops += 1 }
            }
            if AudioObjectAddPropertyListenerBlock(deviceID, &address, .main, block) == noErr {
                diagnosticListeners.append((deviceID, address, block))
            }
        }
        // Every test is bounded even if the Python controller crashes or forgets to stop.
        watchdog = Timer.scheduledTimer(withTimeInterval: 90, repeats: false) { [weak self] _ in
            self?.stop(); self?.emit(["event": "watchdog_stopped_capture"])
        }
        if !testClient, AudioActivitySnapshot.otherInputActive() != false { stop(); throw Failure("other_input_started_during_setup") }
    }
    func stop() {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }; configurationObserver = nil
        watchdog?.invalidate(); watchdog = nil
        engine?.stop(); engine?.inputNode.removeTap(onBus: 0)
        if let engine { idleEngine = engine }; engine = nil
        for (object, var address, block) in diagnosticListeners { AudioObjectRemovePropertyListenerBlock(object, &address, .main, block) }
        diagnosticListeners = []
        if let stopItem { NSStatusBar.system.removeStatusItem(stopItem) }; stopItem = nil
    }
    @objc func stopFromMenu() { stop(); emit(["event": "user_stopped_capture"]) }
    func recoverIfStopped() {
        guard let engine, !engine.isRunning else { return }
        guard testClient || AudioActivitySnapshot.otherInputActive() == false else {
            stop(); emit(["event": "auto_stopped_other_input", "at_ms": Int64(Date().timeIntervalSince1970 * 1000)]); return
        }
        do { try engine.start(); emit(["event": "engine_restarted_after_configuration"]) }
        catch { stop(); emit(["event": "engine_restart_failed", "code": (error as NSError).code]) }
    }
    func stats() -> [String: Any] {
        var fields = session?.stats() ?? [:]
        fields["active"] = engine?.isRunning ?? false
        fields["process_cpu_s"] = cpu(); fields["device_overloads"] = overloads; fields["abnormal_stops"] = abnormalStops
        fields["external_input_observations"] = externalInputObservations
        fields["other_input_active"] = lastOtherInput as Any? ?? NSNull()
        return fields
    }
    struct Failure: Error, CustomStringConvertible { let description: String; init(_ s: String) { description = s } }
}

private final class Meter {
    private let lock = NSLock()
    private var frames: Int64 = 0, samples: Int64 = 0, callbacks = 0, discontinuities = 0
    private var expectedSample: AVAudioFramePosition?
    private var energy: Double = 0, peak: Float = 0, sampleRate: Double = 0
    func consume(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        var sum: Double = 0, maximum: Float = 0
        for channel in 0..<Int(buffer.format.channelCount) {
            let values = buffer.format.isInterleaved ? data[0].advanced(by: channel) : data[channel]
            var e: Float = 0, p: Float = 0
            vDSP_svesq(values, vDSP_Stride(buffer.stride), &e, vDSP_Length(buffer.frameLength))
            vDSP_maxmgv(values, vDSP_Stride(buffer.stride), &p, vDSP_Length(buffer.frameLength))
            sum += Double(e); maximum = max(maximum, p)
        }
        lock.lock(); defer { lock.unlock() }
        if time.isSampleTimeValid {
            if let expectedSample, time.sampleTime != expectedSample { discontinuities += 1 }
            expectedSample = time.sampleTime + Int64(buffer.frameLength)
        }
        callbacks += 1; frames += Int64(buffer.frameLength); samples += Int64(buffer.frameLength) * Int64(buffer.format.channelCount)
        energy += sum; peak = max(peak, maximum); sampleRate = buffer.format.sampleRate
    }
    func stats() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        var fields: [String: Any] = ["frames": frames, "callbacks": callbacks, "sample_discontinuities": discontinuities,
                                   "sample_rate_hz": sampleRate]
        if samples > 0 {
            fields["rms_dbfs"] = 10 * log10(max(1e-16, energy / Double(samples)))
            fields["peak_dbfs"] = 20 * log10(max(1e-8, Double(peak)))
        }
        return fields
    }
}
