import Foundation

struct SessionHello: Sendable {
    let frameType: String
    let sessionId: String
    let route: WireRoute
    let direction: String
    let bindingVersion: Int64
    let keyVersion: Int64
    let ephemeralPublicKey: Data
    let nonce: Data
    let createdAt: Int64
    let signature: Data
    var transcript: Data {
        var w = CanonicalWriter(domain: "MYCODEX-SESSION-HELLO-V\(SecureProtocol.version)")
        w.int64(SecureProtocol.version); w.string(frameType); w.string(sessionId); w.string(route.tenantId); w.string(route.hostId); w.string(route.deviceId)
        w.string(direction); w.int64(bindingVersion); w.int64(keyVersion); w.bytes(ephemeralPublicKey); w.bytes(nonce); w.int64(createdAt)
        return w.data
    }
    func signed(_ signature: Data) -> Self {
        Self(frameType: frameType, sessionId: sessionId, route: route, direction: direction,
             bindingVersion: bindingVersion, keyVersion: keyVersion, ephemeralPublicKey: ephemeralPublicKey,
             nonce: nonce, createdAt: createdAt, signature: signature)
    }
    func encoded() throws -> Data {
        var fields = SecureFrame.common(frameType: frameType, sessionId: sessionId, route: route, direction: direction)
        fields["bindingVersion"] = .integer(bindingVersion); fields["keyVersion"] = .integer(keyVersion)
        fields["ephemeralPublicKey"] = .string(SecureProtocol.encode(ephemeralPublicKey)); fields["nonce"] = .string(SecureProtocol.encode(nonce))
        fields["createdAt"] = .integer(createdAt); fields["signature"] = .string(SecureProtocol.encode(signature))
        return try SecurityObject(fields).encoded()
    }
}

struct SessionConfirmation: Sendable {
    let sessionId: String
    let route: WireRoute
    let direction: String
    let senderRole: String
    let confirmation: Data
    func encoded() throws -> Data {
        var f = SecureFrame.common(frameType: "session.confirmation", sessionId: sessionId, route: route, direction: direction)
        f["senderRole"] = .string(senderRole); f["confirmation"] = .string(SecureProtocol.encode(confirmation))
        return try SecurityObject(f).encoded()
    }
    static func transcript(complete: Data, role: String) -> Data {
        var w = CanonicalWriter(domain: "MYCODEX-SESSION-CONFIRM-V\(SecureProtocol.version)"); w.bytes(complete); w.string(role); return w.data
    }
}

struct SecureEnvelope: Sendable {
    let sessionId: String
    let route: WireRoute
    let direction: String
    let kind: String
    let messageId: String
    let sequence: UInt64
    let createdAt: Int64
    let nonce: Data
    let ciphertext: Data
    var aad: Data {
        var w = CanonicalWriter(domain: "MYCODEX-ENVELOPE-AAD-V\(SecureProtocol.version)")
        w.int64(SecureProtocol.version); w.string("session.envelope"); w.string(sessionId); w.string(route.tenantId); w.string(route.hostId); w.string(route.deviceId)
        w.string(direction); w.string(kind); w.string(messageId); w.uint64(sequence); w.int64(createdAt); w.string("encrypted-json"); w.bytes(nonce)
        return w.data
    }
    func encrypted(_ ciphertext: Data) -> Self {
        Self(sessionId: sessionId, route: route, direction: direction, kind: kind, messageId: messageId,
             sequence: sequence, createdAt: createdAt, nonce: nonce, ciphertext: ciphertext)
    }
    func encoded() throws -> Data {
        guard sequence > 0, sequence <= SecureProtocol.maxSequence, (16...SecureProtocol.maxCiphertextBytes).contains(ciphertext.count) else { throw SecureProtocolError.malformed }
        var f = SecureFrame.common(frameType: "session.envelope", sessionId: sessionId, route: route, direction: direction)
        f["kind"] = .string(kind); f["messageId"] = .string(messageId); f["sequence"] = .integer(Int64(sequence)); f["createdAt"] = .integer(createdAt)
        f["payloadEncoding"] = .string("encrypted-json"); f["nonce"] = .string(SecureProtocol.encode(nonce)); f["ciphertext"] = .string(SecureProtocol.encode(ciphertext))
        let data = try SecurityObject(f).encoded()
        guard data.count <= SecureProtocol.maxWireBytes else { throw SecureProtocolError.oversized }
        return data
    }
}

