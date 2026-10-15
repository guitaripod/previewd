import Foundation
import Testing

@testable import PreviewDaemon
import PreviewWire

private actor FakeTarget: VariantTarget {
    private(set) var settings: SessionSettings
    private(set) var calls: [String] = []
    private var sequence = 0
    private var frame: PreviewFrame?
    private let redraws: Bool
    private let lateFrames: Bool

    init(settings: SessionSettings = SessionSettings(), hasFrame: Bool = true, redraws: Bool = true, lateFrames: Bool = false) {
        self.settings = settings
        self.redraws = redraws
        self.lateFrames = lateFrames
        if hasFrame {
            sequence = 1
            frame = PreviewFrame(sequence: 1, microseconds: 0, jpeg: Data("shot-1".utf8))
        }
    }

    private func draw() {
        sequence += 1
        frame = PreviewFrame(sequence: sequence, microseconds: 0, jpeg: Data("shot-\(sequence)".utf8))
    }

    private func changed() {
        guard redraws else { return }
        if lateFrames {
            Task {
                try? await Task.sleep(for: .milliseconds(20))
                self.draw()
            }
        } else {
            draw()
        }
    }

    func currentSettings() -> SessionSettings { settings }

    func setAppearance(_ value: String) {
        calls.append("appearance \(value)")
        settings.appearance = value
        changed()
    }

    func setContentSize(_ value: String) {
        calls.append("size \(value)")
        settings.contentSize = value
        changed()
    }

    func relaunch(arguments: [String]) {
        calls.append("relaunch \(arguments.joined(separator: " "))")
        settings.launchArguments = arguments
        changed()
    }

    func latestFrame() -> PreviewFrame? { frame }

    func setLive(_ live: Bool) { settings.live = live }
}

private struct Collected: Sendable {
    var results: [VariantResult] = []
    var pictures: [Int: Data] = [:]
}

private actor Sink {
    private(set) var collected = Collected()

    func add(_ index: Int, _ result: VariantResult, _ jpeg: Data?) {
        collected.results.append(result)
        if let jpeg { collected.pictures[index] = jpeg }
    }
}

@Suite("Variant runner")
struct VariantRunnerTests {
    private let timing = VariantTiming(frameWait: .milliseconds(200), maximumSettle: .milliseconds(300), poll: .milliseconds(2))

    private func run(_ specs: [VariantSpec], target: FakeTarget) async -> Collected {
        let sink = Sink()
        await VariantRunner.run(specs: specs, settle: .milliseconds(1), target: target, timing: timing) { index, result, jpeg in
            await sink.add(index, result, jpeg)
        }
        return await sink.collected
    }

    private let dark = VariantSpec(label: "Dark", appearance: "dark")
    private let largest = VariantSpec(label: "Largest text", contentSize: "accessibility-extra-extra-extra-large")
    private let arabic = VariantSpec(label: "Arabic", arguments: ["-AppleLanguages", "(ar)", "-AppleLocale", "ar"])

