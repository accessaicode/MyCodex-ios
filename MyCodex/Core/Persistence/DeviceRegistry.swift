import CryptoKit
import Foundation

/// Scope of all local state for one target: Cloud account, target and this controller device.
struct BindingID: Codable, Hashable, Sendable {
    let tenantId: String
    let hostId: String
    let deviceId: String

    var storageKey: String {
        let components = [tenantId, hostId, deviceId]
        let data = components.reduce(into: Data()) { output, value in
            output.append(contentsOf: value.utf8)
            output.append(0)
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// A target this phone connected to through Cloud v2. The host keys were pinned on first use
/// by `CloudClient.select`; nothing here is trusted without the matching pin.
struct TrustedBinding: Codable, Equatable, Sendable, Identifiable {
    let id: BindingID
    let computerId: String
    let hostName: String
    let hostSigningPublicKey: Data
    let hostAgreementPublicKey: Data
    let deviceSigningPublicKey: Data
    let deviceAgreementPublicKey: Data
    let hostKeyVersion: Int64
    let deviceKeyVersion: Int64
    let bindingVersion: Int64

    var tenantId: String { id.tenantId }
    var hostId: String { id.hostId }
    var deviceId: String { id.deviceId }
    var displayName: String { hostName.isEmpty ? hostId : hostName }

    func validate() throws {
        guard [id.tenantId, id.hostId, id.deviceId, computerId].allSatisfy({ UUID(uuidString: $0) != nil }),
              hostName.utf8.count <= 1024, hostKeyVersion > 0, deviceKeyVersion > 0, bindingVersion > 0,
              hostSigningPublicKey != hostAgreementPublicKey,
              deviceSigningPublicKey != deviceAgreementPublicKey else {
            throw PersistenceError.invalidBinding
        }
        do {
            _ = try P256.Signing.PublicKey(x963Representation: hostSigningPublicKey)
            _ = try P256.KeyAgreement.PublicKey(x963Representation: hostAgreementPublicKey)
            _ = try P256.Signing.PublicKey(x963Representation: deviceSigningPublicKey)
            _ = try P256.KeyAgreement.PublicKey(x963Representation: deviceAgreementPublicKey)
        } catch { throw PersistenceError.invalidBinding }
    }
}

struct DeviceRegistrySnapshot: Codable, Equatable, Sendable {
    let schemaVersion: Int
    var bindings: [TrustedBinding]
    var selectedID: BindingID?

    var selectedBinding: TrustedBinding? {
        bindings.first { $0.id == selectedID }
    }
}

actor DeviceRegistry {
    static let account = "trusted-bindings-v2"
    /// Pairing bindings from Cloud v1 builds; Windows no longer accepts them.
    static let legacyAccount = "trusted-bindings-v1"
    private let store: any SecretStore

    init(store: any SecretStore = KeychainSecretStore()) {
        self.store = store
    }

    func snapshot() throws -> DeviceRegistrySnapshot {
        guard let data = try store.read(account: Self.account) else {
            return DeviceRegistrySnapshot(schemaVersion: 2, bindings: [], selectedID: nil)
        }
        return try Self.decode(data)
    }

    /// Only a target pinned and verified by a successful connection may be saved.
    func saveVerified(_ binding: TrustedBinding) throws {
        try binding.validate()
        var state = try snapshot()
        if let index = state.bindings.firstIndex(where: { $0.id == binding.id }) {
            state.bindings[index] = binding
        } else {
            guard state.bindings.count < 100 else { throw PersistenceError.recordTooLarge }
            state.bindings.append(binding)
        }
        state.selectedID = binding.id
        try persist(state)
    }

    func select(_ id: BindingID?) throws {
        var state = try snapshot()
        guard id == nil || state.bindings.contains(where: { $0.id == id }) else {
            throw PersistenceError.bindingNotFound
        }
        state.selectedID = id
        try persist(state)
    }

    /// Keeps only targets owned by the signed-in account and controller device.
    func retain(account: String?, device: String?) throws -> DeviceRegistrySnapshot {
        var state: DeviceRegistrySnapshot
        do { state = try snapshot() }
        catch PersistenceError.corruptRecord, PersistenceError.invalidBinding {
            // Targets can be chosen again from Cloud; drafts are stored separately and stay.
            try store.remove(account: Self.account)
            state = DeviceRegistrySnapshot(schemaVersion: 2, bindings: [], selectedID: nil)
        }
        let kept = state.bindings.filter { $0.tenantId == account && $0.deviceId == device }
        guard kept.count != state.bindings.count else { return state }
        state.bindings = kept
        if let selected = state.selectedID, !kept.contains(where: { $0.id == selected }) { state.selectedID = nil }
        try persist(state)
        return state
    }

    /// Returns the scopes of retired v1 bindings so their local files can be removed first.
    func legacyBindingIDs() throws -> [BindingID] {
        guard let data = try store.read(account: Self.legacyAccount) else { return [] }
        struct Legacy: Decodable { struct Item: Decodable { let id: BindingID }; let bindings: [Item] }
        return (try? JSONDecoder().decode(Legacy.self, from: data))?.bindings.map(\.id) ?? []
    }

    func removeLegacy() throws { try store.remove(account: Self.legacyAccount) }

    private func persist(_ state: DeviceRegistrySnapshot) throws {
        let data = try JSONEncoder().encode(state)
        guard data.count <= 512 * 1024 else { throw PersistenceError.recordTooLarge }
        try store.write(data, account: Self.account)
    }

    static func decode(_ data: Data) throws -> DeviceRegistrySnapshot {
        guard data.count <= 512 * 1024 else { throw PersistenceError.corruptRecord }
        let state: DeviceRegistrySnapshot
        do { state = try JSONDecoder().decode(DeviceRegistrySnapshot.self, from: data) }
        catch { throw PersistenceError.corruptRecord }
        guard state.schemaVersion == 2 else { throw PersistenceError.unsupportedSchema }
        guard state.bindings.count <= 100,
              Set(state.bindings.map(\.id)).count == state.bindings.count,
              state.selectedID == nil || state.bindings.contains(where: { $0.id == state.selectedID }) else {
            throw PersistenceError.corruptRecord
        }
        for binding in state.bindings { try binding.validate() }
        return state
    }
}
