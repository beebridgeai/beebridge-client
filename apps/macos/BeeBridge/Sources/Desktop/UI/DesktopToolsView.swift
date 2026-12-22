import SwiftUI

@MainActor
struct DesktopToolRow: View {
    @ObservedObject var store: DesktopStore
    let tool: ClientTool
    var compact = false
    var showConnectionCenter: (() -> Void)? = nil

    private var state: DesktopToolState { store.installState(tool.desktopInstallTarget) }
    private var action: DesktopPrimaryAction { store.primaryDesktopAction(for: tool) }
    private var managementDisabled: Bool {
        state.busy || store.openingTools.contains(tool)
            || (tool == .codex ? store.openingCLIs.contains(.codex) : store.claudeDesktopOperation != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 7 : 9) {
            HStack(spacing: compact ? 8 : 12) {
                DesktopMark(tool: tool, size: compact ? 30 : 43)
                VStack(alignment: .leading, spacing: 3) {
                    Text(tool.desktopAppName)
                        .font(compact ? .headline : .title3.weight(.semibold))
                        .foregroundStyle(DesktopPalette.ink)
                        .lineLimit(1)
                    status
                }
                .accessibilityElement(children: .combine)
                .help(tool == .claude && state.installed == true
                      ? store.claudeDesktopStatus?.detail ?? gatewayStatus : state.installationDetail)
                Spacer(minLength: 4)
                if state.installed == true {
                    if compact {
                        VStack(alignment: .trailing, spacing: 3) {
                            primaryButton
                            configurationMenu
                        }
                    } else if tool == .codex && state.source == .bee {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 14) { destination; installedActions }
                            installedActions
                        }
                    } else {
                        installedActions
                    }
                } else {
                    primaryButton
                }
            }
            if state.installed == true {
                bindingStatus
                if !compact && canManageWorkKey {
                    Button(workActionTitle) { present { store.openWorkBinding(tool) } }
                        .buttonStyle(.plain)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DesktopPalette.accentInk)
                        .disabled(managementDisabled)
                        .accessibilityIdentifier("\(tool.id).desktop.work-key")
                }
            }
            if tool == .codex && state.installed == true {
                codexActions
            }
            if tool == .claude && state.installed == true && store.claudeDesktopNeedsRestart {
                Label("完全退出 Claude Desktop 后重新打开，配置即生效。", systemImage: "arrow.clockwise")
                    .font(.caption)
                    .foregroundStyle(DesktopPalette.accentInk)
                    .accessibilityIdentifier("claude-desktop.gateway.restart")
            }
        }
        .padding(.vertical, compact ? 8 : 14)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(tool.desktopAppName)
    }

    private var installedActions: some View {
        HStack(spacing: 10) {
            configurationMenu
            primaryButton
        }
    }

    private var configurationMenu: some View {
        Menu("管理配置…") {
            if canManageWorkKey {
                Button(workActionTitle) { present { store.openWorkBinding(tool) } }
            }
            if tool == .codex {
                if state.source == .unknown || state.source == .conflict {
                    Button("核对配置…") { present { store.openConflict(.codex) } }
                } else {
                    Button(store.toolAttribution(tool)?.isWork == true ? "改用个人 Key…" : (state.source == .bee ? "调整蜂桥配置…" : "接入蜂桥…")) {
                        present { store.retryBinding(.codex) }
                    }
                    if state.canRestore || state.restoreDestination != nil {
                        Button(codexRestoreTitle) { present { store.openConflict(.codex) } }
                    }
                }
            } else {
                Button(store.toolAttribution(tool)?.isWork == true ? "改用个人 Key…" : "Gateway 设置…") {
                    present { store.openClaudeDesktopGateway() }
                }
                if store.claudeDesktopStatus?.canRestore == true {
                    Button("恢复原配置…") { present { store.openClaudeDesktopRestore() } }
                } else if store.claudeDesktopStatus?.canRecover == true {
                    Button("修复上次操作…") { present { store.openClaudeDesktopRestore() } }
                } else if store.claudeDesktopStatus?.canApply != true {
                    Button("核对配置…") { present { store.openClaudeDesktopRestore() } }
                }
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .font(compact ? .caption : .callout)
        .fixedSize()
        .disabled(managementDisabled)
        .accessibilityLabel("管理 \(tool.desktopAppName) 配置")
        .accessibilityIdentifier("\(tool.id).desktop.manage")
    }

    private var canManageWorkKey: Bool {
        guard store.hasWorkBindingTarget else { return false }
        if tool == .codex { return state.source != .conflict && state.source != .unknown }
        return store.claudeDesktopStatus?.canApply == true || store.claudeDesktopStatus?.allowsManualImport == true
    }

    private var workActionTitle: String {
        if let workspace = store.workspace.membership, store.toolAttribution(tool)?.belongs(to: workspace) == true {
            return "调整工作 Key…"
        }
        return "改用工作 Key…"
    }

    @ViewBuilder private var bindingStatus: some View {
        let gateway = tool == .claude ? store.claudeDesktopStatus : nil
        let hasBeeBridgeRoute = tool == .codex ? state.source == .bee : gateway?.usingBeeBridge == true
        if let current = store.toolAttribution(tool), gateway?.waitingForLaunch != true {
            let unavailable = store.attributionUnavailable(current)
            let isElsewhere = store.workspace.membership.map { !current.belongs(to: $0) } ?? current.isWork
            Label {
                Text(unavailable ? "\(current.spaceTitle) · 工作 Key 不可用"
                     : (isElsewhere ? "此工具计费至 \(current.walletTitle)" : "使用 \(current.spaceTitle) Key"))
                .lineLimit(2)
            } icon: {
                Image(systemName: unavailable ? "exclamationmark.circle" : "key")
            }
            .font(.caption)
            .foregroundStyle(unavailable || isElsewhere ? DesktopPalette.accentInk : DesktopPalette.mutedInk)
            .accessibilityIdentifier("\(tool.id).desktop.key-attribution")
        } else if hasBeeBridgeRoute, gateway?.waitingForLaunch != true && gateway?.waitingForRelaunch != true {
            Label("Key 归属待核验", systemImage: "questionmark.circle")
                .font(.caption).foregroundStyle(DesktopPalette.accentInk)
        } else if gateway?.waitingForRelaunch == true {
            Text(gateway?.previousWasBeeBridge == true ? "当前进程的 Key 归属待核验" : "当前进程仍使用原配置")
                .font(.caption).foregroundStyle(DesktopPalette.mutedInk)
        }
        if tool == .claude, let pending = store.pendingClaudeAttribution {
            Label("\(gateway?.waitingForRelaunch == true ? "待重启" : "待打开") · \(pending.walletTitle)", systemImage: "clock")
                .font(.caption).foregroundStyle(DesktopPalette.accentInk)
                .accessibilityIdentifier("claude-desktop.workspace.pending")
        }
    }

    private var codexRestoreTitle: String {
        if !state.canRestore {
            if state.restoreDestination == .official { return "切回官方默认…" }
            if state.restoreDestination == .bee { return "恢复蜂桥配置…" }
        }
        return "恢复原配置…"
    }

    @ViewBuilder private var status: some View {
        if state.installed == true {
            let bee = tool == .codex ? state.source == .bee : confirmedClaudeProfile?.usingBeeBridge == true
            let confirmed = tool == .codex ? state.source != .unknown && state.source != .conflict
                : confirmedClaudeProfile != nil
            let title = tool == .codex ? state.source.configurationStatus : gatewayStatus
            Group {
                if compact { Text(title) }
                else { Label(title, systemImage: confirmed ? "checkmark.circle.fill" : "questionmark.circle") }
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundStyle(bee ? DesktopPalette.sourceBeeInk : DesktopPalette.ink)
            .background(bee ? DesktopPalette.goldSoft : DesktopPalette.mutedSurface, in: Capsule())
            .lineLimit(1)
            .accessibilityIdentifier(tool == .codex ? "codex.desktop.status" : "claude-desktop.gateway.status")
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
        return state.installed == false ? "桌面应用未安装" : "正在检测桌面应用"
    }

    private var confirmedClaudeProfile: ClaudeDesktopGatewayStatus? {
        guard !store.checkingClaudeDesktopGateway, store.claudeDesktopOperation == nil,
              let status = store.claudeDesktopStatus, status.canApply, !status.conflict, !status.canRecover else { return nil }
        return status
    }

    var gatewayStatus: String {
        if store.claudeDesktopOperation != nil { return "正在更新配置…" }
        if store.checkingClaudeDesktopGateway { return "正在读取配置…" }
        if let status = confirmedClaudeProfile {
            return "当前配置 · " + (status.usingBeeBridge ? "蜂桥" : status.activeProfileName ?? "默认")
        }
        if store.claudeDesktopStatus?.conflict == true { return "配置冲突" }
        if store.claudeDesktopStatus?.canRecover == true { return "上次操作待修复" }
        return "当前配置 · 待核对"
    }

    var primaryTitle: String {
        if action == .openApp { return tool == .codex ? "打开 Codex" : "打开 Claude" }
        if store.openingTools.contains(tool) { return "正在打开…" }
        return action.title
    }

    private var primaryButton: some View {
        Button(action: performPrimaryAction) {
            Group {
                if compact && action == .openApp { Text(primaryTitle) }
                else { Label(primaryTitle, systemImage: action.symbol) }
            }
            .lineLimit(1)
            .fixedSize()
        }
        .buttonStyle(DesktopActionStyle(emphasis: action.emphasis))
        .controlSize(compact ? .small : .regular)
        .disabled(!action.isEnabled)
        .accessibilityLabel(action == .openApp ? "打开 \(tool.desktopAppName)" : "\(tool.desktopAppName)，\(primaryTitle)")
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
            } label: {
                Label("API Key…", systemImage: "key")
            }
            .accessibilityIdentifier("codex.desktop.api-key")
            let custom = store.contexts[.codex]?.isCustomized == true
            Button(action: editCodexContext) {
                Label("配置位置…", systemImage: custom ? "folder.badge.gearshape" : "folder")
            }
            .accessibilityValue(custom ? "已自定义" : "自动")
            .accessibilityIdentifier("codex.desktop.context")
        }
        .buttonStyle(.plain)
        .font(.caption)
        .foregroundStyle(DesktopPalette.accentInk)
        .disabled(managementDisabled)
    }

    func editCodexContext() {
        guard tool == .codex, state.installed == true, !managementDisabled else { return }
        present { store.sheet = .codexContext }
    }

    private func present(_ action: () -> Void) {
        if store.sheet == nil { action() }
        if store.sheet != nil { showConnectionCenter?() }
    }
}

private extension DesktopPrimaryAction {
    var emphasis: DesktopActionStyle.Emphasis {
        switch self {
        case .openApp: .primary
        case .install: .install
        case .verifyInstallation: .attention
        default: .secondary
        }
    }
}

private extension ToolSource {
    var configurationStatus: String {
        switch self {
        case .official, .bee, .other: "当前配置 · " + desktopLabel
        case .unknown: "当前配置 · 待核对"
        case .conflict: desktopLabel
        }
    }
}

extension DesktopToolState {
    var awaitingExternalInstall: Bool { installed == false && canInstall && installPending && !busy }
}
