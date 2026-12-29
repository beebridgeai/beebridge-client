import CryptoKit
import Foundation
#if SWIFT_PACKAGE
import CredentialVault
#endif

struct RouteSecrets: Sendable {
    let read: @Sendable (FileCredentialVault.Item, String) throws -> Data?
    let add: @Sendable (Data, FileCredentialVault.Item, String) throws -> Void
    let remove: @Sendable (FileCredentialVault.Item, String) -> Void

    static func file(_ vault: FileCredentialVault) -> Self {
        Self(read: { item, account in try vault.load()[item, account] }, add: { data, item, account in
            try vault.update {
                guard $0[item, account] == nil else { throw FileCredentialVault.VaultError.duplicate }
                $0[item, account] = data
            }
        }, remove: { item, account in
            _ = try? vault.update { $0[item, account] = nil }
        })
    }
}

struct RouteSelection: Codable {
    let model: String?
    let accountID: Int64?
    let claudeKey: String?
    let attribution: ToolKeyAttribution?

    private enum CodingKeys: String, CodingKey { case model, accountID, claudeKey, attribution }

    init(model: String?, accountID: Int64?, claudeKey: String?, attribution: ToolKeyAttribution? = nil) {
        self.model = model
        self.accountID = accountID
        self.claudeKey = claudeKey
        self.attribution = attribution
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        model = try values.decode(String?.self, forKey: .model)
        accountID = try values.decodeIfPresent(Int64.self, forKey: .accountID)
        claudeKey = try values.decodeIfPresent(String.self, forKey: .claudeKey)
        attribution = try values.decodeIfPresent(ToolKeyAttribution.self, forKey: .attribution)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(model, forKey: .model)
        try values.encodeIfPresent(accountID, forKey: .accountID)
        try values.encodeIfPresent(claudeKey, forKey: .claudeKey)
        try values.encodeIfPresent(attribution, forKey: .attribution)
    }
}

struct RoutePointers: Codable, Equatable {
    var active: UUID?
    var baseline: UUID?
    var restored: UUID?
    var activeSelection: UUID?
    var selections: [String: UUID] = [:]
    // Missing metadata is the legacy format. In that format an active Codex route owned model from its baseline.
    var codexModel: CodexModelOwnership?
    // Older journals omit this field and use the original provider namespace.
    var codexProvider: CodexProvider?

    var valid: Bool {
        (active == nil) == (baseline == nil) && (active == nil) == (activeSelection == nil) &&
            (active == nil || restored == nil) &&
            (active != nil || codexModel == nil && codexProvider == nil) &&
            (codexProvider == nil || codexProvider == .desktop) &&
            (activeSelection.map { selections.values.contains($0) } ?? true)
    }

    var codexModelOrigin: UUID? {
        if let codexModel { return codexModel.origin }
        return baseline
    }
}

enum CodexModelOwnership: Codable, Equatable {
    case follow
    case explicit(origin: UUID)

    var origin: UUID? {
        if case .explicit(let origin) = self { return origin }
        return nil
    }
}

struct RouteJournalState: Codable, Equatable {
    var pointers = RoutePointers()
    var pending: UUID?
}

struct RouteField: Codable, Equatable {
    let path: [String]
    let before: RouteValue?
    let after: RouteValue?
}

struct RouteTransaction: Codable, Equatable {
    enum Kind: String, Codable { case apply, restore, recover, codexOfficialDefaults, codexPreviousRoute }
    let id: UUID
    let tool: ClientTool
    let path: String
    let kind: Kind
    let before: RouteFileVersion
    let after: RouteFileVersion
    let old: RoutePointers
    let next: RoutePointers
    let fields: [RouteField]
    let removedParents: [[String]]
    let newSelectionAccount: String?

    private enum CodingKeys: String, CodingKey {
        case id, tool, path, kind, before, after, old, next, fields, removedParents, newSelectionAccount
    }

    var stageName: String { ".beebridge-" + id.uuidString.lowercased() + ".stage" }

