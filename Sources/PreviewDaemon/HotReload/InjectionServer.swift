import Foundation

/// How a library handed to a running app came out.
public enum LoadOutcome: Sendable, Equatable {
    case injected
    case failed
    case timedOut
    case disconnected
}

/// One question waiting for one answer from a socket reader on another thread. The answer, or the
/// clock running out, whichever comes first, ends the wait; the other is dropped.
final class Rendezvous<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: (id: Int, continuation: CheckedContinuation<Value, Never>)?
    private var counter = 0

    func wait(timeout: TimeInterval, onTimeout: Value, begin: @Sendable () -> Void) async -> Value {
        await withCheckedContinuation { continuation in
            let id = lock.withLock {
                counter += 1
                pending = (counter, continuation)
                return counter
            }
            begin()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [self] in resolve(id: id, with: onTimeout) }
        }
    }

    func fulfill(_ value: Value) {
        let taken = lock.withLock { () -> CheckedContinuation<Value, Never>? in
            defer { pending = nil }
            return pending?.continuation
        }
        taken?.resume(returning: value)
    }

    private func resolve(id: Int, with value: Value) {
        let taken = lock.withLock { () -> CheckedContinuation<Value, Never>? in
            guard pending?.id == id else { return nil }
            defer { pending = nil }
            return pending?.continuation
        }
        taken?.resume(returning: value)
    }
}

/// An app on a simulator that loaded the InjectionNext client and is waiting to be told what to
/// load.
public final class InjectionClient: @unchecked Sendable {
    public let udid: String
    public let home: String
    private let descriptor: Int32
    private let lock = NSLock()
    private var facts = (platform: "", arch: "arm64", tmpPath: "")
    private var open = true
    private let answers = Rendezvous<LoadOutcome>()

    init(descriptor: Int32, udid: String, home: String) {
        self.descriptor = descriptor
        self.udid = udid
        self.home = home
    }

    public var arch: String { lock.withLock { facts.arch } }
    public var tmpPath: String { lock.withLock { facts.tmpPath } }
    public var isOpen: Bool { lock.withLock { open } }

    func learn(platform: String? = nil, arch: String? = nil, tmpPath: String? = nil) {
        lock.withLock {
            if let platform { facts.platform = platform }
            if let arch { facts.arch = arch }
            if let tmpPath { facts.tmpPath = tmpPath.hasSuffix("/") ? String(tmpPath.dropLast()) : tmpPath }
        }
    }

    func send(_ data: Data) -> Bool { LoopbackSocket.transmit(descriptor, data) }

    func answered(_ outcome: LoadOutcome) { answers.fulfill(outcome) }

    func close() {
        let wasOpen = lock.withLock { () -> Bool in
            defer { open = false }
            return open
        }
        guard wasOpen else { return }
        LoopbackSocket.release(descriptor)
        answers.fulfill(.disconnected)
    }

    /// Asks the app to load a library and waits for it to say how that went.
    public func load(_ path: String, timeout: TimeInterval) async -> LoadOutcome {
        guard isOpen else { return .disconnected }
        return await answers.wait(timeout: timeout, onTimeout: .timedOut) {
            if !send(InjectionWire.load(path)) { answers.fulfill(.disconnected) }
        }
    }
}

/// The refresh hook inside an app: told to rebuild the screen after a library was loaded, and
/// saying when the first frame of the rebuilt screen was committed.
public final class RefreshHook: @unchecked Sendable {
    public let udid: String
    private let descriptor: Int32
    private let lock = NSLock()
    private var open = true
    private let commits = Rendezvous<Bool>()

    init(descriptor: Int32, udid: String) {
        self.descriptor = descriptor
        self.udid = udid
    }

    public var isOpen: Bool { lock.withLock { open } }

    func committed() { commits.fulfill(true) }

    func close() {
        let wasOpen = lock.withLock { () -> Bool in
            defer { open = false }
            return open
        }
        guard wasOpen else { return }
        LoopbackSocket.release(descriptor)
        commits.fulfill(false)
    }

    /// Rebuilds the app's screen and waits for the frame. False when the hook is gone or did not
    /// answer in time; the screen may still have changed.
    public func refresh(timeout: TimeInterval) async -> Bool {
        guard isOpen else { return false }
        return await commits.wait(timeout: timeout, onTimeout: false) {
            if !LoopbackSocket.transmit(descriptor, Data("R".utf8)) { commits.fulfill(false) }
        }
    }
}

/// Stands where InjectionNext's own server stands, on its fixed port, so the client library that
/// is loaded into an app finds a server that knows which simulator it is on. It speaks only the
/// part of the protocol a simulator needs and never touches any other program that might be
/// listening there.
public final class InjectionServer: @unchecked Sendable {
    public enum State: Sendable, Equatable {
        case stopped
        case listening(port: Int, hookPort: Int)
        case unavailable(String)
    }

    public static let defaultPort = 8887

    private let requestedPort: Int
    private let xcodeApplication: String
    private let lock = NSLock()
    private var current = State.stopped
    private var clients: [String: InjectionClient] = [:]
    private var hooks: [String: RefreshHook] = [:]
    private var stopping = false

