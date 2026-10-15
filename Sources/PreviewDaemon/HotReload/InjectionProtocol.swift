import Foundation

/// What the InjectionNext client says to its server. The wire is little-endian int32s and strings
/// that are an int32 length and then UTF-8; the first message is the protocol version and the
/// client's home directory, and everything after is a response code and its payload.
public enum ClientMessage: Sendable, Equatable {
    case hello(version: Int32, home: String)
    case platform(String, arch: String)
    case tmpPath(String)
    case executable(String)
    case projectRoot(String)
    case injected
    case failed
    case unhide
    case ignored(code: Int32)
}

public enum InjectionWire {
    public static let version: Int32 = 4001

    enum Response {
        static let platform: Int32 = 0
        static let injected: Int32 = 1
        static let failed: Int32 = 2
        static let tmpPath: Int32 = 3
        static let unhide: Int32 = 4
        static let projectRoot: Int32 = 5
        static let detail: Int32 = 6
        static let bazel: Int32 = 7
        static let executable: Int32 = 8
        static let screenshot: Int32 = 9
        static let touch: Int32 = 10
        static let replay: Int32 = 11
    }

    enum Command {
        static let log: Int32 = 0
        static let load: Int32 = 1
        static let xcodePath: Int32 = 3
    }

    public static func int(_ value: Int32) -> Data {
        var little = value.littleEndian
        return withUnsafeBytes(of: &little) { Data($0) }
    }

    public static func string(_ text: String) -> Data {
        let bytes = Data(text.utf8)
        return int(Int32(bytes.count)) + bytes
    }

    public static func load(_ path: String) -> Data { int(Command.load) + string(path) }
    public static func xcodePath(_ path: String) -> Data { int(Command.xcodePath) + string(path) }
    public static func log(_ text: String) -> Data { int(Command.log) + string(text) }
}

/// Turns the bytes a client sends, in whatever pieces they arrive, into messages. A message is
/// only taken once all of it is here, so a string cut in half by the network waits for the rest.
public struct ClientMessageDecoder: Sendable {
    public enum Failure: Error, Equatable {
        case unknownResponse(Int32)
        case wrongVersion(Int32)
        case badLength(Int32)
    }

    private var buffer = Data()
    private var greeted = false
    private static let longest: Int32 = 64_000_000

    public init() {}

    public mutating func feed(_ data: Data) throws -> [ClientMessage] {
        buffer.append(data)
        var messages: [ClientMessage] = []
        while true {
            var cursor = Cursor(data: buffer)
            guard let message = try read(&cursor) else { break }
            buffer.removeFirst(cursor.offset)
            messages.append(message)
        }
        return messages
    }

    private mutating func read(_ cursor: inout Cursor) throws -> ClientMessage? {
        if !greeted {
            guard let version = cursor.int(), let home = try cursor.string() else { return nil }
            guard version == InjectionWire.version else { throw Failure.wrongVersion(version) }
            greeted = true
            return .hello(version: version, home: home)
        }
        guard let code = cursor.int() else { return nil }
        switch code {
        case InjectionWire.Response.platform:
            guard let platform = try cursor.string(), let arch = try cursor.string() else { return nil }
            return .platform(platform, arch: arch)
        case InjectionWire.Response.tmpPath:
            return try cursor.string().map { .tmpPath($0) }
        case InjectionWire.Response.executable:
            return try cursor.string().map { .executable($0) }
        case InjectionWire.Response.projectRoot:
            return try cursor.string().map { .projectRoot($0) }
        case InjectionWire.Response.injected: return .injected
        case InjectionWire.Response.failed: return .failed
        case InjectionWire.Response.unhide: return .unhide
        case InjectionWire.Response.detail, InjectionWire.Response.bazel, InjectionWire.Response.touch,
            InjectionWire.Response.replay:
            return try cursor.string().map { _ in .ignored(code: code) }
        case InjectionWire.Response.screenshot:
            guard try cursor.string() != nil, let length = cursor.int() else { return nil }
            guard length >= 0, length <= Self.longest else { throw Failure.badLength(length) }
            return cursor.skip(Int(length)) ? .ignored(code: code) : nil
        default:
            throw Failure.unknownResponse(code)
        }
    }

    struct Cursor {
        let data: Data
        var offset = 0

        init(data: Data) {
            self.data = data
        }

        mutating func int() -> Int32? {
            guard data.count - offset >= 4 else { return nil }
            let start = data.startIndex + offset
            var value: UInt32 = 0
            for index in 0..<4 { value |= UInt32(data[start + index]) << (8 * UInt32(index)) }
            offset += 4
            return Int32(bitPattern: value)
        }

        mutating func string() throws -> String? {
            guard let length = int() else { return nil }
            guard length >= 0, length <= ClientMessageDecoder.longest else { throw Failure.badLength(length) }
            let start = data.startIndex + offset
            guard data.count - offset >= Int(length) else { return nil }
            offset += Int(length)
            return String(decoding: data[start..<(start + Int(length))], as: UTF8.self)
        }

        mutating func skip(_ count: Int) -> Bool {
            guard data.count - offset >= count else { return false }
            offset += count
            return true
        }
    }
}

/// Which simulator a client is running on, read from the home directory it reports: inside a
/// device set that path is `<set>/<UDID>/data/Containers/Data/Application/<app>`.
public enum SimulatorRouting {
    public static func udid(inHome home: String) -> String? {
        let parts = home.split(separator: "/").map(String.init)
        if let index = parts.firstIndex(of: "Containers"), index >= 2, parts[index - 1] == "data",
            isUUID(parts[index - 2])
        {
            return parts[index - 2].uppercased()
        }
        return parts.first(where: isUUID)?.uppercased()
    }

    static func isUUID(_ text: String) -> Bool {
        let lengths = [8, 4, 4, 4, 12]
        let pieces = text.split(separator: "-", omittingEmptySubsequences: false)
        guard pieces.count == 5 else { return false }
        for (piece, length) in zip(pieces, lengths) {
            guard piece.count == length, piece.allSatisfy(\.isHexDigit) else { return false }
        }
        return true
    }
}
