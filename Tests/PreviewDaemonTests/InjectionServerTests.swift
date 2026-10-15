import Foundation
import Testing

@testable import PreviewDaemon

/// An app standing in for the InjectionNext client: it says hello the way the real one does and
/// answers what it is told, so the server is tested against real sockets.
final class FakeApp: @unchecked Sendable {
    let descriptor: Int32
    var decoder = Data()

    init?(port: Int, home: String, tmp: String = "/tmp/app/") {
        guard let descriptor = LoopbackSocket.connectLoopback(port: port) else { return nil }
        self.descriptor = descriptor
        var hello = InjectionWire.int(InjectionWire.version) + InjectionWire.string(home)
        hello += InjectionWire.int(0) + InjectionWire.string("iPhoneSimulator") + InjectionWire.string("arm64")
        hello += InjectionWire.int(3) + InjectionWire.string(tmp)
        _ = LoopbackSocket.transmit(descriptor, hello)
    }

    func readInt() -> Int32? {
        while decoder.count < 4 { guard let more = LoopbackSocket.receive(descriptor) else { return nil }; decoder.append(more) }
        var cursor = ClientMessageDecoder.Cursor(data: decoder)
        let result = cursor.int()
        decoder.removeFirst(4)
        return result
    }

    func readString() -> String? {
        guard let length = readInt() else { return nil }
        while decoder.count < Int(length) { guard let more = LoopbackSocket.receive(descriptor) else { return nil }; decoder.append(more) }
        let text = String(decoding: decoder.prefix(Int(length)), as: UTF8.self)
        decoder.removeFirst(Int(length))
        return text
    }

    func say(_ code: Int32) { _ = LoopbackSocket.transmit(descriptor, InjectionWire.int(code)) }
    func close() { LoopbackSocket.release(descriptor) }
}

@Suite struct InjectionServerTests {
    static let udid = "63427587-1A2B-4C3D-8E9F-0123456789AB"
    static var home: String { "/tmp/set/\(udid)/data/Containers/Data/Application/50145B0A-1111-2222-3333-444455556666" }

