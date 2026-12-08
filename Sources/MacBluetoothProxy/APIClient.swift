import Foundation
import Network

/// One TCP connection from an ESPHome API client (Home Assistant).
final class APIClient: MessageSink {
    private enum Framing { case undecided, plaintext, noise }

    let id: Int
    private let connection: NWConnection
    private unowned let server: APIServer
    private var buffer = Data()
    private var framing: Framing = .undecided
    private var noise: NoiseResponder?
    private var noiseHelloSeen = false
    private var closed = false
    private var lastReceived = Date()
    private(set) var clientInfo = ""
    var subscribedToAdvertisements = false
    var subscribedToConnectionsFree = false

    init(id: Int, connection: NWConnection, server: APIServer) {
        self.id = id
        self.connection = connection
        self.server = server
    }

    var label: String { "client \(id)\(clientInfo.isEmpty ? "" : " (\(clientInfo))")" }
    var idleTime: TimeInterval { Date().timeIntervalSince(lastReceived) }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close(reason: "connection lost")
            default: break
            }
        }
        connection.start(queue: server.queue)
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.lastReceived = Date()
                self.buffer.append(data)
                self.processBuffer()
            }
            if isComplete || error != nil {
                self.close(reason: "closed by peer")
            } else {
                self.receive()
            }
        }
    }

    func close(reason: String) {
        guard !closed else { return }
        closed = true
        Log.info("\(label) disconnected: \(reason)")
        connection.stateUpdateHandler = nil
        connection.cancel()
        server.clientClosed(self)
    }

    private func closeAfterSending(_ data: Data, reason: String) {
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            self?.close(reason: reason)
        })
    }

    // MARK: - Framing

    private func processBuffer() {
        while !closed {
            if framing == .undecided {
                guard let first = buffer.first else { return }
                switch (first, server.psk) {
                case (0x00, nil):
                    framing = .plaintext
                case (0x01, .some):
                    framing = .noise
                case (0x00, .some):
                    // Plaintext client against an encrypted server: this reply makes the client ask for the key.
                    closeAfterSending(noiseFrame(Data([0x01]) + Data("Bad indicator byte".utf8)), reason: "client did not use encryption")
                    return
                default:
                    closeAfterSending(Data([0x00]), reason: "client used encryption but none is configured")
                    return
                }
            }
            let consumed = framing == .plaintext ? processPlaintextFrame() : processNoiseFrame()
            if !consumed { return }
        }
    }

    /// Plaintext frame: 0x00, varint payload length, varint message type, payload.
    private func processPlaintextFrame() -> Bool {
        let bytes = buffer
        var index = bytes.startIndex
        func varint() -> UInt64?? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while index < bytes.endIndex {
                let b = bytes[index]
                index += 1
                result |= UInt64(b & 0x7F) << shift
                if b & 0x80 == 0 { return .some(result) }
                shift += 7
                if shift > 35 { return .some(nil) }
            }
            return nil // need more data
        }
        guard index < bytes.endIndex else { return false }
        guard bytes[index] == 0x00 else {
            close(reason: "bad frame preamble")
            return false
        }
        index += 1
        guard let length = varint(), let type = varint() else { return false }
        guard let length, let type, length <= 1 << 20 else {
            close(reason: "bad frame header")
            return false
        }
        guard bytes.endIndex - index >= Int(length) else { return false }
        let payload = Data(bytes[index..<index + Int(length)])
        buffer = Data(bytes[(index + Int(length))...])
        handle(type: UInt32(type), payload: payload)
        return true
    }

    private func noiseFrame(_ payload: Data) -> Data {
        var out = Data([0x01, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
        out.append(payload)
        return out
    }

    /// Noise frame: 0x01, 16-bit big-endian length, payload.
    private func processNoiseFrame() -> Bool {
        guard buffer.count >= 3 else { return false }
        let bytes = buffer
        let start = bytes.startIndex
        guard bytes[start] == 0x01 else {
            close(reason: "bad noise frame preamble")
            return false
        }
        let length = Int(bytes[start + 1]) << 8 | Int(bytes[start + 2])
        guard bytes.count >= 3 + length else { return false }
        let payload = Data(bytes[(start + 3)..<(start + 3 + length)])
        buffer = Data(bytes[(start + 3 + length)...])

        if !noiseHelloSeen {
            // Client hello (normally empty). Its length and contents are part of the handshake prologue.
            noiseHelloSeen = true
            var prologue = Data("NoiseAPIInit".utf8)
            prologue.append(contentsOf: [UInt8(length >> 8), UInt8(length & 0xFF)])
            prologue.append(payload)
            noise = NoiseResponder(psk: server.psk!, prologue: prologue)
            var hello = Data([0x01])
            hello.append(Data(server.config.name.utf8))
            hello.append(0)
            hello.append(Data(server.identity.macAddress.utf8))
            hello.append(0)
            connection.send(content: noiseFrame(hello), completion: .idempotent)
            return true
        }
        if noise?.isEstablished != true {
            guard payload.first == 0x00 else {
                closeAfterSending(noiseFrame(Data([0x01]) + Data("Bad handshake packet len".utf8)), reason: "bad handshake")
                return false
            }
            do {
                let reply = try noise!.handshake(Data(payload.dropFirst()))
                connection.send(content: noiseFrame(Data([0x00]) + reply), completion: .idempotent)
            } catch {
                closeAfterSending(noiseFrame(Data([0x01]) + Data("Handshake MAC failure".utf8)), reason: "wrong encryption key")
                return false
            }
            return true
        }
        do {
            let message = [UInt8](try noise!.decrypt(payload))
            guard message.count >= 4 else {
                close(reason: "short encrypted message")
                return false
            }
            let type = UInt32(message[0]) << 8 | UInt32(message[1])
            let length = Int(message[2]) << 8 | Int(message[3])
            guard message.count >= 4 + length else {
                close(reason: "bad encrypted message length")
                return false
            }
            handle(type: type, payload: Data(message[4..<4 + length]))
        } catch {
            close(reason: "decryption failed")
            return false
        }
        return true
    }

    func send(_ type: UInt32, _ payload: Data) {
        guard !closed else { return }
        var frame: Data
        switch framing {
        case .plaintext:
            frame = Data([0x00])
            frame.append(ProtoWriter.varint(UInt64(payload.count)))
            frame.append(ProtoWriter.varint(UInt64(type)))
            frame.append(payload)
        case .noise:
            guard payload.count <= 0xFFFF - 4 - 16, noise?.isEstablished == true else {
                Log.info("\(label): dropping oversized or premature message \(type)")
                return
            }
            var message = Data([UInt8(type >> 8), UInt8(type & 0xFF), UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
            message.append(payload)
            guard let encrypted = try? noise!.encrypt(message) else {
                close(reason: "encryption failed")
                return
            }
            frame = noiseFrame(encrypted)
        case .undecided:
            return
        }
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.close(reason: "send failed") }
        })
    }

    // MARK: - Messages

    private func handle(type: UInt32, payload: Data) {
        guard let message = ProtoMessage(payload) else {
            close(reason: "malformed message \(type)")
            return
        }
        if type == Msg.helloRequest {
            clientInfo = message.string(1)
            Log.info("\(label) connected from \(connection.endpoint), API \(message.uint(2)).\(message.uint(3))")
        }
        server.handle(self, type: type, message: message)
    }
}