    /// Resolve only a complete before or after state. This never rewrites the client's file.
    func recoveredPointers(for file: RouteFileVersion, document: RouteValue) throws -> RoutePointers {
        if before != after {
            if file == before { return old }
            if file == after { return next }
        }

        // Absence differs from an empty file. A permission change counts even if all values match.
        var matchesBefore = file.mode == before.mode
        var matchesAfter = file.mode == after.mode
        // When another route field attests the transition, model only participates on the side that owns it.
        let independentRouteChange = tool == .codex && (kind == .apply || kind == .restore) &&
            fields.contains { $0.path != RoutePolicy.codexModel && $0.before != $0.after }
        for field in fields {
            let value: RouteValue?
            do { value = try document.value(at: field.path) }
            catch { throw RouteProblem.interrupted }
            if independentRouteChange && field.path == RoutePolicy.codexModel {
                if old.codexModelOrigin != nil && value != field.before { matchesBefore = false }
                if next.codexModelOrigin != nil && value != field.after { matchesAfter = false }
            } else {
                if value != field.before { matchesBefore = false }
                if value != field.after { matchesAfter = false }
            }
        }
        if matchesBefore && matchesAfter && before == after {
            // Metadata-only changes publish through the journal head. A pending head still
            // contains the last committed selection and the transaction never replaced the file.
            return old
        }
        guard matchesBefore != matchesAfter else { throw RouteProblem.interrupted }
        return matchesAfter ? next : old
    }

    func validate(for basePolicy: RoutePolicy, path expectedPath: String, id expectedID: UUID) throws {
        let provider = old.codexProvider ?? next.codexProvider ?? .standard
        let policy = RoutePolicy(tool: basePolicy.tool, provider: provider)
        let paths = fields.map(\.path)
        let codexSwitch = kind == .codexOfficialDefaults || kind == .codexPreviousRoute
        let validFields: Bool
        if codexSwitch {
            validFields = !paths.isEmpty && paths == RoutePolicy.codexDefaultPaths.filter { paths.contains($0) }
        } else if tool == .codex {
            let ownsModel = old.codexModelOrigin != nil || next.codexModelOrigin != nil
            let base = ownsModel ? policy.ownedPaths : policy.codexFollowPaths
            let extra = fields.dropFirst(base.count)
            let catalog = policy.previousCatalog
            let legacy = paths.contains(catalog.path) ? [catalog] : []
            let options = legacy + policy.codexProviderOptions + RoutePolicy.codexPreferences.filter { paths.contains($0.path) }
            validFields = paths == base || (paths == base + options.map(\.path) &&
                zip(extra, options).allSatisfy { field, option in
                    if kind == .restore { return field.after == nil }
                    if field.path == catalog.path && field.after == nil { return field.before == catalog.after }
                    return field.after == option.after && (field.before == nil || field.before == option.after)
                })
        } else {
            // Older Claude restore receipts carry the same ordered field list as apply receipts.
            validFields = paths == policy.ownedPaths || (kind != .apply && paths == policy.restorePaths)
        }
        guard id == expectedID, tool == policy.tool, path == expectedPath, before.valid, after.valid,
              old.valid, next.valid, validFields,
              tool == .codex || (old.codexModel == nil && next.codexModel == nil && provider == .standard),
              removedParents.allSatisfy({ policy.parentPaths.contains($0) }),
              Set(removedParents).count == removedParents.count else { throw RouteProblem.damaged }
        switch kind {
        case .apply:
            guard next.active == id, next.baseline == (old.baseline ?? id), next.restored == nil, after.bytes != nil,
                  removedParents.isEmpty, let selected = next.activeSelection else { throw RouteProblem.damaged }
            if tool == .codex {
                if let origin = next.codexModelOrigin {
                    guard origin == (old.codexModelOrigin ?? id), let model = fields.first?.after?.string,
                          RoutePolicy.validModel(model) else { throw RouteProblem.damaged }
                }
                guard old.codexModel == nil || next.codexModel != nil,
                      old.active == nil || old.codexProvider == next.codexProvider,
                      old.active != nil || provider == .standard || newSelectionAccount != nil else { throw RouteProblem.damaged }
                let providerFields = fields.filter { $0.path != RoutePolicy.codexModel }
                let helper = providerFields.first { $0.path == policy.provider.path + ["auth", "command"] }?.after?.string
                let expected = try? policy.fields(model: nil, key: "", helper: helper, id: selected)
                guard let expected, providerFields.prefix(policy.codexFollowPaths.count).map(\.after) == Array(expected.dropFirst()) else {
                    throw RouteProblem.damaged
                }
            }
            if let account = newSelectionAccount {
                var expected = old.selections
                expected[account] = id
                guard next.selections == expected, selected == id else { throw RouteProblem.damaged }
            } else {
                guard next.selections == old.selections, old.selections.values.contains(selected) else { throw RouteProblem.damaged }
            }
        case .restore, .recover, .codexOfficialDefaults, .codexPreviousRoute:
            guard next.active == nil, next.restored == id, old.selections == next.selections,
                  newSelectionAccount == nil else { throw RouteProblem.damaged }
            if kind == .restore {
                guard old.active != nil else { throw RouteProblem.damaged }
            } else {
                guard tool == (codexSwitch ? .codex : .claude), let mode = before.mode, after.mode == mode,
                      removedParents.isEmpty, !codexSwitch || old.active == nil else { throw RouteProblem.damaged }
            }
        }
        do {
            var original = try RouteValue.parse(before.bytes ?? Data(), for: tool)
            let final = try RouteValue.parse(after.bytes ?? Data(), for: tool)
            if kind == .apply, provider == .desktop, old.active == nil {
                try policy.validateLegacyBeeBridgeProvider(original)
                guard try original.value(at: provider.path) == nil else { throw RouteProblem.damaged }
            }
            if kind == .codexOfficialDefaults {
                guard try policy.codexFieldsForOfficialDefaults(original) == fields, try policy.source(final) == .official else {
                    throw RouteProblem.damaged
                }
            } else if kind == .codexPreviousRoute {
                guard old.restored != nil, fields.allSatisfy({ $0.after?.string != nil }),
                      try policy.source(original) == .official, try policy.source(final) == .bee else { throw RouteProblem.damaged }
            }
            for field in fields {
                guard try original.value(at: field.path) == field.before,
                      try final.value(at: field.path) == field.after else { throw RouteProblem.damaged }
                try original.set(field.after, at: field.path[...])
            }
            for parent in removedParents {
                guard try original.value(at: parent) == .object([:]) else { throw RouteProblem.damaged }
                try original.set(nil, at: parent[...])
            }
            guard original == final else { throw RouteProblem.damaged }
        } catch {
            throw RouteProblem.damaged
        }
    }

