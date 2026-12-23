import CSQLite
import CryptoKit
import Darwin
import Foundation

/// Strictly read-only incremental importer and pure-Swift SEGB v1/v2 + Protobuf parser
/// for Apple Biome Screen Time streams (`~/Library/Biome/streams/restricted/`).
///
/// Captures local and synced remote device (iPhone/iPad/Mac) transitions for:
/// - `App.InFocus` (`local/` and `remote/<device-uuid>/`)
/// - `App.WebUsage` (`local/` and `remote/<device-uuid>/`)
/// - `Device.ScreenLocked` (`local/` and `remote/<device-uuid>/`)
///
/// Stores incremental segment cursors (`biome_segments`) and normalized decoded events
/// (`biome_events_v3` + lookup tables, exposed through the `biome_events` compatibility view)
/// alongside `app_usage` in `<device>/phone/screentime.sqlite` (schema `user_version = 3`).
public enum BiomeScreenTimeArchive {
    /// Seconds between Unix epoch (1970-01-01) and Apple CoreData / Cocoa reference date (2001-01-01).
    public static let coreDataEpochOffset: Double = 978_307_200.0

    /// Streams scanned under `~/Library/Biome/streams/restricted/`.
    public static let targetStreams: [String] = [
        "App.InFocus",
        "App.WebUsage",
        "Device.ScreenLocked",
        "ScreenTime.AppUsage",
        "Media.NowPlaying",
        "Device.Wireless.Bluetooth",
    ]

    public static let defaultRoot: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Biome/streams/restricted", isDirectory: true)

    public static let segbMagic: [UInt8] = [0x53, 0x45, 0x47, 0x42] // "SEGB"

    public struct Report: Codable, Equatable {
        public let status: String
        public let segmentsScanned: Int
        public let segmentsParsed: Int
        public let eventsInserted: Int
        public let remoteEventsInserted: Int
        public let remoteDevices: Int
        public let hasMore: Bool
        public let elapsedMS: Int64

        public init(
            status: String,
            segmentsScanned: Int = 0,
            segmentsParsed: Int = 0,
            eventsInserted: Int = 0,
            remoteEventsInserted: Int = 0,
            remoteDevices: Int = 0,
            hasMore: Bool = false,
            elapsedMS: Int64 = 0
        ) {
            self.status = status
            self.segmentsScanned = segmentsScanned
            self.segmentsParsed = segmentsParsed
            self.eventsInserted = eventsInserted
            self.remoteEventsInserted = remoteEventsInserted
            self.remoteDevices = remoteDevices
            self.hasMore = hasMore
            self.elapsedMS = elapsedMS
        }
    }

    public struct ProbeSegmentSample: Codable, Equatable {
        public let path: String
        public let size: Int64
        public let mtimeMS: Int64
        public let magicHex: String
        public let segbVersion: Int
        public let headerPreviewHex: String
        public let parsedRecords: Int
        public let parsedEvents: Int
        public let sampleEntities: [String]
        public let trailerDiagnostic: String?
    }

    public struct ProbeStreamSummary: Codable, Equatable {
        public let stream: String
        public let exists: Bool
        public let localSegmentCount: Int
        public let remoteDevices: [String: Int]
        public let newestMtimeMS: Int64?
        public let totalParsedEventsInSamples: Int
        public let samples: [ProbeSegmentSample]
    }

    public struct ProbeReport: Codable, Equatable {
        public let status: String
        public let root: String
        public let allStreamDirectories: [String]
        public let streams: [String: ProbeStreamSummary]
        public let remoteStreams: [String: [String: Int]]
        public let elapsedMS: Int64

        public init(
            status: String,
            root: String,
            allStreamDirectories: [String],
            streams: [String: ProbeStreamSummary],
            remoteStreams: [String: [String: Int]] = [:],
            elapsedMS: Int64
        ) {
            self.status = status
            self.root = root
            self.allStreamDirectories = allStreamDirectories
            self.streams = streams
            self.remoteStreams = remoteStreams
            self.elapsedMS = elapsedMS
        }
    }

    public struct SEGBRecord: Equatable {
        public let version: Int
        public let index: Int
        public let offset: Int
        public let state: UInt32
        public let creationTimestamp: Double
        public let endTimestamp: Double?
        public let payload: Data

        public init(
            version: Int,
            index: Int,
            offset: Int,
            state: UInt32,
            creationTimestamp: Double,
            endTimestamp: Double? = nil,
            payload: Data
        ) {
            self.version = version
            self.index = index
            self.offset = offset
            self.state = state
            self.creationTimestamp = creationTimestamp
            self.endTimestamp = endTimestamp
            self.payload = payload
        }
    }

    public struct SEGBParseResult: Equatable {
        public let version: Int
        public let records: [SEGBRecord]
        public let nextOffset: Int
        public let totalEntries: Int
    }

    public struct BiomeEvent: Codable, Equatable {
        public let eventUID: String
        public let stream: String
        public let tsMS: Int64
        public let bundleOrDomain: String
        public let isStarting: Int?
        public let isRemote: Bool
        public let deviceID: String?
        public let extraJSON: String?

        public init(
            eventUID: String,
            stream: String,
            tsMS: Int64,
            bundleOrDomain: String,
            isStarting: Int?,
            isRemote: Bool,
            deviceID: String?,
            extraJSON: String?
        ) {
            self.eventUID = eventUID
            self.stream = stream
            self.tsMS = tsMS
            self.bundleOrDomain = bundleOrDomain
            self.isStarting = isStarting
            self.isRemote = isRemote
            self.deviceID = deviceID
            self.extraJSON = extraJSON
        }
    }

    public struct BiomeInterval: Codable, Equatable {
        public let stream: String
        public let bundleOrDomain: String
        public let isRemote: Bool
        public let deviceID: String?
        public let startMS: Int64
        public let endMS: Int64
        public let durationS: Double
    }

    public enum ProtobufWireValue: Equatable {
        case varint(UInt64)
        case fixed64(UInt64)
        case bytes(Data)
        case fixed32(UInt32)

        public var asDouble: Double? {
            if case .fixed64(let bits) = self { return Double(bitPattern: bits) }
            return nil
        }

        public var asUInt64: UInt64? {
            if case .varint(let v) = self { return v }
            return nil
        }

        public var asBool: Bool? {
            if case .varint(let v) = self { return v != 0 }
            return nil
        }

        public var asUTF8String: String? {
            guard case .bytes(let data) = self, !data.isEmpty else { return nil }
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            // Reject binary blobs containing ASCII control characters (except tab/newline).
            for scalar in text.unicodeScalars {
                let v = scalar.value
                if v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D { return nil }
                if v == 0x7F { return nil }
            }
            return text
        }
    }

    public struct ProtobufField: Equatable {
        public let number: Int
        public let wireType: UInt8
        public let value: ProtobufWireValue
    }

    // MARK: - Timestamp Helpers

    /// Convert Apple CoreData seconds (since 2001-01-01) to Unix epoch milliseconds.
    public static func coreDataSecondsToEpochMS(_ coreDataSeconds: Double) -> Int64 {
        Int64(((coreDataSeconds + coreDataEpochOffset) * 1000.0).rounded())
    }

    /// True if `seconds` falls in a reasonable CoreData timestamp range (2015-01-01 ..< 2045-01-01).
    public static func isPlausibleCoreDataSeconds(_ seconds: Double) -> Bool {
        seconds.isFinite && seconds >= 441_763_200.0 && seconds <= 1_388_534_400.0
    }

    /// True if `seconds` falls in a reasonable Unix timestamp range (2015-01-01 ..< 2045-01-01).
    public static func isPlausibleUnixSeconds(_ seconds: Double) -> Bool {
        seconds.isFinite && seconds >= 1_420_070_400.0 && seconds <= 2_366_841_600.0
    }

    static func timestampToEpochMS(_ value: Double) -> Int64? {
        if isPlausibleCoreDataSeconds(value) {
            return coreDataSecondsToEpochMS(value)
        }
        if isPlausibleUnixSeconds(value) {
            return Int64((value * 1000.0).rounded())
        }
        return nil
    }

    // MARK: - Pure-Swift Protobuf Wire Decoder

