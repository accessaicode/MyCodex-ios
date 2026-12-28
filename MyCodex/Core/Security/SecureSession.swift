import Foundation
import CryptoKit

struct SecureSessionKeys: Sendable {
    let outbound: Data
    let inbound: Data
    let outboundPrefix: Data
    let inboundPrefix: Data
    let confirmation: Data
    static func derive(shared: SharedSecret, clientNonce: Data, serverNonce: Data, complete: Data) -> Self {
        derive(master: SecureCrypto.hkdf(shared, salt: SecureCrypto.hash(clientNonce + serverNonce), info: complete))
    }
    static func derive(master: Data) -> Self {
        func key(_ label: String, _ count: Int = 32) -> Data { SecureCrypto.hkdf(master, info: Data(label.utf8), count: count) }
        return Self(outbound: key("controller to host key"), inbound: key("host to controller key"),
                    outboundPrefix: key("controller to host nonce prefix", 4), inboundPrefix: key("host to controller nonce prefix", 4),
                    confirmation: key("session confirmation"))
    }
}

/// Value owned exclusively by the connection actor. No asynchronous work occurs while mutating
/// sequence/state. The actor must send returned frames in order and discard this value on failure.
struct SecureSession: Sendable {
    enum State: Equatable, Sendable { case awaitingHello, awaitingConfirmation, established, closed }
    enum Inbound: Sendable { case send(Data), established, payload(kind: String, data: Data) }
    private(set) var state: State = .awaitingHello
    private let route: WireRoute
    private let hostSigningPublicKey: Data
    private let hostAgreementPublicKey: Data
    private let hostKeyVersion: Int64
    private let client: SessionHello
    private var ephemeral: P256.KeyAgreement.PrivateKey?
    private var complete: Data?
    private var keys: SecureSessionKeys?
    private var inboundSequence: UInt64 = 0
    private var outboundSequence: UInt64 = 1

