import Foundation
import PreviewWire

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// The library that lets the daemon ask a running app about its own screen. Its source travels
/// inside the daemon and is built on the Mac that needs it, with the Mac's own Xcode, so nothing
/// has to be checked out or downloaded and what runs is exactly what was tried.
public struct InspectorTools: Sendable {
    public let home: String

    public init(home: String) {
        self.home = home
    }

    static var sourceHash: String {
        XcodeBuilder.shortHash(InspectorSource.swift + InspectorSource.boot)
    }

    public var directory: String {
        (home as NSString).appendingPathComponent("tools/inspector-\(Self.sourceHash)")
    }

    public func locate() -> String? {
        let path = (directory as NSString).appendingPathComponent("libPreviewAgent.dylib")
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    public func install(onProgress: @escaping @Sendable (Double, String) -> Void) async throws {
        let manager = FileManager.default
        try manager.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let work = (NSTemporaryDirectory() as NSString).appendingPathComponent("previewagent-\(UUID().uuidString)")
        try manager.createDirectory(atPath: work, withIntermediateDirectories: true)
        defer { try? manager.removeItem(atPath: work) }
        try InspectorSource.swift.write(toFile: work + "/PreviewAgent.swift", atomically: true, encoding: .utf8)
        try InspectorSource.boot.write(toFile: work + "/boot.c", atomically: true, encoding: .utf8)
        onProgress(0.1, "Finding the simulator SDK")
        let sdkOutput = try await ProcessRunner.run(
            "/usr/bin/xcrun", ["--sdk", "iphonesimulator", "--show-sdk-path"], timeout: 60)
        let sdk = sdkOutput.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sdkOutput.succeeded, !sdk.isEmpty else { throw SimctlError.failed("the simulator SDK was not found") }
        let target = "arm64-apple-ios18.0-simulator"
        onProgress(0.3, "Compiling the starter")
        let clang = try await ProcessRunner.run(
            "/usr/bin/xcrun",
            ["--sdk", "iphonesimulator", "clang", "-target", target, "-isysroot", sdk, "-O2", "-fno-objc-arc", "-c",
                work + "/boot.c", "-o", work + "/boot.o"], timeout: 120)
        guard clang.succeeded else { throw SimctlError.failed("starter: \(clang.errorText)") }
        onProgress(0.5, "Compiling the inspector")
        let swiftc = try await ProcessRunner.run(
            "/usr/bin/xcrun",
            ["--sdk", "iphonesimulator", "swiftc", "-target", target, "-sdk", sdk, "-swift-version", "5", "-O", "-wmo",
                "-module-name", "PreviewAgent", "-parse-as-library", "-emit-library", work + "/PreviewAgent.swift",
                work + "/boot.o", "-Xlinker", "-install_name", "-Xlinker", "@rpath/libPreviewAgent.dylib", "-o",
                work + "/libPreviewAgent.dylib"], timeout: 600)
        guard swiftc.succeeded else { throw SimctlError.failed("inspector: \(swiftc.errorText)") }
        onProgress(0.9, "Signing")
        let sign = try await ProcessRunner.run(
            "/usr/bin/codesign", ["--force", "-s", "-", work + "/libPreviewAgent.dylib"], timeout: 60)
        guard sign.succeeded else { throw SimctlError.failed("signing: \(sign.errorText)") }
        let destination = (directory as NSString).appendingPathComponent("libPreviewAgent.dylib")
        try? manager.removeItem(atPath: destination)
        try manager.moveItem(atPath: work + "/libPreviewAgent.dylib", toPath: destination)
        onProgress(1, "Ready")
    }
}

/// Which port each session's inspector listens on. Ports are taken from a private range and are
/// remembered for the life of the daemon, so a relaunch of the same app reuses its own.
actor InspectorPorts {
    private var assigned: [String: Int] = [:]
    private let base: Int
    private let span: Int

    init(base: Int = 47_100, span: Int = 800) {
        self.base = base
        self.span = span
    }

    func port(for session: String) -> Int {
        if let known = assigned[session] { return known }
        let seed = UInt(XcodeBuilder.shortHash(session), radix: 16) ?? 0
        var candidate = base + Int(seed % UInt(span))
        let taken = Set(assigned.values)
        while taken.contains(candidate) || !Self.isFree(candidate) {
            candidate = base + ((candidate - base + 1) % span)
        }
        assigned[session] = candidate
        return candidate
    }

    func existing(_ session: String) -> Int? { assigned[session] }

    func release(_ session: String) { assigned[session] = nil }

    static func isFree(_ port: Int) -> Bool {
        #if canImport(Darwin)
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        #else
            let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }
}

public enum InspectorError: Error, Equatable {
    case notRunning
    case unreachable(String)
}

/// A line of JSON out, a line of JSON back, on the loopback socket the inspector listens on.
public enum InspectorClient {
    public static func call(port: Int, operation: String, arguments: [String: Any], timeout: TimeInterval = 8)
        async throws -> Data
    {
        var request = arguments
        request["id"] = 1
        request["op"] = operation
        guard var line = try? JSONSerialization.data(withJSONObject: request) else {
            throw InspectorError.unreachable("the request could not be written")
        }
        line.append(0x0A)
        let message = line
        return try await Task.detached(priority: .userInitiated) {
            try callBlocking(port: port, line: message, timeout: timeout)
        }.value
    }

