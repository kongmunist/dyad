import Foundation
import AVFoundation
import AudioToolbox
import CoreAudio
import Accelerate
import AudioDeviceBridge
import DyadCore
import Darwin

/// Runs only in a disposable process. Even engine.inputNode and engine teardown can
/// hang inside CoreAudio, so the recorder must never instantiate this class.
final class AmbientNoiseWorker {
    /// Same signed executable/bundle as the recorder: uses only its existing
    /// microphone grant, never prompts or installs input event taps.
    static func run(parentPID: pid_t) -> Never {
        signal(SIGTERM, SIG_DFL); signal(SIGINT, SIG_DFL)
        guard parentPID > 1, getppid() == parentPID,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { _exit(2) }
        // Backstops the parent's five-second watchdog if the recorder exits.
        // This queue never runs any CoreAudio work, including engine destruction.
        let lifetime = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        let expires = DispatchTime.now() + 6
        lifetime.schedule(deadline: .now() + 1, repeating: 1)
        lifetime.setEventHandler {
            if getppid() != parentPID || DispatchTime.now() >= expires { _exit(124) }
        }
        lifetime.resume()
        let worker = AmbientNoiseWorker()
        worker.onSample = { fields in
            guard let line = TelemetryJSON.encode(fields) else { _exit(3) }
            FileHandle.standardOutput.write(Data((line + "\n").utf8))
            _exit(0)
        }
        worker.setAllowed(true); worker.setEnabled(true)
        withExtendedLifetime((worker, lifetime)) { RunLoop.main.run() }
        _exit(4)
    }
    var onSample: (([String: Any]) -> Void)?
    var onStatus: ((String) -> Void)?
    private let queue = DispatchQueue(label: "Dyad.ambient-noise", qos: .utility)
    private let activity = AudioActivitySnapshot()
    private var enabled = false, allowed = false
    private var timer: DispatchSourceTimer?
    /// Input-only AUHAL bound to the built-in mic before initialization. AVAudioEngine
    /// is avoided: its inputNode first opens the default input (e.g. Bluetooth
    /// headphones, forcing them into low-quality call mode) and it runs output I/O too.
    private var capture: BuiltInInputCapture?
    private var meter: BurstMeter?
    private var deadline: DispatchWorkItem?
    private var generation = 0, restarts = 0
    private var startedAt: Int64 = 0
    private var deviceID = AudioDeviceID(0)
    private var deviceUID = ""

