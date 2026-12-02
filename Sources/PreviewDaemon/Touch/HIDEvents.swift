import Foundation

enum HIDDirection: UInt64, Sendable {
    case down = 0
    case up = 1
}

enum HIDButton: UInt64, Sendable {
    case applePay = 0
    case home = 1
    case lock = 2
    case side = 3
    case siri = 4
    case playPause = 5
    case volumeUp = 6
    case volumeDown = 7
}

/// One message of the companion's `hid` call: a press of a finger, a button or a key, or a pause
/// between them. A finger that moves is a run of presses at new positions.
enum HIDEvent: Sendable, Equatable {
    case touch(x: Double, y: Double, direction: HIDDirection)
    case button(HIDButton, HIDDirection)
    case key(UInt64, HIDDirection)
    case delay(Double)
    case hinge(Double)

    var encoded: Data {
        var event = ProtoWriter()
        switch self {
        case .touch(let x, let y, let direction):
            event.message(field: 1) { press in
                press.message(field: 1) { action in
                    action.message(field: 1) { touch in
                        touch.message(field: 1, Self.point(x, y))
                    }
                }
                Self.direction(&press, direction)
            }
        case .button(let button, let direction):
            event.message(field: 1) { press in
                press.message(field: 1) { action in
                    action.message(field: 2) { $0.varint(field: 1, button.rawValue) }
                }
                Self.direction(&press, direction)
            }
        case .key(let code, let direction):
            event.message(field: 1) { press in
                press.message(field: 1) { action in
                    action.message(field: 3) { $0.varint(field: 1, code) }
                }
                Self.direction(&press, direction)
            }
        case .delay(let seconds):
            event.message(field: 3) { $0.double(field: 1, seconds) }
        case .hinge(let angle):
            event.message(field: 8) { $0.double(field: 1, angle) }
        }
        return event.data
    }

    private static func point(_ x: Double, _ y: Double) -> (inout ProtoWriter) -> Void {
        { writer in
            writer.double(field: 1, x)
            writer.double(field: 2, y)
        }
    }

    private static func direction(_ writer: inout ProtoWriter, _ direction: HIDDirection) {
        if direction != .down { writer.varint(field: 2, direction.rawValue) }
    }

    static func body(_ events: [HIDEvent]) -> Data {
        events.reduce(into: Data()) { $0.append(GRPCFrame.wrap($1.encoded)) }
    }
}
