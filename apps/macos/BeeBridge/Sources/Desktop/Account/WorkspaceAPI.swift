import Foundation

@MainActor
struct WorkspaceAPI {
    let http: AccountHTTP

    func directory(pat: String, accountID: Int64) async throws -> WorkspaceDirectory {
        let directory: WorkspaceDirectory = try await request("workspaces", pat: pat)
        guard directory.accountID == String(accountID), directory.items.allSatisfy(\.isValid),
              Set(directory.items.map(\.id)).count == directory.items.count else { throw WorkspaceError.invalidResponse }
        return directory
    }

    func summary(pat: String, identity: WorkspaceIdentity, range: WorkspaceRange) async throws -> WorkspaceSummary {
        let value: WorkspaceSummary = try await request("workspaces/\(identity.tenantID.uuidString.lowercased())/summary", pat: pat,
                                                         query: [.init(name: "days", value: String(range.rawValue))])
        guard value.matches(identity, range: range) else { throw WorkspaceError.invalidResponse }
        return value
    }

    func keys(pat: String, identity: WorkspaceIdentity, check: () throws -> Void) async throws -> WorkspaceKeys {
        var page = 1
        let pageSize = 50
        var items: [WorkspaceKey] = []
        var seen = Set<UUID>()
        var expectedTotal: Int?
        var defaultState: DefaultWorkKeyState?
        var defaultGroup: String?
        while true {
            try check()
            let result: KeyPage = try await request("workspaces/\(identity.tenantID.uuidString.lowercased())/keys", pat: pat,
                                                   query: [.init(name: "p", value: String(page)),
                                                           .init(name: "page_size", value: String(pageSize))])
            try check()
            guard result.identity == identity, result.page == page, result.pageSize == pageSize,
                  result.total >= 0, expectedTotal == nil || result.total == expectedTotal,
                  result.items.count == min(pageSize, max(0, result.total - (page - 1) * pageSize)),
                  result.items.allSatisfy(\.isValid),
                  result.items.allSatisfy({ seen.insert($0.uuid).inserted }) else { throw WorkspaceError.invalidResponse }
            if page == 1 {
                expectedTotal = result.total
                defaultState = result.defaultState
                defaultGroup = result.defaultGroup
            }
            items.append(contentsOf: result.items)
            if page * pageSize >= result.total {
                guard items.count == result.total else { throw WorkspaceError.invalidResponse }
                return .init(items: items, defaultState: defaultState, defaultGroup: defaultGroup)
            }
            guard page < 1_000 else { throw WorkspaceError.invalidResponse }
            page += 1
        }
    }

    func create(pat: String, identity: WorkspaceIdentity, source: WorkKeySource, tool: ClientTool,
                delivery: WorkKeyDelivery, redirectURI: String, state: String, challenge: String) async throws -> WorkKeyRequest {
        guard delivery == .configure || tool == .claude else { throw WorkspaceError.keyChanged }
        let key: WorkspaceKey?
        switch source {
        case .existing(let existing):
            guard existing.isValid else { throw WorkspaceError.keyChanged }
            key = existing
        case .createDefault: key = nil
        }
        let body = CreateRequest(tenantID: identity.tenantID.uuidString.lowercased(), keyUUID: key?.uuid.uuidString.lowercased(),
                                 keyVersion: key?.version, keySource: source.createsDefault ? WorkKeySource.createValue : nil,
                                 tool: tool, delivery: delivery, redirectURI: redirectURI, state: state, challenge: challenge)
        let value: WorkKeyRequest = try await request("work-key-requests", pat: pat, payload: JSONEncoder().encode(body))
        guard AccountCredentialFormat.isOpaqueOAuthValue(value.id),
              value.expiresAt > Date(), value.expiresAt.timeIntervalSinceNow <= 330 else { throw WorkspaceError.invalidResponse }
        return value
    }

