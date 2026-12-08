import Foundation

/// `simhost`, which drives a simulator's input from this Mac without a process for every call.
/// Pinned to a revision, because a tool that is built from source has to be exactly the one that
/// was tried.
public enum SimHostRelease {
    public static let revision = "2b0009490c8464c9a4db46779f8c30d2601c9bf4"
    public static let repository = "https://github.com/InsaneArts/simhost.git"
}

public struct SimHostTool: Sendable {
    public let home: String

    public init(home: String) {
        self.home = home
    }

    public var installDirectory: String {
        (home as NSString).appendingPathComponent("tools/simhost-\(SimHostRelease.revision)")
    }

    /// The tool to run, if one is there: an explicit path from the environment first, then the
    /// copy previewd built itself.
    public func locate(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let manager = FileManager.default
        if let explicit = environment["PREVIEWD_SIMHOST"], manager.isExecutableFile(atPath: explicit) { return explicit }
        let installed = (installDirectory as NSString).appendingPathComponent("simhost")
        return manager.isExecutableFile(atPath: installed) ? installed : nil
    }

    /// Clones the pinned revision into a folder of its own, builds it there, keeps the one binary
    /// and takes the clone away, so an install leaves nothing but the tool.
    public func install(onProgress: @escaping @Sendable (Double, String) -> Void) async throws {
        let manager = FileManager.default
        let clone = (NSTemporaryDirectory() as NSString).appendingPathComponent("simhost-\(UUID().uuidString)")
        defer { try? manager.removeItem(atPath: clone) }
        onProgress(0.05, "Fetching simhost")
        let fetched = try await ProcessRunner.run(
            "/usr/bin/git", ["clone", "--quiet", SimHostRelease.repository, clone], timeout: 600)
        guard fetched.succeeded else { throw SimctlError.failed("clone failed: \(fetched.errorText)") }
        let checkedOut = try await ProcessRunner.run(
            "/usr/bin/git", ["-C", clone, "checkout", "--quiet", SimHostRelease.revision], timeout: 120)
        guard checkedOut.succeeded else { throw SimctlError.failed("checkout failed: \(checkedOut.errorText)") }
        onProgress(0.2, "Building simhost")
        let built = try await ProcessRunner.run(
            "/usr/bin/swift", ["build", "-c", "release", "--package-path", clone], timeout: 1800)
        guard built.succeeded else {
            throw SimctlError.failed("the build stopped: \(built.errorText.isEmpty ? built.text : built.errorText)")
        }
        onProgress(0.9, "Installing")
        let binary = (clone as NSString).appendingPathComponent(".build/release/simhost")
        guard manager.isExecutableFile(atPath: binary) else {
            throw SimctlError.failed("the build left no simhost binary")
        }
        try manager.createDirectory(atPath: installDirectory, withIntermediateDirectories: true)
        let installed = (installDirectory as NSString).appendingPathComponent("simhost")
        try? manager.removeItem(atPath: installed)
        try manager.copyItem(atPath: binary, toPath: installed)
        onProgress(1.0, "Ready")
    }
}
