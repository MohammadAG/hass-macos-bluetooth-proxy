import Foundation

enum Log {
    static var verbose = false
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }()
    private static let lock = NSLock()

    static func info(_ message: @autoclosure () -> String) {
        write(message())
    }

    static func debug(_ message: @autoclosure () -> String) {
        if verbose { write(message()) }
    }

    private static func write(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        FileHandle.standardError.write(Data("\(formatter.string(from: Date())) \(message)\n".utf8))
    }
}

func formatMAC(_ address: UInt64) -> String {
    (0..<6).reversed().map { String(format: "%02X", UInt8((address >> (UInt64($0) * 8)) & 0xFF)) }.joined(separator: ":")
}

/// Finds the first aa:bb:cc:dd:ee:ff style address inside a string.
func parseMAC(_ text: String) -> UInt64? {
    let scalars = Array(text.utf8)
    func hex(_ c: UInt8) -> UInt64? {
        switch c {
        case 48...57: return UInt64(c - 48)
        case 65...70: return UInt64(c - 55)
        case 97...102: return UInt64(c - 87)
        default: return nil
        }
    }
    guard scalars.count >= 17 else { return nil }
    outer: for start in 0...(scalars.count - 17) {
        var value: UInt64 = 0
        for octet in 0..<6 {
            let i = start + octet * 3
            guard let hi = hex(scalars[i]), let lo = hex(scalars[i + 1]) else { continue outer }
            if octet < 5, scalars[i + 2] != 58, scalars[i + 2] != 45 { continue outer }
            value = value << 8 | hi << 4 | lo
        }
        return value
    }
    return nil
}
