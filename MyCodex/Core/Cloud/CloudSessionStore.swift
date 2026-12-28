import Foundation

struct CloudSession: Codable, Equatable, Sendable {
    let accountId: String
    let deviceId: String
    let accessToken: String
    var identifier: String

    var identity: CloudIdentity { CloudIdentity(accountId: accountId, deviceId: deviceId, identifier: identifier) }
}

/// The device session lives in this device's Keychain only. Every change is published so the
/// app shell can react to sign-out, account switching and a session rejected by Cloud.
actor CloudSessionStore {
    static let account = "cloud-session-v2"
    private let store: any SecretStore
    private var observers: [UUID: AsyncStream<CloudIdentity?>.Continuation] = [:]

    init(store: any SecretStore = KeychainSecretStore()) { self.store = store }

    func read() throws -> CloudSession? {
        guard let data = try store.read(account: Self.account) else { return nil }
        guard data.count <= 8_192 else { throw PersistenceError.corruptRecord }
        let session: CloudSession
        do { session = try JSONDecoder().decode(CloudSession.self, from: data) }
        catch { throw PersistenceError.corruptRecord }
        guard UUID(uuidString: session.accountId) != nil, UUID(uuidString: session.deviceId) != nil,
              !session.accessToken.isEmpty, session.accessToken.utf8.count <= 4_096 else { throw PersistenceError.corruptRecord }
        return session
    }

    func save(_ session: CloudSession) throws {
        try store.write(JSONEncoder().encode(session), account: Self.account)
        publish(session.identity)
    }

    /// A late failure for an older session must not sign out a newer one.
    func clearIfCurrent(token: String) throws {
        guard let current = try? read(), current.accessToken == token else { return }
        try store.remove(account: Self.account)
        publish(nil)
    }

    /// Removes a record that can no longer be decoded, after the user chose to sign in again.
    func discardUnreadable() throws {
        try store.remove(account: Self.account)
        publish(nil)
    }

    func updateIdentifierIfCurrent(token: String, identifier: String) throws {
        guard var session = try read(), session.accessToken == token,
              !identifier.isEmpty, identifier != session.identifier else { return }
        session.identifier = identifier
        try save(session)
    }

    func changes() -> AsyncStream<CloudIdentity?> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(4)) { continuation in
            observers[id] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        }
    }

    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
    private func publish(_ identity: CloudIdentity?) { for observer in observers.values { observer.yield(identity) } }
}
