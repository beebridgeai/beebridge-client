import Foundation
#if SWIFT_PACKAGE
import CredentialVault
#endif

struct RoutePolicy {
    static let gateway = "https://api.beeaicloud.com"
    static let codexModel = ["model"]
    static let codexProvider = ["model_providers", "beebridge"]
    private static let codexEndpoints = ["openai_base_url", "chatgpt_base_url"]
    static let codexDefaultPaths = (["model", "review_model", "model_provider"] + codexEndpoints).map { [$0] }
    static let claudeModels = ["ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL",
                               "ANTHROPIC_DEFAULT_HAIKU_MODEL", "CLAUDE_CODE_SUBAGENT_MODEL"]
    static let claudeCloud = ["CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY"]
    static let claudeCustomHeaders = ["env", "ANTHROPIC_CUSTOM_HEADERS"]
    static let claudeRemoved = ["ANTHROPIC_API_KEY"] + claudeCloud

    let tool: ClientTool
    var fileName: String { tool == .codex ? "config.toml" : "settings.json" }
    var rootVariable: String { tool == .codex ? "CODEX_HOME" : "CLAUDE_CONFIG_DIR" }
    var defaultDirectory: String { tool == .codex ? ".codex" : ".claude" }
    var managedNames: [String] {
        tool == .codex ? ["requirements.toml", "managed_config.toml"] : ["managed-settings.json", "managed-settings.d"]
    }

    func automaticConfigDirectory(home: String, environment: [String: String]) -> String {
        let inherited = environment[rootVariable] ?? ""
        return inherited.isEmpty ? home + "/" + defaultDirectory : inherited
    }

    var ownedPaths: [[String]] {
        if tool == .codex {
            let auth = Self.codexProvider + ["auth"]
            return [Self.codexModel, ["model_provider"]] +
                ["name", "base_url", "wire_api"].map { Self.codexProvider + [$0] } +
                ["command", "args", "timeout_ms", "refresh_interval_ms"].map { auth + [$0] }
        }
        let environment = Self.claudeModels + Self.claudeRemoved + ["ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN"]
        return [["model"], ["apiKeyHelper"]] + environment.map { ["env", $0] }
    }

    var codexFollowPaths: [[String]] { Array(ownedPaths.dropFirst()) }

    // Apply still refuses an ambiguous route. Restore also owns the credentials carried by custom headers.
    var restorePaths: [[String]] {
        tool == .claude ? ownedPaths + [Self.claudeCustomHeaders] : ownedPaths
    }

    var parentPaths: [[String]] {
        tool == .codex ? [["model_providers"], Self.codexProvider, Self.codexProvider + ["auth"]] : [["env"]]
    }

    func fields(model: String?, key: String, helper: String?, id: UUID) throws -> [RouteValue?] {
        if tool == .codex {
            guard let helper, helper.hasPrefix("/") else { throw RouteProblem.unsafe }
            return [model.map(RouteValue.string), .string("beebridge"), .string("BeeBridge"), .string(Self.gateway + "/v1"), .string("responses"),
                    .string(helper), .array([.string("credential"), .string("--id"), .string(id.uuidString.lowercased())]),
                    .number("5000"), .number("0")]
        }
        guard let model else { throw RouteProblem.invalid }
        return [.string(model), nil] + Self.claudeModels.map { _ in .string(model) } +
            Self.claudeRemoved.map { _ in nil } + [.string(Self.gateway), .string(key)]
    }

    func validateEnvironment(_ values: [String: String]) throws {
        let overridden = tool == .codex ? ["CODEX_MODEL_PROVIDER", "OPENAI_BASE_URL", "CODEX_MODEL"] :
            Self.claudeModels + Self.claudeRemoved + ["ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_CUSTOM_HEADERS"]
        if overridden.contains(where: { !(values[$0] ?? "").isEmpty }) {
            throw RouteProblem("启动环境中存在会覆盖此工具路由的设置。请清除该覆盖后重试。")
        }
    }

