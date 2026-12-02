import Foundation
import PreviewWire
import Testing

@testable import PreviewDaemon

@Suite struct TouchWireTests {
    private func bytes(_ event: HIDEvent) -> [UInt8] { [UInt8](event.encoded) }

    @Test func aTouchDownIsTheProtoTheCompanionReads() {
        let one: [UInt8] = [0, 0, 0, 0, 0, 0, 0xF0, 0x3F]
        let two: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0x40]
        let point: [UInt8] = [0x09] + one + [0x11] + two
        let touch: [UInt8] = [0x0A, UInt8(point.count)] + point
        let action: [UInt8] = [0x0A, UInt8(touch.count)] + touch
        let press: [UInt8] = [0x0A, UInt8(action.count)] + action
        let event: [UInt8] = [0x0A, UInt8(press.count)] + press
        #expect(bytes(.touch(x: 1, y: 2, direction: .down)) == event)
        let up = bytes(.touch(x: 1, y: 2, direction: .up))
        #expect(up.suffix(2) == [0x10, 0x01])
        #expect(up[1] == event[1] + 2)
    }

    @Test func aButtonAndAKeyAreNestedTheSameWay() {
        #expect(bytes(.button(.home, .down)) == [0x0A, 0x06, 0x0A, 0x04, 0x12, 0x02, 0x08, 0x01])
        #expect(bytes(.key(4, .up)) == [0x0A, 0x08, 0x0A, 0x04, 0x1A, 0x02, 0x08, 0x04, 0x10, 0x01])
    }

    @Test func aDelayIsItsOwnMessage() {
        let fields = ProtoReader.fields(of: HIDEvent.delay(0.25).encoded)
        #expect(fields.map(\.number) == [3])
        #expect(ProtoReader.fields(of: fields[0].bytes ?? Data()).first?.double == 0.25)
    }

    @Test func messagesAreWrappedInGRPCsEnvelope() {
        let body = HIDEvent.body([.delay(1), .delay(2)])
        let first = HIDEvent.delay(1).encoded
        #expect(Array(body.prefix(5)) == [0, 0, 0, 0, UInt8(first.count)])
        #expect(body.count == 2 * (5 + first.count))
        #expect(ProtoReader.firstMessage(ofGRPC: body) == first)
        #expect(ProtoReader.firstMessage(ofGRPC: Data([0, 0, 0])) == nil)
    }

    @Test func varintsAboveOneByteSurvive() {
        var writer = ProtoWriter()
        writer.varint(field: 1, 300)
        #expect([UInt8](writer.data) == [0x08, 0xAC, 0x02])
        #expect(ProtoReader.fields(of: writer.data).first?.varint == 300)
    }

    @Test func theVerdictIsReadFromTheTrailers() {
        let ok = "HTTP/2 200 \r\ncontent-type: application/grpc\r\n\r\ngrpc-status: 0\r\n"
        #expect(GRPCOutcome.parse(headers: ok) == GRPCOutcome(status: 0, message: ""))
        let refused = "HTTP/2 200 \r\n\r\ngrpc-status: 13\r\ngrpc-message: no%20such%20device\r\n"
        #expect(GRPCOutcome.parse(headers: refused) == GRPCOutcome(status: 13, message: "no such device"))
        #expect(GRPCOutcome.parse(headers: "HTTP/2 200 \r\n\r\n") == nil)
    }

    @Test func aDescriptionYieldsTheScreenInPoints() {
        var dimensions = ProtoWriter()
        dimensions.varint(field: 1, 1206)
        dimensions.varint(field: 2, 2622)
        dimensions.double(field: 3, 3)
        dimensions.varint(field: 4, 402)
        dimensions.varint(field: 5, 874)
        var description = ProtoWriter()
        description.message(field: 3) { $0 = dimensions }
        var response = ProtoWriter()
        response.message(field: 1) { $0 = description }
        let body = GRPCFrame.wrap(response.data)
        #expect(Companion.geometry(fromDescription: body) == ScreenGeometry(width: 402, height: 874))
    }

    @Test func pixelsAndDensityStandInWhenPointsAreNotGiven() {
        var dimensions = ProtoWriter()
        dimensions.varint(field: 1, 2064)
        dimensions.varint(field: 2, 2752)
        dimensions.double(field: 3, 2)
        var description = ProtoWriter()
        description.message(field: 3) { $0 = dimensions }
        var response = ProtoWriter()
        response.message(field: 1) { $0 = description }
        #expect(Companion.geometry(fromDescription: GRPCFrame.wrap(response.data)) == ScreenGeometry(width: 1032, height: 1376))
        #expect(Companion.geometry(fromDescription: Data()) == nil)
    }
}

