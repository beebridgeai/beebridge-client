import Foundation
#if SWIFT_PACKAGE
import CredentialVault
#endif

struct CredentialMigration: Sendable {
    enum State: Equatable { case confirmationRequired, ready, cleanupIncomplete }

    enum Problem: LocalizedError {
        case keychain, missing, conflict

        var errorDescription: String? {
            switch self {
            case .keychain: "无法读取已记录的蜂桥钥匙串凭据。请解锁钥匙串、允许访问后重试。"
            case .missing: "无法核对已记录的蜂桥凭据。请保留原配置和钥匙串条目后重试。"
            case .conflict: "迁移期间蜂桥本机数据发生变化。请重试。"
            }
        }
    }

    static let marker = "file-credentials-v1"
    private static let complete = Data("complete\n".utf8)
    private static let cleanupPending = Data("cleanup-pending\n".utf8)

    let home: String
    let storage: String
    let environment: [String: String]
    let legacy: LegacyCredentialStore
    let helper: CredentialHelper
    private var vault: FileCredentialVault { FileCredentialVault(home: home) }
    private var desktop: String { storage + "/Desktop" }

    init(home: String = NSHomeDirectory(), storage: String? = nil,
         environment: [String: String] = ProcessInfo.processInfo.environment,
         legacy: LegacyCredentialStore = .init(), helper: CredentialHelper = .init()) {
        self.home = home
        self.storage = storage ?? home + "/Library/Application Support/BeeBridge"
        self.environment = environment
        self.legacy = legacy
        self.helper = helper
    }

    func prepare() throws -> State {
        if let directory = try RouteDirectory.open(desktop), let state = try markerState(in: directory) { return state }
        guard let directory = try RouteDirectory.open(desktop, create: true) else { throw RouteProblem.io }
        return try directory.withLock("file-credentials-migration.lock") {
            if let state = try markerState(in: directory) { return state }
            let installed = try RouteDirectory.open(storage + "/Credentials")?.names().contains(CredentialHelper.name) == true
            if try directory.names().contains("account.json") || !routeScopes().isEmpty || installed
                || !localRecords(from: directory.read("state.json", privateMode: 0o600)).bindingAccountIDs.isEmpty {
                return .confirmationRequired
            }
            try writeMarker(Self.complete, in: directory, expecting: .missing)
            return .ready
        }
    }

