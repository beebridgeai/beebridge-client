import AppKit
import ServiceManagement
import SwiftUI

@MainActor
struct DesktopSettingsView: View {
    @ObservedObject var store: DesktopStore
    @StateObject private var loginItem: DesktopLoginItem
    @State private var foregroundRefresh = 0
    @Environment(\.openWindow) private var openWindow

    private static let consoleURL = URL(string: "https://beeaicloud.com/dashboard/overview")!

    init(store: DesktopStore) {
        self.init(store: store, loginItem: DesktopLoginItem())
    }

    init(store: DesktopStore, loginItem: @autoclosure @escaping () -> DesktopLoginItem) {
        self.store = store
        _loginItem = StateObject(wrappedValue: loginItem())
    }

    var body: some View {
        Form {
            Section("通用") {
                Toggle(isOn: Binding(get: { loginItem.isRegistered }, set: { loginItem.setRegistered($0) })) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("开机自启动")
                        Text("登录这台 Mac 时在菜单栏运行蜂桥。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .accessibilityIdentifier("settings.login-item")

                if loginItem.status == .requiresApproval {
                    VStack(alignment: .leading, spacing: 8) {
                        DesktopInlineNotice(text: "系统未批准此登录项。请在系统设置中允许蜂桥在登录时打开。",
                                            symbol: "info.circle")
                        Button("打开登录项设置", action: SMAppService.openSystemSettingsLoginItems)
                            .buttonStyle(DesktopActionStyle())
                    }
                }
                if let message = loginItem.message {
                    DesktopInlineNotice(text: message)
                }

                LabeledContent {
                    Link(destination: Self.consoleURL) {
                        Label("在浏览器中打开", systemImage: "arrow.up.right")
                    }
                    .buttonStyle(DesktopActionStyle())
                    .accessibilityLabel("在浏览器中打开蜂桥控制台")
                    .accessibilityIdentifier("settings.console.open")
                } label: {
                    Text("蜂桥控制台")
                    Text("beeaicloud.com")
                }
            }

            DesktopClaudeGatewaySettings(store: store, showConnectionCenter: openConnectionCenter)
                .disabled(store.credentialsPending)

            if store.hasManagedClaudeCLI && !store.credentialsPending {
                Section("旧版配置") {
                    Button("恢复 Claude Code CLI 原配置…") {
                        store.openLegacyClaudeRestore()
                        openConnectionCenter()
                    }
                    .buttonStyle(DesktopActionStyle())
                    .accessibilityIdentifier("settings.claude-cli.restore")
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 500)
        .task(id: foregroundRefresh) {
            loginItem.refresh()
            await store.refreshLegacyClaudeRestore()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            loginItem.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            foregroundRefresh += 1
        }
    }

    private func openConnectionCenter() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        openWindow(id: "main")
    }
}
