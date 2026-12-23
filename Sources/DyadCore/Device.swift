import Foundation
import IOKit
import SystemConfiguration

/// Stable identity of the Mac that records a database. The hardware UUID is the key;
/// the human name is informational and may change without moving any data.
public struct DeviceIdentity: Equatable {
    /// IOPlatformUUID (hardware UUID).
    public let uuid: String
    /// Human name: the `deviceName` preference if set, otherwise ComputerName / LocalHostName.
    public let name: String
    public let computerName: String?
    public let localHostName: String?

    public init(uuid: String, name: String, computerName: String? = nil, localHostName: String? = nil) {
        self.uuid = uuid; self.name = name
        self.computerName = computerName; self.localHostName = localHostName
    }

    public static let devicesFolder = "devices"

    public static func current(defaults: UserDefaults = .standard) -> DeviceIdentity {
        let computer = SCDynamicStoreCopyComputerName(nil, nil) as String?
        let host = SCDynamicStoreCopyLocalHostName(nil) as String?
        var uuid = platformUUID()
        if uuid == nil {
            // No hardware UUID (should not happen on a Mac): keep a persistent random one.
            uuid = defaults.string(forKey: "deviceUUIDFallback") ?? UUID().uuidString
            defaults.set(uuid, forKey: "deviceUUIDFallback")
        }
        let preferred = defaults.string(forKey: "deviceName")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = [preferred, computer, host].compactMap { $0 }.first { !$0.isEmpty } ?? "mac"
        return DeviceIdentity(uuid: uuid!, name: name, computerName: computer, localHostName: host)
    }

    static func platformUUID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)
        return value?.takeRetainedValue() as? String
    }

    /// `<name>-<first 8 hex of the hardware UUID>`, e.g. `artemis-220EA510`.
    public var folderSuffix: String { "-" + String(uuid.replacingOccurrences(of: "-", with: "").prefix(8)).uppercased() }
    public var defaultFolderName: String {
        var slug = ""
        for scalar in name.unicodeScalars {
            let allowed = CharacterSet.alphanumerics.contains(scalar) && scalar.isASCII
            slug += allowed ? String(scalar) : "-"
        }
        while slug.contains("--") { slug = slug.replacingOccurrences(of: "--", with: "-") }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return (slug.isEmpty ? "mac" : slug) + folderSuffix
    }

    /// The per-device data folder under `root/devices/`. An existing folder for this hardware
    /// UUID is reused even if the human name has changed since it was created.
    public func directoryName(in root: URL) -> String {
        let parent = root.appendingPathComponent(Self.devicesFolder, isDirectory: true)
        let existing = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        return existing.sorted().first { $0.hasSuffix(folderSuffix) } ?? defaultFolderName
    }
    public func directory(in root: URL) throws -> URL {
        let parent = root.appendingPathComponent(Self.devicesFolder, isDirectory: true)
        for folder in [root, parent] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        return parent.appendingPathComponent(directoryName(in: root), isDirectory: true)
    }
}