    /// Called only from the affirmative consent action. Prior to the durable marker, no legacy item is removed.
    func migrateConfirmed() async throws -> State {
        guard let directory = try RouteDirectory.open(desktop, create: true) else { throw RouteProblem.io }
        let lock = try directory.lockFile("file-credentials-migration.lock")
        defer { try? lock.close() }
        if let state = try markerState(in: directory) { return state }

        let original = try vault.load()
        var next = original
        var verified: [LegacyCredentialStore.ID: LegacyCredentialStore.Entry] = [:]
        func read(_ id: LegacyCredentialStore.ID, required: Bool = true) throws -> Data? {
            try Task.checkCancellation()
            let entry = try legacy.read(id)
            if required, entry == nil { throw Problem.missing }
            verified[id] = entry
            return entry?.data
        }

        let recordsFile = try directory.read("state.json", privateMode: 0o600)
        let records = try localRecords(from: recordsFile)
        let accountFile = try directory.read("account.json", privateMode: 0o600)
        var accountIDs = records.bindingAccountIDs
        if let bytes = accountFile.version.bytes {
            guard let snapshot = try? JSONDecoder().decode(AccountSnapshot.self, from: bytes), snapshot.id > 0 else {
                throw Problem.missing
            }
            accountIDs.insert(snapshot.id)
            if let data = try read(.pat(accountID: snapshot.id, credentialID: snapshot.credentialID), required: false) {
                guard let pat = try? JSONDecoder().decode(AccountStoredPAT.self, from: data),
                      AccountCredentialFormat.isPAT(pat.token) else { throw Problem.missing }
                try Self.insert(pat, into: &next.pats[String(snapshot.id), default: [:]][snapshot.credentialID.uuidString.lowercased()])
            }
        }

        let scopes = try routeScopes()
        var stamps: [String: [String: String]] = [:]
        var selections: [UUID: Selection] = [:]
        var recordedHelpers: Set<CodexBinding> = []
        var requiredHelpers: Set<CodexBinding> = []
        var codexPaths: Set<String> = []
        for (scope, files) in scopes {
            guard let key = try read(.route(.journalKey, scope)) else { throw Problem.missing }
            try Self.insert(key, into: &next[.journalKey, scope])
            let backup = try RouteJournal.verifyBackups(in: files, scope: scope, key: key, names: RouteJournal.backupNames(in: files))
            stamps[scope] = backup.stamps
            if let state = backup.state {
                for (owner, id) in state.pointers.selections {
                    guard let record = backup.transactions[id] else { throw RouteProblem.damaged }
                    try collectSelection(record, owner: owner, required: true, into: &selections)
                }
                if let pending = state.pending.flatMap({ backup.transactions[$0] }), let owner = pending.newSelectionAccount {
                    try collectSelection(pending, owner: owner, required: false, into: &selections)
                }
                // An unmanaged Codex provider can be restored from the original switch receipt.
                if let restored = state.pointers.restored.flatMap({ backup.transactions[$0] }), restored.kind == .codexOfficialDefaults,
                   let binding = try codexBinding(in: restored.before) {
                    requiredHelpers.insert(binding)
                }
            }
            for record in backup.transactions.values where record.tool == .codex {
                codexPaths.insert(record.path)
                if record.kind == .apply, let binding = try codexBinding(in: record.after, provider: record.next.codexProvider ?? .standard) {
                    recordedHelpers.insert(binding)
                }
            }
        }
        let codexPolicy = RoutePolicy(tool: .codex)
        let codexIDs = try legacy.routeIDs(.codexKey)
        let defaultHelper = try RouteDirectory.cleanPath(CredentialHelper.location(in: storage).path)
        let defaultDesktopHelper = try RouteDirectory.cleanPath(CredentialHelper.location(in: storage, provider: .desktop).path)
        let previousHelper = try RouteDirectory.open(storage + "/Credentials")?.names().contains(CredentialHelper.name) == true
        if !codexPaths.isEmpty || !codexIDs.isEmpty || previousHelper {
            let roots = [records.contexts[.codex]?.configDirectory,
                         codexPolicy.automaticConfigDirectory(home: home, environment: environment), home + "/.codex"]
            codexPaths.formUnion(roots.compactMap { $0.map { $0 + "/" + codexPolicy.fileName } })
        }
        var configs: [String: RouteFileRead] = [:]
        for path in codexPaths.sorted() {
            let parent = (path as NSString).deletingLastPathComponent
            let file = try RouteDirectory.open(parent)?.read(codexPolicy.fileName) ?? .missing
            configs[path] = file
            if let binding = try codexBinding(in: file.version) { requiredHelpers.insert(binding) }
        }
        let requiredCodexIDs = Set(requiredHelpers.map(\.id))
        let bindingIDs = try legacy.routeIDs(.binding)
        let ids = Set(selections.keys).union(bindingIDs).union(codexIDs).union(requiredCodexIDs)
        for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
            let account = id.uuidString.lowercased()
            let selection = selections[id]
            let bindingID = LegacyCredentialStore.ID.route(.binding, account)
            if let binding = try read(bindingID, required: selection?.required == true) {
                if let saved = try? JSONDecoder().decode(RouteSelection.self, from: binding),
                   RoutePolicy.validSelectionModel(saved.model, for: saved.claudeKey == nil ? .codex : .claude),
                   (saved.accountID ?? 1) > 0,
                   selection.map({ $0.owner == (saved.accountID.map(String.init) ?? "local") }) != false,
                   saved.claudeKey.map(FileCredentialVault.validKey) != false,
                   selection.map({ ($0.tool == .codex) == (saved.claudeKey == nil) }) != false,
                   !requiredCodexIDs.contains(id) || saved.claudeKey == nil {
                    if let accountID = saved.accountID { accountIDs.insert(accountID) }
                    try Self.insert(binding, into: &next[.binding, account])
                } else {
                    guard selection?.required != true, !requiredCodexIDs.contains(id) else { throw Problem.missing }
                    verified[bindingID] = nil
                }
            }
            let requiredKey = requiredCodexIDs.contains(id) || (selection?.tool == .codex && selection?.required == true)
            if requiredKey || codexIDs.contains(id) || selection?.tool == .codex {
                let keyID = LegacyCredentialStore.ID.route(.codexKey, account)
                if let key = try read(keyID, required: requiredKey) {
                    if let text = String(data: key, encoding: .utf8), FileCredentialVault.validKey(text) {
                        try Self.insert(key, into: &next[.codexKey, account])
                    } else {
                        guard !requiredKey else { throw Problem.missing }
                        verified[keyID] = nil
                    }
                }
            }
        }
        for accountID in accountIDs.sorted() where accountID > 0 {
            for keyID in try legacy.modelKeyIDs(accountID: accountID) {
                guard let bytes = try read(.modelKey(accountID: accountID, keyID: keyID)),
                      let text = String(data: bytes, encoding: .utf8), AccountCredentialFormat.modelKey(text) != nil else {
                    throw Problem.missing
                }
                try Self.insert(text, into: &next.modelKeys[String(accountID), default: [:]][String(keyID)])
            }
        }