    func redeem(pat: String, requestID: String, code: String, verifier: String, redirectURI: String,
                identity: WorkspaceIdentity, source: WorkKeySource, tool: ClientTool, delivery: WorkKeyDelivery,
                check: () throws -> Void) async throws -> AuthorizedWorkKey {
        guard AccountCredentialFormat.isOpaqueOAuthValue(requestID), AccountCredentialFormat.isOpaqueOAuthValue(code) else {
            throw WorkspaceError.invalidResponse
        }
        let body = ExchangeRequest(code: code, verifier: verifier, redirectURI: redirectURI)
        let value: ExchangeResponse = try await request("work-key-requests/\(requestID)/exchange", pat: pat,
                                                       payload: JSONEncoder().encode(body), exchanging: true)
        let receivedAt = Date()
        try check()
        guard value.identity == identity, value.tool == tool, value.delivery == delivery,
              WorkspaceWire.keyVersion(value.keyVersion), AccountCredentialFormat.modelKey(value.secret) == value.secret else {
            throw WorkspaceError.exchangeUncertain
        }
        let key: WorkspaceKey
        switch source {
        case .existing(let current):
            guard value.keySource == nil || value.keySource == "existing",
                  current.uuid == value.keyUUID, current.version == value.keyVersion else { throw WorkspaceError.exchangeUncertain }
            key = current
        case .createDefault:
            guard value.keySource == WorkKeySource.createValue else { throw WorkspaceError.exchangeUncertain }
            let list = try await keys(pat: pat, identity: identity, check: check)
            guard let created = list.items.first(where: { $0.uuid == value.keyUUID }), created.version == value.keyVersion,
                  created.name == WorkKeySource.defaultName, created.group == WorkKeySource.defaultGroup else {
                throw WorkspaceError.keyChanged
            }
            key = created
        }
        return .init(key: key, secret: value.secret, receivedAt: receivedAt)
    }

    func cancel(pat: String, requestID: String) async throws {
        guard AccountCredentialFormat.isOpaqueOAuthValue(requestID) else { throw WorkspaceError.invalidResponse }
        let result: CancelResponse = try await request("work-key-requests/\(requestID)/cancel", pat: pat, payload: Data("{}".utf8))
        guard result.cancelled else { throw WorkspaceError.invalidResponse }
    }

    private struct Envelope<Payload: Decodable>: Decodable {
        let success: Bool
        let data: Payload
    }

    private struct Failure: Decodable {
        let success: Bool
        let code: String?
    }

