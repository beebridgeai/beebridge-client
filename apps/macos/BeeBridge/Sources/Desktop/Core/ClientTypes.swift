import Foundation

enum ClientTool: String, CaseIterable, Codable, Identifiable, Sendable {
    case codex, claude
    var id: String { rawValue }
    var name: String { self == .codex ? "Codex" : "Claude Code" }
    var configurationName: String { self == .claude ? "Claude Code CLI" : name }
    var desktopAppName: String { self == .codex ? name : "Claude Desktop" }
    var desktopInstallTarget: DesktopInstallTarget { self == .codex ? .tool(.codex) : .claudeApp }
}

enum DesktopInstallTarget: Hashable, Sendable {
    case tool(ClientTool), claudeApp, workBuddy

    var tool: ClientTool? {
        switch self {
        case .tool(let tool): return tool
        case .claudeApp: return .claude
        case .workBuddy: return nil
        }
    }

    var id: String { self == .claudeApp ? "claude-app" : tool?.id ?? "workbuddy" }
    var name: String { self == .claudeApp ? "Claude Desktop" : tool?.configurationName ?? "WorkBuddy" }
}

enum ToolSource: String, Codable, Sendable { case official, bee, other, unknown, conflict }

enum DesktopPrimaryAction: Equatable {
    case detecting, install, installProgress, verifyInstallation, busy, openApp

    var isEnabled: Bool { self != .detecting && self != .busy }

    var title: String {
        switch self {
        case .detecting: "正在检测…"
        case .install: "下载安装"
        case .installProgress: "安装进度…"
        case .verifyInstallation: "核验安装…"
        case .busy: "正在处理…"
        case .openApp: "打开"
        }
    }

    var symbol: String {
        switch self {
        case .install: "arrow.down.to.line"
        case .verifyInstallation: "exclamationmark.circle"
        case .detecting, .installProgress, .busy: "clock"
        case .openApp: "arrow.up.right"
        }
    }
}

enum DesktopPage: String, CaseIterable { case home, usage, history }
enum DesktopSheet: Identifiable, Equatable {
    case account, bind(ClientTool), workBinding(ClientTool), conflict(ClientTool), install(DesktopInstallTarget)
    case claudeDesktopGateway, claudeDesktopRestore, credentialMigration
    case codexContext, workBuddy, workBuddyRestore, workBuddyGuide

    var id: String {
        switch self {
        case .account: return "account"
        case .credentialMigration: return "credential-migration"
        case .bind(let tool): return "bind/" + tool.id
        case .workBinding(let tool): return "work-binding/" + tool.id
        case .conflict(let tool): return "conflict/" + tool.id
        case .install(let target): return "install/" + target.id
        case .workBuddy: return "workbuddy/setup"
        case .workBuddyRestore: return "workbuddy/restore"
        case .workBuddyGuide: return "workbuddy/guide"
        case .codexContext: return "codex/context"
        case .claudeDesktopGateway: return "claude-desktop/gateway"
        case .claudeDesktopRestore: return "claude-desktop/restore"
        }
    }

    var isClaudeDesktopGateway: Bool { self == .claudeDesktopGateway || self == .claudeDesktopRestore }
}
enum DesktopGatewayOperation {
    case apply, restore, recover
}
struct DesktopAccountInfo: Sendable {
    var id: Int64
    var name: String
    var balance: Decimal?
    var updatedAt: Date
}
struct DesktopToolContext: Equatable, Codable {
    var configDirectory = ""
    var projectDirectory = ""
    var profile = ""
}
struct DesktopToolState {
    var installed: Bool? = nil
    var canInstall = false
    var source: ToolSource = .unknown
    var path = ""
    var detail = ""
    var canRestore = false
    var attribution: ToolKeyAttribution?
    var restoreDestination: ToolSource?
    var canReactivate = false
    var busy = false
    var installPending = false
    var downloadProgress: InstallerDownloadProgress?

    private(set) var installationIssue: String?
    var installationDetail: String { installationIssue ?? detail }

    mutating func updateInstallation(_ status: InstallStatus) {
        installed = status.installed
        canInstall = status.canInstall
        installationIssue = status.state == .unverified ? status.detail : nil
        if !status.canInstall { installPending = false }
    }

    var installationUnverified: Bool { installed == false && !canInstall }
    var restoresOriginalService: Bool { source == .bee && restoreDestination != .official }
}
struct DesktopEvent: Identifiable, Codable, Sendable {
    var id = UUID()
    let date: Date
    let tool: ClientTool
    let from: ToolSource
    let to: ToolSource
    let detail: String
}
