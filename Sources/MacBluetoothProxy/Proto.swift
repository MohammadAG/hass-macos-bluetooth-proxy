import Foundation

/// Minimal protobuf wire-format writer. Zero/empty values are skipped, as proto3 does.
struct ProtoWriter {
    private(set) var data = Data()

    static func varint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        while v >= 0x80 {
            out.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        out.append(UInt8(v))
        return out
    }

    private mutating func tag(_ field: Int, _ wire: UInt64) {
        data.append(ProtoWriter.varint(UInt64(field) << 3 | wire))
    }

    mutating func uint(_ field: Int, _ value: UInt64, force: Bool = false) {
        guard value != 0 || force else { return }
        tag(field, 0)
        data.append(ProtoWriter.varint(value))
    }

    mutating func bool(_ field: Int, _ value: Bool) {
        uint(field, value ? 1 : 0)
    }

    /// int32: negative values are sign-extended to 64 bits.
    mutating func int32(_ field: Int, _ value: Int32) {
        uint(field, UInt64(bitPattern: Int64(value)))
    }

    /// sint32: zigzag encoded.
    mutating func sint32(_ field: Int, _ value: Int32, force: Bool = false) {
        let zigzag = UInt32(bitPattern: (value << 1) ^ (value >> 31))
        uint(field, UInt64(zigzag), force: force)
    }

    mutating func bytes(_ field: Int, _ value: Data, force: Bool = false) {
        guard !value.isEmpty || force else { return }
        tag(field, 2)
        data.append(ProtoWriter.varint(UInt64(value.count)))
        data.append(value)
    }

    mutating func string(_ field: Int, _ value: String) {
        bytes(field, Data(value.utf8))
    }

    mutating func message(_ field: Int, _ build: (inout ProtoWriter) -> Void) {
        var inner = ProtoWriter()
        build(&inner)
        bytes(field, inner.data, force: true)
    }
}

/// Decoded protobuf message: last value wins per field (enough for the scalar-only requests we receive).
struct ProtoMessage {
    private var varints: [Int: UInt64] = [:]
    private var blobs: [Int: Data] = [:]

    init?(_ data: Data) {
        let bytes = [UInt8](data)
        var i = 0

        func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while i < bytes.count, shift < 64 {
                let b = bytes[i]
                i += 1
                result |= UInt64(b & 0x7F) << shift
                if b & 0x80 == 0 { return result }
                shift += 7
            }
            return nil
        }

        while i < bytes.count {
            guard let key = readVarint() else { return nil }
            let field = Int(key >> 3)
            switch key & 7 {
            case 0:
                guard let v = readVarint() else { return nil }
                varints[field] = v
            case 1:
                guard i + 8 <= bytes.count else { return nil }
                varints[field] = bytes[i..<i + 8].reversed().reduce(0) { $0 << 8 | UInt64($1) }
                i += 8
            case 2:
                guard let len = readVarint(), len <= UInt64(bytes.count - i) else { return nil }
                blobs[field] = Data(bytes[i..<i + Int(len)])
                i += Int(len)
            case 5:
                guard i + 4 <= bytes.count else { return nil }
                varints[field] = bytes[i..<i + 4].reversed().reduce(0) { $0 << 8 | UInt64($1) }
                i += 4
            default:
                return nil
            }
        }
    }

    func uint(_ field: Int) -> UInt64 { varints[field] ?? 0 }
    func bool(_ field: Int) -> Bool { uint(field) != 0 }
    func bytes(_ field: Int) -> Data { blobs[field] ?? Data() }
    func string(_ field: Int) -> String { String(decoding: bytes(field), as: UTF8.self) }
}
