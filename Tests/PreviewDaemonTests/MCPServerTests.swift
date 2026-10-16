import Foundation
import PreviewWire
import Testing

@testable import PreviewDaemon

private final class FakeBackend: PreviewBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var infos: [SessionInfo]
    var frame = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02, 0xFF, 0xD9])
    var rebuilds = 0
    var landNext: BuildReport?
    var inspectAnswer = Data(#"{"findings":[]}"#.utf8)
    var inspected: [(String, String)] = []
    var touches: [TouchRequest] = []
    var touchError: Error?
    var treeAnswer = Data()
    var helloAnswer = Data(#"{"window":{"width":400,"height":800}}"#.utf8)

    init(_ infos: [SessionInfo]) {
        self.infos = infos
    }

    func sessions() async throws -> [SessionInfo] {
        lock.withLock { infos }
    }

    func session(_ id: String) async throws -> SessionInfo {
        guard let found = lock.withLock({ infos.first(where: { $0.id == id }) }) else {
            throw PreviewToolError.failed("gone")
        }
        return found
    }

    func latestFrame(_ id: String) async throws -> Data { frame }

    func rebuild(_ id: String) async throws {
        lock.withLock {
            rebuilds += 1
            if let landNext, let index = infos.firstIndex(where: { $0.id == id }) {
                infos[index].lastBuild = landNext
            }
        }
    }

    func inspect(_ id: String, operation: String, arguments: [String: Any]) async throws -> Data {
        lock.withLock { inspected.append((id, operation)) }
        switch operation {
        case "hello": return helloAnswer
        case "tree" where !treeAnswer.isEmpty: return treeAnswer
        default: return inspectAnswer
        }
    }

    func touch(_ id: String, _ request: TouchRequest) async throws {
        if let touchError { throw touchError }
        lock.withLock { touches.append(request) }
    }
}

@Suite struct MCPServerTests {
    private func info(
        id: String = "abc123", path: String = "/Users/anna/PhotoNotes", build: BuildReport? = nil
    ) -> SessionInfo {
        SessionInfo(
            id: id, state: .live, step: nil,
            device: DeviceInfo(udid: "U", name: "pv-\(id)", deviceType: "t", runtime: "r"),
            app: AppInfo(name: "PhotoNotes", bundleID: "dev.photonotes"), project: ProjectRef(path: path),
            lastBuild: build, frame: FrameInfo(width: 604, height: 1312), startedAt: Date(), restarts: 0)
    }

    private func report(ok: Bool, at: Date, issues: [BuildIssue] = []) -> BuildReport {
        BuildReport(ok: ok, path: .rebuilt, trigger: "edit", seconds: 1.8, finishedAt: at, issues: issues)
    }

    private func request(_ method: String, id: Int? = 1, params: [String: Any] = [:]) -> Data {
        var object: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        if let id { object["id"] = id }
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    private func result(_ data: Data?) throws -> [String: Any] {
        let reply = try #require(data)
        let object = try #require(try JSONSerialization.jsonObject(with: reply) as? [String: Any])
        return try #require(object["result"] as? [String: Any])
    }

    private func server(_ backend: FakeBackend, project: String? = nil) -> MCPServer {
        MCPServer(backend: backend, project: project, version: "0.1.0", patience: .seconds(3), settle: .milliseconds(1))
    }

    @Test func initializeNamesTheServerAndItsTools() async throws {
        let answer = try result(await server(FakeBackend([])).handle(request("initialize")))
        #expect(answer["protocolVersion"] as? String == MCPServer.protocolVersion)
        #expect((answer["serverInfo"] as? [String: Any])?["name"] as? String == "previewd")
        #expect((answer["capabilities"] as? [String: Any])?["tools"] != nil)
    }

    @Test func notificationsGetNoAnswerAndUnknownMethodsAnError() async throws {
        let mcp = server(FakeBackend([]))
        #expect(await mcp.handle(request("notifications/initialized", id: nil)) == nil)
        let reply = try #require(await mcp.handle(request("nonsense")))
        let object = try #require(try JSONSerialization.jsonObject(with: reply) as? [String: Any])
        #expect((object["error"] as? [String: Any])?["code"] as? Int == -32601)
    }

    @Test func toolsListNamesTheEightTools() async throws {
        let answer = try result(await server(FakeBackend([])).handle(request("tools/list")))
        let names = (answer["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        #expect(
            names == [
                "preview_look", "preview_rebuild", "preview_status", "preview_tree", "preview_audit", "preview_tap",
                "preview_swipe", "preview_type",
            ])
    }

    @Test func lookReturnsTheLatestPictureWithWords() async throws {
        let backend = FakeBackend([info(build: report(ok: true, at: Date()))])
        let answer = try result(
            await server(backend).handle(request("tools/call", params: ["name": "preview_look"])))
        let content = try #require(answer["content"] as? [[String: Any]])
        #expect(content.first?["type"] as? String == "text")
        let image = try #require(content.last)
        #expect(image["type"] as? String == "image")
        #expect(image["mimeType"] as? String == "image/jpeg")
        #expect(Data(base64Encoded: image["data"] as? String ?? "") == backend.frame)
        #expect(answer["isError"] as? Bool == false)
    }

    @Test func rebuildWaitsForTheChangeAndReturnsThePicture() async throws {
        let before = Date(timeIntervalSince1970: 1_000)
        let backend = FakeBackend([info(build: report(ok: true, at: before))])
        backend.landNext = report(ok: true, at: before.addingTimeInterval(5))
        let answer = try result(
            await server(backend).handle(request("tools/call", params: ["name": "preview_rebuild"])))
        #expect(backend.rebuilds == 1)
        #expect(answer["isError"] as? Bool == false)
        let content = try #require(answer["content"] as? [[String: Any]])
        #expect(content.contains { $0["type"] as? String == "image" })
    }

    @Test func aFailedBuildComesBackAsErrorsNotAPicture() async throws {
        let before = Date(timeIntervalSince1970: 1_000)
        let backend = FakeBackend([info(build: report(ok: true, at: before))])
        backend.landNext = report(
            ok: false, at: before.addingTimeInterval(5),
            issues: [BuildIssue(severity: .error, message: "cannot find 'cornerRadus' in scope", file: "/a/SaveButton.swift", line: 48, column: 12)])
        let answer = try result(
            await server(backend).handle(request("tools/call", params: ["name": "preview_rebuild"])))
        #expect(answer["isError"] as? Bool == true)
        let content = try #require(answer["content"] as? [[String: Any]])
        let text = try #require(content.first?["text"] as? String)
        #expect(text.contains("SaveButton.swift:48"))
        #expect(text.contains("cornerRadus"))
        #expect(!content.contains { $0["type"] as? String == "image" })
    }

    @Test func noSessionAndAmbiguousSessionsAreExplained() async throws {
        let none = try result(
            await server(FakeBackend([])).handle(request("tools/call", params: ["name": "preview_status"])))
        #expect(none["isError"] as? Bool == true)
        let two = FakeBackend([info(id: "a", path: "/x/One"), info(id: "b", path: "/x/Two")])
        let ambiguous = try result(
            await server(two).handle(request("tools/call", params: ["name": "preview_status"])))
        #expect(ambiguous["isError"] as? Bool == true)
        let picked = try result(
            await server(two, project: "/x/Two").handle(request("tools/call", params: ["name": "preview_status"])))
        #expect(picked["isError"] as? Bool == false)
    }

    @Test func treeAndAuditGoToTheInspector() async throws {
        let backend = FakeBackend([info()])
        backend.inspectAnswer = Data(
            #"{"findings":[{"kind":"contrast","class":"UITextField","message":"1.9 to 1, needs 4.5"}]}"#.utf8)
        let audit = try result(
            await server(backend).handle(request("tools/call", params: ["name": "preview_audit"])))
        let text = try #require((audit["content"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(text.contains("1 problem"))
        #expect(text.contains("contrast"))
        _ = try result(
            await server(backend).handle(
                request("tools/call", params: ["name": "preview_tree", "arguments": ["maxDepth": 4]])))
        #expect(backend.inspected.map(\.1) == ["audit", "tree"])
    }

    private func call(_ backend: FakeBackend, _ tool: String, _ arguments: [String: Any]) async throws -> [String: Any] {
        try result(
            await server(backend).handle(request("tools/call", params: ["name": tool, "arguments": arguments])))
    }

    @Test func tapByPositionTouchesThereAndReturnsTheScreenAfterwards() async throws {
        let backend = FakeBackend([info()])
        let answer = try await call(backend, "preview_tap", ["x": 0.25, "y": 0.5])
        #expect(backend.touches == [.tap(x: 0.25, y: 0.5)])
        #expect(answer["isError"] as? Bool == false)
        let content = try #require(answer["content"] as? [[String: Any]])
        #expect(content.last?["type"] as? String == "image")
    }

    @Test func tapByTextFindsTheViewAndTapsItsCentre() async throws {
        let backend = FakeBackend([info()])
        backend.treeAnswer = Data(
            (#"{"root":{"class":"UIWindow","frame":[0,0,400,800],"children":["#
                + #"{"class":"UILabel","frame":[10,10,100,20],"text":"Save the date","children":[]},"#
                + #"{"class":"SaveButton","frame":[100,700,200,50],"text":"Save","accessibility":{"label":"Save"},"children":[]},"#
                + #"{"class":"UIButton","frame":[0,0,50,50],"hidden":true,"text":"Save","children":[]}]}}"#).utf8)
        let answer = try await call(backend, "preview_tap", ["text": "save"])
        #expect(answer["isError"] as? Bool == false)
        let sent = try #require(backend.touches.first)
        #expect(sent.action == .tap)
        #expect(sent.x == 0.5)
        #expect(sent.y == 725.0 / 800.0)
    }

    @Test func tapByTextThatIsNotThereSaysSoAndTouchesNothing() async throws {
        let backend = FakeBackend([info()])
        backend.treeAnswer = Data(#"{"root":{"class":"UIWindow","frame":[0,0,400,800],"children":[]}}"#.utf8)
        let answer = try await call(backend, "preview_tap", ["text": "Settings"])
        #expect(answer["isError"] as? Bool == true)
        #expect(backend.touches.isEmpty)
    }

    @Test func tapNeedsEitherTextOrBothCoordinates() async throws {
        let backend = FakeBackend([info()])
        let answer = try await call(backend, "preview_tap", ["x": 0.5])
        #expect(answer["isError"] as? Bool == true)
        #expect(backend.touches.isEmpty)
    }

    @Test func swipeSendsBothEndsAndTheDuration() async throws {
        let backend = FakeBackend([info()])
        _ = try await call(backend, "preview_swipe", ["x": 0.5, "y": 0.8, "toX": 0.5, "toY": 0.2, "seconds": 0.5])
        #expect(backend.touches == [.swipe(x: 0.5, y: 0.8, toX: 0.5, toY: 0.2, seconds: 0.5)])
        let missing = try await call(backend, "preview_swipe", ["x": 0.5])
        #expect(missing["isError"] as? Bool == true)
    }

    @Test func typeSendsTextAKeyOrAButton() async throws {
        let backend = FakeBackend([info()])
        _ = try await call(backend, "preview_type", ["text": "hello"])
        _ = try await call(backend, "preview_type", ["key": "return"])
        _ = try await call(backend, "preview_type", ["button": "home"])
        #expect(backend.touches == [.text("hello"), .key("return"), .button("home")])
        let empty = try await call(backend, "preview_type", [:])
        #expect(empty["isError"] as? Bool == true)
    }

    @Test func aRefusedTouchIsTheAgentsErrorNotACrash() async throws {
        let backend = FakeBackend([info()])
        backend.touchError = PreviewToolError.failed("The preview host answered 501: no touch tool")
        let answer = try await call(backend, "preview_tap", ["x": 0.5, "y": 0.5])
        #expect(answer["isError"] as? Bool == true)
        let text = try #require((answer["content"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(text.contains("501"))
    }

    @Test func anUnknownToolIsAnErrorResultNotACrash() async throws {
        let answer = try result(
            await server(FakeBackend([info()])).handle(request("tools/call", params: ["name": "preview_dance"])))
        #expect(answer["isError"] as? Bool == true)
    }

    @Test func aCleanAuditSaysSo() {
        #expect(MCPServer.readableAudit(Data(#"{"findings":[]}"#.utf8)) == "No problems found on this screen.")
    }
}
