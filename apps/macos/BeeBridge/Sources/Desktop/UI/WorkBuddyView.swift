import AppKit
import SwiftUI

struct WorkBuddyMark: View {
    let size: CGFloat
    var body: some View {
        Group {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.tencent.workbuddy.mac") {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().scaledToFit()
            } else {
                Text("W").font(.system(size: size * 0.55, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(Color(desktopHex: 0x1968E5), in: RoundedRectangle(cornerRadius: size * 0.24))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

extension WorkBuddyStatus {
    var configurationLabel: String {
        guard canEdit else { return "配置待核对" }
        return managed.isEmpty ? "官方默认" : "已配置 \(managed.count) 个蜂桥模型"
    }
}

@MainActor
struct WorkBuddyRow: View {
    @ObservedObject var store: DesktopStore
    var compact = false
    var showConnectionCenter: (() -> Void)?
    private var action: DesktopPrimaryAction { store.workBuddyAction }
    private var status: WorkBuddyStatus { store.workBuddyStatus }
    private var installed: Bool { store.workBuddyApp.installed == true }
    private var configurationHelp: String {
        if let issue = status.issue { return issue }
        if !status.managed.isEmpty { return status.managed.joined(separator: "、") }
        return store.workBuddyCanWrite ? "可在「管理配置」中接入蜂桥。" : "请在 WorkBuddy 中手动配置模型。"
    }

    var body: some View {
        HStack(spacing: compact ? 8 : 12) {
            WorkBuddyMark(size: compact ? 30 : 43)
            VStack(alignment: .leading, spacing: 3) {
                Text("WorkBuddy").font(compact ? .headline : .title3.weight(.semibold))
                    .foregroundStyle(DesktopPalette.ink)
                if installed {
                    Text(status.configurationLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(!status.managed.isEmpty ? DesktopPalette.sourceBeeInk : DesktopPalette.ink)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(!status.managed.isEmpty ? DesktopPalette.goldSoft : DesktopPalette.mutedSurface, in: Capsule())
                        .help(configurationHelp)
                } else {
                    Text(action == .install ? "未安装" : store.workBuddyApp.installationDetail)
                        .font(.caption).lineLimit(2).foregroundStyle(DesktopPalette.mutedInk)
                }
            }
            Spacer(minLength: 4)
            if compact {
                VStack(alignment: .trailing, spacing: 3) { primary; menu }
            } else {
                menu
                primary
            }
        }
        .padding(.vertical, compact ? 8 : 14)
    }

    private var primary: some View {
        Button {
            if action == .openApp { store.openWorkBuddy() }
            else if store.sheet == nil {
                store.showInstall(.workBuddy)
                showConnectionCenter?()
            }
        } label: {
            Label(action == .openApp ? "打开 WorkBuddy" : action.title, systemImage: action.symbol).fixedSize()
        }
        .buttonStyle(DesktopActionStyle(emphasis: action.emphasis))
        .controlSize(compact ? .small : .regular)
        .disabled(!action.isEnabled)
        .accessibilityIdentifier("workbuddy.desktop.primary")
    }

    @ViewBuilder private var menu: some View {
        if installed || !status.managed.isEmpty {
            Menu("管理配置…") {
                if installed {
                    Button(status.managed.isEmpty ? "接入蜂桥…" : "更换 API Key 或模型…") {
                        store.configureWorkBuddy()
                        showConnectionCenter?()
                    }
                }
                if !status.managed.isEmpty {
                    Button("恢复配置…") { store.sheet = .workBuddyRestore; showConnectionCenter?() }
                }
                Button("查看配置步骤") { store.sheet = .workBuddyGuide; showConnectionCenter?() }
            }
            .menuStyle(.borderlessButton).menuIndicator(.visible)
            .font(compact ? .caption : .callout).fixedSize()
            .disabled(store.workBuddyBusy || store.workBuddyApp.busy || store.sheet != nil)
            .accessibilityLabel("管理 WorkBuddy 配置")
        }
    }
}

struct WorkBuddySelection: Equatable {
    var models = Set<String>()
    var tools = Set<String>()

    static func all(_ models: [String], excluding unmanaged: Set<String>) -> Self {
        let available = Set(models).subtracting(unmanaged)
        return Self(models: available, tools: available)
    }
}

@MainActor
struct WorkBuddySheet: View {
    @ObservedObject var store: DesktopStore
    let sheet: DesktopSheet
    @State private var choice = WorkBuddySelection()
    @State private var query = ""
    @State private var personal = false
    @State private var confirmRemoval = false
    @State private var preview: WorkBuddyStatus?
    private var restoring: Bool { sheet == .workBuddyRestore }
    private var setup: Bool { sheet == .workBuddy }
    private var status: WorkBuddyStatus { preview ?? store.workBuddyStatus }
    private var busy: Bool { store.busyBinding || store.workBuddyBusy }
    private var canWrite: Bool { setup && store.workBuddyCanWrite && status.canEdit }
    private var all: WorkBuddySelection { .all(store.models, excluding: status.unmanaged) }
    private var removed: [String] { status.managed.filter { !choice.models.contains($0) } }
    private var filtered: [String] {
        query.isEmpty ? store.models : store.models.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        DesktopModal(title: restoring ? "恢复 WorkBuddy 配置" : setup ? "配置 WorkBuddy 模型" : "WorkBuddy 配置步骤",
                     subtitle: restoring ? "保留其他模型和应用设置。请检查引用这些模型的会话和定时任务。" :
                        "请先登录 WorkBuddy。选择蜂桥模型的对话使用个人 API Key，按个人钱包计费。WorkBuddy 账号保持不变。",
                     contentHeight: setup ? 406 : 284) {
            WorkBuddyMark(size: 43)
        } content: {
            VStack(alignment: .leading, spacing: 10) {
                if restoring {
                    Text("将从 ~/.workbuddy/models.json 移除 \(status.managed.count) 个蜂桥模型。")
                    Text(status.managed.joined(separator: "、")).textSelection(.enabled)
                } else {
                    if setup { selection }
                    Text(WorkBuddyModelLibrary.endpoint)
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    if canWrite {
                        if !busy && !store.models.isEmpty && !removed.isEmpty {
                            Text("应用后将移除 \(removed.count) 个未选中的蜂桥模型。")
                                .foregroundStyle(.orange).help(removed.joined(separator: "、"))
                        }
                        Toggle("个人版，允许写入 ~/.workbuddy/models.json", isOn: $personal)
                            .disabled(busy)
                        Text("选中模型共用上方 Key，文件会明文保存 Key。按蜂桥用量计费。「全选」会同时勾选工具调用，不支持的模型请单独取消勾选。")
                            .font(.caption).foregroundStyle(DesktopPalette.mutedInk)
                    } else {
                        if setup { Text(status.issue ?? "此版本请使用手动配置。") }
                        Text("在 WorkBuddy「设置 → 模型 → 添加模型」选择「自定义」，填写上方地址、模型 ID 和 API Key。每个模型添加一次，保存后测试连接。")
                        Text("Key 会保存在本机，使用模型按蜂桥用量计费。手动添加的模型请在 WorkBuddy 中删除。组织限制时请联系管理员。")
                    }
                }
                if let message = store.bindingMessage { DesktopInlineNotice(text: message) }
            }
            .font(.callout)
        } actions: {
            Button("关闭", action: store.dismissSheet).buttonStyle(DesktopActionStyle()).disabled(store.workBuddyBusy)
            if setup {
                Button("复制 Key", action: store.copyWorkBuddyKey)
                    .buttonStyle(DesktopActionStyle()).disabled(busy || store.models.isEmpty)
                if canWrite {
                    Button("应用到 WorkBuddy") {
                        if removed.isEmpty { apply() } else { confirmRemoval = true }
                    }
                    .buttonStyle(DesktopActionStyle(emphasis: .primary))
                    .disabled(busy || !personal || choice.models.isEmpty || !choice.models.isSubset(of: all.models))
                }
            } else if restoring {
                Button("确认移除") { store.changeWorkBuddy(expecting: status) }
                    .buttonStyle(DesktopActionStyle(emphasis: .primary)).disabled(busy || status.managed.isEmpty)
            } else if store.workBuddyApp.installed == true {
                Button("打开 WorkBuddy") { store.dismissSheet(); store.openWorkBuddy() }
                    .buttonStyle(DesktopActionStyle(emphasis: .primary))
            }
        }
        .onAppear { preview = store.workBuddyStatus }
        .onChange(of: store.models, initial: true) {
            let models = Set(status.managed).intersection(all.models)
            choice = WorkBuddySelection(models: models, tools: status.tools.intersection(models))
            query = ""
            personal = false
        }
        .alert("将移除 \(removed.count) 个蜂桥模型", isPresented: $confirmRemoval) {
            Button("取消", role: .cancel) {}
            Button("确认应用", role: .destructive, action: apply)
        } message: {
            Text(removed.prefix(8).joined(separator: "、") + (removed.count > 8 ? " 等" : "") +
                 "\n本次仅保留所选的 \(choice.models.count) 个蜂桥模型。手动添加的模型不受影响。")
        }
        .interactiveDismissDisabled(store.workBuddyBusy)
    }

    private func apply() {
        store.changeWorkBuddy(expecting: status, selection: choice.models, tools: choice.tools.intersection(choice.models))
    }

    @ViewBuilder private var selection: some View {
        Picker("模型 API Key", selection: Binding(get: { store.selectedKeyID }, set: { if let id = $0 { store.selectKey(id) } })) {
            Text("请选择 API Key").tag(nil as Int64?)
            ForEach(store.keys.filter(\.usable)) { key in Text("\(key.name)  \(key.masked)").tag(Optional(key.id)) }
        }
        .disabled(busy)
        if store.busyBinding { ProgressView("正在核对可用模型…").controlSize(.small) }
        else if store.models.isEmpty {
            Button("重新读取") { store.configureWorkBuddy() }
        } else {
            HStack(spacing: 10) {
                TextField("搜索模型 ID", text: $query).textFieldStyle(.roundedBorder)
                if canWrite {
                    let available = all
                    Text("已选 \(choice.models.count) / \(available.models.count)").monospacedDigit().fixedSize()
                    Button("全选") { choice = available; query = "" }
                        .disabled(choice == available).help("选中当前 Key 的全部可用对话模型，并勾选工具调用")
                    Button("清空") { choice = WorkBuddySelection() }.disabled(choice == WorkBuddySelection())
                }
            }
            .disabled(busy)
            modelList
        }
    }

    private var modelList: some View {
        let visible = filtered
        let blocked = status.unmanaged
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if visible.isEmpty { Text("没有匹配的模型").foregroundStyle(.secondary).padding(10) }
                ForEach(visible, id: \.self) { id in
                    HStack {
                        if canWrite {
                            Toggle(isOn: membership(id, in: $choice.models)) {
                                Text(id).lineLimit(1).truncationMode(.middle).help(id)
                            }
                            .disabled(blocked.contains(id))
                            Spacer(minLength: 5)
                            if blocked.contains(id) {
                                Text("已有同名模型").font(.caption).foregroundStyle(.secondary)
                            } else {
                                Toggle("工具调用", isOn: membership(id, in: $choice.tools))
                                    .disabled(!choice.models.contains(id)).font(.caption)
                            }
                        } else {
                            Text(id).textSelection(.enabled)
                        }
                    }
                    .padding(.horizontal, 10).frame(minHeight: 30)
                    Divider()
                }
            }
        }
        .frame(height: 156)
        .background(DesktopPalette.mutedSurface, in: RoundedRectangle(cornerRadius: 8))
        .disabled(busy)
    }

    private func membership(_ id: String, in ids: Binding<Set<String>>) -> Binding<Bool> {
        Binding(get: { ids.wrappedValue.contains(id) }, set: { enabled in
            if enabled { ids.wrappedValue.insert(id) } else { ids.wrappedValue.remove(id) }
        })
    }
}
