import CryptoKit
import Foundation
import UIKit
import XCTest
@testable import MyCodex

// Shared synthetic test doubles. Every key, identifier, token and address below is generated in the
// test process or is an obviously fictional `.test`/`.invalid` value.

// MARK: In-memory stores (names and APIs are relied on by other test files)

final class MemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    private var isLocked = false
    private var writesFail = false
    private var hook: (@Sendable (String) -> Void)?
    /// Runs before each write (outside the lock), e.g. to hold a write while a test acts.
    var writeHook: (@Sendable (String) -> Void)? {
        get { lock.withLock { hook } }
        set { lock.withLock { hook = newValue } }
    }
    var locked: Bool {
        get { lock.withLock { isLocked } }
        set { lock.withLock { isLocked = newValue } }
    }
    var failWrites: Bool {
        get { lock.withLock { writesFail } }
        set { lock.withLock { writesFail = newValue } }
    }
    var contents: [String: Data] { lock.withLock { values } }
    func read(account: String) throws -> Data? {
        try lock.withLock {
            if isLocked { throw PersistenceError.temporarilyUnavailable }
            return values[account]
        }
    }
    func insert(_ data: Data, account: String) throws {
        try lock.withLock {
            if isLocked || writesFail { throw PersistenceError.temporarilyUnavailable }
            if values[account] != nil { throw PersistenceError.alreadyExists }
            values[account] = data
        }
    }
    func write(_ data: Data, account: String) throws {
        writeHook?(account)
        try lock.withLock {
            if isLocked || writesFail { throw PersistenceError.temporarilyUnavailable }
            values[account] = data
        }
    }
    func remove(account: String) throws {
        try lock.withLock {
            if isLocked || writesFail { throw PersistenceError.temporarilyUnavailable }
            values.removeValue(forKey: account)
        }
    }
}

final class MemoryDraftFiles: DraftFileStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [DraftKey: Data] = [:]
    private var readsFail = false
    private var writesFail = false
    var failReads: Bool {
        get { lock.withLock { readsFail } }
        set { lock.withLock { readsFail = newValue } }
    }
    var failWrites: Bool {
        get { lock.withLock { writesFail } }
        set { lock.withLock { writesFail = newValue } }
    }
    func data(for key: DraftKey) -> Data? { lock.withLock { values[key] } }
    func read(_ key: DraftKey) throws -> Data? {
        try lock.withLock {
            if readsFail { throw PersistenceError.temporarilyUnavailable }
            return values[key]
        }
    }
    func write(_ data: Data, for key: DraftKey) throws {
        try lock.withLock {
            if writesFail { throw PersistenceError.temporarilyUnavailable }
            values[key] = data
        }
    }
    func removeAll(bindingID: BindingID) throws {
        lock.withLock { values = values.filter { $0.key.bindingID != bindingID } }
    }
}

// MARK: Identifiers, keys and bindings

enum TestIDs {
    static func make() -> String { UUID().uuidString.lowercased() }
}

/// A synthetic computer target whose private keys exist only in this test process.
struct TestHostKeys: Sendable {
    let signing = P256.Signing.PrivateKey()
    let agreement = P256.KeyAgreement.PrivateKey()
    var signingPublicKey: Data { signing.publicKey.x963Representation }
    var agreementPublicKey: Data { agreement.publicKey.x963Representation }
}

enum TestBindings {
    static func make(tenant: String = TestIDs.make(), host: String = TestIDs.make(), device: String = TestIDs.make(),
                     computer: String = TestIDs.make(), hostName: String = "合成电脑 · Windows",
                     hostKeys: TestHostKeys = TestHostKeys(), deviceSigningKey: Data? = nil, deviceAgreementKey: Data? = nil,
                     deviceKeyVersion: Int64 = 1, bindingVersion: Int64 = 1) -> TrustedBinding {
        TrustedBinding(id: BindingID(tenantId: tenant, hostId: host, deviceId: device), computerId: computer, hostName: hostName,
                       hostSigningPublicKey: hostKeys.signingPublicKey, hostAgreementPublicKey: hostKeys.agreementPublicKey,
                       deviceSigningPublicKey: deviceSigningKey ?? P256.Signing.PrivateKey().publicKey.x963Representation,
                       deviceAgreementPublicKey: deviceAgreementKey ?? P256.KeyAgreement.PrivateKey().publicKey.x963Representation,
                       hostKeyVersion: 1, deviceKeyVersion: deviceKeyVersion, bindingVersion: bindingVersion)
    }
}

// MARK: Independent secure-remote-v2 encoding used by the synthetic hosts and vector checks