    @Test func variantsRunInOrderEachFromTheBaselineAndTheSessionIsRestored() async {
        let target = FakeTarget(settings: SessionSettings(appearance: "light", contentSize: "large", launchArguments: ["--screen", "notes"]))
        let collected = await run([dark, largest, arabic], target: target)
        #expect(collected.results.map(\.label) == ["Dark", "Largest text", "Arabic"])
        #expect(collected.results.allSatisfy { $0.ok })
        let calls = await target.calls
        #expect(
            calls == [
                "appearance dark",
                "appearance light", "size accessibility-extra-extra-extra-large",
                "size large", "relaunch --screen notes -AppleLanguages (ar) -AppleLocale ar",
                "relaunch --screen notes",
            ])
        let settings = await target.settings
        #expect(settings.appearance == "light")
        #expect(settings.contentSize == "large")
        #expect(settings.launchArguments == ["--screen", "notes"])
    }

    @Test func eachPictureIsTheFrameThatFollowedItsOwnChange() async {
        let target = FakeTarget()
        let collected = await run([dark, largest], target: target)
        #expect(collected.pictures[0] == Data("shot-2".utf8))
        #expect(collected.pictures[1] == Data("shot-4".utf8))
        #expect(collected.results.map(\.bytes) == [6, 6])
    }

    @Test func aSessionWithNoRecordedSettingsIsRestoredToTheSimulatorDefaults() async {
        let target = FakeTarget()
        _ = await run([dark], target: target)
        let settings = await target.settings
        #expect(settings.appearance == "light")
        #expect(settings.contentSize == nil)
        #expect(settings.launchArguments.isEmpty)
    }

    @Test func aFrameThatArrivesLateIsWaitedFor() async {
        let target = FakeTarget(lateFrames: true)
        let collected = await run([dark], target: target)
        #expect(collected.pictures[0] == Data("shot-2".utf8))
    }

    @Test func aScreenThatNeverRedrawsIsCapturedAfterTheWaitInsteadOfHanging() async {
        let target = FakeTarget(redraws: false)
        let began = ContinuousClock.now
        let collected = await run([dark], target: target)
        #expect(ContinuousClock.now - began >= .milliseconds(190))
        #expect(collected.results[0].ok)
        #expect(collected.pictures[0] == Data("shot-1".utf8))
    }

    @Test func aVariantThatChangesNothingTakesNoWaitAndNoCalls() async {
        let target = FakeTarget(redraws: false)
        let began = ContinuousClock.now
        let collected = await run([VariantSpec(label: "Baseline")], target: target)
        #expect(ContinuousClock.now - began < .milliseconds(150))
        #expect(await target.calls.isEmpty)
        #expect(collected.results[0].ok)
    }

    @Test func aBadNameFailsThatVariantAloneAndTheRunContinues() async {
        let target = FakeTarget()
        let sepia = VariantSpec(label: "Sepia", appearance: "sepia")
        let huge = VariantSpec(label: "Huge", contentSize: "enormous")
        let collected = await run([sepia, dark, huge, largest], target: target)
        #expect(collected.results.map(\.ok) == [false, true, false, true])
        #expect(collected.results[0].error?.contains("sepia") == true)
        #expect(collected.results[2].error?.contains("enormous") == true)
        #expect(collected.pictures.keys.sorted() == [1, 3])
        #expect(await target.calls.filter { $0.contains("sepia") || $0.contains("enormous") }.isEmpty)
    }

    @Test func anAppThatIsNotRunningFailsTheVariant() async {
        let target = FakeTarget(settings: SessionSettings(live: false))
        let collected = await run([dark], target: target)
        #expect(collected.results[0].ok == false)
        #expect(collected.results[0].error == "The app is not running")
        #expect(await target.calls.isEmpty)
    }

    @Test func noPictureYetFailsTheVariantButStillRestores() async {
        let target = FakeTarget(hasFrame: false, redraws: false)
        let collected = await run([dark], target: target)
        #expect(collected.results[0].ok == false)
        #expect(await target.settings.appearance == "light")
    }
}

@Suite("Variant center")
struct VariantCenterTests {
    private let fast = VariantTiming(frameWait: .milliseconds(100), maximumSettle: .milliseconds(200), poll: .milliseconds(2))

    private func request(_ count: Int, settle: Double? = 0.001) -> VariantsRequest {
        VariantsRequest(variants: (0..<count).map { VariantSpec(label: "v\($0)", appearance: $0 % 2 == 0 ? "dark" : "light") }, settle: settle)
    }

