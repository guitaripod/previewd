import Foundation
import PreviewWire

#if canImport(Darwin)
    import Darwin
#endif

/// One session's road into simhost: the host process that owns the simulator's input, the socket
/// to it, and the device state it reports. A call goes down a socket that is already open, where
/// the idb companion needs a process for every touch, so a warm tap is no longer a hundred
/// milliseconds of process work.
public actor SimHostInput {
    public let session: String
    public private(set) var client: UInt32?

    private var state = SimHostState()
    private let udid: String
    private let executable: String
    private let name: String
    private let temporaryDirectory: String
    private let diagnostics = BoundedBuffer(limit: 4096)
    private var process: ManagedProcess?
    private var connection: SimHostConnection?
    private var starting: Task<SimHostConnection, Error>?
    private var tail: Task<Void, Never> = Task {}
    private var stopped = false

    public init(session: String, udid: String, executable: String, name: String = "previewd") {
        self.session = session
        self.udid = udid.uppercased()
        self.executable = executable
        self.name = name
        temporaryDirectory = NSTemporaryDirectory()
    }

    /// The socket the host listens on. It is in this Mac's temporary folder with the UDID in
    /// capitals, which is where simhost puts it; the host is started with the same temporary
    /// folder so both sides compute the same path.
    var socketPath: String {
        (temporaryDirectory as NSString).appendingPathComponent("simhost-\(udid).sock")
    }

    public func currentState() -> SimHostState { state }

    /// Starts the host and greets it before anybody is waiting on a touch. A host that is already
    /// running for this simulator is joined rather than started twice.
    public func prewarm() async throws {
        _ = try await serialized { try await self.ensureConnection(grace: 0.25) }
    }

    /// Takes a touch, or says that this one stays with the idb companion. The whole request is
    /// serialized, so two callers can never interleave a finger.
    public func perform(_ request: TouchRequest) async throws -> SimHostOutcome {
        try await serialized { [self] in
            let state = await self.currentState()
            switch try SimHostPlan.route(for: request, state: state) {
            case .companion:
                return .companion
            case .steps(let steps):
                for step in steps {
                    if step.pause > 0 { try await Task.sleep(for: .seconds(step.pause)) }
                    try await send(step.input)
                }
                return .handled
            }
        }
    }

    /// Folds the Duo. The angle this client asked for is remembered at once, because the host's
    /// read-back trails the fold and the next touch still has to pick the panel that is in use.
    public func setHinge(_ angle: Double) async throws {
        let message = try SimHostPlan.fold(degrees: angle)
        try await serialized { [self] in
            try await send(message)
            await self.remembered(message)
        }
    }

    public func setOrientation(_ value: String) async throws {
        let message = try SimHostPlan.orientation(value)
        try await serialized { [self] in
            try await send(message)
            await self.remembered(message)
        }
    }

    /// Ends the host this session started. A host that was already running for this simulator when
    /// the session arrived belongs to somebody else and is only let go of, not ended; it stops ten
    /// minutes after its last client anyway.
    public func stop() async {
        guard !stopped else { return }
        stopped = true
        starting?.cancel()
        connection?.close()
        connection = nil
        guard let process else { return }
        process.closeInput()
        process.terminate()
        for _ in 0..<30 where process.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        self.process = nil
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

    private func ensureConnection(grace: TimeInterval) async throws -> SimHostConnection {
        if stopped { throw TouchError.notLive }
        if let connection, connection.isOpen { return connection }
        connection = nil
        if let starting { return try await starting.value }
        let task = Task { try await open(grace: grace) }
        starting = task
        defer { starting = nil }
        return try await task.value
    }

    private func open(grace: TimeInterval) async throws -> SimHostConnection {
        if let fd = SimHostSocket.connect(path: socketPath) {
            if let greeted = try? greeted(fd: fd, grace: grace) { return greeted }
            Darwin.close(fd)
        }
        await discardHost()
        try launchHost()
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if stopped { throw TouchError.notLive }
            if let fd = SimHostSocket.connect(path: socketPath) {
                if let greeted = try? greeted(fd: fd, grace: grace) { return greeted }
                Darwin.close(fd)
            }
            if let process, !process.isRunning {
                throw TouchError.failed("simhost stopped as it started. \(lastDiagnostics)")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw TouchError.failed("simhost did not open its socket in time. \(lastDiagnostics)")
    }

    private func greeted(fd: Int32, grace: TimeInterval) throws -> SimHostConnection {
        let greeting = try SimHostHandshake.greet(fd: fd, name: name, grace: grace)
        let connection = SimHostConnection(
            fd: fd, reader: greeting.reader,
            onState: { [weak self] state in
                Task { await self?.heard(state) }
            },
            onClose: { [weak self] id in
                Task { await self?.connectionClosed(id) }
            })
        client = greeting.client
        state = merged(greeting.state)
        self.connection = connection
        connection.start()
        return connection
    }

    private func launchHost() throws {
        guard !stopped else { throw TouchError.notLive }
        let child = ManagedProcess(
            executable: executable, arguments: ["serve", udid], environment: ["TMPDIR": temporaryDirectory])
        do {
            try child.start(
                onOutput: { _ in },
                onError: { [diagnostics] chunk in diagnostics.append(chunk) },
                onExit: { [weak self] status in
                    Task { await self?.hostExited(child, status: status) }
                })
        } catch {
            throw TouchError.failed("simhost could not be started: \(error)")
        }
        process = child
    }

    private func discardHost() async {
        connection?.close()
        connection = nil
        guard let process else { return }
        process.terminate()
        for _ in 0..<20 where process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        self.process = nil
    }

    private func send(_ input: SimHostWire.Input) async throws {
        do {
            try await ensureConnection(grace: 0).send(input)
        } catch let error as TouchError {
            throw error
        } catch {
            connection?.close()
            connection = nil
            do {
                try await ensureConnection(grace: 0).send(input)
            } catch {
                throw TouchError.failed("The simulator's input is not reachable")
            }
        }
    }

    /// The host's word replaces this client's, except that what it does not know yet does not
    /// erase what was known before: a fold that has not been read back is still where the device
    /// is, and a panel SpringBoard has not named again is still the one showing.
    private func merged(_ state: SimHostState) -> SimHostState {
        var merged = state
        if merged.hinge == nil { merged.hinge = self.state.hinge }
        if merged.lit == nil { merged.lit = self.state.lit }
        return merged
    }

    private func heard(_ state: SimHostState) {
        self.state = merged(state)
    }

    private func remembered(_ input: SimHostWire.Input) {
        switch input {
        case .fold(let degrees, _): state.hinge = degrees
        case .orientation(let held): state.held = held
        default: break
        }
    }

    private func connectionClosed(_ id: UUID) {
        guard connection?.id == id else { return }
        connection = nil
    }

    private func hostExited(_ child: ManagedProcess, status: Int32) {
        guard process === child else { return }
        process = nil
        connection?.close()
        connection = nil
        diagnostics.append(Data("\nsimhost exited \(status)\n".utf8))
    }

    private var lastDiagnostics: String {
        String(decoding: diagnostics.snapshot, as: UTF8.self)
            .split(whereSeparator: \.isNewline).suffix(2).joined(separator: " ")
    }
}

/// One open connection to the host. Reads happen on a queue of their own and writes are serialized,
/// because a client that cannot take the host's state messages is dropped by the host.
final class SimHostConnection: @unchecked Sendable {
    let id = UUID()

    private let fd: Int32
    private let queue = DispatchQueue(label: "previewd.simhost", qos: .userInteractive)
    private let writeLock = NSLock()
    private let lock = NSLock()
    private var reader: SimHostWire.Reader
    private var source: DispatchSourceRead?
    private var open = true
    private let onState: @Sendable (SimHostState) -> Void
    private let onClose: @Sendable (UUID) -> Void

    init(
        fd: Int32, reader: SimHostWire.Reader,
        onState: @escaping @Sendable (SimHostState) -> Void, onClose: @escaping @Sendable (UUID) -> Void
    ) {
        self.fd = fd
        self.reader = reader
        self.onState = onState
        self.onClose = onClose
    }

    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return open
    }

    /// Starts reading the host's messages. The descriptor is closed under the write lock, so a
    /// write that passed the open check finishes on this socket before its number can be handed to
    /// another file.
    func start() {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.readAvailable() }
        source.setCancelHandler { [fd, writeLock] in
            writeLock.lock()
            Darwin.close(fd)
            writeLock.unlock()
        }
        lock.lock()
        self.source = source
        lock.unlock()
        source.resume()
    }

    func send(_ input: SimHostWire.Input) throws {
        try write(SimHostWire.input(input))
    }

    func close() {
        lock.lock()
        guard open else {
            lock.unlock()
            return
        }
        open = false
        let source = self.source
        self.source = nil
        lock.unlock()
        source?.cancel()
        onClose(id)
    }

    private func readAvailable() {
        var buffer = [UInt8](repeating: 0, count: 65536)
        let count = Darwin.read(fd, &buffer, buffer.count)
        if count < 0 {
            if errno == EINTR || errno == EAGAIN { return }
            close()
            return
        }
        guard count > 0 else {
            close()
            return
        }
        for message in reader.read(Data(buffer[0..<count])) {
            if case .state(let state) = message { onState(SimHostState(state)) }
        }
    }

    private func write(_ data: Data) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard isOpen else { throw SimHostProblem("the connection to simhost is closed") }
        var offset = 0
        while offset < data.count {
            let written = data.withUnsafeBytes { bytes in
                Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), data.count - offset)
            }
            if written < 0 {
                if errno == EINTR { continue }
                throw SimHostProblem("writing to simhost failed: \(String(cString: strerror(errno)))")
            }
            if written == 0 { throw SimHostProblem("simhost took no bytes") }
            offset += written
        }
    }
}

