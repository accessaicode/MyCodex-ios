import CryptoKit
import Foundation
import Security

struct DevicePublicKeys: Equatable, Sendable {
    let deviceId: String
    let signingKey: Data
    let agreementKey: Data
    let keyVersion: Int64
}

actor DeviceIdentity {
    static let account = "device-identity-v1"
    private let store: any SecretStore

    init(store: any SecretStore = KeychainSecretStore()) {
        self.store = store
    }

    func loadOrCreate(allowCreation: Bool) throws -> DevicePublicKeys {
        if let record = try readRecord() { return try keys(record).publicKeys }
        guard allowCreation else { throw PersistenceError.missingIdentity }
        // A missing key must never silently rotate the identity of an existing binding.
        // Cloud registers a new identity as a new device, so targets saved for the lost one stay unusable.
        if let data = try store.read(account: DeviceRegistry.account) {
            let registry = try DeviceRegistry.decode(data)
            guard registry.bindings.isEmpty else { throw PersistenceError.missingIdentity }
        }
        let record: IdentityRecord
        do { record = try Self.generate() }
        catch { throw Self.operationError(error) }
        do {
            try store.insert(JSONEncoder().encode(record), account: Self.account)
        } catch PersistenceError.alreadyExists {
            return try publicKeys()
        }
        return try keys(record).publicKeys
    }

    func publicKeys() throws -> DevicePublicKeys {
        try keys(requiredRecord()).publicKeys
    }

    func sign(_ data: Data) throws -> Data {
        // Read protected storage for every operation; software keys cannot outlive a lock.
        let loaded = try keys(requiredRecord())
        do {
            switch loaded.signing {
            case .software(let key): return try key.signature(for: data).rawRepresentation
            case .enclave(let key): return try key.signature(for: data).rawRepresentation
            }
        } catch { throw Self.operationError(error) }
    }

    func sharedSecret(with publicKey: Data) throws -> SharedSecret {
        let peer = try P256.KeyAgreement.PublicKey(x963Representation: publicKey)
        let loaded = try keys(requiredRecord())
        do {
            switch loaded.agreement {
            case .software(let key): return try key.sharedSecretFromKeyAgreement(with: peer)
            case .enclave(let key): return try key.sharedSecretFromKeyAgreement(with: peer)
            }
        } catch { throw Self.operationError(error) }
    }

    private func requiredRecord() throws -> IdentityRecord {
        guard let record = try readRecord() else { throw PersistenceError.missingIdentity }
        return record
    }

    private func readRecord() throws -> IdentityRecord? {
        guard let data = try store.read(account: Self.account) else { return nil }
        guard data.count <= 16_384 else { throw PersistenceError.corruptRecord }
        let record: IdentityRecord
        do { record = try JSONDecoder().decode(IdentityRecord.self, from: data) }
        catch { throw PersistenceError.corruptRecord }
        guard record.schemaVersion == 1 else { throw PersistenceError.unsupportedSchema }
        guard UUID(uuidString: record.deviceId) != nil, record.keyVersion > 0,
              !record.signingRepresentation.isEmpty, !record.agreementRepresentation.isEmpty,
              record.signingRepresentation != record.agreementRepresentation else {
            throw PersistenceError.corruptRecord
        }
        return record
    }

    private func keys(_ record: IdentityRecord) throws -> LoadedKeys {
        let signing: SigningKey
        let agreement: AgreementKey
        do {
            switch record.kind {
            case .software:
                signing = .software(try P256.Signing.PrivateKey(rawRepresentation: record.signingRepresentation))
                agreement = .software(try P256.KeyAgreement.PrivateKey(rawRepresentation: record.agreementRepresentation))
            case .secureEnclave:
                // Loading an existing hardware key never falls back to a new software identity.
                signing = .enclave(try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: record.signingRepresentation))
                agreement = .enclave(try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: record.agreementRepresentation))
            }
        } catch { throw record.kind == .software ? PersistenceError.corruptRecord : Self.operationError(error) }
        let publicKeys = DevicePublicKeys(deviceId: record.deviceId, signingKey: signing.publicKey,
                                          agreementKey: agreement.publicKey, keyVersion: record.keyVersion)
        guard publicKeys.signingKey != publicKeys.agreementKey else { throw PersistenceError.corruptRecord }
        return LoadedKeys(signing: signing, agreement: agreement, publicKeys: publicKeys)
    }

    private static func generate() throws -> IdentityRecord {
        let signing: Data
        let agreement: Data
        let kind: IdentityRecord.Kind
        if SecureEnclave.isAvailable {
            var error: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(nil,
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .privateKeyUsage, &error) else {
                throw PersistenceError.keyOperationFailed
            }
            signing = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access).dataRepresentation
            agreement = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access).dataRepresentation
            kind = .secureEnclave
        } else {
            signing = P256.Signing.PrivateKey().rawRepresentation
            agreement = P256.KeyAgreement.PrivateKey().rawRepresentation
            kind = .software
        }
        return IdentityRecord(schemaVersion: 1, deviceId: UUID().uuidString.lowercased(), keyVersion: 1,
                              kind: kind, signingRepresentation: signing, agreementRepresentation: agreement)
    }

    static func operationError(_ error: any Error) -> PersistenceError {
        let failure = error as NSError
        if failure.domain == NSOSStatusErrorDomain,
           [Int(errSecInteractionNotAllowed), Int(errSecNotAvailable), Int(errSecAuthFailed)].contains(failure.code) {
            return .temporarilyUnavailable
        }
        // An unclassified hardware failure is not evidence that the durable identity was lost.
        return .keyOperationFailed
    }

    private struct IdentityRecord: Codable {
        enum Kind: String, Codable { case software, secureEnclave }
        let schemaVersion: Int
        let deviceId: String
        let keyVersion: Int64
        let kind: Kind
        let signingRepresentation: Data
        let agreementRepresentation: Data
    }

    private enum SigningKey {
        case software(P256.Signing.PrivateKey)
        case enclave(SecureEnclave.P256.Signing.PrivateKey)
        var publicKey: Data {
            switch self {
            case .software(let key): key.publicKey.x963Representation
            case .enclave(let key): key.publicKey.x963Representation
            }
        }
    }

    private enum AgreementKey {
        case software(P256.KeyAgreement.PrivateKey)
        case enclave(SecureEnclave.P256.KeyAgreement.PrivateKey)
        var publicKey: Data {
            switch self {
            case .software(let key): key.publicKey.x963Representation
            case .enclave(let key): key.publicKey.x963Representation
            }
        }
    }

    private struct LoadedKeys {
        let signing: SigningKey
        let agreement: AgreementKey
        let publicKeys: DevicePublicKeys
    }
}
