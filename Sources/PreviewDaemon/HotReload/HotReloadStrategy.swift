import Foundation
import PreviewWire

/// Build settings the fast road needs from every build: the compile lines in the log, and symbols
/// that can be replaced in the running app.
public enum HotReloadBuild {
    public static let settings = ["EMIT_FRONTEND_COMMAND_LINES=YES", "OTHER_LDFLAGS=$(inherited) -Xlinker -interposable"]
}

/// Takes an edit to Swift source into the app that is already running: compiles the changed files
/// with the line Xcode logged for them, has the app load the result and asks it to draw again. It
/// hands everything it cannot be sure of back to the full build.
public actor HotReloadStrategy: ReloadStrategy {
    struct SessionState {
        var builtAt: TimeInterval
        var map: [String: FileStamp]?
        var blocked: String?
        var counter = 0
        var injected = false
        var stale = false
        var baseline: Task<[String: Set<String>], Never>?
        var fingerprints: [String: Set<String>] = [:]
    }

    struct CachedLog {
        var modified: Date
        var commands: [String: FrontendCommand]
    }

    private let server: InjectionServer
    private let builder: XcodeBuilder
    private let workDirectory: String
    private var sessions: [String: SessionState] = [:]
    private var logs: [String: CachedLog] = [:]
    private let log: @Sendable (String) -> Void

    public init(
        server: InjectionServer, builder: XcodeBuilder, home: String, log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.server = server
        self.builder = builder
        workDirectory = (home as NSString).appendingPathComponent("inject")
        self.log = log
    }

    /// Called each time the app is started. A build that is newer than the one remembered starts the
    /// session over; the same build started again has lost every injected edit, so the next edit
    /// goes to the full build rather than on top of old code.
    func launched(sessionID: String, product: BuildProduct) {
        let written = Self.newestModification(inBundle: product.appPath)
        guard var state = sessions[sessionID], written <= state.builtAt else {
            var fresh = SessionState(builtAt: written)
            let derivedData = Self.derivedData(ofApp: product.appPath)
            fresh.baseline = Task { await self.fingerprintSources(derivedData: derivedData) }
            sessions[sessionID] = fresh
            return
        }
        state.blocked = nil
        state.stale = state.stale || state.injected
        sessions[sessionID] = state
    }

    public func sessionEnded(_ id: String) async {
        sessions[id] = nil
        try? FileManager.default.removeItem(atPath: (workDirectory as NSString).appendingPathComponent(id))
    }

    public func reload(
        session id: String, deviceUDID: String, project: ResolvedProject, scheme: String, trigger: String
    ) async -> ReloadResult {
        let clock = ContinuousClock()
        let began = clock.now
        guard server.isListening, var state = sessions[id] else {
            return .fallback("instant updates are not active for this app")
        }
        if let blocked = state.blocked { return .fallback(blocked) }
        if state.stale { return .fallback("the app was restarted from an older build and needs a rebuild") }
        guard let client = server.client(for: deviceUDID), !client.tmpPath.isEmpty else {
            return .fallback("the app has not connected to instant updates")
        }
        let commands = await frontendCommands(derivedData: builder.derivedData(for: project))
        guard !commands.isEmpty else { return .fallback("the last build logged no compile commands") }
        let directory = project.directory
        let current = await Task.detached { ChangeClassifier.scan(directory) }.value
        let known = Set(commands.keys)
        let kind = ChangeClassifier.classify(
            previous: state.map, since: state.builtAt, current: current, known: known,
            missing: known.filter { $0.hasPrefix(directory + "/") && !FileManager.default.fileExists(atPath: $0) })
        let files: [String]
        switch kind {
        case .unchanged:
            return .handled(Self.report(trigger: trigger, since: began, clock: clock))
        case .other(let reason):
            return .fallback(reason)
        case .swift(let changed):
            files = changed
        }
        if let loading = state.baseline {
            state.fingerprints = await loading.value
            state.baseline = nil
            sessions[id] = state
        }
        var fingerprints: [String: Set<String>] = [:]
        for file in files {
            let now = await Self.fingerprint(of: file)
            guard let before = state.fingerprints[file], let now else {
                return .fallback("\((file as NSString).lastPathComponent) could not be compared with the running build")
            }
            if before != now {
                return .fallback("\((file as NSString).lastPathComponent) changed its stored properties or declarations and needs a rebuild")
            }
            fingerprints[file] = now
        }
        var libraries: [(file: String, library: String)] = []
        let numbered = files.enumerated().map { (offset, file) in (file, state.counter + offset + 1) }
        state.counter += files.count
        sessions[id] = state
        let compiled = await compile(
            numbered, commands: commands, arch: client.arch, tmpPath: client.tmpPath,
            scratch: (workDirectory as NSString).appendingPathComponent(id))
        for result in compiled {
            switch result {
            case .failure(let failure): return .fallback(failure.reason)
            case .success(let pair): libraries.append(pair)
            }
        }
        for (file, library) in libraries.sorted(by: { $0.file < $1.file }) {
            let outcome = await client.load(library, timeout: 10)
            switch outcome {
            case .injected:
                continue
            case .failed:
                return block(id, "\((file as NSString).lastPathComponent) changed in a way that needs a rebuild")
            case .timedOut:
                return block(id, "the app did not answer, so it needs a rebuild")
            case .disconnected:
                return block(id, "the app went away, so it needs a rebuild")
            }
        }
        sessions[id]?.map = current
        sessions[id]?.injected = true
        for (file, value) in fingerprints { sessions[id]?.fingerprints[file] = value }
        guard let hook = server.hook(for: deviceUDID) else {
            return .fallback("the app has no refresh hook")
        }
        guard await hook.refresh(timeout: 2) else { return .fallback("the app did not draw the change") }
        log("session \(id): injected \(files.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))")
        return .handled(Self.report(trigger: trigger, since: began, clock: clock))
    }

    private func block(_ id: String, _ reason: String) -> ReloadResult {
        sessions[id]?.blocked = reason
        return .fallback(reason)
    }

    struct CompileFailure: Error, Sendable {
        var reason: String
    }

    private func compile(
        _ files: [(String, Int)], commands: [String: FrontendCommand], arch: String, tmpPath: String, scratch: String
    ) async -> [Result<(file: String, library: String), CompileFailure>] {
        try? FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
        return await withTaskGroup(of: Result<(file: String, library: String), CompileFailure>.self) { group in
            for (file, number) in files {
                guard let command = commands[file] else {
                    group.addTask { .failure(CompileFailure(reason: "no compile command was logged for \((file as NSString).lastPathComponent)")) }
                    continue
                }
                group.addTask {
                    await Self.build(command, file: file, number: number, arch: arch, tmpPath: tmpPath, scratch: scratch)
                }
            }
            var results: [Result<(file: String, library: String), CompileFailure>] = []
            for await result in group { results.append(result) }
            return results
        }
    }

    private static func build(
        _ command: FrontendCommand, file: String, number: Int, arch: String, tmpPath: String, scratch: String
    ) async -> Result<(file: String, library: String), CompileFailure> {
        let name = ((file as NSString).lastPathComponent as NSString).deletingPathExtension
        let object = (scratch as NSString).appendingPathComponent("\(name)_\(number).o")
        let library = (tmpPath as NSString).appendingPathComponent("eval_injection_\(name)_\(number).dylib")
        let compile = FrontendCommands.compileWords(command, object: object)
        guard let executable = compile.first else { return .failure(CompileFailure(reason: "empty compile command")) }
        do {
            let compiled = try await ProcessRunner.run(executable, Array(compile.dropFirst()), timeout: 180)
            guard compiled.succeeded else {
                let text = compiled.errorText + compiled.text
                return .failure(
                    CompileFailure(reason: FrontendCommands.firstDiagnostic(in: text) ?? "swift-frontend could not compile \(name).swift"))
            }
            guard let link = FrontendCommands.linkWords(command: command, arch: arch, object: object, library: library),
                let linker = link.first
            else { return .failure(CompileFailure(reason: "the logged command named no SDK")) }
            let linked = try await ProcessRunner.run(linker, Array(link.dropFirst()), timeout: 120)
            guard linked.succeeded else {
                return .failure(CompileFailure(reason: "the library for \(name).swift did not link"))
            }
            return .success((file, library))
        } catch {
            return .failure(CompileFailure(reason: "\(error)"))
        }
    }

    private static func report(trigger: String, since began: ContinuousClock.Instant, clock: ContinuousClock) -> BuildReport {
        let took = clock.now - began
        let seconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
        return BuildReport(ok: true, path: .injected, trigger: trigger, seconds: seconds, finishedAt: Date(), issues: [])
    }

    private func frontendCommands(derivedData: String) async -> [String: FrontendCommand] {
        var merged: [String: FrontendCommand] = [:]
        for entry in FrontendCommands.logs(in: derivedData) {
            if logs[entry.path]?.modified != entry.modified {
                let text = await FrontendCommands.read(logAt: entry.path) ?? ""
                let parsed = FrontendCommands.parse(log: text)
                var keyed: [String: FrontendCommand] = [:]
                for (path, command) in parsed { keyed[ChangeClassifier.normalized(path)] = command }
                logs[entry.path] = CachedLog(modified: entry.modified, commands: keyed)
            }
            for (path, command) in logs[entry.path]?.commands ?? [:] where merged[path] == nil { merged[path] = command }
        }
        let present = Set(FrontendCommands.logs(in: derivedData).map(\.path))
        for path in logs.keys where path.hasPrefix(derivedData) && !present.contains(path) { logs[path] = nil }
        return merged
    }

    private func fingerprintSources(derivedData: String) async -> [String: Set<String>] {
        let paths = Array(await frontendCommands(derivedData: derivedData).keys)
        return await Task.detached {
            var found: [String: Set<String>] = [:]
            for path in paths {
                guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
                found[path] = LayoutFingerprint.of(text)
            }
            return found
        }.value
    }

    private static func fingerprint(of path: String) async -> Set<String>? {
        await Task.detached {
            (try? String(contentsOfFile: path, encoding: .utf8)).map { LayoutFingerprint.of($0) }
        }.value
    }

    /// The derived data folder an app was built into: the app lives at `<derived>/Build/Products/...`.
    static func derivedData(ofApp path: String) -> String {
        guard let range = path.range(of: "/Build/Products/") else { return (path as NSString).deletingLastPathComponent }
        return String(path[path.startIndex..<range.lowerBound])
    }

    static func newestModification(inBundle path: String) -> TimeInterval {
        let manager = FileManager.default
        var newest: TimeInterval = 0
        for name in (try? manager.contentsOfDirectory(atPath: path)) ?? [] {
            let entry = (path as NSString).appendingPathComponent(name)
            if let date = (try? manager.attributesOfItem(atPath: entry))?[.modificationDate] as? Date {
                newest = max(newest, date.timeIntervalSince1970)
            }
        }
        return newest
    }
}

/// Puts the two libraries into every app launch when instant updates can work: the tools are
/// installed and the server is listening. Otherwise the app is started exactly as it always was.
public struct HotReloadContributor: LaunchContributor {
    let tools: HotReloadTools
    let server: InjectionServer
    let strategy: HotReloadStrategy

    public init(tools: HotReloadTools, server: InjectionServer, strategy: HotReloadStrategy) {
        self.tools = tools
        self.server = server
        self.strategy = strategy
    }

    public func additions(sessionID: String, deviceUDID: String, product: BuildProduct) async -> LaunchAdditions {
        guard tools.isInstalled, let hookPort = server.hookPort else { return LaunchAdditions() }
        await strategy.launched(sessionID: sessionID, product: product)
        return LaunchAdditions(
            libraries: [tools.clientLibrary, tools.hookLibrary], environment: ["PREVIEWD_REFRESH_PORT": "\(hookPort)"])
    }
}
