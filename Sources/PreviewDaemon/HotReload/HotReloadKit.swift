import Foundation

/// Everything instant updates are made of, started together: the tools on disk, the server the
/// app's client library talks to, the strategy that compiles an edit and the contributor that
/// puts the libraries into an app. A daemon without one is a daemon that rebuilds, as before.
public struct HotReloadKit: Sendable {
    public let tools: HotReloadTools
    public let server: InjectionServer
    public let strategy: HotReloadStrategy
    public let contributor: HotReloadContributor

    /// Starts the server. When its port is taken by another program the kit still exists, reports
    /// the reason through the doctor, and every session falls back to the full build.
    public static func start(
        home: String, builder: XcodeBuilder, port: Int = InjectionServer.defaultPort,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) async -> HotReloadKit {
        let tools = HotReloadTools(home: home)
        let server = InjectionServer(port: port, xcodeApplication: await HotReloadTools.xcodeApplication())
        switch server.start() {
        case .listening(let port, _): log("instant updates listen on 127.0.0.1:\(port)")
        case .unavailable(let reason): log("instant updates are off: \(reason)")
        case .stopped: break
        }
        let strategy = HotReloadStrategy(server: server, builder: builder, home: home, log: log)
        return HotReloadKit(
            tools: tools, server: server, strategy: strategy,
            contributor: HotReloadContributor(tools: tools, server: server, strategy: strategy))
    }

    public var isAvailable: Bool { tools.isInstalled && server.isListening }

    public func stop() { server.stop() }
}
