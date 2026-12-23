import Foundation

/// Encoding 1: 17 bytes per observation, little endian: UInt32 callback offset in microseconds,
/// UInt8 HID usage (3 accelerometer, 9 gyro), three Int32 axes in original 16.16 format.
/// Offset is relative to the kind-14 event's continuous_ns; epoch_ms is its wall-clock anchor.
/// Divide axes by 65536 for g / degrees per second. These are callback times, not sensor times.
public struct IMUChunk {
    public private(set) var data = Data()
    public private(set) var count = 0
    public init() { data.reserveCapacity(1024) }
    public mutating func append(offsetUS: UInt32, usage: UInt8, x: Int32, y: Int32, z: Int32) {
        precondition(usage == 3 || usage == 9)
        appendLE(offsetUS); data.append(usage)
        appendLE(x); appendLE(y); appendLE(z)
        count += 1
    }
    private mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
}
