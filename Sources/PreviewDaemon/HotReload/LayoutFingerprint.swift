import Foundation

/// The parts of a Swift file that decide how its types sit in memory and how they are called:
/// stored properties, enum cases, type headers, and the overridable methods of a class that may
/// be subclassed. A file whose fingerprint did not change differs only in code, which a running
/// app can take; one that did change must be built again, because the client library does not
/// notice a class that grew a field and the app goes on drawing the old one.
public enum LayoutFingerprint {
    public static func of(_ source: String) -> Set<String> {
        var found = Set<String>()
        var stack: [Frame] = []
        var previousHeader: String?
        for raw in blanked(source).split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let top = stack.last
            if let top, case .type(let header) = top.kind, !top.isProtocol { record(line, in: top, header: header, into: &found) }
            var header = line.hasPrefix("{") ? (previousHeader ?? "") : ""
            var segment = ""
            for character in line {
                if character == "{" {
                    let text = header.isEmpty ? segment : header + " " + segment
                    let enclosing = stack.last
                    let opensType = (enclosing == nil || enclosing?.isType == true) && isTypeHeader(text)
                    let frame = opensType ? Frame.type(header: normalized(text), path: stack) : Frame.code
                    if opensType { found.insert("type|" + frame.path + "|" + frame.title) }
                    stack.append(frame)
                    header = ""
                    segment = ""
                } else if character == "}" {
                    if !stack.isEmpty { stack.removeLast() }
                    segment = ""
                } else {
                    segment.append(character)
                }
            }
            previousHeader = isTypeHeader(line) && !line.contains("{") ? line : nil
        }
        return found
    }

    struct Frame {
        enum Kind { case type(header: String), code }
        var kind: Kind
        var path: String
        var title: String

        var isType: Bool { if case .type = kind { return true } else { return false } }
        var isProtocol: Bool { title.hasPrefix("protocol ") || title.contains(" protocol ") }
        var isEnum: Bool { title.hasPrefix("enum ") || title.contains(" enum ") }
        var overridable: Bool {
            (title.hasPrefix("class ") || title.contains(" class ")) && !title.contains("final ")
        }

        static let code = Frame(kind: .code, path: "", title: "")

        static func type(header: String, path: [Frame]) -> Frame {
            Frame(kind: .type(header: header), path: path.map(\.title).filter { !$0.isEmpty }.joined(separator: ">"), title: header)
        }
    }

    private static let accessWords: Set<String> = ["private", "fileprivate", "internal", "public", "open", "package"]
    private static let memberWords: Set<String> = [
        "final", "override", "lazy", "weak", "unowned", "static", "class", "mutating", "nonmutating", "nonisolated",
        "required", "convenience", "dynamic", "optional", "indirect", "isolated", "borrowing", "consuming",
    ]

    private static func record(_ line: String, in frame: Frame, header: String, into found: inout Set<String>) {
        let beforeBrace = line.prefix { $0 != "{" && $0 != "}" }
        let words = beforeBrace.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        var index = 0
        var modifiers: [String] = []
        while index < words.count {
            let word = words[index]
            if word.hasPrefix("@") || accessWords.contains(word) || memberWords.contains(word) {
                if !accessWords.contains(word) { modifiers.append(word) }
                index += 1
            } else {
                break
            }
        }
        guard index < words.count else { return }
        let keyword = words[index]
        let rest = words[index...].joined(separator: " ")
        let typeLevel = modifiers.contains("static") || (modifiers.contains("class") && keyword != "class")
        let tag = frame.path.isEmpty ? frame.title : frame.path + ">" + frame.title
        switch keyword {
        case "let", "var":
            if typeLevel { return }
            let hasBody = line.contains("{")
            let assigned = rest.contains(" = ") || rest.contains("=")
            if hasBody && !assigned && !line.contains("didSet") && !line.contains("willSet") { return }
            found.insert("stored|" + tag + "|" + modifiers.joined(separator: " ") + "|" + storedSignature(rest))
        case "case":
            if frame.isEnum { found.insert("case|" + tag + "|" + normalized(rest)) }
        case "func", "init", "subscript":
            guard frame.overridable, !typeLevel, !accessModifiers(words).contains("private"),
                !accessModifiers(words).contains("fileprivate"), !modifiers.contains("final")
            else { return }
            found.insert("method|" + tag + "|" + normalized(rest))
        default:
            return
        }
    }

    private static func accessModifiers(_ words: [String]) -> Set<String> {
        Set(words.prefix { $0.hasPrefix("@") || accessWords.contains($0) || memberWords.contains($0) }.filter { accessWords.contains($0) })
    }

    /// The declaration without its initial value when it names a type, since a new default changes
    /// no layout. When the type is only implied by the value, what the value says about the type is
    /// kept: `UIColor(hex: 1)` and `UIColor(hex: 2)` are the same field, `0` and `0.5` are not.
    private static func storedSignature(_ declaration: String) -> String {
        guard let equals = declaration.range(of: "=") else { return normalized(declaration) }
        let before = String(declaration[declaration.startIndex..<equals.lowerBound])
        if before.contains(":") { return normalized(before) }
        return normalized(before) + " = " + initializerShape(String(declaration[equals.upperBound...]))
    }

    private static func initializerShape(_ text: String) -> String {
        let value = text.trimmingCharacters(in: .whitespaces)
        guard let first = value.first else { return "string" }
        if first.isNumber || (first == "-" && value.dropFirst().first?.isNumber == true) {
            let number = value.prefix { $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" || $0 == "x" || $0.isHexDigit }
            return number.contains(".") && !number.contains("x") ? "floating" : "integer"
        }
        let chain = value.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." }
        if value.dropFirst(chain.count).first == "(" && !chain.isEmpty && !chain.hasPrefix(".") { return String(chain) + "()" }
        if chain == "true" || chain == "false" { return "bool" }
        return normalized(value)
    }

    private static func isTypeHeader(_ text: String) -> Bool {
        let words = text.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_") }).map(String.init)
        guard let at = words.firstIndex(where: { ["class", "struct", "enum", "actor", "extension", "protocol"].contains($0) })
        else { return false }
        if at > 0 && ["func", "var", "let", "init", "case", "return"].contains(words[at - 1]) { return false }
        return !text.contains("(") || text.contains(":") || at == 0 || words.prefix(at).allSatisfy {
            accessWords.contains($0) || memberWords.contains($0) || $0.hasPrefix("@")
        }
    }

    private static func normalized(_ text: String) -> String {
        text.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
    }

    /// The source with comments and the insides of string literals turned into spaces, lines kept,
    /// so that a brace in a string or a note about a property is not read as code.
    static func blanked(_ source: String) -> String {
        enum Mode { case code, lineComment, blockComment(Int), string(hashes: Int, multiline: Bool) }
        var output = ""
        var mode = Mode.code
        let characters = Array(source)
        var index = 0
        func peek(_ offset: Int) -> Character? { index + offset < characters.count ? characters[index + offset] : nil }
        while index < characters.count {
            let character = characters[index]
            switch mode {
            case .code:
                if character == "/" && peek(1) == "/" {
                    mode = .lineComment
                    output += "  "
                    index += 2
                } else if character == "/" && peek(1) == "*" {
                    mode = .blockComment(1)
                    output += "  "
                    index += 2
                } else if character == "#" || character == "\"" {
                    var hashes = 0
                    var look = 0
                    while peek(look) == "#" {
                        hashes += 1
                        look += 1
                    }
                    if peek(look) == "\"" {
                        let multiline = peek(look + 1) == "\"" && peek(look + 2) == "\""
                        let width = look + (multiline ? 3 : 1)
                        output += String(repeating: " ", count: width)
                        index += width
                        mode = .string(hashes: hashes, multiline: multiline)
                    } else {
                        output.append(character)
                        index += 1
                    }
                } else {
                    output.append(character)
                    index += 1
                }
            case .lineComment:
                if character == "\n" {
                    mode = .code
                    output.append("\n")
                } else {
                    output.append(" ")
                }
                index += 1
            case .blockComment(let depth):
                if character == "/" && peek(1) == "*" {
                    mode = .blockComment(depth + 1)
                    output += "  "
                    index += 2
                } else if character == "*" && peek(1) == "/" {
                    mode = depth == 1 ? .code : .blockComment(depth - 1)
                    output += "  "
                    index += 2
                } else {
                    output.append(character == "\n" ? "\n" : " ")
                    index += 1
                }
            case .string(let hashes, let multiline):
                let closer = String(repeating: "\"", count: multiline ? 3 : 1) + String(repeating: "#", count: hashes)
                let slice = String(characters[index..<min(characters.count, index + closer.count)])
                if slice == closer {
                    output += String(repeating: " ", count: closer.count)
                    index += closer.count
                    mode = .code
                } else if character == "\\" && hashes == 0 {
                    output += peek(1) == "\n" ? " \n" : "  "
                    index += 2
                } else if character == "\n" && !multiline {
                    output.append("\n")
                    index += 1
                    mode = .code
                } else {
                    output.append(character == "\n" ? "\n" : " ")
                    index += 1
                }
            }
        }
        return output
    }
}