    public init(port: Int = InjectionServer.defaultPort, xcodeApplication: String) {
        requestedPort = port
        self.xcodeApplication = xcodeApplication
    }

    public var state: State { lock.withLock { current } }

    public var isListening: Bool {
        if case .listening = state { return true }
        return false
    }

    public var hookPort: Int? {
        if case .listening(_, let port) = state { return port }
        return nil
    }

    public var port: Int? {
        if case .listening(let port, _) = state { return port }
        return nil
    }

    @discardableResult
    public func start() -> State {
        guard !isListening else { return state }
        if requestedPort != 0, LoopbackSocket.isTaken(port: requestedPort) {
            return settle(.unavailable("Port \(requestedPort) is already in use by another program"))
        }
        guard let main = LoopbackSocket.openListener(port: requestedPort) else {
            return settle(.unavailable("Port \(requestedPort) could not be opened"))
        }
        guard let hook = LoopbackSocket.openListener(port: 0) else {
            LoopbackSocket.release(main.descriptor)
            return settle(.unavailable("The refresh port could not be opened"))
        }
        lock.withLock { stopping = false }
        Thread.detachNewThread { [self] in acceptClients(main.descriptor) }
        Thread.detachNewThread { [self] in acceptHooks(hook.descriptor) }
        return settle(.listening(port: main.port, hookPort: hook.port))
    }

    public func stop() {
        let (openClients, openHooks) = lock.withLock { () -> ([InjectionClient], [RefreshHook]) in
            stopping = true
            defer {
                clients = [:]
                hooks = [:]
                current = .stopped
            }
            return (Array(clients.values), Array(hooks.values))
        }
        for client in openClients { client.close() }
        for hook in openHooks { hook.close() }
    }

    private func settle(_ state: State) -> State {
        lock.withLock { current = state }
        return state
    }

    public func client(for udid: String) -> InjectionClient? {
        lock.withLock { clients[udid.uppercased()] }.flatMap { $0.isOpen ? $0 : nil }
    }

    public func hook(for udid: String) -> RefreshHook? {
        lock.withLock { hooks[udid.uppercased()] }.flatMap { $0.isOpen ? $0 : nil }
    }

    private var isStopping: Bool { lock.withLock { stopping } }

    private func acceptClients(_ listener: Int32) {
        while !isStopping {
            guard let descriptor = LoopbackSocket.acceptConnection(listener, milliseconds: 250) else { continue }
            Thread.detachNewThread { [self] in serveClient(descriptor) }
        }
        LoopbackSocket.release(listener)
    }

    private func acceptHooks(_ listener: Int32) {
        while !isStopping {
            guard let descriptor = LoopbackSocket.acceptConnection(listener, milliseconds: 250) else { continue }
            Thread.detachNewThread { [self] in serveHook(descriptor) }
        }
        LoopbackSocket.release(listener)
    }

    private func serveClient(_ descriptor: Int32) {
        var decoder = ClientMessageDecoder()
        var client: InjectionClient?
        while let data = LoopbackSocket.receive(descriptor) {
            guard let messages = try? decoder.feed(data) else { break }
            for message in messages {
                switch message {
                case .hello(_, let home):
                    guard let udid = SimulatorRouting.udid(inHome: home) else {
                        LoopbackSocket.release(descriptor)
                        return
                    }
                    let known = InjectionClient(descriptor: descriptor, udid: udid, home: home)
                    let previous = lock.withLock { () -> InjectionClient? in
                        defer { clients[udid] = known }
                        return clients[udid]
                    }
                    previous?.close()
                    client = known
                    _ = known.send(InjectionWire.xcodePath(xcodeApplication))
                case .platform(let platform, let arch): client?.learn(platform: platform, arch: arch)
                case .tmpPath(let path): client?.learn(tmpPath: path)
                case .injected: client?.answered(.injected)
                case .failed: client?.answered(.failed)
                case .executable, .projectRoot, .unhide, .ignored: break
                }
            }
        }
        client?.close()
        if let client {
            lock.withLock { if clients[client.udid] === client { clients[client.udid] = nil } }
        } else {
            LoopbackSocket.release(descriptor)
        }
    }

    private func serveHook(_ descriptor: Int32) {
        var buffer = Data()
        var hook: RefreshHook?
        while let data = LoopbackSocket.receive(descriptor) {
            buffer.append(data)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...newline)
                if hook == nil, line.hasPrefix("H"), let udid = SimulatorRouting.udid(inHome: String(line.dropFirst())) {
                    let known = RefreshHook(descriptor: descriptor, udid: udid)
                    let previous = lock.withLock { () -> RefreshHook? in
                        defer { hooks[udid] = known }
                        return hooks[udid]
                    }
                    previous?.close()
                    hook = known
                } else if line.hasPrefix("D") {
                    hook?.committed()
                }
            }
        }
        hook?.close()
        if let hook {
            lock.withLock { if hooks[hook.udid] === hook { hooks[hook.udid] = nil } }
        } else {
            LoopbackSocket.release(descriptor)
        }
    }
}
