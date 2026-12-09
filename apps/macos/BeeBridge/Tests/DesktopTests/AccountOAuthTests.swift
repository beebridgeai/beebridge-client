import CryptoKit
import Foundation
import XCTest
@testable import BeeBridgeDesktop

final class AccountOAuthTests: XCTestCase {
    private let code = String(repeating: "z", count: 43)
    private let pat = "nap_" + String(repeating: "t", count: 43)

    @MainActor
    func testProductAuthorizationUsesS256AndConsumesOnlyValidCallback() async throws {
        var authorization: [String: String] = [:]
        var exchanges = 0
        var callback: Task<Void, Never>?
        let http = AccountHTTP { request in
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
                        let (status, _) = try await self.loopback(url)
                        XCTAssertEqual(status, 400)
                    }
                    let valid = self.callback(redirect, state: state)
                    let (status, html) = try await self.loopback(valid)
                    XCTAssertEqual(status, 200)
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
        let result = try await oauth.authorize()
        await callback?.value
        XCTAssertEqual(result.pat, pat)
        XCTAssertGreaterThan(result.expiresAt, Date())
        XCTAssertLessThanOrEqual(result.expiresAt.timeIntervalSinceNow, 600)
        XCTAssertEqual(exchanges, 1)
    }

    @MainActor
    func testDenialEndsAuthorizationBeforeExchange() async throws {
        var callback: Task<(Int, String), Error>?
        let oauth = AccountOAuth(http: AccountHTTP { _ in
            XCTFail("Authorization denial attempted token exchange")
            throw URLError(.badURL)
        }, openBrowser: { url in
            let fields = self.fields(URLComponents(url: url, resolvingAgainstBaseURL: false)!)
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
