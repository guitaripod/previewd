import Foundation
import Testing

@testable import PreviewDaemon

@Suite struct FrontendCommandsTests {
    static func fixture() throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/frontend-lines.log")
        return try String(contentsOf: url, encoding: .utf8)
    }

    static let metrics = "/Users/marcus/pvtest/spike-inject/PN/Sources/Metrics.swift"

    @Test func findsOneCommandPerPrimaryFileAndSkipsTheRest() throws {
        let commands = FrontendCommands.parse(log: try Self.fixture())
        #expect(
            Set(commands.keys) == [
                Self.metrics, "/Users/marcus/pvtest/spike-inject/PN/Sources/SaveButton.swift",
                "/Users/marcus/pvtest/spike-inject/PN/Sources/NotesViewController.swift",
            ])
        let command = try #require(commands[Self.metrics])
        #expect(command.words.first?.hasSuffix("/usr/bin/swift-frontend") == true)
        #expect(command.words.contains("-primary-file"))
    }

    @Test func readsTheSDKAndToolchainFromTheLoggedLine() throws {
        let command = try #require(FrontendCommands.parse(log: try Self.fixture())[Self.metrics])
        #expect(command.sdk?.hasSuffix("/Platforms/iPhoneSimulator.platform/Developer/SDKs/iPhoneSimulator27.1.sdk") == true)
        #expect(
            command.toolchain
                == "/Applications/Xcode-27.1.0-Release.Candidate.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain")
    }

    @Test func compileWordsDropEveryOutputTheRealBuildWroteAndAddOneObject() throws {
        let command = try #require(FrontendCommands.parse(log: try Self.fixture())[Self.metrics])
        let words = FrontendCommands.compileWords(command, object: "/tmp/x.o")
        for dropped in FrontendCommands.dropsWithValue.union(FrontendCommands.drops).subtracting(["-o"]) {
            #expect(!words.contains(dropped))
        }
        #expect(words.filter { $0 == "-o" }.count == 1)
        #expect(Array(words.suffix(3)) == ["-o", "/tmp/x.o", "-DINJECTING"])
        #expect(!words.contains { $0.hasSuffix("Metrics.o") })
        #expect(words.contains("-primary-file"))
        #expect(words.contains("-sdk"))
        #expect(words.contains("-debug-info-format=dwarf"))
    }

    @Test func linkWordsUseTheLoggedToolchainAndTheClientsArchitecture() throws {
        let command = try #require(FrontendCommands.parse(log: try Self.fixture())[Self.metrics])
        let words = try #require(FrontendCommands.linkWords(command: command, arch: "arm64", object: "a.o", library: "b.dylib"))
        #expect(words.first?.hasSuffix("XcodeDefault.xctoolchain/usr/bin/clang") == true)
        #expect(words.contains("-interposable"))
        #expect(zip(words, words.dropFirst()).contains { $0 == "-arch" && $1 == "arm64" })
        #expect(Array(words.suffix(2)) == ["-o", "b.dylib"])
    }

    @Test func aCommandWithoutAnSDKCannotBeLinked() {
        let command = FrontendCommand(primaryFile: "/a.swift", words: ["/x/usr/bin/swift-frontend", "-frontend"])
        #expect(FrontendCommands.linkWords(command: command, arch: "arm64", object: "a.o", library: "b") == nil)
    }

    @Test func shellWordsHonourQuotesAndBackslashes() {
        #expect(ShellWords.split(#"a "b c" d\ e f\=g 'h i'"#) == ["a", "b c", "d e", "f=g", "h i"])
        #expect(ShellWords.split("  ") == [])
        #expect(ShellWords.split(#""" x"#) == ["", "x"])
    }

    @Test func aLineWithASpaceInThePathStillStartsAtTheCompiler() {
        let line = #"12"/Applications/Xcode\ Beta.app/Contents/Developer/Toolchains/X.xctoolchain/usr/bin/swift-frontend -frontend -c /p/A.swift -primary-file /p/B.swift -sdk /s"#
        let commands = FrontendCommands.parse(log: "junk\r" + line + "\rmore")
        #expect(commands["/p/B.swift"]?.words.first == "/Applications/Xcode Beta.app/Contents/Developer/Toolchains/X.xctoolchain/usr/bin/swift-frontend")
    }

    @Test func firstDiagnosticNamesTheFileLineAndMessage() {
        let output = """
            warning: something
            /Users/me/App/Sources/SaveButton.swift:48:12: error: cannot find 'cornerRadus' in scope
            /Users/me/App/Sources/SaveButton.swift:50:1: error: second
            """
        #expect(FrontendCommands.firstDiagnostic(in: output) == "SaveButton.swift:48: cannot find 'cornerRadus' in scope")
        #expect(FrontendCommands.firstDiagnostic(in: "all fine") == nil)
    }
}
