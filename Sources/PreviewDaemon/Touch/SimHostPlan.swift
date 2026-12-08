import Foundation
import PreviewWire

/// What the host knows about its device, in the terms a touch needs: where the hinge is, how the
/// device is held, and which panel is lit. A missing hinge is unknown, not closed.
public struct SimHostState: Equatable, Sendable {
    public var hinge: Double?
    public var held: SimHostWire.Orientation
    public var lit: SimHostWire.Screen?

    public init(
        hinge: Double? = nil, held: SimHostWire.Orientation = .portrait, lit: SimHostWire.Screen? = nil
    ) {
        self.hinge = hinge
        self.held = held
        self.lit = lit
    }

    init(_ wire: SimHostWire.State) {
        hinge = wire.hinge
        held = wire.held
        lit = wire.lit
    }

    /// The panel a finger lands on. The host names the lit panel once SpringBoard has said; until
    /// then the hinge decides, and a device that has said nothing gets the main screen.
    func screenForTouch() -> SimHostWire.Screen {
        if let lit { return lit }
        guard let hinge, hinge.isFinite else { return .main }
        return hinge >= 90 ? .duoInner : .duoCover
    }
}

/// One message to the host, and how long to wait before sending it: a tap's release comes after
/// the press has been seen, and a swipe's moves are spaced over the seconds a hand asked for.
public struct SimHostStep: Equatable, Sendable {
    public var input: SimHostWire.Input
    public var pause: Double

    public init(_ input: SimHostWire.Input, pause: Double = 0) {
        self.input = input
        self.pause = pause
    }
}

/// Where a touch can go: the host takes it, or it is one of the buttons this Mac cannot prove on
/// the host and the idb companion stays the road for it.
public enum SimHostOutcome: Equatable, Sendable {
    case handled
    case companion
}

/// Turns what a person or an agent asked for into the messages simhost takes. It does no I/O, so
/// every rule about what is accepted can be tested without a host.
public enum SimHostPlan {
    public enum Route: Equatable, Sendable {
        case steps([SimHostStep])
        case companion
    }

    public static func route(for request: TouchRequest, state: SimHostState) throws -> Route {
        switch request.action {
        case .tap:
            let at = try point(x: request.x, y: request.y)
            let screen = state.screenForTouch()
            return .steps([
                SimHostStep(.touch(.down, x: at.x, y: at.y, screen: screen, edge: 0)),
                SimHostStep(.touch(.up, x: at.x, y: at.y, screen: screen, edge: 0), pause: TouchPlan.tapHold),
            ])
        case .began, .moved, .ended:
            let at = try point(x: request.x, y: request.y)
            let phase: SimHostWire.Phase = request.action == .began ? .down : request.action == .moved ? .move : .up
            return .steps([SimHostStep(.touch(phase, x: at.x, y: at.y, screen: state.screenForTouch(), edge: 0))])
        case .swipe:
            let from = try point(x: request.x, y: request.y)
            let to = try point(x: request.toX, y: request.toY)
            let seconds = request.seconds ?? TouchPlan.swipeSeconds
            guard seconds.isFinite, seconds > 0, seconds <= TouchPlan.longestSwipe else {
                throw TouchError.invalid("A swipe takes between 0 and \(Int(TouchPlan.longestSwipe)) seconds")
            }
            return .steps(drag(from: from, to: to, seconds: seconds, screen: state.screenForTouch()))
        case .text:
            guard let text = request.text, !text.isEmpty else { throw TouchError.invalid("There is no text to type") }
            guard text.count <= TouchPlan.longestText else {
                throw TouchError.invalid("Type at most \(TouchPlan.longestText) characters at a time")
            }
            guard HIDKeyboard.strokes(for: text) != nil else {
                throw TouchError.invalid("Only letters, digits and the symbols on a US keyboard can be typed")
            }
            return .steps([SimHostStep(.type(text))])
        case .key:
            let key = try key(named: request.key)
            return .steps([
                SimHostStep(.key(usage: key, down: true)), SimHostStep(.key(usage: key, down: false)),
            ])
        case .button:
            return try button(named: request.button?.lowercased())
        }
    }

