import AppKit
import SwiftUI

@MainActor
struct DesktopToolRow: View {
    let tool: ClientTool
    let state: DesktopToolState
    var claudeApp = DesktopToolState()
    var compact = false
    let opening: Bool
    let openTool: () -> Void
    let recheck: () -> Void
    let choose: (ToolSource) -> Void
    let showInstall: (DesktopInstallTarget) -> Void
    let showConflict: () -> Void
    var replaceBinding: (() -> Void)? = nil
    var editContext: (() -> Void)? = nil
    var customContext = false
    var openCLI: (() -> Void)? = nil
    var openingCLI = false
    var cliStatus: InstallStatus? = nil
    var claudeDesktopStatus: ClaudeDesktopGatewayStatus? = nil
    var checkingClaudeDesktopGateway = false
    var claudeDesktopOperation: DesktopGatewayOperation? = nil
    var claudeDesktopGatewayError: String? = nil
    var showClaudeDesktopGateway: (() -> Void)? = nil
    var showClaudeDesktopRestore: (() -> Void)? = nil

    private var openingConfiguration: Bool { openingCLI || (tool == .codex && opening) }

    var body: some View {
        Group {
            if tool == .claude { claudeRow }
            else { codexRow }
        }
        .padding(.vertical, compact ? 8 : 14)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(tool == .claude ? "Claude Desktop 与 Claude Code CLI" : tool.name)
    }

