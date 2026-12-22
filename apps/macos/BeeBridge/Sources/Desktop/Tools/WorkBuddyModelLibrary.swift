import CryptoKit
import Foundation
#if SWIFT_PACKAGE
import CredentialVault
#endif

struct WorkBuddyStatus: Equatable, Sendable {
    let managed: [String]
    let tools: Set<String>
    var unmanaged: Set<String> { existing.subtracting(managed) }
    let existing: Set<String>
    let stamp: String
    let issue: String?
    var canEdit: Bool { issue == nil }
    static func unavailable(_ message: String) -> Self {
        .init(managed: [], tools: [], existing: [], stamp: "", issue: message)
    }
}

/// Only entries authenticated by our journal may be updated or removed.
actor WorkBuddyModelLibrary {
    static let endpoint = "https://api.beeaicloud.com/v1/chat/completions"
    static let file = "models.json"
    private let root: String
    private let storage: String
    private let secrets: RouteSecrets
    private let overridden: Bool
    private let checkpoint: @Sendable (RouteCheckpoint) throws -> Void
    private let journal = "models-v1"
    private var scope: String { "workbuddy-" + routeDigest(Data(root.utf8)) }

    init() {
        let home = NSHomeDirectory()
        self.init(home: home, storage: LocalRecords.location.deletingLastPathComponent().appendingPathComponent("WorkBuddy").path,
                  secrets: .file(FileCredentialVault(home: home)), environment: ProcessInfo.processInfo.environment)
    }

    init(home: String, storage: String, secrets: RouteSecrets, environment: [String: String] = [:],
         checkpoint: @escaping @Sendable (RouteCheckpoint) throws -> Void = { _ in }) {
        root = home + "/.workbuddy"
        self.storage = storage
        self.secrets = secrets
        self.checkpoint = checkpoint
        overridden = ["WORKBUDDY_CONFIG_DIR", "CODEBUDDY_CONFIG_DIR", "WORKBUDDY_DATA_FOLDER_NAME"].contains { !(environment[$0] ?? "").isEmpty }
    }

    private struct Entry: Codable {
        let id: String
        let fingerprint: String
    }

    private struct Binding: Codable {
        let entries: [Entry]
        let original: RouteFileVersion
        let applied: String

        init(entries: [Entry], original: RouteFileVersion, applied: String) {
            self.entries = entries
            self.original = original
            self.applied = applied
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            // Build 24 stored id and fingerprint directly on the binding.
            entries = try fields.decodeIfPresent([Entry].self, forKey: .entries) ?? [Entry(from: decoder)]
            original = try fields.decode(RouteFileVersion.self, forKey: .original)
            applied = try fields.decode(String.self, forKey: .applied)
            guard !entries.isEmpty, Set(entries.map(\.id)).count == entries.count, original.valid else {
                throw RouteProblem.damaged
            }
        }
    }

    // Before publication the previous binding is authoritative. After publication
    // a matching new digest also permits recovery if the final journal write failed.
    private struct Record: Codable {
        var current: Binding?
        var pending: Binding?
        var before: RouteFileVersion?
        var after: RouteFileVersion?
    }

    private struct File {
        let read: RouteFileRead
        let models: [RouteValue]
        let ranges: [Range<Int>]
        let start: Int
        let ids: [String]

        init(_ file: RouteFileRead) throws {
            read = file
            let bytes = file.version.bytes ?? Data(#"{"models":[]}"#.utf8)
            var parser = RouteJSONParser(bytes: Array(bytes), tracking: "models")
            let root = try parser.parse()
            guard case .array(let entries) = root.object?["models"] ?? root, let offset = parser.arrayStart,
                  parser.elements.count == entries.count else { throw RouteProblem.invalid }
            let names = entries.compactMap { $0.object?["id"]?.string }
            guard entries.count == names.count, !names.contains(""), Set(names).count == names.count else { throw RouteProblem.invalid }
            models = entries
            ids = names
            ranges = parser.elements
            start = offset
        }

        // Splice once, retaining unowned objects and their exact numeric and string tokens.
        func replacing(_ owned: Set<String>, with entries: [RouteValue]) throws -> RouteFileVersion {
            let source = read.version.bytes ?? Data(#"{"models":[]}"#.utf8)
            var data = source.prefix(ranges.first?.lowerBound ?? start)
            var needsComma = false
            for i in ids.indices where !owned.contains(ids[i]) {
                if needsComma { data.append(source[ranges[i - 1].upperBound..<ranges[i].lowerBound]) }
                data.append(source[ranges[i]])
                needsComma = true
            }
            for entry in entries {
                if needsComma { data.append(44) }
                data.append(entry.jsonFragment)
                guard data.count <= RouteDirectory.configLimit else { throw RouteProblem.invalid }
                needsComma = true
            }
            data.append(source[(ranges.last?.upperBound ?? start)...])
            guard data.count <= RouteDirectory.configLimit else { throw RouteProblem.invalid }
            return .init(data, mode: 0o600)
        }
    }

    private func snapshot(_ directory: RouteDirectory?) throws -> (File, RouteFileRead, Binding?, WorkBuddyStatus) {
        guard !overridden else { throw RouteProblem("WorkBuddy 使用了自定义目录，请在应用内配置。") }
        let file = try File(RouteDirectory.open(root)?.read(Self.file) ?? .missing)
        let saved = try directory?.read(journal, limit: RouteJournal.limit, privateMode: 0o600) ?? .missing
        var binding: Binding?
        if let bytes = saved.version.bytes {
            let record: Record = try RouteJournal.decode(bytes, using: journalKey(create: false), scope: scope, name: journal)
            if let after = record.after, after == file.read.version { binding = record.pending }
            else if record.after == nil || record.before == file.read.version { binding = record.current }
            else { throw RouteProblem.interrupted }
        }
        let entries = binding?.entries ?? []
        var tools = Set<String>()
        if !entries.isEmpty {
            let byID = Dictionary(uniqueKeysWithValues: zip(file.ids, file.models))
            for entry in entries {
                guard let model = byID[entry.id], Self.fingerprint(model) == entry.fingerprint else {
                    throw RouteProblem("蜂桥添加的模型已被修改或移除，请在 WorkBuddy 中核对。")
                }
                if model.object?["supportsToolCall"] == .bool(true) { tools.insert(entry.id) }
            }
        }
        let stamp = file.read.stamp + "/" + saved.stamp
        return (file, saved, binding, .init(managed: entries.map(\.id), tools: tools,
                                           existing: Set(file.ids), stamp: stamp, issue: nil))
    }

    func inspect(installed: Bool = true) -> WorkBuddyStatus {
        do {
            let directory = try RouteDirectory.open(storage)
            guard installed || directory != nil else { return .unavailable("未安装 WorkBuddy。") }
            return try snapshot(directory).3
        } catch let problem as RouteProblem { return .unavailable(problem.message) }
        catch { return .unavailable("无法确认 WorkBuddy 配置，请在应用内核对模型文件和目录。") }
    }

    func apply(models: [String], key: String, tools: Set<String>, expecting preview: WorkBuddyStatus) throws -> WorkBuddyStatus {
        let ids = Set(models)
        guard !ids.isEmpty, ids.count == models.count, tools.isSubset(of: ids), FileCredentialVault.validKey(key),
              models.allSatisfy({ RoutePolicy.validModel($0) && !$0.contains(key) }) else { throw RouteProblem.invalid }
        guard ids.isDisjoint(with: preview.unmanaged) else {
            throw RouteProblem("已存在同名模型，蜂桥不会覆盖手动配置。请重新选择。")
        }
        let entries = models.map { id in
            RouteValue.object(["id": .string(id), "name": .string("蜂桥"), "vendor": .string("Custom"),
                "url": .string(Self.endpoint), "apiKey": .string(key), "supportsToolCall": .bool(tools.contains(id)),
                "supportsImages": .bool(false), "supportsReasoning": .bool(false)])
        }
        return try commit(entries, expecting: preview)
    }

    func restore(expecting preview: WorkBuddyStatus) throws -> WorkBuddyStatus {
        try commit(nil, expecting: preview)
    }

    private static func fingerprint(_ model: RouteValue) -> String {
        routeDigest(model.jsonFragment)
    }

    private func commit(_ entries: [RouteValue]?, expecting preview: WorkBuddyStatus) throws -> WorkBuddyStatus {
        guard preview.canEdit, !overridden, let directory = try RouteDirectory.open(storage, create: true) else {
            throw RouteProblem.unsafe
        }
        return try directory.withLock("models.lock") {
            let (file, saved, previous, current) = try snapshot(directory)
            guard current == preview else { throw RouteProblem.changedRestore }
            if let mode = file.read.version.mode, mode & 0o200 == 0 { throw RouteProblem.unsafe }
            let owned = Set(current.managed)
            let original: RouteFileVersion
            if let previous {
                original = previous.applied == file.read.version.digest
                    ? previous.original : try file.replacing(owned, with: [])
            } else {
                original = file.read.version
            }
            let updated: RouteFileVersion
            var next: Binding?
            if let entries {
                updated = try file.replacing(owned, with: entries)
                let fingerprints = try entries.map { entry -> Entry in
                    guard let id = entry.object?["id"]?.string else { throw RouteProblem.invalid }
                    return Entry(id: id, fingerprint: Self.fingerprint(entry))
                }
                next = Binding(entries: fingerprints, original: original, applied: updated.digest)
            } else {
                guard previous != nil else { throw RouteProblem.noRestore }
                updated = original
            }
            guard updated != file.read.version else { return current }
            let pending = Record(current: previous, pending: next, before: file.read.version, after: updated)
            try Task.checkCancellation()
            let staged = try save(pending, in: directory, expected: saved)
            try checkpoint(.prepared)
            guard let config = try RouteDirectory.open(root, create: true) else { throw RouteProblem.io }
            try config.replace(Self.file, with: updated, expected: file.read, beforePublish: {
                try Task.checkCancellation()
                try directory.compare(self.journal, expected: staged, limit: RouteJournal.limit)
                try self.checkpoint(.staged)
            })
            try checkpoint(.replaced)
            _ = try save(Record(current: next), in: directory, expected: staged)
            return try snapshot(directory).3
        }
    }

    private func journalKey(create: Bool) throws -> SymmetricKey {
        if let data = try secrets.read(.journalKey, scope) {
            guard data.count == 32 else { throw RouteProblem.damaged }
            return SymmetricKey(data: data)
        }
        guard create else { throw RouteProblem.damaged }
        let key = SymmetricKey(size: .bits256)
        try secrets.add(key.withUnsafeBytes { Data($0) }, .journalKey, scope)
        return key
    }

    private func save(_ record: Record, in directory: RouteDirectory, expected: RouteFileRead) throws -> RouteFileRead {
        let aad = RouteJournal.associatedData(scope: scope, name: journal)
        let data = try JSONEncoder().encode(record)
        guard let encrypted = try AES.GCM.seal(data, using: journalKey(create: expected == .missing), authenticating: aad).combined,
              encrypted.count <= RouteJournal.limit else { throw RouteProblem.damaged }
        try directory.replace(journal, with: .init(encrypted, mode: 0o600), expected: expected, limit: RouteJournal.limit)
        return try directory.read(journal, limit: RouteJournal.limit, privateMode: 0o600)
    }
}