/// What went wrong on the socket, in words a session can put in an error.
struct SimHostProblem: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

enum SimHostSocket {
    static func connect(path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else {
            Darwin.close(fd)
            return nil
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }
}

/// The first exchange: hello, the welcome that numbers this client, and the state that says where
/// the hinge is and which panel is lit. The state can trail the welcome by a moment, so the host
/// gets a short grace to say it before the greeting ends.
enum SimHostHandshake {
    struct Greeting {
        var client: UInt32
        var state: SimHostState
        var reader: SimHostWire.Reader
    }

    static func greet(fd: Int32, name: String, grace: TimeInterval) throws -> Greeting {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        try write(SimHostWire.hello(name: name), to: fd)
        var reader = SimHostWire.Reader()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var client: UInt32?
        var state = SimHostState()
        var stateSeen = false
        var stateDeadline: Date?
        let welcomeDeadline = Date().addingTimeInterval(5)
        while true {
            let limit = stateDeadline ?? welcomeDeadline
            let remaining = limit.timeIntervalSinceNow
            if remaining <= 0 { break }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&descriptor, 1, Int32(max(1, min(1000, remaining * 1000))))
            if ready < 0 {
                if errno == EINTR { continue }
                throw SimHostProblem("waiting for simhost failed: \(String(cString: strerror(errno)))")
            }
            if ready == 0 { continue }
            let count = Darwin.recv(fd, &buffer, buffer.count, 0)
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw SimHostProblem("reading from simhost failed: \(String(cString: strerror(errno)))")
            }
            guard count > 0 else { throw SimHostProblem("simhost closed the connection") }
            for message in reader.read(Data(buffer[0..<count])) {
                switch message {
                case .welcome(_, let number):
                    client = number
                    if stateDeadline == nil { stateDeadline = Date().addingTimeInterval(grace) }
                case .state(let heard):
                    state = SimHostState(heard)
                    stateSeen = true
                default:
                    break
                }
            }
            if client != nil, stateSeen { break }
        }
        guard let client else { throw SimHostProblem("simhost did not answer the greeting") }
        return Greeting(client: client, state: state, reader: reader)
    }

    private static func write(_ data: Data, to fd: Int32) throws {
        var offset = 0
        while offset < data.count {
            let written = data.withUnsafeBytes { bytes in
                Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), data.count - offset)
            }
            if written < 0 {
                if errno == EINTR { continue }
                throw SimHostProblem("writing the greeting failed: \(String(cString: strerror(errno)))")
            }
            if written == 0 { throw SimHostProblem("simhost took no greeting") }
            offset += written
        }
    }
}
