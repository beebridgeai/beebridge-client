import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct DesktopSheetContent: View {
    @ObservedObject var store: DesktopStore

    var body: some View {
        if let sheet = store.sheet {
            DesktopSheetView(store: store, sheet: sheet).id(sheet.id)
        }
    }
}

@MainActor
struct DesktopSheetView: View {
    @ObservedObject var store: DesktopStore
    let sheet: DesktopSheet

    var body: some View {
        switch sheet {
        case .account:
            DesktopAccountSheet(store: store)
        case .credentialMigration:
            DesktopCredentialMigrationSheet(store: store)
        case .bind(let tool):
            DesktopBindingSheet(store: store, tool: tool)
        case .conflict(let tool):
            DesktopConflictSheet(store: store, tool: tool)
        case .install(let target):
            DesktopInstallSheet(store: store, target: target)
        case .workBuddy, .workBuddyGuide, .workBuddyRestore:
            WorkBuddySheet(store: store, sheet: sheet)
        case .claudeDesktopGateway:
            DesktopClaudeGatewaySheet(store: store)
        case .claudeDesktopRestore:
            DesktopClaudeGatewayRestoreSheet(store: store)
        case .codexContext:
            DesktopToolContextEditor(tool: .codex, context: store.contexts[.codex] ?? .init()) { draft in
                await store.setContext(.codex, configDirectory: draft.configDirectory,
                                       projectDirectory: draft.projectDirectory, profile: draft.profile)
            } close: {
                store.dismissSheet()
            }
        }
    }
}

@MainActor
struct DesktopModal<Mark: View, Content: View, Actions: View>: View {
    let title: String
    let subtitle: String
    var contentHeight: CGFloat = 284
    @ViewBuilder var mark: () -> Mark
    @ViewBuilder var content: () -> Content
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            mark()
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)

            ViewThatFits(in: .vertical) {
                content().fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    content().frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxHeight: contentHeight)
            HStack(spacing: 9) {
                Spacer(minLength: 0)
                actions()
            }
        }
        .padding(22)
        .frame(width: 464)
        .background(DesktopPalette.surface)
    }
}

private struct DesktopDetails: View {
    let rows: [(label: String, text: String)]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(rows.indices, id: \.self) { index in
                if index > 0 { Divider() }
                let row = rows[index]
                HStack(alignment: .firstTextBaseline, spacing: 14) {
                    Text(row.label)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 62, alignment: .leading)
                    Text(row.text)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .textSelection(.enabled)
                }
                .font(.callout)
                .padding(.vertical, 8)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 12)
        .background(DesktopPalette.mutedSurface, in: RoundedRectangle(cornerRadius: 9))
    }
}

@MainActor
private struct DesktopCredentialMigrationSheet: View {
    @ObservedObject var store: DesktopStore

    var body: some View {
        DesktopModal(title: "迁移蜂桥凭据", subtitle: "迁移后可以继续使用原账户和工具配置。") {
            DesktopMark(size: 43)
        } content: {
            VStack(alignment: .leading, spacing: 11) {
                Text("凭据将以明文保存在 ~/.beebridge/credentials.json。以当前用户身份运行且有目录访问权的程序可以读取。迁移时，macOS 可能要求允许访问蜂桥的旧钥匙串条目。")
                if let message = store.migrationMessage { DesktopInlineNotice(text: message) }
                if store.migratingCredentials { ProgressView("正在核对并迁移凭据…").controlSize(.small) }
            }
            .font(.callout)
        } actions: {
            Button("稍后", action: store.dismissSheet)
                .buttonStyle(DesktopActionStyle())
                .keyboardShortcut(.cancelAction)
                .disabled(store.migratingCredentials)
            Button("迁移到本地文件", action: store.migrateCredentials)
                .buttonStyle(DesktopActionStyle(emphasis: .primary))
                .disabled(store.migratingCredentials)
        }
        .interactiveDismissDisabled(store.migratingCredentials)
    }
}

@MainActor
private struct DesktopAccountSheet: View {
    @ObservedObject var store: DesktopStore
    @State private var confirmDisconnect = false

