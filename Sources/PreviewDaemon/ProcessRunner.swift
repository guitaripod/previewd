import Foundation

public struct ProcessOutput: Sendable {
    public let status: Int32
    public let stdout: Data
    public let stderr: Data

    public var text: String { String(decoding: stdout, as: UTF8.self) }
    public var errorText: String { String(decoding: stderr, as: UTF8.self) }
    public var succeeded: Bool { status == 0 }
}

public enum ProcessFailure: Error, Sendable, Equatable {
    case launch(String)
    case timedOut(String)
}

/// A byte buffer several threads append to, that never grows past what a build log is worth: the
/// oldest bytes go first, because the end of a log is where the failure is.
final class BoundedBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let limit: Int

    init(limit: Int) {
        self.limit = limit
    }

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
        if data.count > limit { data.removeFirst(data.count - limit) }
    }

    var snapshot: Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

/// Splits a byte stream into lines as it arrives, so a long build can report each line while it
/// runs instead of once at the end.
final class LineSplitter: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()
    private let emit: @Sendable (String) -> Void

    init(emit: @escaping @Sendable (String) -> Void) {
        self.emit = emit
    }

    func feed(_ chunk: Data) {
        var lines: [String] = []
        lock.lock()
        pending.append(chunk)
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<newline]
            lines.append(String(decoding: line, as: UTF8.self))
            pending.removeSubrange(pending.startIndex...newline)
        }
        lock.unlock()
        for line in lines { emit(line) }
    }

    func flush() {
        lock.lock()
        let rest = pending
        pending = Data()
        lock.unlock()
        if !rest.isEmpty { emit(String(decoding: rest, as: UTF8.self)) }
    }
}

public enum ProcessRunner {
    /// The PATH a service started by launchd would otherwise lack: Homebrew's tools (xcodegen) are
    /// not on the minimal one.
    public static let searchPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    public static func environment(adding extra: [String: String] = [:]) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = searchPath
        for (key, value) in extra { environment[key] = value }
        return environment
    }

    public static func run(
        _ executable: String, _ arguments: [String], environment extra: [String: String] = [:],
        directory: String? = nil, timeout: TimeInterval? = nil, outputLimit: Int = 8_000_000,
        input body: Data? = nil, onLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> ProcessOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment(adding: extra)
        if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let stdout = BoundedBuffer(limit: outputLimit)
        let stderr = BoundedBuffer(limit: outputLimit)
        let splitter = onLine.map { LineSplitter(emit: $0) }
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { return }
            stdout.append(chunk)
            splitter?.feed(chunk)
        }
        errors.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { return }
            stderr.append(chunk)
            splitter?.feed(chunk)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ProcessOutput, Error>) in
                let timedOut = TimeoutFlag()
                process.terminationHandler = { finished in
                    output.fileHandleForReading.readabilityHandler = nil
                    errors.fileHandleForReading.readabilityHandler = nil
                    let tailOut = output.fileHandleForReading.readDataToEndOfFile()
                    let tailErr = errors.fileHandleForReading.readDataToEndOfFile()
                    if !tailOut.isEmpty {
                        stdout.append(tailOut)
                        splitter?.feed(tailOut)
                    }
                    if !tailErr.isEmpty {
                        stderr.append(tailErr)
                        splitter?.feed(tailErr)
                    }
                    splitter?.flush()
                    if timedOut.value {
                        continuation.resume(throwing: ProcessFailure.timedOut(executable))
                    } else {
                        continuation.resume(
                            returning: ProcessOutput(
                                status: finished.terminationStatus, stdout: stdout.snapshot, stderr: stderr.snapshot))
                    }
                }
                do {
                    try process.run()
                    if let body {
                        let writer = input.fileHandleForWriting
                        DispatchQueue.global().async {
                            try? writer.write(contentsOf: body)
                            try? writer.close()
                        }
                    } else {
                        try? input.fileHandleForWriting.close()
                    }
                } catch {
                    process.terminationHandler = nil
                    output.fileHandleForReading.readabilityHandler = nil
                    errors.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: ProcessFailure.launch("\(executable): \(error)"))
                    return
                }
                if let timeout {
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                        if process.isRunning {
                            timedOut.set()
                            Self.stop(process)
                        }
                    }
                }
            }
        } onCancel: {
            if process.isRunning { Self.stop(process) }
        }
    }

    /// Asks politely, then insists: a child that ignores the polite request must not hold a
    /// session open for ever.
    static func stop(_ process: Process) {
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
}

final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

/// A child that lives as long as a session does — a stream, say — with its input held open on
/// purpose: some tools treat the end of their input as the order to stop, so closing it is how
/// they are stopped politely.
public final class ManagedProcess: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private let lock = NSLock()
    private var exited = false

    public init(executable: String, arguments: [String], environment extra: [String: String] = [:]) {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ProcessRunner.environment(adding: extra)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
    }

    public var processIdentifier: Int32 { process.processIdentifier }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !exited && process.isRunning
    }

    public func start(
        onOutput: @escaping @Sendable (Data) -> Void, onError: @escaping @Sendable (Data) -> Void = { _ in },
        onExit: @escaping @Sendable (Int32) -> Void
    ) throws {
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty { onOutput(chunk) }
        }
        errors.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty { onError(chunk) }
        }
        process.terminationHandler = { [weak self] finished in
            guard let self else { return }
            self.output.fileHandleForReading.readabilityHandler = nil
            self.errors.fileHandleForReading.readabilityHandler = nil
            let tail = self.output.fileHandleForReading.readDataToEndOfFile()
            if !tail.isEmpty { onOutput(tail) }
            self.lock.lock()
            self.exited = true
            self.lock.unlock()
            onExit(finished.terminationStatus)
        }
        try process.run()
    }

    public func closeInput() {
        try? input.fileHandleForWriting.close()
    }

    public func terminate() {
        if process.isRunning { ProcessRunner.stop(process) }
    }
}
