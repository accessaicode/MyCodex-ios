import CryptoKit
import Foundation
import XCTest
@testable import MyCodex

/// CloudClient against a scripted Cloud v2 endpoint. Signatures are verified independently with
/// CryptoKit and the proof strings are written out literally.
final class CloudClientTests: XCTestCase {
    func testConfigurationAcceptsOnlyHTTPSOriginsOrDevelopmentLoopback() throws {
        let production = try CloudConfiguration(origin: " https://cloud.example.test/ ", environment: "production")
        XCTAssertEqual(production.origin.absoluteString, "https://cloud.example.test")
        XCTAssertNoThrow(try CloudConfiguration(origin: "http://127.0.0.1:8787", environment: "development"))
        for (origin, environment) in [("http://cloud.example.test", "production"), ("http://127.0.0.1:8787", "production"),
                                      ("http://localhost:8787", "development"), ("http://10.0.0.2:8787", "development"),
                                      ("https://cloud.example.test/api", "production"), ("https://cloud.example.test?x=1", "production"),
                                      ("https://cloud.example.test#f", "production"), ("https://user:pass@cloud.example.test", "production"),
                                      ("https://cloud.example.test", "staging"), ("", "production")] {
            XCTAssertThrowsError(try CloudConfiguration(origin: origin, environment: environment), "\(environment) \(origin)") {
                XCTAssertEqual($0 as? CloudError, .endpointUnavailable)
            }
        }
    }

    func testRelayURLsMustBeSecureV2WebSocketWithoutParameters() throws {
        let production = try CloudConfiguration(origin: "https://cloud.example.test", environment: "production")
        XCTAssertEqual(try production.validateSocket("wss://relay.example.test/v2/ws").absoluteString, "wss://relay.example.test/v2/ws")
        XCTAssertNoThrow(try production.validateSocket("wss://relay.example.test:8443/v2/ws"))
        for value in ["wss://relay.example.test/v2/ws?ticket=x", "wss://relay.example.test/v1/ws", "wss://relay.example.test/", "wss://relay.example.test",
                      "wss://relay.example.test/v2/ws/extra", "wss://relay.example.test/v2/ws#f", "wss://user@relay.example.test/v2/ws",
                      "ws://relay.example.test/v2/ws", "ws://127.0.0.1:8788/v2/ws", "https://relay.example.test/v2/ws", "not a url"] {
            XCTAssertThrowsError(try production.validateSocket(value), value) { XCTAssertEqual($0 as? CloudError, .endpointUnavailable) }
        }
        let development = try CloudConfiguration(origin: "http://127.0.0.1:8787", environment: "development")
        XCTAssertNoThrow(try development.validateSocket("ws://127.0.0.1:8788/v2/ws"))
        XCTAssertNoThrow(try development.validateSocket("wss://relay.example.test/v2/ws"))
        for value in ["ws://localhost:8788/v2/ws", "ws://192.168.1.2:8788/v2/ws", "ws://127.0.0.1:8788/v2/ws?x=1", "ws://127.0.0.1:8788/other"] {
            XCTAssertThrowsError(try development.validateSocket(value), value)
        }
    }

    func testSignedOutRequestsCarryProtocolHeaderButNoAuthorization() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        fixture.http.respond { _, _ in ScriptedCloudHTTP.json(.object(["challengeId": .string("challenge-1")])) }
        let challenge = try await fixture.client.requestCode(identifier: "  someone@example.test \n", purpose: "login")
        XCTAssertEqual(challenge, "challenge-1")
        let request = try XCTUnwrap(fixture.http.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://cloud.example.test/v2/auth/request")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "MyCodex-Protocol"), "2")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request.jsonBody, .object(["identifier": .string("someone@example.test"), "purpose": .string("login")]))
        let none = await fixture.client.sentCode(identifier: "someone@example.test", purpose: "login")
        XCTAssertNil(none, "Login codes have no resend countdown")
    }

