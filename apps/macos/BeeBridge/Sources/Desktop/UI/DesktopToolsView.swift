import SwiftUI

@MainActor
struct DesktopToolRow: View {
    @ObservedObject var store: DesktopStore
    let tool: ClientTool
    var compact = false
    var showConnectionCenter: (() -> Void)? = nil
    var editContext: (() -> Void)? = nil

    private var state: DesktopToolState { store.installState(tool.desktopInstallTarget) }
    private var action: DesktopPrimaryAction { store.primaryDesktopAction(for: tool) }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 7 : 9) {
            HStack(spacing: compact ? 8 : 12) {
                DesktopMark(tool: tool, size: compact ? 30 : 43)
                VStack(alignment: .leading, spacing: 3) {
                    Text(tool.desktopAppName)
                        .font(compact ? .headline : .title3.weight(.semibold))
                        .foregroundStyle(DesktopPalette.ink)
                    status
                }
                .accessibilityElement(children: .combine)
                .help(state.detail)
                Spacer(minLength: 4)
                if !compact && tool == .codex && state.installed == true && state.source == .bee {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 14) { destination; primaryButton }
                        primaryButton
                    }
                } else {
                    primaryButton
                }
            }
            if state.installed == true {
                if tool == .codex { codexActions }
                else { gatewayActions }
            }
        }
        .padding(.vertical, compact ? 8 : 14)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(tool.desktopAppName)
    }

    private var gatewayActions: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(gatewayStatus)
                .font(.caption.weight(.semibold))
                .foregroundStyle(DesktopPalette.mutedInk)
                .lineLimit(compact ? 1 : 2)
                .help(store.claudeDesktopStatus?.detail ?? gatewayStatus)
                .accessibilityIdentifier("claude-desktop.gateway.status")
            Button("Gateway 设置…") {
                present { store.openClaudeDesktopGateway() }
            }
            .buttonStyle(DesktopActionStyle())
            .controlSize(.small)
            .disabled(store.isDesktopLaunchActive || store.claudeDesktopOperation != nil)
            .accessibilityIdentifier("claude-desktop.gateway.setup")
        }
    }

    @ViewBuilder private var status: some View {
        if state.installed == true && tool == .codex {
            let bee = state.source == .bee
            Label(state.source.configurationStatus, systemImage: state.source == .conflict || state.source == .unknown
                  ? "questionmark.circle" : "checkmark.circle.fill")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .foregroundStyle(bee ? DesktopPalette.sourceBeeInk : DesktopPalette.ink)
                .background(bee ? DesktopPalette.goldSoft : DesktopPalette.mutedSurface, in: Capsule())
                .lineLimit(1)
        } else {
            Text(installationStatus)
                .font(.caption)
                .foregroundStyle(state.installationUnverified ? DesktopPalette.accentInk : DesktopPalette.mutedInk)
        }
    }

    private var installationStatus: String {
        if state.busy { return "正在准备安装" }
        if state.installPending { return "等待安装完成" }
        if state.installationUnverified { return "桌面应用待核验" }
        switch state.installed {
        case nil: return "正在检测桌面应用"
        case true?: return "桌面应用已安装"
        case false?: return "桌面应用未安装"
        }
    }

    var gatewayStatus: String {
        if store.claudeDesktopOperation != nil { return "Gateway · 正在更新本机配置" }
        if store.checkingClaudeDesktopGateway { return "Gateway · 正在读取本机配置" }
        guard let status = store.claudeDesktopStatus else { return "Gateway · 配置待核对" }
        if status.conflict { return "Gateway · 配置冲突" }
        if status.canRecover { return "Gateway · 上次操作待修复" }
        guard status.canApply else { return "Gateway · 自动配置不可用" }
        if status.usingBeeBridge { return "Gateway · 本机已选蜂桥" }
        return "Gateway · " + (status.activeProfileName ?? "默认配置")
    }

    private var primaryButton: some View {
        Button(action: performPrimaryAction) {
            Label(action.title, systemImage: action.symbol)
                .lineLimit(1)
                .fixedSize()
        }
        .buttonStyle(DesktopActionStyle(emphasis: action.emphasis))
        .controlSize(compact ? .small : .regular)
        .disabled(!action.isEnabled)
        .accessibilityLabel("\(tool.desktopAppName)，\(action.title)")
        .accessibilityIdentifier("\(tool.id).desktop.primary")
    }

    func performPrimaryAction() {
        store.performDesktopAction(tool, presentInConnectionCenter: showConnectionCenter)
    }

    private var destination: some View {
        HStack(spacing: 7) {
            Text("api.beeaicloud.com").font(.system(.caption, design: .monospaced))
            Text(tool.protocolLabel).font(.caption2.weight(.semibold))
        }
        .foregroundStyle(DesktopPalette.mutedInk)
        .fixedSize()
    }

    private var codexActions: some View {
        HStack(spacing: compact ? 9 : 13) {
            Button {
                store.openCLI(.codex)
            } label: {
                Label(store.openingCLIs.contains(.codex) ? "正在打开终端…" : "在终端中打开", systemImage: "terminal")
            }
            .disabled(store.codexCLI?.installed != true)
            .help(store.codexCLI?.detail ?? "正在检测 Codex CLI")
            .accessibilityIdentifier("codex.desktop.terminal")
            Button {
                present { store.retryBinding(.codex) }
            } label: { Label("API Key…", systemImage: "key") }
                .accessibilityIdentifier("codex.desktop.api-key")
            if let editContext {
                let custom = store.contexts[.codex]?.isCustomized == true
                Button(action: editContext) {
                    Label("配置位置…", systemImage: custom ? "folder.badge.gearshape" : "folder")
                }
                .accessibilityValue(custom ? "已自定义" : "自动")
                .accessibilityIdentifier("codex.desktop.context")
            }
        }
        .buttonStyle(.plain)
        .font(.caption)
        .foregroundStyle(DesktopPalette.accentInk)
        .disabled(store.isDesktopLaunchActive || state.busy || store.openingCLIs.contains(.codex))
    }

    private func present(_ action: () -> Void) {
        action()
        if store.sheet != nil { showConnectionCenter?() }
    }
}

private extension DesktopPrimaryAction {
    var emphasis: DesktopActionStyle.Emphasis {
        switch self {
        case .useBeeBridge: .primary
        case .install: .install
        case .reviewConfiguration, .verifyInstallation: .attention
        default: .secondary
        }
    }
}

private extension ToolSource {
    var configurationStatus: String {
        switch self {
        case .official, .bee, .other: "当前配置 · " + desktopLabel
        case .unknown, .conflict: desktopLabel
        }
    }
}

extension DesktopToolState {
    var awaitingExternalInstall: Bool { installed == false && canInstall && installPending && !busy }
}
