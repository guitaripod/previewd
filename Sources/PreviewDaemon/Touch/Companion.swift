import Foundation
import PreviewWire

#if canImport(Darwin)
    import Darwin
#endif

/// Where the idb companion is, if there is one: next to the screen streamer, because both come
/// out of the same release archive.
public struct CompanionTool: Sendable {
    public let video: SimVideoTool

    public init(video: SimVideoTool) {
        self.video = video
    }

    public func locate(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let manager = FileManager.default
        if let explicit = environment["PREVIEWD_IDB_COMPANION"], manager.isExecutableFile(atPath: explicit) {
            return explicit
        }
        guard let streamer = video.locate(environment: environment) else { return nil }
        let beside = ((streamer as NSString).deletingLastPathComponent as NSString).appendingPathComponent("idb_companion")
        return manager.isExecutableFile(atPath: beside) ? beside : nil
    }
}

/// The companions this daemon has started, kept in files of their own so that a daemon which
/// died without stopping them can find them again: a process is only ever cleared away if the
/// file a daemon wrote says it is one of ours, and the command it runs still says so.
public struct CompanionLedger: Sendable {
    public let directory: String

    public init(home: String) {
        directory = (home as NSString).appendingPathComponent("companions")
    }

    func socket(for session: String) -> String { (directory as NSString).appendingPathComponent("\(session).sock") }

    func log(for session: String) -> String { (directory as NSString).appendingPathComponent("\(session).log") }

    func headers(for session: String) -> String { (directory as NSString).appendingPathComponent("\(session).hdr") }

    func answer(for session: String) -> String { (directory as NSString).appendingPathComponent("\(session).out") }

    func pidFile(for session: String) -> String { (directory as NSString).appendingPathComponent("\(session).pid") }

    func record(session: String, pid: Int32) {
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try? "\(pid)\n".write(toFile: pidFile(for: session), atomically: true, encoding: .utf8)
    }

