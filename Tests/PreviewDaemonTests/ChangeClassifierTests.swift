import Foundation
import Testing

@testable import PreviewDaemon

@Suite struct ChangeClassifierTests {
    static let root = "/p"
    static let metrics = "/p/Sources/Metrics.swift"
    static let button = "/p/Sources/SaveButton.swift"
    static let known: Set<String> = [metrics, button]

    static func stamps(_ entries: [String: Double]) -> [String: FileStamp] {
        entries.mapValues { FileStamp(modified: $0, size: 10) }
    }

    @Test func nothingNewerThanTheBuildIsUnchanged() {
        let current = Self.stamps([Self.metrics: 100, Self.button: 100])
        let kind = ChangeClassifier.classify(previous: nil, since: 100, current: current, known: Self.known, missing: [])
        #expect(kind == .unchanged)
    }

    @Test func aSwiftFileWrittenAfterTheBuildIsInjectable() {
        let current = Self.stamps([Self.metrics: 101, Self.button: 100])
        let kind = ChangeClassifier.classify(previous: nil, since: 100, current: current, known: Self.known, missing: [])
        #expect(kind == .swift([Self.metrics]))
    }

    @Test func laterReloadsCompareWithTheLastOneNotTheBuild() {
        let before = Self.stamps([Self.metrics: 101, Self.button: 100])
        var after = before
        after[Self.button] = FileStamp(modified: 102, size: 11)
        let kind = ChangeClassifier.classify(previous: before, since: 50, current: after, known: Self.known, missing: [])
        #expect(kind == .swift([Self.button]))
    }

    @Test func aNewSwiftFileNeedsTheFullBuild() {
        let current = Self.stamps([Self.metrics: 100, "/p/Sources/New.swift": 101])
        let kind = ChangeClassifier.classify(previous: nil, since: 100, current: current, known: Self.known, missing: [])
        #expect(kind == .other(ChangeClassifier.reasonNewFile))
    }

    @Test func aRemovedSwiftFileNeedsTheFullBuild() {
        let previous = Self.stamps([Self.metrics: 100, Self.button: 100])
        let current = Self.stamps([Self.metrics: 100])
        #expect(
            ChangeClassifier.classify(previous: previous, since: 0, current: current, known: Self.known, missing: [])
                == .other(ChangeClassifier.reasonRemovedFile))
        #expect(
            ChangeClassifier.classify(previous: nil, since: 100, current: current, known: Self.known, missing: [Self.button])
                == .other(ChangeClassifier.reasonRemovedFile))
    }

    @Test func anythingThatIsNotSwiftSourceNeedsTheFullBuild() {
        for name in ["project.yml", "Info.plist", "Assets/icon.png", "Package.resolved", "Sources/Package.swift"] {
            let current = Self.stamps([Self.metrics: 101, "/p/" + name: 101])
            let kind = ChangeClassifier.classify(previous: nil, since: 100, current: current, known: Self.known, missing: [])
            #expect(kind == .other(ChangeClassifier.reasonOther), "\(name)")
        }
    }

    @Test func aRemovedResourceNeedsTheFullBuild() {
        let previous = Self.stamps([Self.metrics: 100, "/p/a.png": 100])
        let current = Self.stamps([Self.metrics: 100])
        let kind = ChangeClassifier.classify(previous: previous, since: 0, current: current, known: Self.known, missing: [])
        #expect(kind == .other(ChangeClassifier.reasonOther))
    }

    @Test func scanSeesSourcesAndSkipsHiddenAndBuildFolders() throws {
        let directory = NSTemporaryDirectory() + "scan-\(UUID().uuidString)"
        let manager = FileManager.default
        for path in ["Sources", ".git", "build", "App.xcodeproj"] {
            try manager.createDirectory(atPath: directory + "/" + path, withIntermediateDirectories: true)
        }
        for path in ["Sources/A.swift", "Sources/notes.md", ".git/B.swift", "build/C.swift", "App.xcodeproj/project.pbxproj", "project.yml"] {
            try "x".write(toFile: directory + "/" + path, atomically: true, encoding: .utf8)
        }
        defer { try? manager.removeItem(atPath: directory) }
        let names = Set(ChangeClassifier.scan(directory).keys.map { ($0 as NSString).lastPathComponent })
        #expect(names == ["A.swift", "project.yml"])
    }
}
