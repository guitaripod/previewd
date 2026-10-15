import Foundation
import PreviewWire

/// What a session is set to right now, as far as a variant run needs to put it back: the two
/// device settings, the arguments the app was started with, and whether the app is up to be looked at.
public struct SessionSettings: Sendable, Equatable {
    public var appearance: String?
    public var contentSize: String?
    public var launchArguments: [String]
    public var live: Bool

    public init(appearance: String? = nil, contentSize: String? = nil, launchArguments: [String] = [], live: Bool = true) {
        self.appearance = appearance
        self.contentSize = contentSize
        self.launchArguments = launchArguments
        self.live = live
    }
}

/// The few things a variant run asks of a session, so a run can be tried against a fake.
public protocol VariantTarget: Sendable {
    func currentSettings() async -> SessionSettings
    func setAppearance(_ value: String) async
    func setContentSize(_ value: String) async
    func relaunch(arguments: [String]) async
    func latestFrame() async -> PreviewFrame?
}

/// A real session and its hub, seen as a variant target.
public struct SessionVariantTarget: VariantTarget {
    public let session: PreviewSession

    public init(session: PreviewSession) {
        self.session = session
    }

    public func currentSettings() async -> SessionSettings { await session.currentSettings() }
    public func setAppearance(_ value: String) async { await session.setAppearance(value) }
    public func setContentSize(_ value: String) async { await session.setContentSize(value) }
    public func relaunch(arguments: [String]) async { await session.relaunch(arguments: arguments) }
    public func latestFrame() async -> PreviewFrame? { await session.hub.latest }
}

public struct VariantTiming: Sendable {
    public var frameWait: Duration
    public var maximumSettle: Duration
    public var poll: Duration

    public init(frameWait: Duration = .seconds(3), maximumSettle: Duration = .seconds(4), poll: Duration = .milliseconds(50)) {
        self.frameWait = frameWait
        self.maximumSettle = maximumSettle
        self.poll = poll
    }
}

/// Takes the variants of one session one after another: sets what a variant asks for, gives the
/// screen time to answer, keeps the picture, and finally puts the session back as it found it.
public enum VariantRunner {
    public static let maximumVariants = 16
    public static let appearances: Set<String> = ["light", "dark"]
    public static let contentSizes: Set<String> = [
        "extra-small", "small", "medium", "large", "extra-large", "extra-extra-large", "extra-extra-extra-large",
        "accessibility-medium", "accessibility-large", "accessibility-extra-large",
        "accessibility-extra-extra-large", "accessibility-extra-extra-extra-large",
    ]
    static let defaultAppearance = "light"
    static let defaultContentSize = "large"

    /// The settings a variant leaves alone are the session's, not the previous variant's, so every
    /// picture differs from the baseline by exactly what its own spec says.
    static func problem(with spec: VariantSpec) -> String? {
        if let appearance = spec.appearance, !appearances.contains(appearance) {
            return "\(appearance) is not an appearance; use light or dark"
        }
        if let size = spec.contentSize, !contentSizes.contains(size) {
            return "\(size) is not a text size the simulator knows"
        }
        return nil
    }

    private struct Applied: Equatable {
        var appearance: String
        var contentSize: String
        var arguments: [String]
    }

    public static func run(
        specs: [VariantSpec], settle: Duration, target: any VariantTarget, timing: VariantTiming = VariantTiming(),
        pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        progress: @Sendable (_ index: Int, _ result: VariantResult, _ jpeg: Data?) async -> Void
    ) async {
        let original = await target.currentSettings()
        let base = Applied(
            appearance: original.appearance ?? defaultAppearance, contentSize: original.contentSize ?? defaultContentSize,
            arguments: original.launchArguments)
        var applied = base
        for (index, spec) in specs.enumerated() {
            if Task.isCancelled { break }
            if let problem = problem(with: spec) {
                await progress(index, VariantResult(label: spec.label, ok: false, bytes: 0, error: problem), nil)
                continue
            }
            guard await target.currentSettings().live else {
                await progress(index, VariantResult(label: spec.label, ok: false, bytes: 0, error: "The app is not running"), nil)
                continue
            }
            let wanted = Applied(
                appearance: spec.appearance ?? base.appearance, contentSize: spec.contentSize ?? base.contentSize,
                arguments: base.arguments + (spec.arguments ?? []))
            let before = await target.latestFrame()?.sequence ?? 0
            let changed = await apply(wanted, over: applied, to: target)
            applied = wanted
            let began = ContinuousClock.now
            if changed {
                await waitForFrame(after: before, since: began, target: target, timing: timing, pause: pause)
                await ScreenStillness.wait(
                    quiet: settle, maximum: timing.maximumSettle, poll: timing.poll,
                    sequence: { await target.latestFrame()?.sequence }, pause: pause)
            } else {
                await pause(settle)
            }
            if let frame = await target.latestFrame() {
                await progress(index, VariantResult(label: spec.label, ok: true, bytes: frame.jpeg.count), frame.jpeg)
            } else {
                await progress(index, VariantResult(label: spec.label, ok: false, bytes: 0, error: "No picture yet"), nil)
            }
        }
        _ = await apply(base, over: applied, to: target)
    }

