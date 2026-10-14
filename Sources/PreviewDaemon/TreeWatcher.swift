import Foundation

/// What a folder's sources add up to at one moment: how many there are, the newest one and their
/// total size. Two fingerprints that differ mean something was edited; two that match mean it was
/// not, and no watcher has to hold a file open to know.
public struct TreeFingerprint: Sendable, Equatable {
    public var count: Int
    public var newest: TimeInterval
    public var bytes: Int

    static let extensions: Set<String> = [
        "swift", "m", "mm", "h", "c", "cc", "cpp", "metal", "xib", "storyboard", "plist", "strings",
        "stringsdict", "xcstrings", "json", "yml", "entitlements", "png", "jpg", "pdf", "ttf", "otf",
    ]

    static let skipped: Set<String> = ProjectDiscovery.skipped.union(["Generated", "xcuserdata"])

    public static func scan(_ root: String) -> TreeFingerprint {
        var fingerprint = TreeFingerprint(count: 0, newest: 0, bytes: 0)
        let manager = FileManager.default
        var pending = [root]
        while let directory = pending.popLast() {
            guard let names = try? manager.contentsOfDirectory(atPath: directory) else { continue }
            for name in names {
                if name.hasPrefix(".") && name != ".tailscode" { continue }
                let path = (directory as NSString).appendingPathComponent(name)
                guard let attributes = try? manager.attributesOfItem(atPath: path) else { continue }
                if attributes[.type] as? FileAttributeType == .typeDirectory {
                    if skipped.contains(name) || name.hasSuffix(".xcodeproj") || name.hasSuffix(".xcworkspace") { continue }
                    pending.append(path)
                    continue
                }
                guard extensions.contains((name as NSString).pathExtension.lowercased()) else { continue }
                fingerprint.count += 1
                fingerprint.bytes += (attributes[.size] as? Int) ?? 0
                if let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 {
                    fingerprint.newest = max(fingerprint.newest, modified)
                }
            }
        }
        return fingerprint
    }
}

/// Watches a folder by looking at it, and speaks only when it has stopped changing: a build begun
/// in the middle of an agent's edit is a build of half a change.
public struct TreeWatcher: Sendable {
    public var root: String
    public var interval: Duration
    public var quiet: Duration

    public init(root: String, interval: Duration = .milliseconds(300), quiet: Duration = .milliseconds(450)) {
        self.root = root
        self.interval = interval
        self.quiet = quiet
    }

    public func changes() -> AsyncStream<Void> {
        let root = root
        let interval = interval
        let quiet = quiet
        return AsyncStream { continuation in
            let task = Task.detached {
                var known = TreeFingerprint.scan(root)
                while !Task.isCancelled {
                    let began = ContinuousClock.now
                    try? await Task.sleep(for: interval)
                    let now = TreeFingerprint.scan(root)
                    let cost = ContinuousClock.now - began - interval
                    try? await Task.sleep(for: max(.zero, cost * 6))
                    if now == known { continue }
                    var settled = now
                    while !Task.isCancelled {
                        try? await Task.sleep(for: quiet)
                        let again = TreeFingerprint.scan(root)
                        if again == settled { break }
                        settled = again
                    }
                    known = settled
                    continuation.yield()
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
