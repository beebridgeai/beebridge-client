import Foundation
import XCTest
@testable import BeeBridgeDesktop

@MainActor
final class AccountModelDiscoveryTests: XCTestCase {
    private let pricing = #"""
    {
      "success": true,
      "group_ratio": {"public":0.2},
      "supported_endpoint": {
        "openai-response":{"path":"/v1/responses","method":"POST"},
        "anthropic":{"path":"/v1/messages","method":"POST"},
        "openai":{"path":"/v1/chat/completions","method":"POST"},
        "openai-response-compact":{"path":"/v1/responses/compact","method":"POST"}
      },
      "data": [
        {"model_name":"both","supported_endpoint_types":["anthropic","openai-response"],"quota_type":0,"model_ratio":0.5,"completion_ratio":5,"cache_ratio":0.1,"create_cache_ratio":1.25},
        {"model_name":"gpt-responses-looking","supported_endpoint_types":["anthropic"],"model_price":1.25},
        {"model_name":"claude-messages-looking","supported_endpoint_types":["openai-response"],"billing_mode":"tiered_expr","billing_expr":"tier('fixture', 0.2)"},
        {"model_name":"chat","supported_endpoint_types":["openai"],"quota_type":1,"model_price":0},
        {"model_name":"compact","supported_endpoint_types":["openai-response-compact"]},
        {"model_name":"unlisted-by-key","supported_endpoint_types":["openai-response","anthropic"]},
        {"model_name":"series-*","supported_endpoint_types":["openai-response","anthropic"]}
      ]
    }
    """#

    func testSameKeyOffersDifferentToolsOnlyTheirVerifiedIDs() async throws {
        let fixture = try AccountFixture()
        let session = try await fixture.service.connect()
        let ids = ["gpt-responses-looking", "both", "compact", "series-12", "unknown", "chat", "claude-messages-looking", "both"]
        try mockDiscovery(fixture, catalogs: [42: ids, 43: ["chat"]], pricing: .init(status: 200, body: pricing))

        let codex = try await fixture.service.models(session, keyID: 42, tool: .codex)
        let claude = try await fixture.service.models(session, keyID: 42, tool: .claude)
        let otherKey = try await fixture.service.models(session, keyID: 43, tool: .codex)

        XCTAssertEqual(codex, ["both", "claude-messages-looking"])
        XCTAssertEqual(claude, ["gpt-responses-looking", "both"])
        XCTAssertEqual(otherKey, [])
        XCTAssertEqual(Array(fixture.requests.dropFirst(2)), [
            "POST /api/token/42/key", "GET /v1/models", "GET /api/pricing",
            "POST /api/token/42/key", "GET /v1/models", "GET /api/pricing",
            "POST /api/token/43/key", "GET /v1/models", "GET /api/pricing"
        ])
    }

    func testWorkBuddyRequiresTheSelectedKeyAndDoesNotSendAnInferenceRequest() async throws {
        let fixture = try AccountFixture()
        let session = try await fixture.service.connect()
        try mockDiscovery(fixture, catalogs: [42: ["both", "chat", "unknown"]], pricing: .init(status: 200, body: pricing))
        let models = try await fixture.service.workBuddyModels(session, keyID: 42)
        XCTAssertEqual(models, ["chat"])
        XCTAssertEqual(Array(fixture.requests.dropFirst(2)), [
            "POST /api/token/42/key", "GET /v1/models", "GET /api/pricing"
        ])
    }

    func testPrivateGroupKeyDeclaresItsOwnEndpointsWithoutAPricingRequest() async throws {
        let fixture = try AccountFixture()
        let session = try await fixture.service.connect()
        let catalog = #"""
        {"object":"list","data":[
          {"id":"private-messages","supported_endpoint_types":["anthropic"]},
          {"id":"private-both","supported_endpoint_types":["anthropic","openai-response"]},
          {"id":"private-responses","supported_endpoint_types":["openai-response"]},
          {"id":"private-chat","supported_endpoint_types":["openai"]},
          {"id":"private-compact","supported_endpoint_types":["openai-response-compact"]}
        ]}
        """#
        mockDiscovery(fixture, catalogBodies: [42: catalog], pricing: .init(status: 200, body: pricing))

        let codex = try await fixture.service.models(session, keyID: 42, tool: .codex)
        let claude = try await fixture.service.models(session, keyID: 42, tool: .claude)
        XCTAssertEqual(codex, ["private-both", "private-responses"])
        XCTAssertEqual(claude, ["private-messages", "private-both"])
        XCTAssertEqual(Array(fixture.requests.dropFirst(2)), [
            "POST /api/token/42/key", "GET /v1/models", "POST /api/token/42/key", "GET /v1/models"
        ])
    }

    func testPublicFallbackFillsOnlyMissingRowsAndNeverOverridesAKeyDeclaration() async throws {
        let fixture = try AccountFixture()
        let session = try await fixture.service.connect()
        let catalog = #"""
        {"data":[
          {"id":"legacy-both"},
          {"id":"native-responses","supported_endpoint_types":["openai-response"]},
          {"id":"native-messages","supported_endpoint_types":["anthropic"]},
          {"id":"legacy-messages","supported_endpoint_types":null},
          {"id":"native-chat","supported_endpoint_types":["openai"]},
          {"id":"native-empty","supported_endpoint_types":[]},
          {"id":"native-unknown","supported_endpoint_types":["unknown-protocol"]},
          {"id":"duplicate"},
          {"id":"duplicate","supported_endpoint_types":["anthropic"]}
        ]}
        """#
        let publicCatalog = #"""
        {"success":true,"data":[
          {"model_name":"native-responses","supported_endpoint_types":["anthropic"]},
          {"model_name":"native-messages","supported_endpoint_types":["openai-response"]},
          {"model_name":"legacy-messages","supported_endpoint_types":["anthropic"]},
          {"model_name":"legacy-both","supported_endpoint_types":["anthropic","openai-response"]},
          {"model_name":"native-chat","supported_endpoint_types":["openai-response","anthropic"]},
          {"model_name":"native-empty","supported_endpoint_types":["openai-response","anthropic"]},
          {"model_name":"native-unknown","supported_endpoint_types":["openai-response","anthropic"]},
          {"model_name":"duplicate","supported_endpoint_types":["openai-response"]},
          {"model_name":"outside-key","supported_endpoint_types":["openai-response","anthropic"]}
        ]}
        """#
        mockDiscovery(fixture, catalogBodies: [42: catalog], pricing: .init(status: 200, body: publicCatalog))

        let codex = try await fixture.service.models(session, keyID: 42, tool: .codex)
        let claude = try await fixture.service.models(session, keyID: 42, tool: .claude)
        XCTAssertEqual(codex, ["legacy-both", "native-responses"])
        XCTAssertEqual(claude, ["legacy-both", "native-messages", "legacy-messages", "duplicate"])
        XCTAssertEqual(fixture.requests.filter { $0 == "GET /api/pricing" }.count, 2)
    }

    func testFailedPublicFallbackPreservesNativeMatchesAndReportsUnresolvedModels() async throws {
        let fixture = try AccountFixture()
        let session = try await fixture.service.connect()
        let catalog = #"{"data":[{"id":"private","supported_endpoint_types":["openai-response"]},{"id":"legacy"}]}"#
        for reply in [PricingReply(status: nil, body: ""), .init(status: 200, body: "{}"), .init(status: 503, body: "")] {
            mockDiscovery(fixture, catalogBodies: [42: catalog], pricing: reply)
            let codex = try await fixture.service.models(session, keyID: 42, tool: .codex)
            XCTAssertEqual(codex, ["private"])
            await assertPending(fixture, session: session, tool: .claude)
        }
    }

    func testEachCatalogConstrainsItsOwnRouteAndCostDoesNotVerifyCompatibility() async throws {
        let fixture = try AccountFixture()
        let session = try await fixture.service.connect()
        let catalog = #"{"data":[{"id":"private","supported_endpoint_types":["openai-response"]},{"id":"legacy"}]}"#
        let wrongPublicRoute = #"""
        {"success":true,"supported_endpoint":{"openai-response":{"method":"POST","path":"/v1/chat/completions"}},"data":[
          {"model_name":"private","supported_endpoint_types":["anthropic"],"model_price":0},
          {"model_name":"legacy","supported_endpoint_types":["openai-response"],"model_price":0}
        ]}
        """#
        mockDiscovery(fixture, catalogBodies: [42: catalog], pricing: .init(status: 200, body: wrongPublicRoute))
        let codex = try await fixture.service.models(session, keyID: 42, tool: .codex)
        XCTAssertEqual(codex, ["private"])

        let overridingKeyRoute = #"{"supported_endpoint":{"anthropic":{"method":"POST","path":"/v1/messages/count_tokens"}},"data":[{"id":"both"}]}"#
        mockDiscovery(fixture, catalogBodies: [42: overridingKeyRoute], pricing: .init(status: 200, body: pricing))
        await assertPending(fixture, session: session, tool: .claude)
    }

    func testContradictoryKeyMetadataStaysPendingWithoutFallback() async throws {
        let fixture = try AccountFixture()
        let session = try await fixture.service.connect()
        let matchingPrice = #"{"success":true,"data":[{"model_name":"one","supported_endpoint_types":["anthropic","openai-response"]}]}"#
        let cases: [(ClientTool, String)] = [
            (.codex, #"{"supported_endpoint":{"openai-response":{"method":"POST","path":"/v1/responses/compact"}},"data":[{"id":"one","supported_endpoint_types":["openai-response"]}]}"#),
            (.claude, #"{"supported_endpoint":{"anthropic":{"method":"GET","path":"/v1/messages"}},"data":[{"id":"one","supported_endpoint_types":["anthropic"]}]}"#),
            (.codex, #"{"data":[{"id":"one","supported_endpoint_types":["openai-response"]},{"id":"one","supported_endpoint_types":["anthropic"]}]}"#),
            (.claude, #"{"data":[{"id":"one","supported_endpoint_types":"anthropic"}]}"#),
            (.claude, #"{"data":[{"id":"one","supported_endpoint_types":[]}]}"#)
        ]
        for (tool, catalog) in cases {
            mockDiscovery(fixture, catalogBodies: [42: catalog], pricing: .init(status: 200, body: matchingPrice))
            await assertPending(fixture, session: session, tool: tool)
        }
        XCTAssertFalse(fixture.requests.contains("GET /api/pricing"))
        XCTAssertNil(try fixture.service.cachedModelKey(accountID: session.id, keyID: 42))
    }

    func testMissingPricingUnknownProtocolsAndRangeOnlyMetadataStayPending() async throws {
        let fixture = try AccountFixture()
        let session = try await fixture.service.connect()
        let unlisted = #"{"success":true,"data":[{"model_name":"series-*","supported_endpoint_types":["openai-response"]}]}"#
        for response in [
            PricingReply(status: 200, body: unlisted),
            .init(status: 200, body: #"{"success":true,"data":[{"model_name":"series-12"}]}"#),
            .init(status: 200, body: #"{"success":true,"data":[{"model_name":"series-12","supported_endpoint_types":["future-protocol"]}]}"#),
            .init(status: 200, body: #"{"success":true,"data":[{"model_name":"series-12","supported_endpoint_types":[] }]}"#),
            .init(status: 200, body: #"{"success":true,"data":[{"model_name":"series-12","supported_endpoint_types":["openai-response"]},{"model_name":"series-12","supported_endpoint_types":["anthropic"]}]}"#),
            .init(status: 200, body: #"{"success":false,"data":[]}"#),
            .init(status: 200, body: "<html>fixture</html>"),
            .init(status: 503, body: ""),
            .init(status: nil, body: "")
        ] {
            try mockDiscovery(fixture, catalogs: [42: ["series-12"]], pricing: response)
            await assertPending(fixture, session: session, tool: .codex)
            XCTAssertNil(try fixture.service.cachedModelKey(accountID: session.id, keyID: 42))
        }
    }

    func testWrongMethodPathAndMissingMappedEndpointCannotVerifyAModel() async throws {
        let fixture = try AccountFixture()
        let session = try await fixture.service.connect()
        let cases: [(ClientTool, String, String)] = [
            (.codex, "openai-response", #"{"path":"/v1/responses/compact","method":"POST"}"#),
            (.codex, "openai-response", #"{"path":"/v1/responses","method":"GET"}"#),
            (.claude, "anthropic", #"{"path":"/v1/messages/count_tokens","method":"POST"}"#),
            (.claude, "anthropic", #"{"path":"/v1/messages","method":"GET"}"#)
        ]
        for (tool, kind, endpoint) in cases {
            let body = #"{"success":true,"supported_endpoint":{"\#(kind)":\#(endpoint)},"data":[{"model_name":"one","supported_endpoint_types":["\#(kind)"]}]}"#
            try mockDiscovery(fixture, catalogs: [42: ["one"]], pricing: .init(status: 200, body: body))
            await assertPending(fixture, session: session, tool: tool)
        }
        let missing = #"{"success":true,"supported_endpoint":{},"data":[{"model_name":"one","supported_endpoint_types":["anthropic"]}]}"#
        try mockDiscovery(fixture, catalogs: [42: ["one"]], pricing: .init(status: 200, body: missing))
        await assertPending(fixture, session: session, tool: .claude)
    }

    func testEmptyKeyCatalogReturnsNoOptionsWithoutReadingPricing() async throws {
        let fixture = try AccountFixture()
        let session = try await fixture.service.connect()
        try mockDiscovery(fixture, catalogs: [42: []], pricing: .init(status: 503, body: ""))
        let models = try await fixture.service.models(session, keyID: 42, tool: .claude)
        XCTAssertTrue(models.isEmpty)
        XCTAssertEqual(Array(fixture.requests.dropFirst(2)), ["POST /api/token/42/key", "GET /v1/models"])
        XCTAssertNil(try fixture.service.cachedModelKey(accountID: session.id, keyID: 42))
    }

    func testCodexDesktopVerifiesAndCachesKeysForFollowAndExplicitModes() async throws {
        let fixture = try AccountFixture()
        let session = try await fixture.service.connect()
        mockDiscovery(fixture, catalogBodies: [
            41: #"{"data":[]}"#,
            42: #"{"data":[{"id":"legacy-private"},{"id":"native-chat","supported_endpoint_types":["openai"]}]}"#,
            43: #"{"data":[{"id":"native-response","supported_endpoint_types":["openai-response"]},{"id":"native-chat","supported_endpoint_types":["openai"]},{"id":"legacy-response"}]}"#
        ], pricing: .init(status: 200, body: #"{"success":true,"data":[{"model_name":"legacy-response","supported_endpoint_types":["openai-response"]}]}"#))

        let empty = try await fixture.service.codexDesktopModels(session, keyID: 41)
        let unknown = try await fixture.service.codexDesktopModels(session, keyID: 42)
        let verified = try await fixture.service.codexDesktopModels(session, keyID: 43)
        XCTAssertEqual(empty, [])
        XCTAssertEqual(unknown, [])
        XCTAssertEqual(verified, ["native-response", "legacy-response"])
        XCTAssertEqual(fixture.requests.filter { $0 == "GET /api/pricing" }.count, 2)
        for id: Int64 in [41, 42, 43] {
            XCTAssertEqual(try fixture.service.cachedModelKey(accountID: session.id, keyID: id), "sk-SyntheticSelected\(id)")
            XCTAssertNil(try fixture.service.cachedModelKey(accountID: session.id + 1, keyID: id))
        }
    }

    func testCodexDesktopRejectsUnusableOrMalformedSelectedKeyCatalogs() async throws {
        let fixture = try AccountFixture()
        let session = try await fixture.service.connect()
        let key = "sk-SyntheticSelected\(42)"
        let outcomes: [(Int?, String, DesktopAccountError)] = [
            (401, #"{"data":[]}"#, .modelKeyRejected),
            (403, #"{"data":[]}"#, .modelKeyRejected),
            (nil, "", .unavailable),
            (200, #"{"data":[{"id":"chat","supported_endpoint_types":["openai"]}]}"#, .noResponsesModels),
            (200, #"{"supported_endpoint":{"openai-response":{"method":"GET","path":"/v1/responses"}},"data":[{"id":"fixture","supported_endpoint_types":["openai-response"]}]}"#, .noResponsesModels),
            (200, #"{"data":[{"id":"fixture","supported_endpoint_types":"openai-response"}]}"#, .invalidResponse),
            (200, #"{"supported_endpoint":"fixture","data":[]}"#, .invalidResponse),
            (200, #"{"error":{"code":"unauthorized"},"data":[]}"#, .invalidResponse),
            (200, #"{"object":"list"}"#, .invalidResponse)
        ]
        for (status, body, expected) in outcomes {
            fixture.reply = { [unowned fixture] request in
                switch request.url?.path {
                case "/api/token/42/key":
                    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(fixture.token.pat)")
                    return (200, #"{"success":true,"data":{"key":"\#(key)"}}"#)
                case "/v1/models":
                    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(key)")
                    guard let status else { throw URLError(.timedOut) }
                    return (status, body)
                default:
                    XCTFail("Unexpected request outside selected-Key verification")
                    throw URLError(.badURL)
                }
            }
            do {
                _ = try await fixture.service.codexDesktopModels(session, keyID: 42)
                XCTFail("Expected \(expected)")
            } catch {
                XCTAssertEqual(error as? DesktopAccountError, expected)
                XCTAssertFalse(error.localizedDescription.contains(key))
            }
            XCTAssertNil(try fixture.service.cachedModelKey(accountID: session.id, keyID: 42))
        }
    }

    func testPricingCannotSupplyAnUnavailableKeyCatalog() async throws {
        let fixture = try AccountFixture()
        let session = try await fixture.service.connect()
        fixture.reply = { request in
            switch request.url?.path {
            case "/api/token/42/key": return (200, #"{"success":true,"data":{"key":"SyntheticSelected42"}}"#)
            case "/v1/models": return (200, #"{"object":"list"}"#)
            default: XCTFail("Should stop before public pricing"); throw URLError(.badURL)
            }
        }
        do {
            _ = try await fixture.service.models(session, keyID: 42, tool: .claude)
            XCTFail("A missing Key catalog offered models")
        } catch {
            XCTAssertEqual(error as? DesktopAccountError, .invalidResponse)
        }
        XCTAssertEqual(Array(fixture.requests.dropFirst(2)), ["POST /api/token/42/key", "GET /v1/models"])
    }

    private struct PricingReply {
        let status: Int?
        let body: String
    }

    private func mockDiscovery(_ fixture: AccountFixture, catalogs: [Int64: [String]], pricing: PricingReply) throws {
        let catalogBodies = try catalogs.mapValues { ids in
            String(decoding: try JSONEncoder().encode(["data": ids.map { ["id": $0] }]), as: UTF8.self)
        }
        mockDiscovery(fixture, catalogBodies: catalogBodies, pricing: pricing)
    }

    private func mockDiscovery(_ fixture: AccountFixture, catalogBodies: [Int64: String], pricing: PricingReply) {
        fixture.reply = { [unowned fixture] request in
            let url = try XCTUnwrap(request.url)
            if url.path == "/api/pricing" {
                XCTAssertEqual(url.absoluteString, "https://api.beeaicloud.com/api/pricing")
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertNil(request.httpBody)
                XCTAssertNil(request.httpBodyStream)
                for header in ["Authorization", "Cookie", "X-API-Key", "New-Api-User"] {
                    XCTAssertNil(request.value(forHTTPHeaderField: header))
                }
                guard let status = pricing.status else { throw URLError(.notConnectedToInternet) }
                return (status, pricing.body)
            }
            for (id, catalog) in catalogBodies {
                let key = "sk-SyntheticSelected\(id)"
                if url.path == "/api/token/\(id)/key" {
                    XCTAssertEqual(request.httpMethod, "POST")
                    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(fixture.token.pat)")
                    return (200, #"{"success":true,"data":{"key":"\#(key)"}}"#)
                }
                if url.path == "/v1/models", request.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)" {
                    XCTAssertEqual(request.httpMethod, "GET")
                    return (200, catalog)
                }
            }
            XCTFail("Unexpected request outside selected-Key discovery")
            throw URLError(.badURL)
        }
    }

    private func assertPending(_ fixture: AccountFixture, session: AccountConnection, tool: ClientTool,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await fixture.service.models(session, keyID: 42, tool: tool)
            XCTFail("Unverified catalog produced model choices", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? DesktopAccountError, .modelCompatibilityPending(tool), file: file, line: line)
            XCTAssertTrue(error.localizedDescription.contains("待核验"), file: file, line: line)
            XCTAssertFalse((error as? DesktopAccountError)?.requiresReconnect == true, file: file, line: line)
        }
    }
}
