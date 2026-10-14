import Foundation

/// Splits a byte stream of back-to-back JPEG files into whole frames without any length framing.
///
/// The walk follows the segment structure instead of searching for FF D9, because an embedded
/// thumbnail carries its own EOI inside an APP1 segment and a byte search would cut the picture short.
public struct JPEGFramer: Sendable {
    private enum Phase: Sendable {
        case seeking
        case marker
        case entropy
    }

    private enum Step: Sendable {
        case idle
        case moved
        case resync
        case complete(end: Int)
    }

    private static let prefixByte: UInt8 = 0xFF
    private static let startByte: UInt8 = 0xD8
    private static let endByte: UInt8 = 0xD9
    private static let scanByte: UInt8 = 0xDA
    private static let stuffedByte: UInt8 = 0x00

    private let maximumFrameBytes: Int
    private var buffer: [UInt8] = []
    private var phase = Phase.seeking
    private var origin = 0
    private var cursor = 0

    /// A frame that outgrows the limit without an EOI is dropped rather than held, because a truncated
    /// or hostile stream would otherwise grow the buffer for as long as it kept sending.
    public init(maximumFrameBytes: Int = 32_000_000) {
        self.maximumFrameBytes = maximumFrameBytes
    }

    /// Returns each frame as soon as its EOI has arrived. The walk is a function of the bytes alone, so
    /// the same stream yields the same frames however it is chunked.
    public mutating func feed(_ chunk: Data) -> [Data] {
        buffer.append(contentsOf: chunk)
        var frames: [Data] = []
        var settled = false
        while !settled {
            if phase == .seeking {
                settled = !seekStart()
                continue
            }
            switch advanceFrame() {
            case .idle:
                settled = true
            case .moved:
                break
            case .resync:
                cursor = origin + 1
                phase = .seeking
            case let .complete(end):
                frames.append(Data(buffer[origin..<end]))
                cursor = end
                phase = .seeking
            }
        }
        compact()
        return frames
    }

    private mutating func seekStart() -> Bool {
        var index = cursor
        while index + 1 < buffer.count {
            if buffer[index] == Self.prefixByte, buffer[index + 1] == Self.startByte {
                origin = index
                cursor = index + 2
                phase = .marker
                return true
            }
            index += 1
        }
        cursor = index
        return false
    }

    private mutating func advanceFrame() -> Step {
        guard cursor - origin <= maximumFrameBytes else { return .resync }
        return phase == .entropy ? scanEntropy() : scanMarker()
    }

    private mutating func scanMarker() -> Step {
        guard cursor < buffer.count else { return .idle }
        guard buffer[cursor] == Self.prefixByte else { return .resync }
        while cursor + 1 < buffer.count, buffer[cursor + 1] == Self.prefixByte {
            cursor += 1
        }
        guard cursor + 1 < buffer.count else { return .idle }
        let code = buffer[cursor + 1]
        switch code {
        case Self.stuffedByte:
            return .resync
        case Self.endByte:
            let end = cursor + 2
            return end - origin > maximumFrameBytes ? .resync : .complete(end: end)
        case 0x01, 0xD0...0xD8:
            cursor += 2
            return .moved
        default:
            guard cursor + 3 < buffer.count else { return .idle }
            let length = (Int(buffer[cursor + 2]) << 8) | Int(buffer[cursor + 3])
            guard length >= 2 else { return .resync }
            cursor += 2 + length
            if code == Self.scanByte {
                phase = .entropy
            }
            return .moved
        }
    }

    private mutating func scanEntropy() -> Step {
        var index = cursor
        while index < buffer.count {
            guard buffer[index] == Self.prefixByte else {
                index += 1
                continue
            }
            guard index + 1 < buffer.count else {
                cursor = index
                return .idle
            }
            let next = buffer[index + 1]
            if next == Self.stuffedByte || (0xD0...0xD7).contains(next) {
                index += 2
            } else if next == Self.prefixByte {
                index += 1
            } else {
                cursor = index
                phase = .marker
                return .moved
            }
        }
        cursor = index
        return .idle
    }

    private mutating func compact() {
        let keep = phase == .seeking ? cursor : origin
        guard keep > 0 else { return }
        buffer.removeFirst(keep)
        cursor -= keep
        origin -= keep
    }
}