    var body: some View {
        let account = store.account
        let authorizing = account == nil || store.needsReconnect
        DesktopModal(title: store.needsReconnect ? "重新连接蜂桥账户" : account?.displayName ?? "连接蜂桥账户",
                     subtitle: authorizing ? "在系统浏览器中打开蜂桥并确认授权。" : "管理这台 Mac 的蜂桥账户连接。") {
            if let account { DesktopAvatar(name: account.name, size: 43) }
            else { DesktopMark(size: 43) }
        } content: {
            VStack(alignment: .leading, spacing: 11) {
                if let account {
                    DesktopDetails(rows: [
                        ("钱包余额", account.balance == nil ? "—" : "\(formatUSD(account.balance)) USD"),
                        ("最近同步", account.updatedAt == .distantPast ? "尚未同步" : desktopSyncTime(account.updatedAt))
                    ])
                } else {
                    DesktopDetails(rows: [
                        ("账号资料", "识别蜂桥账户"),
                        ("账户用量", "查看余额和请求用量"),
                        ("API Key", "查看脱敏列表及读取所选 Key")
                    ])
                }
                if let message = store.accountMessage { DesktopInlineNotice(text: message) }
                if store.busyAccount && authorizing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("等待在浏览器中完成授权…").foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    .accessibilityElement(children: .combine)
                }
            }
        } actions: {
            if account != nil {
                Button("断开账户", role: .destructive) { confirmDisconnect = true }
                    .buttonStyle(.bordered)
                    .disabled(store.busyAccount)
                Spacer(minLength: 0)
            }
            Button(authorizing ? "取消" : "关闭", action: close)
                .buttonStyle(DesktopActionStyle())
                .keyboardShortcut(.cancelAction)
            if authorizing {
                Button(store.needsReconnect ? "重新连接" : "打开浏览器授权", action: store.connect)
                    .buttonStyle(DesktopActionStyle(emphasis: .primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(store.busyAccount)
            } else {
                Button("查看账户用量") {
                    store.dismissSheet()
                    store.openPage(.usage)
                }
                .buttonStyle(DesktopActionStyle(emphasis: .primary))
                .keyboardShortcut(.defaultAction)
            }
        }
        .alert("断开蜂桥账户？", isPresented: $confirmDisconnect) {
            Button("取消", role: .cancel) {}
            Button("断开账户", role: .destructive, action: store.disconnect)
        } message: {
            Text("这会移除这台 Mac 保存的蜂桥账户授权。")
        }
    }

    private func close() {
        if store.busyAccount && (store.account == nil || store.needsReconnect) { store.cancelLogin() }
        store.dismissSheet()
    }
}

@MainActor
private struct DesktopBindingSheet: View {
    @ObservedObject var store: DesktopStore
    let tool: ClientTool
    @State private var showAdvancedModels = false

    private var selectedKey: Binding<Int64?> {
        Binding(get: { store.selectedKeyID }, set: { id in
            if let id { store.selectKey(id) }
        })
    }

    var body: some View {
        DesktopModal(title: "将 Codex 接入蜂桥", subtitle: "选择 Codex 使用的蜂桥 API Key。") {
            DesktopMark(tool: tool, size: 43)
        } content: {
            VStack(alignment: .leading, spacing: 13) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                    GridRow {
                        Text("模型 API Key").font(.callout.weight(.semibold))
                        Picker("模型 API Key", selection: selectedKey) {
                            Text("请选择 API Key").tag(nil as Int64?)
                            ForEach(store.keys) { key in
                                Text(key.usable ? keyLabel(key) : "\(keyLabel(key)) · 不可用")
                                    .tag(Optional(key.id))
                                    .disabled(!key.usable)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 292, alignment: .leading)
                        .accessibilityLabel("模型 API Key")
                        .disabled(store.needsReconnect || !store.keys.contains(where: \.usable))
                    }
                }
                DisclosureGroup(isExpanded: $showAdvancedModels) {
                    Picker("模型", selection: $store.selectedModel) {
                        Text("沿用 Codex 设置").tag("")
                        ForEach(store.models, id: \.self) { model in Text(model).tag(model) }
                    }
                    .frame(maxWidth: 335, alignment: .leading)
                    .padding(.top, 6)
                    .disabled(!store.hasVerifiedCodexKey || store.busyBinding || store.needsReconnect)
                    .accessibilityIdentifier("codex.binding.model")
                } label: {
                    Text(store.selectedModel.isEmpty ? "高级模型设置" : "高级模型设置 · \(store.selectedModel)")
                }
                DesktopDetails(rows: routeDetails)
                if store.busyBinding {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(store.selectedKeyID == nil ? "正在加载 API Key…" : "正在验证 API Key…")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                } else if let message = store.bindingMessage {
                    DesktopInlineNotice(text: message)
                    if !store.keys.contains(where: \.usable) {
                        Link("打开蜂桥 API Key 管理", destination: Self.keyManagementURL)
                            .font(.callout)
                    }
                }
            }
        } actions: {
            if store.needsReconnect || (store.bindingMessage != nil && !store.hasVerifiedCodexKey) {
                Button(store.needsReconnect ? "重新连接" : "重新加载") {
                    if let id = store.selectedKeyID, !store.needsReconnect { store.selectKey(id) }
                    else { store.retryBinding(tool) }
                }
                .buttonStyle(DesktopActionStyle())
                .disabled(store.busyBinding)
            }
            Button("取消", action: store.dismissSheet)
                .buttonStyle(DesktopActionStyle())
                .keyboardShortcut(.cancelAction)
            Button("保存并接入") { store.confirmBinding(tool) }
                .buttonStyle(DesktopActionStyle(emphasis: .primary))
                .keyboardShortcut(.defaultAction)
                .disabled(!store.canConfirmBinding(tool))
        }
    }

