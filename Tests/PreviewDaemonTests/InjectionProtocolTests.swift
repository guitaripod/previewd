import Foundation
import Testing

@testable import PreviewDaemon

@Suite struct InjectionProtocolTests {
    static func int(_ value: Int32) -> Data { InjectionWire.int(value) }
    static func string(_ text: String) -> Data { InjectionWire.string(text) }

    @Test func integersAndStringsAreLittleEndianAndLengthPrefixed() {
        #expect(Array(Self.int(4001)) == [0xA1, 0x0F, 0, 0])
        #expect(Array(Self.string("hi")) == [2, 0, 0, 0, 0x68, 0x69])
        #expect(Array(InjectionWire.load("/a")) == [1, 0, 0, 0, 2, 0, 0, 0, 0x2F, 0x61])
        #expect(Array(InjectionWire.xcodePath("/X"))[0] == 3)
    }

    @Test func decodesTheHelloAndTheResponsesThatFollow() throws {
        var decoder = ClientMessageDecoder()
        var bytes = Self.int(4001) + Self.string("/set/ABC/home")
        bytes += Self.int(0) + Self.string("iPhoneSimulator") + Self.string("arm64")
        bytes += Self.int(3) + Self.string("/tmp/")
        bytes += Self.int(8) + Self.string("/app/exe")
        bytes += Self.int(5) + Self.string("/root")
        bytes += Self.int(1) + Self.int(2) + Self.int(4)
        let messages = try decoder.feed(bytes)
        #expect(
            messages == [
                .hello(version: 4001, home: "/set/ABC/home"), .platform("iPhoneSimulator", arch: "arm64"),
                .tmpPath("/tmp/"), .executable("/app/exe"), .projectRoot("/root"), .injected, .failed, .unhide,
            ])
    }

    @Test func aMessageCutInHalfWaitsForTheRest() throws {
        var decoder = ClientMessageDecoder()
        let all = Self.int(4001) + Self.string("/home/é") + Self.int(3) + Self.string("/tmp")
        var seen: [ClientMessage] = []
        for byte in all { seen += try decoder.feed(Data([byte])) }
        #expect(seen == [.hello(version: 4001, home: "/home/é"), .tmpPath("/tmp")])
    }

    @Test func screenshotsAndDetailsAreSkippedWholeAndWrongVersionsRefused() throws {
        var decoder = ClientMessageDecoder()
        var bytes = Self.int(4001) + Self.string("/h")
        bytes += Self.int(9) + Self.string("name.png") + Self.int(3) + Data([1, 2, 3])
        bytes += Self.int(6) + Self.string("detail") + Self.int(1)
        #expect(try decoder.feed(bytes) == [.hello(version: 4001, home: "/h"), .ignored(code: 9), .ignored(code: 6), .injected])
        var strict = ClientMessageDecoder()
        #expect(throws: ClientMessageDecoder.Failure.wrongVersion(7)) { try strict.feed(Self.int(7) + Self.string("/h")) }
        var odd = ClientMessageDecoder()
        _ = try odd.feed(Self.int(4001) + Self.string("/h"))
        #expect(throws: ClientMessageDecoder.Failure.unknownResponse(99)) { try odd.feed(Self.int(99)) }
        var negative = ClientMessageDecoder()
        _ = try negative.feed(Self.int(4001) + Self.string("/h"))
        #expect(throws: ClientMessageDecoder.Failure.badLength(-1)) { try negative.feed(Self.int(3) + Self.int(-1)) }
    }

    @Test func theSimulatorIsReadFromTheHomePath() {
        let device = "63427587-1A2B-4C3D-8E9F-0123456789AB"
        let app = "50145B0A-1111-2222-3333-444455556666"
        let home = "/tmp/injset/\(device)/data/Containers/Data/Application/\(app)"
        #expect(SimulatorRouting.udid(inHome: home) == device)
        #expect(SimulatorRouting.udid(inHome: home.lowercased()) == device)
        #expect(SimulatorRouting.udid(inHome: "/x/\(device)/other") == device)
        #expect(SimulatorRouting.udid(inHome: "/Users/me") == nil)
        #expect(SimulatorRouting.udid(inHome: "/x/not-a-uuid/data/Containers") == nil)
    }
}
