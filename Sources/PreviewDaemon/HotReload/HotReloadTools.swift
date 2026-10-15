import Foundation

/// The InjectionNext release whose client library previewd loads into apps. Pinned to a release
/// and a checksum, because a library that is downloaded and put into every app that is previewed
/// has to be exactly the one that was tried.
public enum HotReloadRelease {
    public static let version = "2.0.2RC3"
    public static let archive = "InjectionNext.zip"
    public static let sha256 = "88b78e9a2c37e37d8ef04adf03bd9ac9137a7674d14b8e18d7e2f2bf0ad0e819"
    public static let clientEntry = "InjectionNext.app/Contents/Resources/iOSInjection.bundle/iOSInjection"
    public static let licenseEntry = "InjectionNext.app/Contents/Resources/LICENSE"
    public static var url: String {
        "https://github.com/johnno1962/InjectionNext/releases/download/\(version)/\(archive)"
    }
}

/// The two libraries instant updates need, kept in the daemon's home: InjectionNext's client, which
/// loads the code an edit produced, and a small hook of previewd's own that makes the app draw it.
public struct HotReloadTools: Sendable {
    public let home: String

    public init(home: String) {
        self.home = home
    }

    public var installDirectory: String {
        (home as NSString).appendingPathComponent("tools/hotreload-\(HotReloadRelease.version)")
    }

    public var clientLibrary: String { (installDirectory as NSString).appendingPathComponent("libInjectionClient.dylib") }
    public var hookLibrary: String { (installDirectory as NSString).appendingPathComponent("libRefreshHook.dylib") }
    var stamp: String { (installDirectory as NSString).appendingPathComponent("hook.stamp") }

    /// What the hook on disk was built from, so a daemon that carries a newer hook rebuilds it.
    var hookStamp: String { XcodeBuilder.shortHash(HotReloadSource.refreshHook) }

    public var isInstalled: Bool {
        let manager = FileManager.default
        guard manager.isReadableFile(atPath: clientLibrary), manager.isReadableFile(atPath: hookLibrary),
            let written = try? String(contentsOfFile: stamp, encoding: .utf8)
        else { return false }
        return written == hookStamp
    }

    /// The Xcode application `xcode-select` points at, which is what the client is told to expect.
    public static func xcodeApplication() async -> String {
        let path = (try? await ProcessRunner.run("/usr/bin/xcode-select", ["-p"], timeout: 10))?.text
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let range = path.range(of: "/Contents/Developer") else { return path }
        return String(path[path.startIndex..<range.lowerBound])
    }

    public func install(onProgress: @escaping @Sendable (Double, String) -> Void) async throws {
        let manager = FileManager.default
        try manager.createDirectory(atPath: installDirectory, withIntermediateDirectories: true)
        let archive = (installDirectory as NSString).appendingPathComponent(HotReloadRelease.archive)
        defer { try? manager.removeItem(atPath: archive) }
        onProgress(0.05, "Downloading the instant-update library")
        let curl = try await ProcessRunner.run(
            "/usr/bin/curl", ["-fsSL", "--retry", "3", "-o", archive, HotReloadRelease.url], timeout: 600)
        guard curl.succeeded else { throw SimctlError.failed("download failed: \(curl.errorText)") }
        onProgress(0.45, "Checking the download")
        let sum = try await ProcessRunner.run("/usr/bin/shasum", ["-a", "256", archive], timeout: 120)
        guard sum.text.split(separator: " ").first.map(String.init) == HotReloadRelease.sha256 else {
            throw SimctlError.failed("the download does not match the release checksum")
        }
        onProgress(0.55, "Unpacking")
        let unzip = try await ProcessRunner.run(
            "/usr/bin/unzip", ["-o", "-j", archive, HotReloadRelease.clientEntry, HotReloadRelease.licenseEntry, "-d", installDirectory],
            timeout: 120)
        guard unzip.succeeded else { throw SimctlError.failed("unpack failed: \(unzip.errorText)") }
        try replace("iOSInjection", with: "libInjectionClient.dylib")
        try replace("LICENSE", with: "LICENSE-InjectionNext")
        onProgress(0.65, "Signing it")
        try await sign(clientLibrary)
        onProgress(0.75, "Building the refresh hook")
        try await buildHook()
        try hookStamp.write(toFile: stamp, atomically: true, encoding: .utf8)
        onProgress(1.0, "Ready")
    }

    private func replace(_ name: String, with target: String) throws {
        let manager = FileManager.default
        let from = (installDirectory as NSString).appendingPathComponent(name)
        let to = (installDirectory as NSString).appendingPathComponent(target)
        try? manager.removeItem(atPath: to)
        try manager.moveItem(atPath: from, toPath: to)
    }

    /// A copy of a library has lost the signature that lived beside it in the bundle, and the
    /// loader skips an unsigned one without a word.
    private func sign(_ path: String) async throws {
        let output = try await ProcessRunner.run("/usr/bin/codesign", ["-f", "-s", "-", path], timeout: 60)
        guard output.succeeded else { throw SimctlError.failed("signing failed: \(output.errorText)") }
    }

    private func buildHook() async throws {
        let source = (installDirectory as NSString).appendingPathComponent("refresh_hook.m")
        try HotReloadSource.refreshHook.write(toFile: source, atomically: true, encoding: .utf8)
        let sdk = try await ProcessRunner.run("/usr/bin/xcrun", ["--sdk", "iphonesimulator", "--show-sdk-path"], timeout: 60)
        let sdkPath = sdk.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sdk.succeeded, !sdkPath.isEmpty else { throw SimctlError.failed("no iOS simulator SDK: \(sdk.errorText)") }
        let build = try await ProcessRunner.run(
            "/usr/bin/xcrun",
            ["--sdk", "iphonesimulator", "clang", "-arch", "arm64", "-mios-simulator-version-min=16.0", "-isysroot", sdkPath,
                "-dynamiclib", "-fobjc-arc", "-framework", "UIKit", "-framework", "QuartzCore", "-framework", "Foundation",
                source, "-o", hookLibrary], timeout: 180)
        guard build.succeeded else { throw SimctlError.failed("the hook did not build: \(build.errorText)") }
        try await sign(hookLibrary)
    }
}