    func setEnabled(_ value: Bool) { queue.async { self.enabled = value; self.update() } }
    func setAllowed(_ value: Bool) { queue.async { self.allowed = value; self.update() } }
    func stop() { queue.sync { enabled = false; update() } }
    private func status(_ text: String) { onStatus?(text) }
    private func update() {
        guard enabled, allowed, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            timer?.cancel(); timer = nil; finish(reason: "cancelled", emit: false)
            status(!enabled ? "Ambient noise off" : !allowed ? "Ambient noise suspended" : "Ambient noise needs Microphone permission")
            return
        }
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 60, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.begin() }; self.timer = timer; timer.resume()
    }
    private func emit(_ fields: [String: Any]) {
        var fields = fields; fields["interval_s"] = 60
        fields["source"] = "built_in_microphone"; fields["units"] = "dBFS"
        onSample?(["ambient_noise": fields])
    }
    private func begin() {
        guard meter == nil, enabled, allowed else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { update(); return }
        guard AudioActivitySnapshot.otherInputActive() == false else {
            emit(["status": "skipped_input_busy_or_unknown"]); status("Ambient noise skipped — microphone busy or unknown"); return
        }
        let snapshot = AudioActivitySnapshot.read()
        guard let devices = snapshot["devices"] as? [[String: Any]],
              let device = devices.first(where: { ($0["transport_code"] as? UInt32) == kAudioDeviceTransportTypeBuiltIn && ($0["input_stream_count"] as? Int ?? 0) > 0 }),
              var deviceID = device["device_id"] as? UInt32 else {
            emit(["status": "built_in_microphone_unavailable"]); status("Ambient noise — built-in microphone unavailable"); return
        }
        // Select only this unit's input; never write the global default or any rate/gain.
        // Output is disabled, so the default output (where music plays) is never opened.
        let built: BuiltInInputCapture
        var makeResult: Result<BuiltInInputCapture, BuiltInInputCapture.SetupError> = .failure(.init(status: "audio_exception"))
        do {
            try ObjCExceptionCatcher.run {
                makeResult = BuiltInInputCapture.make(deviceID: &deviceID)
            }
        } catch {
            emit(["status": "audio_exception", "error": error.localizedDescription])
            return
        }
        switch makeResult {
        case .success(let value): built = value
        case .failure(let reason): emit(["status": reason.status]); return
        }
        // The requested UID alone is not evidence of the actual route. Read back
        // this unit's device and HAL identity before accepting any samples.
        guard let uid = Self.builtInInputUID(built.unit, matching: deviceID),
              uid == device["uid"] as? String else {
            built.dispose(); emit(["status": "cannot_verify_built_in_input"]); return
        }
        let format = built.format
        guard format.sampleRate > 0, format.sampleRate <= 384000, format.channelCount > 0,
              format.commonFormat == .pcmFormatFloat32 else { built.dispose(); emit(["status": "unsupported_input_format"]); return }
        generation += 1; let id = generation
        let meter = BurstMeter(sampleRate: format.sampleRate, channels: Int(format.channelCount))
        built.meter = meter
        self.capture = built; self.meter = meter; restarts = 0
        startedAt = Int64(Date().timeIntervalSince1970 * 1000)
        self.deviceID = deviceID; deviceUID = uid
        meter.onComplete = { [weak self] in self?.queue.async { [weak self] in
            guard let self, self.generation == id, self.meter != nil else { return }
            self.finish(reason: AudioActivitySnapshot.otherInputActive() == false ? "ok" : "interrupted_input_busy_or_unknown")
        } }
        activity.setEnabled(true) { [weak self] _ in self?.queue.async { [weak self] in
            guard let self, self.meter != nil else { return }
            guard self.inputVerified else { self.finish(reason: "input_device_changed"); return }
            if AudioActivitySnapshot.otherInputActive() != false { self.finish(reason: "interrupted_input_busy_or_unknown") }
        } }
        guard built.start() else { finish(reason: "engine_start_failed"); return }
        guard inputVerified else { finish(reason: "input_device_changed"); return }
        if AudioActivitySnapshot.otherInputActive() != false { finish(reason: "interrupted_input_busy_or_unknown"); return }
        status("Measuring ambient noise — 1 second")
        // Graph initialization can asynchronously stop AVAudioEngine on this Mac. Allow
        // one guarded recovery; incomplete/discontinuous readings never become levels.
        queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.recover(id) }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.generation == id, self.meter != nil else { return }
            self.finish(reason: "capture_timeout")
        }
        deadline = timeout; queue.asyncAfter(deadline: .now() + 3, execute: timeout)
    }
    private func recover(_ id: Int) {
        guard id == generation, meter != nil, let capture else { return }
        // A changed route invalidates the burst rather than following headphones.
        guard inputVerified else { finish(reason: "input_device_changed"); return }
        guard !capture.isRunning else { return }
        guard enabled, allowed, AudioActivitySnapshot.otherInputActive() == false else {
            finish(reason: "interrupted_input_busy_or_unknown"); return
        }
        guard restarts == 0 else { finish(reason: "engine_stopped"); return }
        restarts += 1
        guard capture.start() else { finish(reason: "engine_restart_failed"); return }
        guard inputVerified else { finish(reason: "input_device_changed"); return }
        if AudioActivitySnapshot.otherInputActive() != false { finish(reason: "interrupted_input_busy_or_unknown") }
    }
    private static func builtInInputUID(_ unit: AudioUnit, matching expected: AudioDeviceID) -> String? {
        var current = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                   0, &current, &size) == noErr,
              size == MemoryLayout<AudioDeviceID>.size, current == expected,
              AudioActivitySnapshot.uint(current, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn,
              AudioActivitySnapshot.uint(current, kAudioDevicePropertyDeviceIsAlive) == 1,
              let streams = AudioActivitySnapshot.ids(current, kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput),
              !streams.isEmpty else { return nil }
        return AudioActivitySnapshot.string(current, kAudioDevicePropertyDeviceUID)
    }
    private var inputVerified: Bool {
        guard let capture else { return false }
        return Self.builtInInputUID(capture.unit, matching: deviceID) == deviceUID
    }
    private func finish(reason: String, emit shouldEmit: Bool = true) {
        guard let meter else { return }
        let verified = inputVerified
        let reason = reason == "ok" && !verified ? "input_device_changed" : reason
        self.meter = nil; generation += 1
        meter.cancel(); deadline?.cancel(); deadline = nil
        capture?.dispose(); capture = nil
        activity.setEnabled(false) { _ in }
        guard shouldEmit else { return }
        let result = reason == "ok" ? meter.result() : nil
        var fields: [String: Any] = ["status": result == nil && reason == "ok" ? "invalid_or_discontinuous_samples" : reason,
                                   "started_ms": startedAt, "device_uid": deviceUID,
                                   "device_verified": verified]
        if let result { fields.merge(result) { _, new in new } }
        emit(fields)
        status(result != nil ? "Ambient noise: \(String(format: "%.1f", result!["rms_dbfs"]!)) dBFS · 1 s/min" : "Ambient noise: \(fields["status"]!)")
    }
}

