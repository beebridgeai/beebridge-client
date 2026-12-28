import Foundation
import Security
#if SWIFT_PACKAGE
import CredentialVault
#endif

struct CredentialHelper: Sendable {
    enum Preparation: Sendable { case preview, install, verify }

    static let name = "BeeBridgeCredential"
    private static let appIdentifier = "com.beeaicloud.BeeBridge"
    private static let helperIdentifier = "com.beeaicloud.BeeBridge.Credential"
    private static let sizeLimit = 32 * 1024 * 1024

    let source: URL
    let verify: @Sendable (URL) throws -> Data

    init(source: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/" + CredentialHelper.name),
         verify: (@Sendable (URL) throws -> Data)? = nil) {
        self.source = source
        self.verify = verify ?? { try Self.verifySignature(at: $0) }
    }

    static func location(in storage: String, provider: CodexProvider = .standard) -> URL {
        let directory = provider == .desktop ? "Credentials/Desktop/" : "Credentials/"
        return URL(fileURLWithPath: storage).appendingPathComponent(directory + name)
    }

    func prepareDesktopCopy(at target: URL, for preparation: Preparation) throws -> URL {
        if preparation == .install { return try install(at: target) }
        let requirement = try verify(source)
        let parent = target.deletingLastPathComponent()
        let directory = try RouteDirectory.open(parent.path, privateMode: true)
        let path = try directory?.path ?? RouteDirectory.scopedPath(parent.path)
        let resolved = URL(fileURLWithPath: path).appendingPathComponent(target.lastPathComponent)
        let file = try directory?.read(target.lastPathComponent, limit: Self.sizeLimit, privateMode: 0o700)
        if file?.version.bytes != nil {
            guard try verify(resolved) == requirement else { throw FileCredentialVault.VaultError.invalidHelper }
        } else if preparation == .verify {
            throw FileCredentialVault.VaultError.invalidHelper
        }
        return resolved
    }

    func install(at target: URL, createIfMissing: Bool = true) throws -> URL {
        let requirement = try verify(source)
        let parent = target.deletingLastPathComponent()
        guard let directory = try RouteDirectory.open(parent.path, create: createIfMissing, privateMode: true),
              let packaged = try? Data(contentsOf: source), packaged.count <= Self.sizeLimit else {
            throw FileCredentialVault.VaultError.invalidHelper
        }
        let file = target.lastPathComponent
        let installed = URL(fileURLWithPath: directory.path).appendingPathComponent(file)
        return try directory.withLock("lock") {
            let old = try directory.read(file, limit: Self.sizeLimit, privateMode: 0o700)
            guard createIfMissing || old.version.bytes != nil else { throw FileCredentialVault.VaultError.invalidHelper }
            if old.version.bytes != packaged {
                if old.version.bytes != nil, try verify(installed) != requirement {
                    throw FileCredentialVault.VaultError.invalidHelper
                }
                let stage = ".helper-" + UUID().uuidString
                try directory.replace(file, with: .init(packaged, mode: 0o700), expected: old, limit: Self.sizeLimit, stage: stage, beforePublish: {
                    let candidate = installed.deletingLastPathComponent().appendingPathComponent(stage)
                    guard try verify(candidate) == requirement else { throw FileCredentialVault.VaultError.invalidHelper }
                })
            }
            guard try verify(installed) == requirement else { throw FileCredentialVault.VaultError.invalidHelper }
            return installed
        }
    }

    func matches(id: UUID, key: Data, at executable: URL, home: String) async throws -> Bool {
        let args = ["credential", "--id", id.uuidString.lowercased()]
        var environment = InstallerProcess.systemEnvironment
        environment["CFFIXED_USER_HOME"] = home
        let process = InstallerProcess(executable: executable, arguments: args, environment: environment,
                                       timeout: 5, outputLimit: 4097)
        let result = try await process.run()
        return result.status == 0 && result.output == key + Data([10])
    }

    /// Verify every slice of the helper against the running app's signing team and the release ID.
    private static func verifySignature(at url: URL) throws -> Data {
        let validate = SecCSFlags(rawValue: UInt32(kSecCSCheckAllArchitectures | kSecCSStrictValidate))
        let team = try runningReleaseTeam()
        var helper: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &helper) == errSecSuccess,
              let helper else { throw FileCredentialVault.VaultError.invalidHelper }
        let requirement = try releaseRequirement(identifier: helperIdentifier, team: team)
        guard SecStaticCodeCheckValidity(helper, validate, requirement) == errSecSuccess else {
            throw FileCredentialVault.VaultError.invalidHelper
        }
        var designated: SecRequirement?
        var data: CFData?
        guard SecCodeCopyDesignatedRequirement(helper, [], &designated) == errSecSuccess, let designated,
              SecRequirementCopyData(designated, [], &data) == errSecSuccess, let data else {
            throw FileCredentialVault.VaultError.invalidHelper
        }
        return data as Data
    }

    static func runningReleaseTeam() throws -> String {
        var app: SecCode?
        var staticApp: SecStaticCode?
        var appInfo: CFDictionary?
        guard SecCodeCopySelf([], &app) == errSecSuccess, let app,
              SecCodeCheckValidity(app, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(app, [], &staticApp) == errSecSuccess, let staticApp,
              SecCodeCopySigningInformation(staticApp, SecCSFlags(rawValue: UInt32(kSecCSSigningInformation)), &appInfo) == errSecSuccess,
              let info = appInfo as? [String: Any],
              info[kSecCodeInfoIdentifier as String] as? String == appIdentifier,
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
              team.utf8.count == 10,
              team.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }),
              SecCodeCheckValidity(app, [], try releaseRequirement(identifier: appIdentifier, team: team)) == errSecSuccess
        else { throw FileCredentialVault.VaultError.invalidHelper }
        return team
    }

    private static func releaseRequirement(identifier: String, team: String) throws -> SecRequirement {
        // This certificate extension identifies Developer ID Application leaf certificates.
        let signature = #"anchor apple generic and identifier "\#(identifier)" and certificate leaf[subject.OU] = "\#(team)" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"#
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(signature as CFString, [], &requirement) == errSecSuccess,
              let requirement else { throw FileCredentialVault.VaultError.invalidHelper }
        return requirement
    }

}
