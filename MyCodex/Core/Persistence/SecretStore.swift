import Foundation
import Security

enum PersistenceError: Error, Equatable, Sendable {
    case temporarilyUnavailable
    case missingIdentity
    case corruptRecord
    case unsupportedSchema
    case alreadyExists
    case invalidBinding
    case bindingNotFound
    case trustReplacementRequiresPairing
    case keyOperationFailed
    case keychainFailure(Int32)
    case protectionUnavailable
    case recordTooLarge
    case submissionInProgress
    case submissionMismatch
    case emptySubmission
    case revisionExhausted
}

/// Synchronous operations make each actor's read-modify-write operation non-reentrant.
protocol SecretStore: Sendable {
    func read(account: String) throws -> Data?
    func insert(_ data: Data, account: String) throws
    func write(_ data: Data, account: String) throws
    func remove(account: String) throws
}

struct KeychainSecretStore: SecretStore {
    let service: String

    init(service: String = "app.mycodex.ios.trust.v1") {
        self.service = service
    }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false,
         kSecUseDataProtectionKeychain as String: true]
    }

    func read(account: String) throws -> Data? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try Self.check(status)
        guard let data = result as? Data else { throw PersistenceError.corruptRecord }
        return data
    }

    func insert(_ data: Data, account: String) throws {
        var query = query(account)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        try Self.check(SecItemAdd(query as CFDictionary, nil))
    }

    func write(_ data: Data, account: String) throws {
        let status = SecItemUpdate(query(account) as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            try insert(data, account: account)
        } else {
            try Self.check(status)
        }
    }

    func remove(account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        if status != errSecItemNotFound { try Self.check(status) }
    }

    private static func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecDuplicateItem: throw PersistenceError.alreadyExists
        case errSecInteractionNotAllowed, errSecNotAvailable, errSecAuthFailed:
            throw PersistenceError.temporarilyUnavailable
        case errSecDecode: throw PersistenceError.corruptRecord
        default: throw PersistenceError.keychainFailure(status)
        }
    }
}
