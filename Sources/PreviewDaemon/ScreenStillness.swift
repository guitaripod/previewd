import Foundation

/// Waits for a screen to stop changing. A simulator streams a picture only when something moved,
/// so a screen that has gone quiet is one whose newest picture has stopped being replaced.
enum ScreenStillness {
    /// Returns once no new picture has arrived for `quiet`, or after `maximum` however busy the
    /// screen is, so an animation that never ends cannot hold a picture back for ever.
    static func wait(
        quiet: Duration, maximum: Duration, poll: Duration, sequence: @Sendable () async -> Int?,
        pause: @Sendable (Duration) async -> Void
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now + maximum
        var last = await sequence()
        var quietSince = clock.now
        while clock.now < deadline {
            await pause(poll)
            let current = await sequence()
            if current != last {
                last = current
                quietSince = clock.now
            } else if clock.now - quietSince >= quiet {
                return
            }
        }
    }
}