/// Canonical transcript encoding written from the protocol description, not from app code.
enum V2Canon {
    static func field(_ value: Data) -> Data { withUnsafeBytes(of: UInt32(value.count).bigEndian) { Data($0) } + value }
    static func string(_ value: String) -> Data { field(Data(value.utf8)) }
    static func int64(_ value: Int64) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
    static func uint64(_ value: UInt64) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }

    static func confirmation(complete: Data, role: String) -> Data {
        string("MYCODEX-SESSION-CONFIRM-V2") + field(complete) + string(role)
    }
    static func nonce(prefix: Data, sequence: UInt64) -> Data { prefix + uint64(sequence) }
}

/// Session keys derived with CryptoKit and the literal v2 labels.
struct V2Keys: Sendable {
    let master: Data
    let controllerToHost: Data
    let hostToController: Data
    let controllerPrefix: Data
    let hostPrefix: Data
    let confirmation: Data

    static func derive(shared: SharedSecret, clientNonce: Data, serverNonce: Data, complete: Data) -> V2Keys {
        let master = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(SHA256.hash(data: clientNonce + serverNonce)),
                                                    sharedInfo: complete, outputByteCount: 32).withUnsafeBytes { Data($0) }
        return derive(master: master)
    }

    static func derive(master: Data) -> V2Keys {
        func key(_ label: String, _ count: Int) -> Data {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: master), salt: Data(), info: Data(label.utf8),
                                   outputByteCount: count).withUnsafeBytes { Data($0) }
        }
        return V2Keys(master: master, controllerToHost: key("controller to host key", 32), hostToController: key("host to controller key", 32),
                      controllerPrefix: key("controller to host nonce prefix", 4), hostPrefix: key("host to controller nonce prefix", 4),
                      confirmation: key("session confirmation", 32))
    }

    func confirmationMAC(complete: Data, role: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: V2Canon.confirmation(complete: complete, role: role), using: SymmetricKey(data: confirmation)))
    }

    static func seal(key: Data, nonce: Data, plaintext: Data, aad: Data) throws -> Data {
        let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: nonce), authenticating: aad)
        return Data(box.ciphertext) + Data(box.tag)
    }

    static func open(key: Data, nonce: Data, ciphertext: Data, aad: Data) throws -> Data {
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: ciphertext.dropLast(16), tag: ciphertext.suffix(16))
        return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
    }
}

func p256Verify(publicKey: Data, signature: Data, message: Data) -> Bool {
    guard let key = try? P256.Signing.PublicKey(x963Representation: publicKey),
          let parsed = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return false }
    return key.isValidSignature(parsed, for: message)
}

// MARK: Cloud HTTP double

/// Records every Cloud request and answers from a handler that also receives how many earlier
/// requests used the same method and path.
final class ScriptedCloudHTTP: CloudHTTP, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Int) async throws -> (Int, Data)
    private let lock = NSLock()
    private var handler: Handler
    private var recorded: [URLRequest] = []
    private var counts: [String: Int] = [:]

    init(_ handler: @escaping Handler = { _, _ in (404, Data()) }) { self.handler = handler }

    func respond(_ handler: @escaping Handler) { lock.withLock { self.handler = handler } }
    var requests: [URLRequest] { lock.withLock { recorded } }
    func requests(_ method: String, _ path: String) -> [URLRequest] {
        requests.filter { ($0.httpMethod ?? "GET") == method && $0.url?.path == path }
    }

    func send(_ request: URLRequest) async throws -> (Int, Data) {
        let (current, attempt) = lock.withLock { () -> (Handler, Int) in
            recorded.append(request)
            let route = (request.httpMethod ?? "GET") + " " + (request.url?.path ?? "")
            let count = counts[route, default: 0]
            counts[route] = count + 1
            return (handler, count)
        }
        return try await current(request, attempt)
    }

    static func json(_ value: JSONValue, status: Int = 200) -> (Int, Data) {
        (status, (try? JSONEncoder().encode(value)) ?? Data())
    }
}

extension URLRequest {
    var jsonBody: JSONValue { httpBody.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) } ?? .null }
}

/// A controllable monotonic or wall clock in seconds.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Double
    init(_ value: Double = 0) { self.value = value }
    var now: Double { lock.withLock { value } }
    var date: Date { Date(timeIntervalSince1970: now) }
    func set(_ value: Double) { lock.withLock { self.value = value } }
    func advance(_ seconds: Double) { lock.withLock { value += seconds } }
}

actor SleepRecorder {
    private(set) var durations: [Duration] = []
    func record(_ duration: Duration) { durations.append(duration) }
}

