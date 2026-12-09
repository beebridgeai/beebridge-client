import Foundation
import Security
import XCTest
@testable import BeeBridgeDesktop

final class AccountServiceTests: XCTestCase {
    @MainActor
    func testConnectionAndOfflineRestoreKeepSecretsOutOfSnapshot() async throws {
        let fixture = try AccountFixture()
        fixture.reply = { [unowned fixture] request in
            switch request.url?.path {
            case "/api/user/self":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(fixture.token.pat)")
                return fixture.profile(id: 41, quota: 9_007_199_254_740_993)
            case "/api/status":
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                return (200, #"{"success":true,"data":{"quota_per_unit":"12.34567890123456789"}}"#)
            default:
                XCTFail("Unexpected account endpoint")
                return (400, "")
            }
        }

        let connected = try await fixture.service.connect()
        XCTAssertEqual(connected.id, 41)
        XCTAssertEqual(connected.name, "测试账户 41")
        XCTAssertEqual(connected.quota, 9_007_199_254_740_993)
        XCTAssertEqual(connected.quotaPerUSD, Decimal(string: "12.34567890123456789"))
        XCTAssertFalse(String(reflecting: connected).contains(connected.pat))
        XCTAssertEqual(fixture.requests, ["GET /api/user/self", "GET /api/status"])
        let json = try Data(contentsOf: fixture.snapshotFile.url)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["id", "name", "quota", "quotaPerUSD", "credentialID"])
        XCTAssertFalse(String(decoding: json, as: UTF8.self).contains(connected.pat))
        let permissions = try FileManager.default.attributesOfItem(atPath: fixture.snapshotFile.url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        let restored = try XCTUnwrap(fixture.makeService().restore())
        XCTAssertEqual(restored.pat, connected.pat)
        XCTAssertEqual(restored.expiresAt, connected.expiresAt)
        XCTAssertEqual(restored.quotaPerUSD, connected.quotaPerUSD)
        XCTAssertEqual(fixture.requests.count, 2)
        XCTAssertEqual(fixture.vault.count, 1)
    }

    @MainActor
    func testRefreshFailureRetainsSnapshotAndKnown401RequiresReconnect() async throws {
        let fixture = try AccountFixture()
        let connected = try await fixture.service.connect()
        fixture.reply = { [unowned fixture] request in
            if request.url?.path == "/api/status" { throw URLError(.notConnectedToInternet) }
            return fixture.profile(id: 41, quota: 999)
        }
        await expect(.unavailable) { _ = try await fixture.service.refresh(connected) }
        let file = try XCTUnwrap(fixture.snapshotFile.load())
        XCTAssertEqual(file.quota, connected.quota)
        XCTAssertEqual(file.quotaPerUSD, connected.quotaPerUSD)
        XCTAssertEqual(fixture.requests.suffix(2), ["GET /api/user/self", "GET /api/status"])

        fixture.reply = { _ in (401, "<html>temporary proxy error</html>") }
        await expect(.requestRejected) { _ = try await fixture.service.refresh(connected) }
        fixture.reply = { _ in (401, #"{"success":false,"code":"AUTH_UNAUTHORIZED"}"#) }
        await expect(.invalidPAT) { _ = try await fixture.service.refresh(connected) }
        let count = fixture.requests.count
        await expect(.invalidPAT) { _ = try await fixture.service.keys(connected) }
        XCTAssertEqual(fixture.requests.count, count)
        XCTAssertEqual(try fixture.snapshotFile.load()?.quota, connected.quota)
        XCTAssertTrue(DesktopAccountError.invalidPAT.requiresReconnect)
        XCTAssertFalse(DesktopAccountError.unavailable.requiresReconnect)
    }

    @MainActor
    func testLocallyExpiredPATRestoresMetadataOfflineAndBlocksRequests() async throws {
        let fixture = try AccountFixture()
        let connected = try await fixture.service.connect()
        let snapshot = try XCTUnwrap(fixture.snapshotFile.load())
        try fixture.keychain.savePAT(AccountStoredPAT(token: connected.pat, expiresAt: Date.distantPast),
                                     accountID: snapshot.id, credentialID: snapshot.credentialID)
        let service = fixture.makeService()
        let expired = try XCTUnwrap(service.restore())
        XCTAssertEqual(expired.quota, connected.quota)
        XCTAssertLessThan(expired.expiresAt, Date())
        let count = fixture.requests.count
        await expect(.invalidPAT) { _ = try await service.refresh(expired) }
        XCTAssertEqual(fixture.requests.count, count)
    }

    @MainActor
    func testOnlySelectedKeyIsRevealedAndCachedByOwner() async throws {
        let fixture = try AccountFixture()
        let connected = try await fixture.service.connect()
        let secret = "sk-SyntheticRevealedKey00042"
        fixture.reply = { [unowned fixture] request in
            switch request.url?.path {
            case "/api/token":
                XCTAssertEqual(request.url?.absoluteString.components(separatedBy: "?").first,
                               "https://api.beeaicloud.com/api/token/")
                let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
                let page = items?.first(where: { $0.name == "p" })?.value
                XCTAssertEqual(items?.first(where: { $0.name == "page_size" })?.value, "100")
                if page == "1" {
                    return (200, #"{"success":true,"data":{"page":1,"page_size":100,"total":101,"items":[{"id":42,"name":"Synthetic","key":"ABCD**********WXYZ","status":1,"expired_time":-1,"remain_quota":0,"unlimited_quota":true}]}}"#)
                }
                XCTAssertEqual(page, "2")
                return (200, #"{"success":true,"data":{"page":2,"page_size":100,"total":101,"items":[{"id":43,"name":"\#(secret)","key":"\#(secret)","status":4,"expired_time":-1,"remain_quota":0,"unlimited_quota":false}]}}"#)
            case "/api/token/42/key":
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(fixture.token.pat)")
                return (200, #"{"success":true,"data":{"key":"SyntheticRevealedKey00042"}}"#)
            case "/v1/models":
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(secret)")
                return (200, #"{"object":"list","data":[{"id":"model-b"},{"id":"model-a"},{"id":"model-b"}]}"#)
            case "/api/pricing":
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                return (200, #"{"success":true,"data":[{"model_name":"model-a","supported_endpoint_types":["openai-response"]},{"model_name":"model-b","supported_endpoint_types":["openai-response"]}]}"#)
            default:
                XCTFail("Unexpected request for a Key or model")
                return (400, "")
            }
        }
        let keys = try await fixture.service.keys(connected)
        XCTAssertEqual(keys.map(\.id), [42, 43])
        XCTAssertEqual(keys.map(\.masked), ["ABCD**********WXYZ", "**********"])
        XCTAssertEqual(keys.map(\.usable), [true, false])
        XCTAssertFalse(keys[1].name.contains(secret))
        XCTAssertNil(try fixture.service.cachedModelKey(accountID: 41, keyID: 42))
        XCTAssertEqual(fixture.requests.count, 4)

        let models = try await fixture.service.models(connected, keyID: 42, tool: .codex)
        XCTAssertEqual(models, ["model-b", "model-a"])
        let reopened = fixture.makeService()
        XCTAssertEqual(try reopened.cachedModelKey(accountID: 41, keyID: 42), secret)
        XCTAssertNil(try reopened.cachedModelKey(accountID: 42, keyID: 42))
        XCTAssertNil(try reopened.cachedModelKey(accountID: 41, keyID: 43))
        XCTAssertEqual(fixture.requests.suffix(3), ["POST /api/token/42/key", "GET /v1/models", "GET /api/pricing"])
        XCTAssertEqual(fixture.requests.count, 7)
        let revealed = try await fixture.service.modelKey(connected, keyID: 42)
        XCTAssertEqual(revealed, secret)
        XCTAssertEqual(fixture.requests.count, 8)
        XCTAssertFalse(String(decoding: try Data(contentsOf: fixture.snapshotFile.url), as: UTF8.self).contains(secret))
        try fixture.service.disconnect()
        XCTAssertNil(try reopened.cachedModelKey(accountID: 41, keyID: 42))
        XCTAssertNil(try reopened.restore())
        XCTAssertEqual(fixture.vault.count, 0)
        XCTAssertEqual(fixture.requests.count, 8)
    }

    @MainActor
    func testModelKeyRejectionDoesNotInvalidatePATOrCacheKey() async throws {
        let fixture = try AccountFixture()
        let connected = try await fixture.service.connect()
        fixture.reply = { [unowned fixture] request in
            switch request.url?.path {
            case "/api/token/42/key": return (200, #"{"success":true,"data":{"key":"SyntheticModelKey42"}}"#)
            case "/v1/models": return (401, #"{"success":false,"code":"AUTH_UNAUTHORIZED"}"#)
            default: return try fixture.defaultReply(request)
            }
        }
        await expect(.modelKeyRejected) { _ = try await fixture.service.models(connected, keyID: 42, tool: .codex) }
        XCTAssertFalse(DesktopAccountError.modelKeyRejected.requiresReconnect)
        XCTAssertNil(try fixture.service.cachedModelKey(accountID: connected.id, keyID: 42))
        let fresh = try await fixture.service.refresh(connected)
        XCTAssertEqual(fresh.id, connected.id)
    }

    @MainActor
    func testLateLoginCannotReplaceNewAccountAfterCancellation() async throws {
        let fixture = try AccountFixture()
        let oldReply = AccountGate<AccountOAuthToken>()
        let oldToken = fixture.token
        fixture.authorization = { await oldReply.wait() }
        let old = Task { try await fixture.service.connect() }
        await oldReply.waitForArrival()
        fixture.service.cancel()
        fixture.token = AccountOAuthToken(pat: "nap_" + String(repeating: "q", count: 43), expiresAt: oldToken.expiresAt)
        fixture.authorization = nil
        fixture.reply = { [unowned fixture] request in
            request.url?.path == "/api/user/self" ? fixture.profile(id: 52, quota: 222) : try fixture.defaultReply(request)
        }
        let current = try await fixture.service.connect()
        oldReply.resume(oldToken)
        await expectCancellation { _ = try await old.value }
        XCTAssertEqual(current.id, 52)
        XCTAssertEqual(try fixture.snapshotFile.load()?.id, 52)
        XCTAssertEqual(fixture.requests, ["GET /api/user/self", "GET /api/status"])
        XCTAssertEqual(fixture.vault.count, 1)
    }

    @MainActor
    func testLateRefreshAndModelRepliesDoNotPersistAfterDisconnect() async throws {
        let fixture = try AccountFixture()
        let connected = try await fixture.service.connect()
        let oldProfile = AccountGate<(Int, String)>()
        let oldModels = AccountGate<(Int, String)>()
        fixture.reply = { [unowned fixture] request in
            switch request.url?.path {
            case "/api/user/self": return await oldProfile.wait()
            case "/api/token/42/key": return (200, #"{"success":true,"data":{"key":"SyntheticOldKey42"}}"#)
            case "/v1/models": return await oldModels.wait()
            default: return try fixture.defaultReply(request)
            }
        }
        let refresh = Task { try await fixture.service.refresh(connected) }
        let models = Task { try await fixture.service.models(connected, keyID: 42, tool: .codex) }
        await oldProfile.waitForArrival()
        await oldModels.waitForArrival()
        try fixture.service.disconnect()
        fixture.token = AccountOAuthToken(pat: "nap_" + String(repeating: "q", count: 43), expiresAt: connected.expiresAt)
        fixture.reply = { [unowned fixture] request in
            if request.url?.path == "/api/user/self" { return fixture.profile(id: 52, quota: 2) }
            return try fixture.defaultReply(request)
        }
        let current = try await fixture.service.connect()
        oldProfile.resume((401, #"{"success":false,"code":"AUTH_UNAUTHORIZED"}"#))
        oldModels.resume((200, #"{"data":[{"id":"old-model"}]}"#))
        await expectCancellation { _ = try await refresh.value }
        await expectCancellation { _ = try await models.value }
        XCTAssertEqual(try fixture.snapshotFile.load()?.id, 52)
        XCTAssertNil(try fixture.service.cachedModelKey(accountID: 41, keyID: 42))
        XCTAssertEqual(fixture.vault.count, 1)
        let fresh = try await fixture.service.refresh(current)
        XCTAssertEqual(fresh.quota, 2)
    }

    @MainActor
    func testOutOfOrderRefreshKeepsLatestMetadata() async throws {
        let fixture = try AccountFixture()
        let session = try await fixture.service.connect()
        let delayed = AccountGate<(Int, String)>()
        fixture.reply = { [unowned fixture] request in
            if request.url?.path == "/api/user/self" { return await delayed.wait() }
            return try fixture.defaultReply(request)
        }
        let first = Task { try await fixture.service.refresh(session) }
        await delayed.waitForArrival()
        fixture.reply = { [unowned fixture] request in
            if request.url?.path == "/api/user/self" { return fixture.profile(id: 41, quota: 300) }
            return try fixture.defaultReply(request)
        }
        let newest = try await fixture.service.refresh(session)
        delayed.resume(fixture.profile(id: 41, quota: 100))
        await expectCancellation { _ = try await first.value }
        XCTAssertEqual(newest.quota, 300)
        XCTAssertEqual(try fixture.snapshotFile.load()?.quota, 300)
    }

    @MainActor
    func testFailedSnapshotWriteRollsBackStagedPAT() async throws {
        let fixture = try AccountFixture(blockSnapshotDirectory: true)
        await expect(.localStorage) { _ = try await fixture.service.connect() }
        XCTAssertEqual(fixture.vault.count, 0)
    }

    @MainActor
    private func expect(_ expected: DesktopAccountError, _ body: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected account error", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? DesktopAccountError, expected, file: file, line: line)
        }
    }

    @MainActor
    private func expectCancellation(_ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected stale request cancellation", file: file, line: line)
        } catch {
            XCTAssertTrue(error is CancellationError, file: file, line: line)
        }
    }
}

@MainActor
final class AccountFixture {
    let directory: URL
    let snapshotFile: AccountSnapshotFile
    fileprivate let vault = AccountTestVault()
    var keychain: AccountKeychain { AccountKeychain(operations: vault.operations) }
    var requests = [String]()
    var reply: ((URLRequest) async throws -> (Int, String))?
    var authorization: (() async throws -> AccountOAuthToken)?
    var token = AccountOAuthToken(pat: "nap_" + String(repeating: "p", count: 43), expiresAt: Date().addingTimeInterval(600))
    lazy var service = makeService()

    init(blockSnapshotDirectory: Bool = false) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let parent = directory.appendingPathComponent("app-support")
        snapshotFile = AccountSnapshotFile(url: parent.appendingPathComponent("account.json"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if blockSnapshotDirectory { try Data().write(to: parent) }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func makeService() -> DesktopAccountService {
        let api = AccountAPI(http: AccountHTTP { [unowned self] request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.host, "api.beeaicloud.com")
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? url.path
            requests.append("\(request.httpMethod ?? "") \(path)")
            let (status, body): (Int, String)
            if let reply { (status, body) = try await reply(request) }
            else { (status, body) = try defaultReply(request) }
            return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        })
        return DesktopAccountService(authorize: { [unowned self] in
            if let authorization { return try await authorization() }
            return token
        }, api: api, keychain: keychain, snapshotFile: snapshotFile)
    }

    func defaultReply(_ request: URLRequest) throws -> (Int, String) {
        switch request.url?.path {
        case "/api/user/self": return profile(id: 41, quota: 1000)
        case "/api/status": return (200, #"{"success":true,"data":{"quota_per_unit":500000}}"#)
        case "/api/pricing":
            return (200, #"{"success":true,"data":[{"model_name":"compatible-model","supported_endpoint_types":["openai-response"]}]}"#)
        default: throw URLError(.badURL)
        }
    }

    func profile(id: Int64, quota: Int64) -> (Int, String) {
        (200, #"{"success":true,"data":{"id":\#(id),"username":"fixture","display_name":"测试账户 \#(id)","quota":\#(quota)}}"#)
    }
}

private final class AccountTestVault {
    private var data = [String: [String: Data]]()
    var count: Int { data.values.reduce(0) { $0 + $1.count } }

    var operations: AccountKeychain.Operations {
        AccountKeychain.Operations(copy: { [self] attributes, result in
            guard let value = data[service(attributes)]?[account(attributes) ?? ""] else { return errSecItemNotFound }
            result?.pointee = value as CFData
            return errSecSuccess
        }, update: { [self] attributes, changes in
            let service = service(attributes)
            guard let account = account(attributes), data[service]?[account] != nil else { return errSecItemNotFound }
            data[service]?[account] = dictionary(changes)[kSecValueData] as? Data
            return errSecSuccess
        }, add: { [self] attributes in
            let service = service(attributes)
            guard let account = account(attributes), let value = dictionary(attributes)[kSecValueData] as? Data else {
                return errSecParam
            }
            guard data[service]?[account] == nil else { return errSecDuplicateItem }
            data[service, default: [:]][account] = value
            return errSecSuccess
        }, delete: { [self] attributes in
            let service = service(attributes)
            if let account = account(attributes) {
                return data[service]?.removeValue(forKey: account) == nil ? errSecItemNotFound : errSecSuccess
            }
            return data.removeValue(forKey: service) == nil ? errSecItemNotFound : errSecSuccess
        })
    }

    private func service(_ attributes: CFDictionary) -> String {
        dictionary(attributes)[kSecAttrService] as? String ?? ""
    }

    private func account(_ attributes: CFDictionary) -> String? {
        dictionary(attributes)[kSecAttrAccount] as? String
    }

    private func dictionary(_ attributes: CFDictionary) -> NSDictionary { attributes as NSDictionary }
}

@MainActor
private final class AccountGate<Value> {
    private var waiting: CheckedContinuation<Value, Never>?
    private var arrival: CheckedContinuation<Void, Never>?

    func wait() async -> Value {
        await withCheckedContinuation { continuation in
            waiting = continuation
            arrival?.resume()
            arrival = nil
        }
    }

    func waitForArrival() async {
        guard waiting == nil else { return }
        await withCheckedContinuation { arrival = $0 }
    }

    func resume(_ value: Value) {
        waiting?.resume(returning: value)
        waiting = nil
    }
}
