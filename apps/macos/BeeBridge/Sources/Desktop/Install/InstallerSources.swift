import CoreFoundation
import Darwin
import Foundation

enum InstallerArchitecture: String, CaseIterable, Sendable {
    case arm64, x86_64

    static var current: Self {
        #if arch(arm64)
        return .arm64
        #else
        // An Intel build of BeeBridge may be running under Rosetta on an Apple Silicon Mac.
        var translated: Int32 = 0
        var size = MemoryLayout.size(ofValue: translated)
        let result = sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0)
        return result == 0 && translated == 1 ? .arm64 : .x86_64
        #endif
    }

    var claudePlatform: String { self == .arm64 ? "darwin-arm64" : "darwin-x64" }

    static func architectures(of url: URL) -> [NSNumber] {
        CFBundleCopyExecutableArchitecturesForURL(url as CFURL) as? [NSNumber] ?? []
    }

    func isIncluded(in architectures: [NSNumber]) -> Bool {
        let cpuType = self == .arm64 ? CPU_TYPE_ARM64 : CPU_TYPE_X86_64
        return architectures.contains(NSNumber(value: cpuType))
    }
}

enum InstallerCodeIdentity: Sendable {
    case codexDesktop, codexDesktopBeta, codexCLI, claudeDesktop, claudeCLI, workBuddy

    static let codexBundleNames = [
        "Codex.app", "ChatGPT.app", "Codex Desktop.app",
        "Codex (Beta).app", "ChatGPT (Beta).app", "Codex Beta.app"
    ]

    var identifiers: [String] {
        switch self {
        case .codexDesktop: return ["com.openai.codex"]
        case .codexDesktopBeta: return ["com.openai.codex.beta"]
        case .codexCLI: return ["codex", "codex-aarch64-apple-darwin", "codex-x86_64-apple-darwin"]
        case .claudeDesktop: return ["com.anthropic.claudefordesktop"]
        case .workBuddy: return ["com.tencent.workbuddy.mac"]
        case .claudeCLI: return ["com.anthropic.claude-code"]
        }
    }

    var requirement: String {
        let team = switch self {
        case .workBuddy: "FN2V63AD2J"
        case .claudeDesktop, .claudeCLI: "Q6L2SF6YDW"
        case .codexDesktop, .codexDesktopBeta, .codexCLI: "2DC432GLL2"
        }
        let identifiers = identifiers.map { "identifier \"\($0)\"" }.joined(separator: " or ")
        // Apple's Developer ID Application chain and the exact Team ID and product identifier.
        return "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and certificate leaf[subject.OU] = \"\(team)\" and (\(identifiers))"
    }

    var isDesktopApp: Bool {
        switch self {
        case .codexDesktop, .codexDesktopBeta, .claudeDesktop, .workBuddy: return true
        case .codexCLI, .claudeCLI: return false
        }
    }
}

enum InstallerSources {
    static let codexDownloadPage = URL(string: "https://codex-cn.ai/download")!
    static let codexOfficialPage = URL(string: "https://developers.openai.com/codex/app")!
    static let claudeManualPage = URL(string: "https://claude.com/product/claude-code")!
    static let claudeAppDownloadPage = URL(string: "https://claude.com/download")!
    private static let claudeReleases = URL(string: "https://downloads.claude.ai/claude-code-releases")!

    static func codexImage(_ architecture: InstallerArchitecture) -> InstallerDownload {
        // The two Mac desktop links published by codex-cn.ai/download point directly to OpenAI.
        let name = architecture == .arm64 ? "Codex.dmg" : "Codex-latest-x64.dmg"
        return InstallerDownload(
            url: URL(string: "https://persistent.oaistatic.com/codex-app-prod/\(name)")!,
            contentTypes: ["application/x-apple-diskimage", "application/octet-stream"],
            byteLimit: 2_000_000_000
        )
    }

    static let workBuddyPage = URL(string: "https://www.workbuddy.cn/")!

    static func workBuddyImage(_ architecture: InstallerArchitecture) -> InstallerDownload {
        let platform = architecture == .arm64 ? "darwin-arm64" : "darwin-x64"
        let root = "https://acc-1258344699.cos.ap-guangzhou.myqcloud.com/workbuddy/saas"
        return InstallerDownload(
            url: URL(string: "\(root)/\(platform)/WorkBuddy-\(platform)-5.13.2.46730741-396a5079.dmg")!,
            contentTypes: ["application/x-apple-diskimage", "application/octet-stream"],
            byteLimit: 600_000_000, exactSize: architecture == .arm64 ? 384647568 : 409103535
        )
    }

    static let claudeAppImage = InstallerDownload(
        url: URL(string: "https://claude.ai/api/desktop/darwin/universal/dmg/latest/redirect")!,
        contentTypes: ["application/x-apple-diskimage", "application/octet-stream"],
        byteLimit: 2_000_000_000,
        redirectTarget: { components in
            components.host?.lowercased() == "downloads.claude.ai"
                && components.percentEncodedPath.range(
                    of: #"\A/releases/darwin/universal/[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}/Claude-[a-f0-9]{40}\.dmg\z"#,
                    options: .regularExpression
                ) != nil
        }
    )

    static let claudeLatest = InstallerDownload(
        url: claudeReleases.appendingPathComponent("latest"),
        contentTypes: ["text/plain", "application/octet-stream"],
        byteLimit: 128
    )

    static func claudeManifest(_ version: String) -> InstallerDownload {
        InstallerDownload(
            url: claudeReleases.appendingPathComponent(version).appendingPathComponent("manifest.json"),
            contentTypes: ["application/json", "application/octet-stream"],
            byteLimit: 256 * 1024
        )
    }

    static func claudeBinary(_ version: String, _ architecture: InstallerArchitecture, size: Int64) -> InstallerDownload {
        InstallerDownload(
            url: claudeReleases.appendingPathComponent(version).appendingPathComponent(architecture.claudePlatform)
                .appendingPathComponent("claude"),
            contentTypes: ["application/octet-stream"],
            byteLimit: 2_000_000_000,
            exactSize: size
        )
    }
}
