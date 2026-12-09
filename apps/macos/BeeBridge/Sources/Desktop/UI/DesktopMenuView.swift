import AppKit
import SwiftUI

@MainActor
struct DesktopMenuView: View {
    @ObservedObject var store: DesktopStore
    @Environment(\.openWindow) private var openWindow
    @State private var switchingTools = Set<ClientTool>()

    var body: some View {
        if store.credentialsPending {
            Button("迁移到本地文件") {
                openConnectionCenter()
                store.showCredentialMigration()
            }
            .buttonStyle(DesktopActionStyle(emphasis: .primary))
            .padding(14)
        } else {
            connectionMenu
        }
    }

    private var connectionMenu: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                DesktopMark(size: 32)
                Text("蜂桥").font(.headline).foregroundStyle(DesktopPalette.ink)
                Spacer()
                if store.account == nil || store.needsReconnect {
                    Button(store.needsReconnect ? "重新连接" : "连接账户") { present(.account) }
                        .buttonStyle(DesktopActionStyle(emphasis: .primary))
                }
            }
            balance
            if let account = store.account {
                Text(syncStatus(account))
                    .font(.caption2)
                    .foregroundStyle(store.accountMessage == nil && !store.needsReconnect
                                     ? DesktopPalette.mutedInk : DesktopPalette.accentInk)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .help(store.accountMessage ?? "")
            }
            VStack(spacing: 0) {
                ForEach(ClientTool.allCases) { tool in
                    if tool != ClientTool.allCases.first { Divider().overlay { DesktopPalette.border } }
                    let state = store.tools[tool] ?? DesktopToolState()
                    DesktopToolRow(
                        tool: tool, state: state, claudeApp: store.claudeApp,
                        compact: true, opening: store.openingTools.contains(tool),
                        openTool: { store.openTool(tool) }, recheck: store.detect,
                        choose: { select($0, for: tool) },
                        showInstall: { target in
                            openConnectionCenter()
                            store.showInstall(target)
                        },
                        showConflict: {
                            openConnectionCenter()
                            store.openConflict(tool)
                        },
                        replaceBinding: {
                            openConnectionCenter()
                            store.retryBinding(tool)
                        },
                        openCLI: { store.openCLI(tool) }, openingCLI: store.openingCLIs.contains(tool),
                        cliStatus: store.codexCLI,
                        claudeDesktopStatus: store.claudeDesktopStatus,
                        checkingClaudeDesktopGateway: store.checkingClaudeDesktopGateway,
                        claudeDesktopOperation: store.claudeDesktopOperation,
                        claudeDesktopGatewayError: store.claudeDesktopOperationError,
                        showClaudeDesktopGateway: {
                            openConnectionCenter()
                            store.openClaudeDesktopGateway()
                        },
                        showClaudeDesktopRestore: {
                            openConnectionCenter()
                            store.openClaudeDesktopRestore()
                        }
                    )
                }
            }
            if let notice = store.notice {
                DesktopInlineNotice(text: notice, symbol: "info.circle")
            }
            Divider().overlay { DesktopPalette.border }
            HStack {
                Button(action: openConnectionCenter) {
                    Label("打开连接中心", systemImage: "arrow.up.right.square")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color(desktopHex: 0x666442))
                Spacer()
                SettingsLink { Text("设置…") }
                    .buttonStyle(.plain)
                    .foregroundStyle(DesktopPalette.mutedInk)
                Button("退出蜂桥") { NSApp.terminate(nil) }
                    .buttonStyle(.plain)
                    .foregroundStyle(DesktopPalette.mutedInk)
                    .keyboardShortcut("q", modifiers: .command)
            }
            .font(.callout)
        }
        .padding(14)
        .frame(width: 316)
        .background(DesktopPalette.panel)
        .onChange(of: store.sheet) { _, sheet in
            if case .conflict(let tool) = sheet, switchingTools.remove(tool) != nil {
                openConnectionCenter()
            }
        }
    }

    private var balance: some View {
        HStack(spacing: 7) {
            Label("钱包余额", systemImage: "wallet.bifold")
                .font(.callout.weight(.semibold))
            Spacer()
            Text(formatUSD(store.account?.balance)).font(.title2.weight(.semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.60)
            if store.account?.balance != nil { Text("USD").font(.caption2.weight(.semibold)) }
        }
        .foregroundStyle(DesktopPalette.panelWalletInk)
        .padding(11)
        .background(DesktopPalette.panelWallet, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }

    private func syncStatus(_ account: DesktopAccountInfo) -> String {
        let updated = account.updatedAt != .distantPast
        let label: String
        if store.needsReconnect || store.accountMessage != nil { label = updated ? "上次同步" : "同步失败" }
        else if store.busyAccount { label = "正在同步" }
        else { label = updated ? "已同步" : "尚未同步" }
        return updated ? "\(label) · \(desktopSyncTime(account.updatedAt))" : label
    }

    private func select(_ source: ToolSource, for tool: ClientTool) {
        let previous = store.sheet
        store.selectSource(source, for: tool)
        if let sheet = store.sheet,
           sheet != previous || sheet == .bind(tool) || sheet == .conflict(tool)
            || (source == .bee && (store.account == nil || store.needsReconnect) && sheet == .account) {
            switchingTools.remove(tool)
            openConnectionCenter()
        } else if store.tools[tool]?.busy == true {
            switchingTools.insert(tool)
        }
    }

    private func present(_ sheet: DesktopSheet) {
        openConnectionCenter()
        store.sheet = sheet
    }

    private func openConnectionCenter() {
        store.openPage(.home)
        NSApp.activate()
        openWindow(id: "main")
    }
}
