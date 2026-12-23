import Foundation

/// Permission preflights can hang outside AppleScript's timeout. Keep at most
/// one check per target in flight, bound the caller's wait, and reuse late results.
public final class BoundedMetadataCheck {
    private final class Entry {
        var result: Int32?
        var completed: Date?
    }
    private let condition = NSCondition()
    private var entries: [String: Entry] = [:]
    public init() {}

    public func invalidate(_ key: String) {
        condition.lock(); defer { condition.unlock() }
        // Do not launch duplicate workers for a check that is still blocked.
        if entries[key]?.completed != nil { entries[key] = nil }
    }

    public func resolve(_ key: String, timeout: TimeInterval, maxAge: TimeInterval = 60,
                        operation: @escaping () -> Int32) -> Int32? {
        condition.lock(); defer { condition.unlock() }
        if let entry = entries[key], let completed = entry.completed,
           Date().timeIntervalSince(completed) >= maxAge { entries[key] = nil }
        if entries.count > 64 {
            let now = Date()
            entries = entries.filter { _, entry in
                guard let completed = entry.completed else { return true }
                return now.timeIntervalSince(completed) < maxAge
            }
        }
        let entry: Entry
        if let existing = entries[key] { entry = existing }
        else {
            entry = Entry(); entries[key] = entry
            DispatchQueue.global(qos: .utility).async { [self] in
                let result = operation()
                condition.lock()
                entry.result = result; entry.completed = Date()
                condition.broadcast(); condition.unlock()
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while entry.result == nil {
            if !condition.wait(until: deadline) { break }
        }
        return entry.result
    }
}