    static func begin(route: WireRoute, hostSigningPublicKey: Data, hostAgreementPublicKey: Data,
                      hostKeyVersion: Int64, deviceKeyVersion: Int64, bindingVersion: Int64, now: Int64,
                      sign: @Sendable (Data) async throws -> Data) async throws -> (session: Self, hello: Data) {
        try route.validate()
        guard hostKeyVersion > 0, deviceKeyVersion > 0, bindingVersion > 0,
              SecureCrypto.validPublicKey(hostSigningPublicKey), SecureCrypto.validPublicKey(hostAgreementPublicKey),
              hostSigningPublicKey != hostAgreementPublicKey else { throw SecureProtocolError.invalidKey }
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let unsigned = SessionHello(frameType: "session.client_hello", sessionId: SecureProtocol.encode(try SecureCrypto.random(count: 32)),
                                    route: route, direction: SecureProtocol.mobileDirection, bindingVersion: bindingVersion, keyVersion: deviceKeyVersion,
                                    ephemeralPublicKey: ephemeral.publicKey.x963Representation, nonce: try SecureCrypto.random(count: 32), createdAt: now, signature: Data())
        let signature = try await sign(unsigned.transcript)
        guard signature.count == 64 else { throw SecureProtocolError.invalidSignature }
        let client = unsigned.signed(signature)
        return (Self(route: route, hostSigningPublicKey: hostSigningPublicKey, hostAgreementPublicKey: hostAgreementPublicKey,
                     hostKeyVersion: hostKeyVersion, client: client, ephemeral: ephemeral), try client.encoded())
    }
    mutating func receive(_ data: Data) throws -> Inbound {
        do {
            switch try SecureFrame.parse(data) {
            case .hello(let hello): return try accept(hello)
            case .confirmation(let confirmation): return try accept(confirmation)
            case .envelope(let envelope): return try accept(envelope)
            }
        } catch {
            close(); throw error
        }
    }
    mutating func seal(_ plaintext: Data, now: Int64) throws -> Data {
        guard state == .established, let keys else { throw SecureProtocolError.invalidState }
        guard plaintext.count <= SecureProtocol.maxPlaintextBytes else { throw SecureProtocolError.oversized }
        do {
            let nonce = try SecureCrypto.nonce(prefix: keys.outboundPrefix, sequence: outboundSequence)
            let envelope = SecureEnvelope(sessionId: client.sessionId, route: route, direction: SecureProtocol.mobileDirection,
                                          kind: "rpc.request", messageId: "ios-message-" + UUID().uuidString.lowercased(),
                                          sequence: outboundSequence, createdAt: now, nonce: nonce, ciphertext: Data())
            let encrypted = try SecureCrypto.encrypt(key: keys.outbound, nonce: nonce, plaintext: plaintext, aad: envelope.aad)
            let encoded = try envelope.encrypted(encrypted).encoded()
            outboundSequence += 1
            return encoded
        } catch { close(); throw error }
    }
    mutating func close() { state = .closed; ephemeral = nil; keys = nil; complete = nil }
    private mutating func accept(_ hello: SessionHello) throws -> Inbound {
        guard state == .awaitingHello, hello.frameType == "session.server_hello", hello.sessionId == client.sessionId,
              hello.route == route, hello.direction == SecureProtocol.hostDirection, hello.bindingVersion == client.bindingVersion,
              hello.keyVersion == hostKeyVersion, hello.ephemeralPublicKey != hostAgreementPublicKey, let ephemeral else {
            throw SecureProtocolError.routeMismatch
        }
        let serverTranscript = client.transcript + CanonicalWriter.field(client.signature) + hello.transcript
        guard SecureCrypto.verify(publicKey: hostSigningPublicKey, signature: hello.signature, transcript: serverTranscript) else {
            throw SecureProtocolError.invalidSignature
        }
        let complete = serverTranscript + CanonicalWriter.field(hello.signature)
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: hello.ephemeralPublicKey))
        let keys = SecureSessionKeys.derive(shared: shared, clientNonce: client.nonce, serverNonce: hello.nonce, complete: complete)
        let mac = SecureCrypto.hmac(key: keys.confirmation, data: SessionConfirmation.transcript(complete: complete, role: SecureProtocol.mobileRole))
        let outgoing = SessionConfirmation(sessionId: client.sessionId, route: route, direction: SecureProtocol.mobileDirection,
                                           senderRole: SecureProtocol.mobileRole, confirmation: mac)
        self.complete = complete; self.keys = keys; self.ephemeral = nil; state = .awaitingConfirmation
        return .send(try outgoing.encoded())
    }
    private mutating func accept(_ confirmation: SessionConfirmation) throws -> Inbound {
        guard state == .awaitingConfirmation, confirmation.sessionId == client.sessionId, confirmation.route == route,
              confirmation.direction == SecureProtocol.hostDirection, confirmation.senderRole == SecureProtocol.hostRole, let keys, let complete else {
            throw SecureProtocolError.routeMismatch
        }
        let expected = SecureCrypto.hmac(key: keys.confirmation, data: SessionConfirmation.transcript(complete: complete, role: SecureProtocol.hostRole))
        guard SecureCrypto.equal(expected, confirmation.confirmation) else { throw SecureProtocolError.authenticationFailed }
        state = .established; self.complete = nil
        return .established
    }
    private mutating func accept(_ envelope: SecureEnvelope) throws -> Inbound {
        guard state == .established, envelope.sessionId == client.sessionId, envelope.route == route,
              envelope.direction == SecureProtocol.hostDirection, ["rpc.response", "event"].contains(envelope.kind), let keys else {
            throw SecureProtocolError.routeMismatch
        }
        guard envelope.sequence == inboundSequence + 1,
              try SecureCrypto.nonce(prefix: keys.inboundPrefix, sequence: envelope.sequence) == envelope.nonce else {
            throw SecureProtocolError.invalidSequence
        }
        let plaintext = try SecureCrypto.decrypt(key: keys.inbound, nonce: envelope.nonce, ciphertext: envelope.ciphertext, aad: envelope.aad)
        guard plaintext.count <= SecureProtocol.maxPlaintextBytes else { throw SecureProtocolError.oversized }
        inboundSequence = envelope.sequence
        return .payload(kind: envelope.kind, data: plaintext)
    }
}
