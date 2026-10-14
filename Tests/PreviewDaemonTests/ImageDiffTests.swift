import Testing

@testable import PreviewDaemon

@Suite struct ImageDiffTests {
    private func canvas(_ width: Int = 200, _ height: Int = 400) -> PixelBuffer {
        PixelBuffer(width: width, height: height) { _, _ in (240, 240, 245) }
    }

    private func painted(_ base: PixelBuffer, x: Int, y: Int, width: Int, height: Int, color: (UInt8, UInt8, UInt8)) -> PixelBuffer {
        var copy = base
        for row in y..<(y + height) {
            for column in x..<(x + width) {
                let offset = (row * copy.width + column) * 4
                copy.bytes[offset] = color.0
                copy.bytes[offset + 1] = color.1
                copy.bytes[offset + 2] = color.2
            }
        }
        return copy
    }

    @Test func identicalPicturesHaveNoRegions() {
        let report = ImageDiff.compare(canvas(), canvas())
        #expect(report.regions.isEmpty)
        #expect(report.changed == 0)
        #expect(report.sameSize)
    }

    @Test func oneGrownButtonIsOneRegionAroundIt() throws {
        let before = painted(canvas(), x: 16, y: 200, width: 60, height: 22, color: (58, 109, 240))
        let after = painted(canvas(), x: 16, y: 200, width: 168, height: 30, color: (31, 138, 59))
        let report = ImageDiff.compare(before, after)
        let region = try #require(report.regions.first)
        #expect(report.regions.count == 1)
        #expect(region.x <= 16 && region.x + region.width >= 184)
        #expect(region.y <= 200 && region.y + region.height >= 230)
        #expect(report.changed > 0.02)
    }

    @Test func twoFarApartChangesAreTwoRegionsLargestFirst() {
        let before = canvas()
        var after = painted(before, x: 10, y: 100, width: 120, height: 60, color: (0, 0, 0))
        after = painted(after, x: 10, y: 320, width: 30, height: 20, color: (200, 0, 0))
        let report = ImageDiff.compare(before, after)
        #expect(report.regions.count == 2)
        #expect(report.regions[0].width * report.regions[0].height > report.regions[1].width * report.regions[1].height)
    }

    @Test func slightNoiseUnderTheToleranceIsNotAChange() {
        let before = canvas()
        let after = PixelBuffer(width: 200, height: 400) { x, y in ((x + y) % 2 == 0 ? 240 : 250, 240, 245) }
        #expect(ImageDiff.compare(before, after).regions.isEmpty)
    }

    @Test func aTickingClockInTheStatusBarIsIgnored() {
        let before = canvas()
        let after = painted(before, x: 80, y: 4, width: 40, height: 12, color: (0, 0, 0))
        #expect(ImageDiff.compare(before, after).regions.isEmpty)
        #expect(ImageDiff.compare(before, after, ignoringTop: 0).regions.count == 1)
    }

    @Test func pictureOfAnotherSizeIsOneWholeFrameChange() {
        let report = ImageDiff.compare(canvas(200, 400), canvas(240, 500))
        #expect(!report.sameSize)
        #expect(report.regions.count == 1)
        #expect(report.regions[0].width == 240)
        #expect(report.changed == 1)
    }

    @Test func regionsAreCapped() {
        var after = canvas(400, 400)
        for index in 0..<30 {
            after = painted(after, x: (index % 6) * 60 + 4, y: 60 + (index / 6) * 60, width: 12, height: 12, color: (0, 0, 0))
        }
        let report = ImageDiff.compare(canvas(400, 400), after, reach: 0, limit: 5)
        #expect(report.regions.count == 5)
    }
}
