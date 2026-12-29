import Foundation
#if SWIFT_PACKAGE
import CredentialVault
#endif

struct RouteRestorePreview: Identifiable, Sendable {
    struct Change: Identifiable, Sendable {
        let field: String
        let current: String
        let restored: String
        let conflict: Bool
        var id: String { field }
    }

    let path: String
    let source: ToolSource
    let changes: [Change]
    let statusNote: String?
    let endsManagementOnly: Bool
    let origin: RouteRestoreOrigin
    let confirmation: String
    var hasConflicts: Bool { changes.contains(where: \.conflict) }
    var usesExactBaseline: Bool { origin == .baseline }
    var id: String { confirmation }
}

struct RouteRestoreOptions: Sendable {
    let preview: RouteRestorePreview?
    var earlier: RouteRestorePreview? = nil
    var canSelectBackup = false
    var message: String? = nil
}

enum RouteRestoreOrigin: Equatable, Sendable {
    case baseline, history, backupFile(URL), codexOfficialDefaults, codexPreviousRoute
}

struct RouteRestoreFile {
    let url: URL
    let file: RouteFileRead
    let document: RouteValue

    init(selected url: URL, currentPath: String, current: RouteFileRead) throws {
        let path = url.path
        guard url.isFileURL, url.baseURL == nil, path.hasPrefix("/"),
              url.host == nil || url.host == "" || url.host?.lowercased() == "localhost",
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil else {
            throw RouteProblem.unsafe
        }
        let directoryPath = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard name != ".", name != "..", !name.utf8.contains(0),
              let directory = try RouteDirectory.open(directoryPath) else { throw Self.unreadable }
        let file = try directory.read(name)
        let selectedPath = directory.path + "/" + name
        guard selectedPath != currentPath, file != current else {
            throw RouteProblem("请选择切换前另行保存的 Claude Code 设置文件。")
        }
        guard let bytes = file.version.bytes,
              bytes.first(where: { ![9, 10, 13, 32].contains($0) }) == 123 else { throw Self.unreadable }
        let document = try RouteValue.parse(bytes, for: .claude)
        // Validate route fields using the same shape rules as the local settings.
        _ = try RoutePolicy(tool: .claude).source(document)
        if RoutePolicy.isBeeClaudeEndpoint(document) {
            throw RouteProblem("此备份仍指向蜂桥。请选择接入蜂桥前保存的 Claude Code 设置文件。")
        }
        self.url = url
        self.file = file
        self.document = document
    }

    private static let unreadable = RouteProblem("无法读取所选备份。请选择有效的 Claude Code 设置 JSON 文件。")
}

struct RouteRestoration {
    let unmergedSource: ToolSource
    let kind: RouteTransaction.Kind
    let fields: [RouteField]
    let removedParents: [[String]]
    let file: RouteFileVersion
    let preview: RouteRestorePreview

