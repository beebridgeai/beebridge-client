import Foundation

@MainActor
struct AccountAPI {
    private let http: AccountHTTP
    private static let invalidPATCodes = ["ACCESS_TOKEN_EXPIRED", "AUTH_TOKEN_EXPIRED", "AUTH_UNAUTHORIZED", "AUTH_SESSION_REVOKED"]

    init(http: AccountHTTP) {
        self.http = http
    }

    func profile(pat: String) async throws -> Profile {
        let result: Profile = try await management(path: "/api/user/self", pat: pat)
        guard result.id > 0 else { throw DesktopAccountError.invalidResponse }
        return result
    }

    func quotaPerUSD() async throws -> Decimal? {
        let result: Rate = try await management(path: "/api/status")
        return result.quotaPerUSD
    }

    func keyPage(pat: String, page: Int, pageSize: Int) async throws -> KeyPage {
        let query = [URLQueryItem(name: "p", value: String(page)), .init(name: "page_size", value: String(pageSize))]
        let result: KeyPage = try await management(path: "/api/token/", pat: pat, query: query)
        guard result.page == page, result.pageSize == pageSize, result.total >= 0,
              result.items.count <= pageSize, result.items.allSatisfy({ $0.id > 0 }) else {
            throw DesktopAccountError.invalidResponse
        }
        return result
    }

    func revealKey(pat: String, keyID: Int64) async throws -> String {
        guard keyID > 0 else { throw DesktopAccountError.invalidKeySelection }
        let result: RevealedKey = try await management(path: "/api/token/\(keyID)/key", pat: pat, method: "POST")
        guard let key = AccountCredentialFormat.modelKey(result.key) else { throw DesktopAccountError.invalidResponse }
        return key
    }

    func models(key: String, tool: ClientTool) async throws -> [String] {
        let catalog = try await selectedKeyCatalog(key: key)
        let pricing = catalog.needsPricing ? try await publicProtocolPricing() : nil
        try Task.checkCancellation()
        return try catalog.verifiedModels(for: tool, fallback: pricing)
    }

    func workBuddyModels(key: String) async throws -> [String] {
        let catalog = try await selectedKeyCatalog(key: key, requireValidMetadata: true)
        let fallback = catalog.needsPricing ? try await publicProtocolPricing() : nil
        try Task.checkCancellation()
        let models = catalog.workBuddyModels(fallback: fallback)
        guard !models.isEmpty else { throw DesktopAccountError.noChatModels }
        return models
    }

    func codexDesktopModels(key: String) async throws -> [String] {
        let catalog = try await selectedKeyCatalog(key: key, requireValidMetadata: true)
        if catalog.isEmpty { return [] }
        let pricing = catalog.needsPricing ? try await publicProtocolPricing() : nil
        try Task.checkCancellation()
        let models: [String]
        do {
            models = try catalog.verifiedModels(for: .codex, fallback: pricing, rejectExplicitRouteMismatch: true)
        } catch DesktopAccountError.modelCompatibilityPending(.codex) {
            // The selected-Key response authenticated successfully. Codex can keep its own model.
            return []
        }
        guard !models.isEmpty else { throw DesktopAccountError.noResponsesModels }
        return models.filter(RoutePolicy.validModel)
    }

    func claudeDesktopModels(key: String) async throws -> [String] {
        let catalog = try await selectedKeyCatalog(key: key)
        if catalog.isEmpty { return [] }
        let models: [String]
        do {
            models = try catalog.verifiedModels(for: .claude, fallback: nil)
        } catch DesktopAccountError.modelCompatibilityPending(.claude) where catalog.needsPricing {
            // The Key authenticated. Claude Desktop can discover from a catalog without endpoint metadata.
            return []
        }
        guard !models.isEmpty else { throw DesktopAccountError.noMessagesModels }
        return models
    }

