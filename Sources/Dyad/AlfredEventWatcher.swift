import Foundation
import DyadCore

/// Zero-CPU event-driven watcher for Alfred workflow usage events written into:
///   ~/Library/Application Support/ActivityTracker/runtime/alfred-events/
/// Uses `DispatchSourceFileSystemObject` (.write/.rename) so idle wakeups and CPU usage are 0.
final class AlfredEventWatcher {
    var onEvent: ((AlfredWorkflowEvent) -> Void)?

    private let eventsDir: URL
    private var dirFD: Int32 = -1
    private var source: DispatchSourceFileSystemObject?
    private let decoder = JSONDecoder()

    /// Retain/ingest events written while ActivityTracker was restarting (up to 7 days old).
    private static let maxAgeMS: Int64 = 7 * 24 * 60 * 60 * 1000

    init(appSupportDirectory: URL) {
        self.eventsDir = appSupportDirectory
            .appendingPathComponent("runtime", isDirectory: true)
            .appendingPathComponent("alfred-events", isDirectory: true)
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
        let eventFiles = urls
            .filter {
                let ext = $0.pathExtension.lowercased()
                return ext == "json" || ext == "jsonl"
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        let nowMS = Stamp.now().epochMS
        for url in eventFiles {
            defer { try? fm.removeItem(at: url) }
            guard let data = try? Data(contentsOf: url) else { continue }
            if url.pathExtension.lowercased() == "jsonl" {
                guard let text = String(data: data, encoding: .utf8) else { continue }
                for line in text.split(whereSeparator: \.isNewline) {
                    guard let lineData = line.data(using: .utf8),
                          let event = try? decoder.decode(AlfredWorkflowEvent.self, from: lineData),
                          nowMS - event.tsMS <= Self.maxAgeMS else { continue }
                    onEvent?(event)
                }
            } else {
                guard let event = try? decoder.decode(AlfredWorkflowEvent.self, from: data),
                      nowMS - event.tsMS <= Self.maxAgeMS else { continue }
                onEvent?(event)
            }
        }
    }
}
