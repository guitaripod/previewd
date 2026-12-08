import Foundation
import PreviewWire
import Testing

@testable import PreviewDaemon

@Suite struct SimHostWireTests {
    private func le16(_ value: UInt16) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    private func le32(_ value: UInt32) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    private func le64(_ value: UInt64) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    private func bits(_ value: Double) -> [UInt8] { le64(value.bitPattern) }

    @Test func aTouchIsALengthAKindAndThePanel() {
        let touch = SimHostWire.input(.touch(.down, x: 0.25, y: 0.75, screen: .duoInner, edge: 0))
        #expect(
            [UInt8](touch) == [0x0D, 0, 0, 0, 0x10, 0x01, 0x00, 0x00, 0x00, 0x80, 0x3E, 0x00, 0x00, 0x40, 0x3F, 0x02, 0x00]
        )
        let up = SimHostWire.input(.touch(.up, x: 1, y: 0, screen: .main, edge: 3))
        #expect(
            [UInt8](up) == [0x0D, 0, 0, 0, 0x10, 0x01, 0x02] + le32(0x3F800000)
                + [0, 0, 0, 0] + [0x00, 0x03])
    }

    @Test func theGreetingIsVersionOneAndTheClientsName() {
        let hello = SimHostWire.hello(name: "previewd")
        #expect(
            [UInt8](hello) == [0x0F, 0, 0, 0, 0x01, 0x01, 0x00, 0x08, 0, 0, 0]
                + [UInt8]("previewd".utf8))
    }

    @Test func keysTextFoldsTurnsAndButtonsHaveTheirOwnTags() {
        let key = SimHostWire.input(.key(usage: 40, down: true))
        #expect([UInt8](key) == [0x07, 0, 0, 0, 0x10, 0x03] + le32(40) + [0x01])
        let text = SimHostWire.input(.type("Hi!"))
        #expect([UInt8](text) == [0x09, 0, 0, 0, 0x10, 0x04] + le32(3) + [UInt8]("Hi!".utf8))
        let fold = SimHostWire.input(.fold(degrees: 130, milliseconds: 180))
        #expect([UInt8](fold) == [0x12, 0, 0, 0, 0x10, 0x05] + bits(130) + bits(180))
        let turn = SimHostWire.input(.orientation(.landscapeRight))
        #expect([UInt8](turn) == [0x03, 0, 0, 0, 0x10, 0x06, 0x04])
        let button = SimHostWire.input(.button(page: 0x0C, usage: 0xE9, down: false))
        #expect([UInt8](button) == [0x0B, 0, 0, 0, 0x10, 0x07] + le32(0x0C) + le32(0xE9) + [0x00])
    }

    @Test func theWelcomeAndTheStateAreReadBack() {
        var reader = SimHostWire.Reader()
        let welcome = SimHostWire.encode(.welcome(version: 1, client: 7))
        #expect([UInt8](welcome) == [0x07, 0, 0, 0, 0x02] + le16(1) + le32(7))
        let state = SimHostWire.encode(
            .state(SimHostWire.State(hinge: 92.5, held: .upsideDown, lit: .duoInner)))
        #expect(reader.read(welcome + state) == [
            .welcome(version: 1, client: 7),
            .state(SimHostWire.State(hinge: 92.5, held: .upsideDown, lit: .duoInner)),
        ])
    }

    @Test func anUnknownHingeAndAnUnknownPanelComeBackAsNothing() {
        var reader = SimHostWire.Reader()
        let state = SimHostWire.encode(.state(SimHostWire.State(hinge: nil, held: .portrait, lit: nil)))
        #expect([UInt8](state.suffix(2)) == [0x01, 0xFF])
        #expect(reader.read(state) == [.state(SimHostWire.State(hinge: nil, held: .portrait, lit: nil))])
    }

    @Test func messagesSplitAcrossReadsAndAStrangerIsSkipped() {
        let bytes =
            SimHostWire.encode(.welcome(version: 1, client: 2)) + SimHostWire.encode(.other(kind: 0x20))
            + SimHostWire.encode(.state(SimHostWire.State(hinge: nil, held: .portrait, lit: .main)))
        var reader = SimHostWire.Reader()
        var read: [SimHostWire.Message] = []
        for byte in bytes { read += reader.read(Data([byte])) }
        #expect(read == [
            .welcome(version: 1, client: 2), .other(kind: 0x20),
            .state(SimHostWire.State(hinge: nil, held: .portrait, lit: .main)),
        ])
    }

    @Test func aFrameWithNoLengthDropsWhatCameWithItAndTheStreamRecovers() {
        var reader = SimHostWire.Reader()
        var broken = Data([0, 0, 0, 0])
        broken.append(contentsOf: SimHostWire.encode(.welcome(version: 1, client: 1)))
        #expect(reader.read(broken).isEmpty)
        let state = SimHostWire.encode(.state(SimHostWire.State(hinge: 4, held: .portrait, lit: .duoCover)))
        #expect(reader.read(state) == [.state(SimHostWire.State(hinge: 4, held: .portrait, lit: .duoCover))])
        #expect(reader.read(Data([0xFF, 0xFF, 0xFF, 0xFF])).isEmpty)
        #expect(reader.read(state) == [.state(SimHostWire.State(hinge: 4, held: .portrait, lit: .duoCover))])
    }
}

