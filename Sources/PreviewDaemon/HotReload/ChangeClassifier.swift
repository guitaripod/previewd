import Foundation

/// What a file looked like when it was last read: enough to tell that it was written since, with
/// no need to hold it open.
public struct FileStamp: Sendable, Equatable {
    public var modified: TimeInterval
    public var size: Int

    public init(modified: TimeInterval, size: Int) {
        self.modified = modified
        self.size = size
    }
}

public enum ChangeKind: Sendable, Equatable {
    case unchanged
    case swift([String])
    case other(String)
}

/// Decides whether an edit can be taken by the running app. Only the bodies of Swift files the
/// last build compiled can; anything that changes what is built, or what is in the bundle, needs
/// the full build, and so does a file nobody has compiled yet.
public enum ChangeClassifier {
    public static let reasonOther = "a file other than Swift source changed"
    public static let reasonNewFile = "a Swift file was added"
    public static let reasonRemovedFile = "a Swift file was removed"

    /// The stamp of every file a build could depend on under `root`, by the same rules the tree
    /// watcher uses to decide that something was edited, so a generated project file is never read.
    public static func scan(_ root: String) -> [String: FileStamp] {
        var stamps: [String: FileStamp] = [:]
        let manager = FileManager.default
        var pending = [root]
        while let directory = pending.popLast() {
            guard let names = try? manager.contentsOfDirectory(atPath: directory) else { continue }
            for name in names {
                if name.hasPrefix(".") && name != ".tailscode" { continue }
                let path = (directory as NSString).appendingPathComponent(name)
                guard let attributes = try? manager.attributesOfItem(atPath: path) else { continue }
                if attributes[.type] as? FileAttributeType == .typeDirectory {
                    if TreeFingerprint.skipped.contains(name) || name.hasSuffix(".xcodeproj") || name.hasSuffix(".xcworkspace") {
                        continue
                    }
                    pending.append(path)
                    continue
                }
                let ext = (name as NSString).pathExtension.lowercased()
                guard TreeFingerprint.extensions.contains(ext) || ext == "resolved" else { continue }
                guard let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 else { continue }
                stamps[normalized(path)] = FileStamp(modified: modified, size: (attributes[.size] as? Int) ?? 0)
            }
        }
        return stamps
    }

    public static func normalized(_ path: String) -> String {
        (path as NSString).resolvingSymlinksInPath
    }

    /// Sorts what changed since `previous` (or, before anything was injected, since `since`, the
    /// moment the running build was written) into what can be injected and what cannot. `known`
    /// is every file the last build compiled; `missing` is the subset of it that is gone.
    public static func classify(
        previous: [String: FileStamp]?, since: TimeInterval, current: [String: FileStamp], known: Set<String>,
        missing: [String]
    ) -> ChangeKind {
        var changed: [String] = []
        var removed: [String] = []
        if let previous {
            for (path, stamp) in current where previous[path] != stamp { changed.append(path) }
            for path in previous.keys where current[path] == nil { removed.append(path) }
        } else {
            for (path, stamp) in current where stamp.modified > since { changed.append(path) }
            removed = missing
        }
        if changed.isEmpty && removed.isEmpty { return .unchanged }
        if removed.contains(where: { $0.hasSuffix(".swift") }) { return .other(reasonRemovedFile) }
        var swift: [String] = []
        for path in changed.sorted() {
            if path.hasSuffix(".swift") {
                if (path as NSString).lastPathComponent == "Package.swift" { return .other(reasonOther) }
                if !known.contains(path) { return .other(reasonNewFile) }
                swift.append(path)
            } else {
                return .other(reasonOther)
            }
        }
        if !removed.isEmpty { return .other(reasonOther) }
        return .swift(swift)
    }
}
