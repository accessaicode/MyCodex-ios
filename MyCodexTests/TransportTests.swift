import CryptoKit
import Foundation
import XCTest
@testable import MyCodex

/// ConnectionSession against a synthetic secure-remote-v2 host over a fake relay socket.
/// Tickets come from a scripted Cloud closure; no network is used.
@MainActor
final class TransportTests: XCTestCase {
    func testPayloadErrorsDoNotConfuseBusinessCode() throws {
        let ordinary = Data("{\"schemaVersion\":1,\"payloadType\":\"remote.response\",\"requestId\":\"r\",\"eventType\":\"example.result\",\"payload\":{\"code\":\"business_value\"}}".utf8)
        XCTAssertNil(try RemoteEvent.decode(ordinary, response: true).errorCode)
        let failure = Data("{\"schemaVersion\":1,\"payloadType\":\"remote.response\",\"requestId\":\"r\",\"eventType\":\"remote.error\",\"payload\":{\"code\":\"session_busy\"}}".utf8)
        XCTAssertEqual(try RemoteEvent.decode(failure, response: true).errorCode, "session_busy")
        XCTAssertEqual(TransportError.safeCode("/private/path token=secret"), "remote_error")
        let command = RemoteCommand(type: "coding.message.send", payload: .object(["sessionId": .string("business-session")]), requestID: "rpc-request", operationID: "operation")
        let wire = try JSONDecoder().decode(JSONValue.self, from: command.encoded(deviceID: "device"))
        XCTAssertEqual(wire["requestId"].stringValue, "rpc-request")
        XCTAssertEqual(wire["payload"]["sessionId"].stringValue, "business-session")
        XCTAssertEqual(wire["operationId"].stringValue, "operation")
        XCTAssertEqual(wire["schemaVersion"].intValue, 1, "Business payloads stay at schema 1 inside protocol v2")
    }

    func testRelayWebSocketRefusesNonWebSocketOrParameterizedTicketURLs() throws {
        for text in ["https://relay.example.test/v2/ws", "http://relay.example.test/v2/ws", "wss://relay.example.test/v2/ws?ticket=secret"] {
            let ticket = RelayTicket(url: try XCTUnwrap(URL(string: text)), token: "synthetic-ticket")
            XCTAssertThrowsError(try RelayWebSocket.open(ticket), text) { XCTAssertEqual($0 as? TransportError, .invalidEndpoint) }
        }
    }

    func testCloudHTTPDoesNotFollowRedirects() {
        let http = SystemCloudHTTP()
        let task = URLSession.shared.dataTask(with: URL(string: "https://cloud.example.invalid/v2/account")!)
        let response = HTTPURLResponse(url: URL(string: "https://cloud.example.invalid/v2/account")!, statusCode: 302, httpVersion: nil,
                                       headerFields: ["Location": "https://elsewhere.example.invalid/capture"])!
        let decision = RedirectDecision()
        http.urlSession(URLSession.shared, task: task, willPerformHTTPRedirection: response,
                        newRequest: URLRequest(url: URL(string: "https://elsewhere.example.invalid/capture")!)) { decision.record($0) }
        XCTAssertTrue(decision.called)
        XCTAssertNil(decision.request, "A credential-bearing Cloud request must never be redirected")
    }

    func testV2HandshakeUsesFreshCloudTicketAndControllerLabels() async throws {
        let fixture = try await TransportFixture.make(hosts: 2)
        let session = fixture.session()
        try await session.connect(binding: fixture.binding, identity: fixture.identity)
        let ready = await session.state()
        XCTAssertEqual(ready, .ready)
        XCTAssertEqual(fixture.desk.ticketsRequested, [fixture.binding.id])
        XCTAssertEqual(fixture.desk.socketsOpened.map(\.token), ["synthetic-ticket-1"])
        let host = fixture.hosts[0]
        let rawHello = await host.clientHelloJSON
        let hello = try XCTUnwrap(rawHello)
        XCTAssertEqual(hello["protocolVersion"].intValue, 2)
        XCTAssertEqual(hello["frameType"].stringValue, "session.client_hello")
        XCTAssertEqual(hello["direction"].stringValue, "controller_to_host")
        XCTAssertEqual(hello["tenantId"].stringValue, fixture.binding.tenantId)
        XCTAssertEqual(hello["hostId"].stringValue, fixture.binding.hostId)
        XCTAssertEqual(hello["deviceId"].stringValue, fixture.binding.deviceId)
        XCTAssertEqual(hello["bindingVersion"].intValue, fixture.binding.bindingVersion)
        let confirmed = await host.confirmedRole
        XCTAssertEqual(confirmed, "controller")
        let echo = try await session.request(RemoteCommand(type: "echo", payload: .object(["value": .string("合成")]), requestID: "first"))
        XCTAssertEqual(echo.requestId, "first")
        XCTAssertEqual(echo.payload["value"].stringValue, "合成")
        let commands = await host.receivedCommands
        let command = try XCTUnwrap(commands.first)
        XCTAssertEqual(command["deviceId"].stringValue, fixture.binding.deviceId)

        // A reconnect never reuses a single-use ticket or socket.
        await session.disconnect()
        let closed = await host.closes
        XCTAssertEqual(closed, 1)
        try await session.connect(binding: fixture.binding, identity: fixture.identity)
        XCTAssertEqual(fixture.desk.ticketsRequested.count, 2)
        XCTAssertEqual(fixture.desk.socketsOpened.map(\.token), ["synthetic-ticket-1", "synthetic-ticket-2"])
        _ = try await session.request(RemoteCommand(type: "echo"))
        let secondHostCommands = await fixture.hosts[1].receivedCommands.count
        XCTAssertEqual(secondHostCommands, 1)
        await session.disconnect()
    }