    static func waitFor(_ condition: @Sendable () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    @Test func aClientIsRoutedToItsSimulatorAndToldWhichXcode() async throws {
        let server = InjectionServer(port: 0, xcodeApplication: "/Applications/Xcode.app")
        defer { server.stop() }
        let port = try #require(server.start().portValue)
        let app = try #require(FakeApp(port: port, home: Self.home))
        defer { app.close() }
        #expect(app.readInt() == 3)
        #expect(app.readString() == "/Applications/Xcode.app")
        #expect(await Self.waitFor { server.client(for: Self.udid)?.tmpPath == "/tmp/app" })
        #expect(server.client(for: Self.udid.lowercased()) != nil)
        #expect(server.client(for: "00000000-0000-0000-0000-000000000000") == nil)
        #expect(server.client(for: Self.udid)?.arch == "arm64")
    }

    @Test func loadingALibraryWaitsForTheAppsAnswer() async throws {
        let server = InjectionServer(port: 0, xcodeApplication: "/X")
        defer { server.stop() }
        let port = try #require(server.start().portValue)
        let app = try #require(FakeApp(port: port, home: Self.home))
        defer { app.close() }
        _ = app.readInt()
        _ = app.readString()
        #expect(await Self.waitFor { server.client(for: Self.udid)?.tmpPath.isEmpty == false })
        let client = try #require(server.client(for: Self.udid))
        let answer = Task.detached { () -> (Int32?, String?) in
            let code = app.readInt()
            let path = app.readString()
            app.say(1)
            return (code, path)
        }
        let outcome = await client.load("/tmp/app/eval_injection_A_1.dylib", timeout: 5)
        #expect(outcome == .injected)
        let seen = await answer.value
        #expect(seen.0 == 1)
        #expect(seen.1 == "/tmp/app/eval_injection_A_1.dylib")
    }

    @Test func aRefusedLoadIsFailedAndASilentAppTimesOut() async throws {
        let server = InjectionServer(port: 0, xcodeApplication: "/X")
        defer { server.stop() }
        let port = try #require(server.start().portValue)
        let app = try #require(FakeApp(port: port, home: Self.home))
        defer { app.close() }
        _ = app.readInt()
        _ = app.readString()
        #expect(await Self.waitFor { server.client(for: Self.udid)?.tmpPath.isEmpty == false })
        let client = try #require(server.client(for: Self.udid))
        let refuse = Task.detached {
            _ = app.readInt()
            _ = app.readString()
            app.say(2)
            app.say(4)
        }
        #expect(await client.load("/a", timeout: 5) == .failed)
        await refuse.value
        #expect(await client.load("/b", timeout: 0.2) == .timedOut)
    }

    @Test func aClientThatLeavesIsGoneAndPendingLoadsEnd() async throws {
        let server = InjectionServer(port: 0, xcodeApplication: "/X")
        defer { server.stop() }
        let port = try #require(server.start().portValue)
        let app = try #require(FakeApp(port: port, home: Self.home))
        _ = app.readInt()
        _ = app.readString()
        #expect(await Self.waitFor { server.client(for: Self.udid)?.tmpPath.isEmpty == false })
        let client = try #require(server.client(for: Self.udid))
        let leaving = Task.detached {
            _ = app.readInt()
            _ = app.readString()
            app.close()
        }
        #expect(await client.load("/a", timeout: 5) == .disconnected)
        await leaving.value
        #expect(await Self.waitFor { server.client(for: Self.udid) == nil })
    }

    @Test func aClientWithoutASimulatorInItsHomeIsRefused() async throws {
        let server = InjectionServer(port: 0, xcodeApplication: "/X")
        defer { server.stop() }
        let port = try #require(server.start().portValue)
        let app = try #require(FakeApp(port: port, home: "/Users/someone"))
        defer { app.close() }
        #expect(app.readInt() == nil)
    }

    @Test func theRefreshHookIsPokedAndReportsTheFrame() async throws {
        let server = InjectionServer(port: 0, xcodeApplication: "/X")
        defer { server.stop() }
        let hookPort = try #require(server.start().hookPortValue)
        let hook = try #require(LoopbackSocket.connectLoopback(port: hookPort))
        defer { LoopbackSocket.release(hook) }
        _ = LoopbackSocket.transmit(hook, Data("H\(Self.home)\n".utf8))
        #expect(await Self.waitFor { server.hook(for: Self.udid) != nil })
        let poked = Task.detached { () -> UInt8? in
            guard let bytes = LoopbackSocket.receive(hook) else { return nil }
            _ = LoopbackSocket.transmit(hook, Data("D123\n".utf8))
            return bytes.first
        }
        #expect(await server.hook(for: Self.udid)?.refresh(timeout: 5) == true)
        #expect(await poked.value == UInt8(ascii: "R"))
        #expect(await server.hook(for: Self.udid)?.refresh(timeout: 0.2) == false)
    }

    @Test func aPortAnotherProgramHoldsMakesTheServerUnavailable() async throws {
        let first = InjectionServer(port: 0, xcodeApplication: "/X")
        defer { first.stop() }
        let port = try #require(first.start().portValue)
        let second = InjectionServer(port: port, xcodeApplication: "/X")
        let state = second.start()
        guard case .unavailable(let reason) = state else {
            Issue.record("expected unavailable, got \(state)")
            return
        }
        #expect(reason.contains("\(port)"))
        #expect(!second.isListening)
    }
}

extension InjectionServer.State {
    var portValue: Int? {
        if case .listening(let port, _) = self { return port }
        return nil
    }

    var hookPortValue: Int? {
        if case .listening(_, let port) = self { return port }
        return nil
    }
}
