import Foundation
import PreviewWire

/// What the agent's tools need from a preview host. A protocol so the tools can be exercised
/// against a fake, and so the same server speaks to a host on this machine or on another one.
public protocol PreviewBackend: Sendable {
    func sessions() async throws -> [SessionInfo]
    func session(_ id: String) async throws -> SessionInfo
    func latestFrame(_ id: String) async throws -> Data
    func rebuild(_ id: String) async throws
    func inspect(_ id: String, operation: String, arguments: [String: Any]) async throws -> Data
}

public enum PreviewToolError: Error, Equatable {
    case noSession(String)
    case failed(String)
}

/// The preview as the coding agent sees it: a Model Context Protocol server on stdin and stdout.
/// An agent that edits a screen and cannot look at it is guessing; with these tools it can ask for
/// the picture, wait for its own change to land, read what is wrong with it and fix that before
/// it says it is done.
public struct MCPServer: Sendable {
    public static let protocolVersion = "2025-06-18"

    private let backend: any PreviewBackend
    private let project: String?
    private let version: String
    private let patience: Duration

    public init(backend: any PreviewBackend, project: String?, version: String, patience: Duration = .seconds(120)) {
        self.backend = backend
        self.project = project
        self.version = version
        self.patience = patience
    }

    public func run(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) async {
        var pending = Data()
        while true {
            let chunk = input.availableData
            if chunk.isEmpty { return }
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<newline]
                pending.removeSubrange(pending.startIndex...newline)
                guard !line.isEmpty else { continue }
                if let reply = await handle(Data(line)) {
                    output.write(reply + Data([0x0A]))
                }
            }
        }
    }

    /// One JSON-RPC message in, its answer out; nothing for a notification.
    public func handle(_ message: Data) async -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: message) as? [String: Any],
            let method = object["method"] as? String
        else { return nil }
        let id = object["id"]
        guard let id else { return nil }
        let params = object["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            return respond(id, result: [
                "protocolVersion": Self.protocolVersion,
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "previewd", "version": version],
                "instructions":
                    "Look at the app you are changing. Call preview_rebuild after an edit to wait for it to land and see it; call preview_look to see the current screen; preview_audit for readability and tap-size problems.",
            ])
        case "ping":
            return respond(id, result: [String: Any]())
        case "tools/list":
            return respond(id, result: ["tools": Self.tools])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            return respond(id, result: await call(name, arguments))
        default:
            return respondError(id, code: -32601, message: "Method not found: \(method)")
        }
    }

    static var tools: [[String: Any]] { [
        [
            "name": "preview_look",
            "description":
                "Returns a picture of the app as it is running right now in the live preview, with whether the last change built. Use it to check how a screen looks.",
            "inputSchema": schema([:]),
        ],
        [
            "name": "preview_rebuild",
            "description":
                "Waits for the preview to rebuild with your latest edits (or asks it to), then returns the new picture, or the compiler's errors when it would not build. Call this after changing UI code instead of guessing.",
            "inputSchema": schema([:]),
        ],
        [
            "name": "preview_status",
            "description": "Says whether the preview is live, what the last build did and how long it took.",
            "inputSchema": schema([:]),
        ],
        [
            "name": "preview_tree",
            "description":
                "Returns the running screen's view hierarchy: class, frame in points, text, colours and accessibility of each view. Use it to find exactly which view draws something.",
            "inputSchema": schema(["maxDepth": ["type": "integer", "description": "How deep to go (default 12)"]]),
        ],
        [
            "name": "preview_audit",
            "description":
                "Checks the running screen for hard-to-read text (contrast), controls smaller than 44 points, cut-off text and missing VoiceOver labels, with the measured values. Fix what it finds, then call preview_rebuild.",
            "inputSchema": schema([:]),
        ],
    ] }

    private static func schema(_ properties: [String: Any]) -> [String: Any] {
        ["type": "object", "properties": properties, "additionalProperties": false]
    }

    func call(_ name: String, _ arguments: [String: Any]) async -> [String: Any] {
        do {
            let info = try await resolve()
            switch name {
            case "preview_look":
                return try await look(info)
            case "preview_status":
                return text(describe(info))
            case "preview_rebuild":
                return try await rebuild(info)
            case "preview_tree":
                let depth = (arguments["maxDepth"] as? Int) ?? 12
                let data = try await backend.inspect(info.id, operation: "tree", arguments: ["maxDepth": depth])
                return text(String(decoding: data, as: UTF8.self))
            case "preview_audit":
                let data = try await backend.inspect(info.id, operation: "audit", arguments: [:])
                return text(Self.readableAudit(data))
            default:
                return failure("There is no tool called \(name)")
            }
        } catch PreviewToolError.noSession(let reason) {
            return failure(reason)
        } catch PreviewToolError.failed(let reason) {
            return failure(reason)
        } catch {
            return failure("The preview host did not answer: \(error)")
        }
    }

    private func resolve() async throws -> SessionInfo {
        let live = try await backend.sessions().filter { $0.state != .stopped }
        guard !live.isEmpty else {
            throw PreviewToolError.noSession("No preview is running. Open a Preview pane for this app first.")
        }
        if let project {
            let wanted = live.filter { $0.project.path.hasSuffix(project) || project.hasSuffix($0.project.path) }
            if let first = wanted.first { return first }
        }
        if live.count == 1, let only = live.first { return only }
        let names = live.map { "\($0.app?.name ?? $0.id) (\($0.project.path))" }.joined(separator: ", ")
        throw PreviewToolError.noSession("Several previews are running: \(names). Start the tool from the app's folder.")
    }

    private func look(_ info: SessionInfo) async throws -> [String: Any] {
        let frame = try await backend.latestFrame(info.id)
        return content([textPart(describe(info)), imagePart(frame)])
    }

    private func rebuild(_ info: SessionInfo) async throws -> [String: Any] {
        let before = info.lastBuild?.finishedAt
        try await backend.rebuild(info.id)
        let deadline = ContinuousClock.now + patience
        var current = info
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(400))
            current = try await backend.session(info.id)
            if let finished = current.lastBuild?.finishedAt, finished != before, current.step != "Updating" { break }
            if current.state == .failed { break }
        }
        guard let report = current.lastBuild, report.finishedAt != before else {
            return failure("The preview did not finish rebuilding in time. \(describe(current))")
        }
        if !report.ok {
            return failure(Self.describeFailure(report))
        }
        try await Task.sleep(for: .milliseconds(700))
        let frame = try await backend.latestFrame(info.id)
        return content([textPart(describe(current)), imagePart(frame)])
    }

    func describe(_ info: SessionInfo) -> String {
        var parts = ["\(info.app?.name ?? "The app") on \(info.device.name): \(info.state.rawValue)"]
        if let report = info.lastBuild {
            parts.append(
                report.ok
                    ? "last change landed (\(report.path.rawValue), \(String(format: "%.1f", report.seconds)) s)"
                    : "the last change did not build")
        }
        if let frame = info.frame { parts.append("picture \(frame.width)x\(frame.height)") }
        return parts.joined(separator: "; ") + "."
    }

    static func describeFailure(_ report: BuildReport) -> String {
        let errors = report.issues.filter { $0.severity == .error }
        var lines = ["The app did not build. The preview still shows the last version that worked."]
        for issue in errors.prefix(8) {
            let place = issue.file.map { ($0 as NSString).lastPathComponent + (issue.line.map { ":\($0)" } ?? "") + ": " } ?? ""
            lines.append("- \(place)\(issue.message)")
        }
        return lines.joined(separator: "\n")
    }

    static func readableAudit(_ data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let findings = object["findings"] as? [[String: Any]]
        else { return String(decoding: data, as: UTF8.self) }
        if findings.isEmpty { return "No problems found on this screen." }
        var lines = ["\(findings.count) problem\(findings.count == 1 ? "" : "s") on this screen:"]
        for finding in findings {
            let kind = finding["kind"] as? String ?? "problem"
            let message = finding["message"] as? String ?? ""
            let node = finding["class"] as? String ?? ""
            lines.append("- [\(kind)] \(node): \(message)")
        }
        return lines.joined(separator: "\n")
    }

    private func textPart(_ text: String) -> [String: Any] { ["type": "text", "text": text] }

    private func imagePart(_ jpeg: Data) -> [String: Any] {
        ["type": "image", "data": jpeg.base64EncodedString(), "mimeType": "image/jpeg"]
    }

    private func content(_ parts: [[String: Any]]) -> [String: Any] { ["content": parts, "isError": false] }

    private func text(_ value: String) -> [String: Any] { content([textPart(value)]) }

    private func failure(_ value: String) -> [String: Any] {
        ["content": [textPart(value)], "isError": true]
    }

    private func respond(_ id: Any, result: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func respondError(_ id: Any, code: Int, message: String) -> Data? {
        try? JSONSerialization.data(
            withJSONObject: ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }
}
