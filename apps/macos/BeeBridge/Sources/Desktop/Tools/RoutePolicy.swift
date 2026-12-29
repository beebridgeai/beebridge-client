import Foundation
#if SWIFT_PACKAGE
import CredentialVault
#endif

enum CodexProvider: String, Codable, Sendable {
    case standard = "beebridge"
    case desktop = "beebridge_desktop"

    var path: [String] { ["model_providers", rawValue] }
    var displayName: String { self == .desktop ? "BeeBridge Desktop" : "BeeBridge" }
}

struct RoutePolicy {
    static let gateway = "https://api.beeaicloud.com"
    static let codexModel = ["model"]
    static let codexProvider = CodexProvider.standard.path
    static let codexAlternateAuthFields = ["env_key", "experimental_bearer_token", "requires_openai_auth", "http_headers",
                                           "env_http_headers", "aws", "gcp", "gateway_oauth"]
    private static let codexEndpoints = ["openai_base_url", "chatgpt_base_url"]
    static let codexDefaultPaths = (["model", "review_model", "model_provider"] + codexEndpoints).map { [$0] }
    static let claudeModels = ["ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL",
                               "ANTHROPIC_DEFAULT_HAIKU_MODEL", "CLAUDE_CODE_SUBAGENT_MODEL"]
    static let claudeCloud = ["CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY"]
    static let claudeCustomHeaders = ["env", "ANTHROPIC_CUSTOM_HEADERS"]
    static let claudeRemoved = ["ANTHROPIC_API_KEY"] + claudeCloud

    let tool: ClientTool
    let provider: CodexProvider

