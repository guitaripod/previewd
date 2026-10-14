import Foundation
import PreviewWire

public struct PreviewFrame: Sendable, Equatable {
    public var sequence: Int
    public var microseconds: UInt64
    public var jpeg: Data
}

/// Where a session's pictures meet the clients watching them. A picture that arrives while a
/// client is still reading the last one replaces it rather than queueing behind it: a viewer on
/// a slow link should see the present a little late, never the past in order.
public actor FrameHub {
    public private(set) var latest: PreviewFrame?
    public private(set) var size: FrameInfo?
    private var next = 1
    private var subscribers: [UUID: AsyncStream<PreviewFrame>.Continuation] = [:]

    public init() {}

    public func publish(_ jpeg: Data, microseconds: UInt64) {
        let frame = PreviewFrame(sequence: next, microseconds: microseconds, jpeg: jpeg)
        next += 1
        latest = frame
        if size == nil || frame.sequence % 120 == 0, let dimensions = JPEGInfo.dimensions(of: jpeg) {
            size = FrameInfo(width: dimensions.width, height: dimensions.height)
        }
        for continuation in subscribers.values { continuation.yield(frame) }
    }

    public func subscribe() -> (id: UUID, frames: AsyncStream<PreviewFrame>) {
        let id = UUID()
        let (stream, continuation) = AsyncStream<PreviewFrame>.makeStream(bufferingPolicy: .bufferingNewest(1))
        subscribers[id] = continuation
        if let latest { continuation.yield(latest) }
        return (id, stream)
    }

    public func unsubscribe(_ id: UUID) {
        subscribers[id]?.finish()
        subscribers[id] = nil
    }

    public func finish() {
        for continuation in subscribers.values { continuation.finish() }
        subscribers.removeAll()
    }

    public var watchers: Int { subscribers.count }
}

/// Reads the size out of a JPEG without decoding it: the first start-of-frame marker says.
public enum JPEGInfo {
    public static func dimensions(of jpeg: Data) -> (width: Int, height: Int)? {
        let bytes = [UInt8](jpeg.prefix(4096))
        guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
        var offset = 2
        while offset + 4 <= bytes.count {
            guard bytes[offset] == 0xFF else { return nil }
            let marker = bytes[offset + 1]
            if marker == 0xFF {
                offset += 1
                continue
            }
            let length = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            let isFrame = (0xC0...0xCF).contains(marker) && marker != 0xC4 && marker != 0xC8 && marker != 0xCC
            if isFrame {
                guard offset + 9 <= bytes.count else { return nil }
                let height = Int(bytes[offset + 5]) << 8 | Int(bytes[offset + 6])
                let width = Int(bytes[offset + 7]) << 8 | Int(bytes[offset + 8])
                return (width, height)
            }
            offset += 2 + length
        }
        return nil
    }
}
