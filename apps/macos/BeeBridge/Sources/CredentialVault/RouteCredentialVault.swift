import Foundation
import LocalAuthentication
import Security

/// The CLI can retrieve a Codex model key by opaque ID. All other items trust only the app.
public enum RouteCredentialVault {
    public static let appIdentifier = "com.beeaicloud.BeeBridge"
    public static let helperIdentifier = "com.beeaicloud.BeeBridge.Credential"
    public static let helperName = "BeeBridgeCredential"

    public enum Item: String {
        case binding = "com.beeaicloud.BeeBridge.route-binding.v1"
        case journalKey = "com.beeaicloud.BeeBridge.route-journal.v1"
        case codexKey = "com.beeaicloud.BeeBridge.codex-key.v1"
    }

    public enum VaultError: LocalizedError {
        case unavailable, duplicate, invalidHelper

        public var errorDescription: String? {
            switch self {
            case .unavailable: return "无法读取或保存本机钥匙串中的配置凭据。请解锁钥匙串后重试。"
            case .duplicate: return "本机钥匙串中已存在此配置凭据。"
            case .invalidHelper: return "无法验证蜂桥凭据助手的签名。请使用同一发行方签名的完整蜂桥应用。"
            }
        }
    }

    public static func validKey(_ key: String) -> Bool {
        (8...4096).contains(key.utf8.count) && key.utf8.allSatisfy { (33...126).contains($0) }
    }

    public static func read(_ item: Item, account: String, keychain: SecKeychain? = nil) throws -> Data? {
        var query = query(item, account: account)
        if let keychain { query[kSecMatchSearchList as String] = [keychain] }
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw VaultError.unavailable }
        return data
    }

    public static func add(_ data: Data, to item: Item, account: String, helper: URL? = nil, keychain: SecKeychain? = nil) throws {
        // Developer ID works with the macOS file-based keychain ACL without a provisioned access group.
        // Its trusted-application entries capture the designated code requirements, so equivalent
        // Developer ID signatures can open existing items after an update or a bundle move.
        var appTrust: SecTrustedApplication?
        guard SecTrustedApplicationCreateFromPath(nil, &appTrust) == errSecSuccess, let appTrust else {
            throw VaultError.unavailable
        }
        var trusted = [appTrust]
        if item == .codexKey {
            guard let helper else { throw VaultError.invalidHelper }
            let expected = try verifyHelper(at: helper)
            var helperTrust: SecTrustedApplication?
            let status = helper.path.withCString { SecTrustedApplicationCreateFromPath($0, &helperTrust) }
            guard status == errSecSuccess, let helperTrust else { throw VaultError.invalidHelper }
            guard try verifyHelper(at: helper) == expected else { throw VaultError.invalidHelper }
            trusted.append(helperTrust)
        }
        var access: SecAccess?
        guard SecAccessCreate("BeeBridge local route" as CFString, trusted as CFArray, &access) == errSecSuccess,
              let access else { throw VaultError.unavailable }

        var attributes = query(item, account: account)
        if let keychain { attributes[kSecUseKeychain as String] = keychain }
        attributes[kSecAttrLabel as String] = "BeeBridge local route"
        attributes[kSecAttrAccess as String] = access
        let context = LAContext()
        context.interactionNotAllowed = true
        attributes[kSecUseAuthenticationContext as String] = context
        attributes[kSecValueData as String] = data
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem { throw VaultError.duplicate }
        guard status == errSecSuccess else { throw VaultError.unavailable }
    }

    public static func remove(_ item: Item, account: String) {
        // Callers only use this to remove items created by a failed, uncommitted operation.
        var query = query(item, account: account)
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        _ = SecItemDelete(query as CFDictionary)
    }

    /// Verify every slice of the helper against the running app's signing team and the release ID.
    public static func verifyHelper(at url: URL) throws -> Data {
        let validate = SecCSFlags(rawValue: UInt32(kSecCSCheckAllArchitectures | kSecCSStrictValidate))
        var app: SecCode?
        var staticApp: SecStaticCode?
        var appInfo: CFDictionary?
        var helper: SecStaticCode?
        guard SecCodeCopySelf([], &app) == errSecSuccess, let app,
              SecCodeCheckValidity(app, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(app, [], &staticApp) == errSecSuccess, let staticApp,
              SecCodeCopySigningInformation(staticApp, SecCSFlags(rawValue: UInt32(kSecCSSigningInformation)), &appInfo) == errSecSuccess,
              let info = appInfo as? [String: Any],
              info[kSecCodeInfoIdentifier as String] as? String == appIdentifier,
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
              team.utf8.count == 10,
              team.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }),
              SecStaticCodeCreateWithPath(url as CFURL, [], &helper) == errSecSuccess,
              let helper else { throw VaultError.invalidHelper }

        let requirement = try releaseRequirement(identifier: helperIdentifier, team: team)
        guard SecStaticCodeCheckValidity(helper, validate, requirement) == errSecSuccess,
              SecCodeCheckValidity(app, [], try releaseRequirement(identifier: appIdentifier, team: team)) == errSecSuccess else {
            throw VaultError.invalidHelper
        }
        var designated: SecRequirement?
        var data: CFData?
        guard SecCodeCopyDesignatedRequirement(helper, [], &designated) == errSecSuccess, let designated,
              SecRequirementCopyData(designated, [], &data) == errSecSuccess, let data else {
            throw VaultError.invalidHelper
        }
        return data as Data
    }

    private static func releaseRequirement(identifier: String, team: String) throws -> SecRequirement {
        // This certificate extension identifies Developer ID Application leaf certificates.
        let signature = #"anchor apple generic and identifier "\#(identifier)" and certificate leaf[subject.OU] = "\#(team)" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"#
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(signature as CFString, [], &requirement) == errSecSuccess,
              let requirement else { throw VaultError.invalidHelper }
        return requirement
    }

    private static func query(_ item: Item, account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: item.rawValue,
         kSecAttrAccount as String: account,
         kSecUseDataProtectionKeychain as String: false]
    }
}
