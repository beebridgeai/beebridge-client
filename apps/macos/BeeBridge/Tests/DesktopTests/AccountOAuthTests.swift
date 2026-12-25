import CryptoKit
import Foundation
import XCTest
@testable import BeeBridgeDesktop

final class AccountOAuthTests: XCTestCase {
    private let code = String(repeating: "z", count: 43)
    private let pat = "nap_" + String(repeating: "t", count: 43)

    func testPageUsesFreshNonceAndNeverReflectsErrors() throws {
        let response = OAuthPage.response(.error("synthetic-private-error"))
        let parts = String(decoding: response, as: UTF8.self).components(separatedBy: "\r\n\r\n")
        XCTAssertEqual(parts.count, 2)
        let headers = try XCTUnwrap(parts.first)
        let body = try XCTUnwrap(parts.last)
        let nonce = try XCTUnwrap(body.components(separatedBy: "nonce=\"").dropFirst().first?.split(separator: "\"").first)
        XCTAssertTrue(headers.contains("Content-Length: \(body.utf8.count)"))
        XCTAssertTrue(headers.contains("script-src 'nonce-\(nonce)'"))
        XCTAssertTrue(headers.contains("style-src 'nonce-\(nonce)'"))
        XCTAssertTrue(body.contains("<h1>授权未完成</h1>"))
        XCTAssertFalse(body.contains("synthetic-private-error"))
        XCTAssertFalse(String(decoding: OAuthPage.response(nil), as: UTF8.self).contains(nonce))
    }

