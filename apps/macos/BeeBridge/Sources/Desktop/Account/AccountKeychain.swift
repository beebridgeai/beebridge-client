import Foundation
import Security

struct AccountStoredPAT: Codable {
    let token: String
    let expiresAt: Date
}

struct AccountKeychain {
    struct Operations {
        let copy: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
        let update: (CFDictionary, CFDictionary) -> OSStatus
        let add: (CFDictionary) -> OSStatus
        let delete: (CFDictionary) -> OSStatus

        static let system = Self(copy: SecItemCopyMatching, update: SecItemUpdate,
                                 add: { SecItemAdd($0, nil) }, delete: SecItemDelete)
    }

    private static let namespace = "com.beeaicloud.BeeBridge.account"
    private let operations: Operations

    init(operations: Operations = .system) {
        self.operations = operations
    }

    func readPAT(accountID: Int64, credentialID: UUID) throws -> AccountStoredPAT? {
        guard let data = try read(patQuery(accountID, credentialID)) else { return nil }
        guard let result = try? JSONDecoder().decode(AccountStoredPAT.self, from: data),
              AccountCredentialFormat.isPAT(result.token) else { throw DesktopAccountError.invalidPAT }
        return result
    }

    func savePAT(_ pat: AccountStoredPAT, accountID: Int64, credentialID: UUID) throws {
        guard AccountCredentialFormat.isPAT(pat.token),
              let data = try? JSONEncoder().encode(pat) else { throw DesktopAccountError.localStorage }
        try save(data, query: patQuery(accountID, credentialID))
    }

    func removePAT(accountID: Int64, credentialID: UUID) throws {
        try remove(patQuery(accountID, credentialID))
    }

    func readModelKey(accountID: Int64, keyID: Int64) throws -> String? {
        guard let data = try read(modelQuery(accountID, keyID)) else { return nil }
        guard let value = String(data: data, encoding: .utf8), let key = AccountCredentialFormat.modelKey(value) else {
            throw DesktopAccountError.localStorage
        }
        return key
    }

    func saveModelKey(_ key: String, accountID: Int64, keyID: Int64) throws {
        try save(Data(key.utf8), query: modelQuery(accountID, keyID))
    }

    func removeModelKeys(accountID: Int64) throws {
        try remove(modelQuery(accountID, nil))
    }

    private func patQuery(_ accountID: Int64, _ credentialID: UUID) -> [CFString: Any] {
        query(service: Self.namespace + ".pat", account: "\(accountID).\(credentialID.uuidString)")
    }

    private func modelQuery(_ accountID: Int64, _ keyID: Int64?) -> [CFString: Any] {
        query(service: "\(Self.namespace).model-key.\(accountID)", account: keyID.map(String.init))
    }

    private func query(service: String, account: String?) -> [CFString: Any] {
        var values: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
        values[kSecAttrAccount] = account
        return values
    }

    private func read(_ query: [CFString: Any]) throws -> Data? {
        var search = query
        search[kSecReturnData] = true
        search[kSecMatchLimit] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = operations.copy(search as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = value as? Data else { throw DesktopAccountError.localStorage }
        return data
    }

    private func save(_ data: Data, query: [CFString: Any]) throws {
        let changes = [kSecValueData: data] as CFDictionary
        let status = operations.update(query as CFDictionary, changes)
        if status != errSecItemNotFound {
            try check(status)
            return
        }
        var item = query
        item[kSecValueData] = data
        let added = operations.add(item as CFDictionary)
        try check(added == errSecDuplicateItem ? operations.update(query as CFDictionary, changes) : added)
    }

    private func remove(_ query: [CFString: Any]) throws {
        let status = operations.delete(query as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw DesktopAccountError.keychain(status) }
    }
}