    private var codexRow: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 9) {
            HStack(spacing: compact ? 8 : 12) {
                identity
                Spacer(minLength: 4)
                if !compact {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 14) { destination; codexControls }
                        codexControls
                    }
                } else if state.installed == true {
                    openButton(.tool(.codex), state: state)
                } else {
                    controls
                }
            }
            if state.installed == true || editContext != nil {
                HStack(spacing: 6) {
                    toolActions
                    if compact && state.installed == true {
                        Spacer(minLength: 4)
                        controls
                    }
                }
            }
        }
    }

    private var codexControls: some View {
        HStack(spacing: 10) {
            if state.installed == true { openButton(.tool(.codex), state: state) }
            controls
        }
    }

    private var claudeRow: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 12) {
            HStack(spacing: compact ? 9 : 12) {
                DesktopMark(tool: .claude, size: compact ? 30 : 43)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Claude Desktop")
                        .font(compact ? .headline : .title3.weight(.semibold))
                        .foregroundStyle(DesktopPalette.ink)
                    Text(claudeAppStatus)
                        .font(.caption)
                        .foregroundStyle(claudeApp.installationUnverified ? DesktopPalette.accentInk : DesktopPalette.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .help(claudeApp.detail)
                Spacer(minLength: 6)
                if claudeApp.installed == true {
                    openButton(.claudeApp, state: claudeApp, emphasis: .primary)
                } else {
                    installationControl(claudeApp, target: .claudeApp)
                }
            }
            if claudeApp.installed == true, let showClaudeDesktopGateway, let showClaudeDesktopRestore {
                let sourceSwitch = claudeDesktopSourceSwitch
                let usingBeeBridge = sourceSwitch?.isOn == true
                VStack(alignment: .leading, spacing: 5) {
                    Text(claudeDesktopGatewayStatus)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(claudeDesktopStatus?.conflict == true || claudeDesktopGatewayError != nil
                                         ? DesktopPalette.accentInk : DesktopPalette.mutedInk)
                        .lineLimit(claudeDesktopStatus?.canApply == true ? 1 : 2)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(claudeDesktopGatewayError ?? claudeDesktopStatus?.detail ?? claudeDesktopGatewayStatus)
                        .accessibilityIdentifier("claude-desktop.gateway.status")
                    HStack(spacing: 8) {
                        Group {
                            Button(sourceSwitch == nil ? "接入蜂桥…" : "Gateway 设置…", action: showClaudeDesktopGateway)
                                .accessibilityLabel("配置 Claude Desktop Gateway")
                                .accessibilityIdentifier("claude-desktop.gateway.setup")
                            if sourceSwitch == nil || (usingBeeBridge && claudeDesktopStatus?.canRestore != true) {
                                Button(claudeDesktopStatus?.canRecover == true ? "修复配置…" : "恢复配置…",
                                       action: showClaudeDesktopRestore)
                                    .accessibilityLabel(claudeDesktopStatus?.canRecover == true
                                                        ? "修复 Claude Desktop 配置" : "恢复 Claude Desktop 配置")
                                    .accessibilityIdentifier("claude-desktop.gateway.restore")
                            }
                        }
                        .buttonStyle(DesktopActionStyle())
                        .controlSize(.small)
                        .disabled(claudeApp.busy || claudeDesktopOperation != nil)
                        if let sourceSwitch {
                            Spacer(minLength: 0)
                            HStack(spacing: compact ? 4 : 7) {
                                Text("原配置")
                                    .font(.system(size: compact ? 11 : 13, weight: sourceSwitch.isOn ? .regular : .semibold))
                                    .foregroundStyle(sourceSwitch.isOn ? DesktopPalette.mutedInk : DesktopPalette.ink)
                                    .accessibilityHidden(true)
                                sourceSwitch
                                Text("蜂桥")
                                    .font(.system(size: compact ? 11 : 13, weight: sourceSwitch.isOn ? .semibold : .regular))
                                    .foregroundStyle(sourceSwitch.isOn ? DesktopPalette.ink : DesktopPalette.mutedInk)
                                    .accessibilityHidden(true)
                            }
                            .fixedSize()
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(tool.configurationName)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(DesktopPalette.ink)
                        sourceStatus
                    }
                    .accessibilityElement(children: .combine)
                    .help(state.detail)
                    Spacer(minLength: 0)
                    controls
                }
                if state.installed == true || editContext != nil {
                    toolActions
                }
            }
            .padding(compact ? 8 : 10)
            .background(DesktopPalette.mutedSurface.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(tool.configurationName)
        }
    }

    var claudeDesktopSourceSwitch: DesktopRouteToggle? {
        guard claudeApp.installed == true, let status = claudeDesktopStatus, status.canApply,
              let showClaudeDesktopGateway, let showClaudeDesktopRestore else { return nil }
        let isOn = status.usingBeeBridge
        let idle = !checkingClaudeDesktopGateway && claudeDesktopOperation == nil && !claudeApp.busy && !opening
        let restoreHint = status.canRestore ? "查看 Claude Desktop 原配置并确认恢复" : "查看 Claude Desktop 手动恢复步骤"
        return DesktopRouteToggle(
            isOn: isOn, canChange: idle, compact: compact,
            label: "Claude Desktop Gateway 服务来源", value: claudeDesktopSourceValue(status),
            hint: isOn ? restoreHint : "配置并确认接入蜂桥 Gateway",
            identifier: "claude-desktop.gateway.switch", choose: isOn ? showClaudeDesktopRestore : showClaudeDesktopGateway
        )
    }

    var claudeDesktopGatewayStatus: String {
        if claudeDesktopOperation != nil { return "Gateway · 正在更新本机配置" }
        if checkingClaudeDesktopGateway { return "Gateway · 正在读取本机配置" }
        if claudeDesktopStatus?.conflict == true { return "Gateway · 配置冲突" }
        if claudeDesktopStatus?.canRecover == true { return "Gateway · 上次操作待修复" }
        if let status = claudeDesktopStatus {
            return "Gateway · " + (status.canApply ? claudeDesktopSourceValue(status) : status.detail ?? "自动配置不可用")
        }
        return "Gateway · 配置待核对"
    }

    private func claudeDesktopSourceValue(_ status: ClaudeDesktopGatewayStatus) -> String {
        if status.usingBeeBridge { return "本机已选蜂桥" }
        return status.activeProfileName ?? "可接入蜂桥"
    }

    var claudeAppStatus: String {
        if opening { return "正在打开桌面应用" }
        if claudeApp.busy { return "正在准备桌面安装" }
        if claudeApp.installPending { return "等待桌面安装完成" }
        switch claudeApp.installed {
        case nil: return "正在检测桌面应用"
        case true?: return "桌面应用已安装"
        case false?: return claudeApp.installationUnverified ? "桌面应用待核验" : "桌面应用未安装"
        }
    }

    @ViewBuilder private var sourceStatus: some View {
        if state.installed == true && !state.busy && !openingConfiguration {
            let usesBee = state.source == .bee
            Label(state.source.configurationStatus, systemImage: state.source == .conflict || state.source == .unknown
                  ? "questionmark.circle" : "checkmark.circle.fill")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .foregroundStyle(usesBee ? DesktopPalette.sourceBeeInk : DesktopPalette.ink)
                .background(usesBee ? DesktopPalette.goldSoft : DesktopPalette.mutedSurface, in: Capsule())
                .accessibilityLabel(state.source.configurationStatus)
        } else {
            Text(openingConfiguration ? "正在打开" : secondaryLine)
                .font(.caption)
                .foregroundStyle(state.installationUnverified ? DesktopPalette.accentInk : DesktopPalette.mutedInk)
                .lineLimit(state.installationUnverified ? nil : compact ? 1 : 2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var identity: some View {
        HStack(spacing: compact ? 9 : 12) {
            DesktopMark(tool: tool, size: compact ? 30 : 43)
            VStack(alignment: .leading, spacing: 3) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(tool.name).font(compact ? .headline : .title3.weight(.semibold))
                        .foregroundStyle(DesktopPalette.ink)
                    sourceStatus
                }
                .accessibilityElement(children: .combine)
                .help(state.detail)
            }
        }
    }

    private func contextButton(_ edit: @escaping () -> Void) -> some View {
        Button(action: edit) {
            Label("配置位置…", systemImage: customContext ? "folder.badge.gearshape" : "folder")
        }
        .buttonStyle(.plain)
        .font(.caption)
        .foregroundStyle(DesktopPalette.accentInk)
        .accessibilityLabel("\(tool.configurationName) 配置位置")
        .accessibilityValue(customContext ? "已自定义" : "自动")
        .disabled(state.busy || openingConfiguration)
        .help(customContext ? "编辑这台 Mac 的自定义配置位置" : "自动使用用户级配置，点按可指定目录")
    }

    private var secondaryLine: String {
        if state.installed == nil { return "正在检测本机工具" }
        if state.installed == false {
            if state.installationUnverified { return state.detail.isEmpty ? "检测到工具，安装状态待核验。" : state.detail }
            if state.busy { return "正在准备安装" }
            if state.installPending { return "等待安装完成" }
            return "本机未安装"
        }
        if state.busy { return "正在应用本机配置" }
        if openingConfiguration { return "正在打开" }
        return state.source.configurationStatus
    }

    private var destination: some View {
        VStack(alignment: .leading, spacing: 4) {
            if state.installed == true, state.source == .bee {
                Text(destinationLabel)
                    .font(.system(.callout, design: state.source == .bee ? .monospaced : .default).weight(.medium))
                    .lineLimit(1)
                Text(tool.protocolLabel).font(.caption)
            } else if state.installationUnverified {
                Label("安装待核验", systemImage: "exclamationmark.triangle")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(DesktopPalette.accentInk)
            } else if state.installed == false {
                Text(tool.installerLabel).font(.callout.weight(.medium))
                Text("macOS").font(.caption)
            }
        }
        .foregroundStyle(DesktopPalette.mutedInk)
        .help(state.detail)
    }

    private var destinationLabel: String {
        switch state.source {
        case .official: return tool.officialLabel
        case .bee: return "api.beeaicloud.com"
        case .other, .unknown, .conflict: return state.source.desktopLabel
        }
    }

    private var toolActions: some View {
        HStack(spacing: compact ? 8 : 13) {
            if state.installed == true {
                if let openCLI {
                    Button(action: openCLI) {
                        Label(compact ? "终端" : "在终端中打开", systemImage: "terminal")
                    }
                    .disabled(state.busy || openingConfiguration || (tool == .codex && cliStatus?.installed != true))
                    .accessibilityLabel("在终端中打开 \(tool == .codex ? "Codex CLI" : tool.configurationName)")
                    .help(tool == .codex && cliStatus?.installed != true
                          ? cliStatus?.detail ?? "正在检测 Codex CLI" : "在终端中使用当前配置和项目")
                }
                if let replaceBinding {
                    Button(action: replaceBinding) { Label("API Key…", systemImage: "key") }
                        .accessibilityLabel("为 \(tool.configurationName) 选择蜂桥 API Key 和模型")
                        .help("选择蜂桥 API Key 和模型")
                        .disabled(state.busy || openingConfiguration || state.source == .conflict)
                }
            }
            if let editContext { contextButton(editContext) }
        }
        .buttonStyle(.plain)
        .font(.caption)
        .foregroundStyle(DesktopPalette.accentInk)
    }

    private func openButton(_ target: DesktopInstallTarget, state: DesktopToolState,
                            emphasis: DesktopActionStyle.Emphasis = .secondary) -> some View {
        Button(action: openTool) {
            if compact { Text("打开") }
            else { Label("打开", systemImage: "arrow.up.right") }
        }
        .buttonStyle(DesktopActionStyle(emphasis: emphasis))
        .disabled(opening || state.busy || (tool == .codex && openingCLI)
                  || (target == .claudeApp && claudeDesktopOperation != nil))
        .accessibilityLabel("打开 \(target.name)")
        .accessibilityValue(opening ? "正在打开" : "")
        .help("打开 \(target.name)")
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder private func installationControl(_ state: DesktopToolState, target: DesktopInstallTarget) -> some View {
        switch state.installed {
        case nil:
            ProgressView().controlSize(.small).accessibilityLabel("正在检测 \(target.name)")
        case false? where !state.canInstall && target == .claudeApp:
            Button { showInstall(target) } label: {
                Label("查看详情", systemImage: "exclamationmark.triangle")
            }
            .buttonStyle(DesktopActionStyle(emphasis: .attention))
            .accessibilityLabel("查看 Claude 安装核验详情")
            .fixedSize(horizontal: true, vertical: false)
        case false? where !state.canInstall:
            Button(action: recheck) {
                Label("重新检测", systemImage: "arrow.clockwise")
            }
            .buttonStyle(DesktopActionStyle())
            .accessibilityLabel("重新检测 \(target.name)")
            .fixedSize(horizontal: true, vertical: false)
        case false?:
            let installLabel = state.installButtonTitle(for: target)
            Button { showInstall(target) } label: {
                Label(installLabel, systemImage: state.busy || state.installPending ? "arrow.right" : "arrow.down.to.line")
            }
            .buttonStyle(DesktopActionStyle(emphasis: state.busy || state.installPending || target == .tool(.claude) ? .secondary : .install))
            .accessibilityLabel("\(target.name) \(installLabel)")
            .fixedSize(horizontal: true, vertical: false)
        case true?:
            EmptyView()
        }
    }

    @ViewBuilder private var controls: some View {
        if state.installed == true || (tool == .codex && state.installationUnverified &&
                                      (state.restoreDestination != nil || state.source == .conflict)) {
            if state.source == .conflict || (tool == .claude && state.source == .unknown) {
                Button(action: showConflict) {
                    Label(state.source == .conflict ? "核对变更" : "核对配置…", systemImage: "exclamationmark.triangle")
                }
                .buttonStyle(DesktopActionStyle(emphasis: .attention))
                .accessibilityLabel("核对 \(tool.configurationName) 配置")
                .disabled(state.busy || openingConfiguration)
                .fixedSize(horizontal: true, vertical: false)
            } else if state.source == .unknown {
                Button("接入蜂桥…") { choose(.bee) }
                    .buttonStyle(DesktopActionStyle())
                    .accessibilityLabel("配置 Codex 蜂桥服务")
                    .disabled(state.busy || openingConfiguration)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                DesktopSourceSwitch(tool: tool, state: state, compact: compact, choose: choose)
                    .disabled(openingConfiguration)
            }
        } else {
            installationControl(state, target: .tool(tool))
        }
    }
}

struct DesktopSourceSwitch: View {
    let tool: ClientTool
    let state: DesktopToolState
    let compact: Bool
    let choose: (ToolSource) -> Void

    private var usesBee: Bool { state.source == .bee }
    private var offersClaudeRecovery: Bool { tool == .claude && usesBee }
    private var offersCodexDefaults: Bool { tool == .codex && usesBee && !state.canRestore && state.restoreDestination == .official }
    private var offersCodexReturn: Bool { tool == .codex && state.source == .official && state.restoreDestination == .bee }
    var canChange: Bool {
        let canEditRoute = state.installed == true || (state.installationUnverified && tool == .codex && state.restoreDestination != nil)
        return canEditRoute && !state.busy && state.source != .unknown && state.source != .conflict
            && (!usesBee || offersClaudeRecovery || state.canRestore || offersCodexDefaults)
    }
    var alternateTitle: String {
        if offersClaudeRecovery { return "恢复配置…" }
        if offersCodexDefaults { return "官方默认" }
        return state.alternateServiceLabel
    }
    var actionHint: String {
        if offersClaudeRecovery { return "查看 Claude Code CLI 配置记录和恢复选项" }
        if offersCodexDefaults { return "预览切回 Codex 官方默认" }
        if offersCodexReturn { return "预览切回原有 Codex 蜂桥配置" }
        if usesBee { return state.canRestore ? "切回\(state.alternateServiceLabel)" : "当前使用蜂桥，未保存可恢复的原配置。" }
        return "切换至蜂桥"
    }

    func requestSource(_ requested: ToolSource) {
        guard canChange, (requested == .bee) != usesBee else { return }
        choose(requested)
    }

    var routeToggle: DesktopRouteToggle {
        DesktopRouteToggle(isOn: usesBee, canChange: canChange, compact: compact,
                           label: "\(tool.configurationName) 服务来源", value: state.source.configurationStatus,
                           hint: actionHint, identifier: "\(tool.id).source.switch") {
            requestSource(usesBee ? .official : .bee)
        }
    }

    var body: some View {
        HStack(spacing: compact ? 4 : 7) {
            endpoint(alternateTitle, active: state.source == .official || state.source == .other) {
                requestSource(.official)
            }
            .accessibilityHidden(!offersClaudeRecovery)
            .accessibilityLabel(offersClaudeRecovery ? "恢复 Claude Code CLI 配置" : alternateTitle)
            .accessibilityIdentifier("\(tool.id).restore")
            .focusable(offersClaudeRecovery)
            routeToggle
            endpoint("蜂桥", active: usesBee) {
                requestSource(.bee)
            }
            .focusable(false)
            .accessibilityHidden(true)
        }
        .fixedSize()
        .help(actionHint)
    }

    private func endpoint(_ label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(label, action: action)
            .buttonStyle(.plain)
            .font(.system(size: compact ? 11 : 13, weight: active ? .semibold : .regular))
            .foregroundStyle(active ? DesktopPalette.ink : DesktopPalette.mutedInk)
            .disabled(!canChange)
    }
}

struct DesktopRouteToggle: NSViewRepresentable {
    @Environment(\.isEnabled) private var enabled
    let isOn: Bool
    let canChange: Bool
    let compact: Bool
    let label: String
    let value: String
    let hint: String
    let identifier: String
    let choose: () -> Void

    func requestChange() {
        if canChange { choose() }
    }

    func makeNSView(context: Context) -> Control {
        let control = Control()
        control.target = control
        control.action = #selector(Control.toggleRequested)
        return control
    }

    func updateNSView(_ control: Control, context: Context) {
        control.controlSize = compact ? .small : .regular
        control.readback = isOn ? .on : .off
        control.isEnabled = canChange && enabled
        control.onRequest = requestChange
        control.toolTip = hint
        control.setAccessibilityIdentifier(identifier)
        control.setAccessibilityLabel(label)
        control.setAccessibilityValueDescription(value)
        control.setAccessibilityHelp(hint)
    }

    final class Control: NSSwitch {
        var readback: NSControl.StateValue = .off {
            didSet { state = readback }
        }
        var onRequest: (() -> Void)?

        @objc func toggleRequested() {
            // Mouse and keyboard interaction can move the native handle before the target action.
            state = readback
            _ = requestSwitch()
        }

        override func accessibilityPerformPress() -> Bool {
            requestSwitch()
        }

        private func requestSwitch() -> Bool {
            guard isEnabled, let onRequest else { return false }
            onRequest()
            return true
        }
    }
}

extension ToolSource {
    var configurationStatus: String {
        switch self {
        case .official, .bee, .other: return "当前配置 · " + desktopLabel
        case .unknown: return "配置来源待确认"
        case .conflict: return "配置冲突，待核对"
        }
    }
}

extension DesktopToolState {
    var awaitingExternalInstall: Bool { installed == false && canInstall && installPending && !busy }
    var restoresOriginalService: Bool { source == .bee && restoreDestination != .official }

    var alternateServiceLabel: String {
        if source == .other || (source == .bee && restoreDestination == .other) { return "其他服务" }
        if source == .unknown || restoresOriginalService { return "原配置" }
        return "官方"
    }

    func installButtonTitle(for target: DesktopInstallTarget) -> String {
        if busy { return "查看进度" }
        if installPending { return "查看安装" }
        return target == .tool(.claude) ? "安装 CLI" : "安装"
    }
}