    private func publicProtocolPricing() async throws -> AccountProtocolPricing? {
        do {
            let (data, response) = try await send(path: "/api/pricing", bearer: nil)
            guard response.statusCode == 200 else { return nil }
            return AccountProtocolPricing(data: data)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private func selectedKeyCatalog(key: String, requireValidMetadata: Bool = false) async throws -> AccountKeyModelCatalog {
        let (data, response) = try await send(path: "/v1/models", bearer: key)
        switch response.statusCode {
        case 200...299: break
        case 401, 402, 403: throw DesktopAccountError.modelKeyRejected
        case 429, 500...599: throw DesktopAccountError.unavailable
        default: throw DesktopAccountError.requestRejected
        }
        return try AccountKeyModelCatalog(data: data, key: key, requireValidMetadata: requireValidMetadata)
    }

    private func management<Payload: Decodable>(path: String, pat: String? = nil, method: String = "GET",
                                                 query: [URLQueryItem] = []) async throws -> Payload {
        if let pat, !AccountCredentialFormat.isPAT(pat) { throw DesktopAccountError.invalidPAT }
        let (data, response) = try await send(path: path, bearer: pat, method: method, query: query)
        let outcome = try? JSONDecoder().decode(Outcome.self, from: data)
        if pat != nil, outcome?.success == false, let code = outcome?.code {
            if response.statusCode == 401, Self.invalidPATCodes.contains(code) { throw DesktopAccountError.invalidPAT }
            if response.statusCode == 403, code == "ACCESS_TOKEN_SCOPE_DENIED" { throw DesktopAccountError.scopeDenied }
        }
        switch response.statusCode {
        case 200...299: break
        case 429, 500...599: throw DesktopAccountError.unavailable
        default: throw DesktopAccountError.requestRejected
        }
        if outcome?.success == false { throw DesktopAccountError.requestRejected }
        guard outcome?.success == true,
              let result = try? JSONDecoder().decode(Envelope<Payload>.self, from: data) else {
            throw DesktopAccountError.invalidResponse
        }
        return result.data
    }

    private func send(path: String, bearer: String?, method: String = "GET", query: [URLQueryItem] = []) async throws -> (Data, HTTPURLResponse) {
        var target = URLComponents(string: AccountHTTP.resource)!
        target.path = path
        if !query.isEmpty { target.queryItems = query }
        var request = URLRequest(url: target.url!)
        request.httpMethod = method
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        return try await http.response(to: request)
    }

    struct Profile: Decodable {
        let id: Int64
        let username: String
        let displayName: String?
        let quota: Int64

        func name(excluding pat: String) -> String {
            for value in [displayName, username].compactMap({ $0 }) {
                let label = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !label.isEmpty, !label.contains(pat) { return label }
            }
            return String(id)
        }

        enum CodingKeys: String, CodingKey {
            case id, username, quota
            case displayName = "display_name"
        }
    }

    struct KeyPage: Decodable {
        let page: Int
        let pageSize: Int
        let total: Int
        let items: [MaskedKey]

        enum CodingKeys: String, CodingKey {
            case page, total, items
            case pageSize = "page_size"
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            page = try fields.decode(Int.self, forKey: .page)
            pageSize = try fields.decode(Int.self, forKey: .pageSize)
            total = try fields.decode(Int.self, forKey: .total)
            items = try fields.decodeIfPresent([MaskedKey].self, forKey: .items) ?? []
        }
    }

    struct MaskedKey: Decodable {
        private static let maskPattern = #"\A(?:\*{1,4}|[A-Za-z0-9]{2}\*{4}[A-Za-z0-9]{2}|[A-Za-z0-9]{4}\*{10}[A-Za-z0-9]{4})\z"#
        let id: Int64
        let name: String
        let masked: String
        let status: Int
        let expiry: Int64
        let remaining: Int64
        let unlimited: Bool

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try fields.decode(Int64.self, forKey: .id)
            let key = try fields.decode(String.self, forKey: .key)
            let receivedName = try fields.decode(String.self, forKey: .name)
            if key.range(of: Self.maskPattern, options: .regularExpression) == nil {
                masked = "**********"
                name = !key.isEmpty && receivedName.contains(key) ? String(id) : receivedName
            } else {
                masked = key
                name = receivedName
            }
            status = try fields.decode(Int.self, forKey: .status)
            expiry = try fields.decode(Int64.self, forKey: .expiry)
            remaining = try fields.decode(Int64.self, forKey: .remaining)
            unlimited = try fields.decode(Bool.self, forKey: .unlimited)
        }

        func display(at date: Date, pat: String) -> DesktopKey {
            let usable = status == 1 && (expiry == -1 || TimeInterval(expiry) > date.timeIntervalSince1970)
                && (unlimited || remaining > 0)
            return DesktopKey(id: id, name: name.contains(pat) ? String(id) : name, masked: masked, usable: usable)
        }

        enum CodingKeys: String, CodingKey {
            case id, name, key, status
            case expiry = "expired_time"
            case remaining = "remain_quota"
            case unlimited = "unlimited_quota"
        }
    }

    private struct Rate: Decodable {
        let quotaPerUSD: Decimal?

        enum CodingKeys: String, CodingKey {
            case ratio = "quota_per_unit"
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let parsed: Decimal?
            if let text = try? fields.decode(String.self, forKey: .ratio) {
                let valid = text.utf8.count <= 128 && text.range(of: #"\A[0-9]+(?:\.[0-9]+)?\z"#, options: .regularExpression) != nil
                parsed = valid ? Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) : nil
            } else {
                parsed = try? fields.decode(Decimal.self, forKey: .ratio)
            }
            quotaPerUSD = parsed.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        }
    }

    private struct Outcome: Decodable {
        let success: Bool
        let code: String?
    }

    private struct Envelope<Payload: Decodable>: Decodable {
        let data: Payload
    }

    private struct RevealedKey: Decodable {
        let key: String
    }
}
