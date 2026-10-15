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
    public private(set) var lastWatched: Date
    private let ringSeconds: Double
    private let ringByteCap: Int
    private var ring: [(frame: PreviewFrame, arrived: ContinuousClock.Instant)] = []
    private var ringBytes = 0

    public init(created: Date = Date(), ringSeconds: Double = 10, ringByteCap: Int = 12_000_000) {
        lastWatched = created
        self.ringSeconds = ringSeconds
        self.ringByteCap = ringByteCap
    }

    public func publish(_ jpeg: Data, microseconds: UInt64, at arrived: ContinuousClock.Instant = .now) {
        let frame = PreviewFrame(sequence: next, microseconds: microseconds, jpeg: jpeg)
        next += 1
        latest = frame
        remember(frame, arrived: arrived)
        if size == nil || frame.sequence % 120 == 0, let dimensions = JPEGInfo.dimensions(of: jpeg) {
            size = FrameInfo(width: dimensions.width, height: dimensions.height)
        }
        for continuation in subscribers.values { continuation.yield(frame) }
    }

    /// Keeps the newest pictures for a replay. Age is arrival here rather than the picture's own
    /// timestamp, which restarts from zero whenever the streamer is brought back. The newest picture
    /// is never dropped, however large, so a replay is never empty while anything has been drawn.
    private func remember(_ frame: PreviewFrame, arrived: ContinuousClock.Instant) {
        ring.append((frame, arrived))
        ringBytes += frame.jpeg.count
        let oldest = arrived - .milliseconds(Int(ringSeconds * 1000))
        var drop = 0
        while drop < ring.count - 1, ring[drop].arrived < oldest || ringBytes > ringByteCap {
            ringBytes -= ring[drop].frame.jpeg.count
            drop += 1
        }
        if drop > 0 { ring.removeFirst(drop) }
    }

    /// The pictures drawn in the last `seconds`, oldest first, up to what the ring still holds.
    public func recent(seconds: Double, now: ContinuousClock.Instant = .now) -> [PreviewFrame] {
        let from = now - .milliseconds(Int(max(0, seconds) * 1000))
        return ring.filter { $0.arrived >= from }.map(\.frame)
    }

    public var ringSize: (frames: Int, bytes: Int) { (ring.count, ringBytes) }

    public func subscribe(now: Date = Date()) -> (id: UUID, frames: AsyncStream<PreviewFrame>) {
        lastWatched = now
        let id = UUID()
        let (stream, continuation) = AsyncStream<PreviewFrame>.makeStream(bufferingPolicy: .bufferingNewest(1))
        subscribers[id] = continuation
        if let latest { continuation.yield(latest) }
        return (id, stream)
    }

    public func unsubscribe(_ id: UUID, now: Date = Date()) {
        guard let continuation = subscribers.removeValue(forKey: id) else { return }
        continuation.finish()
        lastWatched = now
    }

    public func finish(now: Date = Date()) {
        if !subscribers.isEmpty { lastWatched = now }
        for continuation in subscribers.values { continuation.finish() }
        subscribers.removeAll()
    }

    public var watchers: Int { subscribers.count }

    /// How long nobody has been looking: nothing while anyone is, otherwise the time since the last
    /// viewer left, or since the hub began if none ever came. A session that is only costing a
    /// simulator is told by this.
    public func idleSeconds(now: Date = Date()) -> TimeInterval {
        guard subscribers.isEmpty else { return 0 }
        return max(0, now.timeIntervalSince(lastWatched))
    }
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
