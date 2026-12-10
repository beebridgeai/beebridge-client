import Darwin
import Foundation
#if SWIFT_PACKAGE
import CredentialVault
#endif

struct RouteSnapshot: Sendable {
    let source: ToolSource
    let path: String
    let detail: String
    let canRestore: Bool
    let canReactivate: Bool
    let restoreDestination: ToolSource?
    let configurationFingerprint: String?

    init(source: ToolSource, path: String, detail: String, canRestore: Bool, canReactivate: Bool = false,
         restoreDestination: ToolSource? = nil, configurationFingerprint: String? = nil) {
        self.source = source
        self.path = path
        self.detail = detail
        self.canRestore = canRestore
        self.canReactivate = canReactivate
        self.restoreDestination = restoreDestination
        self.configurationFingerprint = configurationFingerprint
    }
}

enum RouteCheckpoint: String, CaseIterable, Sendable {
    case backup, prepared, credential, staged, replaced, verified
}

actor DesktopRouteService {
    private let home: String
    private let storage: String
    private let environment: [String: String]
    private let projectDirectory: String?
    private struct Choice {
        let configDirectory: String?
        let projectDirectory: String?
        let profile: String?
    }
    private var choices = [ClientTool: Choice]()
    private let systemPolicies: Bool
    private let secrets: RouteSecrets
    private let helper: @Sendable () throws -> URL
    private let checkpoint: @Sendable (RouteCheckpoint) throws -> Void

    init() {
        let home = NSHomeDirectory()
        let storage = home + "/Library/Application Support/BeeBridge"
        self.init(home: home, storage: storage, environment: ProcessInfo.processInfo.environment,
                  systemPolicies: true,
                  secrets: .file(FileCredentialVault(home: home)), helper: {
                      try CredentialHelper().install(at: CredentialHelper.location(in: storage))
                  })
    }

    init(home: String, storage: String, environment: [String: String] = [:], projectDirectory: String? = nil,
         systemPolicies: Bool = false, secrets: RouteSecrets, helper: @escaping @Sendable () throws -> URL,
         checkpoint: @escaping @Sendable (RouteCheckpoint) throws -> Void = { _ in }) {
        self.home = home
        self.storage = storage
        self.environment = environment
        self.projectDirectory = projectDirectory
        self.systemPolicies = systemPolicies
        self.secrets = secrets
        self.helper = helper
        self.checkpoint = checkpoint
    }

    /// Core persists the choices. The application process only knows its own launch environment.
    func setContext(_ tool: ClientTool, configDirectory: URL?, projectDirectory: URL?, profile: String?) throws {
        func directory(_ url: URL, mustExist: Bool) throws -> String {
            guard url.isFileURL, url.baseURL == nil, url.path.hasPrefix("/"),
                  url.host == nil || url.host == "" || url.host?.lowercased() == "localhost",
                  url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil else {
                throw RouteProblem.unsafe
            }
            if mustExist {
                guard let directory = try RouteDirectory.open(url.path) else {
                    throw RouteProblem("请选择已存在的项目目录。")
                }
                return directory.path
            }
            return try RouteDirectory.scopedPath(url.path)
        }
        let name = profile.flatMap { $0.isEmpty ? nil : $0 }
        if let name {
            guard tool == .codex, name.utf8.count <= 256,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw RouteProblem("请选择有效的 Codex profile 名称。")
            }
        }
        // Commit all choices together after validating every input, leaving the previous context on failure.
        choices[tool] = try Choice(configDirectory: configDirectory.map { try directory($0, mustExist: false) },
                                   projectDirectory: projectDirectory.map { try directory($0, mustExist: true) }, profile: name)
    }

    func inspect(_ tool: ClientTool, accountID: Int64? = nil) throws -> RouteSnapshot {
        let policy = RoutePolicy(tool: tool)
        let root: String
        do {
            root = try configRoot(for: policy)
        } catch let error as RouteProblem {
            let intended = intendedRoot(for: policy)
            let path = (try? RouteDirectory.cleanPath(intended)).map { $0 + "/" + policy.fileName } ?? ""
            return .init(source: .conflict, path: path, detail: error.message, canRestore: false)
        }
        let path = root + "/" + policy.fileName
        do {
            return try snapshot(context(policy: policy, root: root), didWrite: false, accountID: accountID)
        } catch let error as RouteProblem {
            return .init(source: .conflict, path: path, detail: error.message, canRestore: false)
        } catch let error as FileCredentialVault.VaultError {
            return .init(source: tool == .claude ? .conflict : .unknown, path: path,
                         detail: error.localizedDescription, canRestore: false)
        } catch {
            throw RouteProblem.io
        }
    }

    func apply(_ tool: ClientTool, model: String?, key: String, accountID: Int64? = nil) throws -> RouteSnapshot {
        guard RoutePolicy.validSelectionModel(model, for: tool), FileCredentialVault.validKey(key), (accountID ?? 1) > 0 else {
            throw RouteProblem("模型或 API Key 格式无效。")
        }
        return try withMutation(tool) { context in try self.apply(context, model: model, key: key, accountID: accountID, reusing: nil) }
    }

    /// Authenticated ownership in the current CLI config scope, independent of installation and login.
    func hasManagedClaudeCLI() throws -> Bool {
        let policy = RoutePolicy(tool: .claude)
        let root = try configRoot(for: policy)
        guard let journal = try existingJournal(policy, path: root + "/" + policy.fileName) else { return false }
        let (state, _) = try journal.state()
        if state.pending != nil { return try context(policy: policy, root: root, journal: journal).active != nil }
        let (active, _) = try activeAndBaseline(state.pointers, in: journal)
        return active != nil
    }

    func reactivate(_ tool: ClientTool, accountID: Int64? = nil) throws -> RouteSnapshot {
        try withMutation(tool) { context in
            guard let id = context.state.pointers.selections[accountScope(accountID)], let saved = try self.savedSelection(id, for: tool),
                  saved.accountID == accountID else {
                throw RouteProblem("本机没有可用的已选模型和 Key。请重新选择。")
            }
            return try self.apply(context, model: saved.model, key: saved.key, accountID: accountID, reusing: id)
        }
    }

    func previewRestore(_ tool: ClientTool) throws -> RouteRestorePreview {
        let context = try context(policy: RoutePolicy(tool: tool))
        if tool == .codex { try checkWritable(context) }
        return try restoration(context, origin: restoreOrigin(context)).preview
    }

    func restoreOptions(_ tool: ClientTool) throws -> RouteRestoreOptions {
        let context = try context(policy: RoutePolicy(tool: tool))
        try checkWritable(context)
        if tool == .codex {
            return .init(preview: try restoration(context, origin: restoreOrigin(context)).preview)
        }
        let baseline = try context.baseline.map { _ in try restoration(context) }
        let canSelectBackup = try permitsBackup(context)
        var options = RouteRestoreOptions(preview: baseline?.preview, canSelectBackup: canSelectBackup)
        if canSelectBackup {
            do {
                if let preview = try earlierClaudeRestoration(context)?.preview {
                    options.earlier = preview
                }
            } catch {
                options.message = "较早的蜂桥记录无法验证。"
            }
        }
        if options.preview == nil && options.message == nil {
            options.message = options.earlier == nil ? RouteProblem.noRestore.message : "缺少本次接入前的快照，可选择较早的已验证记录。"
        }
        return options
    }

    func previewClaudeBackup(_ url: URL) throws -> RouteRestorePreview {
        // Retain access during the read. With the desktop app's current entitlements, a local
        // file can also be readable without a security-scoped URL.
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let context = try context(policy: RoutePolicy(tool: .claude))
        try checkWritable(context)
        return try restoration(context, origin: .backupFile(url)).preview
    }

    func restore(_ tool: ClientTool, accountID: Int64? = nil) throws -> RouteSnapshot {
        try restore(tool, expecting: nil, preview: nil, accountID: accountID)
    }

    func restore(_ tool: ClientTool, expecting source: ToolSource, accountID: Int64? = nil) throws -> RouteSnapshot {
        try restore(tool, expecting: source, preview: nil, accountID: accountID)
    }

    func restore(_ tool: ClientTool, confirming preview: RouteRestorePreview, accountID: Int64? = nil) throws -> RouteSnapshot {
        try restore(tool, expecting: preview.source, preview: preview, accountID: accountID)
    }

    private struct Context {
        let policy: RoutePolicy
        let root: String
        let path: String
        let config: RouteDirectory?
        let file: RouteFileRead
        let document: RouteValue
        let journal: RouteJournal?
        let state: RouteJournalState
        let stateFile: RouteFileRead
        // Confirm against the head seen by the preview, even if this write reconciled a pending transaction.
        let confirmationStateStamp: String
        let active: RouteTransaction?
        let baseline: RouteTransaction?
        let modelOrigin: RouteTransaction?
        let restored: RouteTransaction?
    }

    private func intendedRoot(for policy: RoutePolicy) -> String {
        choices[policy.tool]?.configDirectory ?? policy.automaticConfigDirectory(home: home, environment: environment)
    }

    private func configRoot(for policy: RoutePolicy) throws -> String {
        try RouteDirectory.scopedPath(intendedRoot(for: policy))
    }

    private func project(for tool: ClientTool) -> String? { choices[tool]?.projectDirectory ?? projectDirectory }

    private func validateOverrides(_ policy: RoutePolicy, root: String) throws {
        if policy.tool == .codex, choices[.codex]?.profile != nil || !(environment["CODEX_PROFILE"] ?? "").isEmpty {
            throw RouteProblem("当前上下文启用了 Codex 命名 profile。请先核对该 profile 的模型和路由覆盖。")
        }
        try policy.validateEnvironment(environment)
        var paths = policy.managedNames.map { root + "/" + $0 }
        if systemPolicies {
            if policy.tool == .codex {
                paths += policy.managedNames.map { "/etc/codex/" + $0 }
            } else {
                paths += policy.managedNames.map { "/Library/Application Support/ClaudeCode/" + $0 }
            }
        }
        for path in paths where try present(path) {
            throw RouteProblem("检测到工具的托管配置。请由管理员处理路由。")
        }
        guard let project = project(for: policy.tool) else { return }
        guard let selected = try RouteDirectory.open(project) else { throw RouteProblem("所选项目目录已不存在。") }
        let names = policy.tool == .codex ? [policy.fileName] : [policy.fileName, "settings.local.json"]
        var directory = selected.path
        while true {
            let candidate = (directory == "/" ? "" : directory) + "/" + policy.defaultDirectory
            if let projectConfig = try RouteDirectory.open(candidate) {
                for name in names {
                    if name == policy.fileName && projectConfig.path == root { continue }
                    if try present(projectConfig.path + "/" + name) {
                        throw RouteProblem("所选项目或上级目录存在项目级配置，可能覆盖此工具的用户设置。请核对项目配置。")
                    }
                }
            }
            if directory == "/" { break }
            directory = (directory as NSString).deletingLastPathComponent
        }
    }

    private func present(_ path: String) throws -> Bool {
        var info = stat()
        if lstat(path, &info) == 0 { return true }
        guard errno == ENOENT else { throw RouteProblem.unsafe }
        return false
    }

    private func existingJournal(_ policy: RoutePolicy, path: String) throws -> RouteJournal? {
        let scope = RouteJournal.scope(path: path, tool: policy.tool)
        guard let directory = try RouteDirectory.open(storage + "/Routes/" + scope, privateMode: true) else { return nil }
        return RouteJournal(directory: directory, scope: scope, policy: policy, path: path, secrets: secrets)
    }

    private func context(policy: RoutePolicy, root selectedRoot: String? = nil, journal suppliedJournal: RouteJournal? = nil,
                         reconcile: Bool = false) throws -> Context {
        let root = try selectedRoot ?? configRoot(for: policy)
        try validateOverrides(policy, root: root)
        let path = root + "/" + policy.fileName
        let config = try RouteDirectory.open(root)
        let file = try config?.read(policy.fileName) ?? .missing
        let document = try RouteValue.parse(file.version.bytes ?? Data(), for: policy.tool)
        if policy.tool == .codex, let profile = try document.value(at: ["profile"]), profile != .string("") {
            throw RouteProblem("用户配置选择了 Codex 命名 profile。请先核对该 profile 的模型和路由覆盖。")
        }
        let journal = try suppliedJournal ?? existingJournal(policy, path: path)
        var (state, stateFile) = try journal?.state() ?? (.init(), .missing)
        let confirmationStateStamp = stateFile.stamp
        if let journal, let pending = state.pending {
            let transaction = try journal.transaction(pending)
            guard transaction.old == state.pointers else { throw RouteProblem.damaged }
            try transaction.validateCodexModelOrigin(journal.transaction)
            state.pointers = try transaction.recoveredPointers(for: file.version, document: document)
            state.pending = nil
            if reconcile {
                guard try (RouteDirectory.open(root)?.read(policy.fileName) ?? .missing) == file else { throw RouteProblem.drift }
                if state.pointers == transaction.next, transaction.kind == .apply {
                    try verifyActiveSelection(transaction)
                }
                try config?.removeStage(transaction.stageName)
                stateFile = try journal.saveState(state, expecting: stateFile)
                if let account = transaction.newSelectionAccount {
                    let unused = state.pointers == transaction.next ? transaction.old.selections[account] : transaction.id
                    if let unused { removeSelection(unused, for: policy.tool) }
                }
            }
        }
        let (active, baseline) = try activeAndBaseline(state.pointers, in: journal)
        let modelOrigin = try journal.flatMap { journal in
            let first = try active?.validateCodexModelOrigin { id in
                if let baseline, baseline.id == id { return baseline }
                return try journal.transaction(id)
            }
            return state.pointers.codexModelOrigin == nil ? nil : first
        }
        let restored = try state.pointers.restored.map { restoredID -> RouteTransaction in
            guard let journal else { throw RouteProblem.damaged }
            let restore = try journal.transaction(restoredID)
            guard restore.kind != .apply, restore.next == state.pointers else { throw RouteProblem.damaged }
            try restore.validateCodexModelOrigin(journal.transaction)
            return restore
        }
        return Context(policy: policy, root: root, path: path, config: config, file: file, document: document,
                       journal: journal, state: state, stateFile: stateFile, confirmationStateStamp: confirmationStateStamp,
                       active: active, baseline: baseline, modelOrigin: modelOrigin, restored: restored)
    }

    private func activeAndBaseline(_ pointers: RoutePointers, in journal: RouteJournal?) throws -> (RouteTransaction?, RouteTransaction?) {
        guard let activeID = pointers.active else { return (nil, nil) }
        guard let journal, let baselineID = pointers.baseline else { throw RouteProblem.damaged }
        let active = try journal.transaction(activeID)
        let baseline = try activeID == baselineID ? active : journal.transaction(baselineID)
        try validateRestorePointers(pointers, active: active, baseline: baseline)
        return (active, baseline)
    }

    private func validateRestorePointers(_ pointers: RoutePointers, active: RouteTransaction?, baseline: RouteTransaction?) throws {
        if let active, let baseline {
            guard active.kind == .apply, baseline.kind == .apply, active.next == pointers,
                  baseline.old.active == nil, baseline.next.baseline == baseline.id else { throw RouteProblem.damaged }
        }
    }

    private func withMutation<T>(_ tool: ClientTool, _ write: (Context) throws -> T) throws -> T {
        let policy = RoutePolicy(tool: tool)
        let root = try configRoot(for: policy)
        try validateOverrides(policy, root: root)
        let path = root + "/" + policy.fileName
        let scope = RouteJournal.scope(path: path, tool: tool)
        guard let directory = try RouteDirectory.open(storage + "/Routes/" + scope, create: true, privateMode: true) else {
            throw RouteProblem.io
        }
        let journal = RouteJournal(directory: directory, scope: scope, policy: policy, path: path, secrets: secrets)
        return try directory.withLock("lock") {
            try write(context(policy: policy, root: root, journal: journal, reconcile: true))
        }
    }

    private func snapshot(_ context: Context, didWrite: Bool, accountID: Int64? = nil) throws -> RouteSnapshot {
        let policy = context.policy
        var source = try context.restored == nil ? policy.source(context.document) : policy.restoredSource(context.document)
        var canRestore = false
        var destination: ToolSource?
        var detectHelperFailure = false
        if let active = context.active {
            do {
                destination = try restoration(context).preview.source
                canRestore = true
                if try !hasMatchingRouteFields(active, in: context.document) ||
                    unsafeProviderMix(context.document, policy: policy) || source != .bee {
                    source = .conflict
                } else if policy.tool == .codex, let command = try context.document.value(at: RoutePolicy.codexProvider + ["auth", "command"])?.string {
                    detectHelperFailure = systemPolicies && !FileManager.default.isExecutableFile(atPath: command)
                }
            } catch {
                source = .conflict
            }
        } else if policy.tool == .codex {
            let origin = try restoreOrigin(context)
            if origin != .baseline {
                do {
                    try checkWritable(context)
                    destination = try restoration(context, origin: origin).preview.source
                } catch let error as RouteProblem {
                    return .init(source: .conflict, path: context.path, detail: error.message, canRestore: false)
                }
            }
        }
        let selection = context.active == nil && source != .conflict && source != .unknown
            ? context.state.pointers.selections[accountScope(accountID)].flatMap { try? savedSelection($0, for: policy.tool) } : nil
        let canReactivate = selection.map { $0.accountID == accountID } ?? false
        let detail: String
        if didWrite {
            detail = "本机配置已写入。请重新打开此工具，使设置生效。"
        } else {
            switch source {
            case .official: detail = "用户级配置使用官方路由。"
            case .other: detail = "用户级配置使用第三方或本地路由。"
            case .bee:
                if detectHelperFailure {
                    detail = "蜂桥凭据助手缺失。重新应用蜂桥配置可修复。"
                } else {
                    if context.active == nil && policy.tool == .claude {
                        detail = "用户级配置使用蜂桥路由。可在恢复配置中查看备份。"
                    } else if context.active == nil && destination == .official {
                        detail = "用户级配置使用蜂桥路由。可预览切回官方默认。"
                    } else {
                        detail = "用户级配置使用蜂桥路由。"
                    }
                }
            case .unknown: detail = "无法确认当前用户级路由。请检查工具的配置。"
            case .conflict: detail = "受管配置已变化。请查看恢复预览或检查文件。"
            }
        }
        let scopeDetail = project(for: policy.tool) == nil
            ? "未选择项目目录。终端的项目、环境和启动参数需在对应会话核对。"
            : "已检查所选项目目录。终端的环境和启动参数需在对应会话核对。"
        let fingerprint: String?
        if source == .conflict || source == .unknown { fingerprint = nil }
        else {
            let parts = [context.path, project(for: policy.tool) ?? "", context.file.stamp, context.stateFile.stamp]
            fingerprint = routeDigest(Data(parts.joined(separator: "\0").utf8))
        }
        return .init(source: source, path: context.path, detail: detail + scopeDetail, canRestore: canRestore,
                     canReactivate: canReactivate, restoreDestination: destination, configurationFingerprint: fingerprint)
    }

    private func hasMatchingRouteFields(_ active: RouteTransaction, in document: RouteValue) throws -> Bool {
        try active.fields.allSatisfy { field in
            if active.tool == .codex && field.path == RoutePolicy.codexModel && active.next.codexModelOrigin == nil { return true }
            return try document.value(at: field.path) == field.after
        }
    }

    private func apply(_ context: Context, model: String?, key: String, accountID: Int64?, reusing: UUID?) throws -> RouteSnapshot {
        let policy = context.policy
        try Task.checkCancellation()
        try checkWritable(context)
        let source = try policy.source(context.document)
        guard source != .unknown else { throw RouteProblem("当前工具路由不明确。请检查配置后重试。") }
        if let active = context.active {
            guard source == .bee, !unsafeProviderMix(context.document, policy: policy),
                  try hasMatchingRouteFields(active, in: context.document) else {
                throw RouteProblem("受管配置已由其它程序修改。请先查看恢复预览。")
            }
        } else if policy.tool == .codex, try context.document.value(at: RoutePolicy.codexProvider) != nil,
                  try !canReuseRestoredProvider(context) {
            throw RouteProblem("已有蜂桥 provider，当前应用无法确认其来源。请先处理原有 provider。")
        }
        var reuse = reusing
        if reuse == nil, let current = context.state.pointers.selections[accountScope(accountID)],
           let choice = try savedSelection(current, for: policy.tool), choice.accountID == accountID, choice.model == model, choice.key == key {
            reuse = current
        }
        if context.active != nil, let reuse, reuse == context.state.pointers.activeSelection {
            if policy.tool == .codex {
                let installed = try helper()
                guard let command = try context.document.value(at: RoutePolicy.codexProvider + ["auth", "command"])?.string,
                      Data(command.utf8) == Data(installed.path.utf8) else { throw RouteProblem.unsafe }
            }
            try recheck(context)
            return try snapshot(context, didWrite: false, accountID: accountID)
        }
        let installedHelper = policy.tool == .codex ? try helper() : nil
        let id = UUID()
        let selection = reuse ?? id
        let pointers = context.state.pointers
        let modelOwnership: CodexModelOwnership? = policy.tool == .codex
            ? model.map { _ in .explicit(origin: pointers.codexModelOrigin ?? id) } ?? .follow : nil
        let values = try policy.fields(model: model, key: key, helper: installedHelper?.path, id: selection)
        let fields = try zip(policy.ownedPaths, values).compactMap { path, value -> RouteField? in
            let before = try context.document.value(at: path)
            if policy.tool == .codex && path == RoutePolicy.codexModel && model == nil {
                guard let origin = context.modelOrigin else { return nil }
                return RouteField(path: path, before: before, after: origin.fields.first?.before)
            }
            return RouteField(path: path, before: before, after: value)
        }
        var document = context.document
        for field in fields { try document.set(field.after, at: field.path[...]) }
        guard try policy.source(document) == .bee else {
            throw RouteProblem("现有自定义设置会覆盖蜂桥路由。请检查配置后重试。")
        }
        let mode: UInt16 = policy.tool == .claude ? 0o600 : context.file.version.mode ?? 0o600
        let bytes: Data
        if document == context.document, let original = context.file.version.bytes { bytes = original }
        else if policy.tool == .codex {
            bytes = try RouteValue.editManagedCodexRoute(context.file.version.bytes ?? Data(), fields: fields, expecting: document)
        } else { bytes = try document.encode(for: policy.tool) }
        let after = RouteFileVersion(bytes, mode: mode)
        let selectionAccount = reuse == nil ? accountScope(accountID) : nil
        var selections = pointers.selections
        if let selectionAccount { selections[selectionAccount] = id }
        let transaction = RouteTransaction(id: id, tool: policy.tool, path: context.path, kind: .apply,
                                           before: context.file.version, after: after, old: pointers,
                                           next: .init(active: id, baseline: pointers.baseline ?? id, activeSelection: selection,
                                                       selections: selections, codexModel: modelOwnership),
                                           fields: fields, removedParents: [], newSelectionAccount: selectionAccount)
        try commit(transaction, context: context) {
            if transaction.newSelectionAccount != nil {
                try self.saveSelection(model: model, key: key, accountID: accountID, id: id, for: policy.tool)
            }
        }
        let committed = try self.context(policy: policy, root: context.root, journal: context.journal)
        guard committed.state.pointers == transaction.next, committed.state.pending == nil else { throw RouteProblem.drift }
        let verified = try verifyActiveSelection(transaction)
        guard verified.accountID == accountID, verified.key == key else { throw RouteProblem.drift }
        return try snapshot(committed, didWrite: transaction.before != transaction.after, accountID: accountID)
    }

    private func restore(_ tool: ClientTool, expecting source: ToolSource?, preview: RouteRestorePreview?, accountID: Int64?) throws -> RouteSnapshot {
        let origin = preview?.origin ?? .baseline
        let backupURL: URL?
        if case .backupFile(let url) = origin { backupURL = url } else { backupURL = nil }
        let accessed = backupURL?.startAccessingSecurityScopedResource() == true
        defer { if accessed { backupURL?.stopAccessingSecurityScopedResource() } }
        return try withMutation(tool) { context in
            try self.checkWritable(context)
            let result = try self.restoration(context, origin: origin)
            guard result.preview.source == (source ?? result.unmergedSource) else {
                throw RouteProblem("恢复后的服务来源已变化。请重新预览并确认目标。")
            }
            func verifyPreview(_ current: RouteRestorePreview) throws {
                if let preview {
                    guard preview.confirmation == current.confirmation else { throw RouteProblem.changedRestore }
                } else if tool == .claude && (current.source == .bee || current.source == .unknown) {
                    throw RouteProblem("请预览原配置的服务来源并确认恢复。")
                } else if current.hasConflicts {
                    throw RouteProblem("受管字段已变化。请查看恢复预览并确认覆盖相关字段。")
                }
            }
            try verifyPreview(result.preview)
            let pointers = context.state.pointers
            let id = UUID()
            let transaction = RouteTransaction(id: id, tool: tool, path: context.path, kind: result.kind,
                                               before: context.file.version, after: result.file, old: pointers,
                                               next: .init(restored: id, selections: pointers.selections),
                                               fields: result.fields, removedParents: result.removedParents, newSelectionAccount: nil)
            try self.commit(transaction, context: context, beforePublish: {
                // The journal head is now pending. Recheck the source chosen at preview time before
                // publishing the staged file. The transaction engine separately compares the target.
                let fresh = try self.restoration(context, origin: origin, reloadSnapshots: true)
                try verifyPreview(fresh.preview)
                guard fresh.file == result.file, fresh.fields == result.fields else { throw RouteProblem.changedRestore }
                try context.journal?.verifyPrepared(transaction)
            }) {}
            let committed = try self.context(policy: context.policy, root: context.root, journal: context.journal)
            guard committed.state.pointers == transaction.next, committed.state.pending == nil,
                  committed.file.version == transaction.after else { throw RouteProblem.drift }
            return try self.snapshot(committed, didWrite: transaction.before != transaction.after, accountID: accountID)
        }
    }

    private func isClaudeBee(_ file: RouteFileVersion) throws -> Bool {
        let document = try RouteValue.parse(file.bytes ?? Data(), for: .claude)
        return RoutePolicy.isBeeClaudeEndpoint(document)
    }

    private func permitsBackup(_ context: Context, baseline: RouteTransaction? = nil) throws -> Bool {
        guard context.policy.tool == .claude else { return false }
        if let baseline = baseline ?? context.baseline { return try isClaudeBee(baseline.before) }
        return RoutePolicy.isBeeClaudeEndpoint(context.document)
    }

    private func restoreOrigin(_ context: Context) throws -> RouteRestoreOrigin {
        guard context.policy.tool == .codex, context.baseline == nil else { return .baseline }
        switch try context.policy.source(context.document) {
        case .bee: return .codexOfficialDefaults
        case .official where context.restored?.kind == .codexOfficialDefaults: return .codexPreviousRoute
        default: return .baseline
        }
    }

    private func restoration(_ context: Context, origin: RouteRestoreOrigin = .baseline,
                             reloadSnapshots: Bool = false) throws -> RouteRestoration {
        let active = try context.active.map { saved in
            if reloadSnapshots, let journal = context.journal { return try journal.transaction(saved.id) }
            return saved
        }
        let baseline = try context.baseline.map { saved in
            if let active, active.id == saved.id { return active }
            if reloadSnapshots, let journal = context.journal { return try journal.transaction(saved.id) }
            return saved
        }
        try validateRestorePointers(context.state.pointers, active: active, baseline: baseline)
        let modelOrigin = try context.modelOrigin.map { saved in
            if let active, active.id == saved.id { return active }
            if let baseline, baseline.id == saved.id { return baseline }
            if reloadSnapshots, let journal = context.journal { return try journal.transaction(saved.id) }
            return saved
        }
        let original: RouteValue
        let evidence: [String]
        var previousCodexSwitch: RouteTransaction?
        switch origin {
        case .baseline:
            guard let baseline else { throw RouteProblem.noRestore }
            original = try RouteValue.parse(baseline.before.bytes ?? Data(), for: context.policy.tool)
            evidence = ["baseline"]
        case .codexOfficialDefaults:
            guard try restoreOrigin(context) == origin else { throw RouteProblem.changedRestore }
            original = .object([:])
            evidence = ["codex-official-defaults"]
        case .codexPreviousRoute:
            guard try restoreOrigin(context) == origin, let saved = context.restored, let journal = context.journal else {
                throw RouteProblem.changedRestore
            }
            let previous = reloadSnapshots ? try journal.transaction(saved.id) : saved
            guard previous.kind == .codexOfficialDefaults, previous.next == context.state.pointers else { throw RouteProblem.damaged }
            previousCodexSwitch = previous
            original = try RouteValue.parse(previous.before.bytes ?? Data(), for: .codex)
            evidence = ["codex-previous-route", previous.id.uuidString, previous.before.digest, previous.after.digest]
        case .history:
            guard let earlier = try earlierClaudeRestoration(context, active: active, baseline: baseline) else {
                throw RouteProblem.noRestore
            }
            return earlier
        case .backupFile(let url):
            guard try permitsBackup(context, baseline: baseline) else {
                throw RouteProblem("当前配置已有可用原配置，或未使用蜂桥路由。请重新读取恢复选项。")
            }
            let backup = try RouteRestoreFile(selected: url, currentPath: context.path, current: context.file)
            original = backup.document
            evidence = ["backup-file", backup.url.absoluteString, backup.file.stamp]
        }
        return try makeRestoration(context, active: active, baseline: baseline, original: original,
                                   origin: origin, evidence: evidence, previousCodexSwitch: previousCodexSwitch, modelOrigin: modelOrigin)
    }

    private func makeRestoration(_ context: Context, active: RouteTransaction?, baseline: RouteTransaction?,
                                 original: RouteValue, origin: RouteRestoreOrigin, evidence: [String],
                                 previousCodexSwitch: RouteTransaction? = nil, modelOrigin: RouteTransaction? = nil) throws -> RouteRestoration {
        var fingerprints = evidence
        if let active, let baseline {
            fingerprints += [active.id.uuidString, active.after.digest, baseline.id.uuidString, baseline.before.digest]
        }
        if let modelOrigin { fingerprints += [modelOrigin.id.uuidString, modelOrigin.before.digest] }
        return try RouteRestoration(policy: context.policy, path: context.path, current: context.file, document: context.document,
                                    active: active, baseline: baseline, original: original, origin: origin,
                                    stateStamp: context.confirmationStateStamp, project: project(for: context.policy.tool),
                                    evidence: fingerprints, previousCodexSwitch: previousCodexSwitch, modelOrigin: modelOrigin)
    }

    private func earlierClaudeRestoration(_ context: Context, active: RouteTransaction? = nil,
                                          baseline: RouteTransaction? = nil) throws -> RouteRestoration? {
        let active = active ?? context.active
        let baseline = baseline ?? context.baseline
        guard try permitsBackup(context, baseline: baseline), let journal = context.journal else { return nil }
        var expected = baseline?.old ?? context.state.pointers
        var visited = Set<UUID>()
        var evidence = ["history"]
        while let id = expected.restored {
            guard visited.insert(id).inserted else { throw RouteProblem.damaged }
            let record = try journal.transaction(id)
            guard record.kind != .apply, record.next == expected else { throw RouteProblem.damaged }
            evidence += [id.uuidString, record.after.digest]
            if try !isClaudeBee(record.after) {
                let original = try historicalClaudeSettings(record, journal: journal, evidence: &evidence)
                return try makeRestoration(context, active: active, baseline: baseline, original: original,
                                           origin: .history, evidence: evidence)
            }
            if let originalID = record.old.baseline {
                guard visited.insert(originalID).inserted else { throw RouteProblem.damaged }
                let original = try journal.transaction(originalID)
                guard original.kind == .apply, original.old.active == nil,
                      original.next.baseline == original.id else { throw RouteProblem.damaged }
                expected = original.old
            } else {
                expected = record.old
            }
        }
        return nil
    }

    private func historicalClaudeSettings(_ record: RouteTransaction, journal: RouteJournal, evidence: inout [String]) throws -> RouteValue {
        let restored = try RouteValue.parse(record.after.bytes ?? Data(), for: .claude)
        let header = RoutePolicy.claudeCustomHeaders
        if record.fields.contains(where: { $0.path == header }) { return restored }
        // Old receipts merged the live header, even when the endpoint changed. For a legacy exact
        // restore, recover it from the authenticated pre-apply file for that very destination.
        if record.kind == .restore, let activeID = record.old.active, let baselineID = record.old.baseline {
            let active = try journal.transaction(activeID)
            let baseline = try activeID == baselineID ? active : journal.transaction(baselineID)
            try validateRestorePointers(record.old, active: active, baseline: baseline)
            let original = try RouteValue.parse(baseline.before.bytes ?? Data(), for: .claude)
            guard try record.fields.allSatisfy({ try original.value(at: $0.path) == $0.after }) else { throw RouteProblem.damaged }
            evidence += [baselineID.uuidString, baseline.before.digest]
            return original
        }
        // Legacy imports did not attest a selected header. A populated header has no proven origin.
        guard try restored.value(at: header) == nil else { throw RouteProblem.damaged }
        return restored
    }

    private func canReuseRestoredProvider(_ context: Context) throws -> Bool {
        guard let restore = context.restored, !unsafeProviderMix(context.document, policy: context.policy),
              try context.document.value(at: RoutePolicy.codexProvider)?.object != nil else { return false }
        let prior = try RouteValue.parse(restore.after.bytes ?? Data(), for: .codex)
        guard try prior.value(at: RoutePolicy.codexProvider)?.object != nil else { return false }
        // Reuse the namespace left behind only when all of its route fields are still absent.
        let providerFields = context.policy.ownedPaths.filter { $0.starts(with: RoutePolicy.codexProvider) }
        return try providerFields.allSatisfy { try context.document.value(at: $0) == nil }
    }

    private func unsafeProviderMix(_ document: RouteValue, policy: RoutePolicy) -> Bool {
        guard policy.tool == .codex,
              let provider = (try? document.value(at: RoutePolicy.codexProvider))?.object else { return false }
        return ["env_key", "experimental_bearer_token", "requires_openai_auth", "http_headers",
                "env_http_headers", "aws", "gcp", "gateway_oauth"].contains { provider[$0] != nil }
    }

    private func checkWritable(_ context: Context) throws {
        if let mode = context.file.version.mode {
            guard mode & 0o200 != 0 else { throw RouteProblem("配置文件只读。请检查权限。") }
            if context.policy.tool == .claude && mode & 0o077 != 0 {
                throw RouteProblem("请先将 Claude Code 配置设为仅当前用户可读写（0600）。")
            }
        }
    }

    private func recheck(_ context: Context) throws {
        try Task.checkCancellation()
        try validateOverrides(context.policy, root: context.root)
        guard try (RouteDirectory.open(context.root)?.read(context.policy.fileName) ?? .missing) == context.file else {
            throw RouteProblem.drift
        }
        guard let active = context.active else { throw RouteProblem.damaged }
        try verifyActiveSelection(active)
    }

    private func commit(_ transaction: RouteTransaction, context: Context,
                        beforePublish: (() throws -> Void)? = nil, credentials: () throws -> Void) throws {
        try Task.checkCancellation()
        guard let journal = context.journal else { throw RouteProblem.io }
        try journal.save(transaction)
        try checkpoint(.backup)
        let prepared = try journal.saveState(.init(pointers: transaction.old, pending: transaction.id), expecting: context.stateFile)
        var published = false
        var interrupted = false
        func mark(_ step: RouteCheckpoint) throws {
            do { try checkpoint(step) }
            catch { interrupted = true; throw error }
        }
        do {
            try mark(.prepared)
            try credentials()
            try mark(.credential)
            try Task.checkCancellation()
            let config = try context.config ?? RouteDirectory.open(context.root, create: true)
            guard let config else { throw RouteProblem.io }
            if transaction.before != transaction.after {
                try config.replace(context.policy.fileName, with: transaction.after, expected: context.file, stage: transaction.stageName,
                                   beforePublish: {
                                       try mark(.staged)
                                       try Task.checkCancellation()
                                       try self.validateOverrides(context.policy, root: context.root)
                                       try beforePublish?()
                                   }, didPublish: { published = true })
            } else {
                try mark(.staged)
                try validateOverrides(context.policy, root: context.root)
                try beforePublish?()
                try config.compare(context.policy.fileName, expected: context.file)
            }
            try mark(.replaced)
            let readback = try config.read(context.policy.fileName)
            guard readback.version == transaction.after else { throw RouteProblem.drift }
            _ = try RouteValue.parse(readback.version.bytes ?? Data(), for: context.policy.tool)
            try mark(.verified)
            if transaction.kind == .apply { try verifyActiveSelection(transaction) }
            try journal.saveState(.init(pointers: transaction.next, pending: nil), expecting: prepared)
            if let account = transaction.newSelectionAccount, let superseded = transaction.old.selections[account] {
                removeSelection(superseded, for: context.policy.tool)
            }
        } catch {
            if !published && !interrupted {
                if transaction.newSelectionAccount != nil { removeSelection(transaction.id, for: context.policy.tool) }
                try journal.saveState(.init(pointers: transaction.old, pending: nil), expecting: prepared)
            }
            throw error
        }
    }

    private func accountScope(_ accountID: Int64?) -> String {
        accountID.map(String.init) ?? "local"
    }

    @discardableResult
    private func verifyActiveSelection(_ transaction: RouteTransaction) throws -> (model: String?, key: String, accountID: Int64?) {
        let pointers = transaction.next
        guard let id = pointers.activeSelection, let saved = try savedSelection(id, for: transaction.tool),
              pointers.selections[accountScope(saved.accountID)] == id else { throw RouteProblem.damaged }
        if transaction.tool == .codex {
            let expected = pointers.codexModelOrigin == nil ? nil : transaction.fields.first?.after?.string
            guard saved.model.map({ Data($0.utf8) }) == expected.map({ Data($0.utf8) }) else { throw RouteProblem.damaged }
        }
        return saved
    }

    private func saveSelection(model: String?, key: String, accountID: Int64?, id: UUID, for tool: ClientTool) throws {
        let account = id.uuidString.lowercased()
        let selection = RouteSelection(model: model, accountID: accountID, claudeKey: tool == .claude ? key : nil)
        let bytes = try JSONEncoder().encode(selection)
        try secrets.add(bytes, .binding, account)
        if tool == .codex { try secrets.add(Data(key.utf8), .codexKey, account) }
        guard let readback = try savedSelection(id, for: tool), readback.model == model, readback.key == key,
              readback.accountID == accountID else {
            throw FileCredentialVault.VaultError.unavailable
        }
    }

    private func savedSelection(_ id: UUID, for tool: ClientTool) throws -> (model: String?, key: String, accountID: Int64?)? {
        let account = id.uuidString.lowercased()
        guard let bytes = try secrets.read(.binding, account),
              let selection = try? JSONDecoder().decode(RouteSelection.self, from: bytes),
              (selection.accountID ?? 1) > 0,
              RoutePolicy.validSelectionModel(selection.model, for: tool) else { return nil }
        let key: String?
        if tool == .codex {
            guard selection.claudeKey == nil else { return nil }
            key = try secrets.read(.codexKey, account).flatMap { String(data: $0, encoding: .utf8) }
        } else {
            key = selection.claudeKey
        }
        guard let key, FileCredentialVault.validKey(key) else { return nil }
        return (selection.model, key, selection.accountID)
    }

    private func removeSelection(_ id: UUID, for tool: ClientTool) {
        let account = id.uuidString.lowercased()
        secrets.remove(.binding, account)
        if tool == .codex { secrets.remove(.codexKey, account) }
    }
}