    func testRealCryptoSyntheticHostConcurrentRequestsRemainOrdered() async throws {
        let fixture = try await TransportFixture.make()
        let session = fixture.session()
        try await session.connect(binding: fixture.binding, identity: fixture.identity)
        try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0..<20 {
                group.addTask {
                    let event = try await session.request(RemoteCommand(type: "echo", payload: .object(["index": .int(Int64(index))]), requestID: "r-\(index)"))
                    return event.requestId ?? ""
                }
            }
            var ids = Set<String>()
            for try await id in group { ids.insert(id) }
            XCTAssertEqual(ids.count, 20)
        }
        let received = await fixture.host.receivedSequences
        XCTAssertEqual(received, Array(1...20).map(UInt64.init))
        await session.disconnect()
    }

    func testTicketCloudErrorsMapToTransportErrorsWithoutOpeningSocket() async throws {
        let cases: [(CloudError, TransportError)] = [
            (CloudError(status: 409, code: "host_starting"), .cloud(409, "host_starting")),
            (CloudError(status: 409, code: "host_offline"), .cloud(409, "host_offline")),
            (CloudError(status: 409, code: "target_key_changed"), .cloud(409, "target_key_changed")),
            (CloudError(status: 426, code: "host_upgrade_required"), .cloud(426, "host_upgrade_required")),
            (.signInRequired, .cloud(401, "sign_in_required")),
            (.network, .network)]
        for (cloud, expected) in cases {
            let fixture = try await TransportFixture.make()
            fixture.desk.ticketMode = .fail(cloud)
            let session = fixture.session()
            do { try await session.connect(binding: fixture.binding, identity: fixture.identity); XCTFail(cloud.code) }
            catch { XCTAssertEqual(error as? TransportError, expected, cloud.code) }
            let state = await session.state()
            XCTAssertEqual(state, .failed(expected), cloud.code)
            XCTAssertTrue(fixture.desk.socketsOpened.isEmpty, cloud.code)
            if case .cloud = expected { XCTAssertEqual(expected.errorDescription, cloud.userMessage) }
        }
    }

    func testTransportTimeoutWhileCloudOpensTargetNeverOpensSocket() async throws {
        let fixture = try await TransportFixture.make()
        fixture.desk.ticketMode = .hang
        let session = fixture.session(transportTimeout: .milliseconds(30))
        var thrown: TransportError?
        do { try await session.connect(binding: fixture.binding, identity: fixture.identity); XCTFail("A stalled ticket must time out") }
        catch { thrown = error as? TransportError }
        let state = await session.state()
        XCTAssertEqual(state, .failed(.timeout))
        XCTAssertNotNil(thrown)
        XCTAssertTrue(fixture.desk.socketsOpened.isEmpty)
        XCTAssertEqual(thrown, .timeout)
    }

    func testHandshakeTimeoutClosesSilentRelaySocket() async throws {
        let fixture = try await TransportFixture.make()
        await fixture.host.configure(silentHandshake: true)
        let session = fixture.session(handshakeTimeout: .milliseconds(30))
        do { try await session.connect(binding: fixture.binding, identity: fixture.identity); XCTFail("A silent host must not become ready") }
        catch { XCTAssertNotNil(error as? TransportError) }
        let state = await session.state()
        let closes = await fixture.host.closes
        XCTAssertEqual(state, .failed(.timeout))
        XCTAssertEqual(closes, 1)
        do { _ = try await session.request(RemoteCommand(type: "echo")); XCTFail("No request before a completed handshake") }
        catch { XCTAssertEqual(error as? TransportError, .disconnected) }
    }

    func testDeviceIdentityMismatchFailsBeforeRequestingTicket() async throws {
        let fixture = try await TransportFixture.make()
        let other = TestBindings.make(tenant: fixture.binding.tenantId, host: fixture.binding.hostId, device: fixture.binding.deviceId,
                                      computer: fixture.binding.computerId, hostKeys: fixture.hostKeys)
        let session = fixture.session()
        do { try await session.connect(binding: other, identity: fixture.identity); XCTFail("A binding for another device key must fail") }
        catch { XCTAssertEqual(error as? TransportError, .trustFailure) }
        let state = await session.state()
        XCTAssertEqual(state, .failed(.trustFailure))
        XCTAssertTrue(fixture.desk.ticketsRequested.isEmpty, "No ticket may be requested for a mismatched identity")
    }

    func testHostSigningKeyMismatchIsTrustFailure() async throws {
        let fixture = try await TransportFixture.make(hostSigner: P256.Signing.PrivateKey())
        let session = fixture.session()
        do { try await session.connect(binding: fixture.binding, identity: fixture.identity); XCTFail("An unpinned host key must be rejected") }
        catch { XCTAssertEqual(error as? TransportError, .trustFailure) }
        let state = await session.state()
        let closes = await fixture.host.closes
        let confirmed = await fixture.host.confirmedRole
        XCTAssertEqual(state, .failed(.trustFailure))
        XCTAssertEqual(closes, 1)
        XCTAssertNil(confirmed, "The controller must not confirm a host it could not verify")
    }

    func testCancellingConnectWhileCloudOpensTargetNeverOpensSocket() async throws {
        let fixture = try await TransportFixture.make()
        fixture.desk.ticketMode = .hang
        let session = fixture.session()
        let identity = fixture.identity, binding = fixture.binding
        let attempt = Task { try await session.connect(binding: binding, identity: identity) }
        await waitUntil { fixture.desk.ticketsRequested.count == 1 }
        attempt.cancel()
        do { try await attempt.value; XCTFail("Cancelled connect must not succeed") }
        catch { XCTAssertEqual(error as? TransportError, .cancelled) }
        let state = await session.state()
        XCTAssertEqual(state, .failed(.cancelled))
        XCTAssertTrue(fixture.desk.socketsOpened.isEmpty)
    }

    func testSwitchingTargetFinishesOldEventsAndReleasesOldRequests() async throws {
        let fixture = try await TransportFixture.make(hosts: 2)
        let session = fixture.session()
        try await session.connect(binding: fixture.binding, identity: fixture.identity)
        let oldEvents = await session.events()
        let pending = Task { try await session.request(RemoteCommand(type: "drop", requestID: "old-target", timeout: 5)) }
        await fixture.hosts[0].waitForCount(1)
        let second = TestBindings.make(tenant: fixture.binding.tenantId, device: fixture.binding.deviceId, hostKeys: fixture.hostKeys,
                                       deviceSigningKey: fixture.binding.deviceSigningPublicKey, deviceAgreementKey: fixture.binding.deviceAgreementPublicKey)
        try await session.connect(binding: second, identity: fixture.identity)
        do { _ = try await pending.value; XCTFail("A request for the old target must not survive the switch") }
        catch { XCTAssertEqual(error as? TransportError, .disconnected) }
        var lateEvents = 0
        for await _ in oldEvents { lateEvents += 1 }
        XCTAssertEqual(lateEvents, 0, "Event observers of the previous target are finished")
        let oldCloses = await fixture.hosts[0].closes
        XCTAssertEqual(oldCloses, 1)
        // A late frame on the old socket is never delivered to the new generation.
        try? await fixture.hosts[0].pushResponse(requestID: "old-target")
        let response = try await session.request(RemoteCommand(type: "echo", requestID: "new-target"))
        XCTAssertEqual(response.requestId, "new-target")
        let state = await session.state()
        XCTAssertEqual(state, .ready)
        XCTAssertEqual(fixture.desk.ticketsRequested, [fixture.binding.id, second.id])
        await session.disconnect()
    }

    func testPendingRequestLimitReportsQueueFull() async throws {
        let fixture = try await TransportFixture.make()
        let session = fixture.session()
        try await session.connect(binding: fixture.binding, identity: fixture.identity)
        var pending: [Task<RemoteEvent, any Error>] = []
        for index in 0..<64 {
            pending.append(Task { try await session.request(RemoteCommand(type: "drop", requestID: "held-\(index)", timeout: 10)) })
        }
        await fixture.host.waitForCount(64)
        do { _ = try await session.request(RemoteCommand(type: "echo")); XCTFail("The 65th outstanding request must be refused") }
        catch { XCTAssertEqual(error as? TransportError, .queueFull) }
        let state = await session.state()
        XCTAssertEqual(state, .ready, "Refusing one request does not close the channel")
        await session.disconnect()
        for task in pending {
            do { _ = try await task.value; XCTFail("Held request must be released") }
            catch { XCTAssertEqual(error as? TransportError, .disconnected) }
        }
    }

    func testTimeoutAndDisconnectNeverReplayWrites() async throws {
        let fixture = try await TransportFixture.make()
        let session = fixture.session()
        try await session.connect(binding: fixture.binding, identity: fixture.identity)
        do {
            _ = try await session.request(RemoteCommand(type: "drop", requestID: "uncertain", timeout: 0.03))
            XCTFail("Expected timeout")
        } catch { XCTAssertEqual(error as? TransportError, .timeout) }
        let pending = Task { try await session.request(RemoteCommand(type: "drop", requestID: "disconnect", timeout: 2)) }
        await fixture.host.waitForCount(2)
        await session.disconnect()
        do { _ = try await pending.value; XCTFail("Expected disconnect") }
        catch { XCTAssertEqual(error as? TransportError, .disconnected) }
        let received = await fixture.host.receivedSequences
        XCTAssertEqual(received, [1, 2])
    }

    func testUncertainKeyFailuresNeverDemandIdentityReplacement() async throws {
        let fixture = try await TransportFixture.make()
        for failure in [PersistenceError.temporarilyUnavailable, .keyOperationFailed, .keychainFailure(-50), .missingIdentity] {
            let identity = DeviceIdentity(store: FailingIdentityStore(error: failure))
            let session = fixture.session()
            let expected: TransportError = failure == .missingIdentity ? .identityMissing : .identityUnavailable
            do { try await session.connect(binding: fixture.binding, identity: identity); XCTFail("Identity read should fail") }
            catch { XCTAssertEqual(error as? TransportError, expected) }
            let state = await session.state()
            XCTAssertEqual(state, .failed(expected))
        }
        XCTAssertTrue(fixture.desk.ticketsRequested.isEmpty)
    }

    func testInvalidSequenceClosesChannelAndReleasesPendingRequest() async throws {
        let fixture = try await TransportFixture.make()
        let session = fixture.session()
        try await session.connect(binding: fixture.binding, identity: fixture.identity)
        let pending = Task { try await session.request(RemoteCommand(type: "drop", timeout: 2)) }
        await fixture.host.waitForCount(1)
        try await fixture.host.pushEvent(sequenceOverride: 50)
        do { _ = try await pending.value; XCTFail("Expected invalid sequence") }
        catch { XCTAssertEqual(error as? TransportError, .trustFailure) }
        let state = await session.state()
        XCTAssertEqual(state, .failed(.trustFailure))
    }

    func testBoundedEventOverflowInvalidatesInsteadOfLosingApproval() async throws {
        let fixture = try await TransportFixture.make()
        let session = fixture.session()
        let events = await session.events()
        try await session.connect(binding: fixture.binding, identity: fixture.identity)
        for _ in 0..<65 { try await fixture.host.pushEvent() }
        for _ in 0..<1000 {
            if await session.state() == .failed(.queueFull) { break }
            await Task.yield()
        }
        let state = await session.state()
        XCTAssertEqual(state, .failed(.queueFull))
        withExtendedLifetime(events) {}
        await session.disconnect()
    }

    func testTamperedGCMTagIsTrustFailureAndReleasesPendingRequest() async throws {
        let fixture = try await TransportFixture.make()
        let session = fixture.session()
        try await session.connect(binding: fixture.binding, identity: fixture.identity)
        let pending = Task { try await session.request(RemoteCommand(type: "drop", timeout: 2)) }
        await fixture.host.waitForCount(1)
        try await fixture.host.pushEvent(corruptTag: true)
        do { _ = try await pending.value; XCTFail("A corrupt tag must reject the pending operation") }
        catch { XCTAssertEqual(error as? TransportError, .trustFailure) }
        let state = await session.state()
        XCTAssertEqual(state, .failed(.trustFailure))
        do { _ = try await session.request(RemoteCommand(type: "echo")); XCTFail("Failed channel must not accept writes") }
        catch { XCTAssertEqual(error as? TransportError, .disconnected) }
    }

    func testAuthenticatedMalformedJSONIsInvalidResponseInsteadOfNetworkFailure() async throws {
        let fixture = try await TransportFixture.make()
        let session = fixture.session()
        try await session.connect(binding: fixture.binding, identity: fixture.identity)
        let pending = Task { try await session.request(RemoteCommand(type: "drop", timeout: 2)) }
        await fixture.host.waitForCount(1)
        try await fixture.host.pushMalformedPayload()
        do { _ = try await pending.value; XCTFail("Malformed business JSON must invalidate the connection") }
        catch { XCTAssertEqual(error as? TransportError, .invalidResponse) }
        let state = await session.state()
        XCTAssertEqual(state, .failed(.invalidResponse))
    }

    func testStalledSocketWriteInvalidatesConnectionAndReleasesQueuedRequests() async throws {
        let fixture = try await TransportFixture.make()
        let session = fixture.session()
        try await session.connect(binding: fixture.binding, identity: fixture.identity)
        let blocked = Task { try await session.request(RemoteCommand(type: "hold-send", timeout: 0.2)) }
        await fixture.host.waitForCount(1)
        let queued = Task { try await session.request(RemoteCommand(type: "echo", timeout: 2)) }
        do { _ = try await blocked.value; XCTFail("Unfinished socket send must time out") }
        catch { XCTAssertEqual(error as? TransportError, .timeout) }
        do { _ = try await queued.value; XCTFail("The queued operation must be released with the failed transport") }
        catch { XCTAssertEqual(error as? TransportError, .timeout) }
        let state = await session.state()
        let sequences = await fixture.host.receivedSequences
        XCTAssertEqual(state, .failed(.timeout))
        XCTAssertEqual(sequences, [1], "A blocked write must not be replayed or followed by another write on that channel")
    }

    func testMissingPongInvalidatesIdleConnectionAndReleasesPendingRequest() async throws {
        let fixture = try await TransportFixture.make()
        await fixture.host.configure(holdPing: true)
        let session = fixture.session(heartbeatInterval: .milliseconds(20), heartbeatTimeout: .milliseconds(30))
        try await session.connect(binding: fixture.binding, identity: fixture.identity)
        let pending = Task { try await session.request(RemoteCommand(type: "drop", timeout: 2)) }
        await fixture.host.waitForCount(1)
        do { _ = try await pending.value; XCTFail("Missing pong must not leave the connection ready") }
        catch { XCTAssertEqual(error as? TransportError, .timeout) }
        let state = await session.state()
        let pings = await fixture.host.pings
        XCTAssertEqual(state, .failed(.timeout))
        XCTAssertEqual(pings, 1)
    }

    func testPingNetworkFailureClosesConnection() async throws {
        let fixture = try await TransportFixture.make()
        await fixture.host.configure(pingFailure: .network)
        let session = fixture.session(heartbeatInterval: .milliseconds(20), heartbeatTimeout: .milliseconds(100))
        try await session.connect(binding: fixture.binding, identity: fixture.identity)
        let pending = Task { try await session.request(RemoteCommand(type: "drop", timeout: 2)) }
        await fixture.host.waitForCount(1)
        do { _ = try await pending.value; XCTFail("Ping failure must invalidate the connection") }
        catch { XCTAssertEqual(error as? TransportError, .network) }
        let state = await session.state()
        XCTAssertEqual(state, .failed(.network))
    }

    func testDisconnectStopsSuccessfulHeartbeatsAndTheirDeadlines() async throws {
        let fixture = try await TransportFixture.make()
        let session = fixture.session(heartbeatInterval: .milliseconds(10), heartbeatTimeout: .milliseconds(20))
        try await session.connect(binding: fixture.binding, identity: fixture.identity)
        for _ in 0..<100 {
            if await fixture.host.pings >= 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await session.disconnect()
        let before = await fixture.host.pings
        XCTAssertGreaterThanOrEqual(before, 2)
        try await Task.sleep(for: .milliseconds(60))
        let after = await fixture.host.pings
        let state = await session.state()
        XCTAssertEqual(after, before)
        XCTAssertEqual(state, .disconnected, "An old heartbeat deadline must not fail a later generation")
    }

    func testLateCancelledTransportHandshakeAndSendDeadlinesCannotCloseReadyConnection() async throws {
        let fixture = try await TransportFixture.make()
        let clock = DelayedTransportDeadlines()
        let session = fixture.session(transportTimeout: .seconds(10), handshakeTimeout: .seconds(10), sleep: { try await clock.sleep($0) })
        try await session.connect(binding: fixture.binding, identity: fixture.identity)
        _ = try await session.request(RemoteCommand(type: "echo"))
        _ = try await session.request(RemoteCommand(type: "echo"))
        await clock.waitForCount(4) // Transport, handshake and two send deadlines.
        // Deliberately resume successfully after cancellation, as if a deadline had
        // already elapsed while waiting to re-enter the connection actor.
        await clock.releaseAll()
        for _ in 0..<100 { await Task.yield() }
        let state = await session.state()
        XCTAssertEqual(state, .ready)
        await session.disconnect()
        await clock.releaseAll()
    }

    func testLateCancelledPongDeadlinesCannotCloseHealthyConnection() async throws {
        let fixture = try await TransportFixture.make()
        let clock = DelayedTransportDeadlines()
        let session = fixture.session(heartbeatInterval: .milliseconds(10), handshakeTimeout: .seconds(10), sleep: { try await clock.sleep($0) })
        try await session.connect(binding: fixture.binding, identity: fixture.identity)
        await clock.waitForCount(3) // Handshake and two successful pings.
        await clock.releaseAll()
        for _ in 0..<100 { await Task.yield() }
        let state = await session.state()
        let pings = await fixture.host.pings
        XCTAssertEqual(state, .ready)
        XCTAssertGreaterThanOrEqual(pings, 2)
        await session.disconnect()
        await clock.releaseAll()
    }

    func testOldRequestDeadlineCannotCancelReusedRequestID() async throws {
        let fixture = try await TransportFixture.make()
        let clock = DelayedTransportDeadlines(.seconds(3))
        let session = fixture.session(sleep: { try await clock.sleep($0) })
        try await session.connect(binding: fixture.binding, identity: fixture.identity)
        _ = try await session.request(RemoteCommand(type: "echo", requestID: "reused-id", timeout: 3))
        await clock.waitForCount(2)
        let next = Task { try await session.request(RemoteCommand(type: "drop", requestID: "reused-id", timeout: 3)) }
        await fixture.host.waitForCount(2)
        await clock.waitForCount(4)
        await clock.releaseFirst(2)
        for _ in 0..<100 { await Task.yield() }
        try await fixture.host.pushResponse(requestID: "reused-id")
        let response = try await next.value
        XCTAssertEqual(response.eventType, "echo.result")
        await session.disconnect()
        await clock.releaseAll()
    }
}