/// A CloudClient over in-memory Keychain records, a scripted HTTP endpoint and isolated defaults.
struct CloudFixture: Sendable {
    static let origin = "https://cloud.example.test"
    let secrets: MemorySecrets
    let identity: DeviceIdentity
    let sessions: CloudSessionStore
    let http: ScriptedCloudHTTP
    let uptime: TestClock
    let sleeps: SleepRecorder
    let suite: String
    let configuration: CloudConfiguration
    let client: CloudClient

    init(origin: String = CloudFixture.origin, environment: String = "production", deviceName: String = "Synthetic iPhone",
         secrets: MemorySecrets = MemorySecrets(), http: ScriptedCloudHTTP = ScriptedCloudHTTP()) throws {
        self.secrets = secrets
        identity = DeviceIdentity(store: secrets)
        sessions = CloudSessionStore(store: secrets)
        self.http = http
        let uptime = TestClock(1_000)
        self.uptime = uptime
        let sleeps = SleepRecorder()
        self.sleeps = sleeps
        suite = "com.mycodex.mobile.tests.cloud." + UUID().uuidString
        configuration = try CloudConfiguration(origin: origin, environment: environment)
        client = CloudClient(configuration: configuration, identity: identity, sessions: sessions, http: http, pins: secrets,
                             defaultsSuite: suite, deviceName: { deviceName }, uptime: { uptime.now },
                             sleep: { uptime.advance(Double($0.components.seconds)); await sleeps.record($0) })
    }

    @discardableResult
    func signIn(account: String = TestIDs.make(), device: String = TestIDs.make(), token: String = "synthetic-token-" + TestIDs.make(),
                identifier: String = "someone@example.test") async throws -> CloudSession {
        let session = CloudSession(accountId: account, deviceId: device, accessToken: token, identifier: identifier)
        try await sessions.save(session)
        return session
    }

    func target(id: String = TestIDs.make(), computer: String = TestIDs.make(), computerName: String = "合成电脑", name: String = "Windows",
                grant: String = "approved", keys: TestHostKeys = TestHostKeys(), protocolVersion: Int = 2, bindingVersion: Int64 = 1) -> CloudTarget {
        CloudTarget(id: id, computerId: computer, computer: computerName, name: name, grant: grant,
                    signingKey: SecureProtocol.encode(keys.signingPublicKey), agreementKey: SecureProtocol.encode(keys.agreementPublicKey),
                    protocolVersion: protocolVersion, bindingVersion: bindingVersion)
    }

    func cleanup() { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
}

// MARK: Connection double for AppEnvironment

/// A target connection that answers the recovery reads by default and records every command.
actor ScriptedConnection: ClientConnection {
    typealias Responder = @Sendable (RemoteCommand) async throws -> RemoteEvent
    private let connectError: (any Error)?
    private let responder: Responder?
    private var stateContinuations: [AsyncStream<ConnectionState>.Continuation] = []
    private var eventContinuations: [AsyncStream<RemoteEvent>.Continuation] = []
    private(set) var commands: [RemoteCommand] = []
    private(set) var connected: [BindingID] = []
    private(set) var disconnects = 0

    init(connectError: (any Error)? = nil, responder: Responder? = nil) {
        self.connectError = connectError; self.responder = responder
    }

    var commandTypes: [String] { commands.map(\.type) }

    func connect(binding: TrustedBinding, identity: DeviceIdentity) async throws {
        connected.append(binding.id)
        if let connectError { throw connectError }
        for continuation in stateContinuations { continuation.yield(.ready) }
    }
    func disconnect() {
        disconnects += 1
        stateContinuations.forEach { $0.finish() }; stateContinuations.removeAll()
        eventContinuations.forEach { $0.finish() }; eventContinuations.removeAll()
    }
    func states() -> AsyncStream<ConnectionState> { AsyncStream { stateContinuations.append($0) } }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { eventContinuations.append($0) } }
    func publish(_ state: ConnectionState) { stateContinuations.forEach { $0.yield(state) } }
    func emit(_ event: RemoteEvent) { eventContinuations.forEach { $0.yield(event) } }

    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        commands.append(command)
        if let responder { return try await responder(command) }
        return Self.standard(command)
    }

    static func standard(_ command: RemoteCommand) -> RemoteEvent {
        switch command.type {
        case "host.capabilities.get":
            return RemoteEvent(requestId: command.requestID, eventType: "host.capabilities.result", payload: .object(["capabilities": .array([])]))
        case "interaction.pending.list":
            return RemoteEvent(requestId: command.requestID, eventType: "interaction.pending.list.result", payload: .object(["events": .array([])]))
        case "coding.workspaces.list":
            return RemoteEvent(requestId: command.requestID, eventType: "coding.workspaces.list.result",
                               payload: .object(["workspaces": .array([.object(["id": .string("workspace"), "name": .string("合成项目")])])]))
        default:
            return RemoteEvent(requestId: command.requestID, operationId: command.operationID, eventType: command.type + ".result")
        }
    }
}

