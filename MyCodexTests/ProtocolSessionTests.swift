import CryptoKit
import Foundation
import XCTest
@testable import MyCodex

/// Controller-side secure-remote-v2 state machine against a synthetic host built from CryptoKit.
final class ProtocolSessionTests: XCTestCase, @unchecked Sendable {
    func testBidirectionalHandshakeEncryptionAndReplayClosesSession() async throws {
        var peer = try await ProtocolPeer.established()
        let outgoing = try peer.session.seal(Data("request".utf8), now: 1000)
        guard case .envelope(let envelope) = try SecureFrame.parse(outgoing) else { return XCTFail("Envelope") }
        XCTAssertEqual(envelope.sequence, 1)
        XCTAssertEqual(envelope.direction, "controller_to_host")
        XCTAssertEqual(envelope.kind, "rpc.request")
        XCTAssertEqual(envelope.nonce, V2Canon.nonce(prefix: peer.keys.controllerPrefix, sequence: 1))
        XCTAssertEqual(try V2Keys.open(key: peer.keys.controllerToHost, nonce: envelope.nonce, ciphertext: envelope.ciphertext, aad: envelope.aad),
                       Data("request".utf8))
        let second = try peer.session.seal(Data("next".utf8), now: 1001)
        guard case .envelope(let next) = try SecureFrame.parse(second) else { return XCTFail("Envelope") }
        XCTAssertEqual(next.sequence, 2)
        let incoming = try peer.inbound(sequence: 1)
        guard case .payload(let kind, let content) = try peer.session.receive(incoming) else { return XCTFail("Payload") }
        XCTAssertEqual(kind, "rpc.response"); XCTAssertEqual(content, Data("response".utf8))
        XCTAssertThrowsError(try peer.session.receive(incoming)) { XCTAssertEqual($0 as? SecureProtocolError, .invalidSequence) }
        XCTAssertEqual(peer.session.state, .closed)
        XCTAssertThrowsError(try peer.session.seal(Data(), now: 1000))
    }

    func testSkippedSequenceWrongRouteTagAndNonceCloseSession() async throws {
        for mode in ["skip", "route", "nonce", "tag"] {
            var peer = try await ProtocolPeer.established()
            let incoming = try peer.inbound(sequence: mode == "skip" ? 2 : 1, mutation: mode)
            XCTAssertThrowsError(try peer.session.receive(incoming), mode)
            XCTAssertEqual(peer.session.state, .closed, mode)
            XCTAssertThrowsError(try peer.session.seal(Data("after failure".utf8), now: 1000), mode)
        }
    }

    func testEarlyPayloadAndInvalidConfirmationNeverEstablish() async throws {
        var peer = try await ProtocolPeer.started()
        XCTAssertThrowsError(try peer.session.seal(Data("request".utf8), now: 1000))
        XCTAssertThrowsError(try peer.session.receive(peer.inbound(sequence: 1)))
        XCTAssertEqual(peer.session.state, .closed)
        peer = try await ProtocolPeer.started()
        _ = try peer.session.receive(peer.serverHello)
        XCTAssertEqual(peer.session.state, .awaitingConfirmation)
        XCTAssertThrowsError(try peer.session.seal(Data("request".utf8), now: 1000), "No payload before the host confirms")
        var bad = peer.confirmation
        bad[bad.count - 1] ^= 1
        XCTAssertThrowsError(try peer.session.receive(bad))
        XCTAssertEqual(peer.session.state, .closed)
    }

    func testControllerConfirmationUsesControllerRoleAndCannotBeReflected() async throws {
        var peer = try await ProtocolPeer.started()
        guard case .send(let sent) = try peer.session.receive(peer.serverHello) else { return XCTFail("Expected confirmation") }
        guard case .confirmation(let ours) = try SecureFrame.parse(sent) else { return XCTFail("Confirmation frame") }
        XCTAssertEqual(ours.senderRole, "controller")
        XCTAssertEqual(ours.direction, "controller_to_host")
        XCTAssertEqual(ours.confirmation, peer.keys.confirmationMAC(complete: peer.complete, role: "controller"))
        // Echoing the controller's own confirmation back must not establish the channel.
        XCTAssertThrowsError(try peer.session.receive(sent))
        XCTAssertEqual(peer.session.state, .closed)

        // A host frame that claims the controller role with a valid controller MAC is also rejected.
        peer = try await ProtocolPeer.started()
        _ = try peer.session.receive(peer.serverHello)
        let impostor = try SessionConfirmation(sessionId: peer.client.sessionId, route: peer.client.route, direction: "host_to_controller",
                                               senderRole: "controller", confirmation: peer.keys.confirmationMAC(complete: peer.complete, role: "controller")).encoded()
        XCTAssertThrowsError(try peer.session.receive(impostor)) { XCTAssertEqual($0 as? SecureProtocolError, .routeMismatch) }
        XCTAssertEqual(peer.session.state, .closed)
    }

