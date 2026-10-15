import Foundation
import Testing

@testable import PreviewDaemon

@Suite("Replay ring")
struct FrameRingTests {
    private let origin = ContinuousClock.now

    private func at(_ seconds: Double) -> ContinuousClock.Instant {
        origin + .milliseconds(Int(seconds * 1000))
    }

    @Test func recentReturnsOnlyTheWindowOldestFirst() async {
        let hub = FrameHub(ringSeconds: 60)
        for second in 0..<10 {
            await hub.publish(Data([UInt8(second)]), microseconds: UInt64(second), at: at(Double(second)))
        }
        let frames = await hub.recent(seconds: 3, now: at(9))
        #expect(frames.map(\.sequence) == [7, 8, 9, 10])
        #expect(frames.map(\.jpeg) == [Data([6]), Data([7]), Data([8]), Data([9])])
    }

    @Test func framesOlderThanTheRingAreDroppedOnPublish() async {
        let hub = FrameHub(ringSeconds: 5)
        for second in 0..<20 {
            await hub.publish(Data([UInt8(second)]), microseconds: 0, at: at(Double(second)))
        }
        let size = await hub.ringSize
        #expect(size.frames == 6)
        let all = await hub.recent(seconds: 1000, now: at(19))
        #expect(all.first?.sequence == 15)
        #expect(all.last?.sequence == 20)
    }

    @Test func byteCapEvictsOldestFirst() async {
        let hub = FrameHub(ringSeconds: 1000, ringByteCap: 100)
        for index in 0..<10 {
            await hub.publish(Data(repeating: UInt8(index), count: 30), microseconds: 0, at: at(Double(index)))
        }
        let size = await hub.ringSize
        #expect(size.bytes <= 100)
        #expect(size.frames == 3)
        #expect(await hub.recent(seconds: 1000, now: at(9)).map(\.sequence) == [8, 9, 10])
    }

    @Test func aSingleHugeFrameIsStillKept() async {
        let hub = FrameHub(ringSeconds: 10, ringByteCap: 10)
        await hub.publish(Data(repeating: 1, count: 500), microseconds: 0, at: at(0))
        #expect(await hub.recent(seconds: 10, now: at(1)).count == 1)
    }

    @Test func emptyHubHasNothingToReplay() async {
        let hub = FrameHub()
        #expect(await hub.recent(seconds: 5).isEmpty)
    }

    @Test func ringKeepsReplayingAcrossAStreamerRestartThatResetsTimestamps() async {
        let hub = FrameHub(ringSeconds: 60)
        await hub.publish(Data([1]), microseconds: 9_000_000, at: at(0))
        await hub.publish(Data([2]), microseconds: 10, at: at(1))
        #expect(await hub.recent(seconds: 5, now: at(2)).count == 2)
    }

    @Test func defaultsAreTenSecondsAndTwelveMegabytes() async {
        let hub = FrameHub()
        for index in 0..<5 {
            await hub.publish(Data(repeating: 0, count: 5_000_000), microseconds: 0, at: at(Double(index)))
        }
        let size = await hub.ringSize
        #expect(size.bytes <= 12_000_000)
        #expect(size.frames == 2)
    }
}
