import Foundation

/// Runs `work` and gives up on it after `timeout`, whichever comes first, reporting which. A stop
/// that has to ask a busy machine to close simulators one by one can take minutes, and a daemon
/// that will not exit leaves its supervisor to kill it anyway; what it left behind is cleared by
/// the next start, so waiting longer buys nothing.
public enum BoundedWait {
    public static func run(timeout: Duration, _ work: @escaping @Sendable () async -> Void) async -> Bool {
        let gate = Gate()
        return await withCheckedContinuation { continuation in
            Task {
                await work()
                if gate.claim() { continuation.resume(returning: true) }
            }
            Task {
                try? await Task.sleep(for: timeout)
                if gate.claim() { continuation.resume(returning: false) }
            }
        }
    }

    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var open = true

        func claim() -> Bool {
            lock.withLock {
                guard open else { return false }
                open = false
                return true
            }
        }
    }
}
