import Foundation
#if SWIFT_PACKAGE
import CredentialVault
#endif

typealias AccountStoredPAT = FileCredentialVault.PAT

struct AccountCredentials {
    let vault: FileCredentialVault

    func readPAT(accountID: Int64, credentialID: UUID) throws -> AccountStoredPAT? {
        let pat = try vault.load().pats[String(accountID)]?[credentialID.uuidString.lowercased()]
        if let pat, !AccountCredentialFormat.isPAT(pat.token) { throw DesktopAccountError.invalidPAT }
        return pat
    }

    func savePAT(_ pat: AccountStoredPAT, accountID: Int64, credentialID: UUID) throws {
        guard AccountCredentialFormat.isPAT(pat.token) else { throw DesktopAccountError.localStorage }
        try vault.update { $0.pats[String(accountID), default: [:]][credentialID.uuidString.lowercased()] = pat }
    }

    func removePAT(accountID: Int64, credentialID: UUID) throws {
        try vault.update {
            let account = String(accountID)
            $0.pats[account]?[credentialID.uuidString.lowercased()] = nil
            if $0.pats[account]?.isEmpty == true { $0.pats[account] = nil }
        }
    }

    func readModelKey(accountID: Int64, keyID: Int64) throws -> String? {
        guard let value = try vault.load().modelKeys[String(accountID)]?[String(keyID)] else { return nil }
        guard let key = AccountCredentialFormat.modelKey(value) else { throw DesktopAccountError.localStorage }
        return key
    }

    func saveModelKey(_ key: String, accountID: Int64, keyID: Int64) throws {
        try vault.update { $0.modelKeys[String(accountID), default: [:]][String(keyID)] = key }
    }

    func disconnect(accountID: Int64, credentialID: UUID) throws {
        try vault.update {
            let account = String(accountID)
            $0.modelKeys[account] = nil
            $0.pats[account]?[credentialID.uuidString.lowercased()] = nil
            if $0.pats[account]?.isEmpty == true { $0.pats[account] = nil }
        }
    }
}
