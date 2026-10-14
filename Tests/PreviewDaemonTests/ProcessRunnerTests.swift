import Foundation
import Testing

@testable import PreviewDaemon

@Suite struct ProcessRunnerTests {
    final class LineCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []

        func append(_ line: String) {
            lock.lock()
            lines.append(line)
            lock.unlock()
        }

        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return lines
        }
    }

    @Test func echoReturnsItsOutput() async throws {
        let output = try await ProcessRunner.run("/bin/echo", ["hello"])
        #expect(output.succeeded)
        #expect(output.text == "hello\n")
    }

    @Test func nonZeroExitKeepsStatusAndBothStreams() async throws {
        let output = try await ProcessRunner.run("/bin/sh", ["-c", "echo out; echo err 1>&2; exit 3"])
        #expect(output.status == 3)
        #expect(!output.succeeded)
        #expect(output.text == "out\n")
        #expect(output.errorText == "err\n")
    }

    @Test func onLineReceivesEveryLineIncludingTheUnterminatedLast() async throws {
        let collector = LineCollector()
        _ = try await ProcessRunner.run("/bin/sh", ["-c", #"printf "a\nb\nc""#]) { line in
            collector.append(line)
        }
        #expect(collector.all == ["a", "b", "c"])
    }

    @Test func timeoutThrowsTimedOut() async {
        var thrown: ProcessFailure?
        do {
            _ = try await ProcessRunner.run("/bin/sleep", ["5"], timeout: 0.3)
        } catch let failure as ProcessFailure {
            thrown = failure
        } catch {}
        guard case .timedOut = thrown else {
            Issue.record("expected timedOut, got \(String(describing: thrown))")
            return
        }
    }

    @Test func missingExecutableThrowsLaunch() async {
        var thrown: ProcessFailure?
        do {
            _ = try await ProcessRunner.run("/nonexistent/previewd-binary", [])
        } catch let failure as ProcessFailure {
            thrown = failure
        } catch {}
        guard case .launch = thrown else {
            Issue.record("expected launch, got \(String(describing: thrown))")
            return
        }
    }

    @Test func environmentOverrideIsVisibleToTheChild() async throws {
        let output = try await ProcessRunner.run("/usr/bin/env", [], environment: ["PREVIEWD_TEST_VALUE": "visible"])
        #expect(output.text.contains("PREVIEWD_TEST_VALUE=visible\n"))
    }

    @Test func outputLimitKeepsOnlyTheTail() async throws {
        let output = try await ProcessRunner.run("/bin/sh", ["-c", #"printf "0123456789""#], outputLimit: 4)
        #expect(output.text == "6789")
    }
}
