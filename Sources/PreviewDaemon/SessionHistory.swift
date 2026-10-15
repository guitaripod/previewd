import Foundation
import PreviewWire

/// One kept picture and the reason it was kept.
public struct HistoryShot: Sendable, Equatable {
    public var id: Int
    public var at: Date
    public var title: String
    public var path: ReloadPath?
    public var trigger: String
    public var jpeg: Data

    public var info: HistoryInfo {
        HistoryInfo(id: id, at: at, title: title, path: path, trigger: trigger, bytes: jpeg.count)
    }
}

/// The pictures a session has shown at the moments that mattered, oldest dropped first when there
/// are too many or they weigh too much. Ids only ever grow, so an id a client holds never comes
/// to mean a different picture after an eviction.
public actor SessionHistory {
    public nonisolated let maximumShots: Int
    public nonisolated let maximumBytes: Int
    private var shots: [HistoryShot] = []
    private var bytes = 0
    private var nextID = 1

    public init(maximumShots: Int = 40, maximumBytes: Int = 12_000_000) {
        self.maximumShots = maximumShots
        self.maximumBytes = maximumBytes
    }

    @discardableResult
    public func add(title: String, path: ReloadPath?, trigger: String, jpeg: Data, at: Date = Date()) -> HistoryShot {
        let shot = HistoryShot(id: nextID, at: at, title: title, path: path, trigger: trigger, jpeg: jpeg)
        nextID += 1
        shots.append(shot)
        bytes += jpeg.count
        evict()
        return shot
    }

    /// The newest shot always stays, even when it alone is over the byte cap: a history that
    /// dropped the picture it was just given would be a history that records nothing.
    private func evict() {
        var drop = 0
        while drop < shots.count - 1, shots.count - drop > maximumShots || bytes > maximumBytes {
            bytes -= shots[drop].jpeg.count
            drop += 1
        }
        if drop > 0 { shots.removeFirst(drop) }
    }

    public func infos() -> [HistoryInfo] { shots.map(\.info) }

    public func shot(_ id: Int) -> HistoryShot? { shots.first { $0.id == id } }

    public var totalBytes: Int { bytes }
}
