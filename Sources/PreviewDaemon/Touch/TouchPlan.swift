import Foundation
import PreviewWire

public enum TouchError: Error, Equatable, Sendable {
    case notLive
    case unavailable(String)
    case invalid(String)
    case failed(String)

    public var words: String {
        switch self {
        case .notLive: return "The app is not showing yet"
        case .unavailable(let reason), .invalid(let reason), .failed(let reason): return reason
        }
    }
}

/// How big the screen is in points, which is the unit the simulator's touch takes. The picture is
/// a scaled copy of the framebuffer, so the client speaks in fractions of it and the host turns
/// them into this.
public struct ScreenGeometry: Sendable, Equatable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    func point(x: Double?, y: Double?) throws -> (x: Double, y: Double) {
        guard let x, let y, x.isFinite, y.isFinite else { throw TouchError.invalid("A position needs x and y between 0 and 1") }
        guard (0...1).contains(x), (0...1).contains(y) else {
            throw TouchError.invalid("A position has to be inside the picture: x and y between 0 and 1")
        }
        return (min(x * width, width - 0.5), min(y * height, height - 0.5))
    }
}

/// Turns what a person or an agent asked for into the presses the simulator takes. It does no
/// I/O, so every rule about what is accepted can be tested without a Mac.
public enum TouchPlan {
    public static let tapHold = 0.045
    public static let swipeSeconds = 0.3
    public static let longestSwipe = 5.0
    public static let longestText = 500
    static let stepSeconds = 0.016
    static let maxSteps = 80

    static func events(for request: TouchRequest, screen: ScreenGeometry) throws -> [HIDEvent] {
        switch request.action {
        case .tap:
            let at = try screen.point(x: request.x, y: request.y)
            return [.touch(x: at.x, y: at.y, direction: .down), .delay(tapHold), .touch(x: at.x, y: at.y, direction: .up)]
        case .began, .moved, .ended:
            let at = try screen.point(x: request.x, y: request.y)
            return [.touch(x: at.x, y: at.y, direction: request.action == .ended ? .up : .down)]
        case .swipe:
            let from = try screen.point(x: request.x, y: request.y)
            let to = try screen.point(x: request.toX, y: request.toY)
            let seconds = request.seconds ?? swipeSeconds
            guard seconds.isFinite, seconds > 0, seconds <= longestSwipe else {
                throw TouchError.invalid("A swipe takes between 0 and \(Int(longestSwipe)) seconds")
            }
            return drag(from: from, to: to, seconds: seconds)
        case .text:
            guard let text = request.text, !text.isEmpty else { throw TouchError.invalid("There is no text to type") }
            guard text.count <= longestText else { throw TouchError.invalid("Type at most \(longestText) characters at a time") }
            guard let strokes = HIDKeyboard.strokes(for: text) else {
                throw TouchError.invalid("Only letters, digits and the symbols on a US keyboard can be typed")
            }
            return HIDKeyboard.events(for: strokes)
        case .key:
            guard let name = request.key, let code = HIDKeyboard.named(name) else {
                throw TouchError.invalid("The keys are return, delete, escape, tab, space and the four arrows")
            }
            return [.key(code, .down), .key(code, .up)]
        case .button:
            return try buttons(named: request.button?.lowercased())
        }
    }

    /// The hardware buttons a phone has, plus the switcher, which is the double press a hand makes
    /// on the Home button rather than a button of its own.
    static func buttons(named name: String?) throws -> [HIDEvent] {
        switch name {
        case "home": return [.button(.home, .down), .button(.home, .up)]
        case "switcher", "appswitcher", "app switcher": return press(.home) + [.delay(0.15)] + press(.home)
        case "lock": return press(.lock)
        case "side": return press(.side)
        case "siri": return press(.siri)
        case "volumeup", "volume-up", "volup": return press(.volumeUp)
        case "volumedown", "volume-down", "voldown": return press(.volumeDown)
        case "playpause", "play-pause": return press(.playPause)
        default:
            throw TouchError.invalid("The buttons are home, switcher, lock, side, siri, volumeUp, volumeDown and playPause")
        }
    }

    static func press(_ button: HIDButton) -> [HIDEvent] {
        [.button(button, .down), .delay(0.05), .button(button, .up)]
    }

    /// The companion's own swipe event ignores its duration on this release, so a drag is drawn
    /// here instead: the finger goes down, is moved a step at a time with a pause between the
    /// steps, and comes up where it ended. Frame-rate steps are as fine as a scroll view can use.
    static func drag(from: (x: Double, y: Double), to: (x: Double, y: Double), seconds: Double) -> [HIDEvent] {
        let steps = min(maxSteps, max(3, Int((seconds / stepSeconds).rounded())))
        var events: [HIDEvent] = [.touch(x: from.x, y: from.y, direction: .down)]
        for step in 1...steps {
            let fraction = Double(step) / Double(steps)
            events.append(.delay(seconds / Double(steps)))
            events.append(
                .touch(x: from.x + (to.x - from.x) * fraction, y: from.y + (to.y - from.y) * fraction, direction: .down))
        }
        events.append(.touch(x: to.x, y: to.y, direction: .up))
        return events
    }
}