    func forget(session: String) {
        for path in [pidFile(for: session), socket(for: session), log(for: session), headers(for: session), answer(for: session)] {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    /// Ends every companion an earlier run left behind and removes what it wrote. Returns how
    /// many processes it ended.
    public func clearOrphans() async -> Int {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return 0 }
        var ended = 0
        for name in names where name.hasSuffix(".pid") {
            let session = String(name.dropLast(4))
            let path = pidFile(for: session)
            if let text = try? String(contentsOfFile: path, encoding: .utf8), let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
                await Self.isCompanion(pid, socket: socket(for: session))
            {
                kill(pid, SIGTERM)
                for _ in 0..<20 where kill(pid, 0) == 0 { try? await Task.sleep(for: .milliseconds(100)) }
                if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
                ended += 1
            }
            forget(session: session)
        }
        return ended
    }

    static func isCompanion(_ pid: Int32, socket: String) async -> Bool {
        guard let output = try? await ProcessRunner.run("/bin/ps", ["-p", "\(pid)", "-o", "command="], timeout: 10), output.succeeded
        else { return false }
        let command = output.text
        return command.contains("idb_companion") && command.contains(socket)
    }
}

/// One session's idb companion: the process that holds the simulator's input, started when the
/// first touch arrives and ended with the session. Its gRPC is spoken over a unix socket by
/// `curl`, one call per touch, because a call is a handful of bytes and a process is cheap next
/// to the simulator it talks to.
public actor Companion {
    public let session: String
    private let udid: String
    private let deviceSet: String
    private let executable: String
    private let ledger: CompanionLedger
    private let idleSeconds: Int
    private var process: ManagedProcess?
    private var starting: Task<Void, Error>?
    private var stopped = false
    private var tail: Task<Void, Never> = Task {}
    private var measured: ScreenGeometry?

    public init(
        session: String, udid: String, deviceSet: String, executable: String, ledger: CompanionLedger,
        idleSeconds: Int = 900
    ) {
        self.session = session
        self.udid = udid
        self.deviceSet = deviceSet
        self.executable = executable
        self.ledger = ledger
        self.idleSeconds = idleSeconds
    }

    var isRunning: Bool { process?.isRunning ?? false }

    /// Does what was asked, in the order it was asked: the screen is measured once, and the
    /// presses are delivered in one call so nothing can come between a finger going down and
    /// coming up.
    public func perform(_ request: TouchRequest) async throws {
        try await serialized { [self] in
            let events = try TouchPlan.events(for: request, screen: try await screen())
            _ = try await call("hid", HIDEvent.body(events))
        }
    }

    /// Folds an iPhone Duo. The angle is degrees between the panels: 0 closed, 180 open. Other
    /// simulators refuse it, so the caller treats a failure as "this device has no hinge".
    public func setHinge(_ angle: Double) async throws {
        guard angle.isFinite, (0...180).contains(angle) else {
            throw TouchError.invalid("The hinge angle is between 0 and 180 degrees")
        }
        try await serialized { [self] in
            _ = try await call("hid", HIDEvent.body([.hinge(angle)]))
        }
    }

    /// Turns the simulator's screen the way Device Hub's rotate button does. The companion writes
    /// the simulator's own orientation control, so the next frame arrives in the new shape.
    public func setOrientation(_ value: String) async throws {
        let orientation: UInt64
        switch value {
        case "portrait": orientation = 0
        case "portraitUpsideDown", "upsideDown": orientation = 1
        case "landscapeLeft": orientation = 2
        case "landscapeRight": orientation = 3
        default:
            throw TouchError.invalid(
                "The orientations are portrait, portraitUpsideDown, landscapeLeft and landscapeRight")
        }
        try await serialized { [self] in
            var message = ProtoWriter()
            message.varint(field: 1, orientation)
            _ = try await call("set_orientation", GRPCFrame.wrap(message.data))
        }
        measured = nil
    }

    func screen() async throws -> ScreenGeometry {
        if let measured { return measured }
        let answer = try await call("describe", GRPCFrame.wrap(Data()))
        guard let geometry = Self.geometry(fromDescription: answer) else {
            throw TouchError.failed("The simulator did not say how big its screen is")
        }
        measured = geometry
        return geometry
    }

    /// `TargetDescriptionResponse.target_description.screen_dimensions`: width and height in
    /// pixels and in points, and the density between them.
    static func geometry(fromDescription body: Data) -> ScreenGeometry? {
        guard let message = ProtoReader.firstMessage(ofGRPC: body),
            let description = ProtoReader.fields(of: message).first(where: { $0.number == 1 })?.bytes,
            let dimensions = ProtoReader.fields(of: description).first(where: { $0.number == 3 })?.bytes
        else { return nil }
        let fields = ProtoReader.fields(of: dimensions)
        func number(_ field: Int) -> Double? {
            fields.first { $0.number == field }.flatMap { $0.varint.map { Double($0) } ?? $0.double }
        }
        if let width = number(4), let height = number(5), width > 0, height > 0 {
            return ScreenGeometry(width: width, height: height)
        }
        guard let width = number(1), let height = number(2), let density = number(3), density > 0 else { return nil }
        return ScreenGeometry(width: width / density, height: height / density)
    }

    private func serialized<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = tail
        let task = Task<T, Error> {
            await previous.value
            return try await work()
        }
        tail = Task { _ = try? await task.value }
        return try await task.value
    }

    private func call(_ method: String, _ body: Data) async throws -> Data {
        try await ensureRunning()
        do {
            return try await rawCall(method, body)
        } catch CallFailure.unreachable {
            process?.terminate()
            process = nil
            try await ensureRunning()
            do {
                return try await rawCall(method, body)
            } catch CallFailure.unreachable {
                throw TouchError.failed("The simulator's input is not reachable")
            }
        }
    }

    /// A companion that is gone is started again; one that is merely slow is left alone, because
    /// starting it again would make it negotiate the simulator's input from the beginning.
    private enum CallFailure: Error {
        case unreachable
    }

