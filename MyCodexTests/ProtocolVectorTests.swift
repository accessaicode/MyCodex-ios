import CryptoKit
import Foundation
import XCTest
@testable import MyCodex

/// Byte-for-byte checks against the official secure-remote-v2 vector shared with Android.
/// Expected values are rebuilt independently (CryptoKit plus `V2Canon`) and compared with both
/// the fixture and the app implementation.
final class ProtocolVectorTests: XCTestCase {
    func testProtocolConstantsAreVersionTwo() {
        XCTAssertEqual(SecureProtocol.version, 2)
        XCTAssertEqual(SecureProtocol.maxPlaintextBytes, 1_048_576)
        XCTAssertEqual(SecureProtocol.maxCiphertextBytes, 1_048_576 + 16)
        XCTAssertEqual([SecureProtocol.mobileRole, SecureProtocol.hostRole], ["controller", "host"])
        XCTAssertEqual([SecureProtocol.mobileDirection, SecureProtocol.hostDirection], ["controller_to_host", "host_to_controller"])
    }

    func testHelloTranscriptsMatchIndependentCanonicalEncoding() throws {
        let v = try ProtocolVector()
        XCTAssertEqual(try v.int("protocolVersion"), 2)
        for name in ["clientHello", "serverHello"] {
            let hello = try v.hello(name)
            XCTAssertEqual(hello.transcript, try v.helloTranscript(name), name)
            XCTAssertEqual(hello.transcript.prefix(28), V2Canon.string("MYCODEX-SESSION-HELLO-V2"), name)
        }
        let client = try v.hello("clientHello"), server = try v.hello("serverHello")
        XCTAssertEqual(client.direction, "controller_to_host")
        XCTAssertEqual(server.direction, "host_to_controller")
        let complete = try v.data("completeTranscript")
        XCTAssertEqual(complete, client.transcript + V2Canon.field(client.signature) + server.transcript + V2Canon.field(server.signature))
        XCTAssertEqual(complete, try v.helloTranscript("clientHello") + V2Canon.field(v.data("clientHello", "signature"))
                       + v.helloTranscript("serverHello") + V2Canon.field(v.data("serverHello", "signature")))
    }

    func testFixedHelloSignaturesVerifyWithControllerAndHostKeys() throws {
        let v = try ProtocolVector()
        let controller = try v.data("controllerSigningPublicKey"), host = try v.data("hostSigningPublicKey")
        let clientTranscript = try v.helloTranscript("clientHello")
        let clientSignature = try v.data("clientHello", "signature")
        let serverTranscript = try clientTranscript + V2Canon.field(clientSignature) + v.helloTranscript("serverHello")
        let serverSignature = try v.data("serverHello", "signature")
        XCTAssertTrue(p256Verify(publicKey: controller, signature: clientSignature, message: clientTranscript))
        XCTAssertTrue(p256Verify(publicKey: host, signature: serverSignature, message: serverTranscript))
        XCTAssertTrue(SecureCrypto.verify(publicKey: controller, signature: clientSignature, transcript: clientTranscript))
        XCTAssertTrue(SecureCrypto.verify(publicKey: host, signature: serverSignature, transcript: serverTranscript))
        // Each signature binds its signer and the exact transcript.
        XCTAssertFalse(SecureCrypto.verify(publicKey: host, signature: clientSignature, transcript: clientTranscript))
        XCTAssertFalse(SecureCrypto.verify(publicKey: controller, signature: serverSignature, transcript: serverTranscript))
        XCTAssertFalse(SecureCrypto.verify(publicKey: controller, signature: clientSignature, transcript: clientTranscript + Data([0])))
        XCTAssertFalse(SecureCrypto.verify(publicKey: host, signature: serverSignature, transcript: try v.helloTranscript("serverHello")))
    }

