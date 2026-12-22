import Foundation

struct ToolBinding: Codable, Equatable {
    let keyID: Int64
    let model: String?
}

/// Account-scoped selections and local events.
struct LocalRecords: Codable {
    private var workspacePreferences: [String: UUID]?

    func preferredWorkspace(accountID: Int64) -> UUID? {
        workspacePreferences?[String(accountID)]
    }

    mutating func preferWorkspace(_ id: UUID?, accountID: Int64) {
        var update = workspacePreferences ?? [:]
        update[String(accountID)] = id
        workspacePreferences = update.isEmpty ? nil : update
    }

    private var storedContexts: [String: DesktopToolContext]?
    var contexts: [ClientTool: DesktopToolContext] {
        Dictionary(uniqueKeysWithValues: (storedContexts ?? [:]).compactMap { key, value in
            ClientTool(rawValue: key).map { ($0, value) }
        })
    }
    mutating func setContext(_ context: DesktopToolContext, for tool: ClientTool) {
        var updated = storedContexts ?? [:]
        if context == DesktopToolContext() { updated.removeValue(forKey: tool.rawValue) }
        else { updated[tool.rawValue] = context }
        storedContexts = updated
    }
    private var bindings: [String: [String: ToolBinding]] = [:]
    var bindingAccountIDs: Set<Int64> { Set(bindings.keys.compactMap { Int64($0) }) }
    private(set) var events: [DesktopEvent] = []

    func binding(accountID: Int64, tool: ClientTool) -> ToolBinding? {
        bindings[String(accountID)]?[tool.rawValue]
    }
    mutating func remember(accountID: Int64, tool: ClientTool, binding: ToolBinding) {
        bindings[String(accountID), default: [:]][tool.rawValue] = binding
    }
    mutating func forget(accountID: Int64) { bindings.removeValue(forKey: String(accountID)) }
    mutating func record(_ event: DesktopEvent) {
        events.insert(event, at: 0)
        if events.count > 500 { events.removeLast(events.count - 500) }
    }
    static var location: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BeeBridge/Desktop/state.json")
    }
    static func load(from url: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
    func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
