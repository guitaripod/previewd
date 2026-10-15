import Foundation
import PreviewWire

/// How long the recorder waits for the screen to answer a change before it keeps what it has,
/// how long the screen must then hold still, and the longest it will keep waiting for that. A
/// relaunched app draws a blank launch screen before its own, so the first picture after a change
/// is rarely the one worth keeping: a quarter second was measured to catch the blank one.
public struct HistoryPolicy: Sendable {
    public var maximumWait: Duration
    public var settle: Duration
    public var maximumSettle: Duration
    public var poll: Duration

    public init(
        maximumWait: Duration = .milliseconds(1500), settle: Duration = .milliseconds(700),
        maximumSettle: Duration = .seconds(4), poll: Duration = .milliseconds(40)
    ) {
        self.maximumWait = maximumWait
        self.settle = settle
        self.maximumSettle = maximumSettle
        self.poll = poll
    }
}

/// Keeps a picture each time a change has landed: when the app first shows, and when a build
/// finishes. The event says the change is done, not that it is drawn, so the recorder waits for
/// the screen to move past the picture it saw at the event, then a moment more for it to settle.
public struct HistoryRecorder: Sendable {
    public typealias Latest = @Sendable () async -> PreviewFrame?
    public typealias Pause = @Sendable (Duration) async -> Void

    public let latest: Latest
    public let history: SessionHistory
    public let policy: HistoryPolicy
    public let pause: Pause

    public init(
        history: SessionHistory, policy: HistoryPolicy = HistoryPolicy(), latest: @escaping Latest,
        pause: @escaping Pause = { try? await Task.sleep(for: $0) }
    ) {
        self.history = history
        self.policy = policy
        self.latest = latest
        self.pause = pause
    }

    /// Reads events until the stream ends. The first build's `build.done` follows the first
    /// `state live` within a breath and describes the same picture, so it is not kept twice.
    public func run(events: AsyncStream<SessionEvent>) async {
        var keptFirst = false
        for await event in events {
            guard let title = Self.reason(for: event, keptFirst: keptFirst) else { continue }
            if event.kind == "state" { keptFirst = true }
            await keep(after: event, title: title)
        }
    }

    static func reason(for event: SessionEvent, keptFirst: Bool) -> String? {
        switch event.kind {
        case "state":
            guard event.state == .live, !keptFirst else { return nil }
            return event.message ?? "App opened"
        case "build.done":
            if keptFirst, event.build?.path == .first, event.build?.trigger == "first" { return nil }
            return event.message ?? "Build finished"
        default:
            return nil
        }
    }

    private func keep(after event: SessionEvent, title: String) async {
        let seen = await latest()?.sequence ?? 0
        let clock = ContinuousClock()
        let began = clock.now
        while clock.now - began < policy.maximumWait {
            if let current = await latest(), current.sequence > seen { break }
            await pause(policy.poll)
        }
        await ScreenStillness.wait(
            quiet: policy.settle, maximum: policy.maximumSettle, poll: policy.poll,
            sequence: { await latest()?.sequence }, pause: pause)
        guard let frame = await latest() else { return }
        await history.add(
            title: title, path: event.build?.path, trigger: event.build?.trigger ?? "start", jpeg: frame.jpeg,
            at: event.at)
    }
}
