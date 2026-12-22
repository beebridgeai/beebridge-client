import Foundation

private struct AccountEndpointRoute: Decodable, Equatable {
    let method: String
    let path: String
}

private struct AccountModelList<Model: Decodable>: Decodable {
    let success: Bool?
    let models: [Model]
    let routes: [String: AccountEndpointRoute]?
    let malformedRoutes: Bool
    let containsError: Bool

    private enum CodingKeys: String, CodingKey {
        case success, data, error
        case routes = "supported_endpoint"
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        success = try fields.decodeIfPresent(Bool.self, forKey: .success)
        models = try fields.decode([Model].self, forKey: .data)
        containsError = try fields.contains(.error) && !fields.decodeNil(forKey: .error)
        do {
            routes = try fields.decodeIfPresent([String: AccountEndpointRoute].self, forKey: .routes)
            malformedRoutes = false
        } catch {
            // A malformed route override cannot establish a match at the canonical path.
            routes = [:]
            malformedRoutes = true
        }
    }
}

struct AccountKeyModelCatalog {
    private struct Model: Decodable {
        let id: String
        var endpointTypes: Set<String>?
        let malformedTypes: Bool

        private enum CodingKeys: String, CodingKey {
            case id
            case endpointTypes = "supported_endpoint_types"
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try fields.decode(String.self, forKey: .id)
            do {
                endpointTypes = try fields.decodeIfPresent(Set<String>.self, forKey: .endpointTypes)
                malformedTypes = false
            } catch {
                // Only an absent or null field permits fallback. An unreadable declaration stays pending.
                endpointTypes = []
                malformedTypes = true
            }
        }
    }

    private static let canonicalTypes: Set<String> = [
        "openai", "openai-response", "openai-response-compact", "openai-alpha-search", "anthropic",
        "gemini", "jina-rerank", "image-generation", "embeddings", "openai-video"
    ]
    private let models: [Model]
    private let routes: [String: AccountEndpointRoute]?
    var isEmpty: Bool { models.isEmpty }
    var needsPricing: Bool { models.contains { $0.endpointTypes == nil } }

    init(data: Data, key: String, requireValidMetadata: Bool = false) throws {
        guard let catalog = try? JSONDecoder().decode(AccountModelList<Model>.self, from: data), catalog.success != false else {
            throw DesktopAccountError.invalidResponse
        }
        if requireValidMetadata, catalog.containsError || catalog.malformedRoutes || catalog.models.contains(where: \.malformedTypes) {
            throw DesktopAccountError.invalidResponse
        }
        let keyBody = String(key.dropFirst(3))
        var positions = [Data: Int]()
        var unique = [Model]()
        for model in catalog.models {
            let id = model.id
            guard !id.isEmpty, id.utf8.count <= 256, id.rangeOfCharacter(from: .controlCharacters) == nil,
                  !id.contains(key), id != keyBody, !(keyBody.count >= 8 && id.contains(keyBody)) else {
                throw DesktopAccountError.invalidResponse
            }
            let bytes = Data(id.utf8)
            if let index = positions[bytes] {
                // Duplicate IDs retain their first position and only mutually declared protocols.
                if let incoming = model.endpointTypes {
                    unique[index].endpointTypes = unique[index].endpointTypes?.intersection(incoming) ?? incoming
                }
            } else {
                positions[bytes] = unique.count
                unique.append(model)
            }
        }
        models = unique
        routes = catalog.routes
    }

    func workBuddyModels(fallback: AccountProtocolPricing?) -> [String] {
        let route = AccountEndpointRoute(method: "POST", path: "/v1/chat/completions")
        guard routes == nil || routes?["openai"] == route else { return [] }
        return models.compactMap { model in
            if model.endpointTypes == nil, let table = fallback?.routes, table["openai"] != route { return nil }
            guard let types = model.endpointTypes ?? fallback?.types(for: model.id),
                  types.contains("openai"), RoutePolicy.validModel(model.id),
                  types.isDisjoint(with: ["image-generation", "embeddings", "openai-video", "jina-rerank"])
            else { return nil }
            return model.id
        }
    }

    func verifiedModels(for tool: ClientTool, fallback: AccountProtocolPricing?,
                        rejectExplicitRouteMismatch: Bool = false) throws -> [String] {
        let kind: String
        let path: String
        switch tool {
        case .codex: (kind, path) = ("openai-response", "/v1/responses")
        case .claude: (kind, path) = ("anthropic", "/v1/messages")
        }
        let target = AccountEndpointRoute(method: "POST", path: path)
        let keyRouteMatches = routes.map { $0[kind] == target } ?? true
        let publicRouteMatches = fallback?.routes.map { $0[kind] == target } ?? true
        let keyRouteMismatch = routes?[kind].map { $0 != target } ?? false
        let publicRouteMismatch = fallback?.routes?[kind].map { $0 != target } ?? false
        if rejectExplicitRouteMismatch && keyRouteMismatch { return [] }
        var verified = [String]()
        var hasUnknown = false
        for model in models {
            let usesFallback = model.endpointTypes == nil
            guard let types = model.endpointTypes ?? fallback?.types(for: model.id), !types.isEmpty else {
                hasUnknown = true
                continue
            }
            guard types.contains(kind) else {
                let declaredRoutes = usesFallback ? fallback?.routes : routes
                if types.contains(where: { !Self.canonicalTypes.contains($0) && declaredRoutes?[$0] == nil }) {
                    hasUnknown = true
                }
                continue
            }
            if keyRouteMatches && (!usesFallback || publicRouteMatches) {
                verified.append(model.id)
            } else if !rejectExplicitRouteMismatch || !usesFallback || !publicRouteMismatch {
                hasUnknown = true
            }
        }
        if verified.isEmpty && hasUnknown { throw DesktopAccountError.modelCompatibilityPending(tool) }
        return verified
    }
}

/// Anonymous fallback for entries whose selected-Key catalog omitted endpoint types.
struct AccountProtocolPricing {
    private struct Model: Decodable {
        let name: String
        let endpointTypes: Set<String>?

        private enum CodingKeys: String, CodingKey {
            case name = "model_name"
            case endpointTypes = "supported_endpoint_types"
        }
    }

    private let byID: [Data: [Model]]
    fileprivate let routes: [String: AccountEndpointRoute]?

    init?(data: Data) {
        guard let catalog = try? JSONDecoder().decode(AccountModelList<Model>.self, from: data), catalog.success == true else {
            return nil
        }
        byID = Dictionary(grouping: catalog.models) { Data($0.name.utf8) }
        routes = catalog.routes
    }

    fileprivate func types(for id: String) -> Set<String>? {
        guard let rows = byID[Data(id.utf8)], rows.count == 1 else { return nil }
        return rows[0].endpointTypes
    }
}