    private func request<Payload: Decodable>(_ path: String, pat: String, query: [URLQueryItem] = [],
                                              payload: Data? = nil, exchanging: Bool = false) async throws -> Payload {
        guard AccountCredentialFormat.isPAT(pat) else { throw WorkspaceError.unauthorized }
        var url = URLComponents(string: AccountHTTP.resource)!
        url.path = "/desktop/v1/\(path)"
        if !query.isEmpty { url.queryItems = query }
        var request = URLRequest(url: url.url!)
        request.setValue("Bearer \(pat)", forHTTPHeaderField: "Authorization")
        if let payload {
            request.httpMethod = "POST"
            request.httpBody = payload
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let body: Data
        let response: HTTPURLResponse
        do {
            (body, response) = try await http.response(to: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw exchanging ? WorkspaceError.exchangeUncertain : WorkspaceError.unavailable
        }

        let code = (try? JSONDecoder().decode(Failure.self, from: body)).flatMap { $0.success ? nil : $0.code }
        switch (response.statusCode, code) {
        case (200...299, _):
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .custom { decoder in
                let value = try decoder.singleValueContainer().decode(String.self)
                let parser = ISO8601DateFormatter()
                if let date = parser.date(from: value) { return date }
                parser.formatOptions.insert(.withFractionalSeconds)
                guard let date = parser.date(from: value) else { throw WorkspaceError.invalidResponse }
                return date
            }
            guard let envelope = try? decoder.decode(Envelope<Payload>.self, from: body), envelope.success else {
                throw exchanging ? WorkspaceError.exchangeUncertain : WorkspaceError.invalidResponse
            }
            return envelope.data
        case (401, "UNAUTHENTICATED") where response.mimeType?.lowercased() == "application/json":
            throw WorkspaceError.unauthorized
        case (403, "DESKTOP_WORKSPACE_CONSENT_REQUIRED"): throw WorkspaceError.consentRequired
        case (404, "TENANT_MEMBERSHIP_NOT_FOUND"): throw WorkspaceError.membershipLost
        case (409, "TENANT_KEY_CONFLICT"), (409, "DESKTOP_WORK_KEY_CHANGED"), (409, "DESKTOP_WORK_KEY_UNAVAILABLE"):
            throw WorkspaceError.keyChanged
        case (503, "TENANT_CACHE_PENDING"): throw WorkspaceError.cachePending
        case (404, _) where path.hasPrefix("work-key-requests"),
             (409, _) where path.hasPrefix("work-key-requests"):
            throw WorkspaceError.requestExpired
        default: throw exchanging ? WorkspaceError.exchangeUncertain : WorkspaceError.unavailable
        }
    }
}

struct WorkKeyRequest: Decodable {
    let id: String
    let authorizationURL: String
    let expiresAt: Date

    enum CodingKeys: String, CodingKey {
        case id = "request_id"
        case authorizationURL = "authorization_url"
        case expiresAt = "expires_at"
    }

    @MainActor var verifiedBrowserURL: URL? {
        let expected = AccountHTTP.issuer + "/desktop/work-key/confirm?request_id=" + id
        guard AccountCredentialFormat.isOpaqueOAuthValue(id), authorizationURL == expected else { return nil }
        return URL(string: expected)
    }
}

private struct KeyPage: Decodable {
    let identity: WorkspaceIdentity
    let items: [WorkspaceKey]
    let page: Int
    let pageSize: Int
    let total: Int
    let defaultState: DefaultWorkKeyState?
    let defaultGroup: String?

    enum CodingKeys: String, CodingKey {
        case items, total
        case page = "p"
        case pageSize = "page_size"
        case defaultState = "default_key_state"
        case defaultGroup = "default_key_group"
    }

    init(from decoder: Decoder) throws {
        identity = try WorkspaceIdentity(from: decoder)
        let contents = try decoder.container(keyedBy: CodingKeys.self)
        items = try contents.decode([WorkspaceKey].self, forKey: .items)
        page = try contents.decode(Int.self, forKey: .page)
        pageSize = try contents.decode(Int.self, forKey: .pageSize)
        total = try contents.decode(Int.self, forKey: .total)
        defaultState = try contents.decodeIfPresent(String.self, forKey: .defaultState).map {
            DefaultWorkKeyState(rawValue: $0) ?? .unavailable
        }
        defaultGroup = try contents.decodeIfPresent(String.self, forKey: .defaultGroup)
    }
}

private struct CreateRequest: Encodable {
    let tenantID: String
    let keyUUID: String?
    let keyVersion: String?
    let keySource: String?
    let tool: ClientTool
    let delivery: WorkKeyDelivery
    let redirectURI: String
    let state: String
    let challenge: String

    enum CodingKeys: String, CodingKey {
        case tenantID = "tenant_id"
        case keyUUID = "key_uuid"
        case keyVersion = "key_version"
        case keySource = "key_source"
        case redirectURI = "redirect_uri"
        case challenge = "code_challenge"
        case tool, delivery, state
    }
}

private struct ExchangeRequest: Encodable {
    let code: String
    let verifier: String
    let redirectURI: String

    enum CodingKeys: String, CodingKey {
        case code
        case verifier = "code_verifier"
        case redirectURI = "redirect_uri"
    }
}

private struct ExchangeResponse: Decodable {
    let identity: WorkspaceIdentity
    let keyUUID: UUID
    let keyVersion: String
    let keySource: String?
    let tool: ClientTool
    let delivery: WorkKeyDelivery
    let secret: String

    enum CodingKeys: String, CodingKey {
        case keyUUID = "key_uuid"
        case keyVersion = "key_version"
        case keySource = "key_source"
        case tool, delivery
        case secret = "key"
    }

    init(from decoder: Decoder) throws {
        identity = try WorkspaceIdentity(from: decoder)
        let contents = try decoder.container(keyedBy: CodingKeys.self)
        keyUUID = try contents.decode(UUID.self, forKey: .keyUUID)
        keyVersion = try contents.decode(String.self, forKey: .keyVersion)
        keySource = try contents.decodeIfPresent(String.self, forKey: .keySource)
        tool = try contents.decode(ClientTool.self, forKey: .tool)
        delivery = try contents.decode(WorkKeyDelivery.self, forKey: .delivery)
        secret = try contents.decode(String.self, forKey: .secret)
    }
}

private struct CancelResponse: Decodable {
    let cancelled: Bool
}
