import Foundation

/// One `swift-frontend` compile line Xcode logged for a single source file: the whole command,
/// split into words, ready to be run again for that file alone.
public struct FrontendCommand: Sendable, Equatable {
    public var primaryFile: String
    public var words: [String]

    public init(primaryFile: String, words: [String]) {
        self.primaryFile = primaryFile
        self.words = words
    }

    /// The `-sdk` the build used. It names the Xcode that built the app, which is not always the
    /// one `xcode-select` points at.
    public var sdk: String? {
        guard let index = words.firstIndex(of: "-sdk"), index + 1 < words.count else { return nil }
        return words[index + 1]
    }

    /// The toolchain that holds this command's compiler: everything before `/usr/bin/swift-frontend`.
    public var toolchain: String? {
        guard let executable = words.first, let range = executable.range(of: "/usr/bin/swift-frontend") else { return nil }
        return String(executable[executable.startIndex..<range.lowerBound])
    }
}

/// Reads the compile lines out of an xcodebuild log and turns one into the command that makes a
/// loadable library of a single edited file, the way InjectionLite does it.
public enum FrontendCommands {
    static let dropsWithValue: Set<String> = [
        "-o", "-emit-dependencies-path", "-emit-const-values-path", "-emit-reference-dependencies-path",
        "-serialize-diagnostics-path", "-index-unit-output-path", "-index-store-path",
        "-supplementary-output-file-map", "-pch-output-dir", "-clang-build-session-file",
    ]

    static let drops: Set<String> = ["-index-system-modules", "-validate-clang-modules-once", "-whole-module-optimization"]

    /// Every `-frontend -c` line with a `-primary-file`, keyed by that file. A line is found by its
    /// compiler path, because the log wraps each command in framing bytes that no one else reads.
    public static func parse(log text: String) -> [String: FrontendCommand] {
        var found: [String: FrontendCommand] = [:]
        let marker = "swift-frontend -frontend -c "
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            guard let hit = line.range(of: marker), line.contains(" -primary-file ") else { continue }
            var start = hit.lowerBound
            while start > line.startIndex {
                let before = line.index(before: start)
                if line[before] == "\"" { break }
                if line[before] == " " && (before == line.startIndex || line[line.index(before: before)] != "\\") { break }
                start = before
            }
            let words = ShellWords.split(String(line[start...]))
            guard let index = words.firstIndex(of: "-primary-file"), index + 1 < words.count else { continue }
            let primary = words[index + 1]
            if found[primary] == nil { found[primary] = FrontendCommand(primaryFile: primary, words: words) }
        }
        return found
    }

    /// The logged command with every output it wrote for the real build taken out, then one object
    /// file and the `INJECTING` condition put back.
    public static func compileWords(_ command: FrontendCommand, object: String) -> [String] {
        var kept: [String] = []
        var skipNext = false
        for word in command.words {
            if skipNext {
                skipNext = false
                continue
            }
            if dropsWithValue.contains(word) {
                skipNext = true
                continue
            }
            if drops.contains(word) { continue }
            kept.append(word)
        }
        return kept + ["-o", object, "-DINJECTING"]
    }

    /// The clang line that turns the object into a library the client can load, with symbols left
    /// for the running app to supply.
    public static func linkWords(
        command: FrontendCommand, arch: String, object: String, library: String
    ) -> [String]? {
        guard let toolchain = command.toolchain, let sdk = command.sdk else { return nil }
        return [
            toolchain + "/usr/bin/clang", "-arch", arch, "-Xlinker", "-dylib", "-isysroot", sdk,
            "-mios-simulator-version-min=9.0", "-L" + toolchain + "/usr/lib/swift/iphonesimulator",
            "-undefined", "dynamic_lookup", "-dead_strip", "-Xlinker", "-objc_abi_version", "-Xlinker", "2",
            "-Xlinker", "-interposable", "-fobjc-arc", "-fprofile-instr-generate", "-rpath", "/usr/lib/swift",
            "-rpath", toolchain + "/usr/lib/swift-5.5/iphonesimulator", object, "-o", library,
        ]
    }

    /// The first thing swift-frontend said was wrong, as a person would read it.
    public static func firstDiagnostic(in output: String) -> String? {
        for line in output.split(separator: "\n") {
            let text = String(line)
            if let issue = BuildLogReader.issue(in: text), issue.severity == .error {
                guard let file = issue.file else { return issue.message }
                let name = (file as NSString).lastPathComponent
                return "\(name)\(issue.line.map { ":\($0)" } ?? ""): \(issue.message)"
            }
        }
        return nil
    }

    /// The newest logs under a derived data folder, newest first.
    public static func logs(in derivedData: String, limit: Int = 8) -> [(path: String, modified: Date)] {
        let directory = (derivedData as NSString).appendingPathComponent("Logs/Build")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return [] }
        let stamped = names.filter { $0.hasSuffix(".xcactivitylog") }.compactMap { name -> (String, Date)? in
            let path = (directory as NSString).appendingPathComponent(name)
            guard let date = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
            else { return nil }
            return (path, date)
        }
        return Array(stamped.sorted { $0.1 > $1.1 }.prefix(limit)).map { (path: $0.0, modified: $0.1) }
    }

    public static func read(logAt path: String) async -> String? {
        guard let output = try? await ProcessRunner.run("/usr/bin/gunzip", ["-c", path], timeout: 60, outputLimit: 200_000_000),
            output.succeeded
        else { return nil }
        return String(decoding: output.stdout, as: UTF8.self)
    }
}

/// Splits a command line into words the way a POSIX shell does, which is how Xcode wrote it:
/// quotes group, and a backslash makes the next character an ordinary one.
public enum ShellWords {
    public static func split(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var inWord = false
        var quote: Character?
        var escaped = false
        for character in text {
            if escaped {
                current.append(character)
                escaped = false
                continue
            }
            if character == "\\" && quote != "'" {
                escaped = true
                inWord = true
                continue
            }
            if let open = quote {
                if character == open { quote = nil } else { current.append(character) }
                continue
            }
            if character == "'" || character == "\"" {
                quote = character
                inWord = true
                continue
            }
            if character == " " || character == "\t" {
                if inWord {
                    words.append(current)
                    current = ""
                    inWord = false
                }
                continue
            }
            current.append(character)
            inWord = true
        }
        if inWord { words.append(current) }
        return words
    }
}