    func source(_ document: RouteValue) throws -> ToolSource {
        _ = try text(document, at: ["model"])
        if tool == .codex {
            guard try text(document, at: ["profile"]) == nil else { return .unknown }
            let provider = try text(document, at: ["model_provider"]) ?? "openai"
            _ = try valueAsTable(document, at: ["model_providers"])
            if provider == "openai" {
                guard try document.value(at: ["model_providers", "openai"]) == nil else { return .unknown }
                let endpoints = try Self.codexEndpoints.compactMap { try codexEndpointSource($0, in: document) }
                if endpoints.contains(.unknown) { return .unknown }
                // The API-key and ChatGPT paths can both affect the built-in provider.
                if endpoints.contains(.bee) { return endpoints.contains(.other) ? .unknown : .bee }
                return endpoints.contains(.other) ? .other : .official
            }
            if let base = try text(document, at: ["model_providers", provider, "base_url"]) {
                return try endpointSource(base, official: ["api.openai.com", "chatgpt.com", "chat.openai.com"])
            }
            if ["ollama", "lmstudio"].contains(provider) { return .other }
            return .unknown
        }

        _ = try valueAsTable(document, at: ["env"])
        _ = try text(document, at: ["apiKeyHelper"])
        for name in Self.claudeModels + ["ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY"] {
            _ = try text(document, at: ["env", name])
        }
        if try text(document, at: Self.claudeCustomHeaders) != nil { return .unknown }
        let cloud = try Self.claudeCloud.compactMap { try text(document, at: ["env", $0])?.lowercased() }
        guard cloud.allSatisfy({ ["1", "true", "0", "false"].contains($0) }) else { return .unknown }
        let enabled = cloud.filter { ["1", "true"].contains($0) }.count
        if enabled > 1 { return .unknown }
        if enabled == 1 { return .other }
        guard let base = try text(document, at: ["env", "ANTHROPIC_BASE_URL"]) else { return .official }
        return try endpointSource(base, official: ["api.anthropic.com"])
    }

    func codexFieldsForOfficialDefaults(_ document: RouteValue) throws -> [RouteField] {
        guard tool == .codex, try source(document) == .bee else { throw RouteProblem.noRestore }
        return try Self.codexDefaultPaths.compactMap { path in
            guard let value = try document.value(at: path) else { return nil }
            let key = path[0]
            if Self.codexEndpoints.contains(key) {
                switch try codexEndpointSource(key, in: document) {
                case .other?, .unknown?:
                    throw RouteProblem("检测到其他顶层 Codex endpoint。请先核对此文件，避免切换后使用其他服务。")
                case .official?, nil: return nil
                case .bee?: break
                case .conflict?: throw RouteProblem.invalid
                }
            } else if key == "model_provider", value == .string("openai") {
                return nil
            }
            guard value.string != nil else { throw RouteProblem.invalid }
            return RouteField(path: path, before: value, after: nil)
        }
    }

    private func codexEndpointSource(_ key: String, in document: RouteValue) throws -> ToolSource? {
        guard let base = try text(document, at: [key]) else { return nil }
        let official: Set<String> = key == "openai_base_url" ? ["api.openai.com", "chatgpt.com", "chat.openai.com"]
            : ["chatgpt.com", "chat.openai.com"]
        return try endpointSource(base, official: official, codexBeeRoot: true)
    }

    // Recognizing the saved values is useful even when CLI routing cannot be inferred from them.
    func restoredSource(_ document: RouteValue) throws -> ToolSource {
        do { return try source(document) }
        catch where tool == .claude { return .unknown }
    }

    static func isBeeClaudeEndpoint(_ document: RouteValue) -> Bool {
        let baseURL = (try? document.value(at: ["env", "ANTHROPIC_BASE_URL"]))?.string
        return baseURL.flatMap { URLComponents(string: $0)?.host?.lowercased() } == "api.beeaicloud.com"
    }

    private func valueAsTable(_ document: RouteValue, at path: [String]) throws -> [String: RouteValue]? {
        guard let value = try document.value(at: path) else { return nil }
        guard let object = value.object else { throw RouteProblem.invalid }
        return object
    }

    private func text(_ document: RouteValue, at path: [String]) throws -> String? {
        guard let value = try document.value(at: path) else { return nil }
        guard let string = value.string else { throw RouteProblem.invalid }
        return string.isEmpty ? nil : string
    }

    private func endpointSource(_ endpoint: String, official: Set<String>, codexBeeRoot: Bool = false) throws -> ToolSource {
        guard let url = URLComponents(string: endpoint), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = url.host?.lowercased(), !host.isEmpty else {
            return .unknown
        }
        let safeOrigin = scheme == "https" && (url.port == nil || url.port == 443) && url.user == nil &&
            url.password == nil && url.query == nil && url.fragment == nil
        let path = url.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if safeOrigin && host == "api.beeaicloud.com" {
            if tool == .codex && (path == "v1" || (codexBeeRoot && path.isEmpty)) { return .bee }
            if tool == .claude && path.isEmpty { return .bee }
        }
        if safeOrigin && official.contains(host) {
            if ["api.openai.com", "api.anthropic.com"].contains(host), path.isEmpty || path == "v1" { return .official }
            if ["chatgpt.com", "chat.openai.com"].contains(host), ["", "backend-api", "backend-api/codex"].contains(path) { return .official }
        }
        return .other
    }

    static func validModel(_ model: String) -> Bool {
        (1...200).contains(model.utf8.count) && model.unicodeScalars.allSatisfy {
            !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
        }
    }

    static func validSelectionModel(_ model: String?, for tool: ClientTool) -> Bool {
        model.map(validModel) ?? (tool == .codex)
    }
}
