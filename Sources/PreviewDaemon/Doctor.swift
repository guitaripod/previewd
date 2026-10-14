import Foundation
import PreviewWire

/// Proves, one fact at a time, that this Mac can run a preview, and says what to do about each
/// one that it cannot. The client draws the answers as the checklist a person watches turn over;
/// nothing here is a guess, and nothing is reported as fine that was not run.
public struct Doctor: Sendable {
    public var simulator: any SimulatorControl
    public var tool: SimVideoTool
    public var home: String

    public init(simulator: any SimulatorControl, tool: SimVideoTool, home: String) {
        self.simulator = simulator
        self.tool = tool
        self.home = home
    }

    public func run() async -> [DoctorCheck] {
        var checks: [DoctorCheck] = []
        checks.append(silicon())
        let xcode = await xcodeCheck()
        checks.append(xcode)
        if xcode.state == .ok {
            checks.append(await firstLaunch())
            checks.append(await runtime())
        } else {
            checks.append(
                DoctorCheck(id: "firstLaunch", title: "Apple's license accepted", state: .working, detail: "Checked after Xcode"))
            checks.append(
                DoctorCheck(id: "runtime", title: "An iPhone to run it on", state: .working, detail: "Checked after Xcode"))
        }
        checks.append(await streamer())
        checks.append(disk())
        return checks
    }

    func silicon() -> DoctorCheck {
        #if arch(arm64)
            return DoctorCheck(id: "silicon", title: "An Apple silicon Mac", state: .ok)
        #else
            return DoctorCheck(
                id: "silicon", title: "An Apple silicon Mac", state: .failed,
                detail: "The screen streamer only runs on Apple silicon (M1 or later)")
        #endif
    }

    func xcodeCheck() async -> DoctorCheck {
        let title = "Xcode installed"
        guard let output = try? await ProcessRunner.run("/usr/bin/xcodebuild", ["-version"], timeout: 30),
            output.succeeded
        else {
            return DoctorCheck(
                id: "xcode", title: title, state: .needsYou,
                detail: "Xcode is not on this Mac yet. It is free from the App Store.", fix: "showXcodeInAppStore")
        }
        let first = output.text.split(separator: "\n").first.map(String.init) ?? "Xcode"
        return DoctorCheck(id: "xcode", title: title, state: .ok, detail: first)
    }

    func firstLaunch() async -> DoctorCheck {
        let title = "Apple's license accepted"
        guard let output = try? await ProcessRunner.run("/usr/bin/xcodebuild", ["-checkFirstLaunchStatus"], timeout: 30) else {
            return DoctorCheck(id: "firstLaunch", title: title, state: .failed, detail: "Xcode did not answer")
        }
        if output.succeeded { return DoctorCheck(id: "firstLaunch", title: title, state: .ok) }
        return DoctorCheck(
            id: "firstLaunch", title: title, state: .needsYou,
            detail: "Run this once in Terminal on the Mac: sudo xcodebuild -runFirstLaunch")
    }

    func runtime() async -> DoctorCheck {
        let title = "An iPhone to run it on"
        guard let runtimes = try? await simulator.runtimes() else {
            return DoctorCheck(id: "runtime", title: title, state: .failed, detail: "The simulator did not answer")
        }
        let phones = runtimes.filter { runtime in
            runtime.usable && (runtime.platform ?? SimRuntime.platformName(from: runtime.identifier)) == "iOS"
                && (runtime.supportedDeviceTypes ?? []).contains { $0.name.hasPrefix("iPhone") }
        }
        if let newest = phones.max(by: { PreviewSession.newer($1.version, than: $0.version) }) {
            return DoctorCheck(id: "runtime", title: title, state: .ok, detail: newest.name)
        }
        return DoctorCheck(
            id: "runtime", title: title, state: .fixable,
            detail: "The iPhone simulator has to be downloaded once. It is a large download.", fix: "downloadIOSRuntime")
    }

    func streamer() async -> DoctorCheck {
        let title = "The screen streamer"
        if let path = tool.locate(),
            let output = try? await ProcessRunner.run(path, ["--help"], timeout: 20), output.succeeded
        {
            return DoctorCheck(id: "streamer", title: title, state: .ok, detail: "sim-video \(SimVideoRelease.version)")
        }
        return DoctorCheck(
            id: "streamer", title: title, state: .fixable, detail: "A small tool that carries the picture. It will be fetched once.",
            fix: "installStreamer")
    }

    func disk() -> DoctorCheck {
        let title = "Room to build"
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: home)
        let free = (attributes?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        let gigabytes = Double(free) / 1_000_000_000
        if gigabytes >= 15 {
            return DoctorCheck(id: "disk", title: title, state: .ok, detail: String(format: "%.0f GB free", gigabytes))
        }
        return DoctorCheck(
            id: "disk", title: title, state: .needsYou,
            detail: String(format: "Only %.0f GB free. Builds need about 15 GB.", gigabytes))
    }
}

/// Runs the fixes the doctor offers, as jobs a client can follow: a download that takes ten
/// minutes is a thing with a progress bar, not a request that hangs.
public actor FixCenter {
    private var jobs: [String: FixJob] = [:]
    private let tool: SimVideoTool

    public init(tool: SimVideoTool) {
        self.tool = tool
    }

    public func job(_ id: String) -> FixJob? { jobs[id] }

    public func start(_ fix: String) -> FixJob? {
        let id = "\(fix)-\(Int(Date().timeIntervalSince1970))"
        switch fix {
        case "installStreamer":
            jobs[id] = FixJob(id: id, check: "streamer", state: .running, message: "Starting")
            let tool = tool
            Task {
                do {
                    try await tool.install { fraction, message in
                        Task { await self.update(id, message: message, fraction: fraction) }
                    }
                    self.finish(id, error: nil)
                } catch {
                    self.finish(id, error: "\(error)")
                }
            }
        case "downloadIOSRuntime":
            jobs[id] = FixJob(id: id, check: "runtime", state: .running, message: "Starting the download")
            Task {
                let output = try? await ProcessRunner.run(
                    "/usr/bin/xcodebuild", ["-downloadPlatform", "iOS"], timeout: 7200
                ) { line in
                    if let fraction = Self.percent(in: line) {
                        Task { await self.update(id, message: line, fraction: fraction) }
                    }
                }
                self.finish(id, error: output?.succeeded == true ? nil : (output?.errorText ?? "The download did not start"))
            }
        case "showXcodeInAppStore":
            jobs[id] = FixJob(id: id, check: "xcode", state: .running, message: "Opening the App Store")
            Task {
                _ = try? await ProcessRunner.run(
                    "/usr/bin/open", ["macappstore://apps.apple.com/app/id497799835"], timeout: 20)
                self.finish(id, error: nil)
            }
        default:
            return nil
        }
        return jobs[id]
    }

    private func update(_ id: String, message: String, fraction: Double?) {
        guard var job = jobs[id], job.state == .running else { return }
        job.message = message
        job.fraction = fraction
        jobs[id] = job
    }

    private func finish(_ id: String, error: String?) {
        guard var job = jobs[id] else { return }
        job.state = error == nil ? .done : .failed
        job.message = error ?? "Done"
        job.fraction = error == nil ? 1 : job.fraction
        jobs[id] = job
    }

    static func percent(in line: String) -> Double? {
        guard let range = line.range(of: #"[0-9]+(\.[0-9]+)?%"#, options: .regularExpression) else { return nil }
        let text = line[range].dropLast()
        return Double(text).map { $0 / 100 }
    }
}
