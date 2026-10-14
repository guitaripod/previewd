import Foundation
import PreviewWire

public enum BuildError: Error, Sendable, Equatable {
    case noProject(String)
    case noScheme(String)
    case unreadable(String)
    case generator(String)
}

public struct ResolvedProject: Sendable, Equatable {
    public var container: String
    public var directory: String
    public var generator: String?
    public var name: String

    public var flag: String { container.hasSuffix(".xcworkspace") ? "-workspace" : "-project" }
}

public struct BuildProduct: Sendable, Equatable {
    public var appPath: String
    public var bundleID: String
    public var name: String
}

public struct BuildOutcome: Sendable {
    public var report: BuildReport
    public var product: BuildProduct?
}

/// Builds an app for the simulator the way a person would from Xcode's menu, minus the window:
/// the same project, the same scheme, a cache of its own so that the second build is the one that
/// is quick.
public struct XcodeBuilder: Sendable {
    public let cache: String

    public init(cache: String) {
        self.cache = cache
        try? FileManager.default.createDirectory(atPath: cache, withIntermediateDirectories: true)
    }

    public func resolve(_ reference: ProjectRef) throws -> ResolvedProject {
        let path = (reference.path as NSString).expandingTildeInPath
        if path.hasSuffix(".xcodeproj") || path.hasSuffix(".xcworkspace") {
            let directory = (path as NSString).deletingLastPathComponent
            return ResolvedProject(
                container: path, directory: directory, generator: nil,
                name: ((path as NSString).lastPathComponent as NSString).deletingPathExtension)
        }
        guard let found = ProjectDiscovery.find(in: path).first else { throw BuildError.noProject(path) }
        switch found.kind {
        case .workspace, .project:
            return ResolvedProject(
                container: found.path, directory: (found.path as NSString).deletingLastPathComponent, generator: nil,
                name: found.name)
        case .generated:
            let directory = (found.path as NSString).deletingLastPathComponent
            let container = (directory as NSString).appendingPathComponent("\(found.name).xcodeproj")
            return ResolvedProject(container: container, directory: directory, generator: found.path, name: found.name)
        }
    }

    public func derivedData(for project: ResolvedProject) -> String {
        let name = project.name.filter { $0.isLetter || $0.isNumber }
        return (cache as NSString).appendingPathComponent("\(name)-\(Self.shortHash(project.container))")
    }

    public func prepare(_ project: ResolvedProject) async throws {
        guard let spec = project.generator else { return }
        let manager = FileManager.default
        let pbxproj = (project.container as NSString).appendingPathComponent("project.pbxproj")
        if let generatedAt = (try? manager.attributesOfItem(atPath: pbxproj))?[.modificationDate] as? Date,
            let specAt = (try? manager.attributesOfItem(atPath: spec))?[.modificationDate] as? Date, generatedAt >= specAt
        {
            return
        }
        let output = try await ProcessRunner.run(
            "/usr/bin/env", ["xcodegen", "generate", "--spec", spec], directory: project.directory, timeout: 180)
        guard output.succeeded else {
            throw BuildError.generator(output.errorText.isEmpty ? output.text : output.errorText)
        }
    }

    public func schemes(_ project: ResolvedProject) async throws -> [String] {
        try await prepare(project)
        let output = try await ProcessRunner.run(
            "/usr/bin/xcodebuild", [project.flag, project.container, "-list", "-json"], timeout: 120)
        guard output.succeeded else { throw BuildError.unreadable(output.errorText) }
        return try Self.schemes(from: output.stdout)
    }

    static func schemes(from data: Data) throws -> [String] {
        let json = try Self.jsonObject(from: data)
        if let section = (json["project"] ?? json["workspace"]) as? [String: Any],
            let schemes = section["schemes"] as? [String]
        {
            return schemes
        }
        return []
    }

    public func product(_ project: ResolvedProject, scheme: String) async throws -> BuildProduct {
        let output = try await ProcessRunner.run(
            "/usr/bin/xcodebuild",
            [project.flag, project.container, "-scheme", scheme, "-configuration", "Debug", "-sdk", "iphonesimulator",
                "-destination", "generic/platform=iOS Simulator", "-derivedDataPath", derivedData(for: project),
                "-showBuildSettings", "-json"], timeout: 180)
        guard output.succeeded else { throw BuildError.unreadable(output.errorText) }
        return try Self.product(from: output.stdout)
    }

