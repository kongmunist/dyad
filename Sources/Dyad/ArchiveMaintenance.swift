import AppKit
import DyadCore

/// Maintenance has its own low-priority process; it never queues compression on
/// the recorder's storage queue or changes when new observations are flushed.
final class ArchiveMaintenance {
    private let directory: URL
    private let deviceUUID: String
    private var timer: DispatchSourceTimer?
    private var resumeWork: DispatchWorkItem?
    private var wakeObserver: NSObjectProtocol?
    private var process: Process?
    private let interval: TimeInterval = ArchiveSchedulePolicy.normalInterval
    private let resumeInterval: TimeInterval = ArchiveSchedulePolicy.resumeInterval

    init(directory: URL, deviceUUID: String) {
        self.directory = directory; self.deviceUUID = deviceUUID
    }
    func start() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 300, repeating: interval, leeway: .seconds(900))
        timer.setEventHandler { [weak self] in self?.runIfDue() }
        timer.resume(); self.timer = timer
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 60) { self?.runIfDue() }
            }
    }
    private func readStatus() -> (completedAt: TimeInterval?, incomplete: Bool, failed: Bool) {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("archive-status.json")),
              let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, false, false)
        }
        let incomplete = (state["incomplete"] as? Bool) == true
        let failed = (state["success"] as? Bool) == false
        return (state["completed_at"] as? TimeInterval, incomplete, failed)
    }
    private func scheduleResume(force: Bool = false) {
        resumeWork?.cancel(); resumeWork = nil
        if !force {
            let status = readStatus()
            guard status.incomplete || status.failed else { return }
        }
        let work = DispatchWorkItem { [weak self] in
            self?.resumeWork = nil
            self?.runIfDue(ignoreCooldown: force)
        }
        resumeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + resumeInterval, execute: work)
    }
    private func runIfDue(ignoreCooldown: Bool = false) {
        guard process?.isRunning != true, let resources = Bundle.main.resourceURL else { return }
        if !ignoreCooldown {
            let status = readStatus()
            let needsResume = status.incomplete || status.failed
            let now = Date().timeIntervalSince1970
            guard ArchiveSchedulePolicy.shouldRun(
                lastCompletedAt: status.completedAt,
                incomplete: needsResume,
                now: now,
                normalInterval: interval,
                resumeInterval: resumeInterval
            ) else {
                if needsResume { scheduleResume() }
                return
            }
        }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-B", resources.appendingPathComponent("viewer/archive_worker.py").path,
                           "--directory", directory.path, "--device-uuid", deviceUUID,
                           "--parent-pid", String(getpid())]
        child.qualityOfService = .background
        child.standardOutput = FileHandle.nullDevice
        child.terminationHandler = { [weak self] child in
            let failedExit = (child.terminationStatus != 0)
            if failedExit {
                fputs("Archive maintenance stopped (\(child.terminationStatus)); recent data remains in raw storage.\n", stderr)
            }
            DispatchQueue.main.async { self?.scheduleResume(force: failedExit) }
        }
        do { try child.run(); process = child }
        catch {
            fputs("Archive maintenance could not start: \(error)\n", stderr)
            scheduleResume(force: true)
        }
    }
    func stop() {
        timer?.cancel(); timer = nil
        resumeWork?.cancel(); resumeWork = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        if process?.isRunning == true { process?.terminate() }
        process = nil
    }
}
