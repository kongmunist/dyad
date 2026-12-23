import Foundation

/// Decides when the background archive worker should run next:
/// waits 12 hours after a complete pass, or resumes after 5 minutes when the
/// previous pass hit its wall-clock budget (`incomplete == true`).
public enum ArchiveSchedulePolicy {
    public static let normalInterval: TimeInterval = 12 * 60 * 60
    public static let resumeInterval: TimeInterval = 5 * 60

    public static func shouldRun(
        lastCompletedAt: TimeInterval?,
        incomplete: Bool,
        now: TimeInterval,
        normalInterval: TimeInterval = normalInterval,
        resumeInterval: TimeInterval = resumeInterval
    ) -> Bool {
        guard let lastCompletedAt else { return true }
        let wait = incomplete ? resumeInterval : normalInterval
        return (now - lastCompletedAt) >= wait
    }
}
