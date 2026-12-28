import Foundation
import CryptoKit
import Security

enum SecureCrypto {
    static func random(count: Int) throws -> Data {
        guard count >= 0, count <= SecureProtocol.maxPlaintextBytes else { throw SecureProtocolError.oversized }
        if count == 0 { return Data() }
        var bytes = Data(count: count)
        let result = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        guard result == errSecSuccess else { throw SecureProtocolError.authenticationFailed }
        return bytes
    }
    static func hash(_ value: Data) -> Data { Data(SHA256.hash(data: value)) }
    static func hmac(key: Data, data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }
    static func equal(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for (a, b) in zip(lhs, rhs) { difference |= a ^ b }
        return difference == 0
    }
    static func hkdf(_ input: Data, salt: Data = Data(), info: Data, count: Int = 32) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: input), salt: salt, info: info, outputByteCount: count)
            .withUnsafeBytes { Data($0) }
    }
    static func hkdf(_ input: SharedSecret, salt: Data, info: Data, count: Int = 32) -> Data {
        input.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: info, outputByteCount: count)
            .withUnsafeBytes { Data($0) }
    }
    static func validPublicKey(_ data: Data) -> Bool {
        data.count == 65 && data.first == 4 && (try? P256.Signing.PublicKey(x963Representation: data)) != nil
    }
    static func verify(publicKey: Data, signature: Data, transcript: Data) -> Bool {
        guard signature.count == 64, validPublicKey(publicKey),
              let key = try? P256.Signing.PublicKey(x963Representation: publicKey),
              let sig = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return false }
        return key.isValidSignature(sig, for: transcript)
    }
    static func encrypt(key: Data, nonce: Data, plaintext: Data, aad: Data) throws -> Data {
        guard key.count == 32, nonce.count == 12 else { throw SecureProtocolError.malformed }
        let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: nonce), authenticating: aad)
        // CryptoKit may return a Data slice whose startIndex is the nonce length.
        // Publish an owned, zero-based buffer at the protocol boundary.
        var result = Data()
        result.append(box.ciphertext); result.append(box.tag)
        return result
    }
    static func decrypt(key: Data, nonce: Data, ciphertext: Data, aad: Data) throws -> Data {
        guard key.count == 32, nonce.count == 12, ciphertext.count >= 16 else { throw SecureProtocolError.malformed }
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: ciphertext.dropLast(16), tag: ciphertext.suffix(16))
        do {
            return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
        } catch {
            // A failed tag is a security failure, never a transient network failure.
            throw SecureProtocolError.authenticationFailed
        }
    }
    static func nonce(prefix: Data, sequence: UInt64) throws -> Data {
        guard prefix.count == 4, sequence > 0, sequence <= SecureProtocol.maxSequence else { throw SecureProtocolError.invalidSequence }
        var w = CanonicalWriter(); w.uint64(sequence); return prefix + w.data
    }
}
