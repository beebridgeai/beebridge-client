import AppKit
import SwiftUI

@MainActor
struct DesktopMenuView: View {
    @ObservedObject var store: DesktopStore
    @Environment(\.openWindow) private var openWindow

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
            if !store.workspace.items.isEmpty {
                DesktopWorkspacePicker(store: store)
            }
            balance
            DesktopWorkspaceFeedback(store: store)
            if let workspace = store.workspace.active {
                Text("\(store.workspace.stale ? "上次同步" : "已同步") · \(desktopSyncTime(workspace.updatedAt))")
                    .font(.caption2).foregroundStyle(DesktopPalette.mutedInk)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            } else if let account = store.account {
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
                    DesktopToolRow(store: store, tool: tool, compact: true, showConnectionCenter: openConnectionCenter)
                }
                Divider().overlay { DesktopPalette.border }
                WorkBuddyRow(store: store, compact: true, showConnectionCenter: openConnectionCenter)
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
    }

    private var balance: some View {
        let amount: Decimal? = store.workspace.active == nil ? store.account?.balance : store.workspace.active?.summary.balanceUSD?.decimal
        return HStack(spacing: 7) {
            Label(store.workspace.active == nil ? "钱包余额" : "工作钱包", systemImage: "wallet.bifold")
                .font(.callout.weight(.semibold))
            Spacer()
            Text(formatUSD(amount)).font(.title2.weight(.semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.60)
            if amount != nil { Text("USD").font(.caption2.weight(.semibold)) }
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

    private func present(_ sheet: DesktopSheet) {
        guard store.sheet == nil || store.sheet == sheet else { openConnectionCenter(); return }
        store.sheet = sheet
        openConnectionCenter()
    }

    private func openConnectionCenter() {
        store.openPage(.home)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        openWindow(id: "main")
    }
}
