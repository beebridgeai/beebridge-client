import AppKit
import CryptoKit
import Foundation
import Security
import SystemConfiguration

struct AccountOAuthToken: Sendable {
    let pat: String
    let expiresAt: Date
}

@MainActor
struct AccountOAuth {
    static let clientID = "beebridge-macos"
    static let scopes: Set<String> = ["profile:read", "usage:read", "api_key:read", "api_key:reveal"]

    private static let formCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
    private let http: AccountHTTP
    private let openBrowser: (URL) -> Bool
    private let makeListener: @MainActor (String, String) throws -> any AccountOAuthCallbackListener
    private let deviceName: String?
    private let callbackTimeout: Duration

    init(http: AccountHTTP) {
        self.init(http: http, openBrowser: { NSWorkspace.shared.open($0) },
                  deviceName: SCDynamicStoreCopyComputerName(nil, nil) as String?)
    }

    init(http: AccountHTTP, openBrowser: @escaping (URL) -> Bool, deviceName: String? = nil,
         callbackTimeout: Duration = .seconds(300),
         makeListener: @escaping @MainActor (String, String) throws -> any AccountOAuthCallbackListener = {
             try AccountOAuthLoopback(state: $0, issuer: $1)
         }) {
        self.http = http
        self.openBrowser = openBrowser
        self.makeListener = makeListener
        self.deviceName = Self.sanitizedDeviceName(deviceName)
        self.callbackTimeout = callbackTimeout
    }

    func authorize(requestWorkspaceAccess: Bool = false) async throws -> AccountOAuthToken {
        try Task.checkCancellation()
        if requestWorkspaceAccess { try await checkWorkspaceAuthorization() }
        let state = try Self.randomValue()
        let verifier = try Self.randomValue()
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let listener = try makeListener(state, AccountHTTP.issuer)
        defer { listener.close() }
        let redirectURI = listener.redirectURI.absoluteString
        var fields = [
            ("client_id", Self.clientID),
            ("redirect_uri", redirectURI),
            ("response_type", "code"),
            ("scope", Self.scopes.sorted().joined(separator: " ")),
            ("state", state),
            ("code_challenge", challenge),
            ("code_challenge_method", "S256"),
            ("resource", AccountHTTP.resource)
        ]
        if let deviceName { fields.append(("device_name", deviceName)) }
        if requestWorkspaceAccess { fields.append(("workspace_access", "member")) }
        var authorization = URLComponents(string: AccountHTTP.issuer + "/oauth/authorize")!
        authorization.percentEncodedQuery = Self.formEncoded(fields)
        guard openBrowser(authorization.url!) else { throw DesktopAccountError.browserUnavailable }
        let callback = try await listener.wait(timeout: callbackTimeout)
        switch callback {
        case .error("access_denied"):
            throw DesktopAccountError.authorizationDenied
        case .error:
            throw DesktopAccountError.authorizationRejected
        case let .code(code):
            return try await exchange(code: code, redirectURI: redirectURI, verifier: verifier)
        }
    }

    private func checkWorkspaceAuthorization() async throws {
        struct Metadata: Decodable {
            let issuer: String
            let authorizationEndpoint: String
            let desktopWorkspaceClientsSupported: [String]?
        }
        let url = URL(string: AccountHTTP.issuer + "/.well-known/oauth-authorization-server")!
        let (data, response) = try await http.response(to: URLRequest(url: url))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard response.statusCode == 200, response.mimeType == "application/json",
              let metadata = try? decoder.decode(Metadata.self, from: data),
              metadata.issuer == AccountHTTP.issuer,
              metadata.authorizationEndpoint == AccountHTTP.issuer + "/oauth/authorize",
              metadata.desktopWorkspaceClientsSupported?.contains(Self.clientID) == true else {
            throw DesktopAccountError.workspaceAuthorizationUnavailable
        }
    }

