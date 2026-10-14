import Foundation
import PreviewWire

/// Reads an xcodebuild log one line at a time and keeps what a person needs of it: the problems,
/// how far along the build is, and whether it ended well. Everything else in the log is noise
/// to someone who asked for a button to be bigger.
public struct BuildLogReader: Sendable {
    public private(set) var issues: [BuildIssue] = []
    public private(set) var compiledFiles = 0
    public private(set) var stage: String?
    public private(set) var failed = false
    public private(set) var succeeded = false
    private var seen = Set<String>()

    public init() {}

    public mutating func read(line: String) {
        if line.hasPrefix("** BUILD FAILED") {
            failed = true
            return
        }
        if line.hasPrefix("** BUILD SUCCEEDED") {
            succeeded = true
            return
        }
        if let issue = Self.issue(in: line) {
            let key = "\(issue.severity.rawValue)|\(issue.file ?? "")|\(issue.line ?? 0)|\(issue.column ?? 0)|\(issue.message)"
            if seen.insert(key).inserted { issues.append(issue) }
            return
        }
        if line.hasPrefix("CompileSwift ") || line.hasPrefix("SwiftCompile ") || line.hasPrefix("CompileC ") {
            compiledFiles += 1
            stage = "Compiling"
        } else if line.hasPrefix("Ld ") || line.hasPrefix("Link ") {
            stage = "Linking"
        } else if line.hasPrefix("CodeSign ") {
            stage = "Signing"
        } else if line.hasPrefix("ProcessInfoPlistFile ") || line.hasPrefix("CpResource ") || line.hasPrefix("CompileAssetCatalog") {
            stage = "Packaging"
        }
    }

    public var errors: [BuildIssue] { issues.filter { $0.severity == .error } }

    /// `path:line:column: error: message`, or a bare `error: message` from the tool itself.
    static func issue(in line: String) -> BuildIssue? {
        guard let severity = severity(in: line) else { return nil }
        let marker = ": \(severity.rawValue): "
        if let range = line.range(of: marker) {
            let location = String(line[line.startIndex..<range.lowerBound])
            let message = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            let parts = location.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count >= 3, let lineNumber = Int(parts[parts.count - 2]), let column = Int(parts[parts.count - 1]) {
                let file = parts[0..<(parts.count - 2)].joined(separator: ":")
                return BuildIssue(severity: severity, message: message, file: file, line: lineNumber, column: column)
            }
            if parts.count >= 2, let lineNumber = Int(parts[parts.count - 1]) {
                let file = parts[0..<(parts.count - 1)].joined(separator: ":")
                return BuildIssue(severity: severity, message: message, file: file, line: lineNumber, column: nil)
            }
            return BuildIssue(severity: severity, message: message)
        }
        let bare = "\(severity.rawValue): "
        if line.hasPrefix(bare) {
            return BuildIssue(severity: severity, message: String(line.dropFirst(bare.count)))
        }
        if line.hasPrefix("xcodebuild: \(bare)") {
            return BuildIssue(severity: severity, message: String(line.dropFirst("xcodebuild: ".count + bare.count)))
        }
        return nil
    }

    private static func severity(in line: String) -> BuildIssue.Severity? {
        if line.contains(" error: ") || line.hasPrefix("error: ") || line.hasPrefix("xcodebuild: error: ") { return .error }
        if line.contains(" warning: ") || line.hasPrefix("warning: ") { return .warning }
        return nil
    }
}
