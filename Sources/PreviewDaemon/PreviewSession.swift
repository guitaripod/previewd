import Foundation
import PreviewWire

/// Everything a session needs from the machine it runs on, gathered so a session can be built
/// against fakes in a test and against the real Mac in service.
public struct SessionContext: Sendable {
    public var simulator: any SimulatorControl
    public var builder: XcodeBuilder
    public var tool: SimVideoTool
    public var deviceSet: String
    public var streamScale: Double
    public var streamQuality: Double
    public var contributors: [any LaunchContributor]
    public var buildSettings: [String]
    public var fastPath: (any ReloadStrategy)?
    public var companions: CompanionHost?
    public var simHost: SimHostTool?

    public init(
        simulator: any SimulatorControl, builder: XcodeBuilder, tool: SimVideoTool, deviceSet: String,
        streamScale: Double = 0.5, streamQuality: Double = 0.7, contributors: [any LaunchContributor] = [],
        buildSettings: [String] = [], fastPath: (any ReloadStrategy)? = nil, companions: CompanionHost? = nil,
        simHost: SimHostTool? = nil
    ) {
        self.companions = companions
        self.simHost = simHost
        self.contributors = contributors
        self.buildSettings = buildSettings
        self.fastPath = fastPath
        self.simulator = simulator
        self.builder = builder
        self.tool = tool
        self.deviceSet = deviceSet
        self.streamScale = streamScale
        self.streamQuality = streamQuality
    }
}