    func authorizeWorkKey(api: WorkspaceAPI, pat: String, identity: WorkspaceIdentity, source: WorkKeySource,
                          tool: ClientTool, delivery: WorkKeyDelivery, check: () throws -> Void) async throws -> AuthorizedWorkKey {
        try check()
        let state = try Self.randomValue()
        let verifier = try Self.randomValue()
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let listener = try makeListener(state, AccountHTTP.issuer)
        defer { listener.close() }

        let redirectURI = listener.redirectURI.absoluteString
        let request = try await api.create(pat: pat, identity: identity, source: source, tool: tool, delivery: delivery,
                                           redirectURI: redirectURI, state: state, challenge: challenge)
        var redeeming = false
        do {
            try check()
            guard let url = request.verifiedBrowserURL else { throw WorkspaceError.invalidResponse }
            guard openBrowser(url) else { throw DesktopAccountError.browserUnavailable }
            let deadline = min(callbackTimeout, .milliseconds(Int64(max(1, request.expiresAt.timeIntervalSinceNow * 1_000))))
            let callback = try await listener.wait(timeout: deadline)
            try check()
            switch callback {
            case .error("access_denied"): throw WorkspaceError.authorizationDenied
            case .error: throw DesktopAccountError.authorizationRejected
            case let .code(code):
                redeeming = true
                let authorized = try await api.redeem(pat: pat, requestID: request.id, code: code, verifier: verifier,
                                                  redirectURI: redirectURI, identity: identity, source: source, tool: tool,
                                                      delivery: delivery, check: check)
                try check()
                return authorized
            }
        } catch {
            if !redeeming {
                // The listener closes immediately. The cancellation call also works after the sheet's task was cancelled.
                listener.close()
                Task { try? await api.cancel(pat: pat, requestID: request.id) }
            }
            throw error
        }
    }

    private func exchange(code: String, redirectURI: String, verifier: String) async throws -> AccountOAuthToken {
        try Task.checkCancellation()
        var request = URLRequest(url: URL(string: AccountHTTP.issuer + "/oauth/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.formEncoded([
            ("grant_type", "authorization_code"),
            ("code", code),
            ("client_id", Self.clientID),
            ("redirect_uri", redirectURI),
            ("code_verifier", verifier),
            ("resource", AccountHTTP.resource)
        ]).utf8)
        let sentAt = Date()
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await http.response(to: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DesktopAccountError.exchangeUncertain
        }
        guard response.statusCode == 200,
              let payload = try? JSONDecoder().decode(TokenResponse.self, from: data),
              payload.tokenType == "Bearer", AccountCredentialFormat.isPAT(payload.accessToken),
              (1...2_592_000).contains(payload.expiresIn),
              Set(payload.scope.split(separator: " ").map(String.init)) == Self.scopes else {
            throw DesktopAccountError.exchangeUncertain
        }
        let expiry = sentAt.addingTimeInterval(TimeInterval(payload.expiresIn))
        guard expiry > Date() else { throw DesktopAccountError.exchangeUncertain }
        return AccountOAuthToken(pat: payload.accessToken, expiresAt: expiry)
    }

    private static func formEncoded(_ fields: [(String, String)]) -> String {
        fields.map { name, value in
            let encoded = value.addingPercentEncoding(withAllowedCharacters: formCharacters)!
            return "\(name)=\(encoded)"
        }.joined(separator: "&")
    }

    private static func sanitizedDeviceName(_ name: String?) -> String? {
        guard let name else { return nil }
        let bidiControls = CharacterSet(charactersIn: "\u{061C}\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}")
        let unsafe = CharacterSet.controlCharacters.union(bidiControls)
        let trimmed = String(name.unicodeScalars.filter { !unsafe.contains($0) }).trimmingCharacters(in: .whitespacesAndNewlines)
        let bounded = String(trimmed.unicodeScalars.prefix(48)).trimmingCharacters(in: .whitespacesAndNewlines)
        return bounded.isEmpty ? nil : bounded
    }

    private static func randomValue() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw DesktopAccountError.callbackUnavailable
        }
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private struct TokenResponse: Decodable {
        let accessToken: String
        let tokenType: String
        let expiresIn: Int
        let scope: String

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case tokenType = "token_type"
            case expiresIn = "expires_in"
            case scope
        }
    }
}