    func testLoginSignsExactProofWithDeviceIdentityAndStoresSession() async throws {
        let fixture = try CloudFixture(deviceName: "  合成\u{0007} iPhone \n")
        defer { fixture.cleanup() }
        let account = TestIDs.make(), device = TestIDs.make()
        fixture.http.respond { request, _ in
            switch request.url?.path {
            case "/v2/auth/verify":
                return ScriptedCloudHTTP.json(.object(["accountId": .string(account.uppercased()), "deviceId": .string(device.uppercased()),
                                                       "accessToken": .string("synthetic-access-token")]))
            case "/v2/account":
                return ScriptedCloudHTTP.json(.object(["email": .string("someone@example.test"), "phone": .string(""), "hasPassword": .bool(true)]))
            default: return (404, Data())
            }
        }
        try await fixture.client.login(challenge: "challenge-1", code: "123456", password: "synthetic password", identifier: " someone@example.test ")
        let keys = try await fixture.identity.publicKeys()
        let verify = try XCTUnwrap(fixture.http.requests("POST", "/v2/auth/verify").first)
        XCTAssertNil(verify.value(forHTTPHeaderField: "Authorization"))
        let body = verify.jsonBody
        let signing = SecureProtocol.encode(keys.signingKey), agreement = SecureProtocol.encode(keys.agreementKey)
        XCTAssertEqual(body["challengeId"].stringValue, "challenge-1")
        XCTAssertEqual(body["code"].stringValue, "123456")
        XCTAssertEqual(body["password"].stringValue, "synthetic password")
        XCTAssertEqual(body["name"].stringValue, "合成 iPhone")
        XCTAssertEqual(body["role"].stringValue, "controller")
        XCTAssertEqual(body["platform"].stringValue, "ios")
        XCTAssertEqual(body["signingKey"].stringValue, signing)
        XCTAssertEqual(body["agreementKey"].stringValue, agreement)
        let proof = "mycodex-cloud-v2\nlogin\nproduction\nchallenge-1\n合成 iPhone\ncontroller\nios\n\(signing)\n\(agreement)"
        let signature = try SecureProtocol.decode(XCTUnwrap(body["signature"].stringValue))
        XCTAssertTrue(p256Verify(publicKey: keys.signingKey, signature: signature, message: Data(proof.utf8)))
        XCTAssertFalse(p256Verify(publicKey: keys.signingKey, signature: signature, message: Data((proof + "\n").utf8)))
        XCTAssertFalse(p256Verify(publicKey: keys.agreementKey, signature: signature, message: Data(proof.utf8)))

        let stored = try await fixture.sessions.read()
        XCTAssertEqual(stored, CloudSession(accountId: account, deviceId: device, accessToken: "synthetic-access-token", identifier: "someone@example.test"))
        _ = try await fixture.client.accountInfo()
        let authorized = try XCTUnwrap(fixture.http.requests("GET", "/v2/account").first)
        XCTAssertEqual(authorized.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-access-token")
        XCTAssertEqual(authorized.value(forHTTPHeaderField: "MyCodex-Protocol"), "2")
        XCTAssertNil(authorized.httpBody)
    }

    func testLoginRejectsMalformedAccountReplyWithoutSavingSession() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        for reply: JSONValue in [.object(["accountId": .string("not-a-uuid"), "deviceId": .string(TestIDs.make()), "accessToken": .string("t")]),
                                 .object(["accountId": .string(TestIDs.make()), "deviceId": .string(TestIDs.make()), "accessToken": .string("")]),
                                 .object(["accountId": .string(TestIDs.make()), "deviceId": .string(TestIDs.make())])] {
            fixture.http.respond { _, _ in ScriptedCloudHTTP.json(reply) }
            do { try await fixture.client.login(challenge: "c", code: "1", password: "p", identifier: "someone@example.test"); XCTFail() }
            catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
            let stored = try await fixture.sessions.read()
            XCTAssertNil(stored)
        }
    }

    func testUnauthorizedReplyClearsOnlyTheSessionThatMadeTheRequest() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        let current = try await fixture.signIn(token: "token-current")
        let changes = await fixture.sessions.changes()
        fixture.http.respond { _, _ in ScriptedCloudHTTP.json(.object(["error": .string("session_revoked")]), status: 401) }
        do { _ = try await fixture.client.peers(); XCTFail("401 must fail") }
        catch { XCTAssertEqual(error as? CloudError, CloudError(status: 401, code: "session_revoked")) }
        let cleared = try await fixture.sessions.read()
        XCTAssertNil(cleared)
        var iterator = changes.makeAsyncIterator()
        let published = await iterator.next()
        XCTAssertEqual(published, .some(nil), "The shell is told the session ended")
        _ = current

