import CoreFoundation
import Darwin
import Foundation

enum ClaudeDesktopManagedPreferences {
    // Anthropic's app-behavior keys do not replace the local inference configuration.
    private static let appBehaviorKeys: Set<String> = [
        "disableAutoUpdates", "releaseChannel", "autoUpdaterEnforcementHours", "installedUpdateEnforcementHours",
        "relaunchEnforcementHours", "configRecheckIntervalMinutes", "egressProxyUrl", "egressProxyPacUrl",
        "installedUpdateEnforcementEnabled", "updateViaUpdatesHost", "disableWslSessions",
        "claudeCodeProcessWrapperEnabled", "builtinBrowserClientCertificateHosts", "remoteFileDownloads",
        "organizationAnnouncement", "deploymentLogo", "disableConfigDeprecationWarnings", "sshHostProgramsPreinstalled"
    ]
    private static let forcedConnectionKeys = [
        "inferenceProvider", "inferenceGatewayBaseUrl", "inferenceCredentialKind", "inferenceGatewayApiKey",
        "inferenceGatewayAuthScheme", "inferenceCustomHeaders", "inferenceModels", "modelDiscoveryEnabled", "inferenceCredentialHelper",
        "inferenceGatewayOidc", "inferenceIdpOidc", "deploymentMode", "forceLoginOrgUUID",
        "disableDeploymentModeChooser", "bootstrapUrl", "bootstrapEnabled", "bootstrapOidc", "bootstrapHeaders",
        "bootstrapHeadersHelper", "selfHostedUrl", "selfHostedToken", "enforceConsoleSignInOrgList"
    ]

    static func check(files: [URL], forcedDomain: String?) throws {
        for file in files {
            if let keys = try keys(in: file), !keys.isSubset(of: appBehaviorKeys) { throw ClaudeDesktopGatewayIssue.managed }
        }
        if let forcedDomain, forcedConnectionKeys.contains(where: {
            CFPreferencesAppValueIsForced($0 as CFString, forcedDomain as CFString)
        }) {
            throw ClaudeDesktopGatewayIssue.managed
        }
    }

    private static func keys(in url: URL) throws -> Set<String>? {
        let limit = 1_048_576
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw ClaudeDesktopGatewayIssue.unsafe }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        var named = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == 0 || info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
              info.st_size > 0, info.st_size <= limit,
              let bytes = try? handle.read(upToCount: limit + 1), bytes.count == info.st_size,
              lstat(url.path, &named) == 0, info.st_dev == named.st_dev, info.st_ino == named.st_ino,
              info.st_ctimespec.tv_sec == named.st_ctimespec.tv_sec,
              info.st_ctimespec.tv_nsec == named.st_ctimespec.tv_nsec,
              let plist = try? PropertyListSerialization.propertyList(from: bytes, options: [], format: nil),
              let values = plist as? [String: Any] else {
            throw ClaudeDesktopGatewayIssue.unsafe
        }
        return Set(values.keys)
    }
}