        let published = try vault.update {
            guard $0 == original else { throw Problem.conflict }
            $0 = next
        }
        // Even an older copied config can still reference this installed helper and a legacy UUID.
        if previousHelper || !recordedHelpers.isEmpty || !requiredHelpers.isEmpty {
            for id in codexIDs where published[.codexKey, id.uuidString.lowercased()] != nil {
                recordedHelpers.insert(CodexBinding(id: id, path: defaultHelper))
            }
        }
        var installed: Set<String> = []
        let helpers = requiredHelpers.union(recordedHelpers)
        for binding in helpers.sorted(by: { ($0.path, $0.id.uuidString) < ($1.path, $1.id.uuidString) }) {
            guard let key = published[.codexKey, binding.id.uuidString.lowercased()] else { continue }
            let target = URL(fileURLWithPath: binding.path)
            let isDefault = binding.path == defaultHelper || binding.path == defaultDesktopHelper
            if !isDefault && !requiredHelpers.contains(binding) && !FileManager.default.fileExists(atPath: target.path) { continue }
            do {
                if installed.insert(binding.path).inserted {
                    _ = try helper.install(at: target, createIfMissing: isDefault)
                }
                guard try await helper.matches(id: binding.id, key: key, at: target, home: home) else {
                    throw FileCredentialVault.VaultError.invalidHelper
                }
            } catch is CancellationError { throw CancellationError() }
            catch { throw FileCredentialVault.VaultError.invalidHelper }
        }
        try Task.checkCancellation()
        try directory.compare("account.json", expected: accountFile)
        try directory.compare("state.json", expected: recordsFile)
        for (path, original) in configs {
            let parent = (path as NSString).deletingLastPathComponent
            let current = try RouteDirectory.open(parent)?.read(codexPolicy.fileName) ?? .missing
            guard current == original else { throw Problem.conflict }
        }
        let readback = try vault.load()
        let currentScopes = try routeScopes()
        guard readback == published, Set(currentScopes.keys) == Set(scopes.keys) else { throw Problem.conflict }
        for (scope, dir) in currentScopes {
            guard let key = readback[.journalKey, scope] else { throw Problem.missing }
            let backup = try RouteJournal.verifyBackups(in: dir, scope: scope, key: key, names: RouteJournal.backupNames(in: dir))
            guard backup.stamps == stamps[scope] else { throw Problem.conflict }
        }
        let marker = try writeMarker(Self.cleanupPending, in: directory, expecting: .missing)
        var cleaned = true
        for (id, entry) in verified {
            do { try legacy.remove(id, matching: entry) }
            catch { cleaned = false }
        }
        if cleaned, (try? writeMarker(Self.complete, in: directory, expecting: marker)) != nil { return .ready }
        return .cleanupIncomplete
    }

    private struct Selection {
        let tool: ClientTool
        let owner: String
        let required: Bool
    }

    private struct CodexBinding: Hashable {
        let id: UUID
        let path: String
    }

    private func collectSelection(_ record: RouteTransaction, owner: String, required: Bool,
                                  into selections: inout [UUID: Selection]) throws {
        guard record.kind == .apply, record.newSelectionAccount == owner,
              selections[record.id] == nil else { throw RouteProblem.damaged }
        if record.tool == .codex {
            guard try codexBinding(in: record.after, provider: record.next.codexProvider ?? .standard)?.id == record.id else { throw RouteProblem.damaged }
        }
        selections[record.id] = Selection(tool: record.tool, owner: owner, required: required)
    }

    private func codexBinding(in file: RouteFileVersion, provider: CodexProvider? = nil) throws -> CodexBinding? {
        guard let bytes = file.bytes else { return nil }
        let document = try RouteValue.parse(bytes, for: .codex)
        let active = try document.value(at: ["model_provider"])?.string
        let provider = (provider ?? (active == CodexProvider.desktop.rawValue ? .desktop : .standard)).path
        guard try document.value(at: provider + ["base_url"])?.string == RoutePolicy.gateway + "/v1",
              let value = try document.value(at: provider + ["auth", "args"]),
              case .array(let args) = value, args.count == 3,
              args[0] == .string("credential"), args[1] == .string("--id"),
              let text = args[2].string, let id = UUID(uuidString: text), id.uuidString.lowercased() == text else { return nil }
        guard let path = try document.value(at: provider + ["auth", "command"])?.string,
              (path as NSString).lastPathComponent == CredentialHelper.name else { throw RouteProblem.unsafe }
        return CodexBinding(id: id, path: try RouteDirectory.cleanPath(path))
    }

    private func routeScopes() throws -> [String: RouteDirectory] {
        guard let root = try RouteDirectory.open(storage + "/Routes") else { return [:] }
        var result: [String: RouteDirectory] = [:]
        for scope in try RouteJournal.scopeNames(in: root) {
            if let directory = try RouteDirectory.open(root.path + "/" + scope, privateMode: true),
               try !RouteJournal.backupNames(in: directory).isEmpty { result[scope] = directory }
        }
        return result
    }

    private func localRecords(from file: RouteFileRead) throws -> LocalRecords {
        guard let bytes = file.version.bytes else { return LocalRecords() }
        guard let records = try? JSONDecoder().decode(LocalRecords.self, from: bytes) else { throw RouteProblem.damaged }
        return records
    }

    private func markerState(in directory: RouteDirectory) throws -> State? {
        let file = try directory.read(Self.marker, limit: 64, privateMode: 0o600)
        switch file.version.bytes {
        case nil: return nil
        case Self.complete: return .ready
        case Self.cleanupPending: return .cleanupIncomplete
        default: throw RouteProblem.damaged
        }
    }

    @discardableResult
    private func writeMarker(_ contents: Data, in directory: RouteDirectory, expecting file: RouteFileRead) throws -> RouteFileRead {
        try directory.replace(Self.marker, with: .init(contents, mode: 0o600), expected: file, limit: 64)
        return try directory.read(Self.marker, limit: 64, privateMode: 0o600)
    }

    private static func insert<Value: Equatable>(_ value: Value, into existing: inout Value?) throws {
        guard existing == nil || existing == value else { throw FileCredentialVault.VaultError.duplicate }
        existing = value
    }
}