    func testServerHelloMustMatchBindingKeyVersionAndPinnedHostKey() async throws {
        for mutation in ["bindingVersion", "keyVersion", "signer", "agreementReuse", "session"] {
            var peer = try await ProtocolPeer.started()
            let hello = try peer.serverHello(mutation: mutation)
            XCTAssertThrowsError(try peer.session.receive(hello), mutation)
            XCTAssertEqual(peer.session.state, .closed, mutation)
        }
    }

    func testFreshSessionUsesDistinctEphemeralKeysSessionAndNonce() async throws {
        let first = try await ProtocolPeer.started(), second = try await ProtocolPeer.started()
        XCTAssertNotEqual(first.client.ephemeralPublicKey, second.client.ephemeralPublicKey)
        XCTAssertNotEqual(first.client.sessionId, second.client.sessionId)
        XCTAssertNotEqual(first.client.nonce, second.client.nonce)
        XCTAssertEqual(first.client.frameType, "session.client_hello")
        XCTAssertEqual(first.client.direction, "controller_to_host")
    }

    func testBeginRejectsInvalidPinnedKeysVersionsAndNonRawSignatures() async throws {
        let host = TestHostKeys(), signer = P256.Signing.PrivateKey()
        let route = WireRoute(tenantId: TestIDs.make(), hostId: TestIDs.make(), deviceId: TestIDs.make())
        func begin(signing: Data = host.signingPublicKey, agreement: Data = host.agreementPublicKey, hostVersion: Int64 = 1,
                   deviceVersion: Int64 = 1, binding: Int64 = 1, der: Bool = false) async throws {
            _ = try await SecureSession.begin(route: route, hostSigningPublicKey: signing, hostAgreementPublicKey: agreement, hostKeyVersion: hostVersion,
                                              deviceKeyVersion: deviceVersion, bindingVersion: binding, now: 1000, sign: {
                let signature = try signer.signature(for: $0)
                return der ? signature.derRepresentation : signature.rawRepresentation
            })
        }
        for (name, attempt) in [("same keys", { try await begin(agreement: host.signingPublicKey) }),
                                ("zero key", { try await begin(signing: Data([4]) + Data(repeating: 0, count: 64)) }),
                                ("host version", { try await begin(hostVersion: 0) }),
                                ("device version", { try await begin(deviceVersion: 0) }),
                                ("binding version", { try await begin(binding: 0) })] as [(String, () async throws -> Void)] {
            do { try await attempt(); XCTFail(name) }
            catch { XCTAssertEqual(error as? SecureProtocolError, .invalidKey, name) }
        }
        do { try await begin(der: true); XCTFail("DER signatures are not the wire format") }
        catch { XCTAssertEqual(error as? SecureProtocolError, .invalidSignature) }
        let badRoute = WireRoute(tenantId: "not-a-uuid", hostId: TestIDs.make(), deviceId: TestIDs.make())
        do {
            _ = try await SecureSession.begin(route: badRoute, hostSigningPublicKey: host.signingPublicKey, hostAgreementPublicKey: host.agreementPublicKey,
                                              hostKeyVersion: 1, deviceKeyVersion: 1, bindingVersion: 1, now: 1000, sign: { try signer.signature(for: $0).rawRepresentation })
            XCTFail("Route identifiers must be UUIDs")
        } catch { XCTAssertEqual(error as? SecureProtocolError, .malformed) }
    }

    func testPlaintextLimitIsOneMebibyteInBothDirections() async throws {
        var peer = try await ProtocolPeer.established()
        XCTAssertThrowsError(try peer.session.seal(Data(count: SecureProtocol.maxPlaintextBytes + 1), now: 1000)) {
            XCTAssertEqual($0 as? SecureProtocolError, .oversized)
        }
        let largest = try peer.session.seal(Data(count: SecureProtocol.maxPlaintextBytes), now: 1000)
        XCTAssertLessThanOrEqual(largest.count, SecureProtocol.maxWireBytes)
        guard case .envelope(let envelope) = try SecureFrame.parse(largest) else { return XCTFail("Envelope") }
        XCTAssertEqual(envelope.ciphertext.count, SecureProtocol.maxPlaintextBytes + 16)
        // An inbound ciphertext one byte beyond the limit is refused before decryption.
        var fields = SecureFrame.common(frameType: "session.envelope", sessionId: peer.client.sessionId, route: peer.client.route, direction: "host_to_controller")
        fields["kind"] = .string("event"); fields["messageId"] = .string("oversized"); fields["sequence"] = .integer(1); fields["createdAt"] = .integer(1000)
        fields["payloadEncoding"] = .string("encrypted-json")
        fields["nonce"] = .string(SecureProtocol.encode(V2Canon.nonce(prefix: peer.keys.hostPrefix, sequence: 1)))
        fields["ciphertext"] = .string(SecureProtocol.encode(Data(count: SecureProtocol.maxCiphertextBytes + 1)))
        XCTAssertThrowsError(try SecureFrame.parse(SecurityObject(fields).encoded()))
        XCTAssertEqual(peer.session.state, .established, "A frame rejected by the parser never reached this session")
    }