/// One person's preview of one app on one simulator: the device it owns, the picture it streams,
/// and the loop that turns an edit into a new picture. It is the unit that fails, restarts and
/// cleans up after itself, so that no other session, and no other simulator on the Mac, is
/// touched when it does.
public actor PreviewSession {
    public nonisolated let id: String
    public nonisolated let hub = FrameHub()

    private var request: SessionRequest
    private let context: SessionContext
    private var state: SessionState = .preparing
    private var step: String? = "Starting"
    private var device: DeviceInfo
    private var app: AppInfo?
    private var lastBuild: BuildReport?
    private var restarts = 0
    private let startedAt = Date()
    private var events: [SessionEvent] = []
    private var eventSinks: [UUID: AsyncStream<SessionEvent>.Continuation] = [:]
    private var stream: SimVideoStream?
    private var streamRestarts: [Date] = []
    private var watcher: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var setup: Task<Void, Never>?
    private var project: ResolvedProject?
    private var scheme: String?
    private var product: BuildProduct?
    private var building = false
    private var rebuildPending = false
    private var stopping = false
    private var appRestarts: [Date] = []
    private var launchedPID: Int32?
    private var companion: Companion?
    private var simHostInput: SimHostInput?

    private static let defaultDeviceSet = (NSHomeDirectory() as NSString).appendingPathComponent(
        "Library/Developer/CoreSimulator/Devices")

    private var deviceOnly: Bool { request.deviceOnly == true }
    private var simulationSet: String { deviceOnly ? Self.defaultDeviceSet : context.deviceSet }

    public init(id: String, request: SessionRequest, context: SessionContext) {
        self.id = id
        self.request = request
        self.context = context
        device = DeviceInfo(udid: "", name: "pv-\(id)", deviceType: request.deviceType, runtime: request.runtime ?? "")
    }

    public func info() async -> SessionInfo {
        SessionInfo(
            id: id, state: state, step: step, device: device, app: app, project: request.project,
            lastBuild: lastBuild, frame: await hub.size, startedAt: startedAt, restarts: restarts)
    }

    public func start() {
        guard setup == nil else { return }
        setup = Task { await prepare() }
    }

    public func eventsSince(_ seq: Int) -> (replay: [SessionEvent], live: AsyncStream<SessionEvent>, id: UUID) {
        let (stream, continuation) = AsyncStream<SessionEvent>.makeStream(bufferingPolicy: .bufferingNewest(64))
        let sink = UUID()
        eventSinks[sink] = continuation
        return (events.filter { $0.seq > seq }, stream, sink)
    }

    public func dropSink(_ sink: UUID) {
        eventSinks[sink]?.finish()
        eventSinks[sink] = nil
    }

    /// How long nobody has watched this session, for the registry's reaper.
    public func idleSeconds(now: Date = Date()) async -> TimeInterval {
        await hub.idleSeconds(now: now)
    }

    /// Lets the registry put a word in the session's story before it ends it, so a client that was
    /// away reads why the session is gone.
    public func emitExternal(kind: String, message: String?) {
        emit(kind, message)
    }

    private func emit(_ kind: String, _ message: String? = nil, build: BuildReport? = nil) {
        let event = SessionEvent(
            seq: (events.last?.seq ?? 0) + 1, at: Date(), kind: kind, message: message, state: state, build: build)
        events.append(event)
        if events.count > 300 { events.removeFirst(events.count - 300) }
        for sink in eventSinks.values { sink.yield(event) }
    }

    private func transition(_ next: SessionState, _ step: String?) {
        state = next
        self.step = step
        emit("state", step)
    }

    private func prepare() async {
        if deviceOnly {
            await prepareDevice()
            return
        }
        do {
            let resolved = try context.builder.resolve(request.project)
            project = resolved
            transition(.preparing, "Finding your app")
            let schemes = try await context.builder.schemes(resolved)
            guard let chosen = request.project.scheme.flatMap({ schemes.contains($0) ? $0 : nil }) ?? schemes.first else {
                throw BuildError.noScheme(resolved.name)
            }
            scheme = chosen
            let runtime = try await chooseRuntime()
            device.runtime = runtime
            transition(.preparing, "Getting a simulator ready")
            let udid = try await context.simulator.create(name: device.name, deviceType: request.deviceType, runtime: runtime)
            device.udid = udid
            try await context.simulator.boot(udid)
            if request.deviceType.localizedCaseInsensitiveContains("duo"),
                let host = context.companions,
                let channel = companion ?? host.companion(session: id, udid: udid)
            {
                companion = channel
                try? await channel.setHinge(180)
            }
            if let appearance = request.appearance { try? await context.simulator.setAppearance(udid, appearance) }
            if let size = request.contentSize { try? await context.simulator.setContentSize(udid, size) }
            try startStream()
            try Task.checkCancellation()
            await firstBuild()
            if request.watch { startWatching() }
        } catch is CancellationError {
            return
        } catch {
            transition(.failed, Self.words(for: error))
        }
    }

    /// A device session has no app to build: it boots the Mac's own iPhone Duo and streams the
    /// home screen, so the apps already on that simulator are the ones a person uses.
    private func prepareDevice() async {
        do {
            transition(.preparing, "Finding the iPhone Duo")
            let simulator = Simctl(set: Self.defaultDeviceSet)
            let devices = try await simulator.devices()
            guard let found = devices.first(where: {
                $0.device.deviceTypeIdentifier?.contains("iPhone-Duo") == true || $0.device.name == "iPhone Duo"
            }) else {
                throw SimctlError.failed("No iPhone Duo is installed on this Mac")
            }
            device = DeviceInfo(
                udid: found.device.udid, name: found.device.name,
                deviceType: found.device.deviceTypeIdentifier ?? request.deviceType,
                runtime: found.runtime)
            if !found.device.booted { try await simulator.boot(found.device.udid) }
            if let input = await fastInput(udid: found.device.udid) {
                simHostInput = input
                try? await input.setHinge(180)
            } else if let host = context.companions,
                let channel = host.companion(
                    session: id, udid: found.device.udid, deviceSet: Self.defaultDeviceSet)
            {
                companion = channel
                try? await channel.setHinge(180)
            }
            transition(.preparing, "Opening the screen")
            try startStream()
            transition(.live, nil)
            emit("device.ready", "The iPhone Duo is ready")
        } catch is CancellationError {
            return
        } catch {
            transition(.failed, Self.words(for: error))
        }
    }

    /// The fast road for a device session's input, started and greeted before the session goes
    /// live so the first touch finds a socket rather than a process to wait for. A host that will
    /// not start is no reason to lose touch: the session keeps the companion's road instead.
    private func fastInput(udid: String) async -> SimHostInput? {
        guard let tool = context.simHost, let executable = tool.locate() else { return nil }
        let input = SimHostInput(session: id, udid: udid, executable: executable)
        do {
            try await input.prewarm()
            return input
        } catch {
            await input.stop()
            emit("input.fallback", "simhost did not start, so touches keep the idb companion")
            return nil
        }
    }

    private func chooseRuntime() async throws -> String {
        let runtimes = try await context.simulator.runtimes().filter { $0.usable }
        if let wanted = request.runtime, runtimes.contains(where: { $0.identifier == wanted }) { return wanted }
        let capable = runtimes.filter { runtime in
            (runtime.supportedDeviceTypes ?? []).contains { $0.identifier == request.deviceType }
        }
        guard let best = capable.max(by: { Self.newer($1.version, than: $0.version) }) else {
            throw SimctlError.failed("This Mac has no runtime for \(request.deviceType)")
        }
        return best.identifier
    }

    static func newer(_ left: String, than right: String) -> Bool {
        let a = left.split(separator: ".").map { Int($0) ?? 0 }
        let b = right.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }

    private func startStream() throws {
        guard let tool = context.tool.locate() else {
            throw SimctlError.failed("The screen streamer is not installed on this Mac")
        }
        let stream = SimVideoStream(
            tool: tool, set: simulationSet, udid: device.udid, scale: context.streamScale,
            quality: context.streamQuality, hub: hub)
        try stream.start { [weak self] status in
            guard let self else { return }
            Task { await self.streamEnded(status) }
        }
        self.stream = stream
    }

    private func streamEnded(_ status: Int32) async {
        guard !stopping, state != .stopped else { return }
        let now = Date()
        streamRestarts = streamRestarts.filter { now.timeIntervalSince($0) < 120 } + [now]
        guard streamRestarts.count <= 5 else {
            emit("stream.lost", "The picture stopped and would not come back")
            return
        }
        emit("stream.restart", "The picture stopped (exit \(status)); bringing it back")
        try? await Task.sleep(for: .milliseconds(600))
        guard !stopping else { return }
        try? startStream()
    }

    private func firstBuild() async {
        guard let project, let scheme else { return }
        transition(.building, "Building your app")
        let outcome = await context.builder.build(
            project, scheme: scheme, trigger: "first", path: .first, settings: context.buildSettings
        ) { [weak self] stage in
            guard let self else { return }
            Task { await self.noteStage(stage) }
        }
        lastBuild = outcome.report
        guard outcome.report.ok, let product = outcome.product else {
            emit("build.failed", Self.headline(outcome.report), build: outcome.report)
            transition(.failed, Self.headline(outcome.report))
            return
        }
        self.product = product
        await deliver(product, report: outcome.report)
    }

    private func noteStage(_ stage: String) {
        guard building || state == .building else { return }
        if step != stage { step = stage }
    }

    private func launchApp(_ product: BuildProduct) async throws -> Int32 {
        var arguments = request.launchArguments
        var environment = request.environment
        var libraries: [String] = []
        for contributor in context.contributors {
            let extra = await contributor.additions(sessionID: id, deviceUDID: device.udid, product: product)
            libraries += extra.libraries
            arguments += extra.arguments
            environment.merge(extra.environment) { _, new in new }
        }
        if !libraries.isEmpty { environment["DYLD_INSERT_LIBRARIES"] = libraries.joined(separator: ":") }
        return try await context.simulator.launch(
            device.udid, bundleID: product.bundleID, arguments: arguments, environment: environment)
    }

    private func deliver(_ product: BuildProduct, report: BuildReport) async {
        do {
            transition(state == .live ? .live : .installing, "Installing")
            try await context.simulator.install(device.udid, app: product.appPath)
            transition(state == .live ? .live : .launching, "Opening your app")
            launchedPID = try await launchApp(product)
            app = AppInfo(name: product.name, bundleID: product.bundleID)
            transition(.live, nil)
            emit("build.done", "Shown in \(String(format: "%.1f", report.seconds)) s", build: report)
            startMonitoring()
        } catch {
            transition(.failed, Self.words(for: error))
        }
    }

    public func rebuild(trigger: String) async {
        if building {
            rebuildPending = true
            return
        }
        guard let project, let scheme, state == .live || state == .failed else { return }
        building = true
        defer { building = false }
        repeat {
            rebuildPending = false
            step = "Updating"
            emit("build.start", trigger)
            let started = ContinuousClock.now
            if trigger == "edit", product != nil, let fast = context.fastPath {
                switch await fast.reload(
                    session: id, deviceUDID: device.udid, project: project, scheme: scheme, trigger: trigger)
                {
                case .handled(let report):
                    lastBuild = report
                    step = nil
                    emit("build.done", "Shown in \(String(format: "%.1f", report.seconds)) s", build: report)
                    continue
                case .fallback(let reason):
                    emit("reload.fallback", reason)
                }
            }
            let outcome = await context.builder.build(
                project, scheme: scheme, trigger: trigger, path: .rebuilt, reusing: self.product,
                settings: context.buildSettings
            ) { [weak self] stage in
                guard let self else { return }
                Task { await self.noteStage(stage) }
            }
            lastBuild = outcome.report
            if outcome.report.ok, let product = outcome.product {
                self.product = product
                monitor?.cancel()
                var report = outcome.report
                await deliver(product, report: report)
                let total = ContinuousClock.now - started
                report.seconds = Double(total.components.seconds) + Double(total.components.attoseconds) / 1e18
                lastBuild = report
            } else {
                step = nil
                emit("build.failed", Self.headline(outcome.report), build: outcome.report)
            }
        } while rebuildPending
    }

    public func relaunch(arguments: [String]?) async {
        guard let product, state == .live else { return }
        if let arguments { request.launchArguments = arguments }
        monitor?.cancel()
        do {
            launchedPID = try await launchApp(product)
            emit("app.relaunch", request.launchArguments.joined(separator: " "))
            startMonitoring()
        } catch {
            emit("app.relaunch.failed", Self.words(for: error))
        }
    }

    public func setAppearance(_ appearance: String) async {
        request.appearance = appearance
        try? await context.simulator.setAppearance(device.udid, appearance)
        emit("appearance", appearance)
    }

    public func setContentSize(_ size: String) async {
        request.contentSize = size
        try? await context.simulator.setContentSize(device.udid, size)
        emit("contentSize", size)
    }

    /// Operates the app the way a hand would. Positions arrive as fractions of the picture, go
    /// down the host's socket when it is there, and reach the companion only when the host cannot
    /// take them. A request the rules refuse is refused before either road is used.
    public func touch(_ request: TouchRequest) async throws {
        guard state == .live, !stopping, !device.udid.isEmpty else { throw TouchError.notLive }
        if try await hosted({ try await $0.perform(request) }) == .handled { return }
        try await companionChannel().perform(request)
    }

    /// Turns the screen under the running app, the way the rotate button under Device Hub does.
    public func setOrientation(_ value: String) async throws {
        guard state == .live, !stopping, !device.udid.isEmpty else { throw TouchError.notLive }
        if try await hosted({
            try await $0.setOrientation(value)
            return .handled
        }) == .handled { return }
        try await companionChannel().setOrientation(value)
    }

    /// Folds an iPhone Duo through its hinge: 0 degrees closed, 180 open.
    public func setHinge(_ angle: Double) async throws {
        guard state == .live, !stopping, !device.udid.isEmpty else { throw TouchError.notLive }
        if try await hosted({
            try await $0.setHinge(angle)
            return .handled
        }) == .handled { return }
        try await companionChannel().setHinge(angle)
    }

    /// The one rule for both roads: a host that is there takes the whole call; a host that cannot
    /// take it hands the whole call to the proven companion; and a request the rules refuse or a
    /// session that is stopping keeps its own answer instead of being tried again elsewhere.
    private func hosted(_ work: (SimHostInput) async throws -> SimHostOutcome) async throws -> SimHostOutcome {
        guard let input = simHostInput else { return .companion }
        do {
            return try await work(input)
        } catch let error as TouchError {
            switch error {
            case .invalid, .notLive: throw error
            case .unavailable, .failed: return .companion
            }
        }
    }

    private func companionChannel() async throws -> Companion {
        guard let host = context.companions,
            let channel = companion ?? host.companion(session: id, udid: device.udid, deviceSet: simulationSet)
        else {
            throw TouchError.unavailable("This Mac has no touch tool installed")
        }
        companion = channel
        return channel
    }

    /// What a variant run reads first so it can put everything back: the two device settings, the
    /// arguments the app was started with, and whether the app is up.
    public func currentSettings() -> SessionSettings {
        SessionSettings(
            appearance: request.appearance, contentSize: request.contentSize,
            launchArguments: request.launchArguments, live: state == .live)
    }

    private func startWatching() {
        guard let project else { return }
        watcher?.cancel()
        let watcher = TreeWatcher(root: project.directory)
        self.watcher = Task { [weak self] in
            for await _ in watcher.changes() {
                guard let self else { return }
                await self.rebuild(trigger: "edit")
            }
        }
    }

    private func startMonitoring() {
        monitor?.cancel()
        guard let pid = launchedPID else { return }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1500))
                if Task.isCancelled { return }
                if kill(pid, 0) != 0 && errno == ESRCH {
                    await self?.appExited(pid)
                    return
                }
            }
        }
    }

    private func appExited(_ pid: Int32) async {
        guard !stopping, launchedPID == pid, let product else { return }
        let now = Date()
        appRestarts = appRestarts.filter { now.timeIntervalSince($0) < 120 } + [now]
        emit("app.crashed", "The app closed on its own")
        guard appRestarts.count <= 3 else {
            step = "The app keeps closing"
            emit("app.loop", "It closed three times in two minutes; leaving it be")
            return
        }
        restarts += 1
        let started = ContinuousClock.now
        do {
            launchedPID = try await launchApp(product)
            let took = ContinuousClock.now - started
            let seconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
            emit("app.recovered", "Opened it again on the same screen in \(String(format: "%.1f", seconds)) s")
            startMonitoring()
        } catch {
            emit("app.relaunch.failed", Self.words(for: error))
        }
    }

    public func stop() async {
        guard !stopping else { return }
        stopping = true
        setup?.cancel()
        watcher?.cancel()
        monitor?.cancel()
        await context.fastPath?.sessionEnded(id)
        if let stream { await stream.stop() }
        if let simHostInput { await simHostInput.stop() }
        if let companion { await companion.stop() }
        if let product, !device.udid.isEmpty { try? await context.simulator.terminate(device.udid, bundleID: product.bundleID) }
        if !device.udid.isEmpty, device.name.hasPrefix("pv-") {
            try? await context.simulator.shutdown(device.udid)
            try? await context.simulator.delete(device.udid)
        }
        await hub.finish()
        state = .stopped
        step = nil
        emit("state", "Stopped")
        for sink in eventSinks.values { sink.finish() }
        eventSinks.removeAll()
    }

    static func headline(_ report: BuildReport) -> String {
        guard let first = report.issues.first(where: { $0.severity == .error }) else { return "The build did not finish" }
        guard let file = first.file else { return first.message }
        let name = (file as NSString).lastPathComponent
        return "\(name)\(first.line.map { " line \($0)" } ?? ""): \(first.message)"
    }

    static func words(for error: Error) -> String {
        switch error {
        case SimctlError.failed(let message): return message
        case SimctlError.unreadable(let message): return "The simulator answered something unexpected: \(message)"
        case BuildError.noProject(let path): return "No app found in \(path)"
        case BuildError.noScheme(let name): return "\(name) has nothing to run"
        case BuildError.generator(let message): return "The project could not be generated: \(message)"
        case BuildError.unreadable(let message): return "Xcode answered something unexpected: \(message)"
        case ProcessFailure.timedOut(let tool): return "\((tool as NSString).lastPathComponent) took too long"
        default: return "\(error)"
        }
    }
}