@Suite struct TouchPlanTests {
    private let phone = ScreenGeometry(width: 402, height: 874)

    @Test func aTapPutsAFingerDownHoldsAndLiftsItAtTheSamePoint() throws {
        let events = try TouchPlan.events(for: .tap(x: 0.5, y: 0.25), screen: phone)
        #expect(events == [
            .touch(x: 201, y: 218.5, direction: .down), .delay(TouchPlan.tapHold), .touch(x: 201, y: 218.5, direction: .up),
        ])
    }

    @Test func theFarEdgeIsHeldInsideTheScreen() throws {
        let events = try TouchPlan.events(for: .tap(x: 1, y: 1), screen: phone)
        #expect(events.first == .touch(x: 401.5, y: 873.5, direction: .down))
    }

    @Test func aPositionOutsideThePictureIsRefused() {
        #expect(throws: TouchError.self) { try TouchPlan.events(for: .tap(x: 1.2, y: 0.5), screen: phone) }
        #expect(throws: TouchError.self) { try TouchPlan.events(for: .tap(x: -0.1, y: 0.5), screen: phone) }
        #expect(throws: TouchError.self) { try TouchPlan.events(for: TouchRequest(action: .tap, x: 0.5), screen: phone) }
        #expect(throws: TouchError.self) { try TouchPlan.events(for: .tap(x: .nan, y: 0.5), screen: phone) }
    }

    @Test func aSwipeIsAFingerMovedInStepsOverTheTimeAsked() throws {
        let events = try TouchPlan.events(for: .swipe(x: 0.5, y: 0.8, toX: 0.5, toY: 0.2, seconds: 0.4), screen: phone)
        guard case .touch(let startX, let startY, .down) = events.first,
            case .touch(let endX, let endY, .up) = events.last
        else {
            Issue.record("a swipe starts with a finger down and ends with it up")
            return
        }
        #expect(startX == 201 && endX == 201)
        #expect(abs(startY - 0.8 * 874) < 0.001 && abs(endY - 0.2 * 874) < 0.001)
        let pauses = events.compactMap { event -> Double? in
            if case .delay(let seconds) = event { return seconds }
            return nil
        }
        #expect(pauses.count == 25)
        #expect(abs(pauses.reduce(0, +) - 0.4) < 0.0001)
        let positions = events.compactMap { event -> Double? in
            if case .touch(_, let y, _) = event { return y }
            return nil
        }
        #expect(zip(positions, positions.dropFirst()).allSatisfy { $0 >= $1 - 1e-9 })
        #expect(positions.count == 27)
    }

    @Test func aVeryShortOrLongSwipeKeepsASaneNumberOfSteps() throws {
        let quick = try TouchPlan.events(for: .swipe(x: 0, y: 0, toX: 1, toY: 1, seconds: 0.01), screen: phone)
        #expect(quick.count == 1 + 3 * 2 + 1)
        let slow = try TouchPlan.events(for: .swipe(x: 0, y: 0, toX: 1, toY: 1, seconds: 5), screen: phone)
        #expect(slow.count == 1 + TouchPlan.maxSteps * 2 + 1)
    }

    @Test func aSwipeNeedsAPositiveDurationWithinTheLimit() {
        #expect(throws: TouchError.self) {
            try TouchPlan.events(for: .swipe(x: 0, y: 0, toX: 1, toY: 1, seconds: 0), screen: phone)
        }
        #expect(throws: TouchError.self) {
            try TouchPlan.events(for: .swipe(x: 0, y: 0, toX: 1, toY: 1, seconds: 60), screen: phone)
        }
    }

    @Test func textIsTypedWithShiftWhereTheCharacterNeedsIt() throws {
        let events = try TouchPlan.events(for: .text("Hi!"), screen: phone)
        #expect(events == [
            .key(225, .down), .key(11, .down), .key(11, .up), .key(225, .up),
            .key(12, .down), .key(12, .up),
            .key(225, .down), .key(30, .down), .key(30, .up), .key(225, .up),
        ])
    }

    @Test func theUSKeyboardIsMappedByUsageNumber() {
        #expect(HIDKeyboard.stroke(for: "a") == .init(code: 4, shifted: false))
        #expect(HIDKeyboard.stroke(for: "z") == .init(code: 29, shifted: false))
        #expect(HIDKeyboard.stroke(for: "1") == .init(code: 30, shifted: false))
        #expect(HIDKeyboard.stroke(for: "0") == .init(code: 39, shifted: false))
        #expect(HIDKeyboard.stroke(for: " ") == .init(code: 44, shifted: false))
        #expect(HIDKeyboard.stroke(for: "@") == .init(code: 31, shifted: true))
        #expect(HIDKeyboard.stroke(for: ".") == .init(code: 55, shifted: false))
        #expect(HIDKeyboard.stroke(for: "?") == .init(code: 56, shifted: true))
        #expect(HIDKeyboard.stroke(for: "\n") == .init(code: 40, shifted: false))
        #expect(HIDKeyboard.stroke(for: "é") == nil)
        #expect(HIDKeyboard.stroke(for: "😀") == nil)
    }

    @Test func everyAsciiPrintableCharacterHasAKey() {
        for value in 0x20...0x7E {
            let character = Character(UnicodeScalar(UInt8(value)))
            #expect(HIDKeyboard.stroke(for: character) != nil, "\(character)")
        }
    }

    @Test func textThatCannotBeTypedIsRefusedWholeNotHalfTyped() {
        #expect(throws: TouchError.self) { try TouchPlan.events(for: .text("ok é"), screen: phone) }
        #expect(throws: TouchError.self) { try TouchPlan.events(for: .text(""), screen: phone) }
        #expect(throws: TouchError.self) {
            try TouchPlan.events(for: .text(String(repeating: "a", count: TouchPlan.longestText + 1)), screen: phone)
        }
    }

    @Test func namedKeysAndTheHomeButtonAreAPressAndARelease() throws {
        #expect(try TouchPlan.events(for: .key("Return"), screen: phone) == [.key(40, .down), .key(40, .up)])
        #expect(try TouchPlan.events(for: .button("home"), screen: phone) == [.button(.home, .down), .button(.home, .up)])
        #expect(throws: TouchError.self) { try TouchPlan.events(for: .key("f13"), screen: phone) }
        #expect(throws: TouchError.self) { try TouchPlan.events(for: .button("power"), screen: phone) }
    }

    @Test func theSwitcherIsTheDoublePressAHandMakes() throws {
        #expect(
            try TouchPlan.events(for: .button("switcher"), screen: phone) == [
                .button(.home, .down), .delay(0.05), .button(.home, .up), .delay(0.15),
                .button(.home, .down), .delay(0.05), .button(.home, .up),
            ])
    }

    @Test func lockSideAndSiriAreHardwareButtons() throws {
        #expect(try TouchPlan.events(for: .button("lock"), screen: phone) == [.button(.lock, .down), .delay(0.05), .button(.lock, .up)])
        #expect(try TouchPlan.events(for: .button("side"), screen: phone) == [.button(.side, .down), .delay(0.05), .button(.side, .up)])
        #expect(try TouchPlan.events(for: .button("siri"), screen: phone) == [.button(.siri, .down), .delay(0.05), .button(.siri, .up)])
    }

    @Test func eachFailureHasItsOwnStatus() {
        #expect(TouchRoutes.status(for: .notLive) == .conflict)
        #expect(TouchRoutes.status(for: .unavailable("")) == .notImplemented)
        #expect(TouchRoutes.status(for: .invalid("")) == .badRequest)
        #expect(TouchRoutes.status(for: .failed("")) == .badGateway)
    }
}