private final class RedirectDecision: @unchecked Sendable {
    private let lock = NSLock()
    private var value: (called: Bool, request: URLRequest?) = (false, nil)
    var called: Bool { lock.withLock { value.called } }
    var request: URLRequest? { lock.withLock { value.request } }
    func record(_ request: URLRequest?) { lock.withLock { value = (true, request) } }
}

private struct FailingIdentityStore: SecretStore {
    let error: PersistenceError
    func read(account: String) throws -> Data? { throw error }
    func insert(_ data: Data, account: String) throws { throw error }
    func write(_ data: Data, account: String) throws { throw error }
    func remove(account: String) throws { throw error }
}

private actor DelayedTransportDeadlines {
    private let heldDuration: Duration
    private var continuations: [CheckedContinuation<Void, Never>] = []
    init(_ heldDuration: Duration = .seconds(10)) { self.heldDuration = heldDuration }
    func sleep(_ duration: Duration) async throws {
        if duration == heldDuration {
            await withCheckedContinuation { continuations.append($0) }
        } else { try await Task.sleep(for: duration) }
    }
    func waitForCount(_ count: Int) async {
        for _ in 0..<200 {
            if continuations.count >= count { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("The controlled transport deadlines were not scheduled")
    }
    func releaseAll() {
        let pending = continuations
        continuations.removeAll()
        pending.forEach { $0.resume() }
    }
    func releaseFirst(_ count: Int) {
        let pending = Array(continuations.prefix(count))
        continuations.removeFirst(min(count, continuations.count))
        pending.forEach { $0.resume() }
    }
}

/// Plays Cloud for ConnectionSession: issues numbered single-use tickets and hands out the
/// prepared host sockets in order.
private final class TicketDesk: @unchecked Sendable {
    enum Mode: Sendable { case issue, fail(CloudError), hang }
    private let lock = NSLock()
    private let hosts: [SyntheticHost]
    private var mode: Mode = .issue
    private var requested: [BindingID] = []
    private var opened: [RelayTicket] = []
    init(hosts: [SyntheticHost]) { self.hosts = hosts }
    var ticketMode: Mode {
        get { lock.withLock { mode } }
        set { lock.withLock { mode = newValue } }
    }
    var ticketsRequested: [BindingID] { lock.withLock { requested } }
    var socketsOpened: [RelayTicket] { lock.withLock { opened } }

    func issue(_ binding: TrustedBinding) async throws -> RelayTicket {
        let (mode, number) = lock.withLock { () -> (Mode, Int) in requested.append(binding.id); return (self.mode, requested.count) }
        switch mode {
        case .issue: return RelayTicket(url: URL(string: "wss://relay.example.test/v2/ws")!, token: "synthetic-ticket-\(number)")
        case .fail(let error): throw error
        case .hang:
            try await Task.sleep(for: .seconds(60))
            throw CloudError.network
        }
    }

    func open(_ ticket: RelayTicket) throws -> any RelaySocket {
        try lock.withLock { () throws -> any RelaySocket in
            guard opened.count < hosts.count else { throw TransportError.network }
            opened.append(ticket)
            return hosts[opened.count - 1]
        }
    }
}

private struct TransportFixture: Sendable {
    let identity: DeviceIdentity
    let binding: TrustedBinding
    let hostKeys: TestHostKeys
    let hosts: [SyntheticHost]
    let desk: TicketDesk
    let now: Int64
    var host: SyntheticHost { hosts[0] }

    static func make(hosts count: Int = 1, hostSigner: P256.Signing.PrivateKey? = nil) async throws -> Self {
        let identity = DeviceIdentity(store: MemorySecrets())
        let keys = try await identity.loadOrCreate(allowCreation: true)
        let hostKeys = TestHostKeys()
        let binding = TestBindings.make(device: keys.deviceId, hostKeys: hostKeys, deviceSigningKey: keys.signingKey,
                                        deviceAgreementKey: keys.agreementKey, deviceKeyVersion: keys.keyVersion)
        let now: Int64 = 1_790_000_000_000
        let hosts = (0..<count).map { _ in SyntheticHost(signing: hostSigner ?? hostKeys.signing, deviceSigningKey: keys.signingKey, now: now) }
        return Self(identity: identity, binding: binding, hostKeys: hostKeys, hosts: hosts, desk: TicketDesk(hosts: hosts), now: now)
    }

    func session(heartbeatInterval: Duration = .seconds(30), heartbeatTimeout: Duration = .seconds(10),
                 transportTimeout: Duration = .seconds(40), handshakeTimeout: Duration = .seconds(8),
                 sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) -> ConnectionSession {
        let desk = desk, now = now
        return ConnectionSession(ticket: { try await desk.issue($0) }, openSocket: { try desk.open($0) }, now: { now },
                                 heartbeatInterval: heartbeatInterval, heartbeatTimeout: heartbeatTimeout,
                                 transportTimeout: transportTimeout, handshakeTimeout: handshakeTimeout, sleep: sleep)
    }
}

/// The relay socket of a synthetic v2 host. It verifies the controller's signature and labels,
/// derives keys with CryptoKit and literal v2 labels, and echoes requests.
private actor SyntheticHost: RelaySocket {
    let signing: P256.Signing.PrivateKey
    let deviceSigningKey: Data
    let now: Int64
    var client: SessionHello?
    var clientHelloJSON: JSONValue?
    var keys: V2Keys?
    var complete = Data()
    var confirmedRole: String?
    var queue: [String] = []
    var receiver: CheckedContinuation<String, any Error>?
    var heldSend: CheckedContinuation<Void, any Error>?
    var heldPing: CheckedContinuation<Void, any Error>?
    var holdsPing = false
    var silentHandshake = false
    var pingFailure: TransportError?
    var pings = 0
    var closes = 0
    var closed = false
    var sequence: UInt64 = 1
    var receivedSequences: [UInt64] = []
    var receivedCommands: [JSONValue] = []

    init(signing: P256.Signing.PrivateKey, deviceSigningKey: Data, now: Int64) {
        self.signing = signing; self.deviceSigningKey = deviceSigningKey; self.now = now
    }

    func configure(holdPing: Bool = false, pingFailure: TransportError? = nil, silentHandshake: Bool = false) {
        holdsPing = holdPing; self.pingFailure = pingFailure; self.silentHandshake = silentHandshake
    }

    func send(_ text: String) async throws {
        guard !closed else { throw TransportError.disconnected }
        switch try SecureFrame.parse(Data(text.utf8)) {
        case .hello(let hello):
            guard hello.frameType == "session.client_hello", hello.direction == "controller_to_host",
                  p256Verify(publicKey: deviceSigningKey, signature: hello.signature, message: hello.transcript) else { throw TransportError.trustFailure }
            client = hello
            clientHelloJSON = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
            if silentHandshake { return }
            let ephemeral = P256.KeyAgreement.PrivateKey()
            let server = SessionHello(frameType: "session.server_hello", sessionId: hello.sessionId, route: hello.route, direction: "host_to_controller",
                                      bindingVersion: hello.bindingVersion, keyVersion: 1, ephemeralPublicKey: ephemeral.publicKey.x963Representation,
                                      nonce: Data(repeating: 4, count: 32), createdAt: now, signature: Data())
            let transcript = hello.transcript + V2Canon.field(hello.signature) + server.transcript
            let signature = try signing.signature(for: transcript).rawRepresentation
            complete = transcript + V2Canon.field(signature)
            let shared = try ephemeral.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: hello.ephemeralPublicKey))
            keys = V2Keys.derive(shared: shared, clientNonce: hello.nonce, serverNonce: server.nonce, complete: complete)
            enqueue(try server.signed(signature).encoded())
        case .confirmation(let confirmation):
            guard let client, let keys, confirmation.senderRole == "controller", confirmation.direction == "controller_to_host",
                  confirmation.confirmation == keys.confirmationMAC(complete: complete, role: "controller") else { throw TransportError.trustFailure }
            confirmedRole = confirmation.senderRole
            enqueue(try SessionConfirmation(sessionId: client.sessionId, route: client.route, direction: "host_to_controller", senderRole: "host",
                                            confirmation: keys.confirmationMAC(complete: complete, role: "host")).encoded())
        case .envelope(let envelope):
            guard let keys, envelope.kind == "rpc.request", envelope.sequence == UInt64(receivedSequences.count + 1),
                  envelope.nonce == V2Canon.nonce(prefix: keys.controllerPrefix, sequence: envelope.sequence) else { throw TransportError.trustFailure }
            receivedSequences.append(envelope.sequence)
            let data = try V2Keys.open(key: keys.controllerToHost, nonce: envelope.nonce, ciphertext: envelope.ciphertext, aad: envelope.aad)
            let command = try JSONDecoder().decode(JSONValue.self, from: data)
            receivedCommands.append(command)
            if command["commandType"].stringValue == "drop" { return }
            if command["commandType"].stringValue == "hold-send" {
                try await withCheckedThrowingContinuation { heldSend = $0 }
                return
            }
            // Yield inside send to expose actor reentrancy/order bugs in the client's drain loop.
            try await Task.sleep(for: .milliseconds(1))
            let response: JSONValue = .object(["schemaVersion": .int(1), "payloadType": .string("remote.response"), "requestId": command["requestId"],
                "eventType": .string("echo.result"), "payload": command["payload"]])
            try push(plaintext: JSONEncoder().encode(response), kind: "rpc.response")
        }
    }
    func receive() async throws -> String {
        if !queue.isEmpty { return queue.removeFirst() }
        guard !closed else { throw TransportError.disconnected }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }
    func close() async {
        closes += 1
        closed = true
        receiver?.resume(throwing: TransportError.disconnected); receiver = nil
        heldSend?.resume(throwing: TransportError.disconnected); heldSend = nil
        heldPing?.resume(throwing: TransportError.disconnected); heldPing = nil
    }
    func ping() async throws {
        guard !closed else { throw TransportError.disconnected }
        pings += 1
        if let pingFailure { throw pingFailure }
        if holdsPing { try await withCheckedThrowingContinuation { heldPing = $0 } }
    }
    func waitForCount(_ count: Int) async {
        for _ in 0..<2_000 {
            if receivedSequences.count >= count { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }
    func pushEvent(sequenceOverride: UInt64? = nil, corruptTag: Bool = false) throws {
        let value: JSONValue = .object(["schemaVersion": .int(1), "payloadType": .string("remote.event"), "eventType": .string("approval.requested"),
                                        "payload": .object(["requestId": .string(UUID().uuidString)])])
        try push(plaintext: JSONEncoder().encode(value), kind: "event", override: sequenceOverride, corruptTag: corruptTag)
    }
    func pushMalformedPayload() throws {
        try push(plaintext: Data("{\"schemaVersion\":".utf8), kind: "event")
    }
    func pushResponse(requestID: String) throws {
        let response: JSONValue = .object(["schemaVersion": .int(1), "payloadType": .string("remote.response"), "requestId": .string(requestID),
            "eventType": .string("echo.result"), "payload": .object([:])])
        try push(plaintext: JSONEncoder().encode(response), kind: "rpc.response")
    }
    private func push(plaintext: Data, kind: String, override: UInt64? = nil, corruptTag: Bool = false) throws {
        guard let keys, let client else { throw TransportError.handshakeFailed }
        let actual = override ?? sequence
        let nonce = V2Canon.nonce(prefix: keys.hostPrefix, sequence: actual)
        let envelope = SecureEnvelope(sessionId: client.sessionId, route: client.route, direction: "host_to_controller", kind: kind, messageId: UUID().uuidString,
            sequence: actual, createdAt: now, nonce: nonce, ciphertext: Data())
        var ciphertext = try V2Keys.seal(key: keys.hostToController, nonce: nonce, plaintext: plaintext, aad: envelope.aad)
        if corruptTag { ciphertext[ciphertext.count - 1] ^= 1 }
        let data = try envelope.encrypted(ciphertext).encoded()
        sequence += 1
        enqueue(data)
    }
    private func enqueue(_ data: Data) {
        let text = String(decoding: data, as: UTF8.self)
        if let receiver { self.receiver = nil; receiver.resume(returning: text) }
        else { queue.append(text) }
    }
}
