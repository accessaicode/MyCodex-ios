import CryptoKit
import Foundation

protocol CloudHTTP: Sendable {
    /// Returns the HTTP status and body. Transport failures throw.
    func send(_ request: URLRequest) async throws -> (Int, Data)
}

/// Cloud requests never follow redirects, never store cookies or cached replies, and use the
/// system's normal certificate validation for the configured HTTPS origin.
final class SystemCloudHTTP: NSObject, CloudHTTP, URLSessionTaskDelegate, Sendable {
    static let maximumResponseBytes = 2 * 1024 * 1024
    private let session: URLSession

    override init() {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        session = URLSession(configuration: config)
        super.init()
    }

    deinit { session.invalidateAndCancel() }

    func send(_ request: URLRequest) async throws -> (Int, Data) {
        let (bytes, response) = try await session.bytes(for: request, delegate: self)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, response.expectedContentLength <= Self.maximumResponseBytes else {
            throw CloudError.invalidResponse
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < Self.maximumResponseBytes else { throw CloudError.invalidResponse }
            data.append(byte)
        }
        return (http.statusCode, data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Account, computer pairing, target directory and relay tickets for MyCodex Cloud v2.
/// Mirrors Android `CloudDirectory`; signatures use this installation's device identity.
actor CloudClient {
    nonisolated let configuration: CloudConfiguration
    let sessions: CloudSessionStore
    nonisolated let wake: WakePermission
    private let identity: DeviceIdentity
    private let http: any CloudHTTP
    private let pins: any SecretStore
    private let defaults: UserDefaults
    private let deviceName: @Sendable () -> String
    private let uptime: @Sendable () -> TimeInterval
    private let sleep: @Sendable (Duration) async throws -> Void
    private var sentCodes: [String: SentCode] = [:]
    private var lastRecorded: (code: DiagnosticCode, at: TimeInterval)?
    /// The last sign-out did not reach Cloud, so the old session (and the push registration bound
    /// to it) may stay valid there until it expires.
    private(set) var signOutUnconfirmed = false
    static let pinAccount = "cloud-target-pins-v2"

    init(configuration: CloudConfiguration, identity: DeviceIdentity, sessions: CloudSessionStore = CloudSessionStore(),
         http: any CloudHTTP = SystemCloudHTTP(), pins: any SecretStore = KeychainSecretStore(),
         defaultsSuite: String? = nil, deviceName: @escaping @Sendable () -> String = { "iPhone" },
         uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.configuration = configuration
        self.identity = identity
        self.sessions = sessions
        self.http = http
        self.pins = pins
        self.defaults = defaultsSuite.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        self.deviceName = deviceName
        self.uptime = uptime
        self.wake = WakePermission(uptime: uptime)
        self.sleep = sleep
    }

    // MARK: Session

    func currentIdentity() async throws -> CloudIdentity? { try await sessions.read()?.identity }

    private func current() async throws -> CloudSession {
        guard let session = try await sessions.read() else { throw CloudError.signInRequired }
        return session
    }

    func owns(_ binding: TrustedBinding) async -> Bool {
        guard let session = try? await sessions.read() else { return false }
        return session.accountId == binding.tenantId && session.deviceId == binding.deviceId
    }

    // MARK: Verification codes, sign-in and account

    func sentCode(identifier: String, purpose: String) async -> SentCode? {
        let account = try? await sessions.read()?.accountId
        let owner = purpose.hasPrefix("bind") ? account : nil
        guard let code = sentCodes[purpose], code.matches(identifier, owner: owner, now: uptime()) else { return nil }
        return code
    }

    @discardableResult
    func requestCode(identifier: String, purpose: String) async throws -> String {
        let binding = purpose == "bindEmail" || purpose == "bindPhone"
        let session = binding ? try await current() : nil
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let response = binding
            ? try await call("/v2/account/contacts/request", body: ["identifier": .string(trimmed)], session: session)
            : try await call("/v2/auth/request", body: ["identifier": .string(trimmed), "purpose": .string(purpose)])
        guard let challenge = response["challengeId"].stringValue, !challenge.isEmpty, challenge.utf8.count <= 256 else {
            throw CloudError.invalidResponse
        }
        if purpose != "login" {
            sentCodes[purpose] = SentCode(identifier: trimmed, challenge: challenge, sentAt: uptime(), account: session?.accountId)
        }
        return challenge
    }

    func login(challenge: String, code: String, password: String, identifier: String) async throws {
        let local = try await identity.loadOrCreate(allowCreation: true)
        let name = Self.cleanDeviceName(deviceName())
        let signing = SecureProtocol.encode(local.signingKey), agreement = SecureProtocol.encode(local.agreementKey)
        let proof = ["mycodex-cloud-v2", "login", configuration.environment, challenge, name, "controller", "ios", signing, agreement]
            .joined(separator: "\n")
        let signature = try await identity.sign(Data(proof.utf8))
        let response = try await call("/v2/auth/verify", body: [
            "challengeId": .string(challenge), "code": .string(code), "password": .string(password),
            "name": .string(name), "role": .string("controller"), "platform": .string("ios"),
            "signingKey": .string(signing), "agreementKey": .string(agreement),
            "signature": .string(SecureProtocol.encode(signature))])
        guard let account = response["accountId"].stringValue.flatMap(Self.uuid),
              let device = response["deviceId"].stringValue.flatMap(Self.uuid),
              let token = response["accessToken"].stringValue, !token.isEmpty, token.utf8.count <= 4_096 else {
            throw CloudError.invalidResponse
        }
        signOutUnconfirmed = false
        try await sessions.save(CloudSession(accountId: account, deviceId: device, accessToken: token,
                                             identifier: identifier.trimmingCharacters(in: .whitespacesAndNewlines)))
        sentCodes.removeAll()
    }

    func accountInfo() async throws -> CloudAccountInfo {
        let session = try await current()
        let info = try await call("/v2/account", session: session)
        guard let email = info["email"].stringValue else { throw CloudError.invalidResponse }
        let phone = info["phone"].stringValue ?? ""
        if session.identifier.isEmpty || session.identifier.caseInsensitiveCompare(email) != .orderedSame && session.identifier != phone {
            try? await sessions.updateIdentifierIfCurrent(token: session.accessToken, identifier: email.isEmpty ? phone : email)
        }
        var membership: CloudMembership?
        if let m = info["membership"].objectValue {
            membership = CloudMembership(
                tier: m["tier"]?.stringValue ?? "free",
                active: m["active"]?.boolValue ?? false,
                expiresAt: m["expiresAt"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 },
                trialEligible: m["trialEligible"]?.boolValue ?? false,
                enforcementEnabled: m["enforcementEnabled"]?.boolValue ?? false
            )
        }
        return CloudAccountInfo(email: email, phone: phone, hasPassword: info["hasPassword"].boolValue ?? true, membership: membership)
    }

    /// Binds a contact when a challenge is given, otherwise unlinks it.
    func changeContact(identifier: String, password: String, challengeId: String?, code: String) async throws {
        var body: [String: JSONValue] = ["identifier": .string(identifier.trimmingCharacters(in: .whitespacesAndNewlines)),
                                         "password": .string(password)]
        if let challengeId { body["challengeId"] = .string(challengeId); body["code"] = .string(code) }
        _ = try await call("/v2/account/contacts", body: body, session: try await current(), method: challengeId == nil ? "DELETE" : "PUT")
        if let challengeId { sentCodes = sentCodes.filter { $0.value.challenge != challengeId } }
    }

    func deleteAccount() async throws {
        let session = try await current()
        _ = try await call("/v2/account", body: ["confirmAccountId": .string(session.accountId)], session: session, method: "DELETE")
        try await sessions.clearIfCurrent(token: session.accessToken)
    }

    /// Signing out always ends the local session; telling Cloud is best effort, so it also works
    /// offline or while Cloud is unavailable.
    func logout() async throws {
        guard let session = try await sessions.read() else { return }
        // Recorded before the session is cleared: observers of the sign-out read it. A 401 means
        // Cloud no longer holds the session either.
        signOutUnconfirmed = false
        do { _ = try await call("/v2/auth/logout", body: [:], session: session) }
        catch let error as CloudError where error.status == 401 {}
        catch { signOutUnconfirmed = true }
        try await sessions.clearIfCurrent(token: session.accessToken)
    }

    /// The user gave up an unreadable session record. Cloud never hears of it, so the session
    /// it held may still be live there.
    func discardUnreadableSession() async throws {
        signOutUnconfirmed = true
        try await sessions.discardUnreadable()
    }

    /// Identifies the current session without exposing its token. Cloud binds the push
    /// registration to the session, so a new session (a password change) registers again.
    func sessionKey() async -> String? {
        guard let session = try? await sessions.read() else { return nil }
        return SHA256.hash(data: Data(session.accessToken.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Push

    /// Cloud delivers this account's task reminders to the APNs token (raw bytes as hex). The
    /// registration is bound to the current session, so signing out ends it.
    func registerPush(token: String) async throws {
        _ = try await call("/v2/notifications/apns", body: ["token": .string(token)], session: try await current(), method: "PUT")
    }

    /// The user turned notifications off: Cloud stops delivering to this session.
    func unregisterPush() async throws {
        _ = try await call("/v2/notifications/apns", session: try await current(), method: "DELETE")
    }

    // MARK: Directory

    func notices(before: Int64 = 0) async throws -> (notices: [CloudNotice], nextBefore: Int64) {
        let response = try await call("/v2/notifications" + (before > 0 ? "?before=\(before)" : ""), session: try await current())
        guard let rows = response["events"].arrayValue, let next = response["nextBefore"].intValue else { throw CloudError.invalidResponse }
        let notices = try rows.map { row -> CloudNotice in
            guard let event = row["eventId"].stringValue, let target = row["targetId"].stringValue,
                  let session = row["sessionId"].stringValue, let kind = row["kind"].stringValue else { throw CloudError.invalidResponse }
            let mode = row["mode"].stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "coding"
            return CloudNotice(eventId: event, targetId: target, sessionId: session, mode: mode, kind: kind,
                               occurredAt: row["occurredAt"].stringValue.flatMap { $0.isEmpty ? nil : $0 })
        }
        return (notices, next)
    }

    func peers() async throws -> [CloudPeer] {
        let response = try await call("/v2/peers", session: try await current())
        guard let rows = response["peers"].arrayValue else { throw CloudError.invalidResponse }
        return try rows.map { row in
            let device = row["device"]
            guard let id = device["id"].stringValue.flatMap(Self.uuid), let name = device["name"].stringValue,
                  let state = row["state"].stringValue, let request = row["requestId"].stringValue,
                  let signing = device["signingKey"].stringValue, let agreement = device["agreementKey"].stringValue,
                  let online = row["online"].boolValue else { throw CloudError.invalidResponse }
            return CloudPeer(id: id, name: name, state: state, request: request, signingKey: signing, agreementKey: agreement,
                             online: online, hasLegacyAccess: row["hasLegacyAccess"].boolValue ?? false)
        }
    }

    /// `invite`, `accept` or `revoke`, signed by this device.
    func pair(_ peer: CloudPeer, action: String) async throws {
        let session = try await current()
        let request = action == "invite" ? "" : peer.request
        let proof = ["mycodex-cloud-v2", "pair", configuration.environment, session.accountId, session.deviceId, peer.id,
                     peer.signingKey, peer.agreementKey, action, request.isEmpty ? "-" : request].joined(separator: "\n")
        let signature = try await identity.sign(Data(proof.utf8))
        _ = try await call("/v2/peers/" + peer.id, body: ["action": .string(action), "requestId": .string(request),
                                                          "signature": .string(SecureProtocol.encode(signature))], session: session)
    }

    func targets() async throws -> [CloudTarget] {
        let response = try await call("/v2/targets", session: try await current())
        guard let rows = response["targets"].arrayValue else { throw CloudError.invalidResponse }
        return try rows.map { row in
            guard let id = row["id"].stringValue.flatMap(Self.uuid), let computer = row["hostDeviceId"].stringValue.flatMap(Self.uuid),
                  let computerName = row["computerName"].stringValue, let name = row["name"].stringValue,
                  let grant = row["grant"].stringValue, let signing = row["signingKey"].stringValue,
                  let agreement = row["agreementKey"].stringValue else { throw CloudError.invalidResponse }
            return CloudTarget(id: id, computerId: computer, computer: computerName, name: name, grant: grant,
                               signingKey: signing, agreementKey: agreement,
                               protocolVersion: Int(row["protocolVersion"].intValue ?? 0), bindingVersion: row["bindingVersion"].intValue ?? 0)
        }.distinguishingNames()
    }

    func lastTarget(computer: String) async -> String? {
        guard let account = try? await sessions.read()?.accountId else { return nil }
        return defaults.string(forKey: "mycodex.cloud.last/\(account)/\(computer)")
    }

    func computerFor(account: String, target: String) -> String? {
        defaults.string(forKey: "mycodex.cloud.computer/\(account)/\(target)")
    }

    func rememberConnected(account: String, target: String) {
        guard let computer = computerFor(account: account, target: target) else { return }
        defaults.set(target, forKey: "mycodex.cloud.last/\(account)/\(computer)")
    }

    /// Pins a target's identity on first use and refuses a silent key change afterwards.
    func select(_ target: CloudTarget) async throws -> TrustedBinding? {
        let session = try await current()
        guard target.approved else { return nil }
        guard target.protocolVersion == 2 else { throw CloudError(status: 426, code: "host_upgrade_required") }
        guard target.bindingVersion > 0,
              let signing = try? SecureProtocol.decode(target.signingKey, count: 65), SecureCrypto.validPublicKey(signing),
              let agreement = try? SecureProtocol.decode(target.agreementKey, count: 65), SecureCrypto.validPublicKey(agreement),
              signing != agreement else { throw CloudError.invalidResponse }
        let name = pinName(session: session, target: target.id), value = target.signingKey + "." + target.agreementKey
        var stored = try loadPins()
        if let pinned = stored[name], pinned != value { throw CloudError(status: 409, code: "target_key_changed") }
        if stored[name] == nil {
            guard stored.count < 4_096 else { throw PersistenceError.recordTooLarge }
            stored[name] = value
            try pins.write(JSONEncoder().encode(stored), account: Self.pinAccount)
        }
        let local = try await identity.loadOrCreate(allowCreation: true)
        defaults.set(target.computerId, forKey: "mycodex.cloud.computer/\(session.accountId)/\(target.id)")
        let binding = TrustedBinding(id: BindingID(tenantId: session.accountId, hostId: target.id, deviceId: session.deviceId),
                                     computerId: target.computerId, hostName: target.computer + " · " + target.displayName,
                                     hostSigningPublicKey: signing, hostAgreementPublicKey: agreement,
                                     deviceSigningPublicKey: local.signingKey, deviceAgreementPublicKey: local.agreementKey,
                                     hostKeyVersion: 1, deviceKeyVersion: local.keyVersion, bindingVersion: target.bindingVersion)
        try binding.validate()
        return binding
    }

    /// Asks the computer to open the target when the user allowed it, then issues a single-use ticket for a fresh socket.
    func ticket(for binding: TrustedBinding) async throws -> RelayTicket {
        // Taken before the first request: a permit given later belongs to a newer connection.
        let permit = wake.current(for: binding.hostId)
        let session = try await current()
        guard binding.tenantId == session.accountId, binding.deviceId == session.deviceId else { throw CloudError.signInRequired }
        let expected = SecureProtocol.encode(binding.hostSigningPublicKey) + "." + SecureProtocol.encode(binding.hostAgreementPublicKey)
        guard try loadPins()[pinName(session: session, target: binding.hostId)] == expected else {
            throw CloudError(status: 409, code: "target_key_changed")
        }
        var opened = false
        if let permit { opened = try await open(permit, session: session) }
        // Without permission to wake, only an offline computer is certain to fail; otherwise just try to connect.
        if !opened, try await peers().contains(where: { $0.id == binding.computerId && !$0.online }) {
            throw CloudError(status: 409, code: "host_offline")
        }
        let ticket = try await call("/v2/relay/tickets", body: ["targetId": .string(binding.hostId)], session: session)
        guard let url = ticket["relayUrl"].stringValue, let token = ticket["ticket"].stringValue, !token.isEmpty,
              token.utf8.count <= 4_096 else { throw CloudError.invalidResponse }
        return RelayTicket(url: try configuration.validateSocket(url), token: token)
    }

    /// False when the permission was withdrawn before the computer had opened the target.
    private func open(_ permit: WakePermission.Permit, session: CloudSession) async throws -> Bool {
        defer { wake.report(permit, waiting: false) }
        while wake.isCurrent(permit) {
            if try await call("/v2/targets/\(permit.host)/open", body: [:], session: session)["ready"].boolValue == true { return true }
            wake.report(permit, waiting: true)
            try await sleep(.seconds(1))
        }
        guard wake.hasExpired(permit) else { return false }
        throw CloudError(status: 409, code: "host_starting")
    }

    // MARK: Transport

    private func pinName(session: CloudSession, target: String) -> String {
        [configuration.environment, session.accountId, session.deviceId, target].joined(separator: "/")
    }

    private func loadPins() throws -> [String: String] {
        guard let data = try pins.read(account: Self.pinAccount) else { return [:] }
        do { return try JSONDecoder().decode([String: String].self, from: data) }
        catch { throw PersistenceError.corruptRecord }
    }

    private func call(_ path: String, body: [String: JSONValue]? = nil, session: CloudSession? = nil,
                      method: String? = nil) async throws -> JSONValue {
        guard path.hasPrefix("/v2/"), !path.contains("#"), !path.contains(".."),
              let url = URL(string: configuration.origin.absoluteString + path) else { throw CloudError.endpointUnavailable }
        var request = URLRequest(url: url)
        request.httpMethod = method ?? (body == nil ? "GET" : "POST")
        request.setValue("2", forHTTPHeaderField: "MyCodex-Protocol")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(JSONValue.object(body))
        }
        if let session { request.setValue("Bearer " + session.accessToken, forHTTPHeaderField: "Authorization") }
        let status: Int, data: Data
        do { (status, data) = try await http.send(request) }
        catch let error as CloudError { await record(error); throw error }
        catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch { await record(CloudError.network); throw CloudError.network }
        guard (200..<300).contains(status) else {
            let code = (try? JSONDecoder().decode(JSONValue.self, from: data.prefix(4_096)))?["error"].stringValue
            if status == 401, let session { try? await sessions.clearIfCurrent(token: session.accessToken) }
            let error = CloudError(status: status, code: code.map(TransportError.safeCode) ?? "cloud_error")
            await record(error)
            throw error
        }
        if status == 204 || data.isEmpty { return .object([:]) }
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: data), value.objectValue != nil else {
            throw CloudError.invalidResponse
        }
        return value
    }

    /// Only the failure class is recorded; paths, bodies and tokens never enter diagnostics. The
    /// 4-second directory polls repeat the same failure while offline, so a repeat within a
    /// minute is not written again (it would push older connection history out of the ring).
    private func record(_ error: CloudError) async {
        let code = DiagnosticCode.classify(error), now = uptime()
        if let last = lastRecorded, last.code == code, now - last.at < 60 { return }
        lastRecorded = (code, now)
        await Diagnostics.shared.record(stage: .cloud, outcome: .failed, code: code)
    }

    static func uuid(_ value: String) -> String? { UUID(uuidString: value)?.uuidString.lowercased() }

    static func cleanDeviceName(_ value: String) -> String {
        let cleaned = String(value.trimmingCharacters(in: .whitespacesAndNewlines)
            .unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(64))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "iPhone" : cleaned
    }
}
