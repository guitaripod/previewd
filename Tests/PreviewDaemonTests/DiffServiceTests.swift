import Foundation
import Testing

@testable import PreviewDaemon
import PreviewWire

@Suite("Diff service")
struct DiffServiceTests {
    private static let plain = PixelBuffer(width: 64, height: 128) { _, _ in (240, 240, 245) }
    private static let changed: PixelBuffer = {
        var copy = plain
        for y in 60..<100 {
            for x in 8..<56 {
                let offset = (y * copy.width + x) * 4
                copy.bytes[offset] = 0
                copy.bytes[offset + 1] = 0
                copy.bytes[offset + 2] = 200
            }
        }
        return copy
    }()

    private let decoder = PictureDecoder { data in
        switch data.first {
        case 1: return DiffServiceTests.plain
        case 2: return DiffServiceTests.changed
        default: return nil
        }
    }

    private func setup() async -> (SessionHistory, FrameHub) {
        let history = SessionHistory()
        await history.add(title: "before", path: .first, trigger: "first", jpeg: Data([1]))
        await history.add(title: "after", path: .rebuilt, trigger: "edit", jpeg: Data([2]))
        let hub = FrameHub()
        await hub.publish(Data([2]), microseconds: 0)
        return (history, hub)
    }

    @Test func twoShotsAreComparedByTheirIds() async {
        let (history, hub) = await setup()
        let outcome = await DiffService.diff(history: history, hub: hub, a: "1", b: "2", decoder: decoder)
        guard case .report(let report) = outcome else {
            Issue.record("expected a report, got \(outcome)")
            return
        }
        #expect(report.sameSize)
        #expect(report.regions.count == 1)
        let region = report.regions[0]
        #expect(region.y >= 56 && region.y + region.height <= 104)
        #expect(region.x >= 0 && region.x + region.width <= 64)
    }

    @Test func liveMeansThePictureOnTheScreenNow() async {
        let (history, hub) = await setup()
        let same = await DiffService.diff(history: history, hub: hub, a: "2", b: "live", decoder: decoder)
        guard case .report(let report) = same else {
            Issue.record("expected a report")
            return
        }
        #expect(report.regions.isEmpty)
        #expect(report.changed == 0)
    }

    @Test func aMissingPictureIsNotFound() async {
        let (history, hub) = await setup()
        #expect(await DiffService.diff(history: history, hub: hub, a: "1", b: "9", decoder: decoder) == .notFound("no picture called 9"))
        #expect(await DiffService.diff(history: history, hub: hub, a: "x", b: "1", decoder: decoder) == .notFound("no picture called x"))
    }

    @Test func liveWithNoPictureYetIsNotFound() async {
        let history = SessionHistory()
        await history.add(title: "a", path: nil, trigger: "t", jpeg: Data([1]))
        let outcome = await DiffService.diff(history: history, hub: FrameHub(), a: "1", b: "live", decoder: decoder)
        #expect(outcome == .notFound("no picture called live"))
    }

    @Test func missingParametersAreABadRequest() async {
        let (history, hub) = await setup()
        #expect(await DiffService.diff(history: history, hub: hub, a: nil, b: "1", decoder: decoder) == .badRequest("a and b are both needed"))
        #expect(await DiffService.diff(history: history, hub: hub, a: "1", b: nil, decoder: decoder) == .badRequest("a and b are both needed"))
    }

    @Test func aPictureThatCannotBeDecodedIsUnreadable() async {
        let history = SessionHistory()
        await history.add(title: "a", path: nil, trigger: "t", jpeg: Data([1]))
        await history.add(title: "b", path: nil, trigger: "t", jpeg: Data([9]))
        let outcome = await DiffService.diff(history: history, hub: FrameHub(), a: "1", b: "2", decoder: decoder)
        #expect(outcome == .unreadable("a picture could not be decoded"))
    }

    @Test func aPlatformWithoutADecoderSaysSo() async {
        let (history, hub) = await setup()
        #expect(await DiffService.diff(history: history, hub: hub, a: nil, b: nil, decoder: .unavailable) == .unavailable)
        #expect(await DiffService.diff(history: history, hub: hub, a: "1", b: "2", decoder: .unavailable) == .unavailable)
    }

    @Test func linuxHasNoPlatformDecoderAndMacHasOne() {
        #if canImport(ImageIO)
            #expect(PictureDecoder.platform.isAvailable)
        #else
            #expect(!PictureDecoder.platform.isAvailable)
        #endif
    }

    @Test func differentSizesAreReportedAsNotTheSameSize() async {
        let history = SessionHistory()
        await history.add(title: "a", path: nil, trigger: "t", jpeg: Data([1]))
        await history.add(title: "b", path: nil, trigger: "t", jpeg: Data([3]))
        let small = PixelBuffer(width: 10, height: 10) { _, _ in (0, 0, 0) }
        let custom = PictureDecoder { $0.first == 1 ? DiffServiceTests.plain : small }
        let outcome = await DiffService.diff(history: history, hub: FrameHub(), a: "1", b: "2", decoder: custom)
        guard case .report(let report) = outcome else {
            Issue.record("expected a report")
            return
        }
        #expect(!report.sameSize)
    }
}
