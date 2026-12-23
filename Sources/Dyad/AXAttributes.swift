import ApplicationServices
import Foundation
import DyadCore

/// Batch IPC when supported; retain per-attribute recovery for older AX providers.
enum AXAttributes {
    static func copy(_ element: AXUIElement, names: [String], deadline: Int64,
                     batched: Bool = true) -> [String: Any] {
        guard Stamp.now().continuousNS < deadline else { return [:] }
        if batched {
            var result: CFArray?
            if AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &result) == .success,
               let values = result as? [Any], values.count == names.count {
                // Unsupported attributes are AXError values; callers accept only the
                // expected String/URL types, just as for individual reads.
                return Dictionary(uniqueKeysWithValues: zip(names, values))
            }
        }
        var values: [String: Any] = [:]
        for name in names {
            guard Stamp.now().continuousNS < deadline else { break }
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success {
                values[name] = value
            }
        }
        return values
    }
}
