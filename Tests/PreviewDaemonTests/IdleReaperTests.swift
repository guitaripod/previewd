import Foundation
import Testing

@testable import PreviewDaemon
import PreviewWire

/// A simulator that exists only in memory, recording what a session asked of it.
final class RecordingSimulator: SimulatorControl, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = []

    var recorded: [String] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func count(_ prefix: String) -> Int { recorded.filter { $0.hasPrefix(prefix) }.count }

    private func note(_ call: String) {
        lock.lock()
        calls.append(call)
        lock.unlock()
    }

    func runtimes() async throws -> [SimRuntime] { [] }
    func devices() async throws -> [(runtime: String, device: SimDevice)] { [] }

    func create(name: String, deviceType: String, runtime: String) async throws -> String {
        note("create \(name)")
        return "UDID-\(name)"
    }

    func boot(_ udid: String) async throws { note("boot \(udid)") }
    func shutdown(_ udid: String) async throws { note("shutdown \(udid)") }
    func delete(_ udid: String) async throws { note("delete \(udid)") }
    func install(_ udid: String, app: String) async throws { note("install \(udid)") }

    func launch(_ udid: String, bundleID: String, arguments: [String], environment: [String: String]) async throws
        -> Int32
    {
        note("launch \(udid)")
        return 1
    }

    func terminate(_ udid: String, bundleID: String) async throws { note("terminate \(udid)") }
    func setAppearance(_ udid: String, _ appearance: String) async throws {}
    func setContentSize(_ udid: String, _ size: String) async throws {}
    func openURL(_ udid: String, _ url: String) async throws {}
}

@Suite("Idle accounting")
struct FrameHubIdleTests {
    private let origin = Date(timeIntervalSince1970: 1_000_000)

    @Test func hubThatNeverHadAWatcherIsIdleSinceItsCreation() async {
        let hub = FrameHub(created: origin)
        #expect(await hub.idleSeconds(now: origin) == 0)
        #expect(await hub.idleSeconds(now: origin.addingTimeInterval(125)) == 125)
    }

    @Test func idleIsZeroWhileAnyoneWatchesNoMatterHowLate() async {
        let hub = FrameHub(created: origin)
        _ = await hub.subscribe(now: origin.addingTimeInterval(10))
        #expect(await hub.idleSeconds(now: origin.addingTimeInterval(5000)) == 0)
    }

    @Test func idleCountsFromTheLastWatcherLeaving() async {
        let hub = FrameHub(created: origin)
        let first = await hub.subscribe(now: origin.addingTimeInterval(10))
        let second = await hub.subscribe(now: origin.addingTimeInterval(20))
        await hub.unsubscribe(first.id, now: origin.addingTimeInterval(100))
        #expect(await hub.idleSeconds(now: origin.addingTimeInterval(500)) == 0)
        await hub.unsubscribe(second.id, now: origin.addingTimeInterval(200))
        #expect(await hub.idleSeconds(now: origin.addingTimeInterval(260)) == 60)
        #expect(await hub.lastWatched == origin.addingTimeInterval(200))
    }

    @Test func leavingTwiceOrNeverHavingJoinedChangesNothing() async {
        let hub = FrameHub(created: origin)
        let watcher = await hub.subscribe(now: origin.addingTimeInterval(10))
        await hub.unsubscribe(watcher.id, now: origin.addingTimeInterval(20))
        await hub.unsubscribe(watcher.id, now: origin.addingTimeInterval(900))
        await hub.unsubscribe(UUID(), now: origin.addingTimeInterval(900))
        #expect(await hub.idleSeconds(now: origin.addingTimeInterval(30)) == 10)
    }

    @Test func aClockBehindTheLastDepartureIsNotNegative() async {
        let hub = FrameHub(created: origin)
        #expect(await hub.idleSeconds(now: origin.addingTimeInterval(-50)) == 0)
    }
}

@Suite("Idle reaper")
struct IdleReaperTests {
    private func makeRegistry() throws -> (SessionRegistry, RecordingSimulator, String) {
        let home = NSTemporaryDirectory() + "previewd-reaper-\(UUID().uuidString)"
        let simulator = RecordingSimulator()
        let context = SessionContext(
            simulator: simulator, builder: XcodeBuilder(cache: home + "/derived"),
            tool: SimVideoTool(home: home), deviceSet: home + "/devices")
        return (SessionRegistry(context: context), simulator, home)
    }

    private func request(_ home: String) -> SessionRequest {
        SessionRequest(project: ProjectRef(path: home + "/no-such-app"), deviceType: "iPhone")
    }

    @Test func aSessionNobodyWatchesIsToldWhyAndStopped() async throws {
        let (registry, simulator, home) = try makeRegistry()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let session = await registry.create(request(home))
        let id = session.id

        let ended = await registry.reapIdle(olderThan: 60, now: Date().addingTimeInterval(120))

        #expect(ended == [id])
        #expect(await registry.session(id) == nil)
        #expect(await registry.list().isEmpty)
        let story = await session.eventsSince(0).replay
        let told = try #require(story.first { $0.kind == "session.idle" })
        #expect(told.message == "Nobody was watching, so it was stopped")
        #expect(simulator.count("create") == simulator.count("delete"))
    }

    @Test func aSessionSomeoneIsWatchingSurvivesAnyWait() async throws {
        let (registry, _, home) = try makeRegistry()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let session = await registry.create(request(home))
        let watcher = await session.hub.subscribe()

        let ended = await registry.reapIdle(olderThan: 60, now: Date().addingTimeInterval(86_400))

        #expect(ended.isEmpty)
        #expect(await registry.session(session.id) != nil)
        await session.hub.unsubscribe(watcher.id)
        await registry.shutdown()
    }

    @Test func aSessionIdleForLessThanTheLimitIsLeftAlone() async throws {
        let (registry, _, home) = try makeRegistry()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let session = await registry.create(request(home))

        let ended = await registry.reapIdle(olderThan: 1200, now: Date().addingTimeInterval(30))

        #expect(ended.isEmpty)
        #expect(await registry.session(session.id) != nil)
        await registry.shutdown()
    }

    @Test func onlyTheIdleOnesAreReaped() async throws {
        let (registry, _, home) = try makeRegistry()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let watched = await registry.create(request(home))
        let abandoned = await registry.create(request(home))
        let watcher = await watched.hub.subscribe()

        let ended = await registry.reapIdle(olderThan: 60, now: Date().addingTimeInterval(300))

        #expect(ended == [abandoned.id])
        #expect(await registry.session(watched.id) != nil)
        #expect(await registry.session(abandoned.id) == nil)
        await watched.hub.unsubscribe(watcher.id)
        await registry.shutdown()
    }
}
