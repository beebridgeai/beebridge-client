import Foundation
import Security
#if SWIFT_PACKAGE
import CredentialVault
#endif

/// Used only by the explicitly confirmed migration. Every password query has both a service and an account.
struct LegacyCredentialStore: Sendable {
    struct ID: Hashable, Sendable {
        let service: String
        let account: String

        static func pat(accountID: Int64, credentialID: UUID) -> Self {
            Self(service: "com.beeaicloud.BeeBridge.account.pat", account: "\(accountID).\(credentialID.uuidString)")
        }

        static func modelKey(accountID: Int64, keyID: Int64) -> Self {
            Self(service: modelService(accountID), account: String(keyID))
        }

        static func route(_ item: FileCredentialVault.Item, _ account: String) -> Self {
            Self(service: item.rawValue, account: account)
        }

        fileprivate static func modelService(_ accountID: Int64) -> String {
            "com.beeaicloud.BeeBridge.account.model-key.\(accountID)"
        }
    }

    struct Entry: Equatable, Sendable {
        let data: Data
        let reference: Data
    }

    struct Operations: Sendable {
        let copy: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
        let delete: @Sendable (CFDictionary) -> OSStatus

        static let system = Self(copy: { SecItemCopyMatching($0, $1) }, delete: { SecItemDelete($0) })
    }

    var operations = Operations.system

    func modelKeyIDs(accountID: Int64) throws -> [Int64] {
        try accounts(service: ID.modelService(accountID)).compactMap {
            guard let id = Int64($0), id > 0, String(id) == $0 else { return nil }
            return id
        }.sorted()
    }

    func routeIDs(_ item: FileCredentialVault.Item) throws -> Set<UUID> {
        Set(try accounts(service: item.rawValue).compactMap {
            guard let id = UUID(uuidString: $0), id.uuidString.lowercased() == $0 else { return nil }
            return id
        })
    }

    /// Lists account attributes only, within one explicitly chosen BeeBridge service.
    private func accounts(service: String) throws -> Set<String> {
        var attributes = query(service: service)
        attributes[kSecReturnAttributes as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitAll
        guard let matches = try copy(attributes) else { return [] }
        guard let records = matches as? [[String: Any]] else { throw CredentialMigration.Problem.keychain }
        return Set(records.compactMap { $0[kSecAttrAccount as String] as? String })
    }

    func read(_ id: ID) throws -> Entry? {
        var attributes = query(service: id.service, account: id.account)
        attributes[kSecReturnData as String] = true
        attributes[kSecReturnPersistentRef as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        guard let match = try copy(attributes) else { return nil }
        guard let record = match as? [String: Any], let data = record[kSecValueData as String] as? Data,
              let reference = record[kSecValuePersistentRef as String] as? Data, !reference.isEmpty else {
            throw CredentialMigration.Problem.keychain
        }
        return Entry(data: data, reference: reference)
    }

    func remove(_ id: ID, matching verified: Entry) throws {
        guard let current = try read(id) else { return }
        guard current == verified else { throw CredentialMigration.Problem.keychain }
        var attributes = query(service: id.service, account: id.account)
        attributes[kSecMatchItemList as String] = [verified.reference]
        let status = operations.delete(attributes as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialMigration.Problem.keychain }
    }

    private func copy(_ query: [String: Any]) throws -> CFTypeRef? {
        var result: CFTypeRef?
        let status = operations.copy(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let result else { throw CredentialMigration.Problem.keychain }
        return result
    }

    private func query(service: String, account: String? = nil) -> [String: Any] {
        var attributes: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                         kSecAttrService as String: service,
                                         kSecUseDataProtectionKeychain as String: false]
        attributes[kSecAttrAccount as String] = account
        return attributes
    }
}