    static func product(from data: Data) throws -> BuildProduct {
        guard let start = data.firstIndex(of: UInt8(ascii: "[")) else { throw BuildError.unreadable("no build settings") }
        let object = try JSONSerialization.jsonObject(with: data[start...])
        guard let targets = object as? [[String: Any]] else { throw BuildError.unreadable("build settings shape") }
        for target in targets {
            guard let settings = target["buildSettings"] as? [String: Any],
                settings["WRAPPER_EXTENSION"] as? String == "app",
                let directory = settings["TARGET_BUILD_DIR"] as? String,
                let product = settings["FULL_PRODUCT_NAME"] as? String,
                let bundleID = settings["PRODUCT_BUNDLE_IDENTIFIER"] as? String
            else { continue }
            return BuildProduct(
                appPath: (directory as NSString).appendingPathComponent(product), bundleID: bundleID,
                name: (settings["PRODUCT_NAME"] as? String) ?? (product as NSString).deletingPathExtension)
        }
        throw BuildError.unreadable("this scheme builds no app")
    }

    public func build(
        _ project: ResolvedProject, scheme: String, trigger: String, path: ReloadPath, reusing known: BuildProduct? = nil,
        settings: [String] = [], onProgress: @escaping @Sendable (String) -> Void = { _ in }
    ) async -> BuildOutcome {
        let clock = ContinuousClock()
        let start = clock.now
        let reader = ReaderBox()
        var failure: String?
        do {
            try await prepare(project)
            let output = try await ProcessRunner.run(
                "/usr/bin/xcodebuild",
                [project.flag, project.container, "-scheme", scheme, "-configuration", "Debug", "-sdk",
                    "iphonesimulator", "-destination", "generic/platform=iOS Simulator", "-derivedDataPath",
                    derivedData(for: project), "build", "COMPILER_INDEX_STORE_ENABLE=NO"] + settings,
                timeout: 1800
            ) { line in
                reader.read(line)
                if let stage = reader.stage { onProgress(stage) }
            }
            if !output.succeeded && reader.errors.isEmpty {
                failure = Self.lastWords(of: output.errorText.isEmpty ? output.text : output.errorText)
            }
        } catch {
            failure = "\(error)"
        }
        var issues = reader.issues.filter { $0.severity == .error }
        issues.append(contentsOf: reader.issues.filter { $0.severity == .warning }.prefix(20))
        if let failure { issues.append(BuildIssue(severity: .error, message: failure)) }
        let ok = issues.allSatisfy { $0.severity != .error } && reader.succeeded
        let seconds = Double((clock.now - start).components.seconds)
            + Double((clock.now - start).components.attoseconds) / 1e18
        var product: BuildProduct?
        if ok {
            if let known {
                product = known
            } else {
                product = try? await self.product(project, scheme: scheme)
            }
        }
        let report = BuildReport(ok: ok, path: path, trigger: trigger, seconds: seconds, finishedAt: Date(), issues: issues)
        return BuildOutcome(report: report, product: product)
    }

    static func lastWords(of text: String) -> String {
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return lines.suffix(3).joined(separator: " ")
    }

    private static func jsonObject(from data: Data) throws -> [String: Any] {
        guard let start = data.firstIndex(of: UInt8(ascii: "{")) else { throw BuildError.unreadable("no json") }
        guard let object = try JSONSerialization.jsonObject(with: data[start...]) as? [String: Any] else {
            throw BuildError.unreadable("json shape")
        }
        return object
    }

    static func shortHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16).prefix(8).description
    }
}

/// The reader a running build writes into from its output callback, which may come from any
/// thread.
final class ReaderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var reader = BuildLogReader()

    func read(_ line: String) {
        lock.lock()
        reader.read(line: line)
        lock.unlock()
    }

    var stage: String? {
        lock.lock()
        defer { lock.unlock() }
        return reader.stage
    }

    var issues: [BuildIssue] {
        lock.lock()
        defer { lock.unlock() }
        return reader.issues
    }

    var errors: [BuildIssue] {
        lock.lock()
        defer { lock.unlock() }
        return reader.errors
    }

    var succeeded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return reader.succeeded
    }
}