@Suite struct SimHostPlanTests {
    private let open = SimHostState(hinge: 180, held: .portrait, lit: .duoInner)

    private func steps(_ route: SimHostPlan.Route) -> [SimHostStep]? {
        guard case .steps(let steps) = route else { return nil }
        return steps
    }

    @Test func aTapIsDownFortyFiveMillisecondsAndUp() throws {
        let route = try SimHostPlan.route(for: .tap(x: 0.5, y: 0.25), state: open)
        #expect(
            route
                == .steps([
                    SimHostStep(.touch(.down, x: 0.5, y: 0.25, screen: .duoInner, edge: 0)),
                    SimHostStep(
                        .touch(.up, x: 0.5, y: 0.25, screen: .duoInner, edge: 0), pause: TouchPlan.tapHold),
                ]))
    }

    @Test func beganMovedAndEndedAreTheThreePhasesOfOneFinger() throws {
        #expect(
            steps(try SimHostPlan.route(for: TouchRequest(action: .began, x: 0.25, y: 0.75), state: open))
                == [SimHostStep(.touch(.down, x: 0.25, y: 0.75, screen: .duoInner, edge: 0))])
        #expect(
            steps(try SimHostPlan.route(for: TouchRequest(action: .moved, x: 0.25, y: 0.75), state: open))
                == [SimHostStep(.touch(.move, x: 0.25, y: 0.75, screen: .duoInner, edge: 0))])
        #expect(
            steps(try SimHostPlan.route(for: TouchRequest(action: .ended, x: 0.25, y: 0.75), state: open))
                == [SimHostStep(.touch(.up, x: 0.25, y: 0.75, screen: .duoInner, edge: 0))])
    }

    @Test func aSwipeIsAFingerMovedInStepsOverTheTimeAsked() throws {
        let route = try SimHostPlan.route(
            for: .swipe(x: 0.5, y: 0.8, toX: 0.5, toY: 0.2, seconds: 0.4), state: open)
        guard let steps = steps(route) else {
            Issue.record("a swipe is delivered by the host")
            return
        }
        #expect(steps.first == SimHostStep(.touch(.down, x: 0.5, y: 0.8, screen: .duoInner, edge: 0)))
        #expect(steps.last == SimHostStep(.touch(.up, x: 0.5, y: 0.2, screen: .duoInner, edge: 0)))
        let moves = steps.compactMap { step -> (Float, Float)? in
            guard case .touch(.move, let x, let y, _, _) = step.input else { return nil }
            return (x, y)
        }
        #expect(moves.count == 25)
        #expect(abs(steps.reduce(0) { $0 + $1.pause } - 0.4) < 1e-6)
        #expect(moves.map { $0.0 }.allSatisfy { $0 == 0.5 })
        #expect(zip(moves.map { $0.1 }, moves.map { $0.1 }.dropFirst()).allSatisfy { $0 >= $1 - 1e-6 })
        #expect(abs((moves.last?.1 ?? 0) - 0.2) < 1e-6)
    }

    @Test func aVeryShortOrLongSwipeKeepsSaneNumberOfSteps() throws {
        let quick = try SimHostPlan.route(for: .swipe(x: 0, y: 0, toX: 1, toY: 1, seconds: 0.01), state: open)
        #expect(steps(quick)?.count == 1 + 3 + 1)
        let slow = try SimHostPlan.route(for: .swipe(x: 0, y: 0, toX: 1, toY: 1, seconds: 5), state: open)
        #expect(steps(slow)?.count == 1 + TouchPlan.maxSteps + 1)
    }

    @Test func aSwipeNeedsAPositiveDurationWithinTheLimit() {
        for seconds in [0.0, -1.0, 6.0] {
            #expect(throws: TouchError.self) {
                try SimHostPlan.route(
                    for: .swipe(x: 0, y: 0, toX: 1, toY: 1, seconds: seconds), state: open)
            }
        }
    }

    @Test func textIsOneTypeMessageWithTheSameRules() throws {
        #expect(steps(try SimHostPlan.route(for: .text("Hi!"), state: open)) == [SimHostStep(.type("Hi!"))])
        #expect(throws: TouchError.self) { try SimHostPlan.route(for: .text("ok é"), state: open) }
        #expect(throws: TouchError.self) { try SimHostPlan.route(for: .text(""), state: open) }
        #expect(throws: TouchError.self) {
            try SimHostPlan.route(
                for: .text(String(repeating: "a", count: TouchPlan.longestText + 1)), state: open)
        }
    }

    @Test func aNamedKeyIsItsPageSevenUsage() throws {
        #expect(
            steps(try SimHostPlan.route(for: .key("Return"), state: open)) == [
                SimHostStep(.key(usage: 40, down: true)), SimHostStep(.key(usage: 40, down: false)),
            ])
        #expect(throws: TouchError.self) { try SimHostPlan.route(for: .key("f13"), state: open) }
    }

    @Test func theVolumeAndLockButtonsArePageTwelveUsages() throws {
        #expect(
            steps(try SimHostPlan.route(for: .button("volumeUp"), state: open)) == [
                SimHostStep(.button(page: 0x0C, usage: 0xE9, down: true)),
                SimHostStep(.button(page: 0x0C, usage: 0xE9, down: false), pause: 0.05),
            ])
        #expect(
            steps(try SimHostPlan.route(for: .button("volumeDown"), state: open)) == [
                SimHostStep(.button(page: 0x0C, usage: 0xEA, down: true)),
                SimHostStep(.button(page: 0x0C, usage: 0xEA, down: false), pause: 0.05),
            ])
        for name in ["lock", "side"] {
            #expect(
                steps(try SimHostPlan.route(for: TouchRequest(action: .button, button: name), state: open))
                    == [
                        SimHostStep(.button(page: 0x0C, usage: 0x30, down: true)),
                        SimHostStep(.button(page: 0x0C, usage: 0x30, down: false), pause: 0.05),
                    ])
        }
    }

    @Test func theButtonsThatWereNotProvenStayWithTheCompanion() throws {
        for name in ["home", "switcher", "appswitcher", "siri", "playPause"] {
            #expect(try SimHostPlan.route(for: TouchRequest(action: .button, button: name), state: open) == .companion)
        }
        #expect(throws: TouchError.self) {
            try SimHostPlan.route(for: TouchRequest(action: .button, button: "power"), state: open)
        }
    }

    @Test func aFoldIsClampedToTheHingeAndTakesItsOwnTime() throws {
        #expect(try SimHostPlan.fold(degrees: 130) == .fold(degrees: 130, milliseconds: 180))
        #expect(try SimHostPlan.fold(degrees: 200) == .fold(degrees: 180, milliseconds: 180))
        #expect(try SimHostPlan.fold(degrees: -4) == .fold(degrees: 0, milliseconds: 180))
        #expect(throws: TouchError.self) { try SimHostPlan.fold(degrees: .nan) }
    }

    @Test func theOrientationNamesAreSimHostsRawValues() throws {
        #expect(try SimHostPlan.orientation("portrait") == .orientation(.portrait))
        #expect(try SimHostPlan.orientation("portraitUpsideDown") == .orientation(.upsideDown))
        #expect(try SimHostPlan.orientation("upsideDown") == .orientation(.upsideDown))
        #expect(try SimHostPlan.orientation("landscapeLeft") == .orientation(.landscapeLeft))
        #expect(try SimHostPlan.orientation("landscapeRight") == .orientation(.landscapeRight))
        #expect(throws: TouchError.self) { try SimHostPlan.orientation("sideways") }
    }

    @Test func aPositionOutsideThePictureIsRefused() {
        #expect(throws: TouchError.self) { try SimHostPlan.route(for: .tap(x: 1.2, y: 0.5), state: open) }
        #expect(throws: TouchError.self) { try SimHostPlan.route(for: .tap(x: -0.1, y: 0.5), state: open) }
        #expect(throws: TouchError.self) { try SimHostPlan.route(for: TouchRequest(action: .tap, x: 0.5), state: open) }
        #expect(throws: TouchError.self) { try SimHostPlan.route(for: .tap(x: .nan, y: 0.5), state: open) }
        #expect(throws: TouchError.self) {
            try SimHostPlan.route(for: .swipe(x: 0, y: 0, toX: 2, toY: 1), state: open)
        }
    }

    @Test func thePanelComesFromTheLitScreenThenTheHinge() {
        #expect(SimHostState(hinge: 180, lit: .duoCover).screenForTouch() == .duoCover)
        #expect(SimHostState(hinge: 180).screenForTouch() == .duoInner)
        #expect(SimHostState(hinge: 90).screenForTouch() == .duoInner)
        #expect(SimHostState(hinge: 89).screenForTouch() == .duoCover)
        #expect(SimHostState(hinge: 0).screenForTouch() == .duoCover)
        #expect(SimHostState().screenForTouch() == .main)
    }
}

