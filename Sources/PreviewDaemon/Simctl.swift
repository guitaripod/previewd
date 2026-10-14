import Foundation
import PreviewWire

public struct SimRuntime: Codable, Sendable, Equatable {
    public struct DeviceType: Codable, Sendable, Equatable {
        public var name: String
        public var identifier: String
    }

    public var identifier: String
    public var name: String
    public var platform: String?
    public var version: String
    public var isAvailable: Bool?
    public var supportedDeviceTypes: [DeviceType]?

    public var usable: Bool { isAvailable ?? true }
}

public struct SimDevice: Codable, Sendable, Equatable {
    public var udid: String
    public var name: String
    public var state: String
    public var isAvailable: Bool?
    public var deviceTypeIdentifier: String?

    public var booted: Bool { state == "Booted" }
}

struct SimRuntimeList: Codable {
    var runtimes: [SimRuntime]
}

struct SimDeviceList: Codable {
    var devices: [String: [SimDevice]]
}

public enum SimctlError: Error, Sendable, Equatable {
    case failed(String)
    case unreadable(String)
}

/// What a session needs from a simulator. A protocol so the session's state machine can be run
/// against a fake on a machine that has no Xcode.
public protocol SimulatorControl: Sendable {
    func runtimes() async throws -> [SimRuntime]
    func devices() async throws -> [(runtime: String, device: SimDevice)]
    func create(name: String, deviceType: String, runtime: String) async throws -> String
    func boot(_ udid: String) async throws
    func shutdown(_ udid: String) async throws
    func delete(_ udid: String) async throws
    func install(_ udid: String, app: String) async throws
    func launch(
        _ udid: String, bundleID: String, arguments: [String], environment: [String: String]
    ) async throws -> Int32
    func terminate(_ udid: String, bundleID: String) async throws
    func setAppearance(_ udid: String, _ appearance: String) async throws
    func setContentSize(_ udid: String, _ size: String) async throws
    func openURL(_ udid: String, _ url: String) async throws
}

/// `xcrun simctl` against previewd's own device set. The set is private on purpose: Simulator.app
/// shows only the default one and takes over the screen of every device it presents, which
/// would starve the stream, and a device nobody else can see is a device nobody else can break.
public struct Simctl: SimulatorControl {
    public let set: String

    public init(set: String) {
        self.set = set
        try? FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
    }

    private func run(_ arguments: [String], environment: [String: String] = [:], timeout: TimeInterval = 180)
        async throws -> ProcessOutput
    {
        let output = try await ProcessRunner.run(
            "/usr/bin/xcrun", ["simctl", "--set", set] + arguments, environment: environment, timeout: timeout)
        guard output.succeeded else {
            let reason = output.errorText.trimmingCharacters(in: .whitespacesAndNewlines)
            throw SimctlError.failed(reason.isEmpty ? "simctl \(arguments.first ?? "") exited \(output.status)" : reason)
        }
        return output
    }

    public func runtimes() async throws -> [SimRuntime] {
        let output = try await ProcessRunner.run(
            "/usr/bin/xcrun", ["simctl", "list", "runtimes", "-j"], timeout: 60)
        guard output.succeeded else { throw SimctlError.failed(output.errorText) }
        do {
            return try JSONDecoder().decode(SimRuntimeList.self, from: output.stdout).runtimes
        } catch {
            throw SimctlError.unreadable("runtimes: \(error)")
        }
    }

    public func devices() async throws -> [(runtime: String, device: SimDevice)] {
        let output = try await run(["list", "devices", "-j"], timeout: 60)
        do {
            let list = try JSONDecoder().decode(SimDeviceList.self, from: output.stdout)
            return list.devices.flatMap { runtime, devices in devices.map { (runtime, $0) } }
        } catch {
            throw SimctlError.unreadable("devices: \(error)")
        }
    }

    public func create(name: String, deviceType: String, runtime: String) async throws -> String {
        let output = try await run(["create", name, deviceType, runtime])
        let udid = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard UUID(uuidString: udid) != nil else { throw SimctlError.unreadable("create answered \(udid)") }
        return udid
    }

    public func boot(_ udid: String) async throws {
        _ = try await run(["bootstatus", udid, "-b"], timeout: 300)
    }

    public func shutdown(_ udid: String) async throws {
        _ = try await run(["shutdown", udid])
    }

    public func delete(_ udid: String) async throws {
        _ = try await run(["delete", udid])
    }

    public func install(_ udid: String, app: String) async throws {
        _ = try await run(["install", udid, app])
    }

    public func launch(
        _ udid: String, bundleID: String, arguments: [String], environment: [String: String]
    ) async throws -> Int32 {
        var childEnvironment: [String: String] = [:]
        for (key, value) in environment { childEnvironment["SIMCTL_CHILD_\(key)"] = value }
        let output = try await run(
            ["launch", "--terminate-running-process", udid, bundleID] + arguments, environment: childEnvironment)
        guard let pid = Self.processIdentifier(in: output.text) else {
            throw SimctlError.unreadable("launch answered \(output.text)")
        }
        return pid
    }

    public func terminate(_ udid: String, bundleID: String) async throws {
        _ = try? await run(["terminate", udid, bundleID], timeout: 30)
    }

    public func setAppearance(_ udid: String, _ appearance: String) async throws {
        _ = try await run(["ui", udid, "appearance", appearance], timeout: 30)
    }

    public func setContentSize(_ udid: String, _ size: String) async throws {
        _ = try await run(["ui", udid, "content_size", size], timeout: 30)
    }

    public func openURL(_ udid: String, _ url: String) async throws {
        _ = try await run(["openurl", udid, url], timeout: 30)
    }

    /// `simctl launch` prints `bundle.id: 12345`; the number is the process to watch.
    static func processIdentifier(in output: String) -> Int32? {
        for line in output.split(separator: "\n").reversed() {
            guard let colon = line.lastIndex(of: ":") else { continue }
            let tail = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let pid = Int32(tail) { return pid }
        }
        return nil
    }
}

extension SimRuntime {
    var fact: RuntimeFact {
        RuntimeFact(
            identifier: identifier, name: name, platform: platform ?? Self.platformName(from: identifier),
            version: version, available: usable,
            deviceTypes: (supportedDeviceTypes ?? []).map { DeviceTypeFact(identifier: $0.identifier, name: $0.name) })
    }

    static func platformName(from identifier: String) -> String {
        guard let last = identifier.split(separator: ".").last else { return "" }
        return last.split(separator: "-").first.map(String.init) ?? ""
    }
}