    func testEphemeralScalarsSharedSecretMasterAndDerivedKeys() throws {
        let v = try ProtocolVector()
        let controller = try v.scalarKey("controllerEphemeralTestScalar"), host = try v.scalarKey("hostEphemeralTestScalar")
        XCTAssertEqual(try v.int("controllerEphemeralTestScalar"), 7)
        XCTAssertEqual(try v.int("hostEphemeralTestScalar"), 6)
        XCTAssertEqual(controller.publicKey.x963Representation, try v.data("clientHello", "ephemeralPublicKey"))
        XCTAssertEqual(host.publicKey.x963Representation, try v.data("serverHello", "ephemeralPublicKey"))
        let fromController = try controller.sharedSecretFromKeyAgreement(with: host.publicKey)
        let fromHost = try host.sharedSecretFromKeyAgreement(with: controller.publicKey)
        XCTAssertEqual(fromController.withUnsafeBytes { Data($0) }, try v.data("ecdhSecret"))
        XCTAssertEqual(fromHost.withUnsafeBytes { Data($0) }, try v.data("ecdhSecret"))

        let clientNonce = try v.data("clientHello", "nonce"), serverNonce = try v.data("serverHello", "nonce")
        let complete = try v.data("completeTranscript")
        let expected = V2Keys.derive(shared: fromController, clientNonce: clientNonce, serverNonce: serverNonce, complete: complete)
        XCTAssertEqual(expected.master, try v.data("sessionMaster"))
        XCTAssertEqual(SecureCrypto.hkdf(fromController, salt: SecureCrypto.hash(clientNonce + serverNonce), info: complete), try v.data("sessionMaster"))

        let app = SecureSessionKeys.derive(shared: fromController, clientNonce: clientNonce, serverNonce: serverNonce, complete: complete)
        XCTAssertEqual(app.outbound, expected.controllerToHost)
        XCTAssertEqual(app.inbound, expected.hostToController)
        XCTAssertEqual(app.outboundPrefix, expected.controllerPrefix)
        XCTAssertEqual(app.inboundPrefix, expected.hostPrefix)
        XCTAssertEqual(app.confirmation, expected.confirmation)
        XCTAssertEqual(app.outboundPrefix.count, 4)
        XCTAssertNotEqual(app.outbound, app.inbound)
        // The fixture envelopes carry prefix || big-endian sequence 1 for each direction.
        XCTAssertEqual(try v.data("controllerEnvelope", "nonce"), V2Canon.nonce(prefix: expected.controllerPrefix, sequence: 1))
        XCTAssertEqual(try v.data("hostEnvelope", "nonce"), V2Canon.nonce(prefix: expected.hostPrefix, sequence: 1))
    }