    private static let keyManagementURL = URL(string: "https://beeaicloud.com/c-keys")!

    private var routeDetails: [(label: String, text: String)] {
        let endpoint = ("服务地址", tool.bridgeEndpoint)
        guard let path = store.tools[tool]?.path, !path.isEmpty else { return [endpoint] }
        return [endpoint, ("本机文件", path)]
    }

    private func keyLabel(_ key: DesktopKey) -> String {
        key.name.isEmpty ? key.masked : "\(key.name)  \(key.masked)"
    }
}

private struct ClaudeGatewayProfileDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

@MainActor
private struct DesktopClaudeGatewaySheet: View {
    @ObservedObject var store: DesktopStore
    @State private var showHandoff = false
    @State private var showAdvancedModels = false
    @State private var exportDocument: ClaudeGatewayProfileDocument?
    @State private var isExporting = false
    @State private var exportMessage: String?

    private var applied: Bool { store.claudeDesktopResult == .apply }
    private var busy: Bool { store.claudeDesktopOperation != nil }

    var body: some View {
        DesktopModal(title: showHandoff ? "在 Claude Desktop 中配置" : applied ? "Claude Desktop 配置已保存" : "将 Claude Desktop 接入蜂桥",
                     subtitle: showHandoff ? "将配置导入为一个独立的 Profile。" : applied ? "请在 Claude Desktop 中核对服务来源。" : "选择 API Key，启动 Claude Desktop 时会自动发现模型。") {
            DesktopMark(tool: .claude, size: 43)
        } content: {
            if showHandoff { handoff }
            else if applied {
                VStack(alignment: .leading, spacing: 11) {
                    DesktopClaudeGatewayReadback(status: store.claudeDesktopStatus)
                    DesktopClaudeGatewayFeedback(store: store)
                    DisclosureGroup("Claude 仍显示 Claude.ai？") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(claudeDesktopConfigurationMenu)
                            Text("在右上角选中 BeeBridge，点 Apply Changes，再点 Relaunch now。")
                        }
                        .font(.callout)
                    }
                }
            } else { selection }
        } actions: {
            if showHandoff {
                Button("返回") { showHandoff = false; exportMessage = nil }
                    .buttonStyle(DesktopActionStyle())
                    .keyboardShortcut(.cancelAction)
                Button("保存 JSON…", action: exportProfile)
                    .buttonStyle(DesktopActionStyle())
                    .disabled(!store.canPrepareClaudeDesktopGateway || isExporting)
                    .accessibilityIdentifier("claude-desktop.gateway.export")
                openClaudeDesktopButton(store)
            } else {
                Button(applied ? "完成" : "关闭", action: store.dismissSheet)
                    .buttonStyle(DesktopActionStyle())
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                if !applied {
                    Button("应用到 Claude Desktop", action: store.applyClaudeDesktopGateway)
                        .buttonStyle(DesktopActionStyle(emphasis: .primary))
                        .disabled(!store.canApplyClaudeDesktopGateway)
                        .accessibilityIdentifier("claude-desktop.gateway.apply")
                }
            }
        }
        .fileExporter(isPresented: $isExporting, document: exportDocument, contentType: .json,
                      defaultFilename: ClaudeDesktopGateway.importFilename) { result in
            exportDocument = nil
            switch result {
            case .success(let url):
                exportMessage = "已保存 \(url.lastPathComponent)。请在 Claude Desktop 导入并应用。"
            case .failure:
                exportMessage = "无法保存导入文件，请重试。"
            }
        }
        .onChange(of: store.canPrepareClaudeDesktopGateway) { _, available in
            if !available { showHandoff = false }
        }
    }

    private var selection: some View {
        VStack(alignment: .leading, spacing: 11) {
            let keySelection = Binding(get: { store.selectedKeyID }, set: { if let id = $0 { store.selectKey(id) } })
            Picker("模型 API Key", selection: keySelection) {
                Text("请选择 API Key").tag(nil as Int64?)
                ForEach(store.keys.filter(\.usable)) { key in
                    Text(keyLabel(key)).tag(Optional(key.id))
                }
            }
            .disabled(busy || store.needsReconnect || !store.keys.contains(where: \.usable))
            .accessibilityIdentifier("claude-desktop.gateway.key")
            if store.hasVerifiedClaudeDesktopKey { advancedModels }
            if store.busyBinding {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在验证 API Key…").foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            } else if let message = store.bindingMessage {
                DesktopInlineNotice(text: message)
            }
            if !busy && (store.needsReconnect || (store.bindingMessage != nil && !store.hasVerifiedClaudeDesktopKey)) {
                Button(store.needsReconnect ? "重新连接蜂桥" : "重新验证 Key") {
                    if let id = store.selectedKeyID, !store.needsReconnect { store.selectKey(id) }
                    else { store.openClaudeDesktopGateway() }
                }
                .buttonStyle(DesktopActionStyle())
                .disabled(store.busyBinding)
            }
            if store.claudeDesktopStatus?.canApply == true && store.claudeDesktopOperationError == nil && !busy {
                Text("将 Gateway 和 Key 保存到蜂桥的本机 Profile。下次完整启动 Claude Desktop 时读取。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            DesktopClaudeGatewayFeedback(store: store)
            if !store.checkingClaudeDesktopGateway && (store.claudeDesktopStatus?.activeProfileName == nil || store.claudeDesktopStatus?.canApply != true || store.claudeDesktopOperationError != nil) {
                Button("在 Claude Desktop 中手动配置…") { showHandoff = true }
                    .buttonStyle(DesktopActionStyle())
                    .disabled(!store.canPrepareClaudeDesktopGateway)
                    .accessibilityIdentifier("claude-desktop.gateway.continue")
            }
        }
    }

    private var advancedModels: some View {
        DisclosureGroup("高级模型设置", isExpanded: $showAdvancedModels) {
            VStack(alignment: .leading, spacing: 8) {
                let model = Binding(get: { store.selectedModel }, set: { name in
                    store.selectedModel = name
                    store.claudeDesktopAliasTarget = ""
                })
                TextField("模型 ID 或别名", text: model, prompt: Text("留空则自动发现"))
                    .accessibilityIdentifier("claude-desktop.gateway.model")
                if !store.models.isEmpty {
                    Menu("从已核验模型中选择") {
                        ForEach(store.models, id: \.self) { name in
                            Button(name) { model.wrappedValue = name }
                        }
                    }
                }
                if !store.selectedModel.isEmpty {
                    TextField("对应的 Claude 模型", text: $store.claudeDesktopAliasTarget, prompt: Text("选填，例如 claude-sonnet-5"))
                        .accessibilityIdentifier("claude-desktop.gateway.model-alias")
                }
                Text("填写模型 ID 后，Claude Desktop 会使用显式模型列表。使用路由别名时可填写对应的 Claude 模型。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding(.top, 6)
        }
        .disabled(busy || store.busyBinding || store.needsReconnect)
        .accessibilityIdentifier("claude-desktop.gateway.advanced-models")
    }

    private var handoff: some View {
        VStack(alignment: .leading, spacing: 10) {
            DesktopDetails(rows: profileDetails)
            Text(claudeDesktopConfigurationMenu)
            Text("先记下原 Profile。在右上角配置选择器点 Import configuration…，把保存的 JSON 导入为新的蜂桥 Profile。")
            Text("在 Connection → Gateway API key 粘贴所选 Key，再点 Test connection 和 Apply Changes → Relaunch now。")
            Button("复制所选 API Key", action: store.copyClaudeDesktopGatewayKey)
                .buttonStyle(DesktopActionStyle())
                .disabled(!store.canPrepareClaudeDesktopGateway)
                .accessibilityIdentifier("claude-desktop.gateway.copy-key")
                .help("Key 仅复制到本机剪贴板，2 分钟后自动清除。")
            if let message = store.bindingMessage { DesktopInlineNotice(text: message, symbol: "info.circle") }
            if let exportMessage { DesktopInlineNotice(text: exportMessage, symbol: "info.circle") }
            if let error = store.claudeDesktopLaunchError { DesktopInlineNotice(text: error) }
            DisclosureGroup("手动填写 Gateway") {
                VStack(alignment: .leading, spacing: 5) {
                    Text("在蜂桥专属 Profile 中选择 Gateway 和 Static API key。将 Gateway auth scheme 设为 \(ClaudeDesktopGateway.authScheme)，填写上方地址，清空 Custom inference headers，再粘贴蜂桥 Key。")
                    if store.claudeDesktopExplicitModel != nil {
                        Text("在 Models 中填写上方模型设置。")
                    } else {
                        Text("清空 Models 中的显式模型列表以启用自动发现。")
                    }
                }
                .padding(.top, 4)
            }
            claudeDesktopDocsLink
        }
        .font(.callout)
    }

    private var profileDetails: [(label: String, text: String)] {
        var rows = [("Gateway URL", ClaudeDesktopGateway.baseURL)]
        if let model = store.claudeDesktopExplicitModel {
            rows.append(("模型 ID", model.name))
            if let target = model.behavesAs { rows.append(("对应的 Claude 模型", target)) }
        } else {
            rows.append(("模型", "自动发现"))
        }
        if let key = store.keys.first(where: { $0.id == store.selectedKeyID }) { rows.append(("API Key", keyLabel(key))) }
        return rows
    }

    private func keyLabel(_ key: DesktopKey) -> String {
        key.name.isEmpty ? key.masked : "\(key.name)  \(key.masked)"
    }

    private func exportProfile() {
        guard let json = store.claudeDesktopImportProfile() else { return }
        exportMessage = nil
        exportDocument = ClaudeGatewayProfileDocument(data: json)
        isExporting = true
    }
}

@MainActor
private struct DesktopClaudeGatewayRestoreSheet: View {
    @ObservedObject var store: DesktopStore

    var body: some View {
        let status = store.claudeDesktopRestorePreview
        let repairing = store.claudeDesktopStatus?.canRecover == true || store.claudeDesktopOperation == .recover
            || store.claudeDesktopResult == .recover
        DesktopModal(title: repairing ? "修复 Claude Desktop 配置" : "恢复 Claude Desktop 配置",
                     subtitle: "核对本机 Profile 与可用的恢复选项。") {
            DesktopMark(tool: .claude, size: 43)
        } content: {
            DesktopClaudeGatewayRecovery(store: store, status: status)
        } actions: {
            Button("关闭", action: store.dismissSheet)
                .buttonStyle(DesktopActionStyle())
                .keyboardShortcut(.cancelAction)
                .disabled(store.claudeDesktopOperation != nil)
            if let status, status.canRestore {
                Button("恢复原配置") { store.confirmClaudeDesktopRestore(expecting: status) }
                    .buttonStyle(DesktopActionStyle(emphasis: .primary))
                    .disabled(!store.canConfirmClaudeDesktopRestore)
                    .accessibilityIdentifier("claude-desktop.gateway.restore.confirm")
            } else if !store.checkingClaudeDesktopGateway && store.claudeApp.installed == true {
                openClaudeDesktopButton(store)
            }
        }
    }
}

@MainActor
struct DesktopClaudeGatewaySettings: View {
    @ObservedObject var store: DesktopStore
    let showConnectionCenter: () -> Void

    var body: some View {
        Section("Claude Desktop Gateway") {
            DesktopClaudeGatewayRecovery(store: store, status: store.claudeDesktopStatus)
            HStack {
                Spacer()
                if store.claudeDesktopStatus?.canRestore == true {
                    Button("恢复原配置…") {
                        store.openClaudeDesktopRestore()
                        if store.sheet != nil { showConnectionCenter() }
                    }
                    .buttonStyle(DesktopActionStyle(emphasis: .primary))
                    .disabled(!store.canRestoreClaudeDesktopGateway)
                    .accessibilityIdentifier("claude-desktop.gateway.restore.preview")
                } else if store.claudeApp.installed == true {
                    openClaudeDesktopButton(store)
                }
            }
        }
        .task(id: store.credentialsPending) {
            guard !store.credentialsPending else { return }
            store.recheckClaudeDesktopGateway()
            store.detectInstallation(.claudeApp)
        }
    }
}

@MainActor
private struct DesktopClaudeGatewayRecovery: View {
    @ObservedObject var store: DesktopStore
    let status: ClaudeDesktopGatewayStatus?

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            if !store.checkingClaudeDesktopGateway {
                DesktopClaudeGatewayReadback(status: status)
                if let status, status.canRestore && store.claudeDesktopOperation == nil {
                    DesktopDetails(rows: [("恢复目标", status.originalProfileName ?? "接入蜂桥前的配置")])
                    Text("恢复可以离线完成。下次完整启动 Claude Desktop 时读取。")
                        .foregroundStyle(.secondary)
                }
            }
            DesktopClaudeGatewayFeedback(store: store)
            if store.claudeDesktopStatus?.canRestore != true && store.claudeDesktopResult != .restore
                && !store.checkingClaudeDesktopGateway && store.claudeDesktopOperation == nil {
                if store.claudeDesktopStatus?.detail == nil && store.claudeDesktopOperationError == nil {
                    Text("当前没有可自动恢复的蜂桥记录。")
                }
                DisclosureGroup("在 Claude Desktop 中恢复") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(claudeDesktopConfigurationMenu)
                        Text("在右上角配置选择器选回原 Profile，核对服务地址，再点 Apply Changes → Relaunch now。")
                        Text("如果原先使用 Claude 官方账户，在登录页选择 Claude.ai 登录。")
                        claudeDesktopDocsLink
                    }
                    .padding(.top, 5)
                }
            }
        }
        .font(.callout)
    }
}

