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
    let model: String
    let accountID: Int64?
    let claudeKey: String?
}

struct RoutePointers: Codable, Equatable {
    var active: UUID?
    var baseline: UUID?
    var restored: UUID?
    var activeSelection: UUID?
    var selections: [String: UUID] = [:]

    var valid: Bool {
        (active == nil) == (baseline == nil) && (active == nil) == (activeSelection == nil) &&
            (active == nil || restored == nil) &&
            (activeSelection.map { selections.values.contains($0) } ?? true)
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

struct RouteTransaction: Codable {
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
        for field in fields {
            let value: RouteValue?
            do { value = try document.value(at: field.path) }
            catch { throw RouteProblem.interrupted }
            if value != field.before { matchesBefore = false }
            if value != field.after { matchesAfter = false }
        }
        if matchesBefore && matchesAfter && before == after {
            // Metadata-only changes publish through the journal head. A pending head still
            // contains the last committed selection and the transaction never replaced the file.
            return old
        }
        guard matchesBefore != matchesAfter else { throw RouteProblem.interrupted }
        return matchesAfter ? next : old
    }

    func validate(for policy: RoutePolicy, path expectedPath: String, id expectedID: UUID) throws {
        let paths = fields.map(\.path)
        // Older Claude restore receipts carry the same ordered field list as apply receipts.
        let codexSwitch = kind == .codexOfficialDefaults || kind == .codexPreviousRoute
        let validFields = codexSwitch
            ? !paths.isEmpty && paths == RoutePolicy.codexDefaultPaths.filter { paths.contains($0) }
            : paths == policy.ownedPaths || (kind != .apply && paths == policy.restorePaths)
        guard id == expectedID, tool == policy.tool, path == expectedPath, before.valid, after.valid,
              old.valid, next.valid, validFields,
              removedParents.allSatisfy({ policy.parentPaths.contains($0) }),
              Set(removedParents).count == removedParents.count else { throw RouteProblem.damaged }
        switch kind {
        case .apply:
            guard next.active == id, next.baseline == (old.baseline ?? id), next.restored == nil, after.bytes != nil,
                  removedParents.isEmpty, let selected = next.activeSelection else { throw RouteProblem.damaged }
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
        guard backup.before == transaction.before, backup.after == transaction.after,
              backup.old == transaction.old, backup.next == transaction.next else { throw RouteProblem.damaged }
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

    private static func associatedData(scope: String, name: String) -> Data {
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
        return Backup(state: state, transactions: transactions, stamps: stamps)
    }

    private static func snapshotID(_ name: String) -> UUID? {
        guard name.hasSuffix(".snapshot"), let id = UUID(uuidString: String(name.dropLast(".snapshot".count))),
              name == id.uuidString.lowercased() + ".snapshot" else { return nil }
        return id
    }
}
