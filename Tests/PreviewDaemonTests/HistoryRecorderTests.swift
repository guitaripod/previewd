import Foundation
import Testing

@testable import PreviewDaemon
import PreviewWire

private actor Screen {
    private(set) var frame: PreviewFrame?
    private var sequence = 0

    func show(_ byte: UInt8) {
        sequence += 1
        frame = PreviewFrame(sequence: sequence, microseconds: 0, jpeg: Data([byte]))
    }

    func latest() -> PreviewFrame? { frame }
}

@Suite("History recorder")
struct HistoryRecorderTests {
    private let policy = HistoryPolicy(maximumWait: .milliseconds(150), settle: .milliseconds(20), maximumSettle: .milliseconds(400), poll: .milliseconds(2))

    private func event(
        _ kind: String, message: String? = nil, state: SessionState? = nil, build: BuildReport? = nil, seq: Int = 1
    ) -> SessionEvent {
        SessionEvent(seq: seq, at: Date(timeIntervalSince1970: Double(1000 + seq)), kind: kind, message: message, state: state, build: build)
    }

    private func report(_ path: ReloadPath, _ trigger: String, ok: Bool = true) -> BuildReport {
        BuildReport(ok: ok, path: path, trigger: trigger, seconds: 1, finishedAt: Date(), issues: [])
    }

    private func record(
        _ events: [SessionEvent], screen: Screen, history: SessionHistory, during: (@Sendable () async -> Void)? = nil
    ) async {
        let recorder = HistoryRecorder(history: history, policy: policy) { await screen.latest() }
        let (stream, continuation) = AsyncStream<SessionEvent>.makeStream()
        let runner = Task { await recorder.run(events: stream) }
        for event in events { continuation.yield(event) }
        if let during { await during() }
        continuation.finish()
        await runner.value
    }

    @Test func firstLiveStateKeepsTheFrameThatArrivesAfterIt() async {
        let screen = Screen()
        await screen.show(1)
        let history = SessionHistory()
        await record([event("state", state: .live)], screen: screen, history: history) {
            try? await Task.sleep(for: .milliseconds(30))
            await screen.show(2)
        }
        let shots = await history.infos()
        #expect(shots.count == 1)
        #expect(shots[0].title == "App opened")
        #expect(await history.shot(1)?.jpeg == Data([2]))
    }

    @Test func theShotWaitsForTheScreenToStopMovingAfterTheFirstNewPicture() async {
        let screen = Screen()
        await screen.show(1)
        let history = SessionHistory()
        await record([event("build.done", message: "Shown", build: report(.rebuilt, "edit"))], screen: screen, history: history) {
            try? await Task.sleep(for: .milliseconds(20))
            await screen.show(2)
            try? await Task.sleep(for: .milliseconds(8))
            await screen.show(3)
            try? await Task.sleep(for: .milliseconds(8))
            await screen.show(4)
        }
        #expect(await history.shot(1)?.jpeg == Data([4]))
    }

    @Test func aScreenThatNeverStopsMovingIsKeptAfterTheCap() async {
        let screen = Screen()
        await screen.show(1)
        let history = SessionHistory()
        let began = ContinuousClock.now
        let animator = Task {
            for byte in 2..<250 {
                await screen.show(UInt8(byte))
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        await record([event("build.done", message: "Shown", build: report(.rebuilt, "edit"))], screen: screen, history: history)
        animator.cancel()
        let took = ContinuousClock.now - began
        #expect(took >= .milliseconds(390))
        #expect(took < .milliseconds(1200))
        #expect(await history.infos().count == 1)
    }

    @Test func theFirstBuildDoneAfterTheFirstLiveStateIsNotKeptTwice() async {
        let screen = Screen()
        await screen.show(1)
        let history = SessionHistory()
        let events = [
            event("state", state: .live, seq: 1),
            event("build.done", message: "Shown in 3.0 s", build: report(.first, "first"), seq: 2),
        ]
        await record(events, screen: screen, history: history)
        #expect(await history.infos().count == 1)
    }

    @Test func everyLaterBuildDoneIsKeptWithItsPathTriggerAndWords() async {
        let screen = Screen()
        await screen.show(1)
        let history = SessionHistory()
        let events = [
            event("state", state: .live, seq: 1),
            event("build.done", message: "Shown in 3.0 s", build: report(.first, "first"), seq: 2),
            event("build.start", message: "edit", seq: 3),
            event("build.done", message: "Shown in 1.8 s", build: report(.rebuilt, "edit"), seq: 4),
            event("build.done", message: "Shown in 0.4 s", build: report(.injected, "edit"), seq: 5),
        ]
        await record(events, screen: screen, history: history)
        let shots = await history.infos()
        #expect(shots.map(\.title) == ["App opened", "Shown in 1.8 s", "Shown in 0.4 s"])
        #expect(shots.map(\.path) == [nil, .rebuilt, .injected])
        #expect(shots.map(\.trigger) == ["start", "edit", "edit"])
    }

    @Test func laterLiveStatesFromReinstallingAreIgnored() async {
        let screen = Screen()
        await screen.show(1)
        let history = SessionHistory()
        let events = [
            event("state", state: .live, seq: 1),
            event("state", message: "Installing", state: .live, seq: 2),
            event("state", state: .live, seq: 3),
        ]
        await record(events, screen: screen, history: history)
        #expect(await history.infos().count == 1)
    }

    @Test func eventsThatAreNotAChangeLandingKeepNothing() async {
        let screen = Screen()
        await screen.show(1)
        let history = SessionHistory()
        let events = [
            event("state", message: "Building your app", state: .building, seq: 1),
            event("build.failed", message: "oops", build: report(.rebuilt, "edit", ok: false), seq: 2),
            event("app.crashed", seq: 3),
            event("appearance", message: "dark", seq: 4),
        ]
        await record(events, screen: screen, history: history)
        #expect(await history.infos().isEmpty)
    }

    @Test func aScreenThatNeverMovesIsKeptAfterTheWait() async {
        let screen = Screen()
        await screen.show(7)
        let history = SessionHistory()
        let events = [event("build.done", message: "Shown in 1.0 s", build: report(.rebuilt, "edit"))]
        let began = ContinuousClock.now
        await record(events, screen: screen, history: history)
        #expect(ContinuousClock.now - began >= .milliseconds(140))
        #expect(await history.shot(1)?.jpeg == Data([7]))
    }

    @Test func nothingIsKeptWhenNoPictureHasEverBeenDrawn() async {
        let screen = Screen()
        let history = SessionHistory()
        await record([event("state", state: .live)], screen: screen, history: history)
        #expect(await history.infos().isEmpty)
    }

    @Test func aBuildDoneWithoutAnEarlierLiveStateIsKept() async {
        let screen = Screen()
        await screen.show(1)
        let history = SessionHistory()
        await record(
            [event("build.done", message: "Shown in 3.0 s", build: report(.first, "first"))], screen: screen, history: history)
        #expect(await history.infos().count == 1)
    }

    @Test func eventTimeStampsTheShot() async {
        let screen = Screen()
        await screen.show(1)
        let history = SessionHistory()
        await record([event("state", state: .live, seq: 5)], screen: screen, history: history)
        #expect(await history.infos().first?.at == Date(timeIntervalSince1970: 1005))
    }
}