private struct DesktopClaudeGatewayReadback: View {
    let status: ClaudeDesktopGatewayStatus?

    var body: some View {
        if let status, !status.conflict, status.canApply || status.canRecover {
            let profile = status.activeProfileName ?? (status.usingBeeBridge ? "BeeBridge" : "未选本机 Profile")
            let model = status.model ?? (status.modelDiscoveryDisabled ? "自动发现已关闭" : "自动发现")
            let rows = [("本机 Profile", profile)] + (status.usingBeeBridge ? [("模型", model)] : [])
            DesktopDetails(rows: rows)
        }
    }
}

@MainActor
private struct DesktopClaudeGatewayFeedback: View {
    @ObservedObject var store: DesktopStore

    var body: some View {
        if let operation = store.claudeDesktopOperation {
            progress(operation == .apply ? "正在核验所选 Key 并保存本机 Profile…" : "正在更新并回读本机 Profile…")
        } else if store.checkingClaudeDesktopGateway {
            progress("正在读取本机 Profile…")
        }
        if let error = store.claudeDesktopOperationError {
            DesktopInlineNotice(text: error)
        }
        if let detail = store.claudeDesktopStatus?.detail, detail != store.claudeDesktopOperationError {
            DesktopInlineNotice(text: detail)
        }
        if let error = store.claudeDesktopLaunchError { DesktopInlineNotice(text: error) }
        if let result = store.claudeDesktopResult, store.claudeDesktopOperationError == nil {
            let message: String = switch result {
            case .apply: "本机已选用蜂桥 Profile。进入 Claude Desktop 后，若显示服务选择页，请选择蜂桥 Gateway。"
            case .restore: "本机已切回原配置。若原先登录的是 Claude 官方账户，请在服务选择页选择 Claude.ai。"
            case .recover: "上次操作已修复，当前 Profile 已回读。"
            }
            DesktopInlineNotice(text: message, symbol: "info.circle")
            Text(store.claudeDesktopNeedsRestart
                 ? "请在当前会话结束后完全退出 Claude Desktop，再重新打开以加载配置。"
                 : "下次打开 Claude Desktop 时会读取本机配置。")
                .font(.callout).foregroundStyle(.secondary)
        }
        if store.canRecoverClaudeDesktopGateway {
            Button("修复上次操作", action: store.recoverClaudeDesktopGateway)
                .buttonStyle(DesktopActionStyle(emphasis: .attention))
                .accessibilityIdentifier("claude-desktop.gateway.recover")
        }
        if store.claudeDesktopOperation == nil && !store.checkingClaudeDesktopGateway
            && (store.claudeDesktopOperationError != nil || store.claudeDesktopStatus?.detail != nil || store.claudeDesktopResult != nil) {
            Button("重新读取配置", action: store.recheckClaudeDesktopGateway)
                .buttonStyle(.link)
                .accessibilityIdentifier("claude-desktop.gateway.recheck")
        }
    }