enum SecureFrame: Sendable {
    case hello(SessionHello), confirmation(SessionConfirmation), envelope(SecureEnvelope)
    static func common(frameType: String, sessionId: String, route: WireRoute, direction: String) -> [String: SecurityValue] {
        ["protocolVersion": .integer(SecureProtocol.version), "frameType": .string(frameType), "sessionId": .string(sessionId),
         "tenantId": .string(route.tenantId), "hostId": .string(route.hostId), "deviceId": .string(route.deviceId), "direction": .string(direction)]
    }
    static func parse(_ data: Data) throws -> Self {
        let f = try SecurityObject.parse(data, maximum: SecureProtocol.maxWireBytes, depth: 1)
        guard try f.int("protocolVersion") == SecureProtocol.version else { throw SecureProtocolError.unsupportedVersion }
        let session = try f.string("sessionId", maximum: 43)
        _ = try SecureProtocol.decode(session, count: 32)
        let route = try WireRoute(tenantId: f.string("tenantId"), hostId: f.string("hostId"), deviceId: f.string("deviceId"))
        try route.validate()
        let direction = try f.string("direction")
        guard direction == SecureProtocol.mobileDirection || direction == SecureProtocol.hostDirection else { throw SecureProtocolError.malformed }
        let base: Set<String> = ["protocolVersion", "frameType", "sessionId", "tenantId", "hostId", "deviceId", "direction"]
        let type = try f.string("frameType")
        switch type {
        case "session.client_hello", "session.server_hello":
            try f.exact(base.union(["bindingVersion", "keyVersion", "ephemeralPublicKey", "nonce", "createdAt", "signature"]))
            let key = try f.bytes("ephemeralPublicKey", count: 65)
            let binding = try f.int("bindingVersion"), version = try f.int("keyVersion")
            guard binding > 0, version > 0, SecureCrypto.validPublicKey(key) else { throw SecureProtocolError.invalidKey }
            return .hello(try SessionHello(frameType: type, sessionId: session, route: route, direction: direction,
                                           bindingVersion: binding, keyVersion: version, ephemeralPublicKey: key,
                                           nonce: f.bytes("nonce", count: 32), createdAt: f.int("createdAt"), signature: f.bytes("signature", count: 64)))
        case "session.confirmation":
            try f.exact(base.union(["senderRole", "confirmation"]))
            let role = try f.string("senderRole")
            guard role == SecureProtocol.mobileRole || role == SecureProtocol.hostRole else { throw SecureProtocolError.malformed }
            return .confirmation(try SessionConfirmation(sessionId: session, route: route, direction: direction, senderRole: role, confirmation: f.bytes("confirmation", count: 32)))
        case "session.envelope":
            try f.exact(base.union(["kind", "messageId", "sequence", "createdAt", "payloadEncoding", "nonce", "ciphertext"]))
            let sequence = try f.int("sequence")
            guard sequence > 0, sequence <= Int64(SecureProtocol.maxSequence), try f.string("payloadEncoding") == "encrypted-json" else { throw SecureProtocolError.invalidSequence }
            let ciphertext = try f.bytes("ciphertext", maximum: SecureProtocol.maxCiphertextChars)
            guard (16...SecureProtocol.maxCiphertextBytes).contains(ciphertext.count) else { throw SecureProtocolError.oversized }
            let kind = try f.string("kind")
            guard direction == SecureProtocol.mobileDirection ? kind == "rpc.request" : ["rpc.response", "event"].contains(kind) else { throw SecureProtocolError.malformed }
            return .envelope(try SecureEnvelope(sessionId: session, route: route, direction: direction, kind: kind,
                                                messageId: f.string("messageId"), sequence: UInt64(sequence), createdAt: f.int("createdAt"),
                                                nonce: f.bytes("nonce", count: 12), ciphertext: ciphertext))
        default: throw SecureProtocolError.malformed
        }
    }
}
