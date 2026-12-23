import Foundation

/// stdout carries both replies and unsolicited notifications. Preserve partial
/// and coalesced lines; cap each frame so a broken helper cannot grow memory.
public struct MetadataFrames {
    public enum Failure: Error { case oversizedFrame }
    private var pending = Data()
    public init() {}
    public mutating func append(_ data: Data) throws -> [Data] {
        pending.append(data)
        var frames: [Data] = []
        while let end = pending.firstIndex(of: 10) {
            guard pending.distance(from: pending.startIndex, to: end) <= 128 * 1024 else { throw Failure.oversizedFrame }
            frames.append(Data(pending[..<end]))
            pending.removeSubrange(...end)
        }
        guard pending.count <= 128 * 1024 else { throw Failure.oversizedFrame }
        return frames
    }
}
