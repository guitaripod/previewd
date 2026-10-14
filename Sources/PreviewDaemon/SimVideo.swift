import Foundation
import PreviewWire

/// Meta's `sim-video`, shipped inside the idb release: the one tool found that streams a
/// simulator's screen as it changes. Pinned to a release and a checksum, because a tool that
/// is downloaded and run has to be exactly the one that was tried.
public enum SimVideoRelease {
    public static let version = "1.7.2"
    public static let archive = "idb-companion.macos-arm64.tar.gz"
    public static let sha256 = "d6d7a7cf7e4a4b804c31cd084850ee6524d5a8dc56f0ebedc5a19abaadd5457f"
    public static var url: String {
        "https://github.com/facebook/idb/releases/download/v\(version)/\(archive)"
    }
}

public struct SimVideoTool: Sendable {
    public let home: String

    public init(home: String) {
        self.home = home
    }

    public var installDirectory: String {
        (home as NSString).appendingPathComponent("tools/idb-\(SimVideoRelease.version)")
    }

    /// The tool to run, if one is there: an explicit path from the environment first, then the
    /// copy previewd installed itself.
    public func locate(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let manager = FileManager.default
        if let explicit = environment["PREVIEWD_SIM_VIDEO"], manager.isExecutableFile(atPath: explicit) { return explicit }
        let installed = (installDirectory as NSString).appendingPathComponent("sim-video")
        return manager.isExecutableFile(atPath: installed) ? installed : nil
    }

    public func install(onProgress: @escaping @Sendable (Double, String) -> Void) async throws {
        let manager = FileManager.default
        try manager.createDirectory(atPath: installDirectory, withIntermediateDirectories: true)
        let archive = (installDirectory as NSString).appendingPathComponent(SimVideoRelease.archive)
        onProgress(0.05, "Downloading the screen streamer")
        let curl = try await ProcessRunner.run(
            "/usr/bin/curl", ["-fsSL", "--retry", "3", "-o", archive, SimVideoRelease.url], timeout: 600)
        guard curl.succeeded else { throw SimctlError.failed("download failed: \(curl.errorText)") }
        onProgress(0.6, "Checking the download")
        let sum = try await ProcessRunner.run("/usr/bin/shasum", ["-a", "256", archive], timeout: 120)
        let digest = sum.text.split(separator: " ").first.map(String.init) ?? ""
        guard digest == SimVideoRelease.sha256 else {
            try? manager.removeItem(atPath: archive)
            throw SimctlError.failed("the download does not match the release checksum")
        }
        onProgress(0.8, "Unpacking")
        let untar = try await ProcessRunner.run(
            "/usr/bin/tar", ["-xzf", archive, "-C", installDirectory], timeout: 120)
        guard untar.succeeded else { throw SimctlError.failed("unpack failed: \(untar.errorText)") }
        try? manager.removeItem(atPath: archive)
        onProgress(1.0, "Ready")
    }
}

/// One running `sim-video stream` for one device, turning its endless run of JPEGs into frames
/// on a hub. Its input is held open for as long as it should run, because the tool reads the end
/// of its input as the order to stop.
public final class SimVideoStream: @unchecked Sendable {
    private let process: ManagedProcess
    private let hub: FrameHub
    private let lock = NSLock()
    private var framer = JPEGFramer()
    private var diagnostics = Data()
    private let frames: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let clock = ContinuousClock()
    private let began: ContinuousClock.Instant

    public init(tool: String, set: String, udid: String, scale: Double, quality: Double, hub: FrameHub) {
        self.hub = hub
        began = clock.now
        (frames, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        process = ManagedProcess(
            executable: tool,
            arguments: [
                "stream", "--set", set, "--udid", udid, "--encoding", "mjpeg", "--fps", "0", "--scale", "\(scale)",
                "--compression-quality", "\(quality)",
            ])
    }

    public var isRunning: Bool { process.isRunning }

    public var lastDiagnostics: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: diagnostics.suffix(1200), as: UTF8.self)
    }

    public func start(onExit: @escaping @Sendable (Int32) -> Void) throws {
        let pump = Task { [frames, hub, clock, began] in
            for await jpeg in frames {
                let elapsed = clock.now - began
                let micros = UInt64(max(0, elapsed.components.seconds)) * 1_000_000
                    + UInt64(max(0, elapsed.components.attoseconds) / 1_000_000_000_000)
                await hub.publish(jpeg, microseconds: micros)
            }
        }
        try process.start(
            onOutput: { [weak self] chunk in
                guard let self else { return }
                self.lock.lock()
                let complete = self.framer.feed(chunk)
                self.lock.unlock()
                for jpeg in complete { self.continuation.yield(jpeg) }
            },
            onError: { [weak self] chunk in
                guard let self else { return }
                self.lock.lock()
                self.diagnostics.append(chunk)
                if self.diagnostics.count > 8192 { self.diagnostics.removeFirst(self.diagnostics.count - 8192) }
                self.lock.unlock()
            },
            onExit: { [continuation] status in
                continuation.finish()
                _ = pump
                onExit(status)
            })
    }

    public func stop() async {
        process.closeInput()
        for _ in 0..<20 where process.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        if process.isRunning { process.terminate() }
        continuation.finish()
    }
}
