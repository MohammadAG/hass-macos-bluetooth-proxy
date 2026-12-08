import CryptoKit
import Foundation

/// Responder side of Noise_NNpsk0_25519_ChaChaPoly_SHA256, as used by the ESPHome native API.
struct NoiseResponder {
    enum NoiseError: Error {
        case badHandshake
        case decryptFailed
    }

    private struct Cipher {
        var key: SymmetricKey
        var counter: UInt64 = 0

        private mutating func nextNonce() throws -> ChaChaPoly.Nonce {
            var bytes = Data(count: 4)
            withUnsafeBytes(of: counter.littleEndian) { bytes.append(contentsOf: $0) }
            counter += 1
            return try ChaChaPoly.Nonce(data: bytes)
        }

        mutating func encrypt(_ plaintext: Data, ad: Data) throws -> Data {
            let box = try ChaChaPoly.seal(plaintext, using: key, nonce: nextNonce(), authenticating: ad)
            return box.ciphertext + box.tag
        }

        mutating func decrypt(_ ciphertext: Data, ad: Data) throws -> Data {
            guard ciphertext.count >= 16 else { throw NoiseError.decryptFailed }
            let box = try ChaChaPoly.SealedBox(
                nonce: nextNonce(),
                ciphertext: ciphertext.dropLast(16),
                tag: ciphertext.suffix(16))
            do {
                return try ChaChaPoly.open(box, using: key, authenticating: ad)
            } catch {
                throw NoiseError.decryptFailed
            }
        }
    }

    private var chainingKey: Data
    private var hash: Data
    private var handshakeCipher: Cipher?
    private var sendCipher: Cipher?
    private var receiveCipher: Cipher?

    var isEstablished: Bool { sendCipher != nil }

    init(psk: Data, prologue: Data) {
        let name = Data("Noise_NNpsk0_25519_ChaChaPoly_SHA256".utf8)
        hash = Data(SHA256.hash(data: name))
        chainingKey = hash
        mixHash(prologue)
        // psk0: the pre-shared key is mixed in before the first message.
        let out = hkdf(psk, outputs: 3)
        chainingKey = out[0]
        mixHash(out[1])
        handshakeCipher = Cipher(key: SymmetricKey(data: out[2]))
    }

    private func hkdf(_ input: Data, outputs: Int) -> [Data] {
        let tempKey = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: chainingKey))))
        var result: [Data] = []
        var previous = Data()
        for i in 1...outputs {
            previous = Data(HMAC<SHA256>.authenticationCode(for: previous + [UInt8(i)], using: tempKey))
            result.append(previous)
        }
        return result
    }

    private mutating func mixHash(_ data: Data) {
        hash = Data(SHA256.hash(data: hash + data))
    }

    private mutating func mixKey(_ input: Data) {
        let out = hkdf(input, outputs: 2)
        chainingKey = out[0]
        handshakeCipher = Cipher(key: SymmetricKey(data: out[1]))
    }

    /// Consumes the initiator's `-> psk, e` message and returns our `<- e, ee` reply.
    mutating func handshake(_ message: Data) throws -> Data {
        guard message.count >= 48, handshakeCipher != nil else { throw NoiseError.badHandshake }
        let remotePublic = Data(message.prefix(32))
        mixHash(remotePublic)
        mixKey(remotePublic)
        let ciphertext = Data(message.dropFirst(32))
        _ = try handshakeCipher!.decrypt(ciphertext, ad: hash)
        mixHash(ciphertext)

        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = ephemeral.publicKey.rawRepresentation
        mixHash(publicKey)
        mixKey(publicKey)
        let remoteKey: Curve25519.KeyAgreement.PublicKey
        do {
            remoteKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remotePublic)
        } catch {
            throw NoiseError.badHandshake
        }
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: remoteKey)
        mixKey(shared.withUnsafeBytes { Data($0) })
        let payload = try handshakeCipher!.encrypt(Data(), ad: hash)
        mixHash(payload)

        let keys = hkdf(Data(), outputs: 2)
        receiveCipher = Cipher(key: SymmetricKey(data: keys[0]))
        sendCipher = Cipher(key: SymmetricKey(data: keys[1]))
        handshakeCipher = nil
        return publicKey + payload
    }

    mutating func encrypt(_ plaintext: Data) throws -> Data {
        guard sendCipher != nil else { throw NoiseError.badHandshake }
        return try sendCipher!.encrypt(plaintext, ad: Data())
    }

    mutating func decrypt(_ ciphertext: Data) throws -> Data {
        guard receiveCipher != nil else { throw NoiseError.badHandshake }
        return try receiveCipher!.decrypt(ciphertext, ad: Data())
    }
}