    /// Minimal pure-Swift protobuf wire decoder supporting wire types 0, 1, 2, and 5.
    /// Returns `nil` when bytes are truncated or structurally invalid.
    public static func decodeProtobuf(_ data: Data, maxFields: Int = 256) -> [ProtobufField]? {
        if data.isEmpty { return [] }
        var fields: [ProtobufField] = []
        var offset = 0
        let count = data.count

        return data.withUnsafeBytes { rawBuf -> [ProtobufField]? in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return [] }
            while offset < count {
                guard fields.count < maxFields else { return nil }
                guard let (tag, nextOffset) = readVarint(base: base, count: count, offset: offset) else {
                    return nil
                }
                offset = nextOffset
                let wireType = UInt8(tag & 0x07)
                let fieldNumberU64 = tag >> 3
                guard fieldNumberU64 > 0, fieldNumberU64 <= 536_870_911 else { return nil }
                let fieldNumber = Int(fieldNumberU64)

                switch wireType {
                case 0: // Varint
                    guard let (val, afterVal) = readVarint(base: base, count: count, offset: offset) else {
                        return nil
                    }
                    offset = afterVal
                    fields.append(ProtobufField(number: fieldNumber, wireType: wireType, value: .varint(val)))

                case 1: // 64-bit
                    guard offset + 8 <= count else { return nil }
                    let val = readUInt64LE(base: base, offset: offset)
                    offset += 8
                    fields.append(ProtobufField(number: fieldNumber, wireType: wireType, value: .fixed64(val)))

                case 2: // Length-delimited
                    guard let (lenU64, afterLen) = readVarint(base: base, count: count, offset: offset) else {
                        return nil
                    }
                    offset = afterLen
                    guard lenU64 <= UInt64(count - offset) else { return nil }
                    let length = Int(lenU64)
                    let slice = Data(bytes: base.advanced(by: offset), count: length)
                    offset += length
                    fields.append(ProtobufField(number: fieldNumber, wireType: wireType, value: .bytes(slice)))

                case 5: // 32-bit
                    guard offset + 4 <= count else { return nil }
                    let val = readUInt32LE(base: base, offset: offset)
                    offset += 4
                    fields.append(ProtobufField(number: fieldNumber, wireType: wireType, value: .fixed32(val)))

                default:
                    // Unsupported / deprecated wire types (3, 4, 6, 7).
                    return nil
                }
            }
            return fields
        }
    }

    private static func readVarint(base: UnsafePointer<UInt8>, count: Int, offset: Int) -> (UInt64, Int)? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var idx = offset
        while idx < count && shift < 64 {
            let byte = base[idx]
            idx += 1
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 {
                return (result, idx)
            }
            shift += 7
        }
        return nil
    }

    private static func readUInt32LE(base: UnsafePointer<UInt8>, offset: Int) -> UInt32 {
        UInt32(base[offset])
            | (UInt32(base[offset + 1]) << 8)
            | (UInt32(base[offset + 2]) << 16)
            | (UInt32(base[offset + 3]) << 24)
    }

    private static func readUInt64LE(base: UnsafePointer<UInt8>, offset: Int) -> UInt64 {
        let lo = UInt64(readUInt32LE(base: base, offset: offset))
        let hi = UInt64(readUInt32LE(base: base, offset: offset + 4))
        return lo | (hi << 32)
    }

    private static func readDoubleLE(base: UnsafePointer<UInt8>, offset: Int) -> Double {
        Double(bitPattern: readUInt64LE(base: base, offset: offset))
    }

    private static func hasMagic(_ base: UnsafePointer<UInt8>, count: Int, at offset: Int) -> Bool {
        guard offset >= 0, offset + 4 <= count else { return false }
        return base[offset] == segbMagic[0]
            && base[offset + 1] == segbMagic[1]
            && base[offset + 2] == segbMagic[2]
            && base[offset + 3] == segbMagic[3]
    }

    // MARK: - Pure-Swift CRC32 / CRC32C

    private static let crc32Table: [UInt32] = makeCRCTable(polynomial: 0xEDB8_8320)
    private static let crc32cTable: [UInt32] = makeCRCTable(polynomial: 0x82F6_3B78)

    private static func makeCRCTable(polynomial: UInt32) -> [UInt32] {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (polynomial ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }

    public static func crc32(_ data: Data) -> UInt32 {
        computeCRC(data, table: crc32Table)
    }

    public static func crc32c(_ data: Data) -> UInt32 {
        computeCRC(data, table: crc32cTable)
    }

    private static func computeCRC(_ data: Data, table: [UInt32]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { buf in
            for byte in buf {
                let idx = Int((crc ^ UInt32(byte)) & 0xFF)
                crc = table[idx] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    // MARK: - SEGB v1 & SEGB v2 Binary Segment Parser

    /// Detect SEGB format version (`1`, `2`, or `0` when unrecognized).
    public static func detectSEGBVersion(_ data: Data) -> Int {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            let count = data.count
            if hasMagic(base, count: count, at: 52) {
                return 1
            }
            if hasMagic(base, count: count, at: 0) {
                if count >= 32 {
                    // Validate SEGB v2 header + trailers; fall back to v1 if offset-0 magic uses 56-byte v1 layout.
                    if let trailers = parseSEGBv2Trailers(base: base, count: count), !trailers.isEmpty {
                        return 2
                    }
                    if count >= 88 && looksLikeSEGBv1Record(base: base, count: count, offset: 56) {
                        return 1
                    }
                    return 2
                }
            }
            return 0
        }
    }

    /// Parse a Biome SEGB v1 or v2 binary segment file safely without throwing on corrupt trailing frames.
    ///
    /// - Parameter startingCursor:
    ///   - For SEGB v1: byte offset of the next unread record (`>= 56`).
    ///   - For SEGB v2: entry index of the next unread trailer (`0 ..< totalEntries`).
    public static func parseSEGB(_ data: Data, startingCursor: Int = 0) -> SEGBParseResult {
        guard data.count >= 32 else {
            return SEGBParseResult(version: 0, records: [], nextOffset: 0, totalEntries: 0)
        }
        return data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else {
                return SEGBParseResult(version: 0, records: [], nextOffset: 0, totalEntries: 0)
            }
            let count = data.count
            if hasMagic(base, count: count, at: 52) {
                return parseSEGBv1(base: base, count: count, startingOffset: startingCursor)
            }
            if hasMagic(base, count: count, at: 0) {
                if let trailers = parseSEGBv2Trailers(base: base, count: count), !trailers.isEmpty {
                    return parseSEGBv2(base: base, count: count, trailers: trailers, startingIndex: startingCursor)
                }
                if count >= 88 && looksLikeSEGBv1Record(base: base, count: count, offset: 56) {
                    return parseSEGBv1(base: base, count: count, startingOffset: startingCursor)
                }
                return SEGBParseResult(version: 2, records: [], nextOffset: 0, totalEntries: 0)
            }
            return SEGBParseResult(version: 0, records: [], nextOffset: 0, totalEntries: 0)
        }
    }

    /// Peek the first 8 bytes of a Biome segment file to read SEGB v2's `entryCount` header in microseconds.
    /// Returns `nil` if the file is not SEGB v2 (magic `"SEGB"` at byte 0).
    private static func peekSEGBv2HeaderEntryCount(_ url: URL) -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 8), header.count == 8 else { return nil }
        return header.withUnsafeBytes { rawBuf -> Int? in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
            guard hasMagic(base, count: 8, at: 0) else { return nil }
            return Int(readUInt32LE(base: base, offset: 4))
        }
    }

    private static func looksLikeSEGBv1Record(base: UnsafePointer<UInt8>, count: Int, offset: Int) -> Bool {
        guard offset + 32 <= count else { return false }
        let length = Int(readUInt32LE(base: base, offset: offset))
        let state = readUInt32LE(base: base, offset: offset + 4)
        let creation = readDoubleLE(base: base, offset: offset + 8)
        guard state >= 1 && state <= 4 else { return false }
        guard length > 0 && offset + 32 + length <= count else { return false }
        return isPlausibleCoreDataSeconds(creation) || isPlausibleUnixSeconds(creation)
    }

    private static func parseSEGBv1(
        base: UnsafePointer<UInt8>,
        count: Int,
        startingOffset: Int
    ) -> SEGBParseResult {
        let initialOffset = startingOffset >= 56 && startingOffset <= count
            ? ((startingOffset + 7) & ~7)
            : 56
        var offset = initialOffset
        var records: [SEGBRecord] = []
        var recordIndex = 0

        while offset + 32 <= count {
            let payloadLength = Int(readUInt32LE(base: base, offset: offset))
            let state = readUInt32LE(base: base, offset: offset + 4)
            let creationTS = readDoubleLE(base: base, offset: offset + 8)
            let endTS = readDoubleLE(base: base, offset: offset + 16)

            // Preallocated zeroed slack at end of segment file.
            if payloadLength == 0 && state == 0 && creationTS == 0 {
                break
            }
            // Corrupt or truncated frame guard.
            guard payloadLength >= 0, offset + 32 + payloadLength <= count else {
                break
            }
            // State 1 = written; 2 = empty; 3 = deleted; 4 = unknown.
            if state == 1 {
                let payload = Data(bytes: base.advanced(by: offset + 32), count: payloadLength)
                let resolvedEnd: Double? = (endTS != 0 && endTS.isFinite) ? endTS : nil
                records.append(SEGBRecord(
                    version: 1,
                    index: recordIndex,
                    offset: offset,
                    state: state,
                    creationTimestamp: creationTS,
                    endTimestamp: resolvedEnd,
                    payload: payload
                ))
            }
            recordIndex += 1
            let rawNext = offset + 32 + payloadLength
            let alignedNext = (rawNext + 7) & ~7
            if alignedNext <= offset { break }
            offset = min(alignedNext, count)
        }

        return SEGBParseResult(version: 1, records: records, nextOffset: offset, totalEntries: recordIndex)
    }

    private struct SEGBv2Trailer {
        let endOffset: UInt32
        let state: UInt32
        let creationTimestamp: Double
    }

    private static func readSEGBv2Trailer(base: UnsafePointer<UInt8>, at offset: Int) -> SEGBv2Trailer {
        SEGBv2Trailer(
            endOffset: readUInt32LE(base: base, offset: offset),
            state: readUInt32LE(base: base, offset: offset + 4),
            creationTimestamp: readDoubleLE(base: base, offset: offset + 8)
        )
    }

    /// Reads SEGB v2 16-byte trailer table from EOF.
    /// Supports Apple's standard backward-growing trailer table (`EOF - (i + 1) * 16`),
    /// unflushed segments where header `entryCount == 0`, and forward-ordered trailers.
    private static func parseSEGBv2Trailers(base: UnsafePointer<UInt8>, count: Int) -> [SEGBv2Trailer]? {
        guard count >= 32 else { return nil }
        let headerEntryCount = Int(readUInt32LE(base: base, offset: 4))
        let maxPossibleTrailers = (count - 32) / 16

        if headerEntryCount > 0 {
            guard headerEntryCount <= maxPossibleTrailers, headerEntryCount <= 500_000 else {
                return nil
            }
            let trailerRegionStart = count - headerEntryCount * 16
            let maxDataEnd = trailerRegionStart - 32
            guard maxDataEnd >= 0 else { return nil }

            // 1. Standard Apple SEGB v2: trailers grow backward from EOF (entry 0 at EOF - 16).
            // Sealed/rolled-over segments terminate with a sentinel trailer (`state == 4, endOffset == 0`)
            // whose timestamp records the rollover time; accept that sentinel without breaking monotonicity.
            var backward: [SEGBv2Trailer] = []
            backward.reserveCapacity(headerEntryCount)
            var backwardValid = true
            var prevEnd: UInt32 = 0
            for i in 0..<headerEntryCount {
                let off = count - (i + 1) * 16
                let t = readSEGBv2Trailer(base: base, at: off)
                if t.state == 4 && t.endOffset == 0 {
                    backward.append(t)
                    continue
                }
                if Int(t.endOffset) > maxDataEnd || t.endOffset < prevEnd || t.state > 16 {
                    backwardValid = false
                    break
                }
                prevEnd = t.endOffset
                backward.append(t)
            }
            if backwardValid { return backward }

            // 2. Fallback: forward-ordered trailer table starting at `trailerRegionStart`.
            var forward: [SEGBv2Trailer] = []
            forward.reserveCapacity(headerEntryCount)
            var forwardValid = true
            prevEnd = 0
            for i in 0..<headerEntryCount {
                let off = trailerRegionStart + i * 16
                let t = readSEGBv2Trailer(base: base, at: off)
                if t.state == 4 && t.endOffset == 0 {
                    forward.append(t)
                    continue
                }
                if Int(t.endOffset) > maxDataEnd || t.endOffset < prevEnd || t.state > 16 {
                    forwardValid = false
                    break
                }
                prevEnd = t.endOffset
                forward.append(t)
            }
            if forwardValid { return forward }
            return nil
        }

        // Header reports 0 entries: scan backward from EOF in case an active segment has unflushed trailers.
        var scanned: [SEGBv2Trailer] = []
        var prevEnd: UInt32 = 0
        let scanCap = min(maxPossibleTrailers, 100_000)
        for i in 0..<scanCap {
            let off = count - (i + 1) * 16
            let t = readSEGBv2Trailer(base: base, at: off)
            if t.endOffset == 0 && t.state == 0 && t.creationTimestamp == 0 {
                break
            }
            let remainingDataSpace = off - 32
            guard t.state >= 1 && t.state <= 4,
                  Int(t.endOffset) <= remainingDataSpace,
                  t.endOffset >= prevEnd,
                  (isPlausibleCoreDataSeconds(t.creationTimestamp) || isPlausibleUnixSeconds(t.creationTimestamp)) else {
                break
            }
            prevEnd = t.endOffset
            scanned.append(t)
        }
        return scanned
    }

    private static func parseSEGBv2(
        base: UnsafePointer<UInt8>,
        count: Int,
        trailers: [SEGBv2Trailer],
        startingIndex: Int
    ) -> SEGBParseResult {
        let total = trailers.count
        guard total > 0 else {
            return SEGBParseResult(version: 2, records: [], nextOffset: 0, totalEntries: 0)
        }
        let trailerRegionStart = count - total * 16
        let startIdx = (startingIndex > 0 && startingIndex <= total) ? startingIndex : 0
        var prevAlignedEnd: Int = trailers[..<startIdx].last(where: { $0.endOffset > 0 }).map { align4(Int($0.endOffset)) } ?? 0
        var records: [SEGBRecord] = []

        var nextOffset = total
        for idx in startIdx..<total {
            let trailer = trailers[idx]
            // End-of-segment rollover sentinel (`state == 4, endOffset == 0`) carries no data payload.
            if trailer.state == 4 && trailer.endOffset == 0 {
                continue
            }
            let endRel = Int(trailer.endOffset)
            let startAbs = 32 + prevAlignedEnd
            let endAbs = 32 + endRel
            let nextAligned = align4(endRel)
            defer { prevAlignedEnd = max(prevAlignedEnd, nextAligned) }

            guard startAbs >= 32, endAbs >= startAbs, endAbs <= trailerRegionStart else {
                // Incomplete / invalid bounds on a live segment: stop advancing cursor here so it retries later.
                nextOffset = idx
                break
            }
            // Only emit written (state == 1) records.
            guard trailer.state == 1 else { continue }
            let rawSlice = Data(bytes: base.advanced(by: startAbs), count: endAbs - startAbs)
            guard let payload = unwrapSEGBv2Payload(rawSlice) else {
                // Non-zero CRC mismatch (e.g. concurrent in-place mmap write): hold cursor at idx for retry.
                nextOffset = idx
                break
            }
            records.append(SEGBRecord(
                version: 2,
                index: idx,
                offset: startAbs,
                state: trailer.state,
                creationTimestamp: trailer.creationTimestamp,
                endTimestamp: nil,
                payload: payload
            ))
        }

        return SEGBParseResult(version: 2, records: records, nextOffset: nextOffset, totalEntries: total)
    }

    private static func align4(_ value: Int) -> Int {
        (value + 3) & ~3
    }

    /// Apple SEGB v2 prepends an 8-byte inline header (`uint32 crc32`, `uint32 dataVersion`)
    /// to each entry's protobuf payload. Verifies CRC32/CRC32C when present; rejects records
    /// whose inline CRC mismatches (returns `nil` so callers hold the cursor for retry).
    private static func unwrapSEGBv2Payload(_ raw: Data) -> Data? {
        guard raw.count >= 8 else { return raw }
        let (storedCRC, dataVersion) = raw.withUnsafeBytes { buf -> (UInt32, UInt32) in
            let p = buf.bindMemory(to: UInt8.self).baseAddress!
            return (readUInt32LE(base: p, offset: 0), readUInt32LE(base: p, offset: 4))
        }
        let body = Data(raw.dropFirst(8))
        if storedCRC != 0 {
            if crc32(body) == storedCRC || crc32c(body) == storedCRC {
                return body
            }
            // Allow valid headerless raw protobuf (e.g. a field starting with fixed64 zero bytes where
            // bytes 4-7 happen to be <= 64); only reject when `raw` itself is NOT valid protobuf.
            if decodeProtobuf(raw) != nil {
                return raw
            }
            return nil
        }
        // Zeroed CRC with plausible dataVersion and valid protobuf body after 8 bytes.
        let bodyDecoded = decodeProtobuf(body)
        let rawDecoded = decodeProtobuf(raw)
        if dataVersion <= 64 && bodyDecoded != nil {
            return body
        }
        if bodyDecoded != nil && rawDecoded == nil {
            return body
        }
        if rawDecoded != nil {
            return raw
        }
        return body
    }

    // MARK: - Stream Event Extraction

    /// Decode a single SEGB record into a structured `BiomeEvent` for the given stream.
    public static func decodeEvent(
        stream: String,
        record: SEGBRecord,
        segmentFileName: String,
        isRemote: Bool,
        deviceID: String?
    ) -> BiomeEvent? {
        guard let fields = decodeProtobuf(record.payload) else { return nil }
        let recordTSMS = timestampToEpochMS(record.creationTimestamp)
        let scopeTag = isRemote ? (deviceID ?? "remote") : "local"

        switch stream {
        case "App.InFocus":
            return decodeAppInFocus(
                fields: fields,
                record: record,
                recordTSMS: recordTSMS,
                segmentFileName: segmentFileName,
                scopeTag: scopeTag,
                isRemote: isRemote,
                deviceID: deviceID
            )
        case "App.WebUsage":
            return decodeAppWebUsage(
                fields: fields,
                record: record,
                recordTSMS: recordTSMS,
                segmentFileName: segmentFileName,
                scopeTag: scopeTag,
                isRemote: isRemote,
                deviceID: deviceID
            )
        case "Device.ScreenLocked":
            return decodeDeviceScreenLocked(
                fields: fields,
                record: record,
                recordTSMS: recordTSMS,
                segmentFileName: segmentFileName,
                scopeTag: scopeTag,
                isRemote: isRemote,
                deviceID: deviceID
            )
        case "ScreenTime.AppUsage":
            return decodeScreenTimeAppUsage(
                fields: fields,
                record: record,
                recordTSMS: recordTSMS,
                segmentFileName: segmentFileName,
                scopeTag: scopeTag,
                isRemote: isRemote,
                deviceID: deviceID
            )
        case "Media.NowPlaying":
            return decodeMediaNowPlaying(
                fields: fields,
                record: record,
                recordTSMS: recordTSMS,
                segmentFileName: segmentFileName,
                scopeTag: scopeTag,
                isRemote: isRemote,
                deviceID: deviceID
            )
        case "Device.Wireless.Bluetooth":
            return decodeDeviceBluetooth(
                fields: fields,
                record: record,
                recordTSMS: recordTSMS,
                segmentFileName: segmentFileName,
                scopeTag: scopeTag,
                isRemote: isRemote,
                deviceID: deviceID
            )
        default:
            return nil
        }
    }

    private static func decodeAppInFocus(
        fields: [ProtobufField],
        record: SEGBRecord,
        recordTSMS: Int64?,
        segmentFileName: String,
        scopeTag: String,
        isRemote: Bool,
        deviceID: String?
    ) -> BiomeEvent? {
        var launchReason: String?
        var appType: UInt64?
        var starting: Int?
        var protoTSMS: Int64?
        var duration: Double?
        var bundleID: String?
        var parentBundleID: String?
        var shortVersion: String?

        for field in fields {
            switch field.number {
            case 1:
                if let s = field.value.asUTF8String, !s.isEmpty { launchReason = s }
            case 2:
                if let v = field.value.asUInt64 { appType = v }
            case 3:
                if let b = field.value.asBool { starting = b ? 1 : 0 }
            case 4:
                if let d = field.value.asDouble, let ms = timestampToEpochMS(d) { protoTSMS = ms }
            case 5:
                if let d = field.value.asDouble, d.isFinite, d >= 0, d < 86_400 * 30 { duration = d }
            case 6:
                if let s = field.value.asUTF8String, !s.isEmpty { bundleID = s }
            case 7:
                if let s = field.value.asUTF8String, !s.isEmpty { parentBundleID = s }
            case 9:
                if let s = field.value.asUTF8String, !s.isEmpty { shortVersion = s }
            default:
                break
            }
        }

        // Heuristic fallback for reverse-DNS bundle ID if field 6 was shifted or nested.
        if bundleID == nil || !looksLikeBundleID(bundleID!) {
            let allStrings = collectStrings(from: fields, depth: 0)
            if let fallback = allStrings.first(where: looksLikeBundleID) {
                bundleID = fallback
            }
        }
        // Heuristic fallback for timestamp if field 4 was absent.
        if protoTSMS == nil {
            for field in fields {
                if let d = field.value.asDouble, let ms = timestampToEpochMS(d) {
                    protoTSMS = ms
                    break
                }
            }
        }

        guard let resolvedBundle = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !resolvedBundle.isEmpty,
              let tsMS = protoTSMS ?? recordTSMS else {
            return nil
        }

        // In proto3, `starting = false` is omitted on the wire when bundleID is present.
        let resolvedStarting = starting ?? 0

        var extra: [String: Any] = ["segb_version": record.version]
        if let launchReason { extra["launch_reason"] = launchReason }
        if let appType { extra["type"] = appType }
        if let duration { extra["duration_s"] = duration }
        if let parentBundleID { extra["parent_bundle_id"] = parentBundleID }
        if let shortVersion { extra["short_version"] = shortVersion }

        let locTag = record.version == 1 ? "o\(record.offset)" : "i\(record.index)"
        let uid = "App.InFocus|\(scopeTag)|\(segmentFileName)|\(locTag)|\(tsMS)"
        return BiomeEvent(
            eventUID: uid,
            stream: "App.InFocus",
            tsMS: tsMS,
            bundleOrDomain: resolvedBundle,
            isStarting: resolvedStarting,
            isRemote: isRemote,
            deviceID: deviceID,
            extraJSON: TelemetryJSON.encode(extra)
        )
    }

    private static func decodeAppWebUsage(
        fields: [ProtobufField],
        record: SEGBRecord,
        recordTSMS: Int64?,
        segmentFileName: String,
        scopeTag: String,
        isRemote: Bool,
        deviceID: String?
    ) -> BiomeEvent? {
        var protoTSMS: Int64?
        var usageState: UInt64?
        var webpageURL: String?
        var webDomain: String?
        var applicationID: String?
        var isUsageTrusted: Bool?

        for field in fields {
            switch field.number {
            case 2:
                if let d = field.value.asDouble, let ms = timestampToEpochMS(d) { protoTSMS = ms }
            case 3:
                if let v = field.value.asUInt64 { usageState = v }
            case 4:
                if let s = field.value.asUTF8String, !s.isEmpty { webpageURL = s }
            case 5:
                if let s = field.value.asUTF8String, !s.isEmpty { webDomain = s }
            case 6:
                if let s = field.value.asUTF8String, !s.isEmpty { applicationID = s }
            case 8:
                if let b = field.value.asBool { isUsageTrusted = b }
            default:
                break
            }
        }

        let allStrings = collectStrings(from: fields, depth: 0)
        if webpageURL == nil {
            webpageURL = allStrings.first(where: { $0.hasPrefix("http://") || $0.hasPrefix("https://") })
        }
        if applicationID == nil {
            applicationID = allStrings.first(where: looksLikeBundleID)
        }
        if webDomain == nil, let webpageURL, let host = URL(string: webpageURL)?.host, !host.isEmpty {
            webDomain = host
        }
        if webDomain == nil {
            webDomain = allStrings.first(where: { s in
                !looksLikeBundleID(s) && !s.contains("://") && !s.contains(" ") && s.contains(".")
            })
        }
        if protoTSMS == nil {
            for field in fields {
                if let d = field.value.asDouble, let ms = timestampToEpochMS(d) {
                    protoTSMS = ms
                    break
                }
            }
        }

        let resolvedEntity = (webDomain ?? webpageURL.flatMap { URL(string: $0)?.host } ?? applicationID)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let entity = resolvedEntity, !entity.isEmpty, let tsMS = protoTSMS ?? recordTSMS else {
            return nil
        }

        // BMAppWebUsage usageState: 1 = inUse/starting, 2 = notInUse/ending, 0 = unknown/false.
        let isStarting: Int?
        if let state = usageState {
            isStarting = (state == 1) ? 1 : 0
        } else {
            isStarting = nil
        }

        var extra: [String: Any] = ["segb_version": record.version]
        if let webpageURL { extra["webpage_url"] = webpageURL }
        if let applicationID { extra["application_id"] = applicationID }
        if let usageState { extra["usage_state"] = usageState }
        if let isUsageTrusted { extra["is_usage_trusted"] = isUsageTrusted }

        let locTag = record.version == 1 ? "o\(record.offset)" : "i\(record.index)"
        let uid = "App.WebUsage|\(scopeTag)|\(segmentFileName)|\(locTag)|\(tsMS)"
        return BiomeEvent(
            eventUID: uid,
            stream: "App.WebUsage",
            tsMS: tsMS,
            bundleOrDomain: entity,
            isStarting: isStarting,
            isRemote: isRemote,
            deviceID: deviceID,
            extraJSON: TelemetryJSON.encode(extra)
        )
    }

    private static func decodeDeviceScreenLocked(
        fields: [ProtobufField],
        record: SEGBRecord,
        recordTSMS: Int64?,
        segmentFileName: String,
        scopeTag: String,
        isRemote: Bool,
        deviceID: String?
    ) -> BiomeEvent? {
        var starting: Int?
        var protoTSMS: Int64?

        for field in fields {
            if field.number == 1, let b = field.value.asBool {
                starting = b ? 1 : 0
            }
            if protoTSMS == nil, let d = field.value.asDouble, let ms = timestampToEpochMS(d) {
                protoTSMS = ms
            }
        }
        guard let tsMS = protoTSMS ?? recordTSMS else { return nil }
        // In proto3, `starting = false` (unlocked) serializes as empty payload.
        let resolvedStarting = starting ?? 0
        let extra: [String: Any] = ["segb_version": record.version]
        let locTag = record.version == 1 ? "o\(record.offset)" : "i\(record.index)"
        let uid = "Device.ScreenLocked|\(scopeTag)|\(segmentFileName)|\(locTag)|\(tsMS)"
        return BiomeEvent(
            eventUID: uid,
            stream: "Device.ScreenLocked",
            tsMS: tsMS,
            bundleOrDomain: "device.screen_locked",
            isStarting: resolvedStarting,
            isRemote: isRemote,
            deviceID: deviceID,
            extraJSON: TelemetryJSON.encode(extra)
        )
    }

    private static func decodeScreenTimeAppUsage(
        fields: [ProtobufField],
        record: SEGBRecord,
        recordTSMS: Int64?,
        segmentFileName: String,
        scopeTag: String,
        isRemote: Bool,
        deviceID: String?
    ) -> BiomeEvent? {
        var starting: Int?
        var protoTSMS: Int64?
        var bundleID: String?

        for field in fields {
            switch field.number {
            case 1:
                if let b = field.value.asBool { starting = b ? 1 : 0 }
            case 2:
                if let d = field.value.asDouble, let ms = timestampToEpochMS(d) { protoTSMS = ms }
            case 3:
                if let s = field.value.asUTF8String, !s.isEmpty { bundleID = s }
            default:
                break
            }
        }
        if bundleID == nil || !looksLikeBundleID(bundleID!) {
            let allStrings = collectStrings(from: fields, depth: 0)
            if let fallback = allStrings.first(where: looksLikeBundleID) {
                bundleID = fallback
            }
        }
        guard let resolvedBundle = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !resolvedBundle.isEmpty,
              let tsMS = protoTSMS ?? recordTSMS else {
            return nil
        }
        let resolvedStarting = starting ?? 0
        let extra: [String: Any] = ["segb_version": record.version]
        let locTag = record.version == 1 ? "o\(record.offset)" : "i\(record.index)"
        let uid = "ScreenTime.AppUsage|\(scopeTag)|\(segmentFileName)|\(locTag)|\(tsMS)"
        return BiomeEvent(
            eventUID: uid,
            stream: "ScreenTime.AppUsage",
            tsMS: tsMS,
            bundleOrDomain: resolvedBundle,
            isStarting: resolvedStarting,
            isRemote: isRemote,
            deviceID: deviceID,
            extraJSON: TelemetryJSON.encode(extra)
        )
    }

    private static func decodeMediaNowPlaying(
        fields: [ProtobufField],
        record: SEGBRecord,
        recordTSMS: Int64?,
        segmentFileName: String,
        scopeTag: String,
        isRemote: Bool,
        deviceID: String?
    ) -> BiomeEvent? {
        var uniqueID: String?
        var protoTSMS: Int64?
        var playbackState: UInt64?
        var album: String?
        var artist: String?
        var duration: UInt64?
        var genre: String?
        var title: String?
        var elapsed: UInt64?
        var mediaType: String?
        var isAirPlayVideo: Bool?
        var outputDevices: [String] = []
        var bundleID: String?
        var isRemoteControl: Bool?
        var itemMediaType: UInt64?
        var isAirPlayActive: Bool?

        for field in fields {
            switch field.number {
            case 1:
                if let s = field.value.asUTF8String, !s.isEmpty { uniqueID = s }
            case 2:
                if let d = field.value.asDouble, let ms = timestampToEpochMS(d) { protoTSMS = ms }
            case 3:
                if let v = field.value.asUInt64 { playbackState = v }
            case 4:
                if let s = field.value.asUTF8String, !s.isEmpty { album = s }
            case 5:
                if let s = field.value.asUTF8String, !s.isEmpty { artist = s }
            case 6:
                if let v = field.value.asUInt64 { duration = v }
            case 7:
                if let s = field.value.asUTF8String, !s.isEmpty { genre = s }
            case 8:
                if let s = field.value.asUTF8String, !s.isEmpty { title = s }
            case 9:
                if let v = field.value.asUInt64 { elapsed = v }
            case 10:
                if let s = field.value.asUTF8String, !s.isEmpty { mediaType = s }
            case 13:
                if let b = field.value.asBool { isAirPlayVideo = b }
            case 14:
                if case .bytes(let subData) = field.value,
                   let subFields = decodeProtobuf(subData, maxFields: 16) {
                    for sf in subFields where sf.number == 3 {
                        if let devID = sf.value.asUTF8String, !devID.isEmpty, !outputDevices.contains(devID) {
                            outputDevices.append(devID)
                        }
                    }
                }
            case 15:
                if let s = field.value.asUTF8String, !s.isEmpty { bundleID = s }
            case 19:
                if let b = field.value.asBool { isRemoteControl = b }
            case 20:
                if let v = field.value.asUInt64 { itemMediaType = v }
            case 22:
                if let b = field.value.asBool { isAirPlayActive = b }
            default:
                break
            }
        }

        guard let tsMS = protoTSMS ?? recordTSMS else { return nil }
        let entity = (bundleID ?? title ?? artist ?? uniqueID)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let resolvedEntity = entity, !resolvedEntity.isEmpty else { return nil }

        // BMMediaNowPlaying playbackState: 1 = playing, 2 = paused, 3 = stopped, 4 = interrupted, 5 = seeking.
        let isStarting: Int?
        let stateName: String?
        if let st = playbackState {
            isStarting = (st == 1) ? 1 : 0
            switch st {
            case 1: stateName = "playing"
            case 2: stateName = "paused"
            case 3: stateName = "stopped"
            case 4: stateName = "interrupted"
            case 5: stateName = "seeking"
            default: stateName = "unknown"
            }
        } else {
            isStarting = nil
            stateName = nil
        }

        var extra: [String: Any] = ["segb_version": record.version]
        if let playbackState { extra["playback_state_code"] = playbackState }
        if let stateName { extra["playback_state"] = stateName }
        if let title { extra["title"] = title }
        if let artist { extra["artist"] = artist }
        if let album { extra["album"] = album }
        if let genre { extra["genre"] = genre }
        if let duration, duration <= 86_400 * 7 { extra["duration_s"] = duration }
        if let elapsed, elapsed <= 86_400 * 7 { extra["elapsed_s"] = elapsed }
        if let mediaType { extra["media_type"] = mediaType }
        if let itemMediaType { extra["item_media_type"] = itemMediaType }
        if let isAirPlayActive { extra["is_airplay_active"] = isAirPlayActive }
        if let isAirPlayVideo { extra["is_airplay_video"] = isAirPlayVideo }
        if let isRemoteControl { extra["is_remote_control"] = isRemoteControl }
        if !outputDevices.isEmpty { extra["output_devices"] = outputDevices }

        let locTag = record.version == 1 ? "o\(record.offset)" : "i\(record.index)"
        let uid = "Media.NowPlaying|\(scopeTag)|\(segmentFileName)|\(locTag)|\(tsMS)"
        return BiomeEvent(
            eventUID: uid,
            stream: "Media.NowPlaying",
            tsMS: tsMS,
            bundleOrDomain: resolvedEntity,
            isStarting: isStarting,
            isRemote: isRemote,
            deviceID: deviceID,
            extraJSON: TelemetryJSON.encode(extra)
        )
    }

    private static func decodeDeviceBluetooth(
        fields: [ProtobufField],
        record: SEGBRecord,
        recordTSMS: Int64?,
        segmentFileName: String,
        scopeTag: String,
        isRemote: Bool,
        deviceID: String?
    ) -> BiomeEvent? {
        var address: String?
        var name: String?
        var productID: Int64?
        var starting: Int?
        var deviceType: UInt64?
        var batteryCase: Int64?
        var batteryRight: Int64?
        var batteryLeft: Int64?
        var appleAudioDevice: Bool?
        var userWearing: Bool?
        var vendorID: UInt64?

        for field in fields {
            switch field.number {
            case 1:
                if let s = field.value.asUTF8String, !s.isEmpty { address = s }
            case 2:
                if let s = field.value.asUTF8String, !s.isEmpty { name = s }
            case 3:
                if let v = field.value.asUInt64 { productID = Int64(Int32(bitPattern: UInt32(truncatingIfNeeded: v))) }
            case 4:
                if let b = field.value.asBool { starting = b ? 1 : 0 }
            case 5:
                if let v = field.value.asUInt64 { deviceType = v }
            case 6:
                if let v = field.value.asUInt64 { batteryCase = Int64(Int32(bitPattern: UInt32(truncatingIfNeeded: v))) }
            case 7:
                if let v = field.value.asUInt64 { batteryRight = Int64(Int32(bitPattern: UInt32(truncatingIfNeeded: v))) }
            case 8:
                if let v = field.value.asUInt64 { batteryLeft = Int64(Int32(bitPattern: UInt32(truncatingIfNeeded: v))) }
            case 9:
                if let b = field.value.asBool { appleAudioDevice = b }
            case 10:
                if let b = field.value.asBool { userWearing = b }
            case 11:
                if let v = field.value.asUInt64 { vendorID = v }
            default:
                break
            }
        }

        guard let tsMS = recordTSMS else { return nil }
        let entity = (name ?? address)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let resolvedEntity = entity, !resolvedEntity.isEmpty else { return nil }

        // In proto3, `starting = false` (disconnected) is omitted on the wire.
        let resolvedStarting = starting ?? 0

        var extra: [String: Any] = ["segb_version": record.version]
        if let address { extra["address"] = address }
        if let name, resolvedEntity != name { extra["name"] = name }
        if let productID { extra["product_id"] = productID }
        if let vendorID { extra["vendor_id"] = vendorID }
        if let deviceType { extra["device_type"] = deviceType }
        if let appleAudioDevice { extra["apple_audio_device"] = appleAudioDevice }
        if let userWearing { extra["user_wearing"] = userWearing }
        if let batteryCase, (0...100).contains(batteryCase) { extra["battery_case"] = batteryCase }
        if let batteryLeft, (0...100).contains(batteryLeft) { extra["battery_left"] = batteryLeft }
        if let batteryRight, (0...100).contains(batteryRight) { extra["battery_right"] = batteryRight }

        let locTag = record.version == 1 ? "o\(record.offset)" : "i\(record.index)"
        let uid = "Device.Wireless.Bluetooth|\(scopeTag)|\(segmentFileName)|\(locTag)|\(tsMS)"
        return BiomeEvent(
            eventUID: uid,
            stream: "Device.Wireless.Bluetooth",
            tsMS: tsMS,
            bundleOrDomain: resolvedEntity,
            isStarting: resolvedStarting,
            isRemote: isRemote,
            deviceID: deviceID,
            extraJSON: TelemetryJSON.encode(extra)
        )
    }

    private static func collectStrings(from fields: [ProtobufField], depth: Int) -> [String] {
        guard depth <= 3 else { return [] }
        var result: [String] = []
        for field in fields {
            if case .bytes(let data) = field.value {
                if let str = field.value.asUTF8String, !str.isEmpty {
                    result.append(str)
                } else if depth < 3, data.count >= 2, let nested = decodeProtobuf(data, maxFields: 64) {
                    result.append(contentsOf: collectStrings(from: nested, depth: depth + 1))
                }
            }
        }
        return result
    }

    static func looksLikeBundleID(_ text: String) -> Bool {
        guard text.count >= 5, text.count <= 160 else { return false }
        guard !text.contains(" "), !text.contains("/"), !text.contains(":") else { return false }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty }) else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard parts.allSatisfy({ part in part.unicodeScalars.allSatisfy { allowed.contains($0) } }) else {
            return false
        }
        // Reject version strings like "8.25.0" or "1.1.35" whose components are purely numeric.
        let hasASCIILetter = text.unicodeScalars.contains { ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122) }
        guard hasASCIILetter else { return false }
        guard let firstScalar = parts[0].unicodeScalars.first,
              (firstScalar.value >= 65 && firstScalar.value <= 90) || (firstScalar.value >= 97 && firstScalar.value <= 122) else {
            return false
        }
        let first = parts[0].lowercased()
        let knownPrefixes: Set<String> = [
            "com", "org", "io", "net", "app", "co", "dev", "ai", "local", "me", "us", "uk", "de", "ch", "jp", "edu", "gov", "tv", "fm", "gg", "so", "sh", "md"
        ]
        return knownPrefixes.contains(first) || parts.count >= 3
    }

    // MARK: - Interval Derivation

    /// Pair consecutive `isStarting == 1` → `isStarting == 0` transitions into intervals per stream/device/entity.
    public static func deriveIntervals(
        from events: [BiomeEvent],
        maxDurationSeconds: Double = 24 * 3600
    ) -> [BiomeInterval] {
        struct Key: Hashable {
            let stream: String
            let isRemote: Bool
            let deviceID: String
            let bundleOrDomain: String
        }
        let sorted = events.sorted { lhs, rhs in
            if lhs.tsMS != rhs.tsMS { return lhs.tsMS < rhs.tsMS }
            return lhs.eventUID < rhs.eventUID
        }
        var openStarts: [Key: Int64] = [:]
        var intervals: [BiomeInterval] = []

        for event in sorted {
            guard let starting = event.isStarting else { continue }
            let key = Key(
                stream: event.stream,
                isRemote: event.isRemote,
                deviceID: event.deviceID ?? "",
                bundleOrDomain: event.bundleOrDomain
            )
            if starting == 1 {
                openStarts[key] = event.tsMS
            } else if starting == 0, let startMS = openStarts.removeValue(forKey: key) {
                let deltaMS = event.tsMS - startMS
                guard deltaMS >= 0 else { continue }
                let durationS = Double(deltaMS) / 1000.0
                guard durationS <= maxDurationSeconds else { continue }
                intervals.append(BiomeInterval(
                    stream: event.stream,
                    bundleOrDomain: event.bundleOrDomain,
                    isRemote: event.isRemote,
                    deviceID: event.deviceID,
                    startMS: startMS,
                    endMS: event.tsMS,
                    durationS: durationS
                ))
            }
        }
        return intervals
    }

    // MARK: - Segment Discovery

    private struct DiscoveredSegment {
        let stream: String
        let relativePath: String
        let fileURL: URL
        let fileName: String
        let isRemote: Bool
        let deviceID: String?
        let size: Int64
        let mtimeNS: Int64
    }

    private enum DiscoveryResult {
        case ok(allStreamDirs: [String], segments: [DiscoveredSegment])
        case sourceMissing
        case permissionDenied
    }

    private static func isPermissionError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && (ns.code == NSFileReadNoPermissionError || ns.code == 257) {
            return true
        }
        if ns.domain == NSPOSIXErrorDomain && (ns.code == Int(EACCES) || ns.code == Int(EPERM)) {
            return true
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isPermissionError(underlying)
        }
        return false
    }

    private static func statSegment(_ url: URL) -> (size: Int64, mtimeNS: Int64)? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        let mtimeNS = Int64(st.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_mtimespec.tv_nsec)
        return (Int64(st.st_size), mtimeNS)
    }

    private static func shouldSkipSegmentFile(_ name: String) -> Bool {
        if name.isEmpty || name.hasPrefix(".") { return true }
        let lower = name.lowercased()
        return lower == "lock" || lower == "tombstone" || lower == "metadata" || lower.hasSuffix(".lock")
    }

    private static func discoverSegments(root: URL, streams: [String]) -> DiscoveryResult {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir) else {
            // Check if permission error on parent directory masked existence.
            if access(root.path, R_OK) != 0 && (errno == EACCES || errno == EPERM) {
                return .permissionDenied
            }
            return .sourceMissing
        }
        guard isDir.boolValue else { return .sourceMissing }

        let topNames: [String]
        do {
            topNames = try fm.contentsOfDirectory(atPath: root.path).sorted()
        } catch {
            return isPermissionError(error) ? .permissionDenied : .sourceMissing
        }

        var segments: [DiscoveredSegment] = []
        var sawPermissionDenied = false

        for stream in streams {
            let streamDir = root.appendingPathComponent(stream, isDirectory: true)
            var streamIsDir: ObjCBool = false
            guard fm.fileExists(atPath: streamDir.path, isDirectory: &streamIsDir), streamIsDir.boolValue else {
                continue
            }

            // 1. local/
            let localDir = streamDir.appendingPathComponent("local", isDirectory: true)
            if fm.fileExists(atPath: localDir.path) {
                do {
                    let files = try fm.contentsOfDirectory(atPath: localDir.path).sorted()
                    for name in files where !shouldSkipSegmentFile(name) {
                        let url = localDir.appendingPathComponent(name)
                        guard let st = statSegment(url), st.size >= 32 else { continue }
                        segments.append(DiscoveredSegment(
                            stream: stream,
                            relativePath: "\(stream)/local/\(name)",
                            fileURL: url,
                            fileName: name,
                            isRemote: false,
                            deviceID: nil,
                            size: st.size,
                            mtimeNS: st.mtimeNS
                        ))
                    }
                } catch {
                    if isPermissionError(error) { sawPermissionDenied = true }
                }
            }

            // 2. remote/<device-uuid>/
            let remoteDir = streamDir.appendingPathComponent("remote", isDirectory: true)
            if fm.fileExists(atPath: remoteDir.path) {
                do {
                    let deviceEntries = try fm.contentsOfDirectory(atPath: remoteDir.path).sorted()
                    for deviceID in deviceEntries where !deviceID.hasPrefix(".") && deviceID.lowercased() != "tombstone" {
                        let deviceDir = remoteDir.appendingPathComponent(deviceID, isDirectory: true)
                        var devIsDir: ObjCBool = false
                        guard fm.fileExists(atPath: deviceDir.path, isDirectory: &devIsDir), devIsDir.boolValue else {
                            continue
                        }
                        do {
                            let files = try fm.contentsOfDirectory(atPath: deviceDir.path).sorted()
                            for name in files where !shouldSkipSegmentFile(name) {
                                let url = deviceDir.appendingPathComponent(name)
                                guard let st = statSegment(url), st.size >= 32 else { continue }
                                segments.append(DiscoveredSegment(
                                    stream: stream,
                                    relativePath: "\(stream)/remote/\(deviceID)/\(name)",
                                    fileURL: url,
                                    fileName: name,
                                    isRemote: true,
                                    deviceID: deviceID,
                                    size: st.size,
                                    mtimeNS: st.mtimeNS
                                ))
                            }
                        } catch {
                            if isPermissionError(error) { sawPermissionDenied = true }
                        }
                    }
                } catch {
                    if isPermissionError(error) { sawPermissionDenied = true }
                }
            }
        }

        if segments.isEmpty && sawPermissionDenied {
            return .permissionDenied
        }
        return .ok(allStreamDirs: topNames, segments: segments)
    }

    // MARK: - Read-Only Probe (--probe-biome)

    /// Strictly read-only diagnostic summary of `~/Library/Biome/streams/restricted/`.
    public static func probe(
        root: URL = defaultRoot,
        streams: [String] = targetStreams,
        maxSamplesPerStream: Int = 3
    ) -> ProbeReport {
        let started = DispatchTime.now().uptimeNanoseconds
        func elapsedMS() -> Int64 {
            Int64((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
        }

        switch discoverSegments(root: root, streams: streams) {
        case .sourceMissing:
            return ProbeReport(
                status: "source_missing",
                root: root.path,
                allStreamDirectories: [],
                streams: [:],
                elapsedMS: elapsedMS()
            )
        case .permissionDenied:
            return ProbeReport(
                status: "full_disk_access_required",
                root: root.path,
                allStreamDirectories: [],
                streams: [:],
                elapsedMS: elapsedMS()
            )
        case .ok(let allDirs, let segments):
            let allDirSet = Set(allDirs)
            var summaries: [String: ProbeStreamSummary] = [:]
            for stream in streams {
                let matching = segments.filter { $0.stream == stream }
                let localCount = matching.filter { !$0.isRemote }.count
                var remoteCounts: [String: Int] = [:]
                for seg in matching where seg.isRemote {
                    remoteCounts[seg.deviceID ?? "unknown", default: 0] += 1
                }
                let newestMtimeMS = matching.map { $0.mtimeNS / 1_000_000 }.max()

                // Inspect newest segments (prefer including at least one remote segment if present).
                let sortedByMtime = matching.sorted { $0.mtimeNS > $1.mtimeNS }
                var chosen: [DiscoveredSegment] = Array(sortedByMtime.prefix(maxSamplesPerStream))
                if let newestRemote = sortedByMtime.first(where: { $0.isRemote }),
                   !chosen.contains(where: { $0.relativePath == newestRemote.relativePath }) {
                    if chosen.count >= maxSamplesPerStream && !chosen.isEmpty {
                        chosen[chosen.count - 1] = newestRemote
                    } else {
                        chosen.append(newestRemote)
                    }
                }

                var sampleResults: [ProbeSegmentSample] = []
                var totalSampleEvents = 0
                for seg in chosen {
                    guard let data = try? Data(contentsOf: seg.fileURL, options: .mappedIfSafe) else { continue }
                    let version = detectSEGBVersion(data)
                    let magicSlice: Data
                    if version == 1 && data.count >= 56 && data[52..<56].elementsEqual(segbMagic) {
                        magicSlice = data[52..<56]
                    } else {
                        magicSlice = data.prefix(4)
                    }
                    let parsed = parseSEGB(data)
                    var decodedEntities: [String] = []
                    var seenEntities: Set<String> = []
                    var decodedCount = 0
                    for rec in parsed.records {
                        if let ev = decodeEvent(
                            stream: stream,
                            record: rec,
                            segmentFileName: seg.fileName,
                            isRemote: seg.isRemote,
                            deviceID: seg.deviceID
                        ) {
                            decodedCount += 1
                            if seenEntities.count < 8 && seenEntities.insert(ev.bundleOrDomain).inserted {
                                decodedEntities.append(ev.bundleOrDomain)
                            }
                        }
                    }
                    totalSampleEvents += decodedCount
                    sampleResults.append(ProbeSegmentSample(
                        path: seg.relativePath,
                        size: seg.size,
                        mtimeMS: seg.mtimeNS / 1_000_000,
                        magicHex: hexString(magicSlice),
                        segbVersion: version,
                        headerPreviewHex: hexString(data.prefix(64)),
                        parsedRecords: parsed.records.count,
                        parsedEvents: decodedCount,
                        sampleEntities: decodedEntities,
                        trailerDiagnostic: parsed.records.isEmpty ? diagnoseSEGBv2Trailers(data) : nil
                    ))
                }

                summaries[stream] = ProbeStreamSummary(
                    stream: stream,
                    exists: allDirSet.contains(stream),
                    localSegmentCount: localCount,
                    remoteDevices: remoteCounts,
                    newestMtimeMS: newestMtimeMS,
                    totalParsedEventsInSamples: totalSampleEvents,
                    samples: sampleResults
                )
            }

            // Scan all restricted stream directories for any non-empty `remote/<device-uuid>/` folders
            // so diagnostics surface every stream Apple actually syncs from iPhone/iPad/remote Macs.
            var remoteStreams: [String: [String: Int]] = [:]
            let fm = FileManager.default
            for dirName in allDirs {
                let remoteDir = root.appendingPathComponent(dirName, isDirectory: true)
                    .appendingPathComponent("remote", isDirectory: true)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: remoteDir.path, isDirectory: &isDir), isDir.boolValue,
                      let deviceDirs = try? fm.contentsOfDirectory(atPath: remoteDir.path) else {
                    continue
                }
                var perDevice: [String: Int] = [:]
                for devName in deviceDirs where !devName.hasPrefix(".") {
                    let devURL = remoteDir.appendingPathComponent(devName, isDirectory: true)
                    var devIsDir: ObjCBool = false
                    guard fm.fileExists(atPath: devURL.path, isDirectory: &devIsDir), devIsDir.boolValue,
                          let files = try? fm.contentsOfDirectory(atPath: devURL.path) else {
                        continue
                    }
                    let segCount = files.filter { name in
                        guard !shouldSkipSegmentFile(name) else { return false }
                        let st = statSegment(devURL.appendingPathComponent(name))
                        return (st?.size ?? 0) >= 32
                    }.count
                    if segCount > 0 {
                        perDevice[devName] = segCount
                    }
                }
                if !perDevice.isEmpty {
                    remoteStreams[dirName] = perDevice
                }
            }

            return ProbeReport(
                status: "ok",
                root: root.path,
                allStreamDirectories: Array(allDirs.prefix(200)),
                streams: summaries,
                remoteStreams: remoteStreams,
                elapsedMS: elapsedMS()
            )
        }
    }

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func diagnoseSEGBv2Trailers(_ data: Data) -> String {
        let count = data.count
        guard count >= 48 else { return "too_small(\(count))" }
        return data.withUnsafeBytes { rawBuf -> String in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return "no_base" }
            let n = Int(readUInt32LE(base: base, offset: 4))
            let maxPossible = (count - 32) / 16
            let trailerStart = count - n * 16
            let maxDataEnd = trailerStart - 32
            var parts: [String] = ["count=\(count)", "hdrN=\(n)", "maxPossible=\(maxPossible)", "maxDataEnd=\(maxDataEnd)"]
            if n > 0 && n <= maxPossible {
                var prevEnd: UInt32 = 0
                for i in 0..<n {
                    let off = count - (i + 1) * 16
                    let t = readSEGBv2Trailer(base: base, at: off)
                    if Int(t.endOffset) > maxDataEnd || t.endOffset < prevEnd || t.state > 16 {
                        parts.append("backFail@\(i):end=\(t.endOffset),prev=\(prevEnd),state=\(t.state),ts=\(t.creationTimestamp)")
                        // Also show neighboring trailers
                        for j in max(0, i - 1)...min(n - 1, i + 2) {
                            let jo = count - (j + 1) * 16
                            let jt = readSEGBv2Trailer(base: base, at: jo)
                            parts.append("t[\(j)]=(end=\(jt.endOffset),st=\(jt.state),ts=\(String(format: "%.1f", jt.creationTimestamp)))")
                        }
                        break
                    }
                    prevEnd = t.endOffset
                }
            }
            // Show last 2 trailers at EOF
            let t0 = readSEGBv2Trailer(base: base, at: count - 16)
            let t1 = readSEGBv2Trailer(base: base, at: count - 32)
            parts.append("eof0=(end=\(t0.endOffset),st=\(t0.state),ts=\(String(format: "%.1f", t0.creationTimestamp)))")
            parts.append("eof1=(end=\(t1.endOffset),st=\(t1.state),ts=\(String(format: "%.1f", t1.creationTimestamp)))")
            return parts.joined(separator: "; ")
        }
    }

    // MARK: - Incremental Sync

    public static func uidHash(for eventUID: String) -> Data {
        Data(SHA256.hash(data: Data(eventUID.utf8)).prefix(16))
    }

    private static let biomeEventsViewSQL = """
        CREATE VIEW IF NOT EXISTS biome_events AS
        SELECT
            lower(hex(e.uid_hash)) AS event_uid,
            s.name AS stream,
            e.ts_ms AS ts_ms,
            en.value AS bundle_or_domain,
            e.is_starting AS is_starting,
            e.is_remote AS is_remote,
            d.device_id AS device_id,
            x.extra_json AS extra_json,
            e.imported_ms AS imported_ms
        FROM biome_events_v3 e
        JOIN biome_streams s ON s.id = e.stream_id
        JOIN biome_entities en ON en.id = e.entity_id
        LEFT JOIN biome_devices d ON d.id = e.device_fk
        LEFT JOIN biome_extras x ON x.id = e.extra_fk;
        """

    private static let upsertEventV3SQL = """
        INSERT INTO biome_events_v3(
            uid_hash, stream_id, ts_ms, entity_id, is_starting,
            is_remote, device_fk, extra_fk, imported_ms
        ) VALUES(?,?,?,?,?,?,?,?,?)
        ON CONFLICT(uid_hash) DO UPDATE SET
            ts_ms=excluded.ts_ms,
            entity_id=excluded.entity_id,
            is_starting=excluded.is_starting,
            extra_fk=excluded.extra_fk,
            imported_ms=excluded.imported_ms
        WHERE biome_events_v3.ts_ms IS NOT excluded.ts_ms
           OR biome_events_v3.entity_id IS NOT excluded.entity_id
           OR biome_events_v3.is_starting IS NOT excluded.is_starting
           OR biome_events_v3.extra_fk IS NOT excluded.extra_fk
        """

    private final class LookupTable {
        private let output: Connection
        private let insertStmt: OpaquePointer
        private let selectStmt: OpaquePointer
        // Key by raw UTF-8 bytes so canonically equivalent Unicode strings match SQLite BINARY equality.
        private var cache: [Data: Int64] = [:]

        init(output: Connection, table: String, column: String) throws {
            self.output = output
            self.insertStmt = try output.prepare("INSERT OR IGNORE INTO \(table)(\(column)) VALUES(?)")
            do {
                self.selectStmt = try output.prepare("SELECT id FROM \(table) WHERE \(column)=?")
            } catch {
                sqlite3_finalize(self.insertStmt)
                throw error
            }
        }

        deinit {
            sqlite3_finalize(insertStmt)
            sqlite3_finalize(selectStmt)
        }

        func id(for value: String) throws -> Int64 {
            let key = Data(value.utf8)
            if let cached = cache[key] { return cached }
            sqlite3_reset(insertStmt); sqlite3_clear_bindings(insertStmt)
            defer { sqlite3_reset(insertStmt) }
            try output.bind(insertStmt, [value])
            _ = try output.step(insertStmt)

            sqlite3_reset(selectStmt); sqlite3_clear_bindings(selectStmt)
            defer { sqlite3_reset(selectStmt) }
            try output.bind(selectStmt, [value])
            guard try output.step(selectStmt) else {
                throw StorageError("Biome Screen Time lookup failed")
            }
            let resolved = sqlite3_column_int64(selectStmt, 0)
            cache[key] = resolved
            return resolved
        }

        func optionalID(for value: String?) throws -> Int64? {
            guard let value else { return nil }
            return try id(for: value)
        }
    }

    /// Incrementally parse local and remote Biome Screen Time segments into `<device>/phone/screentime.sqlite`.
    /// Safe to run repeatedly and shares `screentime.sqlite` cleanly with `ScreenTimeArchive` (schema v1 -> v3).
    public static func sync(
        root: URL = defaultRoot,
        destination: URL,
        device: DeviceIdentity,
        streams: [String] = targetStreams,
        timeBudget: TimeInterval = 5.0,
        fullScan: Bool = false
    ) throws -> Report {
        let started = DispatchTime.now().uptimeNanoseconds
        let deadline = Deadline(started: started, seconds: max(0.5, timeBudget))
        func report(
            _ status: String,
            segmentsScanned: Int = 0,
            segmentsParsed: Int = 0,
            eventsInserted: Int = 0,
            remoteEventsInserted: Int = 0,
            remoteDevices: Int = 0,
            hasMore: Bool = false
        ) -> Report {
            Report(
                status: status,
                segmentsScanned: segmentsScanned,
                segmentsParsed: segmentsParsed,
                eventsInserted: eventsInserted,
                remoteEventsInserted: remoteEventsInserted,
                remoteDevices: remoteDevices,
                hasMore: hasMore,
                elapsedMS: Int64((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
            )
        }

        let segments: [DiscoveredSegment]
        switch discoverSegments(root: root, streams: streams) {
        case .sourceMissing:
            return report("source_missing")
        case .permissionDenied:
            return report("full_disk_access_required")
        case .ok(_, let found):
            // Process newest-modified segments first so recent activity is captured immediately within budget.
            segments = found.sorted { lhs, rhs in
                if lhs.mtimeNS != rhs.mtimeNS { return lhs.mtimeNS > rhs.mtimeNS }
                return lhs.relativePath < rhs.relativePath
            }
        }

        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let output = try Connection(destination, deadline: deadline)
        chmod(destination.path, 0o600)
        let schema = try output.integer("PRAGMA user_version")
        guard (0...3).contains(schema) else {
            throw StorageError("Unsupported Screen Time archive schema \(schema)")
        }
        if schema == 0, (try? output.integer("PRAGMA page_count")) == 0 {
            try? output.exec("PRAGMA auto_vacuum=INCREMENTAL")
        }

        try output.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; BEGIN IMMEDIATE")
        var existingCursors: [String: (mtimeNS: Int64, size: Int64, lastOffset: Int64)] = [:]
        var streamLookup: LookupTable?
        var entityLookup: LookupTable?
        var deviceLookup: LookupTable?
        var extraLookup: LookupTable?
        var insertEvent: OpaquePointer?
        defer {
            if let insertEvent { sqlite3_finalize(insertEvent) }
        }
        do {
            try output.exec("""
                CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS biome_segments(
                    path TEXT PRIMARY KEY,
                    mtime_ns INTEGER NOT NULL,
                    size INTEGER NOT NULL,
                    last_offset INTEGER NOT NULL,
                    updated_ms INTEGER NOT NULL
                );
                CREATE TABLE IF NOT EXISTS biome_streams(
                    id INTEGER PRIMARY KEY,
                    name TEXT NOT NULL UNIQUE
                );
                CREATE TABLE IF NOT EXISTS biome_entities(
                    id INTEGER PRIMARY KEY,
                    value TEXT NOT NULL UNIQUE
                );
                CREATE TABLE IF NOT EXISTS biome_devices(
                    id INTEGER PRIMARY KEY,
                    device_id TEXT NOT NULL UNIQUE
                );
                CREATE TABLE IF NOT EXISTS biome_extras(
                    id INTEGER PRIMARY KEY,
                    extra_json TEXT NOT NULL UNIQUE
                );
                CREATE TABLE IF NOT EXISTS biome_events_v3(
                    id INTEGER PRIMARY KEY,
                    uid_hash BLOB NOT NULL UNIQUE,
                    stream_id INTEGER NOT NULL REFERENCES biome_streams(id),
                    ts_ms INTEGER NOT NULL,
                    entity_id INTEGER NOT NULL REFERENCES biome_entities(id),
                    is_starting INTEGER,
                    is_remote INTEGER NOT NULL,
                    device_fk INTEGER REFERENCES biome_devices(id),
                    extra_fk INTEGER REFERENCES biome_extras(id),
                    imported_ms INTEGER NOT NULL
                );
                CREATE INDEX IF NOT EXISTS biome_events_v3_stream_ts ON biome_events_v3(stream_id, ts_ms);
                CREATE INDEX IF NOT EXISTS biome_events_v3_remote_device_ts ON biome_events_v3(is_remote, device_fk, ts_ms);
                """)
            let recordedOwner = try output.strings("SELECT value FROM meta WHERE key='device_uuid'").first
            guard recordedOwner == nil || recordedOwner == device.uuid else {
                throw StorageError("Screen Time archive belongs to another device")
            }

            let initMeta = try output.prepare(
                "INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value"
            )
            defer { sqlite3_finalize(initMeta) }
            for (k, v) in [("device_uuid", device.uuid), ("device_name", device.name), ("biome_root", root.path)] {
                sqlite3_reset(initMeta); sqlite3_clear_bindings(initMeta)
                try output.bind(initMeta, [k, v]); _ = try output.step(initMeta)
            }

            let sLookup = try LookupTable(output: output, table: "biome_streams", column: "name")
            let eLookup = try LookupTable(output: output, table: "biome_entities", column: "value")
            let dLookup = try LookupTable(output: output, table: "biome_devices", column: "device_id")
            let xLookup = try LookupTable(output: output, table: "biome_extras", column: "extra_json")
            let insStmt = try output.prepare(upsertEventV3SQL)
            streamLookup = sLookup
            entityLookup = eLookup
            deviceLookup = dLookup
            extraLookup = xLookup
            insertEvent = insStmt

            let lockedSchema = try output.integer("PRAGMA user_version")
            guard (0...3).contains(lockedSchema) else {
                throw StorageError("Unsupported Screen Time archive schema \(lockedSchema)")
            }

            let biomeObjectType = try output.strings("SELECT type FROM sqlite_master WHERE name='biome_events'").first
            if biomeObjectType == "table" {
                // One-time atomic v2 -> v3 migration gets a dedicated 60s minimum budget so large
                // archives never loop on a short scheduled collection deadline.
                let originalEnd = deadline.end
                let migrationFloor = DispatchTime.now().uptimeNanoseconds + UInt64(60 * 1_000_000_000)
                if migrationFloor > deadline.end { deadline.end = migrationFloor }
                defer { deadline.end = originalEnd }

                let existingV3Count = try output.integer("SELECT COUNT(*) FROM biome_events_v3")
                guard existingV3Count == 0 else {
                    throw StorageError("Biome Screen Time v3 migration refused: biome_events_v3 is non-empty (\(existingV3Count))")
                }
                let legacyCount = try output.integer("SELECT COUNT(*) FROM biome_events")
                var copiedRows: Int64 = 0
                do {
                    let legacyStmt = try output.prepare("""
                        SELECT event_uid, stream, ts_ms, bundle_or_domain, is_starting,
                               is_remote, device_id, extra_json, imported_ms
                        FROM biome_events
                        """)
                    defer { sqlite3_finalize(legacyStmt) }
                    while try output.step(legacyStmt) {
                        guard sqlite3_column_type(legacyStmt, 0) == SQLITE_TEXT,
                              sqlite3_column_type(legacyStmt, 1) == SQLITE_TEXT,
                              sqlite3_column_type(legacyStmt, 2) == SQLITE_INTEGER,
                              sqlite3_column_type(legacyStmt, 3) == SQLITE_TEXT,
                              sqlite3_column_type(legacyStmt, 5) == SQLITE_INTEGER,
                              sqlite3_column_type(legacyStmt, 8) == SQLITE_INTEGER,
                              let eventUID = readText(legacyStmt, 0),
                              let stream = readText(legacyStmt, 1),
                              let entity = readText(legacyStmt, 3) else {
                            throw StorageError("Biome Screen Time v3 migration encountered unsupported legacy column type or NULL identity")
                        }
                        let isStartingType = sqlite3_column_type(legacyStmt, 4)
                        guard isStartingType == SQLITE_NULL || isStartingType == SQLITE_INTEGER else {
                            throw StorageError("Biome Screen Time v3 migration encountered non-integer is_starting")
                        }
                        let devType = sqlite3_column_type(legacyStmt, 6)
                        guard devType == SQLITE_NULL || devType == SQLITE_TEXT else {
                            throw StorageError("Biome Screen Time v3 migration encountered non-text device_id")
                        }
                        let extraType = sqlite3_column_type(legacyStmt, 7)
                        guard extraType == SQLITE_NULL || extraType == SQLITE_TEXT else {
                            throw StorageError("Biome Screen Time v3 migration encountered non-text extra_json")
                        }

                        let tsMS = sqlite3_column_int64(legacyStmt, 2)
                        let isStarting: Int64? = isStartingType == SQLITE_NULL ? nil : sqlite3_column_int64(legacyStmt, 4)
                        let isRemote = sqlite3_column_int64(legacyStmt, 5)
                        let deviceID = readText(legacyStmt, 6)
                        let extraJSON = readText(legacyStmt, 7)
                        let importedMS = sqlite3_column_int64(legacyStmt, 8)

                        let streamID = try sLookup.id(for: stream)
                        let entityID = try eLookup.id(for: entity)
                        let deviceFK = try dLookup.optionalID(for: deviceID)
                        let extraFK = try xLookup.optionalID(for: extraJSON)

                        sqlite3_reset(insStmt); sqlite3_clear_bindings(insStmt)
                        defer { sqlite3_reset(insStmt) }
                        try output.bind(insStmt, [
                            uidHash(for: eventUID),
                            streamID,
                            tsMS,
                            entityID,
                            isStarting,
                            isRemote,
                            deviceFK,
                            extraFK,
                            importedMS,
                        ])
                        _ = try output.step(insStmt)
                        copiedRows += 1
                    }
                }
                let migratedCount = try output.integer("SELECT COUNT(*) FROM biome_events_v3")
                guard copiedRows == legacyCount && migratedCount == legacyCount else {
                    throw StorageError("Biome Screen Time v3 migration count mismatch (copied=\(copiedRows), migrated=\(migratedCount), legacy=\(legacyCount))")
                }
                try output.exec("DROP TABLE biome_events")
                try output.exec(biomeEventsViewSQL)
            } else if biomeObjectType == nil {
                try output.exec(biomeEventsViewSQL)
            }

            if !fullScan {
                let stmt = try output.prepare("SELECT path, mtime_ns, size, last_offset FROM biome_segments")
                defer { sqlite3_finalize(stmt) }
                while try output.step(stmt) {
                    if let path = readText(stmt, 0) {
                        existingCursors[path] = (
                            mtimeNS: sqlite3_column_int64(stmt, 1),
                            size: sqlite3_column_int64(stmt, 2),
                            lastOffset: sqlite3_column_int64(stmt, 3)
                        )
                    }
                }
            }
            if fullScan {
                // Persist resumable full-scan progress by zeroing existing segment cursors once;
                // subsequent continuation slices (even with fullScan=false) automatically finish
                // every remaining unvisited segment whose last_offset == 0.
                try output.exec("UPDATE biome_segments SET last_offset=0")
                existingCursors = [:]
            }
            if lockedSchema < 3 {
                try output.exec("PRAGMA user_version=3")
            }
            try output.exec("COMMIT")
        } catch {
            sqlite3_progress_handler(output.db, 0, nil, nil)
            try? output.exec("ROLLBACK")
            throw error
        }

        guard let streamLookup, let entityLookup, let deviceLookup, let extraLookup, let insertEvent else {
            throw StorageError("Biome Screen Time archive initialization incomplete")
        }

        let upsertSegment = try output.prepare("""
            INSERT INTO biome_segments(path, mtime_ns, size, last_offset, updated_ms)
            VALUES(?,?,?,?,?)
            ON CONFLICT(path) DO UPDATE SET
                mtime_ns=excluded.mtime_ns,
                size=excluded.size,
                last_offset=excluded.last_offset,
                updated_ms=excluded.updated_ms
            """)
        defer { sqlite3_finalize(upsertSegment) }

        let metaStmt = try output.prepare(
            "INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value"
        )
        defer { sqlite3_finalize(metaStmt) }
        func setMeta(_ key: String, _ value: String) throws {
            sqlite3_reset(metaStmt); sqlite3_clear_bindings(metaStmt)
            try output.bind(metaStmt, [key, value]); _ = try output.step(metaStmt)
        }

        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
        var segmentsScanned = 0
        var segmentsParsed = 0
        var eventsInserted = 0
        var remoteEventsInserted = 0
        var hasMore = false
        var sawUnreadablePermission = false

        // Track the newest (lexicographically latest) segment per (stream, isRemote, deviceID).
        // macOS Biome pre-allocates 512 KiB SEGB v2 segments and appends via mmap WITHOUT updating
        // APFS st_mtime or st_size, so the active segment (and any SEGB v2 segment whose header
        // entryCount exceeds our cursor) must never be skipped solely because (mtimeNS, size) matched.
        var newestSegmentByGroup: [String: (fileName: String, relativePath: String)] = [:]
        for seg in segments {
            let groupKey = "\(seg.stream)|\(seg.isRemote ? 1 : 0)|\(seg.deviceID ?? "")"
            if let existing = newestSegmentByGroup[groupKey] {
                if seg.fileName > existing.fileName {
                    newestSegmentByGroup[groupKey] = (seg.fileName, seg.relativePath)
                }
            } else {
                newestSegmentByGroup[groupKey] = (seg.fileName, seg.relativePath)
            }
        }
        let newestSegmentPaths = Set(newestSegmentByGroup.values.map(\.relativePath))

        for (index, seg) in segments.enumerated() {
            if index > 0 && deadline.remainingSeconds < 0.2 {
                hasMore = true
                break
            }
            segmentsScanned += 1

            let prior = existingCursors[seg.relativePath]
            let isNewestInGroup = newestSegmentPaths.contains(seg.relativePath)
            if !fullScan, let prior, prior.mtimeNS == seg.mtimeNS && prior.size == seg.size && prior.lastOffset > 0 {
                if !isNewestInGroup {
                    if let headerEntries = peekSEGBv2HeaderEntryCount(seg.fileURL) {
                        if headerEntries > 0 && Int64(headerEntries) <= prior.lastOffset {
                            continue
                        }
                    } else {
                        // SEGB v1 (or non-v2) grows st_size on append; unchanged mtime+size is safe to skip.
                        continue
                    }
                }
            }

            let data: Data
            do {
                data = try Data(contentsOf: seg.fileURL, options: .mappedIfSafe)
            } catch {
                if isPermissionError(error) { sawUnreadablePermission = true }
                continue
            }

            let version = detectSEGBVersion(data)
            let startingCursor: Int
            if !fullScan, let prior {
                if version == 1 {
                    startingCursor = (seg.size >= prior.size && prior.lastOffset >= 56 && prior.lastOffset <= seg.size)
                        ? Int(prior.lastOffset)
                        : 0
                } else {
                    startingCursor = prior.lastOffset >= 0 ? Int(prior.lastOffset) : 0
                }
            } else {
                startingCursor = 0
            }

            let parsed = parseSEGB(data, startingCursor: startingCursor)
            if !fullScan,
               let prior,
               parsed.records.isEmpty,
               Int64(parsed.nextOffset) == prior.lastOffset,
               seg.mtimeNS == prior.mtimeNS,
               seg.size == prior.size {
                continue
            }
            segmentsParsed += 1

            try output.exec("BEGIN IMMEDIATE")
            do {
                for rec in parsed.records {
                    guard let ev = decodeEvent(
                        stream: seg.stream,
                        record: rec,
                        segmentFileName: seg.fileName,
                        isRemote: seg.isRemote,
                        deviceID: seg.deviceID
                    ) else { continue }
                    let streamID = try streamLookup.id(for: ev.stream)
                    let entityID = try entityLookup.id(for: ev.bundleOrDomain)
                    let deviceFK = try deviceLookup.optionalID(for: ev.deviceID)
                    let extraFK = try extraLookup.optionalID(for: ev.extraJSON)
                    sqlite3_reset(insertEvent); sqlite3_clear_bindings(insertEvent)
                    try output.bind(insertEvent, [
                        uidHash(for: ev.eventUID),
                        streamID,
                        ev.tsMS,
                        entityID,
                        ev.isStarting,
                        ev.isRemote ? Int64(1) : Int64(0),
                        deviceFK,
                        extraFK,
                        nowMS,
                    ])
                    _ = try output.step(insertEvent)
                    let changes = Int(sqlite3_changes(output.db))
                    if changes > 0 {
                        eventsInserted += changes
                        if ev.isRemote { remoteEventsInserted += changes }
                    }
                }

                sqlite3_reset(upsertSegment); sqlite3_clear_bindings(upsertSegment)
                try output.bind(upsertSegment, [
                    seg.relativePath,
                    seg.mtimeNS,
                    seg.size,
                    Int64(parsed.nextOffset),
                    nowMS,
                ])
                _ = try output.step(upsertSegment)
                try output.exec("COMMIT")
            } catch {
                sqlite3_progress_handler(output.db, 0, nil, nil)
                try? output.exec("ROLLBACK")
                throw error
            }
        }

        if segmentsParsed == 0 && sawUnreadablePermission {
            return report("full_disk_access_required", segmentsScanned: segmentsScanned)
        }

        let remoteDeviceCount = Int((try? output.integer(
            "SELECT count(DISTINCT device_fk) FROM biome_events_v3 WHERE is_remote=1 AND device_fk IS NOT NULL"
        )) ?? 0)
        let latestBiomeTS = (try? output.integer("SELECT COALESCE(MAX(ts_ms), 0) FROM biome_events_v3")) ?? 0

        try? output.exec("BEGIN IMMEDIATE")
        try? setMeta("biome_last_success_ms", String(nowMS))
        try? setMeta("biome_last_segments_scanned", String(segmentsScanned))
        try? setMeta("biome_last_segments_parsed", String(segmentsParsed))
        try? setMeta("biome_last_events_inserted", String(eventsInserted))
        try? setMeta("biome_remote_devices", String(remoteDeviceCount))
        try? setMeta("biome_latest_ts_ms", String(latestBiomeTS))
        try? output.exec("COMMIT")

        return report(
            "imported",
            segmentsScanned: segmentsScanned,
            segmentsParsed: segmentsParsed,
            eventsInserted: eventsInserted,
            remoteEventsInserted: remoteEventsInserted,
            remoteDevices: remoteDeviceCount,
            hasMore: hasMore
        )
    }

    // MARK: - Local SQLite Helpers

    private static func readText(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(statement, index) else { return nil }
        let bytes = sqlite3_column_bytes(statement, index)
        return String(decoding: UnsafeBufferPointer(start: ptr, count: Int(bytes)), as: UTF8.self)
    }

    private final class Deadline {
        var end: UInt64
        init(started: UInt64, seconds: TimeInterval) {
            end = started + UInt64(seconds * 1_000_000_000)
        }
        var expired: Bool { DispatchTime.now().uptimeNanoseconds >= end }
        var remainingSeconds: TimeInterval {
            let now = DispatchTime.now().uptimeNanoseconds
            guard end > now else { return 0 }
            return Double(end - now) / 1_000_000_000.0
        }
    }

    private final class Connection {
        var db: OpaquePointer?
        let deadline: Deadline
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        init(_ path: URL, deadline: Deadline) throws {
            self.deadline = deadline
            let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
            let result = sqlite3_open_v2(path.path, &db, flags, nil)
            guard result == SQLITE_OK else {
                let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
                sqlite3_close(db); db = nil
                throw StorageError("Biome Screen Time archive: \(message) (\(result))")
            }
            sqlite3_busy_timeout(db, 3000)
            sqlite3_progress_handler(db, 1000, { pointer in
                guard let pointer else { return 1 }
                return Unmanaged<Deadline>.fromOpaque(pointer).takeUnretainedValue().expired ? 1 : 0
            }, Unmanaged.passUnretained(deadline).toOpaque())
        }
        deinit { sqlite3_close_v2(db) }

        func check(_ code: Int32) throws {
            guard code == SQLITE_OK else {
                throw StorageError("Biome Screen Time archive: \(String(cString: sqlite3_errmsg(db))) (\(code))")
            }
        }
        func exec(_ sql: String) throws { try check(sqlite3_exec(db, sql, nil, nil, nil)) }
        func prepare(_ sql: String) throws -> OpaquePointer {
            var statement: OpaquePointer?
            try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil))
            return statement!
        }
        func strings(_ sql: String, column: Int32 = 0) throws -> [String] {
            let statement = try prepare(sql); defer { sqlite3_finalize(statement) }
            var result: [String] = []
            while try step(statement) {
                if let ptr = sqlite3_column_text(statement, column) {
                    result.append(String(cString: ptr))
                }
            }
            return result
        }
        func integer(_ sql: String) throws -> Int64 {
            let statement = try prepare(sql); defer { sqlite3_finalize(statement) }
            return try step(statement) ? sqlite3_column_int64(statement, 0) : 0
        }
        func step(_ statement: OpaquePointer) throws -> Bool {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            case let error: try check(error); return false
            }
        }
        func bind(_ statement: OpaquePointer, _ values: [Any?]) throws {
            for (offset, value) in values.enumerated() {
                let index = Int32(offset + 1), result: Int32
                if let text = value as? String {
                    let utf8 = Array(text.utf8)
                    result = utf8.withUnsafeBytes { raw in
                        let ptr = raw.baseAddress?.assumingMemoryBound(to: CChar.self)
                        return sqlite3_bind_text(statement, index, ptr, Int32(utf8.count), transient)
                    }
                }
                else if let data = value as? Data {
                    result = data.withUnsafeBytes { raw in
                        sqlite3_bind_blob(statement, index, raw.baseAddress, Int32(raw.count), transient)
                    }
                }
                else if let num = value as? Int64 { result = sqlite3_bind_int64(statement, index, num) }
                else if let num = value as? Int { result = sqlite3_bind_int64(statement, index, Int64(num)) }
                else if let num = value as? Double { result = sqlite3_bind_double(statement, index, num) }
                else { result = sqlite3_bind_null(statement, index) }
                try check(result)
            }
        }
    }
}
