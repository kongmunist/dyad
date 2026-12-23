import Foundation
import AVFoundation
import DyadCore

/// The recorder owns only scheduling and a bounded child process, never an audio
/// engine. The watchdog remains runnable even if any HAL call in the child hangs.
final class AmbientNoiseCollector {
    var onSample: (([String: Any]) -> Void)?
    var onStatus: ((String) -> Void)?
    private let queue = DispatchQueue(label: "Dyad.ambient-noise-supervisor", qos: .utility)
    private var enabled = false, allowed = false
    private var failureCount = 0
    private var timer: DispatchSourceTimer?
    private var retryWork: DispatchWorkItem?
    private var child: BoundedChildProcess?
    private var generation = 0
    private static let backoffSeconds: [TimeInterval] = [120, 300, 900, 3600]

    func setEnabled(_ value: Bool) {
        queue.async {
            if self.enabled != value, value { self.failureCount = 0 }
            self.enabled = value; self.update()
        }
    }
    func setAllowed(_ value: Bool) {
        queue.async {
            guard self.allowed != value else { return }
            self.allowed = value
            if value, self.failureCount > 0 {
                // Wake / unlock / resume gets a fresh attempt after transient HAL timeouts.
                self.failureCount = 0
            }
            self.update()
        }
    }
    func stop() {
        queue.sync {
            enabled = false; cancel(); timer?.cancel(); timer = nil
            retryWork?.cancel(); retryWork = nil
        }
    }
    private func cancel() {
        generation += 1; child?.cancel(); child = nil
    }
    private func update() {
        guard enabled, allowed,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            timer?.cancel(); timer = nil; retryWork?.cancel(); retryWork = nil; cancel()
            onStatus?(!enabled ? "Ambient noise off" : !allowed ? "Ambient noise suspended" : "Ambient noise needs Microphone permission")
            return
        }
        guard retryWork == nil, timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 60, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.begin() }
        self.timer = timer; timer.resume()
    }
    private func begin() {
        guard enabled, allowed, retryWork == nil, child == nil else { return }
        guard let executable = Bundle.main.executableURL else { fail("worker_unavailable"); return }
        generation += 1; let id = generation
        // Allow enough headroom above the worker's 3 s capture deadline for slow post-wake CoreAudio init.
        let child = BoundedChildProcess(executable: executable,
            arguments: ["--ambient-noise-worker", String(ProcessInfo.processInfo.processIdentifier)], timeout: 8)
        self.child = child
        child.start { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard self.generation == id else { return }
                self.child = nil
                guard self.enabled, self.allowed else { return }
                switch result {
                case .exited(let code, let data):
                    guard code == 0,
                          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let fields = object["ambient_noise"] as? [String: Any],
                          let state = fields["status"] as? String else {
                        self.fail("worker_failed"); return
                    }
                    self.failureCount = 0
                    self.onSample?(["ambient_noise": fields])
                    if state == "ok", let rms = fields["rms_dbfs"] as? Double {
                        self.onStatus?("Ambient noise: \(String(format: "%.1f", rms)) dBFS · 1 s/min")
                    } else { self.onStatus?("Ambient noise: \(state)") }
                case .cancelled: break
                case .timedOut: self.fail("worker_timeout")
                case .launchFailed, .outputTooLarge: self.fail("worker_failed")
                }
            }
        }
    }
    private func fail(_ reason: String) {
        // Back off instead of hammering CoreAudio every minute, but self-heal automatically
        // so one post-wake HAL hang never disables ambient noise for days.
        timer?.cancel(); timer = nil
        retryWork?.cancel(); retryWork = nil
        let index = min(failureCount, Self.backoffSeconds.count - 1)
        let delay = Self.backoffSeconds[index]
        failureCount += 1
        onSample?(["ambient_noise": ["status": reason, "interval_s": 60, "retry_in_s": Int(delay),
            "source": "built_in_microphone", "units": "dBFS"]])
        let minutes = max(1, Int((delay / 60).rounded()))
        onStatus?("Ambient noise backing off (\(reason)) — retrying in \(minutes)m")
        let id = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == id else { return }
            self.retryWork = nil
            self.update()
        }
        retryWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
