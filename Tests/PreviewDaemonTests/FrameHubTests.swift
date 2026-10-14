import Foundation
import Testing

@testable import PreviewDaemon

@Suite struct FrameHubTests {
    @Test func subscriberAfterPublishReceivesTheLatestFrameFirst() async throws {
        let hub = FrameHub()
        await hub.publish(Data([0x01]), microseconds: 100)
        await hub.publish(Data([0x02]), microseconds: 200)
        let subscription = await hub.subscribe()
        var iterator = subscription.frames.makeAsyncIterator()
        let first = try #require(await iterator.next())
        #expect(first.sequence == 2)
        #expect(first.microseconds == 200)
        #expect(first.jpeg == Data([0x02]))
    }

    @Test func slowSubscriberThatMissesFivePublishesGetsOnlyTheNewest() async throws {
        let hub = FrameHub()
        let subscription = await hub.subscribe()
        for index in 1...5 {
            await hub.publish(Data([UInt8(index)]), microseconds: UInt64(index))
        }
        var iterator = subscription.frames.makeAsyncIterator()
        let frame = try #require(await iterator.next())
        #expect(frame.sequence == 5)
        #expect(frame.jpeg == Data([0x05]))
    }

    @Test func subscriberReadingEachPublishSeesThemInOrder() async throws {
        let hub = FrameHub()
        let subscription = await hub.subscribe()
        var iterator = subscription.frames.makeAsyncIterator()
        var sequences: [Int] = []
        for index in 1...3 {
            await hub.publish(Data([UInt8(index)]), microseconds: 0)
            sequences.append(try #require(await iterator.next()).sequence)
        }
        #expect(sequences == [1, 2, 3])
    }

    @Test func unsubscribeFinishesTheStream() async {
        let hub = FrameHub()
        let subscription = await hub.subscribe()
        #expect(await hub.watchers == 1)
        await hub.unsubscribe(subscription.id)
        #expect(await hub.watchers == 0)
        var iterator = subscription.frames.makeAsyncIterator()
        let ended = await iterator.next()
        #expect(ended == nil)
    }

    @Test func finishEndsEveryStream() async {
        let hub = FrameHub()
        let first = await hub.subscribe()
        let second = await hub.subscribe()
        await hub.finish()
        #expect(await hub.watchers == 0)
        var firstIterator = first.frames.makeAsyncIterator()
        var secondIterator = second.frames.makeAsyncIterator()
        #expect(await firstIterator.next() == nil)
        #expect(await secondIterator.next() == nil)
    }

    @Test func sequenceNumbersStartAtOneAndIncrease() async {
        let hub = FrameHub()
        #expect(await hub.latest == nil)
        await hub.publish(Data([0x01]), microseconds: 0)
        #expect(await hub.latest?.sequence == 1)
        await hub.publish(Data([0x02]), microseconds: 0)
        await hub.publish(Data([0x03]), microseconds: 0)
        #expect(await hub.latest?.sequence == 3)
    }

    @Test func jpegHeaderGivesWidthAndHeight() throws {
        let header: [UInt8] = [
            0xFF, 0xD8,
            0xFF, 0xE0, 0x00, 0x10,
            0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00,
            0xFF, 0xC0, 0x00, 0x11, 0x08,
            0x0A, 0x3E,
            0x04, 0xB6,
            0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01,
        ]
        let dimensions = try #require(JPEGInfo.dimensions(of: Data(header)))
        #expect(dimensions.width == 1206)
        #expect(dimensions.height == 2622)
    }

    @Test func nonJPEGDataHasNoDimensions() {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
        #expect(JPEGInfo.dimensions(of: png) == nil)
    }

    @Test func truncatedJPEGHeaderHasNoDimensions() {
        let truncated = Data([0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x11, 0x08, 0x0A, 0x3E, 0x04])
        #expect(JPEGInfo.dimensions(of: truncated) == nil)
    }

    @Test func emptyDataHasNoDimensions() {
        #expect(JPEGInfo.dimensions(of: Data()) == nil)
    }
}