    @discardableResult
    func validateCodexModelOrigin(_ load: (UUID) throws -> RouteTransaction) throws -> RouteTransaction? {
        guard tool == .codex, kind == .apply || kind == .restore,
              let origin = next.codexModelOrigin ?? old.codexModelOrigin else { return nil }
        let first = try origin == id ? self : load(origin)
        guard first.kind == .apply, first.next.codexModelOrigin == first.id,
              first.next.baseline == (next.baseline ?? old.baseline), first.fields.first?.path == RoutePolicy.codexModel else {
            throw RouteProblem.damaged
        }
        if next.codexModelOrigin == nil, fields.first?.after != first.fields.first?.before { throw RouteProblem.damaged }
        return first
    }
}

final class RouteJournal {
    static let stateName = "state-v1"
    static let limit = 64 * 1024 * 1024
    let directory: RouteDirectory
    private let scope: String
    private let policy: RoutePolicy
    private let path: String
    private let secrets: RouteSecrets
    private var key: SymmetricKey?

    init(directory: RouteDirectory, scope: String, policy: RoutePolicy, path: String, secrets: RouteSecrets) {
        self.directory = directory
        self.scope = scope
        self.policy = policy
        self.path = path
        self.secrets = secrets
    }

    func state() throws -> (RouteJournalState, RouteFileRead) {
        let file = try directory.read(Self.stateName, limit: Self.limit, privateMode: 0o600)
        guard let bytes = file.version.bytes else { return (.init(), file) }
        let state: RouteJournalState = try decode(bytes, name: Self.stateName)
        guard state.pointers.valid else { throw RouteProblem.damaged }
        return (state, file)
    }

    @discardableResult
    func saveState(_ state: RouteJournalState, expecting expected: RouteFileRead) throws -> RouteFileRead {
        try write(state, name: Self.stateName, expecting: expected)
        let (verified, file) = try self.state()
        guard verified == state else { throw RouteProblem.damaged }
        return file
    }

    func verifyPrepared(_ transaction: RouteTransaction) throws {
        let (current, _) = try state()
        guard current.pending == transaction.id, current.pointers == transaction.old else { throw RouteProblem.drift }
        let backup = try self.transaction(transaction.id)
        guard backup == transaction else { throw RouteProblem.damaged }
    }

    func transaction(_ id: UUID) throws -> RouteTransaction {
        let name = id.uuidString.lowercased() + ".snapshot"
        guard let bytes = try directory.read(name, limit: Self.limit, privateMode: 0o600).version.bytes else {
            throw RouteProblem.damaged
        }
        let snapshot: RouteTransaction = try decode(bytes, name: name)
        try snapshot.validate(for: policy, path: path, id: id)
        return snapshot
    }

    func save(_ snapshot: RouteTransaction) throws {
        try snapshot.validate(for: policy, path: path, id: snapshot.id)
        try snapshot.validateCodexModelOrigin(transaction)
        try write(snapshot, name: snapshot.id.uuidString.lowercased() + ".snapshot", expecting: .missing)
        _ = try transaction(snapshot.id)
    }

