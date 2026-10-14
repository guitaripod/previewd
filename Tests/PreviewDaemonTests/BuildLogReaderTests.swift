import Testing
import PreviewWire

@testable import PreviewDaemon

@Suite struct BuildLogReaderTests {
    @Test func swiftErrorCarriesFileLineColumnAndMessage() throws {
        var reader = BuildLogReader()
        reader.read(line: "/Users/me/App/Sources/SaveButton.swift:48:12: error: cannot find 'cornerRadus' in scope")
        let issue = try #require(reader.issues.first)
        #expect(reader.issues.count == 1)
        #expect(issue.severity == .error)
        #expect(issue.file == "/Users/me/App/Sources/SaveButton.swift")
        #expect(issue.line == 48)
        #expect(issue.column == 12)
        #expect(issue.message == "cannot find 'cornerRadus' in scope")
    }

    @Test func swiftWarningCarriesFileLineColumnAndMessage() throws {
        var reader = BuildLogReader()
        reader.read(line: "/Users/me/App/Sources/Feed.swift:7:3: warning: variable 'count' was never used")
        let issue = try #require(reader.issues.first)
        #expect(reader.issues.count == 1)
        #expect(issue.severity == .warning)
        #expect(issue.file == "/Users/me/App/Sources/Feed.swift")
        #expect(issue.line == 7)
        #expect(issue.column == 3)
        #expect(issue.message == "variable 'count' was never used")
        #expect(reader.errors.isEmpty)
    }

    @Test func identicalErrorPrintedTwiceIsKeptOnce() {
        var reader = BuildLogReader()
        let line = "/Users/me/App/Sources/SaveButton.swift:48:12: error: cannot find 'cornerRadus' in scope"
        reader.read(line: line)
        reader.read(line: line)
        #expect(reader.issues.count == 1)
        #expect(reader.errors.count == 1)
    }

    @Test func errorPathWithSpaceKeepsTheWholePath() throws {
        var reader = BuildLogReader()
        reader.read(line: "/Users/me/My App/Sources/Main View.swift:12:5: error: expected '}' in struct")
        let issue = try #require(reader.issues.first)
        #expect(issue.file == "/Users/me/My App/Sources/Main View.swift")
        #expect(issue.line == 12)
        #expect(issue.column == 5)
        #expect(issue.message == "expected '}' in struct")
    }

    @Test func bareToolErrorHasMessageAndNoLocation() throws {
        var reader = BuildLogReader()
        reader.read(line: "error: Unable to find a destination matching the provided destination specifier")
        let issue = try #require(reader.issues.first)
        #expect(issue.severity == .error)
        #expect(issue.message == "Unable to find a destination matching the provided destination specifier")
        #expect(issue.file == nil)
        #expect(issue.line == nil)
        #expect(issue.column == nil)
    }

    @Test func xcodebuildSchemeErrorKeepsItsMessageWithoutTheToolPrefix() throws {
        var reader = BuildLogReader()
        reader.read(line: "xcodebuild: error: The workspace named \"X\" does not contain a scheme named \"Y\".")
        let issue = try #require(reader.issues.first)
        #expect(issue.severity == .error)
        #expect(issue.message == "The workspace named \"X\" does not contain a scheme named \"Y\".")
        #expect(issue.file == nil)
        #expect(issue.line == nil)
    }

    @Test func buildFailedMarksFailureWithoutAnIssue() {
        var reader = BuildLogReader()
        reader.read(line: "** BUILD FAILED **")
        #expect(reader.failed)
        #expect(!reader.succeeded)
        #expect(reader.issues.isEmpty)
    }

    @Test func buildSucceededMarksSuccessWithoutAnIssue() {
        var reader = BuildLogReader()
        reader.read(line: "** BUILD SUCCEEDED **")
        #expect(reader.succeeded)
        #expect(!reader.failed)
        #expect(reader.issues.isEmpty)
    }

    @Test func compileLinesCountFilesAndSetCompilingStage() {
        var reader = BuildLogReader()
        reader.read(line: "CompileSwift normal arm64 /Users/me/App/Sources/A.swift")
        reader.read(line: "CompileSwift normal arm64 /Users/me/App/Sources/B.swift")
        reader.read(line: "SwiftCompile normal arm64 /Users/me/App/Sources/C.swift")
        reader.read(line: "CompileC normal arm64 /Users/me/App/Support/shim.c")
        #expect(reader.compiledFiles == 4)
        #expect(reader.stage == "Compiling")
    }

    @Test func linkLineSetsLinkingStage() {
        var reader = BuildLogReader()
        reader.read(line: "CompileSwift normal arm64 /Users/me/App/Sources/A.swift")
        reader.read(line: "Ld /Users/me/Library/Developer/Xcode/DerivedData/App/Build/Products/Debug-iphonesimulator/App.app/App normal arm64")
        #expect(reader.stage == "Linking")
        #expect(reader.compiledFiles == 1)
    }

    @Test func codeSignLineSetsSigningStage() {
        var reader = BuildLogReader()
        reader.read(line: "Ld /tmp/App normal arm64")
        reader.read(line: "CodeSign /tmp/App.app/App /tmp/App.app")
        #expect(reader.stage == "Signing")
    }

    @Test func plainLogLinesLeaveTheStageAlone() {
        var reader = BuildLogReader()
        reader.read(line: "CodeSign /tmp/App.app/App /tmp/App.app")
        reader.read(line: "    cd /Users/me/App")
        #expect(reader.stage == "Signing")
        #expect(reader.issues.isEmpty)
    }
}