    func testUnknownDuplicateNoncanonicalOversizedAndWrongVersionFramesRejected() throws {
        let vector = try ProtocolVector()
        let hello = try vector.hello("serverHello").encoded()
        let string = try XCTUnwrap(String(data: hello, encoding: .utf8))
        XCTAssertTrue(string.contains("\"protocolVersion\":2"))
        XCTAssertNoThrow(try SecureFrame.parse(hello))
        let versionOne = string.replacingOccurrences(of: "\"protocolVersion\":2", with: "\"protocolVersion\":1")
        XCTAssertThrowsError(try SecureFrame.parse(Data(versionOne.utf8)), "v1 frames are no longer accepted") {
            XCTAssertEqual($0 as? SecureProtocolError, .unsupportedVersion)
        }
        let versionThree = string.replacingOccurrences(of: "\"protocolVersion\":2", with: "\"protocolVersion\":3")
        XCTAssertThrowsError(try SecureFrame.parse(Data(versionThree.utf8))) { XCTAssertEqual($0 as? SecureProtocolError, .unsupportedVersion) }
        let malformed = [
            string.replacingOccurrences(of: "\"protocolVersion\":2", with: "\"protocolVersion\":2.0"),
            string.replacingOccurrences(of: "\"protocolVersion\":2", with: "\"protocolVersion\":\"2\""),
            string.replacingOccurrences(of: "\"protocolVersion\":2", with: "\"protocolVersion\":2,\"protocolVersion\":2"),
            string.replacingOccurrences(of: "session.server_hello", with: "session.future_hello"),
            string.replacingOccurrences(of: "host_to_controller", with: "windows_to_mobile"),
            string.replacingOccurrences(of: "host_to_controller", with: "host_to_linux"),
            string.replacingOccurrences(of: "\"keyVersion\":1", with: "\"keyVersion\":1,\"extra\":1")]
        for text in malformed { XCTAssertThrowsError(try SecureFrame.parse(Data(text.utf8)), text) }
        XCTAssertThrowsError(try SecureFrame.parse(Data(repeating: 32, count: SecureProtocol.maxWireBytes + 1)))
    }

    func testV1RoleLabelsAreRejected() throws {
        let vector = try ProtocolVector()
        for (frame, role, v1Role, v1Direction) in [("hostConfirmation", "host", "windows", "windows_to_mobile"),
                                                   ("controllerConfirmation", "controller", "android", "mobile_to_windows")] {
            let text = try XCTUnwrap(String(data: vector.frameJSON(frame), encoding: .utf8))
            XCTAssertNoThrow(try SecureFrame.parse(Data(text.utf8)))
            let oldRole = text.replacingOccurrences(of: "\"senderRole\":\"\(role)\"", with: "\"senderRole\":\"\(v1Role)\"")
            XCTAssertNotEqual(oldRole, text)
            XCTAssertThrowsError(try SecureFrame.parse(Data(oldRole.utf8)), v1Role)
            let direction = role == "host" ? "host_to_controller" : "controller_to_host"
            let oldDirection = text.replacingOccurrences(of: direction, with: v1Direction)
            XCTAssertThrowsError(try SecureFrame.parse(Data(oldDirection.utf8)), v1Direction)
        }
    }
}

/// A synthetic host for one handshake, with keys derived independently of the app.
private struct ProtocolPeer: Sendable {
    var session: SecureSession
    let client: SessionHello
    let host: TestHostKeys
    let ephemeral: P256.KeyAgreement.PrivateKey
    let serverNonce: Data
    let keys: V2Keys
    let complete: Data
    let serverHello: Data
    let confirmation: Data