    private func progress(_ label: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(label).foregroundStyle(.secondary)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}

private let claudeDesktopConfigurationMenu = "在 Claude Desktop 菜单栏打开 Developer → Configure Third-Party Inference…。若未显示 Developer，先到 Help → Troubleshooting → Enable Developer Mode。"

private var claudeDesktopDocsLink: some View {
    Link("Anthropic 官方配置说明", destination: ClaudeDesktopGateway.instructionsURL)
}

@MainActor
private func openClaudeDesktopButton(_ store: DesktopStore) -> some View {
    Button(store.openingTools.contains(.claude) ? "正在打开…" : "打开 Claude Desktop") { store.openTool(.claude) }
        .buttonStyle(DesktopActionStyle(emphasis: .primary))
        .disabled(store.claudeApp.installed != true || store.claudeApp.busy || store.openingTools.contains(.claude)
                  || store.claudeDesktopOperation != nil)
        .accessibilityIdentifier("claude-desktop.gateway.open-app")
}

@MainActor
private struct DesktopConflictSheet: View {
    @ObservedObject var store: DesktopStore
    let tool: ClientTool
    @State private var pickingBackup = false

    var body: some View {
        let row = store.tools[tool] ?? DesktopToolState()
        let preview = store.restorePreview
        let hasConflicts = preview?.hasConflicts ?? (row.source == .conflict)
        let officialDefaults = preview?.origin == .codexOfficialDefaults
        let previousCodexRoute = preview?.origin == .codexPreviousRoute
        let title = officialDefaults ? "切回 Codex 官方默认" : previousCodexRoute ? "切回原有 Codex 蜂桥配置"
            : hasConflicts ? "核对 \(tool.configurationName) 配置冲突" : "恢复 \(tool.configurationName) 配置"
        DesktopModal(title: title, subtitle: officialDefaults || previousCodexRoute
                     ? "请核对将更改的本机路由字段。" : "先预览将写回的字段，再确认恢复。") {
            Image(systemName: hasConflicts ? "exclamationmark.triangle" : "arrow.uturn.backward")
                .font(.title2.weight(.medium))
                .foregroundStyle(DesktopPalette.accentInk)
                .frame(width: 43, height: 43)
                .background(DesktopPalette.goldSoft, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
        } content: {
            VStack(alignment: .leading, spacing: 10) {
                DesktopDetails(rows: details(row, preview: preview))
                if let message = store.restoreMessage { DesktopInlineNotice(text: message) }
                if let preview {
                    if preview.source == .bee && !previousCodexRoute {
                        DesktopInlineNotice(text: "这份配置恢复后仍会使用蜂桥。")
                    } else if preview.source == .unknown {
                        DesktopInlineNotice(text: "可以恢复预览中的字段。恢复后请核对实际服务来源。")
                    }
                    if let note = preview.statusNote { DesktopInlineNotice(text: note) }
                    if preview.hasConflicts {
                        DesktopInlineNotice(text: "标记的字段在上次切换后发生了变更。恢复会覆盖这些值。")
                    }
                }
                if store.restoreOptions?.canSelectBackup == true {
                    recoveryOptions(current: preview, disabled: row.busy || store.busyRestorePreview)
                }
                if let preview {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(preview.changes) { change in changeRow(change, hidesValues: tool == .claude) }
                    }
                } else if store.busyRestorePreview {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在读取恢复预览…").font(.callout).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        } actions: {
            if store.restoreMessage != nil && preview == nil && store.restoreOptions?.canSelectBackup != true {
                Button("重新读取") { store.prepareRestore(tool) }
                    .buttonStyle(DesktopActionStyle())
                    .disabled(row.busy || store.busyRestorePreview)
            }
            Button("保留当前配置", action: store.dismissSheet)
                .buttonStyle(DesktopActionStyle())
                .keyboardShortcut(.cancelAction)
                .disabled(row.busy)
            let confirmTitle = officialDefaults ? "确认切回官方默认" : previousCodexRoute ? "确认切回蜂桥"
                : tool == .claude && preview?.endsManagementOnly == true ? "结束本次管理" : "确认恢复"
            Button(confirmTitle) { store.confirmRestore(tool) }
                .accessibilityIdentifier("\(tool.id).restore.confirm")
                .buttonStyle(DesktopActionStyle(emphasis: .primary))
                .disabled(!store.canConfirmRestore(tool))
        }
        .fileImporter(isPresented: $pickingBackup, allowedContentTypes: [.item], allowsMultipleSelection: false) { selection in
            switch selection {
            case .success(let urls):
                if let url = urls.first { store.selectRestoreBackup(url, for: tool) }
            case .failure:
                store.restoreBackupPickerFailed(tool)
            }
        } onCancellation: {}
        .fileDialogBrowserOptions([.includeHiddenFiles])
        .fileDialogMessage("选择在接入蜂桥前保存的 Claude Code 设置 JSON 文件。")
        .fileDialogConfirmationLabel("预览备份")
    }

    private func recoveryOptions(current: RouteRestorePreview?, disabled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let baseline = store.restoreOptions?.preview, baseline.id != current?.id {
                Button(baseline.usesExactBaseline ? "查看上次接入前的配置" : "查看较早的已验证配置") {
                    store.selectRestorePreview(baseline, for: tool)
                }
            }
            if let earlier = store.restoreOptions?.earlier, earlier.id != current?.id {
                Button("查看较早的已验证配置") { store.selectRestorePreview(earlier, for: tool) }
            }
            Text("请选择接入蜂桥前保存的 Claude Code 设置 JSON 文件。只会合并路由、模型和认证字段。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("选择备份文件…") { pickingBackup = true }
                .accessibilityIdentifier("claude.restore.chooseBackup")
        }
        .buttonStyle(DesktopActionStyle())
        .disabled(disabled)
    }

    private func details(_ row: DesktopToolState, preview: RouteRestorePreview?) -> [(label: String, text: String)] {
        let path = preview?.path ?? row.path
        var values = [("当前来源", row.source.desktopLabel)]
        if let preview {
            let origin: String
            switch preview.origin {
            case .baseline: origin = "上次接入前的蜂桥快照"
            case .history: origin = "较早的已验证恢复记录"
            case .backupFile(let url): origin = "手选备份 · " + url.lastPathComponent
            case .codexOfficialDefaults: origin = "Codex 官方默认"
            case .codexPreviousRoute: origin = "切回官方前保存的本机蜂桥路由"
            }
            values.append(("恢复依据", origin))
            values.append(("恢复后来源", preview.source.desktopLabel))
        }
        if !path.isEmpty { values.insert(("本机文件", path), at: 0) }
        return values
    }

    private func changeRow(_ change: RouteRestorePreview.Change, hidesValues: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(change.field)
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                if change.conflict {
                    Label("配置冲突", systemImage: "exclamationmark.triangle")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(DesktopPalette.accentInk)
                } else if hidesValues && change.current == change.restored {
                    Text("值将变更").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                }
            }
            Text("当前值：\(change.current)").foregroundStyle(.secondary)
            Text("恢复值：\(change.restored)")
        }
        .font(.caption)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(change.conflict ? DesktopPalette.goldSoft : DesktopPalette.mutedSurface,
                    in: RoundedRectangle(cornerRadius: 7))
        .accessibilityElement(children: .combine)
    }
}

struct DesktopDownloadProgress: View {
    let progress: InstallerDownloadProgress

