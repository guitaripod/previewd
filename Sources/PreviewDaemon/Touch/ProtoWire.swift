import Foundation

/// The few pieces of the protobuf and gRPC wire formats that the companion's input call needs,
/// written by hand because pulling in a generator for four message types would cost more than it
/// saves.
struct ProtoWriter {
    private(set) var bytes: [UInt8] = []

    var data: Data { Data(bytes) }

    mutating func varint(field: Int, _ value: UInt64) {
        tag(field, wire: 0)
        appendVarint(value)
    }

    mutating func double(field: Int, _ value: Double) {
        tag(field, wire: 1)
        var bits = value.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { bytes.append(contentsOf: $0) }
    }

    mutating func message(field: Int, _ build: (inout ProtoWriter) -> Void) {
        var inner = ProtoWriter()
        build(&inner)
        tag(field, wire: 2)
        appendVarint(UInt64(inner.bytes.count))
        bytes.append(contentsOf: inner.bytes)
    }

    private mutating func tag(_ field: Int, wire: UInt64) {
        appendVarint(UInt64(field) << 3 | wire)
    }

    private mutating func appendVarint(_ value: UInt64) {
        var rest = value
        while rest >= 0x80 {
            bytes.append(UInt8(rest & 0x7F) | 0x80)
            rest >>= 7
        }
        bytes.append(UInt8(rest))
    }
}

enum GRPCFrame {
    /// One message in gRPC's envelope: a flag byte (never compressed here) and a four-byte
    /// big-endian length.
    static func wrap(_ message: Data) -> Data {
        var framed = Data([0])
        var length = UInt32(message.count).bigEndian
        withUnsafeBytes(of: &length) { framed.append(contentsOf: $0) }
        framed.append(message)
        return framed
    }
}

/// What a gRPC call came to, read from the trailers that end the response.
struct GRPCOutcome: Equatable {
    var status: Int
    var message: String

    var ok: Bool { status == 0 }

    /// curl prints headers and trailers together with `-D -`; the trailers are the last lines.
    static func parse(headers: String) -> GRPCOutcome? {
        var status: Int?
        var message = ""
        for line in headers.split(whereSeparator: \.isNewline) {
            let lowered = line.lowercased()
            if lowered.hasPrefix("grpc-status:") {
                status = Int(line.dropFirst("grpc-status:".count).trimmingCharacters(in: .whitespaces))
            } else if lowered.hasPrefix("grpc-message:") {
                message = String(line.dropFirst("grpc-message:".count)).trimmingCharacters(in: .whitespaces)
                    .removingPercentEncoding ?? ""
            }
        }
        return status.map { GRPCOutcome(status: $0, message: message) }
    }
}

/// Reads back the few fields of a response that the daemon needs; anything it does not know is
/// skipped by its length, as protobuf intends.
struct ProtoReader {
    struct Field {
        var number: Int
        var varint: UInt64?
        var double: Double?
        var bytes: Data?
    }

    static func fields(of data: Data) -> [Field] {
        var result: [Field] = []
        var index = data.startIndex
        func readVarint() -> UInt64? {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while index < data.endIndex, shift < 64 {
                let byte = data[index]
                index = data.index(after: index)
                value |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return value }
                shift += 7
            }
            return nil
        }
        while index < data.endIndex {
            guard let key = readVarint() else { break }
            let number = Int(key >> 3)
            switch key & 7 {
            case 0:
                guard let value = readVarint() else { return result }
                result.append(Field(number: number, varint: value))
            case 1:
                guard data.distance(from: index, to: data.endIndex) >= 8 else { return result }
                let bits = data[index..<data.index(index, offsetBy: 8)].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                index = data.index(index, offsetBy: 8)
                result.append(Field(number: number, double: Double(bitPattern: bits)))
            case 2:
                guard let length = readVarint(), data.distance(from: index, to: data.endIndex) >= Int(length) else { return result }
                let end = data.index(index, offsetBy: Int(length))
                result.append(Field(number: number, bytes: Data(data[index..<end])))
                index = end
            case 5:
                guard data.distance(from: index, to: data.endIndex) >= 4 else { return result }
                index = data.index(index, offsetBy: 4)
            default:
                return result
            }
        }
        return result
    }

    /// The payload of the first message in a gRPC response body.
    static func firstMessage(ofGRPC body: Data) -> Data? {
        guard body.count >= 5 else { return nil }
        let length = body[body.startIndex + 1..<body.startIndex + 5].reduce(0) { $0 << 8 | Int($1) }
        guard body.count >= 5 + length else { return nil }
        return Data(body[body.startIndex + 5..<body.startIndex + 5 + length])
    }
}
