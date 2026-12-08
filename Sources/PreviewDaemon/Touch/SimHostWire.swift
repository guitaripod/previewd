import Foundation

/// simhost's protocol on its Unix socket: every message is a little-endian length that counts the
/// kind byte and the body, then the kind and the body. Strings are a length and UTF-8; points are
/// fractions from 0 to 1 with the origin at the top left.
public enum SimHostWire {
    public static let version: UInt16 = 1

    /// Which panel a touch is on.
    public enum Screen: UInt8, Sendable, Equatable {
        case main = 0
        case duoCover = 1
        case duoInner = 2
    }

    public enum Phase: UInt8, Sendable, Equatable {
        case down = 0
        case move = 1
        case up = 2
    }

    /// How the device is held, as SimulatorKit numbers it.
    public enum Orientation: UInt8, Sendable, Equatable {
        case portrait = 1
        case upsideDown = 2
        case landscapeLeft = 3
        case landscapeRight = 4
    }

    /// What a client asks the host to do.
    public enum Input: Equatable, Sendable {
        case touch(Phase, x: Float, y: Float, screen: Screen, edge: UInt8)
        case key(usage: UInt32, down: Bool)
        case type(String)
        case fold(degrees: Double, milliseconds: Double)
        case orientation(Orientation)
        case button(page: UInt32, usage: UInt32, down: Bool)
    }

    /// What the host knows about its device.
    public struct State: Equatable, Sendable {
        public var hinge: Double?
        public var held: Orientation
        public var lit: Screen?

        public init(hinge: Double? = nil, held: Orientation = .portrait, lit: Screen? = nil) {
            self.hinge = hinge
            self.held = held
            self.lit = lit
        }
    }

    /// A message from the host. The events other clients send are parsed only far enough to be
    /// skipped; this client has no use for them.
    public enum Message: Equatable, Sendable {
        case hello(version: UInt16, name: String)
        case welcome(version: UInt16, client: UInt32)
        case state(State)
        case other(kind: UInt8)
    }

    public static func encode(_ message: Message) -> Data {
        switch message {
        case .hello(let version, let name):
            return frame(kind: 0x01) {
                $0.u16(version)
                $0.string(name)
            }
        case .welcome(let version, let client):
            return frame(kind: 0x02) {
                $0.u16(version)
                $0.u32(client)
            }
        case .state(let state):
            return frame(kind: 0x30) {
                $0.f64(state.hinge ?? .nan)
                $0.u8(state.held.rawValue)
                $0.u8(state.lit?.rawValue ?? 0xFF)
            }
        case .other(let kind):
            return frame(kind: kind) { _ in }
        }
    }

    public static func encode(_ input: Input) -> Data {
        frame(kind: 0x10) { $0.input(input) }
    }

    public static func hello(name: String) -> Data {
        encode(.hello(version: version, name: name))
    }

    public static func input(_ input: Input) -> Data {
        encode(input)
    }

    private static func frame(kind: UInt8, _ body: (inout Writer) -> Void) -> Data {
        var writer = Writer()
        body(&writer)
        var data = Data()
        var length = UInt32(writer.data.count + 1).littleEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(kind)
        data.append(writer.data)
        return data
    }

    /// Splits a byte stream into messages. A message whose body cannot be read is still skipped by
    /// its length, so one unknown kind never hides the next message.
    public struct Reader: Sendable {
        private var pending = Data()

        public init() {}

        public mutating func read(_ bytes: Data) -> [Message] {
            pending.append(bytes)
            var messages: [Message] = []
            var offset = pending.startIndex
            while pending.endIndex - offset >= 4 {
                let length =
                    Int(pending[offset]) | Int(pending[offset + 1]) << 8 | Int(pending[offset + 2]) << 16
                    | Int(pending[offset + 3]) << 24
                guard length >= 1, length <= 1 << 20 else {
                    pending.removeAll()
                    return messages
                }
                guard pending.endIndex - offset >= 4 + length else { break }
                var body = Scanner(pending[(offset + 5)..<(offset + 4 + length)])
                messages.append(Self.decode(kind: pending[offset + 4], &body))
                offset += 4 + length
            }
            pending.removeSubrange(pending.startIndex..<offset)
            return messages
        }

        fileprivate static func decode(kind: UInt8, _ body: inout Scanner) -> Message {
            switch kind {
            case 0x01:
                guard let version = body.u16(), let name = body.string() else { return .other(kind: kind) }
                return .hello(version: version, name: name)
            case 0x02:
                guard let version = body.u16(), let client = body.u32() else { return .other(kind: kind) }
                return .welcome(version: version, client: client)
            case 0x30:
                guard let hinge = body.f64(), let held = body.u8(), let lit = body.u8() else {
                    return .other(kind: kind)
                }
                return .state(
                    State(
                        hinge: hinge.isNaN ? nil : hinge, held: Orientation(rawValue: held) ?? .portrait,
                        lit: Screen(rawValue: lit)))
            default:
                return .other(kind: kind)
            }
        }
    }
}

private struct Writer {
    var data = Data()

    mutating func u8(_ value: UInt8) { data.append(value) }

    mutating func u16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }

    mutating func u32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }

    mutating func f32(_ value: Float) { u32(value.bitPattern) }

    mutating func f64(_ value: Double) { withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) } }

    mutating func string(_ value: String) {
        let bytes = Data(value.utf8)
        u32(UInt32(bytes.count))
        data.append(bytes)
    }

    mutating func input(_ input: SimHostWire.Input) {
        switch input {
        case .touch(let phase, let x, let y, let screen, let edge):
            u8(1)
            u8(phase.rawValue)
            f32(x)
            f32(y)
            u8(screen.rawValue)
            u8(edge)
        case .key(let usage, let down):
            u8(3)
            u32(usage)
            u8(down ? 1 : 0)
        case .type(let text):
            u8(4)
            string(text)
        case .fold(let degrees, let milliseconds):
            u8(5)
            f64(degrees)
            f64(milliseconds)
        case .orientation(let orientation):
            u8(6)
            u8(orientation.rawValue)
        case .button(let page, let usage, let down):
            u8(7)
            u32(page)
            u32(usage)
            u8(down ? 1 : 0)
        }
    }
}

private struct Scanner {
    private var bytes: Data.SubSequence

    init(_ bytes: Data.SubSequence) {
        self.bytes = bytes
    }

    private mutating func take(_ count: Int) -> Data.SubSequence? {
        guard bytes.count >= count else { return nil }
        defer { bytes = bytes.dropFirst(count) }
        return bytes.prefix(count)
    }

    private mutating func integer<T: FixedWidthInteger>(_: T.Type) -> T? {
        take(MemoryLayout<T>.size).map { $0.reversed().reduce(T(0)) { $0 << 8 | T($1) } }
    }

    mutating func u8() -> UInt8? { integer(UInt8.self) }

    mutating func u16() -> UInt16? { integer(UInt16.self) }

    mutating func u32() -> UInt32? { integer(UInt32.self) }

    mutating func f64() -> Double? { integer(UInt64.self).map(Double.init(bitPattern:)) }

    mutating func string() -> String? {
        guard let count = u32(), count <= 1 << 20, let bytes = take(Int(count)) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }
}