    private func size(_ bytes: Int64) -> String {
        String(format: "%.1f MB", Double(bytes) / 1_000_000)
    }

    var body: some View {
        let received = size(progress.receivedBytes)
        let total = progress.totalBytes.map { " / " + size($0) } ?? ""
        VStack(spacing: 6) {
            HStack {
                Text("已下载 \(received)\(total)").foregroundStyle(DesktopPalette.mutedInk)
                Spacer()
                if let percent = progress.percent {
                    Text("\(percent)%").fontWeight(.semibold).foregroundStyle(DesktopPalette.ink)
                }
            }
            .font(.callout).monospacedDigit()
            ProgressView(value: progress.fractionCompleted)
                .progressViewStyle(.linear)
                .tint(DesktopPalette.goldBarSelected)
                .accessibilityLabel("下载进度")
                .accessibilityIdentifier("installer.download.progress")
        }
    }
}

@MainActor
private struct DesktopInstallSheet: View {
    @ObservedObject var store: DesktopStore
    let target: DesktopInstallTarget

    var body: some View {
        let state = store.installState(target)
        DesktopModal(title: title(state), subtitle: subtitle(state)) {
            if target == .workBuddy { WorkBuddyMark(size: 43) }
            else { DesktopMark(tool: target.tool, size: 43) }
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                if !state.installationUnverified {
                    let source = target == .claudeApp ? "Anthropic · 磁盘映像" : (target.tool?.installerLabel ?? "腾讯 · 磁盘映像")
                    DesktopDetails(rows: [("安装来源", source), ("适用系统", "macOS")])
                }
                if !state.busy {
                    if target == .claudeApp, state.installed == false {
                        Link("前往 Claude 官方下载页", destination: DesktopInstaller.claudeAppInstallURL)
                            .font(.callout)
                    } else if target == .workBuddy, state.installed == false {
                        Link("前往 WorkBuddy 官方下载页", destination: InstallerSources.workBuddyPage)
                            .font(.callout)
                    } else if let tool = target.tool, state.canInstall || state.installationUnverified {
                        Link("打开官方安装说明", destination: DesktopInstaller.officialInstallURL(for: tool))
                            .font(.callout)
                    }
                }
                if let progress = state.downloadProgress {
                    DesktopDownloadProgress(progress: progress)
                } else if state.busy {
                    ProgressView().accessibilityLabel("正在准备 \(target.name) 安装程序")
                }
                if target == .tool(.codex), state.installationUnverified, state.restoreDestination != nil {
                    Button("核对原配置…") { store.openConflict(.codex) }
                        .buttonStyle(.link)
                }
                if state.downloadProgress != nil {
                    DesktopInlineNotice(text: "返回列表后下载会继续，可点击「安装进度」查看。", symbol: "info.circle")
                } else if !state.installationDetail.isEmpty {
                    DesktopInlineNotice(text: state.installationDetail, symbol: state.busy || state.installPending || state.installed == true
                                        ? "info.circle" : "exclamationmark.triangle")
                }
            }
        } actions: {
            if state.installed == true {
                Button("完成", action: store.dismissSheet)
                    .buttonStyle(DesktopActionStyle(emphasis: .primary))
                    .keyboardShortcut(.defaultAction)
            } else {
                if state.awaitingExternalInstall {
                    Button("结束等待") { store.endInstallWait(target) }
                        .buttonStyle(DesktopActionStyle())
                    Button("重新下载安装") { store.install(target) }
                        .buttonStyle(DesktopActionStyle())
                }
                if state.busy {
                    Button("取消下载") { store.cancelInstall(target) }
                        .buttonStyle(DesktopActionStyle())
                }
                Button("返回列表", action: store.dismissSheet)
                    .buttonStyle(DesktopActionStyle())
                    .keyboardShortcut(.cancelAction)
                if state.awaitingExternalInstall || state.installationUnverified {
                    Button("重新检测") { store.detectInstallation(target) }
                        .buttonStyle(DesktopActionStyle(emphasis: .primary))
                        .keyboardShortcut(.defaultAction)
                } else if state.canInstall && !state.busy {
                    if target == .claudeApp || target == .workBuddy {
                        Button("重新检测") { store.detectInstallation(target) }
                            .buttonStyle(DesktopActionStyle())
                    }
                    Button("重新安装") { store.install(target) }
                        .buttonStyle(DesktopActionStyle(emphasis: .primary))
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    private func title(_ state: DesktopToolState) -> String {
        if state.installed == true { return "\(target.name) 已安装" }
        if state.installationUnverified { return "\(target.name) 安装待核验" }
        if state.downloadProgress != nil { return "正在下载 \(target.name)" }
        if state.busy { return "正在准备 \(target.name) 安装" }
        if state.installPending { return "等待 \(target.name) 安装完成" }
        return "安装 \(target.name)"
    }

    private func subtitle(_ state: DesktopToolState) -> String {
        if state.installed == true {
            return "可在连接中心或菜单栏选择打开方式。"
        }
        if state.installationUnverified { return "请检查本机安装后重新检测。" }
        if state.downloadProgress != nil { return "下载完成后将自动验证磁盘映像和应用签名。" }
        if state.awaitingExternalInstall {
            return "请在磁盘映像中将 \(target.name) 拖入「应用程序」。"
        }
        return "客户端会准备适用于这台 Mac 的磁盘映像。"
    }
}
