import Foundation
import Darwin

/// A one-shot helper with a hard wall-clock limit. Its supervisor never executes
/// helper work, so a blocked setup/teardown call cannot block cancellation.
public final class BoundedChildProcess {
    public enum Result {
        case exited(Int32, Data), timedOut, cancelled, launchFailed(String), outputTooLarge
    }
    private let queue = DispatchQueue(label: "Dyad.bounded-child", qos: .utility)
    private let executable: URL
    private let arguments: [String]
    private let timeout: TimeInterval
    private let pipe = Pipe()
    private var process: Process?
    private var deadline: DispatchWorkItem?
    private var reason: Result?
    private var completion: ((Result) -> Void)?
    private var started = false
    private let outputLimit = 8192

    public init(executable: URL, arguments: [String], timeout: TimeInterval) {
        precondition(timeout > 0 && timeout.isFinite)
        self.executable = executable; self.arguments = arguments; self.timeout = timeout
    }
    public func start(completion: @escaping (Result) -> Void) {
        queue.async { [self] in
            guard !started else { return }; started = true
            self.completion = completion
            let child = Process()
            child.executableURL = executable; child.arguments = arguments
            child.standardInput = FileHandle.nullDevice
            child.standardOutput = pipe; child.standardError = FileHandle.nullDevice
            // Retain the supervisor until the child is reaped, including cancellation.
            child.terminationHandler = { [self] child in
                queue.async { self.finish(child) }
            }
            process = child
            do {
                try child.run()
                try? pipe.fileHandleForWriting.close()
                let work = DispatchWorkItem { [self] in
                    guard let child = process, child.isRunning else { return }
                    reason = .timedOut
                    // TERM can be caught or ignored inside a stuck framework call.
                    kill(child.processIdentifier, SIGKILL)
                }
                deadline = work; queue.asyncAfter(deadline: .now() + timeout, execute: work)
            } catch {
                child.terminationHandler = nil; process = nil
                try? pipe.fileHandleForWriting.close(); try? pipe.fileHandleForReading.close()
                let callback = self.completion; self.completion = nil
                callback?(.launchFailed(String(describing: error)))
            }
        }
    }
    public func cancel() {
        queue.sync {
            guard let process, process.isRunning else { return }
            if reason == nil { reason = .cancelled }
            kill(process.processIdentifier, SIGKILL)
        }
    }
    private func finish(_ child: Process) {
        deadline?.cancel(); deadline = nil
        // The helper has exited and never spawns descendants. Bound both memory
        // and the accepted scalar result; no audio data crosses this pipe.
        let data = (try? pipe.fileHandleForReading.read(upToCount: outputLimit + 1)) ?? Data()
        try? pipe.fileHandleForReading.close()
        child.terminationHandler = nil; process = nil
        let result = reason ?? (data.count > outputLimit ? .outputTooLarge : .exited(child.terminationStatus, data))
        let callback = completion; completion = nil
        callback?(result)
    }
}
