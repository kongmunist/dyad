import Foundation
import Darwin

/// Atomically syncs the bundled `dyad-agent-stop-hook` script out of the signed app bundle
/// into `~/.local/bin/dyad-agent-stop-hook` (mode `0755`) whenever missing or outdated,
/// so every Mac pulling Dyad receives stop-hook upgrades automatically.
public enum StopHookInstaller {
    public enum SyncResult: Equatable {
        case upToDate
        case installed
        case updated
        case bundledMissing
        case failed(String)
    }

    public static var defaultDestination: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin/dyad-agent-stop-hook")
    }

    @discardableResult
    public static func syncIfNeeded(
        bundledHook: URL?,
        destination: URL = defaultDestination
    ) -> SyncResult {
        guard let bundledHook, FileManager.default.fileExists(atPath: bundledHook.path) else {
            return .bundledMissing
        }
        let sourceData: Data
        do {
            sourceData = try Data(contentsOf: bundledHook)
        } catch {
            return .failed("read bundled hook failed: \(error.localizedDescription)")
        }
        guard !sourceData.isEmpty else {
            return .failed("bundled hook is empty")
        }

        let fm = FileManager.default
        let existed = fm.fileExists(atPath: destination.path)
        if existed,
           let existingData = try? Data(contentsOf: destination),
           existingData == sourceData {
            // Ensure executable bit is intact even if bytes match.
            let mode = (try? fm.attributesOfItem(atPath: destination.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
            if (mode & 0o111) == 0o111 {
                return .upToDate
            }
            _ = chmod(destination.path, 0o755)
            return .updated
        }

        do {
            let parent = destination.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            let tmp = parent.appendingPathComponent(".dyad-agent-stop-hook.tmp.\(getpid()).\(UUID().uuidString.prefix(8))")
            try sourceData.write(to: tmp, options: [.atomic])
            guard chmod(tmp.path, 0o755) == 0 else {
                try? fm.removeItem(at: tmp)
                return .failed("chmod failed (\(errno))")
            }
            guard rename(tmp.path, destination.path) == 0 else {
                let code = errno
                try? fm.removeItem(at: tmp)
                return .failed("atomic rename failed (\(code))")
            }
            return existed ? .updated : .installed
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