    init(policy: RoutePolicy, path: String, current: RouteFileRead, document: RouteValue,
         active: RouteTransaction?, baseline: RouteTransaction?, original: RouteValue, origin: RouteRestoreOrigin,
         stateStamp: String, project: String?, evidence: [String], previousCodexSwitch: RouteTransaction? = nil,
         modelOrigin: RouteTransaction? = nil) throws {
        guard let currentMode = current.version.mode else {
            throw RouteProblem("当前配置文件已不存在，无法安全合并恢复。")
        }
        let exact = origin == .baseline
        if exact, policy.tool == .codex, policy.provider == .desktop, let active {
            try Self.verifyDesktopProviderForRestore(policy: policy, active: active, document: document)
        }
        switch origin {
        case .codexOfficialDefaults:
            self.kind = .codexOfficialDefaults
            self.fields = try policy.codexFieldsForOfficialDefaults(document)
        case .codexPreviousRoute:
            guard let previousCodexSwitch else { throw RouteProblem.damaged }
            self.kind = .codexPreviousRoute
            self.fields = try previousCodexSwitch.fields.map { field in
                RouteField(path: field.path, before: try document.value(at: field.path), after: field.before)
            }
        default:
            self.kind = exact ? .restore : .recover
            let paths = policy.tool == .codex && modelOrigin == nil ? policy.codexFollowPaths : policy.restorePaths
            let base = try paths.map { field in
                if field == RoutePolicy.codexModel, let modelOrigin {
                    return RouteField(path: field, before: try document.value(at: field), after: modelOrigin.fields.first?.before)
                }
                return RouteField(path: field, before: try document.value(at: field), after: try original.value(at: field))
            }
            // Remove only defaults we added. Keep subsequent edits to user preferences.
            let options = [policy.previousCatalog.path] + policy.codexProviderOptions.map(\.path)
            let additions = try (active?.fields ?? []).compactMap { field -> RouteField? in
                guard policy.tool == .codex, field.after != nil else { return nil }
                let preference = RoutePolicy.isCodexPreference(field.path)
                guard preference || options.contains(field.path) else { return nil }
                let value = try document.value(at: field.path)
                if preference && value != field.after { return nil }
                return RouteField(path: field.path, before: value, after: nil)
            }
            self.fields = base + additions
        }
        var merged = document
        for field in fields { try merged.set(field.after, at: field.path[...]) }
        var removedParents = [[String]]()
        if exact {
            for parent in policy.parentPaths.reversed() {
                guard fields.contains(where: { $0.path.starts(with: parent) }) else { continue }
                if try original.value(at: parent) == nil, try merged.value(at: parent) == .object([:]) {
                    try merged.set(nil, at: parent[...])
                    removedParents.append(parent)
                }
            }
        }
        self.removedParents = removedParents
        if exact, policy.tool == .codex {
            if try merged.value(at: ["model_provider"]) == .string(policy.provider.rawValue) {
                throw RouteProblem("原有 Codex 路由与受管 provider 冲突，无法安全恢复。")
            }
            if policy.provider == .desktop {
                if try merged.value(at: ["model_provider"]) == .string(CodexProvider.standard.rawValue) {
                    try policy.validateLegacyBeeBridgeProvider(merged)
                }
                let model = fields.first { $0.path == RoutePolicy.codexModel }
                try policy.validateDesktopProviderProfiles(document, changingModel: model?.before != model?.after)
            }
        }
        let source = try policy.restoredSource(merged)
        self.unmergedSource = try policy.restoredSource(original)
        if policy.tool == .codex && source == .unknown {
            throw RouteProblem("恢复后的路由不明确，请先解决外部配置冲突。")
        }
        if origin == .codexOfficialDefaults && source != .official {
            throw RouteProblem("无法确认切换后的官方路由。请先核对当前配置。")
        }
        if origin == .codexPreviousRoute && source != .bee {
            throw RouteProblem("原有蜂桥路由已无法使用。请核对当前配置中的 provider 或重新接入。")
        }

        if merged == document && (!exact || baseline?.before.bytes != nil && baseline?.before.mode == currentMode) {
            self.file = current.version
        } else if exact, let active, let baseline {
            let exactBytes = merged == original && (policy.tool == .claude && baseline.before.bytes == nil || Self.canRestoreBaselineBytes(
                policy: policy, current: current.version, document: document, original: original,
                active: active, baseline: baseline, fields: fields))
            if exactBytes {
                self.file = baseline.before
            } else {
                let mode = currentMode == active.after.mode ? baseline.before.mode ?? currentMode : currentMode
                let bytes: Data
                if policy.tool == .codex, let currentBytes = current.version.bytes {
                    bytes = try RouteValue.editManagedCodexRoute(currentBytes, fields: fields, removing: removedParents, expecting: merged, provider: policy.provider)
                } else {
                    bytes = try merged.encode(for: policy.tool)
                }
                self.file = .init(bytes, mode: mode)
            }
        } else if let previousCodexSwitch, current.version == previousCodexSwitch.after {
            self.file = previousCodexSwitch.before
        } else if kind == .codexOfficialDefaults || kind == .codexPreviousRoute {
            guard let bytes = current.version.bytes else { throw RouteProblem.damaged }
            self.file = .init(try RouteValue.editCodexRoute(bytes, fields: fields, expecting: merged), mode: currentMode)
        } else {
            self.file = .init(try merged.encode(for: policy.tool), mode: currentMode)
        }

        let secrets = (fields + (active?.fields ?? [])).filter { Self.isSensitive($0.path) }
            .flatMap { [$0.before?.string, $0.after?.string].compactMap { $0 } }
        // Legacy transactions authenticated the full file even for fields outside their projection.
        let applied = try active.map { try RouteValue.parse($0.after.bytes ?? Data(), for: policy.tool) }
        let changes = try fields.compactMap { field -> RouteRestorePreview.Change? in
            let conflict: Bool
            if let previousCodexSwitch { conflict = previousCodexSwitch.fields.first { $0.path == field.path }?.after != field.before }
            else { conflict = try applied.map { try $0.value(at: field.path) != field.before } ?? false }
            guard conflict || field.before != field.after else { return nil }
            return .init(field: field.path.joined(separator: "."),
                         current: Self.display(field.before, at: field.path, tool: policy.tool, trustedModel: exact, secrets: secrets),
                         restored: Self.display(field.after, at: field.path, tool: policy.tool, trustedModel: exact, secrets: secrets), conflict: conflict)
        }
        // Bind the selection, the effective local context, and the exact result of the merge.
        var fingerprints = [path, project ?? "", current.stamp, stateStamp, file.digest,
                            file.mode.map(String.init) ?? "absent"]
        fingerprints += evidence
        let confirmation = routeDigest(Data(fingerprints.joined(separator: "\0").utf8))
        let endsManagementOnly = active != nil && file == current.version
        var statusNotes: [String] = []
        if file.bytes == nil { statusNotes.append("接入前没有此配置文件。恢复后会移除此文件。") }
        else if file.mode != current.version.mode { statusNotes.append("恢复会写回原文件的权限。") }
        else if endsManagementOnly { statusNotes.append("文件内容和权限已匹配。确认后会结束本次蜂桥配置管理。") }
        else if origin == .codexOfficialDefaults {
            statusNotes.append("缺少接入前快照。确认后将保存当前蜂桥路由供切回。若 Codex 提示登录，请使用你自己的 ChatGPT 账号。")
        }
        if source == .bee {
            statusNotes.append("恢复后仍使用原有蜂桥路由及原凭据。该凭据的计费钱包归属待核验。")
        }
        let statusNote = statusNotes.isEmpty ? nil : statusNotes.joined(separator: "\n")
        self.preview = .init(path: path, source: source, changes: changes, statusNote: statusNote,
                             endsManagementOnly: endsManagementOnly, origin: origin, confirmation: confirmation)
    }

