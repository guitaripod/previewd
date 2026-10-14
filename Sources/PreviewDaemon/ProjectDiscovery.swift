import Foundation
import PreviewWire

/// Finds what can be built under a folder, without asking Xcode: a person points at the folder
/// the agent works in, not at a file whose extension they may never have seen.
public enum ProjectDiscovery {
    static let skipped: Set<String> = [
        "build", "DerivedData", ".build", "node_modules", "Pods", ".git", "Carthage", "checkouts",
        "Fixtures", ".swiftpm",
    ]

    public static func find(in root: String, maxDepth: Int = 3) -> [ProjectFound] {
        var workspaces: [ProjectFound] = []
        var projects: [ProjectFound] = []
        var generated: [ProjectFound] = []
        let manager = FileManager.default
        var directories: [(path: String, depth: Int)] = [(root, 0)]
        var index = 0
        while index < directories.count {
            let (directory, depth) = directories[index]
            index += 1
            guard let names = try? manager.contentsOfDirectory(atPath: directory) else { continue }
            for name in names.sorted() {
                let path = (directory as NSString).appendingPathComponent(name)
                let stem = (name as NSString).deletingPathExtension
                if name.hasSuffix(".xcworkspace") {
                    if !directory.hasSuffix(".xcodeproj") {
                        workspaces.append(ProjectFound(path: path, kind: .workspace, name: stem, schemes: []))
                    }
                } else if name.hasSuffix(".xcodeproj") {
                    projects.append(ProjectFound(path: path, kind: .project, name: stem, schemes: []))
                } else if name == "project.yml" {
                    generated.append(
                        ProjectFound(
                            path: path, kind: .generated, name: (directory as NSString).lastPathComponent, schemes: []))
                } else if depth < maxDepth, !skipped.contains(name), !name.hasPrefix("."), isDirectory(path) {
                    directories.append((path, depth + 1))
                }
            }
        }
        let generatedDirectories = Set(generated.map { ($0.path as NSString).deletingLastPathComponent })
        let plainProjects = projects.filter { !generatedDirectories.contains(($0.path as NSString).deletingLastPathComponent) }
        let plainWorkspaces = workspaces.filter { workspace in
            !projects.contains { project in
                (project.path as NSString).deletingPathExtension == (workspace.path as NSString).deletingPathExtension
                    && generatedDirectories.contains((project.path as NSString).deletingLastPathComponent)
            }
        }
        return plainWorkspaces + generated + plainProjects
    }

    private static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