    private func rawCall(_ method: String, _ body: Data, patience: Int = 20) async throws -> Data {
        let headers = ledger.headers(for: session)
        let answer = ledger.answer(for: session)
        let output: ProcessOutput
        do {
            output = try await ProcessRunner.run(
                "/usr/bin/curl",
                ["-sS", "-D", headers, "-o", answer, "--http2-prior-knowledge", "--unix-socket", ledger.socket(for: session),
                    "--max-time", "\(patience)", "-H", "content-type: application/grpc", "-H", "te: trailers", "--data-binary", "@-",
                    "http://localhost/idb.CompanionService/\(method)"],
                timeout: TimeInterval(patience + 10), input: body)
        } catch {
            throw TouchError.failed("The input tool could not be run: \(error)")
        }
        if !output.succeeded {
            if output.status == Self.couldNotConnect || !(process?.isRunning ?? false) { throw CallFailure.unreachable }
            let reason = output.status == Self.timedOut ? "in time" : output.errorText.trimmingCharacters(in: .whitespacesAndNewlines)
            throw TouchError.failed("The simulator's input did not answer \(reason)")
        }
        let trailers = (try? String(contentsOfFile: headers, encoding: .utf8)) ?? ""
        guard let outcome = GRPCOutcome.parse(headers: trailers) else {
            throw TouchError.failed("The simulator's input gave no verdict")
        }
        guard outcome.ok else {
            throw TouchError.failed(outcome.message.isEmpty ? "The simulator refused the touch (status \(outcome.status))" : outcome.message)
        }
        return (try? Data(contentsOf: URL(fileURLWithPath: answer))) ?? Data()
    }

    private static let couldNotConnect: Int32 = 7
    private static let timedOut: Int32 = 28

    private func ensureRunning() async throws {
        if stopped { throw TouchError.notLive }
        if let process, process.isRunning, FileManager.default.fileExists(atPath: ledger.socket(for: session)) { return }
        if let starting {
            try await starting.value
            return
        }
        let task = Task { try await launch() }
        starting = task
        defer { starting = nil }
        try await task.value
    }

    private func launch() async throws {
        process?.terminate()
        try? FileManager.default.createDirectory(atPath: ledger.directory, withIntermediateDirectories: true)
        let socket = ledger.socket(for: session)
        try? FileManager.default.removeItem(atPath: socket)
        let child = ManagedProcess(
            executable: executable,
            arguments: [
                "--udid", udid, "--device-set-path", deviceSet, "--grpc-domain-sock", socket, "--log-file-path",
                ledger.log(for: session), "--idle-shutdown-time", "\(idleSeconds)",
            ])
        try child.start(onOutput: { _ in }, onError: { _ in }, onExit: { _ in })
        process = child
        ledger.record(session: session, pid: child.processIdentifier)
        for _ in 0..<150 {
            if !child.isRunning { break }
            if FileManager.default.fileExists(atPath: socket) {
                await warmUp()
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        let reason = child.isRunning ? "did not open its socket in time" : "stopped as it started"
        child.terminate()
        process = nil
        throw TouchError.unavailable("The simulator's input \(reason). \(Self.lastLines(of: ledger.log(for: session)))")
    }

    /// The first call to a fresh companion negotiates the input transport with the simulator, which
    /// takes seconds on a quiet Mac and minutes on a saturated one; an empty call pays that once, before a person is waiting on it.
    private func warmUp() async {
        _ = try? await rawCall("hid", Data(), patience: 300)
    }

    static func lastLines(of path: String) -> String {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return "" }
        return text.split(separator: "\n").suffix(2).joined(separator: " ")
    }

    public func stop() async {
        stopped = true
        starting?.cancel()
        guard let process else {
            ledger.forget(session: session)
            return
        }
        process.closeInput()
        process.terminate()
        for _ in 0..<30 where process.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        self.process = nil
        ledger.forget(session: session)
    }
}

/// Where the daemon's companions live and how one is made, so a session can ask for its own.
public struct CompanionHost: Sendable {
    public let tool: CompanionTool
    public let ledger: CompanionLedger
    public let deviceSet: String

    public init(tool: SimVideoTool, home: String, deviceSet: String) {
        self.tool = CompanionTool(video: tool)
        ledger = CompanionLedger(home: home)
        self.deviceSet = deviceSet
    }

    public var isAvailable: Bool { tool.locate() != nil }

    func companion(session: String, udid: String) -> Companion? {
        companion(session: session, udid: udid, deviceSet: deviceSet)
    }

    func companion(session: String, udid: String, deviceSet: String) -> Companion? {
        guard let executable = tool.locate() else { return nil }
        return Companion(session: session, udid: udid, deviceSet: deviceSet, executable: executable, ledger: ledger)
    }
}