/// Only scalars cross the audio callback boundary; buffers are never copied or retained.
private final class BurstMeter {
    var onComplete: (() -> Void)?
    private let lock = NSLock()
    private var average: NoiseLevelAverage
    private var cancelled = false, completed = false, discontinuity = false
    private var expectedSample: AVAudioFramePosition?
    init(sampleRate: Double, channels: Int) { average = NoiseLevelAverage(sampleRate: sampleRate, channels: channels) }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func consume(_ buffer: AVAudioPCMBuffer, sampleTime: AVAudioFramePosition?) {
        lock.lock()
        guard !cancelled, !completed, let data = buffer.floatChannelData,
              buffer.format.sampleRate == average.sampleRate, Int(buffer.format.channelCount) == average.channels else { lock.unlock(); return }
        let count = min(Int(buffer.frameLength), average.remainingFrames)
        guard count > 0 else { lock.unlock(); return }
        if let sampleTime {
            if let expectedSample, sampleTime != expectedSample { discontinuity = true }
            expectedSample = sampleTime + Int64(buffer.frameLength)
        } else { discontinuity = true }
        var energy = 0.0, peak: Float = 0
        for channel in 0..<average.channels {
            let values = buffer.format.isInterleaved ? data[0].advanced(by: channel) : data[channel]
            var e: Float = 0, p: Float = 0
            vDSP_svesq(values, vDSP_Stride(buffer.stride), &e, vDSP_Length(count))
            vDSP_maxmgv(values, vDSP_Stride(buffer.stride), &p, vDSP_Length(count))
            energy += Double(e); peak = max(peak, p)
        }
        _ = average.append(frames: count, sumSquares: energy, peak: Double(peak))
        completed = average.complete; let done = completed
        lock.unlock()
        if done { onComplete?() }
    }
    func result() -> [String: Double]? {
        lock.lock(); defer { lock.unlock() }
        guard !discontinuity else { return nil }; return average.result
    }
}

/// A standalone input-only AUHAL. EnableIO and CurrentDevice are set before
/// AudioUnitInitialize, so neither the default input nor any output device is opened.
private final class BuiltInInputCapture {
    struct SetupError: Error { let status: String }
    let unit: AudioUnit
    let format: AVAudioFormat
    var meter: BurstMeter?
    private let buffer: AVAudioPCMBuffer
    private var initialized = false, disposed = false

    private init(unit: AudioUnit, format: AVAudioFormat, buffer: AVAudioPCMBuffer) {
        self.unit = unit; self.format = format; self.buffer = buffer
    }