    private static func verifyDesktopProviderForRestore(policy: RoutePolicy, active: RouteTransaction, document: RouteValue) throws {
        let conflict = RouteProblem("受管 beebridge_desktop 路由已被修改。请先核对配置中的路由字段。")
        for field in active.fields where field.path != RoutePolicy.codexModel || active.next.codexModelOrigin != nil {
            if RoutePolicy.isCodexPreference(field.path) { continue }
            if field.path == policy.previousCatalog.path && field.after == nil { continue }
            guard try document.value(at: field.path) == field.after else { throw conflict }
        }
        if let provider = try document.value(at: policy.provider.path)?.object,
           policy.unsafeCodexAuth(provider, active: active) {
            throw conflict
        }
    }

    private static func canRestoreBaselineBytes(policy: RoutePolicy, current: RouteFileVersion, document: RouteValue,
                                                 original: RouteValue, active: RouteTransaction, baseline: RouteTransaction,
                                                 fields: [RouteField]) -> Bool {
        guard current == active.after else { return false }
        if policy.tool == .claude || active.next.codexModel == nil || active.id == baseline.id { return true }
        let bytes = baseline.before.bytes ?? Data()
        // A later apply can have captured edits to fields BeeBridge did not own, including Codex's model.
        // Only return the exact baseline when replaying the current owned fields accounts for all bytes.
        let replay = try? fields.map { field in
            RouteField(path: field.path, before: try original.value(at: field.path), after: field.before)
        }
        guard let replay else { return false }
        return (try? RouteValue.editManagedCodexRoute(bytes, fields: replay, expecting: document, provider: policy.provider)) == current.bytes
    }

    private static func isSensitive(_ path: [String]) -> Bool {
        guard let key = path.last else { return true }
        return path == RoutePolicy.claudeCustomHeaders || ["apiKeyHelper", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "command", "args"].contains(key)
    }

    private static func display(_ value: RouteValue?, at path: [String], tool: ClientTool, trustedModel: Bool,
                                secrets: [String]) -> String {
        guard let value else { return "缺省" }
        if tool == .claude {
            if isSensitive(path) { return "已设置（隐藏）" }
            guard let text = value.string else { return "已设置（值隐藏）" }
            // A URL can carry credentials in its user info, path or query. Show only its host.
            let isEndpoint = path.last == "ANTHROPIC_BASE_URL"
            let label = isEndpoint ? URLComponents(string: text)?.host : text
            guard let label, !label.isEmpty, label.utf8.count <= 200, !label.lowercased().contains("sk-"),
                  !secrets.contains(where: { !$0.isEmpty && (label.contains($0) || $0.contains(label)) }) else { return "已设置（值隐藏）" }
            if isEndpoint { return label }
            if let name = path.last, RoutePolicy.claudeCloud.contains(name) {
                return ["0", "1", "false", "true"].contains(label.lowercased()) ? label : "已设置（值隐藏）"
            }
            let modelCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
            if trustedModel && label.unicodeScalars.allSatisfy(modelCharacters.contains) { return label }
            return "已设置（值隐藏）"
        }
        if isSensitive(path) { return "已设置（隐藏）" }
        if case .number(let number) = value { return number }
        guard let text = value.string, !text.isEmpty, text.utf8.count <= 200,
              !text.lowercased().contains("sk-"), !secrets.contains(where: { !$0.isEmpty && text.contains($0) }) else { return "已设置" }
        if let key = path.last, ["base_url", "openai_base_url", "chatgpt_base_url"].contains(key) {
            return URLComponents(string: text)?.host ?? "已设置"
        }
        return RoutePolicy.validModel(text) || text == "BeeBridge" ? text : "已设置"
    }
}