    func testLeadingZeroSharedSecretKeepsAllThirtyTwoBytes() throws {
        let v = try ProtocolVector()
        let key = try P256.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 0, count: 31) + Data([92]))
        let peer = try P256.KeyAgreement.PublicKey(x963Representation: v.data("serverHello", "ephemeralPublicKey"))
        let shared = try key.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Data($0) }
        XCTAssertEqual(shared.count, 32)
        XCTAssertEqual(shared.first, 0)
        // Same value as Android `leadingZeroEcdhVectorUsesExactly32Bytes`.
        XCTAssertEqual(shared, try SecureProtocol.decode("AHW6jTQwSV_GieECS0jkj07E0u2l1bj4rXY32r8GXfM"))
    }

    func testBothConfirmationsMatchFixture() throws {
        let v = try ProtocolVector()
        let keys = try v.keys(), complete = try v.data("completeTranscript")
        for (frame, role, direction) in [("controllerConfirmation", "controller", "controller_to_host"), ("hostConfirmation", "host", "host_to_controller")] {
            guard case .confirmation(let parsed) = try SecureFrame.parse(v.frameJSON(frame)) else { return XCTFail(frame) }
            XCTAssertEqual(parsed.senderRole, role)
            XCTAssertEqual(parsed.direction, direction)
            XCTAssertEqual(SessionConfirmation.transcript(complete: complete, role: role), V2Canon.confirmation(complete: complete, role: role))
            XCTAssertEqual(keys.confirmationMAC(complete: complete, role: role), parsed.confirmation, frame)
            XCTAssertEqual(SecureCrypto.hmac(key: keys.confirmation, data: SessionConfirmation.transcript(complete: complete, role: role)), parsed.confirmation)
        }
        // The two roles never produce interchangeable confirmations.
        XCTAssertNotEqual(try v.data("controllerConfirmation", "confirmation"), try v.data("hostConfirmation", "confirmation"))
    }

    func testBothEnvelopesAADNonceAndCiphertextInBothDirections() throws {
        let v = try ProtocolVector()
        let keys = try v.keys()
        let cases = [("controllerEnvelope", "controllerPlaintext", keys.controllerToHost, keys.controllerPrefix),
                     ("hostEnvelope", "hostPlaintext", keys.hostToController, keys.hostPrefix)]
        for (frame, plaintextName, key, prefix) in cases {
            guard case .envelope(let envelope) = try SecureFrame.parse(v.frameJSON(frame)) else { return XCTFail(frame) }
            let expectedAAD = try v.envelopeAAD(frame)
            XCTAssertEqual(envelope.aad, expectedAAD, frame)
            XCTAssertEqual(envelope.sequence, 1)
            XCTAssertEqual(envelope.nonce, try SecureCrypto.nonce(prefix: prefix, sequence: 1))
            let plaintext = Data(try v.string(plaintextName).utf8)
            let ciphertext = try v.data(frame, "ciphertext")
            XCTAssertEqual(try V2Keys.seal(key: key, nonce: envelope.nonce, plaintext: plaintext, aad: expectedAAD), ciphertext, frame)
            XCTAssertEqual(try SecureCrypto.encrypt(key: key, nonce: envelope.nonce, plaintext: plaintext, aad: envelope.aad), ciphertext, frame)
            XCTAssertEqual(try SecureCrypto.decrypt(key: key, nonce: envelope.nonce, ciphertext: ciphertext, aad: envelope.aad), plaintext, frame)
            XCTAssertEqual(try V2Keys.open(key: key, nonce: envelope.nonce, ciphertext: ciphertext, aad: expectedAAD), plaintext)
            var tampered = ciphertext; tampered[tampered.index(before: tampered.endIndex)] ^= 1
            XCTAssertThrowsError(try SecureCrypto.decrypt(key: key, nonce: envelope.nonce, ciphertext: tampered, aad: envelope.aad)) {
                XCTAssertEqual($0 as? SecureProtocolError, .authenticationFailed)
            }
            XCTAssertThrowsError(try SecureCrypto.decrypt(key: key, nonce: envelope.nonce, ciphertext: ciphertext, aad: envelope.aad + Data([0])))
        }
        // Keys are direction-specific: the host key cannot open the controller envelope.
        guard case .envelope(let controller) = try SecureFrame.parse(v.frameJSON("controllerEnvelope")) else { return XCTFail() }
        XCTAssertThrowsError(try SecureCrypto.decrypt(key: keys.hostToController, nonce: controller.nonce, ciphertext: controller.ciphertext, aad: controller.aad))
    }

    func testEveryFixtureFrameParsesAndReserializesByteForByte() throws {
        let v = try ProtocolVector()
        for name in ["clientHello", "serverHello", "controllerConfirmation", "hostConfirmation", "controllerEnvelope", "hostEnvelope"] {
            let canonical = try v.frameJSON(name)
            let encoded: Data
            switch try SecureFrame.parse(canonical) {
            case .hello(let hello): encoded = try hello.encoded()
            case .confirmation(let confirmation): encoded = try confirmation.encoded()
            case .envelope(let envelope): encoded = try envelope.encoded()
            }
            XCTAssertEqual(encoded, canonical, name)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? NSDictionary)
            XCTAssertEqual(object, try v.object(name) as NSDictionary, name)
        }
    }

    func testStrictJSONBase64AndCanonicalBounds() throws {
        let bytes = Data([0x00, 0x01, 0xfe, 0xff])
        XCTAssertEqual(SecureProtocol.encode(bytes), "AAH-_w")
        XCTAssertEqual(try SecureProtocol.decode("AAH-_w"), bytes)
        for input in ["AAH-_w==", "AAH+/w", "AA==", "+w", "/w", "AB", "A", " AA", "ＡＡ"] { XCTAssertThrowsError(try SecureProtocol.decode(input), input) }
        XCTAssertEqual(try SecureProtocol.decode("_w"), Data([255]))
        for input in ["{\"a\":1,\"a\":2}", "{\"a\":1,\"\\u0061\":2}", "{\"a\":01}", "{\"a\":-0}", "{\"a\":1.0}", "{\"a\":1e0}", "{\"a\":true}", "{\"a\":9223372036854775808}", "{\"a\":\"\\uD800\"}", "{\"a\":1}x"] {
            XCTAssertThrowsError(try SecurityObject.parse(Data(input.utf8)), input)
        }
        XCTAssertThrowsError(try SecurityObject.parse(Data([123, 34, 255, 34, 58, 49, 125])))
        XCTAssertThrowsError(try SecurityObject.parse(Data("{\"a\":{\"b\":{}}}".utf8), depth: 2))
        var slicedWriter = CanonicalWriter(); slicedWriter.int64(42); slicedWriter.string("切片")
        let padded = Data([0, 0]) + slicedWriter.data
        var slicedReader = CanonicalReader(data: padded.dropFirst(2))
        XCTAssertEqual(try slicedReader.int64(), 42)
        XCTAssertEqual(try slicedReader.string(), "切片")
        XCTAssertNoThrow(try slicedReader.finish())
        var truncated = CanonicalReader(data: Data([255, 255, 255, 255]))
        XCTAssertThrowsError(try truncated.bytes(max: 1024))
        XCTAssertThrowsError(try SecureCrypto.nonce(prefix: Data(repeating: 0, count: 4), sequence: 0))
        XCTAssertThrowsError(try SecureCrypto.nonce(prefix: Data(repeating: 0, count: 4), sequence: UInt64(UInt32.max) + 1))
        XCTAssertFalse(SecureCrypto.validPublicKey(Data(repeating: 0, count: 65)))
    }

    func testRawSignatureVerificationFailsClosed() throws {
        let key = P256.Signing.PrivateKey()
        let message = Data("生产签名只要求合法 raw64".utf8)
        let signature = try key.signature(for: message)
        let publicKey = key.publicKey.x963Representation
        XCTAssertEqual(signature.rawRepresentation.count, 64)
        XCTAssertTrue(SecureCrypto.verify(publicKey: publicKey, signature: signature.rawRepresentation, transcript: message))
        XCTAssertFalse(SecureCrypto.verify(publicKey: publicKey, signature: signature.derRepresentation, transcript: message))
        XCTAssertFalse(SecureCrypto.verify(publicKey: publicKey, signature: signature.rawRepresentation.prefix(63), transcript: message))
        XCTAssertFalse(SecureCrypto.verify(publicKey: publicKey, signature: signature.rawRepresentation + Data([0]), transcript: message))
        var flipped = signature.rawRepresentation; flipped[flipped.startIndex] ^= 1
        XCTAssertFalse(SecureCrypto.verify(publicKey: publicKey, signature: flipped, transcript: message))
        XCTAssertFalse(SecureCrypto.verify(publicKey: Data([4]) + Data(repeating: 0, count: 64), signature: signature.rawRepresentation, transcript: message))
    }
}