@Suite struct SimHostToolTests {
    private func directory() throws -> String {
        let path = NSTemporaryDirectory() + "simhost-tool-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    @Test func theToolIsFoundInTheEnvironmentOrWherePreviewdPutIt() throws {
        let home = try directory()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let tool = SimHostTool(home: home)
        #expect(tool.installDirectory.hasSuffix("tools/simhost-\(SimHostRelease.revision)"))
        #expect(tool.locate(environment: [:]) == nil)
        try FileManager.default.createDirectory(atPath: tool.installDirectory, withIntermediateDirectories: true)
        let binary = tool.installDirectory + "/simhost"
        try "#!/bin/sh\n".write(toFile: binary, atomically: true, encoding: .utf8)
        chmod(binary, 0o755)
        #expect(tool.locate(environment: [:]) == binary)
        #expect(tool.locate(environment: ["PREVIEWD_SIMHOST": binary]) == binary)
        #expect(tool.locate(environment: ["PREVIEWD_SIMHOST": "/nowhere/simhost"]) == binary)
    }

    @Test func theDoctorOffersTheHostAsAnOptionalFix() async throws {
        let home = try directory()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let doctor = Doctor(
            simulator: Simctl(set: home + "/set"), tool: SimVideoTool(home: home), home: home,
            simHost: SimHostTool(home: home))
        let check = await doctor.instantTouch(SimHostTool(home: home))
        #expect(check.id == "simHost")
        #expect(check.state == .fixable)
        #expect(check.fix == "installSimHost")
        #expect(check.optional == true)
    }
}