    private func write<T: Encodable>(_ value: T, name: String, expecting expected: RouteFileRead) throws {
        let key = try journalKey(create: expected.version.bytes == nil && name != Self.stateName)
        do {
            let plaintext = try JSONEncoder().encode(value)
            guard let sealed = try AES.GCM.seal(plaintext, using: key, authenticating: Self.associatedData(scope: scope, name: name)).combined,
                  sealed.count <= Self.limit else { throw RouteProblem.damaged }
            try directory.replace(name, with: .init(sealed, mode: 0o600), expected: expected, limit: Self.limit)
        } catch let error as RouteProblem { throw error }
        catch { throw RouteProblem.damaged }
    }

    private func decode<T: Decodable>(_ data: Data, name: String) throws -> T {
        try Self.decode(data, using: journalKey(create: false), scope: scope, name: name)
    }

    static func decode<T: Decodable>(_ data: Data, using key: SymmetricKey, scope: String, name: String) throws -> T {
        do {
            let plaintext = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key,
                                             authenticating: associatedData(scope: scope, name: name))
            return try JSONDecoder().decode(T.self, from: plaintext)
        } catch { throw RouteProblem.damaged }
    }

    static func scope(path: String, tool: ClientTool) -> String {
        routeDigest(Data((tool.rawValue + "\0" + path).utf8))
    }

    static func associatedData(scope: String, name: String) -> Data {
        Data("beebridge-route-v1:\(scope):\(name)".utf8)
    }

    private func journalKey(create: Bool) throws -> SymmetricKey {
        if let key { return key }
        if let bytes = try secrets.read(.journalKey, scope) {
            guard bytes.count == 32 else { throw RouteProblem.damaged }
            let result = SymmetricKey(data: bytes)
            key = result
            return result
        }
        guard create else { throw RouteProblem.damaged }
        let result = SymmetricKey(size: .bits256)
        try secrets.add(result.withUnsafeBytes { Data($0) }, .journalKey, scope)
        key = result
        return result
    }
}

extension RouteJournal {
    struct Backup {
        let state: RouteJournalState?
        let transactions: [UUID: RouteTransaction]
        let stamps: [String: String]
    }

    static func scopeNames(in directory: RouteDirectory) throws -> [String] {
        try directory.names().filter {
            $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }.sorted()
    }

    static func backupNames(in directory: RouteDirectory) throws -> [String] {
        try directory.names().filter { $0 == stateName || snapshotID($0) != nil }.sorted()
    }

    static func verifyBackups(in directory: RouteDirectory, scope: String, key bytes: Data,
                              names: [String]) throws -> Backup {
        guard bytes.count == 32 else { throw RouteProblem.damaged }
        let key = SymmetricKey(data: bytes)
        var state: RouteJournalState?
        var transactions: [UUID: RouteTransaction] = [:]
        var stamps: [String: String] = [:]
        for name in names {
            let file = try directory.read(name, limit: limit, privateMode: 0o600)
            guard let encrypted = file.version.bytes else { throw RouteProblem.damaged }
            stamps[name] = file.stamp
            if name == stateName {
                state = try decode(encrypted, using: key, scope: scope, name: name)
            } else if let id = snapshotID(name) {
                let saved: RouteTransaction = try decode(encrypted, using: key, scope: scope, name: name)
                let policy = RoutePolicy(tool: saved.tool)
                guard try RouteDirectory.cleanPath(saved.path) == saved.path,
                      (saved.path as NSString).lastPathComponent == policy.fileName,
                      Self.scope(path: saved.path, tool: saved.tool) == scope else { throw RouteProblem.damaged }
                try saved.validate(for: policy, path: saved.path, id: id)
                transactions[id] = saved
            }
        }
        if let state {
            let pointers = state.pointers
            let referenced = [pointers.active, pointers.baseline, pointers.restored, state.pending].compactMap { $0 }
            guard pointers.valid, referenced.allSatisfy({ transactions[$0] != nil }),
                  state.pending.map({ transactions[$0]?.old == pointers }) != false else { throw RouteProblem.damaged }
        }
        for saved in transactions.values {
            try saved.validateCodexModelOrigin { id in
                guard let original = transactions[id] else { throw RouteProblem.damaged }
                return original
            }
        }
        return Backup(state: state, transactions: transactions, stamps: stamps)
    }

    private static func snapshotID(_ name: String) -> UUID? {
        guard name.hasSuffix(".snapshot"), let id = UUID(uuidString: String(name.dropLast(".snapshot".count))),
              name == id.uuidString.lowercased() + ".snapshot" else { return nil }
        return id
    }
}