/// Reads `ProtocolFixtures/secure-remote-v2.json` from the test bundle.
struct ProtocolVector {
    let root: [String: Any]

    init() throws {
        let bundle = Bundle(for: ProtocolVectorTests.self)
        let url = try XCTUnwrap(bundle.url(forResource: "secure-remote-v2", withExtension: "json")
            ?? bundle.url(forResource: "secure-remote-v2", withExtension: "json", subdirectory: "ProtocolFixtures"))
        root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func value(_ path: [String]) throws -> Any {
        var current: Any = root
        for key in path { current = try XCTUnwrap((current as? [String: Any])?[key], path.joined(separator: ".")) }
        return current
    }
    func object(_ path: String...) throws -> [String: Any] { try XCTUnwrap(value(path) as? [String: Any]) }
    func string(_ path: String...) throws -> String { try XCTUnwrap(value(path) as? String) }
    func int(_ path: String...) throws -> Int64 { try XCTUnwrap(value(path) as? NSNumber).int64Value }
    func data(_ path: String...) throws -> Data { try SecureProtocol.decode(XCTUnwrap(value(path) as? String)) }

    /// The frame exactly as the app serializes security JSON: sorted keys, no escaped slashes.
    func frameJSON(_ name: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: object(name), options: [.sortedKeys, .withoutEscapingSlashes])
    }

