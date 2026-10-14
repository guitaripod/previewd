import Foundation
import PreviewWire
import Testing

@testable import PreviewDaemon

@Suite struct ProjectDiscoveryTests {
    private func makeRoot() throws -> String {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("previewd-discovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return root
    }

    private func make(_ relativePath: String, in root: String, directory: Bool = true) throws {
        let path = (root as NSString).appendingPathComponent(relativePath)
        if directory {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        } else {
            let parent = (path as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
            _ = FileManager.default.createFile(atPath: path, contents: Data("name: App\n".utf8))
        }
    }

    private func path(_ relativePath: String, in root: String) -> String {
        (root as NSString).appendingPathComponent(relativePath)
    }

    @Test func plainXcodeprojIsFoundAsAProject() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try make("App.xcodeproj", in: root)
        let found = ProjectDiscovery.find(in: root)
        #expect(found == [ProjectFound(path: path("App.xcodeproj", in: root), kind: .project, name: "App", schemes: [])])
    }

    @Test func workspaceIsListedBeforeItsProject() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try make("App.xcodeproj", in: root)
        try make("App.xcworkspace", in: root)
        let found = ProjectDiscovery.find(in: root)
        #expect(found.map(\.kind) == [.workspace, .project])
        #expect(found.map(\.name) == ["App", "App"])
        #expect(found.first?.path == path("App.xcworkspace", in: root))
    }

    @Test func generatedProjectSuppressesItsXcodeproj() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try make("Name/project.yml", in: root, directory: false)
        try make("Name/Name.xcodeproj", in: root)
        let found = ProjectDiscovery.find(in: root)
        #expect(found == [ProjectFound(path: path("Name/project.yml", in: root), kind: .generated, name: "Name", schemes: [])])
    }

    @Test func ignoredFoldersAreNotSearched() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        for folder in ["build", "Pods", ".git", "DerivedData", "Fixtures"] {
            try make("\(folder)/App.xcodeproj", in: root)
        }
        #expect(ProjectDiscovery.find(in: root).isEmpty)
    }

    @Test func nestedProjectAtDepthOneIsFound() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try make("Sub/App.xcodeproj", in: root)
        let found = ProjectDiscovery.find(in: root)
        #expect(found == [ProjectFound(path: path("Sub/App.xcodeproj", in: root), kind: .project, name: "App", schemes: [])])
    }

    @Test func projectAtTheDepthLimitIsFoundAndOneBeyondIsNot() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try make("a/b/c/App.xcodeproj", in: root)
        try make("x/y/z/w/Deep.xcodeproj", in: root)
        let found = ProjectDiscovery.find(in: root)
        #expect(found.map(\.name) == ["App"])
    }

    @Test func explicitDepthLimitStopsTheSearch() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try make("Sub/Deeper/App.xcodeproj", in: root)
        #expect(ProjectDiscovery.find(in: root, maxDepth: 1).isEmpty)
        #expect(ProjectDiscovery.find(in: root, maxDepth: 2).map(\.name) == ["App"])
    }
}
