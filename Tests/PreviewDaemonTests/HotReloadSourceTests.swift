import Foundation
import PreviewWire
import Testing

@testable import PreviewDaemon

@Suite struct HotReloadSourceTests {
    @Test func theEmbeddedHookIsTheFileItWasGeneratedFrom() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = try String(contentsOf: root.appendingPathComponent("scripts/hotreload/refresh_hook.m"), encoding: .utf8)
        #expect(HotReloadSource.refreshHook + "\n" == file)
    }

    @Test func theToolsLiveUnderTheHomeAndAreNotThereUntilInstalled() {
        let home = NSTemporaryDirectory() + "tools-\(UUID().uuidString)"
        let tools = HotReloadTools(home: home)
        #expect(tools.installDirectory == home + "/tools/hotreload-\(HotReloadRelease.version)")
        #expect(!tools.isInstalled)
    }

    @Test func aHookBuiltFromOlderSourceCountsAsMissing() throws {
        let home = NSTemporaryDirectory() + "tools-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: home) }
        let tools = HotReloadTools(home: home)
        try FileManager.default.createDirectory(atPath: tools.installDirectory, withIntermediateDirectories: true)
        for path in [tools.clientLibrary, tools.hookLibrary] { try "x".write(toFile: path, atomically: true, encoding: .utf8) }
        try "old".write(toFile: tools.stamp, atomically: true, encoding: .utf8)
        #expect(!tools.isInstalled)
        try tools.hookStamp.write(toFile: tools.stamp, atomically: true, encoding: .utf8)
        #expect(tools.isInstalled)
    }

    @Test func theReleaseIsPinnedToAChecksum() {
        #expect(HotReloadRelease.sha256.count == 64)
        #expect(HotReloadRelease.url == "https://github.com/johnno1962/InjectionNext/releases/download/2.0.2RC3/InjectionNext.zip")
    }

    @Test func theDoctorOffersTheToolsAsAnOptionalFix() {
        let tools = HotReloadTools(home: NSTemporaryDirectory() + "none-\(UUID().uuidString)")
        let doctor = Doctor(simulator: Simctl(set: NSTemporaryDirectory() + "set"), tool: SimVideoTool(home: tools.home), home: tools.home, hotReload: tools)
        let check = doctor.instantUpdates(tools)
        #expect(check.id == "hotReload")
        #expect(check.title == "Instant updates")
        #expect(check.state == .fixable)
        #expect(check.fix == "installHotReload")
        #expect(check.optional == true)
    }

    @Test func theWireCarriesTheNewFieldsAndReadsOldOnesWithout() throws {
        let old = Data(#"{"encodings":["mjpeg"],"maximumFramesPerSecond":60,"touch":false}"#.utf8)
        let facts = try PreviewJSON.decoder.decode(StreamingFacts.self, from: old)
        #expect(facts.hotReload == false)
        let round = try PreviewJSON.decoder.decode(
            StreamingFacts.self,
            from: PreviewJSON.encoder.encode(StreamingFacts(encodings: [], maximumFramesPerSecond: 60, touch: false, tool: nil, hotReload: true)))
        #expect(round.hotReload)
        let plain = DoctorCheck(id: "a", title: "A", state: .ok)
        #expect(!String(decoding: try PreviewJSON.encoder.encode(plain), as: UTF8.self).contains("optional"))
        let legacy = try PreviewJSON.decoder.decode(DoctorCheck.self, from: Data(#"{"id":"a","title":"A","state":"ok"}"#.utf8))
        #expect(legacy.optional == nil)
    }
}