    private func finished(_ center: VariantCenter, _ id: String) async -> VariantJob? {
        for _ in 0..<200 {
            if let job = await center.job(id), job.state != .running { return job }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await center.job(id)
    }

    @Test func aRunReportsProgressAndServesItsPictures() async throws {
        let center = VariantCenter(timing: fast)
        let target = FakeTarget()
        let id = try await center.start(session: "s1", request: request(3), target: target).get()
        let job = try #require(await finished(center, id))
        #expect(job.state == .done)
        #expect(job.done == 3)
        #expect(job.total == 3)
        #expect(job.results.map(\.label) == ["v0", "v1", "v2"])
        #expect(job.job == id)
        #expect(await center.picture(job: id, index: 0) != nil)
        #expect(await center.picture(job: id, index: 3) == nil)
    }

    @Test func moreThanSixteenVariantsAndNoVariantsAreRefused() async {
        let center = VariantCenter(timing: fast)
        let target = FakeTarget()
        #expect(await center.start(session: "s", request: request(17), target: target) == .failure(.tooMany(16)))
        #expect(await center.start(session: "s", request: request(0), target: target) == .failure(.empty))
        if case .success = await center.start(session: "s", request: request(16), target: target) {
        } else {
            Issue.record("sixteen should be allowed")
        }
    }

    @Test func aSecondRunForTheSameSessionIsRefusedWhileOneIsWorkingButAnotherSessionMayRun() async throws {
        let center = VariantCenter(timing: fast, pause: { _ in try? await Task.sleep(for: .seconds(30)) })
        let target = FakeTarget()
        let first = try await center.start(session: "s", request: request(2), target: target).get()
        #expect(await center.start(session: "s", request: request(1), target: target) == .failure(.busy(job: first)))
        if case .success = await center.start(session: "other", request: request(1), target: FakeTarget()) {
        } else {
            Issue.record("another session may run its own")
        }
        await center.cancel(session: "s")
        let job = await center.job(first)
        #expect(job?.state == VariantJob.State.failed)
        #expect(job?.message == "The session ended")
        if case .success = await center.start(session: "s", request: request(1), target: target) {
        } else {
            Issue.record("a cancelled run no longer blocks the session")
        }
    }

    @Test func aFailingVariantIsRecordedAndTheJobStillFinishesDone() async throws {
        let center = VariantCenter(timing: fast)
        let target = FakeTarget()
        let bad = VariantsRequest(variants: [VariantSpec(label: "Bad", appearance: "sepia"), VariantSpec(label: "Dark", appearance: "dark")], settle: 0.001)
        let id = try await center.start(session: "s", request: bad, target: target).get()
        let job = try #require(await finished(center, id))
        #expect(job.state == .done)
        #expect(job.results.map(\.ok) == [false, true])
    }

    @Test func finishedJobsAreForgottenAfterThirtyMinutes() async throws {
        let clock = TestClock()
        let center = VariantCenter(timing: fast, now: { clock.now })
        let id = try await center.start(session: "s", request: request(1), target: FakeTarget()).get()
        _ = await finished(center, id)
        clock.advance(29 * 60)
        #expect(await center.job(id) != nil)
        clock.advance(2 * 60)
        #expect(await center.job(id) == nil)
        #expect(await center.picture(job: id, index: 0) == nil)
    }

    @Test func settleDefaultsToEightTenthsAndIsClampedToFiveSeconds() {
        #expect(VariantCenter.settle(for: VariantsRequest(variants: [])) == .milliseconds(800))
        #expect(VariantCenter.settle(for: VariantsRequest(variants: [], settle: 99)) == .seconds(5))
        #expect(VariantCenter.settle(for: VariantsRequest(variants: [], settle: -3)) == .zero)
    }

    @Test func requestsDecodeWithAndWithoutOptionalFields() throws {
        let json = #"{"variants":[{"label":"Dark","appearance":"dark","contentSize":"extra-extra-large","arguments":["-AppleLanguages","(ar)"]},{"label":"Plain"}],"settle":0.8}"#
        let decoded = try PreviewJSON.decoder.decode(VariantsRequest.self, from: Data(json.utf8))
        #expect(decoded.settle == 0.8)
        #expect(decoded.variants[0].arguments == ["-AppleLanguages", "(ar)"])
        #expect(decoded.variants[1].appearance == nil)
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_000_000)

    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}
