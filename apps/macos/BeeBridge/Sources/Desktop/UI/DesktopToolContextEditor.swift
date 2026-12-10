import SwiftUI
import UniformTypeIdentifiers
#if SWIFT_PACKAGE
import CredentialVault
#endif

@MainActor
struct DesktopToolContextEditor: View {
    let tool: ClientTool
    private let save: (DesktopToolContext) async -> String?
    private let close: () -> Void
    private let automaticConfigDirectory: String
    let automaticConfigLabel: String
    @State private var draft: DesktopToolContext
    @State private var saving = false
    @State private var error: String?

    init(tool: ClientTool, context: DesktopToolContext,
         home: String = NSHomeDirectory(), environment: [String: String] = ProcessInfo.processInfo.environment,
         save: @escaping (DesktopToolContext) async -> String?, close: @escaping () -> Void) {
        self.tool = tool
        self.save = save
        self.close = close
        let policy = RoutePolicy(tool: tool)
        let directory = policy.automaticConfigDirectory(home: home, environment: environment)
        automaticConfigDirectory = (try? RouteDirectory.scopedPath(directory)) ?? directory
        automaticConfigLabel = tool == .codex && environment[policy.rootVariable, default: ""].isEmpty
            ? "自动 · ~/.codex" : "自动 · \(automaticConfigDirectory)"
        _draft = State(initialValue: context.forEditing(tool))
    }

    var contextToSave: DesktopToolContext { draft.forEditing(tool) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                DesktopMark(tool: tool, size: 37)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(tool.configurationName) 配置位置")
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("此 Mac 的本地设置").font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(instructions)
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                DesktopContextFolderField(title: "用户配置目录", automatic: automaticConfigLabel,
                                          path: $draft.configDirectory, automaticDirectory: automaticConfigDirectory)
                DesktopContextFolderField(title: "项目目录", automatic: "自动 · 未指定项目",
                                          path: $draft.projectDirectory)
                if tool == .codex {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Codex Profile").font(.callout.weight(.semibold))
                        TextField("自动 · 未指定 Profile", text: $draft.profile)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Codex Profile 名称，可留空")
                    }
                }
            }
            .disabled(saving)
            if let error { DesktopInlineNotice(text: error) }
            HStack(spacing: 9) {
                if saving { ProgressView().controlSize(.small).accessibilityLabel("正在保存配置位置") }
                Spacer(minLength: 0)
                Button("取消", action: close)
                    .buttonStyle(DesktopActionStyle())
                    .keyboardShortcut(.cancelAction)
                Button("保存", action: saveChanges)
                    .buttonStyle(DesktopActionStyle(emphasis: .primary))
                    .keyboardShortcut(.defaultAction)
            }
            .disabled(saving)
        }
        .padding(22)
        .frame(width: 456, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(DesktopPalette.surface)
        .interactiveDismissDisabled(saving)
    }

    private var instructions: String {
        switch tool {
        case .codex:
            return "自动沿用蜂桥启动环境中的 CODEX_HOME，未设置时使用 ~/.codex。也可指定配置目录、项目目录或 Profile。"
        case .claude:
            return "自动继承蜂桥启动环境中的 CLAUDE_CONFIG_DIR，未设置时使用 ~/.claude。也可手动选择配置目录或项目目录。"
        }
    }

    private func saveChanges() {
        guard !saving else { return }
        error = nil
        saving = true
        let context = contextToSave
        Task { @MainActor in
            let message = await save(context)
            saving = false
            if let message { error = message }
            else { close() }
        }
    }
}

private struct DesktopContextFolderField: View {
    let title: String
    let automatic: String
    @Binding var path: String
    var automaticDirectory: String? = nil
    @State private var picking = false
    @State private var pickerFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout.weight(.semibold))
            HStack(spacing: 8) {
                Text(verbatim: path.isEmpty ? automatic : path)
                    .font(path.isEmpty ? .callout : .system(.callout, design: .monospaced))
                    .foregroundStyle(path.isEmpty ? Color.secondary : Color.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(path.isEmpty ? automatic : path)
                if !path.isEmpty {
                    Button {
                        path = ""
                        pickerFailed = false
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(title)恢复自动")
                    .help("恢复自动")
                }
                Button("选择文件夹…") {
                    pickerFailed = false
                    picking = true
                }
                .accessibilityLabel("选择\(title)")
            }
            .padding(7)
            .background(DesktopPalette.mutedSurface, in: RoundedRectangle(cornerRadius: 7))
            if pickerFailed {
                Text("未能读取所选文件夹，请重新选择。")
                    .font(.caption).foregroundStyle(DesktopPalette.accentInk)
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], allowsMultipleSelection: false) { selection in
            switch selection {
            case .success(let urls):
                guard let url = urls.first, url.isFileURL else { pickerFailed = true; return }
                path = url.path
            case .failure:
                pickerFailed = true
            }
        } onCancellation: {}
        .fileDialogDefaultDirectory(pickerDirectory)
        .fileDialogBrowserOptions([.includeHiddenFiles])
        .fileDialogMessage("选择\(title)")
        .fileDialogConfirmationLabel("选择")
    }

    private var pickerDirectory: URL? {
        guard let directory = path.isEmpty ? automaticDirectory : path, directory.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: directory, isDirectory: true)
    }
}

extension DesktopToolContext {
    func forEditing(_ tool: ClientTool) -> Self {
        var result = self
        if tool == .claude { result.profile = "" }
        return result
    }

    var isCustomized: Bool {
        !configDirectory.isEmpty || !projectDirectory.isEmpty || !profile.isEmpty
    }
}
