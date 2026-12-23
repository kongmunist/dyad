import Foundation

/// A short lock protects only memory. No SQLite, AX, or main-queue waits on ingress.
public final class EventWriter {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "Dyad.storage", qos: .utility)
    private let store: MonthlyStore
    private let capacity: Int
    private let byteCapacity: Int
    private var pendingBytes = 0
    private var pending: [Record] = []
    private var failedBatch: [Record] = [] // Writer queue only.
    private var nextSequence: Int64 = 0
    private var dropped: Int64 = 0
    private var failure: String?
    private var closed = false
    private let retryInterval: TimeInterval
    private var retryScheduled = false // Writer queue only.
    private let flushInterval: TimeInterval
    private var pendingFlush: DispatchWorkItem? // Protected by ingress lock.
    private var flushGeneration: UInt64 = 0 // Protected by ingress lock.
    public var onFailure: ((String) -> Void)? // Set once before capture starts.
    public var onRecovery: (() -> Void)?

    public init(directory: URL, capacity: Int = 8192, byteCapacity: Int = 8 * 1024 * 1024,
                retryInterval: TimeInterval = 30, flushInterval: TimeInterval = 60, device: DeviceIdentity = .current()) throws {
        precondition(capacity > 0 && byteCapacity > 0)
        precondition(retryInterval > 0)
        precondition(flushInterval > 0 && flushInterval.isFinite)
        self.flushInterval = flushInterval
        self.retryInterval = retryInterval
        self.capacity = capacity
        self.byteCapacity = byteCapacity
        store = try MonthlyStore(directory: directory, device: device)
        pending.reserveCapacity(min(capacity, 256))
    }
    @discardableResult public func submit(_ input: Record) -> Bool {
        let cost = 256 + (input.payload?.utf8.count ?? 0) + (input.imu?.data.count ?? 0)
        lock.lock()
        guard !closed else { lock.unlock(); return false }
        nextSequence += 1
        guard failure == nil, pending.count < capacity, pendingBytes + cost <= byteCapacity else {
            dropped += 1; lock.unlock(); return false
        }
        var record = input; record.sequence = nextSequence
        pending.append(record)
        pendingBytes += cost
        let count = pending.count
        var scheduled: DispatchWorkItem?
        if count == 1 {
            let generation = flushGeneration
            let work = DispatchWorkItem { [weak self] in self?.flush(expectedGeneration: generation) }
            pendingFlush = work; scheduled = work
        }
        lock.unlock()
        if let scheduled { queue.asyncAfter(deadline: .now() + flushInterval, execute: scheduled) }
        if count == 256 { queue.async { self.flush() } }
        return true
    }
    public var error: String? {
        lock.lock(); defer { lock.unlock() }; return failure
    }
    public func flushSoon() { queue.async { self.flush() } }
    public func retry() {
        queue.async {
            self.lock.lock()
            let shouldRetry = !self.closed && self.failure != nil
            self.lock.unlock()
            guard shouldRetry else { return }
            do {
                // Keep ingress closed throughout retry so repeated disk failures cannot
                // accumulate another capacity-sized batch on each attempt.
                try self.store.append(self.failedBatch)
                self.failedBatch = []
                self.lock.lock(); self.failure = nil; self.lock.unlock()
                self.flush()
                if self.error == nil { self.onRecovery?() }
            } catch {
                let message = String(describing: error)
                self.lock.lock(); self.failure = message; self.lock.unlock()
                self.onFailure?(message)
                self.scheduleRetry(transientBusy: Self.isTransientBusyError(message))
            }
        }
    }
    /// Call after capture sources stop. Retains failed records until retry or process exit.
    public func finish() -> String? {
        lock.lock(); closed = true; lock.unlock()
        queue.sync { self.flush(); self.store.close() }
        return error
    }
    public func synchronize() { queue.sync { self.flush() } }

    private static func isTransientBusyError(_ message: String) -> Bool {
        message.contains("SQLite 5:") || message.contains("SQLite 6:")
    }

    private func scheduleRetry(transientBusy: Bool = false) {
        guard !retryScheduled else { return }
        retryScheduled = true
        let delay = transientBusy ? min(retryInterval, 1.0) : retryInterval
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.retryScheduled = false
            self.retry()
        }
    }

    private func flush(expectedGeneration: UInt64? = nil) {
        lock.lock()
        guard failure == nil, expectedGeneration == nil || expectedGeneration == flushGeneration else { lock.unlock(); return }
        // An early flush must not let the old deadline prematurely commit the next batch.
        pendingFlush?.cancel(); pendingFlush = nil; flushGeneration &+= 1
        var batch = pending
        pending = []; pending.reserveCapacity(min(capacity, 256))
        pendingBytes = 0
        if dropped > 0 {
            nextSequence += 1
            var gap = Record(kind: .lifecycle, payload: "ingress_dropped:\(dropped)")
            gap.sequence = nextSequence; batch.append(gap); dropped = 0
        }
        lock.unlock()
        let records = failedBatch.isEmpty ? batch : failedBatch + batch
        guard !records.isEmpty else { return }
        do {
            // A retry can include already committed monthly groups. (session,seq) is idempotent.
            try store.append(records)
            failedBatch = []
        } catch {
            failedBatch = records
            let message = String(describing: error)
            lock.lock(); failure = message; lock.unlock()
            onFailure?(message)
            scheduleRetry(transientBusy: Self.isTransientBusyError(message))
        }
    }
}
