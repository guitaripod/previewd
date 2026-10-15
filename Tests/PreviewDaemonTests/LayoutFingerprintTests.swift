import Foundation
import Testing

@testable import PreviewDaemon

@Suite struct LayoutFingerprintTests {
    static let button = """
        import UIKit

        // a note with a { brace
        final class SaveButton: UIButton {
            private let flawed: Bool
            var title = "Save {"
            static let shared = SaveButton(flawed: false)

            init(flawed: Bool) {
                self.flawed = flawed
                let local = 3
                super.init(frame: .zero)
            }

            private var height: CGFloat { flawed ? 30 : Metrics.saveHeight }

            func install(in container: UIView) {
                var constraints: [Int] = []
                _ = constraints
            }
        }
        """

    static func same(_ edit: (String) -> String, in source: String = button) -> Bool {
        LayoutFingerprint.of(source) == LayoutFingerprint.of(edit(source))
    }

    @Test func editingABodyOrALiteralChangesNothing() {
        #expect(Self.same { $0.replacingOccurrences(of: "30 : Metrics", with: "44 : Metrics") })
        #expect(Self.same { $0.replacingOccurrences(of: "\"Save {\"", with: "\"Done }\"") })
        #expect(Self.same { $0.replacingOccurrences(of: "let local = 3", with: "let local = 3\n        let another = 4\n        var more = 5") })
        #expect(Self.same { $0.replacingOccurrences(of: "// a note with a { brace", with: "// another } note") })
    }

    @Test func aNewStoredPropertyIsAChange() {
        #expect(!Self.same { $0.replacingOccurrences(of: "    private let flawed: Bool", with: "    private let flawed: Bool\n    private let accent = UIColor.red") })
        #expect(!Self.same { $0.replacingOccurrences(of: "    private let flawed: Bool\n", with: "") })
        #expect(!Self.same { $0.replacingOccurrences(of: "var title = \"Save {\"", with: "var title = \"Save {\"\n    lazy var cache = [Int]()") })
        #expect(!Self.same { $0.replacingOccurrences(of: "private let flawed: Bool", with: "private let flawed: Int") })
        #expect(!Self.same { $0.replacingOccurrences(of: "var title = \"Save {\"", with: "var title = 5") })
    }

    @Test func aNewDefaultValueWithATypeIsNotAChange() {
        let source = "struct S {\n    var width: CGFloat = 10\n}"
        #expect(Self.same({ $0.replacingOccurrences(of: "= 10", with: "= 12") }, in: source))
    }

    @Test func aValueThatKeepsTheImpliedTypeIsNotAChange() {
        let source = "final class A {\n    private let accent = UIColor(hex: 0xE0457B)\n    var count = 5\n    var on = true\n    var name = \"a\"\n}"
        #expect(Self.same({ $0.replacingOccurrences(of: "0xE0457B", with: "0x2FA84F") }, in: source))
        #expect(Self.same({ $0.replacingOccurrences(of: "= 5", with: "= 7") }, in: source))
        #expect(Self.same({ $0.replacingOccurrences(of: "= true", with: "= false") }, in: source))
        #expect(Self.same({ $0.replacingOccurrences(of: "\"a\"", with: "\"b\"") }, in: source))
        #expect(!Self.same({ $0.replacingOccurrences(of: "= 5", with: "= 5.5") }, in: source))
        #expect(!Self.same({ $0.replacingOccurrences(of: "UIColor(hex", with: "UIImage(hex") }, in: source))
        #expect(!Self.same({ $0.replacingOccurrences(of: "= true", with: "= 1") }, in: source))
    }

    @Test func computedPropertiesStaticsAndMethodsOfAFinalClassAreNotAChange() {
        #expect(Self.same { $0.replacingOccurrences(of: "    func install", with: "    var doubled: Int { 2 }\n    static var count = 0\n    func helper() {}\n    func install") })
    }

    @Test func aChangedHeaderOrANewTypeIsAChange() {
        #expect(!Self.same { $0.replacingOccurrences(of: "final class SaveButton: UIButton", with: "final class SaveButton: UIButton, Sendable") })
        #expect(!Self.same { $0 + "\n\nstruct Extra {\n}\n" })
    }

    @Test func aClassThatMayBeSubclassedAlsoWatchesItsMethods() {
        let source = "class Base {\n    func draw() {}\n    private func hidden() {}\n}"
        #expect(!Self.same({ $0.replacingOccurrences(of: "    func draw() {}", with: "    func draw() {}\n    func more() {}") }, in: source))
        #expect(Self.same({ $0.replacingOccurrences(of: "func hidden() {}", with: "func hidden() { print(1) }\n    private func other() {}") }, in: source))
        #expect(Self.same({ $0.replacingOccurrences(of: "func draw() {}", with: "func draw() { print(1) }") }, in: source))
    }

    @Test func enumCasesAndStructFieldsAreLayout() {
        let source = "enum Mode {\n    case one\n    case two(Int)\n    func name() -> String {\n        switch self {\n        case .one: return \"1\"\n        case .two: return \"2\"\n        }\n    }\n}"
        #expect(!Self.same({ $0.replacingOccurrences(of: "    case one\n", with: "    case one\n    case three\n") }, in: source))
        #expect(Self.same({ $0.replacingOccurrences(of: "return \"1\"", with: "return \"uno\"") }, in: source))
    }

    @Test func aBraceOnItsOwnLineStillBelongsToTheTypeAbove() {
        let source = "final class A\n{\n    var x: Int = 0\n}"
        #expect(!Self.same({ $0.replacingOccurrences(of: "var x: Int = 0", with: "var x: Int = 0\n    var y: Int = 0") }, in: source))
    }

    @Test func protocolsExtensionsAndTheRealSampleBehave() {
        let source = "protocol P {\n    var name: String { get }\n}\nextension A: P {\n    var name: String { \"a\" }\n    func more() {}\n}"
        #expect(Self.same({ $0.replacingOccurrences(of: "func more() {}", with: "func more() { print(2) }\n    func other() {}") }, in: source))
    }
}