    static func make(deviceID: inout AudioDeviceID) -> Result<BuiltInInputCapture, SetupError> {
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { return .failure(.init(status: "input_unavailable")) }
        var created: AudioUnit?
        guard AudioComponentInstanceNew(component, &created) == noErr, let unit = created else {
            return .failure(.init(status: "input_unavailable"))
        }
        func fail(_ status: String) -> Result<BuiltInInputCapture, SetupError> {
            AudioComponentInstanceDispose(unit); return .failure(.init(status: status))
        }
        let u32 = UInt32(MemoryLayout<UInt32>.size)
        var on: UInt32 = 1, off: UInt32 = 0
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, u32) == noErr,
              AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, u32) == noErr else {
            return fail("input_unavailable")
        }
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                   0, &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr else {
            return fail("cannot_select_built_in_input")
        }
        var hardware = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &size) == noErr,
              hardware.mSampleRate > 0, hardware.mSampleRate <= 384_000,
              hardware.mChannelsPerFrame > 0, hardware.mChannelsPerFrame <= 16 else {
            return fail("unsupported_input_format")
        }
        func buildFormat(sampleRate: Double, channels: UInt32) -> AVAudioFormat? {
            var created: AVAudioFormat?
            do {
                try ObjCExceptionCatcher.run {
                    if channels <= 2 {
                        created = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels))
                    } else if let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels) {
                        created = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, interleaved: false, channelLayout: layout)
                    }
                }
            } catch {
                return nil
            }
            return created
        }
        func applyClientFormat(_ candidate: AVAudioFormat) -> Bool {
            var client = candidate.streamDescription.pointee
            return AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                        &client, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)) == noErr
        }
        let format: AVAudioFormat
        if let preferred = buildFormat(sampleRate: hardware.mSampleRate, channels: hardware.mChannelsPerFrame),
           applyClientFormat(preferred) {
            format = preferred
        } else if hardware.mChannelsPerFrame != 1,
                  let mono = buildFormat(sampleRate: hardware.mSampleRate, channels: 1),
                  applyClientFormat(mono) {
            format = mono
        } else {
            return fail("unsupported_input_format")
        }
        var maxFrames: UInt32 = 0; size = u32
        if AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, &size) != noErr { maxFrames = 0 }
        var createdBuffer: AVAudioPCMBuffer?
        do {
            try ObjCExceptionCatcher.run {
                createdBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(maxFrames, 4096))
            }
        } catch {
            return fail("audio_exception")
        }
        guard let buffer = createdBuffer else {
            return fail("unsupported_input_format")
        }
        let capture = BuiltInInputCapture(unit: unit, format: format, buffer: buffer)
        var callback = AURenderCallbackStruct(inputProc: { refCon, flags, timeStamp, bus, frames, _ in
            Unmanaged<BuiltInInputCapture>.fromOpaque(refCon).takeUnretainedValue().render(flags, timeStamp, bus, frames)
        }, inputProcRefCon: Unmanaged.passUnretained(capture).toOpaque())
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                   &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr,
              AudioUnitInitialize(unit) == noErr else {
            AudioComponentInstanceDispose(unit); capture.disposed = true
            return .failure(.init(status: "input_unavailable"))
        }
        capture.initialized = true
        return .success(capture)
    }

    var isRunning: Bool {
        var running: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        return AudioUnitGetProperty(unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0, &running, &size) == noErr && running != 0
    }
    func start() -> Bool { !disposed && AudioOutputUnitStart(unit) == noErr }

    /// AudioOutputUnitStop waits for any in-flight callback, so `self` outlives them.
    func dispose() {
        guard !disposed else { return }; disposed = true
        AudioOutputUnitStop(unit)
        if initialized { AudioUnitUninitialize(unit) }
        AudioComponentInstanceDispose(unit)
    }

    private func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                        _ timeStamp: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        guard frames <= buffer.frameCapacity else { return noErr }
        buffer.frameLength = frames
        let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        for index in 0..<list.count { list[index].mDataByteSize = frames * UInt32(MemoryLayout<Float>.size) }
        let status = AudioUnitRender(unit, flags, timeStamp, bus, frames, buffer.mutableAudioBufferList)
        guard status == noErr else { return status }
        let stamp = timeStamp.pointee
        let sampleTime = stamp.mFlags.contains(.sampleTimeValid) ? AVAudioFramePosition(stamp.mSampleTime) : nil
        meter?.consume(buffer, sampleTime: sampleTime)
        return noErr
    }
}
