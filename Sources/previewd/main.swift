import Foundation
import Hummingbird
import PreviewDaemon

struct Options {
    var host = "127.0.0.1"
    var port = 4300
    var home = Options.defaultHome
    var password: String? = ProcessInfo.processInfo.environment["PREVIEWD_PASSWORD"]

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
        case "--home": if let next { options.home = next; index += 1 }
        case "--password": if let next { options.password = next; index += 1 }
        default: if !argument.hasPrefix("--") { command = argument }
        }
        index += 1
    }
    return (command, options)
}

func makeContext(_ options: Options) -> SessionContext {
    let set = options.home + "/devices"
    let simulator = Simctl(set: set)
    return SessionContext(
        simulator: simulator, builder: XcodeBuilder(cache: options.home + "/derived"),
        tool: SimVideoTool(home: options.home), deviceSet: set)
}

let (command, options) = parse(Array(CommandLine.arguments.dropFirst()))
nonisolated(unsafe) var heldLock: InstanceLock?

switch command {
case "version":
    print("previewd \(PreviewDaemonInfo.version)")
case "doctor":
    let context = makeContext(options)
    let doctor = Doctor(simulator: context.simulator, tool: context.tool, home: options.home)
    for check in await doctor.run() {
        print("\(check.state.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0)) \(check.title)\(check.detail.map { " — \($0)" } ?? "")")
    }
default:
    guard let lock = InstanceLock(directory: options.home) else {
        print("previewd is already running for \(options.home)")
        exit(3)
    }
    heldLock = lock
    let context = makeContext(options)
    let registry = SessionRegistry(context: context)
    let cleared = await registry.clearOrphans()
    if cleared > 0 { print("cleared \(cleared) simulator(s) left by an earlier run") }
    let doctor = Doctor(simulator: context.simulator, tool: context.tool, home: options.home)
    let fixes = FixCenter(tool: context.tool)
    let facts = HostReader(simulator: context.simulator, tool: context.tool)
    let router = PreviewServer.router(
        registry: registry, doctor: doctor, fixes: fixes, facts: facts, password: options.password)
    let app = Application(
        router: router,
        configuration: .init(address: .hostname(options.host, port: options.port), serverName: "previewd"))
    print("previewd \(PreviewDaemonInfo.version) listening on \(options.host):\(options.port), home \(options.home)")
    do {
        try await app.runService()
    } catch {
        print("previewd stopped: \(error)")
    }
    await registry.shutdown()
}