    static func started() async throws -> Self {
        let signer = P256.Signing.PrivateKey(), host = TestHostKeys(), ephemeral = P256.KeyAgreement.PrivateKey()
        let route = WireRoute(tenantId: TestIDs.make(), hostId: TestIDs.make(), deviceId: TestIDs.make())
        let started = try await SecureSession.begin(route: route, hostSigningPublicKey: host.signingPublicKey, hostAgreementPublicKey: host.agreementPublicKey,
                                                    hostKeyVersion: 1, deviceKeyVersion: 1, bindingVersion: 1, now: 1000,
                                                    sign: { try signer.signature(for: $0).rawRepresentation })
        guard case .hello(let client) = try SecureFrame.parse(started.hello) else { throw SecureProtocolError.malformed }
        guard p256Verify(publicKey: signer.publicKey.x963Representation, signature: client.signature, message: client.transcript) else {
            throw SecureProtocolError.invalidSignature
        }
        let serverNonce = try SecureCrypto.random(count: 32)
        let unsigned = SessionHello(frameType: "session.server_hello", sessionId: client.sessionId, route: route, direction: "host_to_controller",
                                    bindingVersion: 1, keyVersion: 1, ephemeralPublicKey: ephemeral.publicKey.x963Representation,
                                    nonce: serverNonce, createdAt: 1000, signature: Data())
        let transcript = client.transcript + V2Canon.field(client.signature) + unsigned.transcript
        let server = try unsigned.signed(host.signing.signature(for: transcript).rawRepresentation)
        let complete = transcript + V2Canon.field(server.signature)
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: client.ephemeralPublicKey))
        let keys = V2Keys.derive(shared: shared, clientNonce: client.nonce, serverNonce: serverNonce, complete: complete)
        let confirmation = try SessionConfirmation(sessionId: client.sessionId, route: route, direction: "host_to_controller", senderRole: "host",
                                                   confirmation: keys.confirmationMAC(complete: complete, role: "host")).encoded()
        return Self(session: started.session, client: client, host: host, ephemeral: ephemeral, serverNonce: serverNonce, keys: keys,
                    complete: complete, serverHello: try server.encoded(), confirmation: confirmation)
    }

    static func established() async throws -> Self {
        var value = try await started()
        guard case .send(let confirmation) = try value.session.receive(value.serverHello) else { throw SecureProtocolError.invalidState }
        guard case .confirmation(let frame) = try SecureFrame.parse(confirmation), frame.senderRole == "controller",
              frame.confirmation == value.keys.confirmationMAC(complete: value.complete, role: "controller") else { throw SecureProtocolError.invalidState }
        guard case .established = try value.session.receive(value.confirmation) else { throw SecureProtocolError.invalidState }
        XCTAssertEqual(value.session.state, .established)
        return value
    }

    /// A server hello altered in one respect; each must be refused by the controller.
    func serverHello(mutation: String) throws -> Data {
        let signer = mutation == "signer" ? P256.Signing.PrivateKey() : host.signing
        let ephemeralKey = mutation == "agreementReuse" ? host.agreementPublicKey : ephemeral.publicKey.x963Representation
        let sessionId = mutation == "session" ? SecureProtocol.encode(try SecureCrypto.random(count: 32)) : client.sessionId
        let unsigned = SessionHello(frameType: "session.server_hello", sessionId: sessionId, route: client.route, direction: "host_to_controller",
                                    bindingVersion: mutation == "bindingVersion" ? 2 : 1, keyVersion: mutation == "keyVersion" ? 2 : 1,
                                    ephemeralPublicKey: ephemeralKey, nonce: serverNonce, createdAt: 1000, signature: Data())
        let transcript = client.transcript + V2Canon.field(client.signature) + unsigned.transcript
        return try unsigned.signed(signer.signature(for: transcript).rawRepresentation).encoded()
    }

    func inbound(sequence: UInt64, mutation: String = "") throws -> Data {
        let route = mutation == "route" ? WireRoute(tenantId: TestIDs.make(), hostId: client.route.hostId, deviceId: client.route.deviceId) : client.route
        var nonce = V2Canon.nonce(prefix: keys.hostPrefix, sequence: sequence)
        if mutation == "nonce" { nonce[0] ^= 1 }
        let envelope = SecureEnvelope(sessionId: client.sessionId, route: route, direction: "host_to_controller", kind: "rpc.response", messageId: "test-response",
                                      sequence: sequence, createdAt: 1000, nonce: nonce, ciphertext: Data())
        var encrypted = try V2Keys.seal(key: keys.hostToController, nonce: nonce, plaintext: Data("response".utf8), aad: envelope.aad)
        if mutation == "tag" { encrypted[encrypted.count - 1] ^= 1 }
        return try envelope.encrypted(encrypted).encoded()
    }
}