    init(tool: ClientTool, provider: CodexProvider = .standard) {
        self.tool = tool
        self.provider = provider
    }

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
            let auth = provider.path + ["auth"]
            return [Self.codexModel, ["model_provider"]] +
                ["name", "base_url", "wire_api"].map { provider.path + [$0] } +
                ["command", "args", "timeout_ms", "refresh_interval_ms"].map { auth + [$0] }
        }
        let environment = Self.claudeModels + Self.claudeRemoved + ["ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN"]
        return [["model"], ["apiKeyHelper"]] + environment.map { ["env", $0] }
    }

    var codexFollowPaths: [[String]] { Array(ownedPaths.dropFirst()) }

    // Older journals contain only the original route. Keep their projection intact.
    // Only the earlier build 38 candidate wrote this URL. Never take ownership of a user's catalog.
    var previousCatalog: RouteField {
        .init(path: provider.path + ["model_catalog_url"], before: nil, after: .string(Self.gateway + "/v1/models"))
    }

    var codexProviderOptions: [RouteField] {
        [
            .init(path: provider.path + ["requires_openai_auth"], before: nil, after: .bool(false)),
            .init(path: provider.path + ["http_headers", "x-openai-actor-authorization"], before: nil,
                  after: .string("local-image-extension"))
        ]
    }

    static let codexPreferences: [RouteField] = [
        .init(path: ["review_model"], before: nil, after: .string("gpt-6.2-sol")),
        .init(path: ["web_search"], before: nil, after: .string("live")),
        .init(path: ["sandbox_workspace_write", "network_access"], before: nil, after: .bool(true)),
        .init(path: ["features", "api_key_model_discovery"], before: nil, after: .bool(true)),
        .init(path: ["features", "image_generation"], before: nil, after: .bool(true)),
        .init(path: ["features", "goals"], before: nil, after: .bool(true))
    ]

    static func isCodexPreference(_ path: [String]) -> Bool {
        codexPreferences.contains { $0.path == path }
    }

    func codexAdditions(in document: RouteValue, active: RouteTransaction?) throws -> [RouteField] {
        let owned = Set(active?.fields.map(\.path) ?? [])
        let options = try codexProviderOptions.map { field in
            let before = try document.value(at: field.path)
            guard before == nil || (owned.contains(field.path) && before == field.after) else {
                throw RouteProblem("蜂桥服务商配置已被修改，请先核对 Codex 配置。")
            }
            return RouteField(path: field.path, before: before, after: field.after)
        }
        let preferences = try Self.codexPreferences.compactMap { field -> RouteField? in
            let before = try document.value(at: field.path)
            guard before == nil || (owned.contains(field.path) && before == field.after) else { return nil }
            return RouteField(path: field.path, before: before, after: field.after)
        }
        let catalog = previousCatalog
        if active?.fields.contains(where: { $0.path == catalog.path && $0.after == catalog.after }) == true,
           try document.value(at: catalog.path) == catalog.after {
            return [RouteField(path: catalog.path, before: catalog.after, after: nil)] + options + preferences
        }
        return options + preferences
    }

    func unsafeCodexAuth(_ table: [String: RouteValue], active: RouteTransaction?) -> Bool {
        Self.codexAlternateAuthFields.contains { key in
            guard let value = table[key] else { return false }
            let path = provider.path + [key]
            if key == "http_headers", let headers = value.object, headers.count == 1,
               let option = codexProviderOptions.first(where: { $0.path.starts(with: path) }),
               let name = option.path.last, headers[name] == option.after {
                return active?.fields.contains { $0.path == option.path && $0.after == option.after } != true
            }
            return !codexProviderOptions.contains { $0.path == path && $0.after == value } ||
                active?.fields.contains { $0.path == path && $0.after == value } != true
        }
    }

    // Apply still refuses an ambiguous route. Restore also owns the credentials carried by custom headers.
    var restorePaths: [[String]] {
        tool == .claude ? ownedPaths + [Self.claudeCustomHeaders] : ownedPaths
    }

    var parentPaths: [[String]] {
        tool == .codex ? [["model_providers"], provider.path, provider.path + ["auth"],
                          provider.path + ["http_headers"], ["features"], ["sandbox_workspace_write"]] : [["env"]]
    }

    func fields(model: String?, key: String, helper: String?, id: UUID) throws -> [RouteValue?] {
        if tool == .codex {
            guard let helper, helper.hasPrefix("/") else { throw RouteProblem.unsafe }
            return [model.map(RouteValue.string), .string(provider.rawValue), .string(provider.displayName), .string(Self.gateway + "/v1"), .string("responses"),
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

    func codexTopLevelModel(_ value: RouteValue?) throws -> String? {
        guard let value, value != .string("") else { return nil }
        guard let model = value.string, Self.validModel(model),
              !model.lowercased().hasPrefix("sk-"), !model.lowercased().hasPrefix("nap_") else {
            throw RouteProblem("原有 Codex 顶层模型无法核验。请先检查模型设置。")
        }
        return model
    }

    func validateLegacyBeeBridgeProvider(_ document: RouteValue) throws {
        let legacy = CodexProvider.standard.path
        let endpoint = try text(document, at: legacy + ["base_url"])
        let wire = try document.value(at: legacy + ["wire_api"])
        guard let provider = try valueAsTable(document, at: legacy), let endpoint,
              try endpointSource(endpoint, official: []) == .bee,
              wire == nil || wire == .string("responses") else {
            throw RouteProblem("原有 beebridge 服务地址或协议无法核验。请先检查 Codex 配置。")
        }
        let invalidAuth = RouteProblem("原有 beebridge 的认证方式冲突或无法核验。请先检查 Codex 配置。")
        let authFields = ["auth", "env_key", "experimental_bearer_token", "aws", "gcp", "gateway_oauth"]
        let active = authFields.filter { provider[$0] != nil }
        let openAI = provider["requires_openai_auth"]
        guard active.count <= 1, openAI == nil || openAI == .bool(false) || openAI == .bool(true) && active.isEmpty else {
            throw invalidAuth
        }
        for key in ["http_headers", "env_http_headers"] {
            if let headers = provider[key] {
                guard let fields = headers.object, !fields.keys.contains(where: { $0.lowercased() == "authorization" }) else {
                    throw invalidAuth
                }
            }
        }
        switch active.first {
        case "auth":
            guard let helper = provider["auth"]?.object, let command = helper["command"]?.string, command.hasPrefix("/"),
                  helper["args"].map({ value in
                      guard case .array(let args) = value else { return false }
                      return args.allSatisfy { $0.string != nil }
                  }) != false else { throw invalidAuth }
        case "env_key", "experimental_bearer_token":
            guard let key = active.first, provider[key]?.string?.isEmpty == false else { throw invalidAuth }
        case nil: break
        default: throw invalidAuth
        }
    }

    func validateDesktopProviderProfiles(_ document: RouteValue, changingModel: Bool) throws {
        let profiles = try valueAsTable(document, at: ["profiles"]) ?? [:]
        for profile in profiles.values {
            guard let settings = profile.object, let provider = settings["model_provider"]?.string,
                  !provider.isEmpty, provider != CodexProvider.desktop.rawValue else {
                throw RouteProblem("有 Codex profile 继承当前路由或引用 beebridge_desktop。请先核对这些 profile。")
            }
            if changingModel, settings["model"]?.string?.isEmpty != false {
                throw RouteProblem("有 Codex profile 继承顶层模型。请保留当前顶层模型，或先调整这些 profile。")
            }
        }
    }

    static func referencedCodexBindings(in document: RouteValue) throws -> Set<UUID> {
        let providers = try document.value(at: ["model_providers"])?.object ?? [:]
        return Set(try providers.values.compactMap { provider in
            guard case .array(let args) = try provider.value(at: ["auth", "args"]), args.count == 3,
                  args[0] == .string("credential"), args[1] == .string("--id"), let value = args[2].string else { return nil }
            return UUID(uuidString: value)
        })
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
