import Testing

@testable import PreviewDaemon

@Suite struct BoundedWaitTests {
    @Test func finishedWorkReportsTrueWithoutWaitingOutTheTimeout() async {
        let began = ContinuousClock.now
        let finished = await BoundedWait.run(timeout: .seconds(5)) { try? await Task.sleep(for: .milliseconds(50)) }
        #expect(finished)
        #expect(ContinuousClock.now - began < .seconds(2))
    }

    @Test func workThatNeverEndsIsGivenUpOnAtTheTimeout() async {
        let began = ContinuousClock.now
        let finished = await BoundedWait.run(timeout: .milliseconds(200)) { try? await Task.sleep(for: .seconds(30)) }
        #expect(!finished)
        #expect(ContinuousClock.now - began < .seconds(3))
    }
}
