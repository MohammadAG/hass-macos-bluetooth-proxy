import Foundation

struct Config: Codable {
    /// ESPHome node name (also the mDNS service name). Lowercase letters, digits and dashes.
    var name: String
    var friendlyName: String
    var port: UInt16
    /// Base64 of a 32-byte Noise pre-shared key. Empty disables encryption.
    var encryptionKey: String
    /// Let Home Assistant open GATT connections through this Mac.
    var activeConnections: Bool
    var maxConnections: Int
    /// Let Home Assistant switch the scanner to active mode (sends scan requests to devices).
    var allowActiveScan: Bool
    /// Scan actively from the start instead of waiting for Home Assistant to ask.
    var activeScan: Bool
    var verbose: Bool

    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacBluetoothProxy", isDirectory: true)
    }

    static var defaultURL: URL { directory.appendingPathComponent("config.json") }

    static func makeDefault(macSuffix: String) -> Config {
        var key = Data(count: 32)
        let status = key.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        precondition(status == errSecSuccess, "could not generate an encryption key")
        return Config(
            name: "mac-bluetooth-proxy-\(macSuffix)",
            friendlyName: "\(Host.current().localizedName ?? "Mac") Bluetooth Proxy",
            port: 6053,
            encryptionKey: key.base64EncodedString(),
            activeConnections: true,
            maxConnections: 5,
            allowActiveScan: true,
            activeScan: false,
            verbose: false)
    }

    /// Loads the config, creating it (with a fresh encryption key) on first run.
    static func load(from url: URL, macSuffix: String) throws -> Config {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(makeDefault(macSuffix: macSuffix))
            guard fm.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            Log.info("Created \(url.path)")
        }
        var config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: url))
        config.maxConnections = min(max(config.maxConnections, 1), 16)
        return config
    }

    func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    var psk: Data? {
        get throws {
            guard !encryptionKey.isEmpty else { return nil }
            guard let key = Data(base64Encoded: encryptionKey), key.count == 32 else {
                throw ConfigError.badEncryptionKey
            }
            return key
        }
    }

    enum ConfigError: Error, CustomStringConvertible {
        case badEncryptionKey
        var description: String { "encryptionKey must be base64 of exactly 32 bytes (or empty to disable encryption)" }
    }
}