/// Hands out prepared connections in order. An unexpected extra connection fails closed.
final class ConnectionQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var queued: [any ClientConnection]
    private var made = 0
    init(_ connections: [any ClientConnection]) { queued = connections }
    var count: Int { lock.withLock { made } }
    func append(_ connection: any ClientConnection) { lock.withLock { queued.append(connection) } }
    func next() -> any ClientConnection {
        lock.withLock {
            made += 1
            return queued.isEmpty ? ScriptedConnection(connectError: TransportError.trustFailure) : queued.removeFirst()
        }
    }
}

/// One signed-in (or signed-out) account with its device identity, stores and isolated defaults.
@MainActor
final class EnvironmentHarness {
    let cloud: CloudFixture
    let registry: DeviceRegistry
    let account: String
    let device: String
    let deviceKeys: DevicePublicKeys
    let connections: ConnectionQueue
    let pendingSuite = "com.mycodex.mobile.tests.writes." + UUID().uuidString
    let defaultsSuite = "com.mycodex.mobile.tests.env." + UUID().uuidString
    let defaults: UserDefaults
    var secrets: MemorySecrets { cloud.secrets }
    var identity: DeviceIdentity { cloud.identity }
    private(set) var session: CloudSession?

    private init(cloud: CloudFixture, account: String, device: String, keys: DevicePublicKeys, connections: [any ClientConnection]) {
        self.cloud = cloud; self.account = account; self.device = device; deviceKeys = keys
        registry = DeviceRegistry(store: cloud.secrets)
        self.connections = ConnectionQueue(connections)
        defaults = UserDefaults(suiteName: defaultsSuite) ?? .standard
    }

    static func make(signedIn: Bool = true, bindingCount: Int = 0, connections: [any ClientConnection] = []) async throws -> EnvironmentHarness {
        let cloud = try CloudFixture()
        let keys = try await cloud.identity.loadOrCreate(allowCreation: true)
        let harness = EnvironmentHarness(cloud: cloud, account: TestIDs.make(), device: TestIDs.make(), keys: keys, connections: connections)
        if signedIn { harness.session = try await cloud.signIn(account: harness.account, device: harness.device) }
        for _ in 0..<bindingCount { try await harness.registry.saveVerified(harness.binding()) }
        return harness
    }

    /// A target owned by this account and controller device, keyed with this device's identity.
    func binding(host: String = TestIDs.make(), hostName: String? = nil, hostKeys: TestHostKeys = TestHostKeys()) -> TrustedBinding {
        TestBindings.make(tenant: account, host: host, device: device, hostName: hostName ?? "合成电脑 · 目标 \(host.prefix(4))", hostKeys: hostKeys,
                          deviceSigningKey: deviceKeys.signingKey, deviceAgreementKey: deviceKeys.agreementKey, deviceKeyVersion: deviceKeys.keyVersion)
    }

    func environment(drafts: DraftStore? = nil, navigation: NavigationSelectionStore? = nil, preferences: LocalPreferences? = nil,
                     diagnostics: Diagnostics? = nil, recents: RecentSessionStore? = nil,
                     sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                     jitter: @escaping @Sendable () -> Double = { 1 }) -> AppEnvironment {
        let connections = connections
        return AppEnvironment(cloud: cloud.client, registry: registry, identity: cloud.identity,
                              drafts: drafts ?? DraftStore(files: MemoryDraftFiles()),
                              navigation: navigation ?? NavigationSelectionStore(files: MemoryDraftFiles()),
                              preferences: preferences ?? LocalPreferences(defaults: defaults, playSound: { _ in }, playHaptic: {}),
                              diagnostics: diagnostics ?? Diagnostics(directory: FileManager.default.temporaryDirectory
                                .appendingPathComponent("MyCodex-TestDiagnostics-" + UUID().uuidString, isDirectory: true)),
                              recents: recents ?? RecentSessionStore(defaults: defaults),
                              pendingWrites: PendingRemoteWrites(suite: pendingSuite),
                              makeConnection: { connections.next() }, sleep: sleep, jitter: jitter)
    }

    func cleanup() {
        cloud.cleanup()
        for suite in [pendingSuite, defaultsSuite] { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    }
}

// MARK: Waiting

/// Polls until the condition holds, on the caller's actor. Records a failure (without throwing)
/// after about two seconds.
func waitUntil(isolation: isolated (any Actor)? = #isolation, _ message: String = "Condition did not become true",
               file: StaticString = #filePath, line: UInt = #line, _ condition: () async throws -> Bool) async {
    for _ in 0..<400 {
        if (try? await condition()) == true { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    XCTFail(message, file: file, line: line)
}