    func route(_ frame: String) throws -> WireRoute {
        try WireRoute(tenantId: string(frame, "tenantId"), hostId: string(frame, "hostId"), deviceId: string(frame, "deviceId"))
    }

    /// Hello built field by field from the fixture, without the app's frame parser.
    func hello(_ name: String) throws -> SessionHello {
        try SessionHello(frameType: string(name, "frameType"), sessionId: string(name, "sessionId"), route: route(name),
                         direction: string(name, "direction"), bindingVersion: int(name, "bindingVersion"), keyVersion: int(name, "keyVersion"),
                         ephemeralPublicKey: data(name, "ephemeralPublicKey"), nonce: data(name, "nonce"),
                         createdAt: int(name, "createdAt"), signature: data(name, "signature"))
    }

    /// `MYCODEX-SESSION-HELLO-V2` transcript rebuilt from the documented field order.
    func helloTranscript(_ name: String) throws -> Data {
        var data = V2Canon.string("MYCODEX-SESSION-HELLO-V2") + V2Canon.int64(try int(name, "protocolVersion"))
        for field in ["frameType", "sessionId", "tenantId", "hostId", "deviceId", "direction"] { data += V2Canon.string(try string(name, field)) }
        data += V2Canon.int64(try int(name, "bindingVersion")) + V2Canon.int64(try int(name, "keyVersion"))
        data += V2Canon.field(try self.data(name, "ephemeralPublicKey")) + V2Canon.field(try self.data(name, "nonce"))
        data += V2Canon.int64(try int(name, "createdAt"))
        return data
    }

    /// `MYCODEX-ENVELOPE-AAD-V2` rebuilt from the documented field order.
    func envelopeAAD(_ name: String) throws -> Data {
        var data = V2Canon.string("MYCODEX-ENVELOPE-AAD-V2") + V2Canon.int64(try int(name, "protocolVersion"))
        for field in ["frameType", "sessionId", "tenantId", "hostId", "deviceId", "direction", "kind", "messageId"] {
            data += V2Canon.string(try string(name, field))
        }
        data += V2Canon.uint64(UInt64(try int(name, "sequence"))) + V2Canon.int64(try int(name, "createdAt"))
        data += V2Canon.string(try string(name, "payloadEncoding")) + V2Canon.field(try self.data(name, "nonce"))
        return data
    }

    func scalarKey(_ name: String) throws -> P256.KeyAgreement.PrivateKey {
        let scalar = try int(name)
        XCTAssertTrue((1...255).contains(scalar))
        return try P256.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 0, count: 31) + Data([UInt8(scalar)]))
    }

    func keys() throws -> V2Keys {
        let shared = try scalarKey("controllerEphemeralTestScalar")
            .sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: data("serverHello", "ephemeralPublicKey")))
        return V2Keys.derive(shared: shared, clientNonce: try data("clientHello", "nonce"), serverNonce: try data("serverHello", "nonce"),
                             complete: try data("completeTranscript"))
    }
}
