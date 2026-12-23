import Foundation
import DyadCore

/// Zero-CPU event-driven watcher for agent Stop hook JSON files written into:
///   ~/Library/Application Support/ActivityTracker/runtime/agent-events/
/// Uses `DispatchSourceFileSystemObject` (.write) so idle wakeups and CPU usage are 0.
final class AgentHookWatcher {
    var onEvent: ((AgentStopEvent) -> Void)?

    private let eventsDir: URL
    private var dirFD: Int32 = -1
    private var source: DispatchSourceFileSystemObject?
    private let decoder = JSONDecoder()

    /// Ignore stale leftover files older than 10 minutes on startup.
    private static let maxAgeMS: Int64 = 10 * 60 * 1000

    init(appSupportDirectory: URL) {
        self.eventsDir = appSupportDirectory
            .appendingPathComponent("runtime", isDirectory: true)
            .appendingPathComponent("agent-events", isDirectory: true)
    }

    deinit {
        stop()
    }

    func start() {
        stop()
        do {
            try FileManager.default.createDirectory(at: eventsDir, withIntermediateDirectories: true)
        } catch {
            return
        }

        // Drain any events that arrived just before launch.
        drainEvents()

        let fd = open(eventsDir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        dirFD = fd

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename],
            queue: .main
        )
        src.setEventHandler { [weak self] in
            self?.drainEvents()
        }
        src.setCancelHandler { [fd] in
            close(fd)
        }
        source = src
        src.resume()
    }

    func stop() {
        if let src = source {
            source = nil
            dirFD = -1
            src.cancel()
        } else if dirFD >= 0 {
            close(dirFD)
            dirFD = -1
        }
    }

    private func drainEvents() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: eventsDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let jsonFiles = urls
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        let nowMS = Stamp.now().epochMS
        for url in jsonFiles {
            defer { try? fm.removeItem(at: url) }
            guard let data = try? Data(contentsOf: url),
                  let event = try? decoder.decode(AgentStopEvent.self, from: data) else {
                continue
            }
            if nowMS - event.tsMS > Self.maxAgeMS {
                continue
            }
            onEvent?(event)
        }
    }
}