@Suite struct TapTargetTests {
    private let hello = Data(#"{"window":{"width":400,"height":800}}"#.utf8)

    private func tree(_ children: String) -> Data {
        Data(#"{"root":{"class":"UIWindow","frame":[0,0,400,800],"children":[\#(children)]}}"#.utf8)
    }

    @Test func anExactMatchBeatsAPartialOne() {
        let data = tree(
            #"{"class":"UILabel","frame":[0,0,100,20],"text":"Save the date"},{"class":"UIButton","frame":[100,700,200,50],"text":"Save"}"#
        )
        let found = TapTarget.find("save", tree: data, hello: hello)
        #expect(found?.x == 0.5)
        #expect(found?.y == 725.0 / 800)
    }

    @Test func aPlaceholderAnAccessibilityLabelAndAnIdentifierAreAllNames() {
        let data = tree(
            #"{"class":"UITextField","frame":[0,100,400,40],"placeholder":"Add a note…"},{"class":"UIButton","frame":[0,200,40,40],"accessibility":{"label":"Settings","identifier":"gear"}}"#
        )
        #expect(TapTarget.find("add a note", tree: data, hello: hello)?.y == 120.0 / 800)
        #expect(TapTarget.find("settings", tree: data, hello: hello)?.x == 20.0 / 400)
        #expect(TapTarget.find("gear", tree: data, hello: hello)?.y == 220.0 / 800)
    }

    @Test func hiddenInvisibleAndOffScreenViewsAreNotFound() {
        let data = tree(
            #"{"class":"A","frame":[0,0,50,50],"hidden":true,"text":"Go"},{"class":"B","frame":[0,0,50,50],"alpha":0,"text":"Go"},{"class":"C","frame":[500,0,50,50],"text":"Go"}"#
        )
        #expect(TapTarget.find("go", tree: data, hello: hello) == nil)
    }

    @Test func aMatchInsideAHiddenParentIsHiddenToo() {
        let data = tree(#"{"class":"A","frame":[0,0,50,50],"hidden":true,"children":[{"class":"B","frame":[0,0,50,50],"text":"Go"}]}"#)
        #expect(TapTarget.find("go", tree: data, hello: hello) == nil)
    }

    @Test func aTreeOrHelloThatCannotBeReadFindsNothing() {
        #expect(TapTarget.find("go", tree: Data("nope".utf8), hello: hello) == nil)
        #expect(TapTarget.find("go", tree: tree(""), hello: Data("{}".utf8)) == nil)
    }
}

@Suite struct CompanionLedgerTests {
    private func directory() throws -> String {
        let path = NSTemporaryDirectory() + "companions-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path + "/companions", withIntermediateDirectories: true)
        return path
    }

    private func stand(in home: String, name: String, session: String) throws -> Process {
        let script = home + "/\(name)"
        try "#!/bin/sh\ntrap 'exit 0' TERM\nwhile :; do sleep 1; done\n".write(toFile: script, atomically: true, encoding: .utf8)
        chmod(script, 0o755)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: script)
        process.arguments = ["--grpc-domain-sock", CompanionLedger(home: home).socket(for: session)]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    @Test func aCompanionTheLedgerNamesIsEndedAndItsFilesAreRemoved() async throws {
        let home = try directory()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let ledger = CompanionLedger(home: home)
        let process = try stand(in: home, name: "idb_companion", session: "abc123")
        defer { if process.isRunning { process.terminate() } }
        ledger.record(session: "abc123", pid: process.processIdentifier)
        try "x".write(toFile: ledger.socket(for: "abc123"), atomically: true, encoding: .utf8)
        let ended = await ledger.clearOrphans()
        #expect(ended == 1)
        process.waitUntilExit()
        #expect(!process.isRunning)
        #expect(!FileManager.default.fileExists(atPath: ledger.pidFile(for: "abc123")))
        #expect(!FileManager.default.fileExists(atPath: ledger.socket(for: "abc123")))
    }

    @Test func aRecycledPidThatIsNotACompanionIsLeftAlone() async throws {
        let home = try directory()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let ledger = CompanionLedger(home: home)
        let bystander = try stand(in: home, name: "something_else", session: "zzz999")
        defer { if bystander.isRunning { bystander.terminate() } }
        ledger.record(session: "zzz999", pid: bystander.processIdentifier)
        let ended = await ledger.clearOrphans()
        #expect(ended == 0)
        #expect(bystander.isRunning)
        #expect(!FileManager.default.fileExists(atPath: ledger.pidFile(for: "zzz999")))
    }

    @Test func aMissingLedgerDirectoryIsNothingToClear() async {
        let ledger = CompanionLedger(home: NSTemporaryDirectory() + "nowhere-\(UUID().uuidString)")
        #expect(await ledger.clearOrphans() == 0)
    }

    @Test func theCompanionIsFoundBesideTheStreamer() throws {
        let home = try directory()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let tool = SimVideoTool(home: home)
        try FileManager.default.createDirectory(atPath: tool.installDirectory, withIntermediateDirectories: true)
        let video = tool.installDirectory + "/sim-video"
        try "#!/bin/sh\n".write(toFile: video, atomically: true, encoding: .utf8)
        chmod(video, 0o755)
        let companion = CompanionTool(video: tool)
        #expect(companion.locate(environment: [:]) == nil)
        let binary = tool.installDirectory + "/idb_companion"
        try "#!/bin/sh\n".write(toFile: binary, atomically: true, encoding: .utf8)
        chmod(binary, 0o755)
        #expect(companion.locate(environment: [:]) == binary)
        #expect(companion.locate(environment: ["PREVIEWD_IDB_COMPANION": binary]) == binary)
    }
}