    static func callBlocking(port: Int, line: Data, timeout: TimeInterval) throws -> Data {
        #if canImport(Darwin)
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        #else
            let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard descriptor >= 0 else { throw InspectorError.unreachable("no socket") }
        defer { close(descriptor) }
        var wait = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw InspectorError.notRunning }
        let sent = line.withUnsafeBytes { send(descriptor, $0.baseAddress, line.count, 0) }
        guard sent == line.count else { throw InspectorError.unreachable("the request was not sent") }
        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while reply.count < 16_000_000 {
            let count = recv(descriptor, &buffer, buffer.count, 0)
            if count <= 0 { break }
            reply.append(buffer, count: count)
            if reply.last == 0x0A { break }
        }
        guard !reply.isEmpty else { throw InspectorError.unreachable("the app did not answer") }
        if reply.last == 0x0A { reply.removeLast() }
        return reply
    }
}

/// Remembers which sessions have already been reopened to pick the inspector up, so an app that
/// still will not answer is not reopened again on every question.
actor InspectorRelaunches {
    private var done: Set<String> = []

    func claim(_ session: String) -> Bool { done.insert(session).inserted }

    func forget(_ session: String) { done.remove(session) }
}

/// Lets sessions' apps be asked about themselves: it adds the library and the port to every
/// launch, and answers the daemon's `inspect` route.
public final class PreviewInspector: LaunchContributor, @unchecked Sendable {
    public let tools: InspectorTools
    private let ports = InspectorPorts()
    private let relaunches = InspectorRelaunches()

    public init(home: String) {
        tools = InspectorTools(home: home)
    }

    public func additions(sessionID: String, deviceUDID: String, product: BuildProduct) async -> LaunchAdditions {
        guard let library = tools.locate() else { return LaunchAdditions() }
        let port = await ports.port(for: sessionID)
        return LaunchAdditions(libraries: [library], environment: ["PREVIEW_AGENT_PORT": String(port)])
    }

    public func call(session: String, operation: String, arguments: [String: Any]) async throws -> Data {
        guard let port = await ports.existing(session) else { throw InspectorError.notRunning }
        return try await InspectorClient.call(port: port, operation: operation, arguments: arguments)
    }

    /// Whether this is the first time a session's app is found without the inspector although the
    /// library exists: it was opened before the library was built, and one reopening fixes that.
    public func shouldReopen(session: String) async -> Bool {
        guard tools.locate() != nil else { return false }
        return await relaunches.claim(session)
    }

    public func release(session: String) async {
        await ports.release(session)
        await relaunches.forget(session)
    }
}
