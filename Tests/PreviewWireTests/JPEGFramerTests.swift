import Foundation
import Testing

@testable import PreviewWire

private let scanData: [UInt8] = [0x12, 0xFF, 0x00, 0x34, 0xFF, 0xD0, 0x56, 0x78]

private func segment(_ marker: UInt8, _ body: [UInt8]) -> [UInt8] {
    let length = body.count + 2
    return [0xFF, marker, UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length)] + body
}

private func jpeg(extra: [UInt8] = [], scan: [UInt8] = scanData) -> [UInt8] {
    var bytes: [UInt8] = [0xFF, 0xD8]
    bytes += segment(0xE0, Array("JFIF".utf8) + [0, 1, 1, 0, 0, 1, 0, 1, 0, 0])
    bytes += extra
    bytes += segment(0xDB, [0] + Array(repeating: 1, count: 64))
    bytes += segment(0xC0, [8, 0, 8, 0, 8, 1, 1, 0x11, 0])
    bytes += segment(0xC4, [0x00] + [0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] + [0x00])
    bytes += segment(0xDA, [1, 1, 0x00, 0, 63, 0])
    bytes += scan
    bytes += [0xFF, 0xD9]
    return bytes
}

private func frames(_ stream: [UInt8], chunkSize: Int, maximum: Int = 32_000_000) -> [Data] {
    var framer = JPEGFramer(maximumFrameBytes: maximum)
    var output: [Data] = []
    var index = 0
    while index < stream.count {
        let end = min(index + chunkSize, stream.count)
        output += framer.feed(Data(stream[index..<end]))
        index = end
    }
    return output
}

@Suite struct JPEGFramerTests {
    @Test func returnsOneFrame() {
        let picture = jpeg()
        #expect(frames(picture, chunkSize: picture.count) == [Data(picture)])
    }

    @Test func splitsTwoBackToBackFrames() {
        let first = jpeg()
        let second = jpeg(scan: [0xAB, 0xFF, 0x00, 0xCD, 0xFF, 0xD1])
        #expect(frames(first + second, chunkSize: first.count + second.count) == [Data(first), Data(second)])
    }

    @Test func chunkingNeverChangesTheFrames() {
        let first = jpeg(extra: segment(0xFE, Array(repeating: 0x20, count: 300)))
        let second = jpeg(scan: [0xAB, 0xFF, 0x00, 0xCD])
        let stream = first + second
        let expected = [Data(first), Data(second)]
        for size in [1, 2, 3, 7, 64, stream.count] {
            #expect(frames(stream, chunkSize: size) == expected, "chunk size \(size)")
        }
    }

    @Test func embeddedThumbnailDoesNotSplitTheFrame() {
        let thumbnail: [UInt8] = [0xFF, 0xD8] + segment(0xDB, [0] + Array(repeating: 1, count: 64)) + [0xFF, 0xD9]
        let picture = jpeg(extra: segment(0xE1, Array("Exif\0\0".utf8) + thumbnail))
        for size in [1, 5, picture.count] {
            #expect(frames(picture, chunkSize: size) == [Data(picture)], "chunk size \(size)")
        }
    }

    @Test func garbageBeforeTheFirstStartIsDropped() {
        let picture = jpeg()
        let garbage: [UInt8] = [0x00, 0xFF, 0xD9, 0x11, 0xFF, 0x00, 0x22]
        #expect(frames(garbage + picture, chunkSize: 3) == [Data(picture)])
    }

    @Test func truncatedFrameStaysPendingUntilItCompletes() {
        let first = jpeg()
        let second = jpeg(scan: [0xAB, 0xFF, 0x00, 0xCD])
        var framer = JPEGFramer()
        #expect(framer.feed(Data(first + second.dropLast(10))) == [Data(first)])
        #expect(framer.feed(Data(second.suffix(10))) == [Data(second)])
    }

    @Test func oversizeFrameIsDroppedAndTheNextFrameParses() {
        let oversize = jpeg(extra: segment(0xFE, Array(repeating: 0x20, count: 300)))
        let small = jpeg()
        #expect(small.count < 200)
        #expect(oversize.count > 200)
        for size in [1, 7, oversize.count + small.count] {
            #expect(frames(oversize + small, chunkSize: size, maximum: 200) == [Data(small)], "chunk size \(size)")
        }
    }
}