    @MainActor
    func testPartialPageWriteSurvivesListenerClosingItsDescriptor() async throws {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return XCTFail("socketpair") }
        let input = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        let payload = Data(repeating: 97, count: 512 * 1024)
        XCTAssertEqual(fcntl(pair[0], F_SETFL, O_NONBLOCK), 0)
        AccountOAuthLoopback.sendResponse(payload, to: pair[0])
        Darwin.close(pair[0])
        let result = try await Task.detached { try input.readToEnd() }.value
        XCTAssertEqual(result, payload)
    }

    @MainActor
    func testProductAuthorizationUsesS256AndConsumesOnlyValidCallback() async throws {
        var discoveries = 0
        var authorization: [String: String] = [:]
        var exchanges = 0
        var callback: Task<Void, Never>?
        let http = AccountHTTP { request in
            if request.url?.path == "/.well-known/oauth-authorization-server" {
                discoveries += 1
                XCTAssertTrue(authorization.isEmpty)
                XCTAssertEqual(request.url?.absoluteString, "https://beeaicloud.com/.well-known/oauth-authorization-server")
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                XCTAssertFalse(request.httpShouldHandleCookies)
                XCTAssertEqual(request.httpMethod, "GET")
                let body = #"{"issuer":"https://beeaicloud.com","authorization_endpoint":"https://beeaicloud.com/oauth/authorize","desktop_workspace_clients_supported":["beebridge-macos"]}"#
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                                       headerFields: ["Content-Type": "application/json; charset=utf-8"])!)
            }
            exchanges += 1
            XCTAssertEqual(request.url?.absoluteString, "https://beeaicloud.com/oauth/token")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
            var components = URLComponents()
            components.percentEncodedQuery = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            let form = self.fields(components)
            XCTAssertEqual(form["code"], self.code)
            XCTAssertEqual(form["client_id"], "beebridge-macos")
            XCTAssertEqual(form["grant_type"], "authorization_code")
            XCTAssertEqual(form["redirect_uri"], authorization["redirect_uri"])
            XCTAssertEqual(form["resource"], "https://api.beeaicloud.com")
            let verifier = try XCTUnwrap(form["code_verifier"])
            XCTAssertEqual(verifier.utf8.count, 43)
            XCTAssertNotEqual(verifier, authorization["state"])
            let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            XCTAssertEqual(challenge, authorization["code_challenge"])
            return self.tokenResponse(request)
        }
        let oauth = AccountOAuth(http: http, openBrowser: { url in
            XCTAssertEqual(url.scheme, "https")
            XCTAssertEqual(url.host, "beeaicloud.com")
            XCTAssertEqual(url.path, "/oauth/authorize")
            authorization = self.fields(URLComponents(url: url, resolvingAgainstBaseURL: false)!)
            XCTAssertEqual(authorization["client_id"], "beebridge-macos")
            XCTAssertEqual(authorization["response_type"], "code")
            XCTAssertEqual(authorization["code_challenge_method"], "S256")
            XCTAssertEqual(Set(authorization["scope", default: ""].split(separator: " ").map(String.init)),
                           ["profile:read", "usage:read", "api_key:read", "api_key:reveal"])
            XCTAssertEqual(authorization["device_name"], "蜂桥 + Mac 🔑")
            XCTAssertEqual(authorization["workspace_access"], "member")
            XCTAssertFalse(url.absoluteString.contains("+"))
            callback = Task {
                do {
                    let state = try XCTUnwrap(authorization["state"])
                    let redirect = try XCTUnwrap(authorization["redirect_uri"].flatMap(URL.init(string:)))
                    XCTAssertEqual(redirect.scheme, "http")
                    XCTAssertEqual(redirect.host, "127.0.0.1")
                    XCTAssertEqual(redirect.path, "/beebridge/callback")
                    XCTAssertGreaterThan(try XCTUnwrap(redirect.port), 0)
                    let invalid = [
                        self.callback(redirect, state: "old-state"),
                        self.callback(redirect, state: state, issuer: "https://beeaicloud.com:443"),
                        self.callback(redirect, state: state, extra: [.init(name: "iss", value: "https://beeaicloud.com")]),
                        self.callback(redirect, state: state, extra: [.init(name: "error", value: "access_denied")])
                    ]
                    for url in invalid {
                        let (status, invalid) = try await self.loopback(url)
                        XCTAssertTrue(invalid.contains("授权请求无效"))
                        XCTAssertEqual(status, 400)
                    }
                    let valid = self.callback(redirect, state: state)
                    let (status, html) = try await self.loopback(valid)
                    XCTAssertEqual(status, 200)
                    XCTAssertTrue(html.contains("<h1>授权成功</h1>"))
                    XCTAssertTrue(html.contains("beebridge://open"))
                    XCTAssertTrue(html.contains("</html>"))
                    XCTAssertFalse(html.contains("{{"))
                    XCTAssertFalse(html.contains(self.code))
                    XCTAssertFalse(html.contains(state))
                    do {
                        _ = try await self.loopback(valid)
                        XCTFail("Callback listener accepted a replay")
                    } catch {}
                } catch {
                    XCTFail("Unexpected local callback failure \(type(of: error))")
                }
            }
            return true
        }, deviceName: " \u{202E}蜂桥 + Mac 🔑\n", callbackTimeout: .seconds(4))
        let result = try await oauth.authorize(requestWorkspaceAccess: true)
        await callback?.value
        XCTAssertEqual(result.pat, pat)
        XCTAssertGreaterThan(result.expiresAt, Date())
        XCTAssertLessThanOrEqual(result.expiresAt.timeIntervalSinceNow, 600)
        XCTAssertEqual(discoveries, 1)
        XCTAssertEqual(exchanges, 1)
    }

    @MainActor
    func testUnavailableWorkspaceAuthorizationNeverOpensBrowserOrDowngrades() async throws {
        for (issuer, clients, mime, status) in [
            (AccountHTTP.issuer, "", "application/json", 200),
            (AccountHTTP.issuer, #","desktop_workspace_clients_supported":[]"#, "application/json", 200),
            (AccountHTTP.issuer, #","desktop_workspace_clients_supported":["beebridge-windows"]"#, "application/json", 200),
            ("https://invalid.example", #","desktop_workspace_clients_supported":["beebridge-macos"]"#, "application/json", 200),
            (AccountHTTP.issuer, #","desktop_workspace_clients_supported":["beebridge-macos"]"#, "text/html", 200),
            (AccountHTTP.issuer, #","desktop_workspace_clients_supported":["beebridge-macos"]"#, "application/json", 503)
        ] {
            var requests = 0
            let http = AccountHTTP { request in
                requests += 1
                XCTAssertEqual(request.url?.path, "/.well-known/oauth-authorization-server")
                let body = #"{"issuer":"\#(issuer)","authorization_endpoint":"https://beeaicloud.com/oauth/authorize"\#(clients)}"#
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                                       headerFields: ["Content-Type": mime])!)
            }
            let oauth = AccountOAuth(http: http, openBrowser: { _ in XCTFail("Unexpected browser"); return false })
            do {
                _ = try await oauth.authorize(requestWorkspaceAccess: true)
                XCTFail("Unexpected workspace authorization")
            } catch {
                XCTAssertEqual(error as? DesktopAccountError, .workspaceAuthorizationUnavailable)
            }
            XCTAssertEqual(requests, 1)
        }
    }

    @MainActor
    func testDenialEndsAuthorizationBeforeExchange() async throws {
        var callback: Task<(Int, String), Error>?
        let oauth = AccountOAuth(http: AccountHTTP { _ in
            XCTFail("Authorization denial attempted token exchange")
            throw URLError(.badURL)
        }, openBrowser: { url in
            let fields = self.fields(URLComponents(url: url, resolvingAgainstBaseURL: false)!)
            XCTAssertNil(fields["workspace_access"])
            let target = self.callback(URL(string: fields["redirect_uri"]!)!, state: fields["state"]!, denial: true)
            callback = Task { try await self.loopback(target) }
            return true
        }, callbackTimeout: .seconds(3))
        do {
            _ = try await oauth.authorize()
            XCTFail("Authorization denial reported success")
        } catch {
            XCTAssertEqual(error as? DesktopAccountError, .authorizationDenied)
        }
        let response = try await callback?.value
        XCTAssertEqual(response?.0, 200)
        XCTAssertTrue(response?.1.contains("已取消授权") == true)
        XCTAssertFalse(response?.1.contains("授权成功") == true)
    }

    @MainActor
    func testExchangeRejectsMissingScopeAndNeverRetries() async throws {
        for invalidExpiry in [false, true] {
            var callback: Task<(Int, String), Error>?
            var exchanges = 0
            let http = AccountHTTP { request in
                exchanges += 1
                return invalidExpiry ? self.tokenResponse(request, expiry: 0)
                    : self.tokenResponse(request, scope: "profile:read usage:read api_key:read")
            }
            let oauth = AccountOAuth(http: http, openBrowser: { url in
                let query = self.fields(URLComponents(url: url, resolvingAgainstBaseURL: false)!)
                let target = self.callback(URL(string: query["redirect_uri"]!)!, state: query["state"]!)
                callback = Task { try await self.loopback(target) }
                return true
            }, callbackTimeout: .seconds(3))
            do {
                _ = try await oauth.authorize()
                XCTFail("Invalid exchange returned a PAT")
            } catch {
                XCTAssertEqual(error as? DesktopAccountError, .exchangeUncertain)
                XCTAssertFalse(error.localizedDescription.contains(pat))
            }
            _ = try await callback?.value
            XCTAssertEqual(exchanges, 1)
        }
    }

    @MainActor
    func testWorkKeyUsesItsOwnBrowserIntentAndRejectsAMismatchedReceipt() async throws {
        let requestID = String(repeating: "r", count: 43)
        let tenantID = UUID().uuidString.lowercased()
        let memberID = UUID().uuidString.lowercased()
        let keyID = UUID().uuidString.lowercased()
        let version = String(repeating: "a", count: 32)
        let secret = "sk-" + String(repeating: "f", count: 48)
        let identity = WorkspaceIdentity(accountID: "123", tenantID: UUID(uuidString: tenantID)!,
                                         memberID: UUID(uuidString: memberID)!, workUserID: "246", version: "1")
        let key = try JSONDecoder().decode(WorkspaceKey.self, from: JSONSerialization.data(withJSONObject: [
            "uuid": keyID, "name": "工作 Key", "group": "auto", "masked_key": "****1234", "enabled": true, "version": version
        ]))
        for (delivery, matches) in [(WorkKeyDelivery.configure, true), (.manualDisplay, true), (.manualDisplay, false)] {
            var creation: [String: String] = [:]
            var calls: [String] = []
            var callback: Task<(Int, String), Error>?
            let destination = "https://beeaicloud.com/desktop/work-key/confirm?request_id=\(requestID)"
            let http = AccountHTTP { request in
                let path = try XCTUnwrap(request.url?.path)
                calls.append(path)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(self.pat)")
                XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
                XCTAssertEqual(request.httpMethod, "POST")
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
                let body: [String: Any]
                if path == "/desktop/v1/work-key-requests" {
                    creation = fields
                    XCTAssertEqual(fields["tenant_id"], tenantID)
                    XCTAssertEqual(fields["key_uuid"], keyID)
                    XCTAssertEqual(fields["key_version"], version)
                    XCTAssertEqual(fields["tool"], "claude")
                    XCTAssertEqual(fields["delivery"], delivery.rawValue)
                    XCTAssertNil(fields["account_id"])
                    XCTAssertNil(fields["work_user_id"])
                    body = ["request_id": requestID, "authorization_url": destination,
                            "expires_at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(60))]
                } else {
                    XCTAssertEqual(path, "/desktop/v1/work-key-requests/\(requestID)/exchange")
                    XCTAssertEqual(fields["code"], self.code)
                    XCTAssertEqual(fields["redirect_uri"], creation["redirect_uri"])
                    let verifier = try XCTUnwrap(fields["code_verifier"])
                    let actual = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
                        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                        .replacingOccurrences(of: "=", with: "")
                    XCTAssertEqual(actual, creation["code_challenge"])
                    body = ["account_id": matches ? "123" : "456", "tenant_id": tenantID,
                            "member_id": memberID, "work_user_id": "246", "version": "1", "key_uuid": keyID,
                            "key_version": version, "tool": "claude", "delivery": delivery.rawValue, "key": secret]
                }
                return (try JSONSerialization.data(withJSONObject: ["success": true, "data": body]),
                        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            let oauth = AccountOAuth(http: http, openBrowser: { url in
                XCTAssertEqual(url.absoluteString, destination)
                let state = creation["state"]!
                let target = self.callback(URL(string: creation["redirect_uri"]!)!, state: state)
                callback = Task { try await self.loopback(target) }
                return true
            }, callbackTimeout: .seconds(3))
            do {
                let received = try await oauth.authorizeWorkKey(api: WorkspaceAPI(http: http), pat: pat,
                                                                identity: identity, source: .existing(key), tool: .claude, delivery: delivery) {}
                XCTAssertTrue(matches)
                XCTAssertTrue(received.secret == secret)
            } catch {
                XCTAssertFalse(matches)
                XCTAssertEqual(error as? WorkspaceError, .exchangeUncertain)
            }
            let callbackStatus = try await callback?.value.0
            XCTAssertEqual(callbackStatus, 200)
            XCTAssertEqual(calls, ["/desktop/v1/work-key-requests", "/desktop/v1/work-key-requests/\(requestID)/exchange"])
        }
    }

    @MainActor
    func testTransportRejectsRedirectAndWrongOriginResponse() async throws {
        let original = try XCTUnwrap(URL(string: "https://api.beeaicloud.com/v1/models"))
        let other = try XCTUnwrap(URL(string: "https://fixture.invalid/v1/models"))
        var request = URLRequest(url: original)
        request.setValue("Bearer " + pat, forHTTPHeaderField: "Authorization")
        request.setValue("fixture_cookie=synthetic", forHTTPHeaderField: "Cookie")
        for (url, status) in [(original, 307), (other, 200)] {
            let transport = AccountHTTP { sanitized in
                XCTAssertEqual(sanitized.url, original)
                XCTAssertNil(sanitized.value(forHTTPHeaderField: "Cookie"))
                XCTAssertFalse(sanitized.httpShouldHandleCookies)
                return (Data(), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            do {
                _ = try await transport.response(to: request)
                XCTFail("Unexpected response accepted")
            } catch {
                XCTAssertEqual(error as? DesktopAccountError, .invalidResponse)
            }
        }
    }

    private func callback(_ redirect: URL, state: String, issuer: String = "https://beeaicloud.com",
                          extra: [URLQueryItem] = [], denial: Bool = false) -> URL {
        var components = URLComponents(url: redirect, resolvingAgainstBaseURL: false)!
        components.queryItems = [.init(name: "state", value: state), .init(name: "iss", value: issuer),
                                 .init(name: denial ? "error" : "code", value: denial ? "access_denied" : code)] + extra
        return components.url!
    }

    private func fields(_ components: URLComponents) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).compactMap { item in
            item.value.map { (item.name, $0) }
        })
    }

    private func tokenResponse(_ request: URLRequest, scope: String = "usage:read api_key:reveal api_key:read profile:read",
                               expiry: Int = 600) -> (Data, HTTPURLResponse) {
        let body = #"{"access_token":"\#(pat)","token_type":"Bearer","expires_in":\#(expiry),"scope":"\#(scope)"}"#
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    private func loopback(_ url: URL) async throws -> (Int, String) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 1
        configuration.timeoutIntervalForResource = 2
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(from: url)
        return (try XCTUnwrap(response as? HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self))
    }
}