    /// Folds the Duo over 180 ms, which is quick enough to feel like a hinge and slow enough for
    /// the screen to follow. An angle outside the hinge's travel is brought to its nearest end.
    public static func fold(degrees: Double) throws -> SimHostWire.Input {
        guard degrees.isFinite else { throw TouchError.invalid("The hinge angle is between 0 and 180 degrees") }
        return .fold(degrees: min(180, max(0, degrees)), milliseconds: 180)
    }

    /// The orientation names previewd takes, as the raw values simhost holds the device at.
    public static func orientation(_ value: String) throws -> SimHostWire.Input {
        switch value {
        case "portrait": return .orientation(.portrait)
        case "portraitUpsideDown", "upsideDown": return .orientation(.upsideDown)
        case "landscapeLeft": return .orientation(.landscapeLeft)
        case "landscapeRight": return .orientation(.landscapeRight)
        default:
            throw TouchError.invalid(
                "The orientations are portrait, portraitUpsideDown, landscapeLeft and landscapeRight")
        }
    }

    static func point(x: Double?, y: Double?) throws -> (x: Float, y: Float) {
        guard let x, let y, x.isFinite, y.isFinite else {
            throw TouchError.invalid("A position needs x and y between 0 and 1")
        }
        guard (0...1).contains(x), (0...1).contains(y) else {
            throw TouchError.invalid("A position has to be inside the picture: x and y between 0 and 1")
        }
        return (Float(x), Float(y))
    }

    static func key(named name: String?) throws -> UInt32 {
        guard let name, let code = HIDKeyboard.named(name) else {
            throw TouchError.invalid("The keys are return, delete, escape, tab, space and the four arrows")
        }
        return UInt32(code)
    }

    /// The buttons this Xcode's helper can prove are the volume pair and the lock and side buttons.
    /// Home, the switcher, Siri and play/pause were not proven on the host, so they keep the road
    /// that was proven for them instead of being guessed at.
    static func button(named name: String?) throws -> Route {
        switch name {
        case "volumeup", "volume-up", "volup":
            return .steps(press(page: 0x0C, usage: 0xE9))
        case "volumedown", "volume-down", "voldown":
            return .steps(press(page: 0x0C, usage: 0xEA))
        case "lock", "side":
            return .steps(press(page: 0x0C, usage: 0x30))
        case "home", "switcher", "appswitcher", "app switcher", "siri", "playpause", "play-pause":
            return .companion
        default:
            throw TouchError.invalid(
                "The buttons are home, switcher, lock, side, siri, volumeUp, volumeDown and playPause")
        }
    }

    static func press(page: UInt32, usage: UInt32) -> [SimHostStep] {
        [
            SimHostStep(.button(page: page, usage: usage, down: true)),
            SimHostStep(.button(page: page, usage: usage, down: false), pause: 0.05),
        ]
    }

    /// The finger goes down, is moved in steps at a frame's pace with a pause between them, and
    /// comes up where it ended. The step count is the same one the companion's drag uses, so a
    /// swipe feels the same on either road.
    static func drag(
        from: (x: Float, y: Float), to: (x: Float, y: Float), seconds: Double, screen: SimHostWire.Screen
    ) -> [SimHostStep] {
        let steps = min(TouchPlan.maxSteps, max(3, Int((seconds / TouchPlan.stepSeconds).rounded())))
        let pause = seconds / Double(steps)
        var path: [SimHostStep] = [SimHostStep(.touch(.down, x: from.x, y: from.y, screen: screen, edge: 0))]
        for step in 1...steps {
            let fraction = Float(step) / Float(steps)
            let x = from.x + (to.x - from.x) * fraction
            let y = from.y + (to.y - from.y) * fraction
            path.append(SimHostStep(.touch(.move, x: x, y: y, screen: screen, edge: 0), pause: pause))
        }
        path.append(SimHostStep(.touch(.up, x: to.x, y: to.y, screen: screen, edge: 0)))
        return path
    }
}