        // A late 401 for an older token must not sign out the newer session.
        let older = try await fixture.signIn(token: "token-old")
        let sessions = fixture.sessions
        let newer = CloudSession(accountId: older.accountId, deviceId: older.deviceId, accessToken: "token-new", identifier: older.identifier)
        fixture.http.respond { _, _ in
            try await sessions.save(newer)
            return ScriptedCloudHTTP.json(.object(["error": .string("session_revoked")]), status: 401)
        }
        do { _ = try await fixture.client.targets(); XCTFail("401 must fail") }
        catch { XCTAssertEqual((error as? CloudError)?.status, 401) }
        let remaining = try await fixture.sessions.read()
        XCTAssertEqual(remaining, newer)
    }

    func testErrorRepliesMapToSafeCloudErrors() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        try await fixture.signIn()
        let cases: [((Int, Data), CloudError)] = [
            (ScriptedCloudHTTP.json(.object(["error": .string("host_offline")]), status: 409), CloudError(status: 409, code: "host_offline")),
            (ScriptedCloudHTTP.json(.object(["error": .string("Bad/Code token=secret")]), status: 400), CloudError(status: 400, code: "remote_error")),
            ((500, Data("<html>synthetic</html>".utf8)), CloudError(status: 500, code: "cloud_error")),
            ((503, Data()), CloudError(status: 503, code: "cloud_error")),
            ((200, Data("[]".utf8)), .invalidResponse),
            ((200, Data("not json".utf8)), .invalidResponse),
            (ScriptedCloudHTTP.json(.object(["targets": .string("wrong type")])), .invalidResponse)]
        for (reply, expected) in cases {
            fixture.http.respond { _, _ in reply }
            do { _ = try await fixture.client.targets(); XCTFail("\(expected)") }
            catch { XCTAssertEqual(error as? CloudError, expected) }
        }
        for (thrown, expected) in [(URLError(.notConnectedToInternet), CloudError.network), (URLError(.timedOut), .network)] {
            fixture.http.respond { _, _ in throw thrown }
            do { _ = try await fixture.client.targets(); XCTFail() }
            catch { XCTAssertEqual(error as? CloudError, expected) }
        }
        fixture.http.respond { _, _ in throw URLError(.cancelled) }
        do { _ = try await fixture.client.targets(); XCTFail() }
        catch { XCTAssertTrue(error is CancellationError, "A cancelled transfer is not a network failure") }
        fixture.http.respond { _, _ in throw CloudError.invalidResponse }
        do { _ = try await fixture.client.targets(); XCTFail() }
        catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
        let stillSignedIn = try await fixture.sessions.read()
        XCTAssertNotNil(stillSignedIn, "Only 401 ends the session")
    }

    func testCloudErrorMessagesAndRetryClassification() {
        XCTAssertEqual(CloudError(status: 426, code: "host_upgrade_required").userMessage, "请先更新该电脑上的 MyCodex，再打开新版重试。")
        XCTAssertEqual(CloudError(status: 426, code: "client_upgrade_required").userMessage, "请先更新 MyCodex 手机版。")
        XCTAssertEqual(CloudError(status: 409, code: "target_key_changed").userMessage, "电脑身份已变化。请在电脑上核对当前执行目标。")
        // Android names the reset key before the generic 401 text.
        XCTAssertEqual(CloudError(status: 401, code: "device_identity_reset").userMessage, "本机安全密钥已重置，请重新登录。")
        XCTAssertEqual(CloudError.invalidResponse.userMessage, "云服务返回了无法识别的数据，请稍后重试。")
        XCTAssertTrue(CloudError(status: 403, code: "forbidden").userMessage.contains("未获授权"))
        XCTAssertTrue(CloudError(status: 418, code: "cloud_error").userMessage.contains("418"))
        for transient in [CloudError.network, CloudError(status: 429, code: "rate_limited"), CloudError(status: 503, code: "cloud_error"),
                          CloudError(status: 409, code: "host_offline"), CloudError(status: 409, code: "host_starting")] {
            XCTAssertTrue(transient.isTransient, transient.code)
        }
        for permanent in [CloudError.signInRequired, CloudError(status: 403, code: "forbidden"), CloudError(status: 409, code: "target_key_changed"),
                          CloudError(status: 426, code: "host_upgrade_required"), CloudError.invalidResponse, CloudError.endpointUnavailable] {
            XCTAssertFalse(permanent.isTransient, permanent.code)
        }
    }

    func testRequestsRequireSessionAndNeverCallCloudWhenSignedOut() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        do { _ = try await fixture.client.targets(); XCTFail() } catch { XCTAssertEqual(error as? CloudError, .signInRequired) }
        do { _ = try await fixture.client.peers(); XCTFail() } catch { XCTAssertEqual(error as? CloudError, .signInRequired) }
        do { _ = try await fixture.client.notices(); XCTFail() } catch { XCTAssertEqual(error as? CloudError, .signInRequired) }
        do { _ = try await fixture.client.requestCode(identifier: "someone@example.test", purpose: "bindEmail"); XCTFail() }
        catch { XCTAssertEqual(error as? CloudError, .signInRequired) }
        try await fixture.client.logout()
        XCTAssertTrue(fixture.http.requests.isEmpty)
    }

    func testPeersParseAndPairProofsAreSignedPerAction() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.signIn()
        // Signing in creates the installation identity; pairing never creates a replacement.
        _ = try await fixture.identity.loadOrCreate(allowCreation: true)
        let peerID = TestIDs.make(), peerSigning = SecureProtocol.encode(TestHostKeys().signingPublicKey)
        let peerAgreement = SecureProtocol.encode(TestHostKeys().agreementPublicKey)
        fixture.http.respond { request, _ in
            if request.httpMethod == "GET" {
                return ScriptedCloudHTTP.json(.object(["peers": .array([
                    .object(["device": .object(["id": .string(peerID.uppercased()), "name": .string("合成电脑"), "signingKey": .string(peerSigning),
                                                "agreementKey": .string(peerAgreement)]),
                             "state": .string("incoming"), "requestId": .string("request-1"), "online": .bool(true), "hasLegacyAccess": .bool(true)]),
                    .object(["device": .object(["id": .string(TestIDs.make()), "name": .string("旧电脑"), "signingKey": .string(peerSigning),
                                                "agreementKey": .string(peerAgreement)]),
                             "state": .string("none"), "requestId": .string(""), "online": .bool(false)])])]))
            }
            return (204, Data())
        }
        let peers = try await fixture.client.peers()
        XCTAssertEqual(peers.count, 2)
        let peer = peers[0]
        XCTAssertEqual(peer.id, peerID, "Identifiers are normalized to lowercase")
        XCTAssertEqual(peer.label, "合成电脑（\(peerID.prefix(8))）")
        XCTAssertTrue(peer.online); XCTAssertTrue(peer.limitedAccess); XCTAssertTrue(peer.canRevoke)
        XCTAssertEqual(peer.revokeAction, "拒绝邀请并撤销原有目标权限")
        XCTAssertFalse(peers[1].hasLegacyAccess); XCTAssertFalse(peers[1].canRevoke)

        for (action, requestId, last) in [("invite", "", "-"), ("accept", "request-1", "request-1"), ("revoke", "request-1", "request-1")] {
            try await fixture.client.pair(peer, action: action)
            let request = try XCTUnwrap(fixture.http.requests("POST", "/v2/peers/" + peerID).last)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + session.accessToken)
            XCTAssertEqual(request.jsonBody["action"].stringValue, action)
            XCTAssertEqual(request.jsonBody["requestId"].stringValue, requestId)
            let proof = ["mycodex-cloud-v2", "pair", "production", session.accountId, session.deviceId, peerID, peerSigning, peerAgreement, action, last]
                .joined(separator: "\n")
            let signature = try SecureProtocol.decode(XCTUnwrap(request.jsonBody["signature"].stringValue))
            let keys = try await fixture.identity.publicKeys()
            XCTAssertTrue(p256Verify(publicKey: keys.signingKey, signature: signature, message: Data(proof.utf8)), action)
        }

        fixture.http.respond { _, _ in
            ScriptedCloudHTTP.json(.object(["peers": .array([.object(["device": .object(["id": .string(peerID), "name": .string("缺少字段")]),
                                                                      "state": .string("approved"), "requestId": .string("r")])])]))
        }
        do { _ = try await fixture.client.peers(); XCTFail("Incomplete peers are rejected") }
        catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
    }

    func testInvitationReviewKeepsOnlyPendingDismissalsAndPrefersCurrent() {
        func peer(_ request: String, state: String = "incoming") -> CloudPeer {
            CloudPeer(id: TestIDs.make(), name: "电脑 " + request, state: state, request: request, signingKey: "s", agreementKey: "a", online: true, hasLegacyAccess: false)
        }
        let peers = [peer("a"), peer("b"), peer("c"), peer("d", state: "approved")]
        let review = peers.reviewInvitations(dismissed: ["a", "gone", "d"], currentRequest: "c")
        XCTAssertEqual(review.dismissed, ["a"])
        XCTAssertEqual(review.active?.request, "c")
        XCTAssertEqual(peers.reviewInvitations(dismissed: ["a"], currentRequest: "a").active?.request, "b")
        XCTAssertNil(peers.reviewInvitations(dismissed: ["a", "b", "c"], currentRequest: nil).active)
    }

    func testTargetsParseAndDistinguishDuplicateNamesOnTheSameComputer() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        try await fixture.signIn()
        let computer = TestIDs.make(), other = TestIDs.make()
        let first = TestIDs.make(), second = TestIDs.make(), third = TestIDs.make()
        let keys = TestHostKeys()
        func row(_ id: String, _ computer: String, _ name: String, version: Int64? = 2) -> JSONValue {
            var value: [String: JSONValue] = ["id": .string(id), "hostDeviceId": .string(computer), "computerName": .string("合成电脑"), "name": .string(name),
                                              "grant": .string("approved"), "signingKey": .string(SecureProtocol.encode(keys.signingPublicKey)),
                                              "agreementKey": .string(SecureProtocol.encode(keys.agreementPublicKey)), "bindingVersion": .int(3)]
            if let version { value["protocolVersion"] = .int(version) }
            return .object(value)
        }
        let reply: JSONValue = .object(["targets": .array([row(first, computer, "Windows"), row(second, computer, "Windows"),
                                                           row(third, other, "Windows", version: nil)])])
        fixture.http.respond { _, _ in ScriptedCloudHTTP.json(reply) }
        let targets = try await fixture.client.targets()
        XCTAssertEqual(targets.map(\.id), [first, second, third])
        XCTAssertEqual(targets[0].displayName, "Windows（\(first.prefix(8))）")
        XCTAssertEqual(targets[1].displayName, "Windows（\(second.prefix(8))）")
        XCTAssertEqual(targets[2].displayName, "Windows", "Same name on another computer is not ambiguous")
        XCTAssertEqual(targets[0].label, "合成电脑（\(computer.prefix(8))） / Windows（\(first.prefix(8))）")
        XCTAssertEqual(targets[0].protocolVersion, 2)
        XCTAssertEqual(targets[2].protocolVersion, 0, "A host that does not state its protocol is not v2")
        XCTAssertEqual(targets[0].bindingVersion, 3)
        XCTAssertEqual(targets.approved(for: computer).count, 2)
        XCTAssertNil(targets.approved(for: computer).preferred(lastTarget: nil))
        XCTAssertEqual(targets.approved(for: computer).preferred(lastTarget: second)?.id, second)
        XCTAssertEqual(targets.approved(for: other).preferred(lastTarget: nil)?.id, third)
    }

    func testTargetKeysArePinnedOnFirstUseAndAChangedKeyIsRefused() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.signIn()
        let keys = TestHostKeys()
        let target = fixture.target(name: "Windows", keys: keys, bindingVersion: 4)
        let binding = try await fixture.client.select(target)
        let local = try await fixture.identity.publicKeys()
        XCTAssertEqual(binding?.id, BindingID(tenantId: session.accountId, hostId: target.id, deviceId: session.deviceId))
        XCTAssertEqual(binding?.computerId, target.computerId)
        XCTAssertEqual(binding?.hostName, "合成电脑 · Windows")
        XCTAssertEqual(binding?.hostSigningPublicKey, keys.signingPublicKey)
        XCTAssertEqual(binding?.hostAgreementPublicKey, keys.agreementPublicKey)
        XCTAssertEqual(binding?.deviceSigningPublicKey, local.signingKey)
        XCTAssertEqual(binding?.deviceAgreementPublicKey, local.agreementKey)
        XCTAssertEqual(binding?.bindingVersion, 4)
        XCTAssertEqual(binding?.hostKeyVersion, 1)
        let pins = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(fixture.secrets.contents[CloudClient.pinAccount]))
        XCTAssertEqual(pins, ["production/\(session.accountId)/\(session.deviceId)/\(target.id)": target.signingKey + "." + target.agreementKey])
        let computer = await fixture.client.computerFor(account: session.accountId, target: target.id)
        XCTAssertEqual(computer, target.computerId)

        // The same identity selects again; a different identity for the same target id is refused.
        let again = try await fixture.client.select(target)
        XCTAssertEqual(again, binding)
        for changed in [fixture.target(id: target.id, computer: target.computerId, keys: TestHostKeys()),
                        CloudTarget(id: target.id, computerId: target.computerId, computer: target.computer, name: target.name, grant: "approved",
                                    signingKey: target.signingKey, agreementKey: SecureProtocol.encode(TestHostKeys().agreementPublicKey),
                                    protocolVersion: 2, bindingVersion: 4)] {
            do { _ = try await fixture.client.select(changed); XCTFail("A silent key change must be refused") }
            catch { XCTAssertEqual(error as? CloudError, CloudError(status: 409, code: "target_key_changed")) }
        }
        let after = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(fixture.secrets.contents[CloudClient.pinAccount]))
        XCTAssertEqual(after, pins, "The pinned identity is never replaced")
    }

    func testSelectRefusesUnsharedOldOrMalformedTargets() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        try await fixture.signIn()
        let pending = try await fixture.client.select(fixture.target(grant: "pending"))
        XCTAssertNil(pending)
        do { _ = try await fixture.client.select(fixture.target(protocolVersion: 1)); XCTFail() }
        catch { XCTAssertEqual(error as? CloudError, CloudError(status: 426, code: "host_upgrade_required")) }
        do { _ = try await fixture.client.select(fixture.target(protocolVersion: 0)); XCTFail() }
        catch { XCTAssertEqual(error as? CloudError, CloudError(status: 426, code: "host_upgrade_required")) }
        do { _ = try await fixture.client.select(fixture.target(bindingVersion: 0)); XCTFail() }
        catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
        let keys = TestHostKeys()
        let sameKeys = CloudTarget(id: TestIDs.make(), computerId: TestIDs.make(), computer: "合成电脑", name: "Windows", grant: "approved",
                                   signingKey: SecureProtocol.encode(keys.signingPublicKey), agreementKey: SecureProtocol.encode(keys.signingPublicKey),
                                   protocolVersion: 2, bindingVersion: 1)
        do { _ = try await fixture.client.select(sameKeys); XCTFail() } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
        let truncated = CloudTarget(id: TestIDs.make(), computerId: TestIDs.make(), computer: "合成电脑", name: "Windows", grant: "approved",
                                    signingKey: "AAAA", agreementKey: SecureProtocol.encode(keys.agreementPublicKey), protocolVersion: 2, bindingVersion: 1)
        do { _ = try await fixture.client.select(truncated); XCTFail() } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
        XCTAssertNil(fixture.secrets.contents[CloudClient.pinAccount], "Nothing is pinned for refused targets")
    }

    func testTicketPollsUntilTargetOpensThenRequestsSingleUseRelayTicket() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.signIn()
        let selected = try await fixture.client.select(fixture.target())
        let binding = try XCTUnwrap(selected)
        fixture.http.respond { request, attempt in
            switch request.url?.path {
            case "/v2/targets/\(binding.hostId)/open": return ScriptedCloudHTTP.json(.object(["ready": .bool(attempt >= 3)]))
            case "/v2/relay/tickets":
                return ScriptedCloudHTTP.json(.object(["relayUrl": .string("wss://relay.example.test/v2/ws"), "ticket": .string("single-use-ticket")]))
            default: return (404, Data())
            }
        }
        fixture.client.wake.allow(binding.hostId)
        let ticket = try await fixture.client.ticket(for: binding)
        XCTAssertEqual(ticket, RelayTicket(url: URL(string: "wss://relay.example.test/v2/ws")!, token: "single-use-ticket"))
        XCTAssertEqual(fixture.http.requests("POST", "/v2/targets/\(binding.hostId)/open").count, 4)
        let sleeps = await fixture.sleeps.durations
        XCTAssertEqual(sleeps, Array(repeating: .seconds(1), count: 3))
        let issued = try XCTUnwrap(fixture.http.requests("POST", "/v2/relay/tickets").first)
        XCTAssertEqual(issued.jsonBody, .object(["targetId": .string(binding.hostId)]))
        XCTAssertEqual(issued.value(forHTTPHeaderField: "Authorization"), "Bearer " + session.accessToken)
    }

    func testTicketGivesUpAfterAMinuteAsHostStarting() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        try await fixture.signIn()
        let selected = try await fixture.client.select(fixture.target())
        let binding = try XCTUnwrap(selected)
        fixture.http.respond { _, _ in ScriptedCloudHTTP.json(.object(["ready": .bool(false)])) }
        fixture.client.wake.allow(binding.hostId)
        do { _ = try await fixture.client.ticket(for: binding); XCTFail("A target that never opens must not get a ticket") }
        catch { XCTAssertEqual(error as? CloudError, CloudError(status: 409, code: "host_starting")) }
        XCTAssertEqual(fixture.http.requests("POST", "/v2/targets/\(binding.hostId)/open").count, 60)
        XCTAssertTrue(fixture.http.requests("POST", "/v2/relay/tickets").isEmpty)
        let sleeps = await fixture.sleeps.durations
        XCTAssertEqual(sleeps.count, 60)
        XCTAssertTrue(CloudError(status: 409, code: "host_starting").isTransient)
    }

    func testAnAutomaticReconnectNeverAsksTheComputerToOpenTheTarget() async throws {
        let (fixture, binding) = try await openableTarget(online: true)
        defer { fixture.cleanup() }
        _ = try await fixture.client.ticket(for: binding)
        fixture.client.wake.allow(TestIDs.make())
        _ = try await fixture.client.ticket(for: binding)
        XCTAssertTrue(fixture.http.requests("POST", "/v2/targets/\(binding.hostId)/open").isEmpty, "Permission for another target does not count")
        XCTAssertEqual(fixture.http.requests("POST", "/v2/relay/tickets").count, 2)

        let (offline, closed) = try await openableTarget(online: false)
        defer { offline.cleanup() }
        do { _ = try await offline.client.ticket(for: closed); XCTFail("An offline computer cannot answer") }
        catch { XCTAssertEqual(error as? CloudError, CloudError(status: 409, code: "host_offline")) }
        XCTAssertTrue(offline.http.requests("POST", "/v2/relay/tickets").isEmpty)
    }

    func testWithdrawnPermissionStopsAskingAndIsNotReportedAsAMinuteOfWaiting() async throws {
        let (fixture, binding) = try await openableTarget(online: false, ready: false)
        defer { fixture.cleanup() }
        let wake = fixture.client.wake
        wake.observe { _, waiting in if waiting { wake.withdraw() } }
        wake.allow(binding.hostId)
        do { _ = try await fixture.client.ticket(for: binding); XCTFail("The computer is closed") }
        catch { XCTAssertEqual(error as? CloudError, CloudError(status: 409, code: "host_offline")) }
        XCTAssertEqual(fixture.http.requests("POST", "/v2/targets/\(binding.hostId)/open").count, 1)
    }

    func testPermissionToWakeEndsWithAConnectionAMinuteOrANewerChoice() async throws {
        let clock = TestClock(10), wake = WakePermission(uptime: { clock.now })
        let reports = Reports()
        wake.observe { reports.append($0 + ($1 ? " waits" : " done")) }
        wake.allow("a")
        let first = try XCTUnwrap(wake.current(for: "a"))
        wake.connected("b")
        XCTAssertTrue(wake.isCurrent(first))
        wake.allow("a")
        XCTAssertFalse(wake.isCurrent(first), "An abandoned connection must not go on with a newer choice's permission")
        let second = try XCTUnwrap(wake.current(for: "a"))
        clock.advance(59); XCTAssertTrue(wake.allows("a"))
        clock.advance(1); XCTAssertFalse(wake.allows("a"))
        XCTAssertTrue(wake.hasExpired(second)); XCTAssertFalse(wake.hasExpired(first), "Replaced, not timed out")
        wake.withdraw(); XCTAssertFalse(wake.hasExpired(second), "Withdrawn, not timed out")
        wake.allow("a"); wake.connected("a"); XCTAssertFalse(wake.allows("a"))
        wake.allow("a"); wake.withdraw(); XCTAssertFalse(wake.allows("a"))

        wake.allow("a")
        let old = try XCTUnwrap(wake.current(for: "a"))
        wake.report(old, waiting: true); wake.report(old, waiting: true)
        wake.allow("a")
        let new = try XCTUnwrap(wake.current(for: "a"))
        wake.report(new, waiting: true)
        wake.report(old, waiting: false)
        XCTAssertEqual(reports.values, ["a waits", "a waits"], "An abandoned wait must not hide a newer one, also for the same target")
        wake.report(new, waiting: false)
        XCTAssertEqual(reports.values.last, "a done")
    }

    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var values: [String] { lock.withLock { stored } }
        func append(_ value: String) { lock.withLock { stored.append(value) } }
    }

    private func openableTarget(online: Bool, ready: Bool = true) async throws -> (CloudFixture, TrustedBinding) {
        let fixture = try CloudFixture()
        try await fixture.signIn()
        let selected = try await fixture.client.select(fixture.target())
        let binding = try XCTUnwrap(selected)
        fixture.http.respond { request, _ in
            switch request.url?.path {
            case "/v2/peers":
                return ScriptedCloudHTTP.json(.object(["peers": .array([.object([
                    "device": .object(["id": .string(binding.computerId), "name": .string("合成电脑"), "signingKey": .string("s"), "agreementKey": .string("a")]),
                    "state": .string("approved"), "requestId": .string("r"), "online": .bool(online)])])]))
            case "/v2/relay/tickets":
                return ScriptedCloudHTTP.json(.object(["relayUrl": .string("wss://relay.example.test/v2/ws"), "ticket": .string("t")]))
            default: return ScriptedCloudHTTP.json(.object(["ready": .bool(ready)]))
            }
        }
        return (fixture, binding)
    }

    func testTicketRefusesUnsafeRelayURLsForeignBindingsAndChangedPins() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.signIn()
        let selected = try await fixture.client.select(fixture.target())
        let binding = try XCTUnwrap(selected)
        fixture.client.wake.allow(binding.hostId)
        for relay in ["wss://relay.example.test/v2/ws?ticket=x", "wss://relay.example.test/other", "ws://relay.example.test/v2/ws",
                      "ws://127.0.0.1:8788/v2/ws", "https://relay.example.test/v2/ws"] {
            fixture.http.respond { request, _ in
                request.url?.path == "/v2/relay/tickets"
                    ? ScriptedCloudHTTP.json(.object(["relayUrl": .string(relay), "ticket": .string("t")]))
                    : ScriptedCloudHTTP.json(.object(["ready": .bool(true)]))
            }
            do { _ = try await fixture.client.ticket(for: binding); XCTFail(relay) }
            catch { XCTAssertEqual(error as? CloudError, .endpointUnavailable, relay) }
        }
        fixture.http.respond { request, _ in
            request.url?.path == "/v2/relay/tickets"
                ? ScriptedCloudHTTP.json(.object(["relayUrl": .string("wss://relay.example.test/v2/ws"), "ticket": .string("")]))
                : ScriptedCloudHTTP.json(.object(["ready": .bool(true)]))
        }
        do { _ = try await fixture.client.ticket(for: binding); XCTFail() } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }

        let before = fixture.http.requests.count
        let foreign = TestBindings.make(tenant: TestIDs.make(), host: binding.hostId, device: session.deviceId)
        do { _ = try await fixture.client.ticket(for: foreign); XCTFail() } catch { XCTAssertEqual(error as? CloudError, .signInRequired) }
        let unpinned = TestBindings.make(tenant: session.accountId, host: TestIDs.make(), device: session.deviceId)
        do { _ = try await fixture.client.ticket(for: unpinned); XCTFail() }
        catch { XCTAssertEqual(error as? CloudError, CloudError(status: 409, code: "target_key_changed")) }
        let swapped = TestBindings.make(tenant: session.accountId, host: binding.hostId, device: session.deviceId)
        do { _ = try await fixture.client.ticket(for: swapped); XCTFail() }
        catch { XCTAssertEqual(error as? CloudError, CloudError(status: 409, code: "target_key_changed")) }
        XCTAssertEqual(fixture.http.requests.count, before, "No Cloud request is made for a binding that fails local checks")
        let owned = await fixture.client.owns(binding), notOwned = await fixture.client.owns(foreign)
        XCTAssertTrue(owned); XCTAssertFalse(notOwned)
    }

    func testDevelopmentTicketMayUseLoopbackPlainWebSocket() async throws {
        let fixture = try CloudFixture(origin: "http://127.0.0.1:8787", environment: "development")
        defer { fixture.cleanup() }
        try await fixture.signIn()
        let selected = try await fixture.client.select(fixture.target())
        let binding = try XCTUnwrap(selected)
        fixture.http.respond { request, _ in
            request.url?.path == "/v2/relay/tickets"
                ? ScriptedCloudHTTP.json(.object(["relayUrl": .string("ws://127.0.0.1:8788/v2/ws"), "ticket": .string("dev-ticket")]))
                : ScriptedCloudHTTP.json(.object(["ready": .bool(true)]))
        }
        fixture.client.wake.allow(binding.hostId)
        let ticket = try await fixture.client.ticket(for: binding)
        XCTAssertEqual(ticket.url.absoluteString, "ws://127.0.0.1:8788/v2/ws")
        XCTAssertEqual(fixture.http.requests.first?.url?.absoluteString, "http://127.0.0.1:8787/v2/targets/\(binding.hostId)/open")
        let pins = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(fixture.secrets.contents[CloudClient.pinAccount]))
        XCTAssertTrue(pins.keys.allSatisfy { $0.hasPrefix("development/") }, "Pins are scoped by Cloud environment")
    }

    func testSentCodeCountdownMatchingAndExpiry() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        fixture.http.respond { _, _ in ScriptedCloudHTTP.json(.object(["challengeId": .string("reset-challenge")])) }
        _ = try await fixture.client.requestCode(identifier: " New@Example.test ", purpose: "reset")
        let sent = await fixture.client.sentCode(identifier: "new@example.test ", purpose: "reset")
        XCTAssertEqual(sent?.challenge, "reset-challenge")
        XCTAssertEqual(sent?.resendSeconds(now: fixture.uptime.now), 60)
        fixture.uptime.advance(20.5)
        let later = await fixture.client.sentCode(identifier: "NEW@example.test", purpose: "reset")
        XCTAssertEqual(later?.resendSeconds(now: fixture.uptime.now), 40)
        let otherAddress = await fixture.client.sentCode(identifier: "other@example.test", purpose: "reset")
        let otherPurpose = await fixture.client.sentCode(identifier: "new@example.test", purpose: "bindEmail")
        XCTAssertNil(otherAddress); XCTAssertNil(otherPurpose)
        fixture.uptime.advance(40)
        XCTAssertEqual(later?.resendSeconds(now: fixture.uptime.now), 0)
        fixture.uptime.set(fixture.uptime.now + 540)
        let expired = await fixture.client.sentCode(identifier: "new@example.test", purpose: "reset")
        XCTAssertNil(expired, "A code older than ten minutes is not offered")
        // A clock moving backwards never shortens the countdown.
        XCTAssertEqual(SentCode(identifier: "a", challenge: "c", sentAt: 100).resendSeconds(now: 50), 60)
        XCTAssertFalse(SentCode(identifier: "a", challenge: "c", sentAt: 100).matches("a", owner: nil, now: 50))
    }

    func testContactCodesBelongToTheSignedInAccount() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        let first = try await fixture.signIn()
        fixture.http.respond { _, _ in ScriptedCloudHTTP.json(.object(["challengeId": .string("bind-challenge")])) }
        _ = try await fixture.client.requestCode(identifier: "13800000000", purpose: "bindPhone")
        let request = try XCTUnwrap(fixture.http.requests.first)
        XCTAssertEqual(request.url?.path, "/v2/account/contacts/request")
        XCTAssertEqual(request.jsonBody, .object(["identifier": .string("13800000000")]))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + first.accessToken)
        let own = await fixture.client.sentCode(identifier: "13800000000", purpose: "bindPhone")
        XCTAssertEqual(own?.account, first.accountId)
        try await fixture.signIn()
        let otherAccount = await fixture.client.sentCode(identifier: "13800000000", purpose: "bindPhone")
        XCTAssertNil(otherAccount, "Another account never sees this account's pending code")
    }

    func testNoticesPageWithBeforeCursorAndDefaultMode() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        try await fixture.signIn()
        let target = TestIDs.make()
        fixture.http.respond { request, _ in
            let paged = request.url?.query == "before=1700"
            return ScriptedCloudHTTP.json(.object(["events": .array([
                .object(["eventId": .string(paged ? "e3" : "e1"), "targetId": .string(target), "sessionId": .string("s1"), "kind": .string("approval"),
                         "mode": .string(""), "occurredAt": .string("")]),
                .object(["eventId": .string("e2"), "targetId": .string(target), "sessionId": .string("s2"), "kind": .string("completed"),
                         "mode": .string("office"), "occurredAt": .string("2026-01-01T00:00:00Z")])]),
                "nextBefore": .int(paged ? 0 : 1700)]))
        }
        let first = try await fixture.client.notices()
        XCTAssertEqual(fixture.http.requests.last?.url?.absoluteString, "https://cloud.example.test/v2/notifications")
        XCTAssertEqual(first.nextBefore, 1700)
        XCTAssertEqual(first.notices.map(\.eventId), ["e1", "e2"])
        XCTAssertEqual(first.notices[0].mode, "coding")
        XCTAssertNil(first.notices[0].occurredAt)
        XCTAssertEqual(first.notices[0].label, "等待审批")
        XCTAssertEqual(first.notices[1].mode, "office")
        XCTAssertEqual(first.notices[1].label, "任务已完成")
        XCTAssertEqual(first.notices[1].historyKey, target + "/e2")
        let second = try await fixture.client.notices(before: first.nextBefore)
        XCTAssertEqual(fixture.http.requests.last?.url?.absoluteString, "https://cloud.example.test/v2/notifications?before=1700")
        XCTAssertEqual(second.notices.first?.eventId, "e3")
        XCTAssertEqual(second.nextBefore, 0)

        fixture.http.respond { _, _ in ScriptedCloudHTTP.json(.object(["events": .array([])])) }
        do { _ = try await fixture.client.notices(); XCTFail("A page without a cursor is malformed") }
        catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
    }

    func testLogoutIgnoresRejectedTokenAndAlwaysClearsThatSession() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.signIn()
        fixture.http.respond { _, _ in (401, Data()) }
        try await fixture.client.logout()
        let cleared = try await fixture.sessions.read()
        XCTAssertNil(cleared)
        let request = try XCTUnwrap(fixture.http.requests.first)
        XCTAssertEqual(request.url?.path, "/v2/auth/logout")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + session.accessToken)

        // Signing out works when Cloud is unavailable or offline: the local session always ends.
        try await fixture.signIn()
        fixture.http.respond { _, _ in (503, Data()) }
        try await fixture.client.logout()
        let afterOutage = try await fixture.sessions.read()
        XCTAssertNil(afterOutage)
        try await fixture.signIn()
        fixture.http.respond { _, _ in throw URLError(.notConnectedToInternet) }
        try await fixture.client.logout()
        let afterOffline = try await fixture.sessions.read()
        XCTAssertNil(afterOffline)
    }

    func testAccountInfoRefreshesStoredIdentifierAndDeleteConfirmsAccount() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.signIn(identifier: "")
        fixture.http.respond { request, _ in
            request.httpMethod == "GET"
                ? ScriptedCloudHTTP.json(.object(["email": .string(""), "phone": .string("13800000000"), "hasPassword": .bool(false)]))
                : (204, Data())
        }
        let info = try await fixture.client.accountInfo()
        XCTAssertEqual(info, CloudAccountInfo(email: "", phone: "13800000000", hasPassword: false))
        let refreshed = try await fixture.sessions.read()
        XCTAssertEqual(refreshed?.identifier, "13800000000")
        XCTAssertEqual(refreshed?.accessToken, session.accessToken)
        XCTAssertEqual(maskIdentifier(refreshed?.identifier), "138****0000")
        XCTAssertEqual(maskIdentifier("someone@example.test"), "s***@example.test")
        XCTAssertEqual(maskIdentifier(nil), "账号与安全")

        try await fixture.client.deleteAccount()
        let delete = try XCTUnwrap(fixture.http.requests("DELETE", "/v2/account").first)
        XCTAssertEqual(delete.jsonBody, .object(["confirmAccountId": .string(session.accountId)]))
        let cleared = try await fixture.sessions.read()
        XCTAssertNil(cleared)
    }
}