    private static func apply(_ wanted: Applied, over current: Applied, to target: any VariantTarget) async -> Bool {
        var changed = false
        if wanted.appearance != current.appearance {
            await target.setAppearance(wanted.appearance)
            changed = true
        }
        if wanted.contentSize != current.contentSize {
            await target.setContentSize(wanted.contentSize)
            changed = true
        }
        if wanted.arguments != current.arguments {
            await target.relaunch(arguments: wanted.arguments)
            changed = true
        }
        return changed
    }

    private static func waitForFrame(
        after sequence: Int, since began: ContinuousClock.Instant, target: any VariantTarget, timing: VariantTiming,
        pause: @Sendable (Duration) async -> Void
    ) async {
        let clock = ContinuousClock()
        while clock.now - began < timing.frameWait {
            if let frame = await target.latestFrame(), frame.sequence > sequence { return }
            await pause(timing.poll)
        }
    }
}

public enum VariantStartError: Error, Equatable {
    case empty
    case tooMany(Int)
    case busy(job: String)
}

/// Every variant run the daemon has made lately. A run belongs to one session, only one may be
/// working per session, and a finished one is kept for half an hour so a client that asks late
/// still gets its pictures.
public actor VariantCenter {
    private struct Job {
        var session: String
        var state: VariantJob.State
        var total: Int
        var results: [VariantResult]
        var pictures: [Int: Data]
        var message: String?
        var updated: Date
        var task: Task<Void, Never>?
    }

    private var jobs: [String: Job] = [:]
    private let retention: TimeInterval
    private let now: @Sendable () -> Date
    private let pause: @Sendable (Duration) async -> Void
    private let timing: VariantTiming

    public init(
        retention: TimeInterval = 1800, timing: VariantTiming = VariantTiming(),
        now: @escaping @Sendable () -> Date = { Date() },
        pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.retention = retention
        self.timing = timing
        self.now = now
        self.pause = pause
    }

    public func start(
        session: String, request: VariantsRequest, target: any VariantTarget
    ) -> Result<String, VariantStartError> {
        prune()
        guard !request.variants.isEmpty else { return .failure(.empty) }
        guard request.variants.count <= VariantRunner.maximumVariants else {
            return .failure(.tooMany(VariantRunner.maximumVariants))
        }
        if let busy = jobs.first(where: { $0.value.session == session && $0.value.state == .running }) {
            return .failure(.busy(job: busy.key))
        }
        let id = SessionRegistry.makeID()
        let settle = Self.settle(for: request)
        jobs[id] = Job(
            session: session, state: .running, total: request.variants.count, results: [], pictures: [:],
            message: nil, updated: now(), task: nil)
        let timing = timing
        let pause = pause
        let center = self
        let task = Task {
            await VariantRunner.run(
                specs: request.variants, settle: settle, target: target, timing: timing, pause: pause
            ) { index, result, jpeg in
                await center.record(job: id, index: index, result: result, jpeg: jpeg)
            }
            await center.finish(job: id)
        }
        jobs[id]?.task = task
        return .success(id)
    }

    /// How long the screen must hold still before a variant is photographed: what the client asked,
    /// between nothing and five seconds, or eight tenths of a second.
    static func settle(for request: VariantsRequest) -> Duration {
        .milliseconds(Int(min(5, max(0, request.settle ?? 0.8)) * 1000))
    }

    private func record(job id: String, index: Int, result: VariantResult, jpeg: Data?) {
        guard var job = jobs[id] else { return }
        job.results.append(result)
        if let jpeg { job.pictures[index] = jpeg }
        job.updated = now()
        jobs[id] = job
    }

    private func finish(job id: String) {
        guard var job = jobs[id], job.state == .running else { return }
        if job.results.count < job.total {
            job.state = .failed
            job.message = "The run was cut short"
        } else {
            job.state = .done
        }
        job.task = nil
        job.updated = now()
        jobs[id] = job
    }

    public func job(_ id: String) -> VariantJob? {
        prune()
        guard let job = jobs[id] else { return nil }
        return VariantJob(
            job: id, state: job.state, done: job.results.count, total: job.total, results: job.results,
            message: job.message)
    }

    /// The picture of the `index`th variant, counting from zero in the order the results list them.
    public func picture(job id: String, index: Int) -> Data? { jobs[id]?.pictures[index] }

    /// Ends what is running for a session that is going away; its job stays readable as failed.
    public func cancel(session: String) {
        for (id, var job) in jobs where job.session == session && job.state == .running {
            job.task?.cancel()
            job.task = nil
            job.state = .failed
            job.message = "The session ended"
            job.updated = now()
            jobs[id] = job
        }
    }

    private func prune() {
        let cutoff = now().addingTimeInterval(-retention)
        for (id, job) in jobs where job.state != .running && job.updated < cutoff { jobs[id] = nil }
    }
}
