import Foundation

public enum TelemetryJSON {
    /// System APIs can return NaN when hardware values are unavailable. Foundation's
    /// JSON writer raises an ObjC exception for those; represent missing values as null.
    public static func encode(_ fields: [String: Any]) -> String? {
        func clean(_ value: Any) -> Any {
            if let object = value as? [String: Any] { return object.mapValues(clean) }
            if let array = value as? [Any] { return array.map(clean) }
            if let number = value as? NSNumber { return number.doubleValue.isFinite ? number : NSNull() }
            if value is String || value is NSNull { return value }
            return NSNull()
        }
        let object = clean(fields)
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), data.count <= 128 * 1024 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
