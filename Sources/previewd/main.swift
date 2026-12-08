import Foundation
import Hummingbird
import PreviewDaemon

struct Options {
    var host = "127.0.0.1"
    var port = 4300
    var home = Options.defaultHome
    var listen: String?
    var idleMinutes = 20
    var url = ProcessInfo.processInfo.environment["PREVIEWD_URL"] ?? "http://127.0.0.1:4300"
    var project: String?
    var password: String? = ProcessInfo.processInfo.environment["PREVIEWD_PASSWORD"]
    var hotReload = true

    static var defaultHome: String {
        #if os(macOS)
            return NSHomeDirectory() + "/Library/Application Support/previewd"
        #else
            return NSHomeDirectory() + "/.local/share/previewd"
        #endif
    }
}

func parse(_ arguments: [String]) -> (command: String, options: Options) {
    var options = Options()
    var command = "serve"
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        let next = index + 1 < arguments.count ? arguments[index + 1] : nil
        switch argument {
        case "--host": if let next { options.host = next; index += 1 }
        case "--port": if let next, let value = Int(next) { options.port = value; index += 1 }
        case "--listen": if let next { options.listen = next; index += 1 }
        case "--idle-minutes": if let next, let value = Int(next), value >= 0 { options.idleMinutes = value; index += 1 }
        case "--url": if let next { options.url = next; index += 1 }
        case "--project": if let next { options.project = next; index += 1 }
        case "--home": if let next { options.home = next; index += 1 }
        case "--password": if let next { options.password = next; index += 1 }
        case "--no-hot-reload": options.hotReload = false
        default: if !argument.hasPrefix("--") { command = argument }
        }
        index += 1
    }
    return (command, options)
}

func makeContext(_ options: Options, inspector: PreviewInspector? = nil, hotReload: HotReloadKit? = nil) -> SessionContext {
    let set = options.home + "/devices"
    let simulator = Simctl(set: set)
    let tool = SimVideoTool(home: options.home)
    return SessionContext(
        simulator: simulator, builder: XcodeBuilder(cache: options.home + "/derived"),
        tool: tool, deviceSet: set,
        contributors: (inspector.map { [$0] } ?? []) + (hotReload.map { [$0.contributor] } ?? []),
        buildSettings: hotReload == nil ? [] : HotReloadBuild.settings, fastPath: hotReload?.strategy,
        companions: CompanionHost(tool: tool, home: options.home, deviceSet: set),
        simHost: SimHostTool(home: options.home))
}

/// Where to bind. `--listen` wins over `--host`: `loopback` is this Mac only, `tailnet` is the
/// address Tailscale gave it, and anything else is taken as an address. When Tailscale cannot name
/// one, every interface is the fallback, which the safety rule then allows only behind a door.
func resolveHost(_ options: Options, cli: String?) async -> String {
    switch options.listen {
    case nil: return options.host
    case "loopback": return "127.0.0.1"
    case "tailnet":
        if let cli, let address = await TailnetGate.tailnetAddress(cli: cli) { return address }
        print("Tailscale gave this Mac no tailnet address, so previewd will listen on every interface behind its door.")
        return "0.0.0.0"
    case .some(let address): return address
    }
}

let (command, options) = parse(Array(CommandLine.arguments.dropFirst()))
nonisolated(unsafe) var heldLock: InstanceLock?

switch command {
case "version":
    print("previewd \(PreviewDaemonInfo.version)")
case "doctor":
    let context = makeContext(options)
    let doctor = Doctor(
        simulator: context.simulator, tool: context.tool, home: options.home, simHost: SimHostTool(home: options.home),
        hotReload: options.hotReload ? HotReloadTools(home: options.home) : nil)
    for check in await doctor.run() {
        print("\(check.state.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0)) \(check.title)\(check.detail.map { " — \($0)" } ?? "")")
    }
case "mcp":
    guard let base = URL(string: options.url) else {
        FileHandle.standardError.write(Data("previewd mcp: \(options.url) is not an address\n".utf8))
        exit(2)
    }
    let backend = HTTPPreviewBackend(base: base, password: options.password)
    await MCPServer(backend: backend, project: options.project, version: PreviewDaemonInfo.version).run()
default:
    guard let lock = InstanceLock(directory: options.home) else {
        print("previewd is already running for \(options.home)")
        exit(3)
    }
    heldLock = lock
    let policy = TailnetPolicy.parse(ProcessInfo.processInfo.environment["PREVIEWD_TAILNET_AUTH"])
    let cli = TailnetGate.locateCLI()
    let host = await resolveHost(options, cli: cli)
    if case .refused(let sentence) = ListenSafety.check(
        host: host, password: options.password, policy: policy, cliFound: cli != nil)
    {
        print(sentence)
        exit(2)
    }
    let gate = policy != .off && cli != nil ? TailnetGate(policy: policy, cli: cli) : nil
    let inspector = PreviewInspector(home: options.home)
    let hotReload =
        options.hotReload
        ? await HotReloadKit.start(home: options.home, builder: XcodeBuilder(cache: options.home + "/derived")) { print($0) }
        : nil
    let context = makeContext(options, inspector: inspector, hotReload: hotReload)
    let registry = SessionRegistry(context: context)
    let cleared = await registry.clearOrphans()
    if cleared > 0 { print("cleared \(cleared) simulator(s) left by an earlier run") }
    let doctor = Doctor(
        simulator: context.simulator, tool: context.tool, home: options.home, simHost: SimHostTool(home: options.home),
        hotReload: hotReload?.tools, injection: hotReload?.server, inspector: inspector.tools,
        minimumFreeGigabytes: ProcessInfo.processInfo.environment["PREVIEWD_MIN_FREE_GB"].flatMap(Double.init) ?? 8)
    let fixes = FixCenter(
        tool: context.tool, hotReload: hotReload?.tools, inspector: inspector.tools, simHost: SimHostTool(home: options.home))
    let available: (@Sendable () -> Bool)? = hotReload.map { kit in { @Sendable in kit.isAvailable } }
    let touching: (@Sendable () -> Bool)? = context.companions.map { host in { @Sendable in host.isAvailable } }
    let facts = HostReader(simulator: context.simulator, tool: context.tool, hotReload: available, touch: touching)
    let router = PreviewServer.router(
        registry: registry, doctor: doctor, fixes: fixes, facts: facts, password: options.password,
        gate: gate, inspector: inspector)
    let app = Application(
        router: router,
        configuration: .init(address: .hostname(host, port: options.port), serverName: "previewd"))
    print("previewd \(PreviewDaemonInfo.version) listening on \(host):\(options.port), home \(options.home)")
    let limit = TimeInterval(options.idleMinutes * 60)
    let reaper: Task<Void, Never>? =
        limit > 0
        ? Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                for id in await registry.reapIdle(olderThan: limit) {
                    print("stopped session \(id): nobody was watching")
                }
            }
        } : nil
    do {
        try await app.runService()
    } catch {
        print("previewd stopped: \(error)")
    }
    reaper?.cancel()
    let finished = await BoundedWait.run(timeout: .seconds(12)) { await registry.shutdown() }
    if !finished { print("previewd gave up waiting for its simulators to close; the next start clears them") }
    hotReload?.stop()
}
