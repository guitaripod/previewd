import Foundation
import Testing

@testable import PreviewDaemon

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

private final class Inbox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func store(_ value: Data) { lock.withLock { data = value } }

    var value: Data { lock.withLock { data } }
}

private final class FakeAgent: @unchecked Sendable {
    let port: Int
    private let listener: Int32
    private let inbox: Inbox

    init(reply: Data) {
        #if canImport(Darwin)
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        #else
            let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        var yes: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        listen(descriptor, 1)
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        listener = descriptor
        port = Int(UInt16(bigEndian: bound.sin_port))
        let inbox = Inbox()
        self.inbox = inbox
        Thread.detachNewThread {
            let client = accept(descriptor, nil, nil)
            guard client >= 0 else { return }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = recv(client, &buffer, buffer.count, 0)
            if count > 0 { inbox.store(Data(buffer.prefix(count))) }
            var out = reply
            out.append(0x0A)
            _ = out.withUnsafeBytes { send(client, $0.baseAddress, out.count, 0) }
            close(client)
        }
    }

    var request: Data { inbox.value }

    deinit { close(listener) }
}

@Suite struct InspectorTests {
    @Test func embeddedSourceMatchesTheFilesItWasMadeFrom() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let swift = root.appendingPathComponent("Agent/PreviewAgent.swift")
        let boot = root.appendingPathComponent("Agent/boot.c")
        guard FileManager.default.fileExists(atPath: swift.path) else { return }
        let swiftFile = try String(contentsOf: swift, encoding: .utf8).trimmingCharacters(in: .newlines)
        let bootFile = try String(contentsOf: boot, encoding: .utf8).trimmingCharacters(in: .newlines)
        #expect(swiftFile == InspectorSource.swift.trimmingCharacters(in: .newlines))
        #expect(bootFile == InspectorSource.boot.trimmingCharacters(in: .newlines))
    }

    @Test func eachSessionGetsItsOwnStablePortInTheRange() async {
        let ports = InspectorPorts(base: 47_900, span: 50)
        let a = await ports.port(for: "aaa111")
        let b = await ports.port(for: "bbb222")
        #expect(a != b)
        #expect((47_900..<47_950).contains(a))
        #expect(await ports.port(for: "aaa111") == a)
        await ports.release("aaa111")
        #expect(await ports.existing("aaa111") == nil)
    }

    @Test func aRequestIsALineOfJSONAndTheAnswerComesBack() async throws {
        let agent = FakeAgent(reply: Data(#"{"id":1,"ok":true,"findings":[]}"#.utf8))
        let answer = try await InspectorClient.call(port: agent.port, operation: "audit", arguments: ["strict": true])
        #expect(String(decoding: answer, as: UTF8.self) == #"{"id":1,"ok":true,"findings":[]}"#)
        let sent = try #require(
            try JSONSerialization.jsonObject(with: agent.request) as? [String: Any])
        #expect(sent["op"] as? String == "audit")
        #expect(sent["strict"] as? Bool == true)
        #expect(sent["id"] as? Int == 1)
    }

    @Test func noListenerMeansTheInspectorIsNotRunning() async {
        let free = (47_000..<47_100).first { InspectorPorts.isFree($0) } ?? 47_000
        await #expect(throws: InspectorError.notRunning) {
            _ = try await InspectorClient.call(port: free, operation: "ping", arguments: [:], timeout: 1)
        }
    }

    @Test func withoutTheLibraryAnAppIsLaunchedUntouched() async {
        let inspector = PreviewInspector(home: NSTemporaryDirectory() + "no-such-\(UUID().uuidString)")
        let extra = await inspector.additions(
            sessionID: "x", deviceUDID: "U", product: BuildProduct(appPath: "/a", bundleID: "b", name: "n"))
        #expect(extra == LaunchAdditions())
    }
}

@Suite struct InspectorDoctorTests {
    @Test func theDoctorOffersTheInspectorAsAnOptionalFix() {
        let tools = InspectorTools(home: NSTemporaryDirectory() + "none-\(UUID().uuidString)")
        let doctor = Doctor(
            simulator: Simctl(set: NSTemporaryDirectory() + "set"), tool: SimVideoTool(home: tools.home), home: tools.home,
            inspector: tools)
        let check = doctor.screenInspector(tools)
        #expect(check.id == "inspector")
        #expect(check.state == .fixable)
        #expect(check.fix == "installInspector")
        #expect(check.optional == true)
    }
}

@Suite struct DiskGateTests {
    private func doctor(minimum: Double) -> Doctor {
        let home = NSTemporaryDirectory()
        return Doctor(
            simulator: Simctl(set: home + "set"), tool: SimVideoTool(home: home), home: home, minimumFreeGigabytes: minimum)
    }

    @Test func aDiskThatCannotSpareTheBuildIsRefusedAndSaysHowMuchIsNeeded() {
        let check = doctor(minimum: 1_000_000).disk()
        #expect(check.state == .needsYou)
        #expect(check.detail?.contains("Builds need about 1000000 GB") == true)
    }

    @Test func aMacThatKnowsItNeedsLessCanLowerTheGate() {
        #expect(doctor(minimum: 0).disk().state == .ok)
    }
}

@Suite struct InspectorReopenTests {
    @Test func aSessionIsReopenedOnceAndOnlyWhenTheLibraryExists() async throws {
        let home = NSTemporaryDirectory() + "reopen-\(UUID().uuidString)"
        let inspector = PreviewInspector(home: home)
        #expect(await inspector.shouldReopen(session: "a") == false)
        try FileManager.default.createDirectory(atPath: inspector.tools.directory, withIntermediateDirectories: true)
        let library = inspector.tools.directory + "/libPreviewAgent.dylib"
        FileManager.default.createFile(atPath: library, contents: Data("x".utf8), attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(atPath: home) }
        #expect(await inspector.shouldReopen(session: "a"))
        #expect(await inspector.shouldReopen(session: "a") == false)
        #expect(await inspector.shouldReopen(session: "b"))
        await inspector.release(session: "a")
        #expect(await inspector.shouldReopen(session: "a"))
    }
}
