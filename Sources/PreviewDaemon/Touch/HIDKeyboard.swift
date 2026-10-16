import Foundation

/// A US keyboard as the USB HID usage table numbers it, which is what the simulator's keyboard
/// takes. Text is typed the way hands type it: shift goes down, the key goes down and up, shift
/// comes up.
enum HIDKeyboard {
    static let shift: UInt64 = 225

    struct Stroke: Equatable {
        var code: UInt64
        var shifted: Bool
    }

    static func strokes(for text: String) -> [Stroke]? {
        var result: [Stroke] = []
        for character in text {
            guard let stroke = stroke(for: character) else { return nil }
            result.append(stroke)
        }
        return result
    }

    static func stroke(for character: Character) -> Stroke? {
        guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first,
            scalar.isASCII
        else { return nil }
        let value = scalar.value
        switch value {
        case 0x61...0x7A: return Stroke(code: UInt64(value - 0x61 + 4), shifted: false)
        case 0x41...0x5A: return Stroke(code: UInt64(value - 0x41 + 4), shifted: true)
        case 0x31...0x39: return Stroke(code: UInt64(value - 0x31 + 30), shifted: false)
        case 0x30: return Stroke(code: 39, shifted: false)
        case 0x0A, 0x0D: return Stroke(code: 40, shifted: false)
        case 0x09: return Stroke(code: 43, shifted: false)
        case 0x20: return Stroke(code: 44, shifted: false)
        default: break
        }
        if let plain = unshifted[character] { return Stroke(code: plain, shifted: false) }
        if let held = shiftedSymbols[character] { return Stroke(code: held, shifted: true) }
        return nil
    }

    private static let unshifted: [Character: UInt64] = [
        "-": 45, "=": 46, "[": 47, "]": 48, "\\": 49, ";": 51, "'": 52, "`": 53, ",": 54, ".": 55, "/": 56,
    ]

    private static let shiftedSymbols: [Character: UInt64] = [
        "!": 30, "@": 31, "#": 32, "$": 33, "%": 34, "^": 35, "&": 36, "*": 37, "(": 38, ")": 39,
        "_": 45, "+": 46, "{": 47, "}": 48, "|": 49, ":": 51, "\"": 52, "~": 53, "<": 54, ">": 55, "?": 56,
    ]

    /// Keys with a name rather than a character.
    static func named(_ name: String) -> UInt64? {
        switch name.lowercased() {
        case "return", "enter": return 40
        case "escape", "esc": return 41
        case "delete", "backspace": return 42
        case "tab": return 43
        case "space": return 44
        case "right": return 79
        case "left": return 80
        case "down": return 81
        case "up": return 82
        default: return nil
        }
    }

    static func events(for strokes: [Stroke]) -> [HIDEvent] {
        var events: [HIDEvent] = []
        for stroke in strokes {
            if stroke.shifted { events.append(.key(shift, .down)) }
            events.append(.key(stroke.code, .down))
            events.append(.key(stroke.code, .up))
            if stroke.shifted { events.append(.key(shift, .up)) }
        }
        return events
    }
}
