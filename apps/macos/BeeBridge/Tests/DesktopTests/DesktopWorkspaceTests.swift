import XCTest
@testable import BeeBridgeDesktop

@MainActor
final class DesktopWorkspaceTests: XCTestCase {
    private let personalID: Int64 = 123
    private let tenant = UUID(uuidString: "bb01311f-3825-4f53-bc64-11803cf19a58")!
    private let member = UUID(uuidString: "bb01311f-3825-4f53-bc64-11803cf19a59")!
    private let keyID = UUID(uuidString: "bb01311f-3825-4f53-bc64-11803cf19a60")!
    private var pat: String { "nap_" + String(repeating: "T", count: 43) }

    func testSharedServerFixture() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let file = root.appendingPathComponent("../../../../../docs/fixtures/desktop-workspace.json")
        let sample = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: [String: Any]])
        let api = makeAPI { request in
            (200, try XCTUnwrap(sample[request.url?.lastPathComponent == "keys" ? "keys" : "directory"]))
        }
        let directory = try await api.directory(pat: pat, accountID: 21)
        let team = try XCTUnwrap(directory.items.first)
        let keys = try await api.keys(pat: pat, identity: team.identity(accountID: 21), check: {})
        XCTAssertEqual(keys.items.map(\.maskedKey), ["sk-aaaaaa****aaaa"])
    }

    func testDefaultWorkKeyEligibilityRequiresEmptyPageAndAnExplicitAutoGroup() async throws {
        let sample = try defaultWorkKeyFixture()
        let eligible = try XCTUnwrap(sample["eligible"])
        let created = try XCTUnwrap(sample["created"])
        let identity = try parseIdentity(eligible)
        var response = eligible
        let api = makeAPI { _ in (200, response) }
        let first = try await api.keys(pat: pat, identity: identity) {}
        XCTAssertTrue(first.canCreateDefault)
        XCTAssertTrue(first.items.isEmpty)
        for state in ["available", "disabled", "expired", "exhausted", "revoked", "group_unavailable", "pending", "unavailable", "future_state"] {
            response["default_key_state"] = state
            let keys = try await api.keys(pat: pat, identity: identity) {}
            XCTAssertFalse(keys.canCreateDefault, state)
            XCTAssertNotNil(keys.defaultState?.unavailableMessage, state)
        }
        response = eligible
        response["default_key_state"] = nil
        let legacy = try await api.keys(pat: pat, identity: identity) {}
        XCTAssertNil(legacy.defaultState)
        XCTAssertFalse(legacy.canCreateDefault)
        response = eligible
        response["default_key_group"] = nil
        let missingGroup = try await api.keys(pat: pat, identity: identity) {}
        XCTAssertFalse(missingGroup.canCreateDefault)
        response["default_key_group"] = "other"
        let anotherGroup = try await api.keys(pat: pat, identity: identity) {}
        XCTAssertFalse(anotherGroup.canCreateDefault)
        response = created
        response["default_key_state"] = "eligible"
        let populated = try await api.keys(pat: pat, identity: identity) {}
        XCTAssertFalse(populated.canCreateDefault)
        XCTAssertEqual(populated.items.count, 1)
        response = eligible
        response["total"] = 1
        await expect(.invalidResponse) { _ = try await api.keys(pat: self.pat, identity: identity) {} }
    }

    func testWorkspaceKeyPaginationRejectsIncompleteOrChangingPages() async throws {
        let sample = try defaultWorkKeyFixture()
        let created = try XCTUnwrap(sample["created"])
        let identity = try parseIdentity(created)
        let template = try XCTUnwrap((created["items"] as? [[String: Any]])?.first)
        let rows = (0..<51).map { _ in template.merging(["uuid": UUID().uuidString]) { _, uuid in uuid } }
        var pageOne = created.merging(["items": Array(rows.prefix(50)), "total": 51]) { _, value in value }
        var pageTwo = created.merging(["p": 2, "items": Array(rows.suffix(1)), "total": 51]) { _, value in value }
        let api = makeAPI { request in (200, request.url?.query?.hasPrefix("p=1&") == true ? pageOne : pageTwo) }
        let keys = try await api.keys(pat: pat, identity: identity) {}
        XCTAssertEqual(keys.items.count, 51)

        pageTwo["total"] = 50
        await expect(.invalidResponse) { _ = try await api.keys(pat: self.pat, identity: identity) {} }
        pageTwo["total"] = 51
        pageTwo["items"] = [[String: Any]]()
        await expect(.invalidResponse) { _ = try await api.keys(pat: self.pat, identity: identity) {} }
        pageTwo["items"] = Array(rows.suffix(1))
        pageOne["items"] = Array(rows.prefix(49))
        await expect(.invalidResponse) { _ = try await api.keys(pat: self.pat, identity: identity) {} }
    }

    func testDefaultWorkKeyAuthorizationUsesSharedRequestAndVerifiesTheReturnedKeyAgainstReadback() async throws {
        let sample = try defaultWorkKeyFixture()
        let expected = try XCTUnwrap(sample["request"] as? [String: String])
        let created = try XCTUnwrap(sample["created"])
        let identity = try parseIdentity(created)
        let row = try XCTUnwrap((created["items"] as? [[String: Any]])?.first)
        let keyID = try XCTUnwrap(row["uuid"] as? String)
        let keyVersion = try XCTUnwrap(row["version"] as? String)
        let requestID = String(repeating: "r", count: 43)
        let secret = "sk-" + String(repeating: "m", count: 48)
        var readback = created
        var exchange = created.filter { ["account_id", "tenant_id", "member_id", "work_user_id", "version"].contains($0.key) }
        exchange["key_uuid"] = keyID
        exchange["key_version"] = keyVersion
        exchange["key_source"] = "create_default"
        exchange["tool"] = "codex"
        exchange["delivery"] = "configure"
        exchange["key"] = secret
        var failure: (Int, String)?
        var calls: [String] = []
        let api = makeAPI { request in
            let operation = try XCTUnwrap(request.url?.lastPathComponent)
            calls.append(operation)
            switch operation {
            case "keys": return (200, readback)
            case "work-key-requests":
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
                XCTAssertEqual(payload, expected)
                return (200, ["request_id": requestID, "authorization_url": "https://beeaicloud.com/desktop/work-key/confirm?request_id=" + requestID,
                              "expires_at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(60))])
            case "exchange":
                if let (status, code) = failure { return (status, ["code": code]) }
                return (200, exchange)
            default: throw URLError(.badURL)
            }
        }
        func redeem() async throws -> AuthorizedWorkKey {
            try await api.redeem(pat: pat, requestID: requestID, code: String(repeating: "c", count: 43),
                                 verifier: String(repeating: "v", count: 43), redirectURI: expected["redirect_uri"]!,
                                 identity: identity, source: .createDefault, tool: .codex, delivery: .configure, check: {})
        }
        let request = try await api.create(pat: pat, identity: identity, source: .createDefault, tool: .codex,
                                           delivery: .configure, redirectURI: expected["redirect_uri"]!,
                                           state: expected["state"]!, challenge: expected["code_challenge"]!)
        XCTAssertNotNil(request.verifiedBrowserURL)
        let receipt = try await redeem()
        XCTAssertEqual(receipt.secret, secret)
        XCTAssertEqual(receipt.key.uuid.uuidString.lowercased(), keyID)
        XCTAssertEqual(receipt.key.version, keyVersion)
        XCTAssertEqual(calls, ["work-key-requests", "exchange", "keys"])
        for (field, wrong) in [("uuid", UUID().uuidString), ("name", "自定义 Key"), ("group", "other"),
                               ("version", String(repeating: "a", count: 32))] {
            var unverified = row
            unverified[field] = wrong
            readback["items"] = [unverified]
            await expect(.keyChanged) { _ = try await redeem() }
        }
        readback = created
        readback["account_id"] = "53"
        await expect(.invalidResponse) { _ = try await redeem() }
        readback = created
        readback["member_id"] = UUID().uuidString
        await expect(.invalidResponse) { _ = try await redeem() }
        exchange["key_source"] = nil
        calls.removeAll()
        await expect(.exchangeUncertain) { _ = try await redeem() }
        XCTAssertEqual(calls, ["exchange"])
        for (status, code, error) in [(409, "DESKTOP_WORK_KEY_CHANGED", WorkspaceError.keyChanged), (503, "TENANT_CACHE_PENDING", .cachePending)] {
            failure = (status, code)
            calls.removeAll()
            await expect(error) { _ = try await redeem() }
            XCTAssertEqual(calls, ["exchange"])
        }
    }

    private func defaultWorkKeyFixture() throws -> [String: [String: Any]] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let file = root.appendingPathComponent("../../../../../docs/fixtures/desktop-default-work-key.json")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: [String: Any]])
    }

    private func parseIdentity(_ json: [String: Any]) throws -> WorkspaceIdentity {
        try JSONDecoder().decode(WorkspaceIdentity.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testReadsOnlyMemberSummaryAndValidatesTheResponseIdentity() async throws {
        var responses = 0
        let api = makeAPI { request in
            XCTAssertEqual(request.url?.path, "/desktop/v1/workspaces/\(self.tenant.uuidString.lowercased())/summary")
            XCTAssertEqual(request.url?.query, "days=14")
            responses += 1
            let account = responses == 1 ? String(self.personalID) : "124"
            return (200, self.identityJSON(accountID: account).merging([
                "days": 14, "balance_usd": "241.60000000", "requests": "2548", "spend_usd": NSNull(),
                "series": [["date": "2026-12-21", "requests": "3", "spend_usd": "0.10"]], "models": []
            ]) { _, updated in updated })
        }
        let identity = WorkspaceIdentity(accountID: String(personalID), tenantID: tenant, memberID: member,
                                         workUserID: "246", version: "1")
        let data = try await api.summary(pat: pat, identity: identity, range: .fortnight)
        XCTAssertEqual(data.balanceUSD?.raw, "241.60000000")
        XCTAssertNil(data.spendUSD)
        XCTAssertEqual(data.requests, "2548")
        await expect(.invalidResponse) { _ = try await api.summary(pat: self.pat, identity: identity, range: .fortnight) }
    }

    func testOnlyCodedJSONUnauthorizedRevokesWorkspaceAccess() async {
        let coded = Data(#"{"success":false,"code":"UNAUTHENTICATED"}"#.utf8)
        for (mediaType, body, expected) in [
            ("text/html", Data("<html>Sign in</html>".utf8), WorkspaceError.unavailable),
            ("text/html", coded, .unavailable),
            ("application/json", Data(#"{"success":false,"code":"OTHER"}"#.utf8), .unavailable),
            ("application/json; charset=utf-8", coded, .unauthorized)
        ] {
            let api = WorkspaceAPI(http: AccountHTTP { request in
                (body, HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil,
                                       headerFields: ["Content-Type": mediaType])!)
            })
            await expect(expected) { _ = try await api.directory(pat: self.pat, accountID: self.personalID) }
        }
    }

    func testOnlyExplicitMembershipNotFoundMeansLostMembership() async {
        let identity = WorkspaceIdentity(accountID: String(personalID), tenantID: tenant, memberID: member,
                                         workUserID: "246", version: "1")
        for (code, expected) in [("NOT_FOUND", WorkspaceError.unavailable), ("TENANT_MEMBERSHIP_NOT_FOUND", .membershipLost)] {
            let api = makeAPI { _ in (404, ["code": code]) }
            await expect(expected) { _ = try await api.summary(pat: self.pat, identity: identity, range: .week) }
        }
    }

    func testWorkspaceKeysNeverReadAPersonalKey() async throws {
        let api = makeAPI { request in
            XCTAssertEqual(request.url?.path, "/desktop/v1/workspaces/\(self.tenant.uuidString.lowercased())/keys")
            XCTAssertEqual(request.url?.query, "p=1&page_size=50")
            return (200, self.identityJSON().merging([
                "p": 1, "page_size": 50, "total": 1, "items": [
                    ["uuid": self.keyID.uuidString.lowercased(), "name": "研发", "group": "auto",
                     "masked_key": "****8F2A", "enabled": true, "version": String(repeating: "a", count: 32)]
                ]
            ]) { _, updated in updated })
        }
        let identity = WorkspaceIdentity(accountID: String(personalID), tenantID: tenant, memberID: member,
                                         workUserID: "246", version: "1")
        let keys = try await api.keys(pat: pat, identity: identity) {}
        XCTAssertEqual(keys.items.map(\.uuid), [keyID])
    }

    func testLocalWorkspacePreferenceBelongsToOneAccountAndDecodesLegacyRecords() throws {
        var records = try JSONDecoder().decode(LocalRecords.self, from: Data(#"{"bindings":{},"events":[]}"#.utf8))
        records.preferWorkspace(tenant, accountID: personalID)
        let saved = try JSONDecoder().decode(LocalRecords.self, from: JSONEncoder().encode(records))
        XCTAssertEqual(saved.preferredWorkspace(accountID: personalID), tenant)
        XCTAssertNil(saved.preferredWorkspace(accountID: personalID + 1))
    }

    func testLateSpaceResponseCannotReplaceTheNewSpaceAndRevocationFallsBack() async throws {
        let fixture = try AccountFixture()
        let secondTenant = UUID(uuidString: "bb01311f-3825-4f53-bc64-11803cf19a65")!
        let secondMember = UUID(uuidString: "bb01311f-3825-4f53-bc64-11803cf19a66")!
        var slowResponse: CheckedContinuation<Void, Never>?
        var updatedResponse: CheckedContinuation<Void, Never>?
        defer { slowResponse?.resume(); updatedResponse?.resume() }
        var memberVersion = "1"
        var proxyUnauthorized = false
        var revoked = false
        let http = AccountHTTP { request in
            let path = request.url!.path
            let status: Int
            let json: Data
            switch path {
            case "/desktop/v1/workspaces":
                if proxyUnauthorized {
                    return (Data("<html>Proxy authentication</html>".utf8), HTTPURLResponse(
                        url: request.url!, statusCode: 401, httpVersion: nil, headerFields: ["Content-Type": "text/html"])!)
                }
                let all = [
                    ["tenant_id": self.tenant.uuidString.lowercased(), "name": "工作 A", "role": "admin",
                     "member_id": self.member.uuidString.lowercased(), "work_user_id": "246", "version": "1"],
                    ["tenant_id": secondTenant.uuidString.lowercased(), "name": "工作 B", "role": "member",
                     "member_id": secondMember.uuidString.lowercased(), "work_user_id": "247", "version": memberVersion]
                ]
                status = 200
                json = try JSONSerialization.data(withJSONObject: ["success": true,
                   "data": ["account_id": "123", "work_keys_enabled": true, "items": revoked ? [] : all]])
            case "/desktop/v1/workspaces/\(self.tenant.uuidString.lowercased())/summary":
                await withCheckedContinuation { slowResponse = $0 }
                status = 200
                json = try summaryData(self.identityJSON(), balance: "10.00")
            case "/desktop/v1/workspaces/\(secondTenant.uuidString.lowercased())/summary":
                if revoked {
                    status = 404
                    json = Data(#"{"success":false,"code":"TENANT_MEMBERSHIP_NOT_FOUND"}"#.utf8)
                } else {
                    status = 200
                    var fields = self.identityJSON()
                    fields["tenant_id"] = secondTenant.uuidString.lowercased()
                    fields["member_id"] = secondMember.uuidString.lowercased()
                    fields["work_user_id"] = "247"
                    fields["version"] = memberVersion
                    if memberVersion == "2" {
                        await withCheckedContinuation { updatedResponse = $0 }
                    }
                    json = try summaryData(fields, balance: memberVersion == "1" ? nil : "44.00")
                }
            default:
                let legacy = path == "/api/user/self" ? fixture.profile(id: 123, quota: 1000) : try fixture.defaultReply(request)
                status = legacy.0
                json = Data(legacy.1.utf8)
            }
            return (json, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        let account = DesktopAccountService(authorize: { fixture.token }, api: AccountAPI(http: http),
                                            credentials: fixture.credentials, snapshotFile: fixture.snapshotFile,
                                            workspaceAPI: WorkspaceAPI(http: http))
        let files = try ToolRouteFixture()
        let store = DesktopStore(accounts: account, routes: files.service(), installer: DesktopInstaller(),
                                 stats: DesktopUsageService(cacheDirectory: nil, now: { Date() }) { _, _ in
                                     throw DesktopUsageError.unavailable
                                 }, recordsURL: fixture.directory.appendingPathComponent("state.json"))
        store.connect()
        try await waitFor { store.workspace.items.count == 2 }
        let spaces = store.workspace.items
        store.selectWorkspace(spaces[0])
        try await waitFor { slowResponse != nil }
        store.selectWorkspace(spaces[1])
        try await waitFor { store.workspace.membership?.id == secondTenant }
        XCTAssertNil(store.workspace.active?.summary.balanceUSD)
        XCTAssertGreaterThan(store.account?.balance ?? 0, 0)
        slowResponse?.resume()
        slowResponse = nil
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(store.workspace.membership?.id, secondTenant)
        proxyUnauthorized = true
        store.refreshWorkspaceDirectory()
        try await waitFor { store.workspace.directoryError == .unavailable }
        XCTAssertEqual(store.workspace.membership?.id, secondTenant)
        XCTAssertEqual(store.workspace.items.count, 2)

        proxyUnauthorized = false
        memberVersion = "2"
        store.refreshWorkspaceDirectory()
        try await waitFor { updatedResponse != nil }
        XCTAssertEqual(store.workspace.membership?.id, secondTenant)
        XCTAssertEqual(store.workspace.membership?.version, "1")
        XCTAssertEqual(store.workspace.pending?.version, "2")
        XCTAssertTrue(store.workspace.stale)
        XCTAssertFalse(store.hasWorkBindingTarget)
        updatedResponse?.resume()
        updatedResponse = nil
        try await waitFor { store.workspace.membership?.version == "2" }
        XCTAssertEqual(store.workspace.active?.summary.balanceUSD?.raw, "44.00")
        XCTAssertFalse(store.workspace.stale)

        revoked = true
        store.selectWorkspace(spaces[1], force: true)
        try await waitFor { store.workspace.membership == nil && store.workspace.items.isEmpty }
        XCTAssertEqual(store.workspace.title, "个人空间")
        XCTAssertTrue(store.workspace.message?.contains("成员资格") == true)

        func summaryData(_ identity: [String: Any], balance: String?) throws -> Data {
            var fields = identity
            fields["days"] = 7
            fields["balance_usd"] = balance.map { $0 as Any } ?? NSNull()
            fields["requests"] = "0"
            fields["series"] = []
            fields["models"] = []
            return try JSONSerialization.data(withJSONObject: ["success": true, "data": fields])
        }
    }

    func testDefaultWorkKeyWaitsForCodexReviewAndBrowserThenCanBeDiscardedLocally() async throws {
        let fixture = try DefaultWorkBindingFixture(sample: defaultWorkKeyFixture())
        let store = fixture.store
        let file = fixture.route.config(.codex)
        let original = "model_provider = 'beebridge'\n[model_providers.beebridge]\nbase_url = 'https://api.beeaicloud.com/v1'\nenv_key = 'LEGACY'\n"
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(original.utf8).write(to: file)
        try await startWorkspace(fixture)
        XCTAssertEqual(fixture.keyReads, 0)
        store.openWorkBinding(.codex)
        try await waitFor { store.workBinding?.phase == .choosing }
        XCTAssertTrue(store.workBinding?.source?.createsDefault == true)
        XCTAssertTrue(store.codexBindingPreview?.createsSeparateProvider == true)
        store.authorizeWorkBinding()
        XCTAssertEqual(store.workBinding?.phase, .choosing)
        XCTAssertTrue(fixture.requests.isEmpty)

        store.acceptsSeparateCodexProvider = true
        let edited = Data((original + "# changed during review\n").utf8)
        try edited.write(to: file, options: .atomic)
        store.authorizeWorkBinding()
        try await waitFor { store.workBinding?.phase == .choosing }
        XCTAssertEqual(fixture.browserOpens, 0)
        XCTAssertTrue(fixture.requests.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), edited)
        store.reloadWorkBinding()
        try await waitFor { store.workBinding?.phase == .choosing }
        store.acceptsSeparateCodexProvider = true
        store.authorizeWorkBinding()
        try await waitFor { store.workBinding?.phase == .reviewing }
        XCTAssertTrue(store.canApplyWorkBinding)
        XCTAssertTrue(store.workBinding?.createdDefaultKey == true)
        XCTAssertEqual(store.workBinding?.key?.uuid.uuidString.lowercased(), fixture.createdKeyID)
        XCTAssertEqual(try Data(contentsOf: file), edited)
        XCTAssertEqual(fixture.requests.first?["key_source"], "create_default")
        XCTAssertNil(fixture.requests.first?["key_uuid"])
        XCTAssertEqual(fixture.browserOpens, 1)

        store.dismissSheet()
        XCTAssertEqual(store.notice, "默认工作 Key 已创建，工具仍使用原配置。")
        XCTAssertEqual(try Data(contentsOf: file), edited)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.route.storage.path))
        store.openWorkBinding(.codex)
        try await waitFor { store.workBinding?.phase == .choosing }
        XCTAssertEqual(store.workBinding?.selectedKeyID?.uuidString.lowercased(), fixture.createdKeyID)
        XCTAssertFalse(store.workBinding?.source?.createsDefault == true)
        XCTAssertEqual(fixture.requests.count, 1)
        store.acceptsSeparateCodexProvider = true
        store.authorizeWorkBinding()
        try await waitFor { store.canApplyWorkBinding }
        XCTAssertNil(fixture.requests.last?["key_source"])
        XCTAssertEqual(fixture.requests.last?["key_uuid"], fixture.createdKeyID)
        store.applyWorkBinding()
        try await waitFor { store.workBinding?.phase == .complete }
        XCTAssertEqual(fixture.requests.count, 2)
        XCTAssertEqual(fixture.browserOpens, 2)
        XCTAssertEqual(store.toolAttribution(.codex)?.name, "默认工作 Key")
        let written = try RouteValue.parse(Data(contentsOf: file), for: .codex)
        XCTAssertEqual(try written.value(at: ["model_provider"]), .string("beebridge_desktop"))
        store.dismissSheet()
    }

    func testSeparateWorkBindingChecksTheInheritedModelWithTheAuthorizedKey() async throws {
        for inheritedIsAvailable in [false, true] {
            let fixture = try DefaultWorkBindingFixture(sample: defaultWorkKeyFixture())
            fixture.catalogModels = inheritedIsAvailable ? ["prior-model", "supported-model"] : ["supported-model"]
            let store = fixture.store
            let file = fixture.route.config(.codex)
            let original = "model = 'prior-model' # keep this exact spelling\nmodel_provider = 'beebridge'\n[model_providers.beebridge]\nbase_url = 'https://api.beeaicloud.com/v1'\nenv_key = 'LEGACY'\n"
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(original.utf8).write(to: file)
            try await startWorkspace(fixture)
            store.openWorkBinding(.codex)
            try await waitFor { store.workBinding?.phase == .choosing }
            XCTAssertEqual(store.workBinding?.inheritedCodexModel, "prior-model")
            XCTAssertEqual(store.workBinding?.model, "")
            store.acceptsSeparateCodexProvider = true
            store.authorizeWorkBinding()
            try await waitFor { store.workBinding?.phase == .reviewing }
            if !inheritedIsAvailable {
                XCTAssertFalse(store.canApplyWorkBinding)
                XCTAssertTrue(store.workBinding?.message?.contains("顶层模型") == true)
                store.applyWorkBinding()
                XCTAssertEqual(try Data(contentsOf: file), Data(original.utf8))
                store.chooseWorkModel("supported-model")
            }
            XCTAssertTrue(store.canApplyWorkBinding)
            store.applyWorkBinding()
            try await waitFor { store.workBinding?.phase == .complete }
            let updated = try String(contentsOf: file, encoding: .utf8)
            if inheritedIsAvailable {
                XCTAssertTrue(updated.hasPrefix("model = 'prior-model' # keep this exact spelling\n"))
                let installed = try await fixture.route.service().inspect(.codex, accountID: 21)
                XCTAssertNil(installed.explicitModel)
            } else {
                let document = try RouteValue.parse(Data(updated.utf8), for: .codex)
                XCTAssertEqual(try document.value(at: RoutePolicy.codexModel), .string("supported-model"))
            }
            store.dismissSheet()
        }
    }

    func testManagedSeparateWorkBindingChecksTheModelThatFollowingWillWrite() async throws {
        for (originalModel, appliedModel, expected) in [
            ("original-model", nil as String?, "current-model"),
            ("original-model", "previous-work-model", "original-model"),
            (nil, "previous-work-model", nil)
        ] {
            let fixture = try DefaultWorkBindingFixture(sample: defaultWorkKeyFixture())
            fixture.catalogModels = ["supported-model"]
            let store = fixture.store
            let file = fixture.route.config(.codex)
            let legacy = "model_provider = 'beebridge'\n[model_providers.beebridge]\nbase_url = 'https://api.beeaicloud.com/v1'\nenv_key = 'LEGACY'\n"
            let original = (originalModel.map { "model = '\($0)'\n" } ?? "") + legacy
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(original.utf8).write(to: file)
            let previousWorkspace = ToolKeyAttribution(accountID: 21,
                                                       reference: .workspace(tenantID: UUID(), memberID: UUID(), workUserID: "202", keyID: UUID()),
                                                       name: "原工作 Key", masked: "****0002", workspaceName: "原企业")
            let service = fixture.route.service()
            let preview = try await service.previewCodexBinding()
            _ = try await service.apply(.codex, model: appliedModel, key: "sk-synthetic-fixture-A", accountID: 21,
                                        attribution: previousWorkspace, confirming: preview)
            if appliedModel == nil {
                let current = try String(contentsOf: file, encoding: .utf8)
                try Data(current.replacingOccurrences(of: "'original-model'", with: "'current-model'").utf8).write(to: file)
            }
            let before = try Data(contentsOf: file)
            try await startWorkspace(fixture)
            store.openWorkBinding(.codex)
            try await waitFor { store.workBinding?.phase == .choosing }
            XCTAssertEqual(store.workBinding?.inheritedCodexModel, expected)
            store.authorizeWorkBinding()
            try await waitFor { store.workBinding?.phase == .reviewing }
            store.chooseWorkModel("")
            if expected != nil {
                XCTAssertFalse(store.canApplyWorkBinding)
                store.applyWorkBinding()
                XCTAssertEqual(try Data(contentsOf: file), before)
                store.chooseWorkModel("supported-model")
            }
            XCTAssertTrue(store.canApplyWorkBinding)
            store.applyWorkBinding()
            try await waitFor { store.workBinding?.phase == .complete }
            let document = try RouteValue.parse(Data(contentsOf: file), for: .codex)
            XCTAssertEqual(try document.value(at: RoutePolicy.codexModel)?.string, expected.map { _ in "supported-model" })
            store.dismissSheet()
        }
    }

    func testMultipleWorkKeysRequireAnExplicitChoice() async throws {
        var sample = try defaultWorkKeyFixture()
        var page = try XCTUnwrap(sample["created"])
        let first = try XCTUnwrap((page["items"] as? [[String: Any]])?.first)
        let nextID = UUID()
        let second = first.merging(["uuid": nextID.uuidString, "name": "另一把工作 Key"]) { _, value in value }
        page["items"] = [first, second]
        page["total"] = 2
        sample["eligible"] = page
        let fixture = try DefaultWorkBindingFixture(sample: sample)
        let store = fixture.store
        try await startWorkspace(fixture)
        store.openWorkBinding(.codex)
        try await waitFor { store.workBinding?.phase == .choosing }
        XCTAssertEqual(store.workBinding?.keys.count, 2)
        XCTAssertNil(store.workBinding?.selectedKeyID)
        XCTAssertNil(store.workBinding?.source)
        store.authorizeWorkBinding()
        XCTAssertTrue(fixture.requests.isEmpty)
        store.chooseWorkKey(nextID)
        XCTAssertEqual(store.workBinding?.key?.uuid, nextID)
        store.dismissSheet()
    }

    func testDefaultWorkKeyCachePendingRequiresReadAndChangedAutomaticallyRefreshesOnce() async throws {
        let fixture = try DefaultWorkBindingFixture(sample: defaultWorkKeyFixture())
        let store = fixture.store
        try await startWorkspace(fixture)
        store.openWorkBinding(.codex)
        try await waitFor { store.workBinding?.phase == .choosing }
        fixture.failure = (503, "TENANT_CACHE_PENDING")
        store.authorizeWorkBinding()
        try await waitFor { store.workBinding?.needsKeyReload == true }
        XCTAssertEqual(fixture.keyReads, 1)
        XCTAssertEqual(fixture.requests.count, 1)
        XCTAssertEqual(store.workBinding?.message, WorkspaceError.cachePending.localizedDescription)
        store.authorizeWorkBinding()
        XCTAssertEqual(fixture.requests.count, 1)
        XCTAssertEqual(fixture.keyReads, 1)

        store.reloadWorkBinding()
        try await waitFor { store.workBinding?.phase == .choosing }
        fixture.failure = (409, "DESKTOP_WORK_KEY_CHANGED")
        store.authorizeWorkBinding()
        try await waitFor { store.workBinding?.phase == .choosing && fixture.keyReads == 3 }
        XCTAssertEqual(fixture.requests.count, 2)
        XCTAssertEqual(fixture.browserOpens, 0)
        store.dismissSheet()
    }

    func testClaudeDefaultWorkKeyCanBeExportedWithoutASecretThenShortDisplayed() async throws {
        let fixture = try DefaultWorkBindingFixture(sample: defaultWorkKeyFixture())
        let store = fixture.store
        try await startWorkspace(fixture)
        store.openWorkBinding(.claude)
        try await waitFor { store.workBinding?.phase == .choosing }
        store.useManualWorkImport()
        let exported = try store.workImportProfile()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: exported) as? [String: Any])
        XCTAssertNil(json["inferenceGatewayApiKey"])
        store.didExportWorkProfile()
        XCTAssertTrue(fixture.requests.isEmpty)
        XCTAssertNil(store.displayedWorkKey)
        store.authorizeWorkBinding(delivery: .manualDisplay)
        try await waitFor { store.displayedWorkKey != nil }
        XCTAssertEqual(store.displayedWorkKey, fixture.secret)
        XCTAssertEqual(fixture.requests.first?["delivery"], "manual_display")
        XCTAssertEqual(fixture.requests.first?["key_source"], "create_default")
        XCTAssertNotNil(store.workBinding?.key)
        XCTAssertTrue(store.workBinding?.manualKeyDisplayed == true)
        XCTAssertNil(store.toolAttribution(.claude))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.claudeLibrary.path))
        store.hideDisplayedWorkKey()
        XCTAssertNil(store.displayedWorkKey)
        XCTAssertTrue(store.workBinding?.manualKeyDisplayed == true)
        store.dismissSheet()
    }

    func testAccountRefreshRevocationClearsVisibleKeyAndCancelsCatalogRead() async throws {
        for blockedCatalog in [false, true] {
            let fixture = try DefaultWorkBindingFixture(sample: defaultWorkKeyFixture())
            fixture.blockCatalog = blockedCatalog
            let store = fixture.store
            try await startWorkspace(fixture)
            try await openClaudeWorkImport(store)
            store.authorizeWorkBinding(delivery: .manualDisplay)
            try await waitFor { blockedCatalog ? fixture.catalogStarted : store.displayedWorkKey != nil }
            fixture.revokeProfile = true
            store.refresh()
            try await waitFor { store.needsReconnect }
            XCTAssertNil(store.displayedWorkKey)
            XCTAssertNil(store.workBinding)
            XCTAssertNil(store.sheet)
            XCTAssertTrue(store.workspace.items.isEmpty)
            if blockedCatalog { try await waitFor { fixture.catalogCancelled } }
            store.authorizeWorkBinding(delivery: .manualDisplay)
            XCTAssertEqual(fixture.requests.count, 1)
            XCTAssertEqual(fixture.exchangeCalls, 1)
        }
    }

    func testPATExpiryClearsManualDisplayAndAutomaticReview() async throws {
        for delivery in [WorkKeyDelivery.manualDisplay, .configure] {
            let fixture = try DefaultWorkBindingFixture(sample: defaultWorkKeyFixture(), sessionLifetime: 1.25)
            let store = fixture.store
            try await startWorkspace(fixture)
            if delivery == .manualDisplay {
                try await openClaudeWorkImport(store)
            } else {
                store.openWorkBinding(.codex)
                try await waitFor { store.workBinding?.phase == .choosing }
            }
            store.authorizeWorkBinding(delivery: delivery)
            try await waitFor { delivery == .manualDisplay ? store.displayedWorkKey != nil : store.canApplyWorkBinding }
            try await waitFor { Date() > fixture.account.token.expiresAt && store.displayedWorkKey == nil && !store.canApplyWorkBinding }
            store.applyWorkBinding()
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.route.config(.codex).path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.claudeLibrary.path))
            store.dismissSheet()
        }
    }

    func testAuthorizationTimeoutAndAmbiguousExchangeRequireFreshKeyListBeforeRetry() async throws {
        for existing in [false, true] {
            for timeout in [false, true] {
                var sample = try defaultWorkKeyFixture()
                if existing { sample["eligible"] = sample["created"] }
                let fixture = try DefaultWorkBindingFixture(sample: sample)
                fixture.callbackTimesOut = timeout
                fixture.exchangeFails = !timeout
                let store = fixture.store
                try await startWorkspace(fixture)
                store.openWorkBinding(.codex)
                try await waitFor { store.workBinding?.phase == .choosing }
                store.authorizeWorkBinding()
                try await waitFor { store.workBinding?.needsKeyReload == true }
                if timeout { try await waitFor { fixture.cancelCalls == 1 } }
                XCTAssertEqual(fixture.keyReads, 1)
                XCTAssertEqual(fixture.requests.count, 1)
                XCTAssertEqual(fixture.exchangeCalls, timeout ? 0 : 1)
                store.authorizeWorkBinding()
                XCTAssertEqual(store.workBinding?.phase, .choosing)
                fixture.callbackTimesOut = false
                fixture.exchangeFails = false
                store.reloadWorkBinding()
                try await waitFor { store.workBinding?.phase == .choosing && store.workBinding?.source != nil }
                XCTAssertEqual(fixture.keyReads, 2)
                XCTAssertEqual(fixture.requests.count, 1)
                XCTAssertEqual(store.workBinding?.source?.createsDefault, timeout && !existing)
                store.authorizeWorkBinding()
                try await waitFor { store.workBinding?.phase == .reviewing }
                XCTAssertEqual(fixture.requests.count, 2)
                XCTAssertEqual(fixture.exchangeCalls, timeout ? 1 : 2)
                store.dismissSheet()
            }
        }
    }

    private func openClaudeWorkImport(_ store: DesktopStore) async throws {
        store.openWorkBinding(.claude)
        try await waitFor { store.workBinding?.phase == .choosing }
        store.useManualWorkImport()
        _ = try store.workImportProfile()
        store.didExportWorkProfile()
    }

    private func startWorkspace(_ fixture: DefaultWorkBindingFixture) async throws {
        let store = fixture.store
        store.start()
        try await waitFor { store.tools[.codex]?.installed == true && store.claudeApp.installed == true }
        store.connect()
        try await waitFor { !store.busyAccount && store.workspace.items.count == 1 }
        store.selectWorkspace(try XCTUnwrap(store.workspace.items.first))
        try await waitFor { store.workspace.membership != nil }
    }

    private func waitFor(_ ready: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        if !ready() {
            XCTFail("Workspace fixture did not reach expected state", file: file, line: line)
            throw CancellationError()
        }
    }

    private func identityJSON(accountID: String = "123") -> [String: Any] {
        ["account_id": accountID, "tenant_id": tenant.uuidString.lowercased(), "member_id": member.uuidString.lowercased(),
         "work_user_id": "246", "version": "1"]
    }

    private func makeAPI(_ handle: @escaping (URLRequest) throws -> (Int, [String: Any])) -> WorkspaceAPI {
        WorkspaceAPI(http: AccountHTTP { request in
            let (status, fields) = try handle(request)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(self.pat)")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            let success = (200...299).contains(status)
            var body: [String: Any] = ["success": success]
            if success { body["data"] = fields } else { body["code"] = fields["code"] }
            return (try JSONSerialization.data(withJSONObject: body), HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
        })
    }

    private func expect(_ error: WorkspaceError, operation: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("Expected workspace request to fail", file: file, line: line)
        } catch let actual {
            XCTAssertEqual(actual as? WorkspaceError, error, file: file, line: line)
        }
    }
}

@MainActor
private final class DefaultWorkBindingFixture {
    let account: AccountFixture
    let route: ToolRouteFixture
    let installer: InstallerFixture
    let eligible: [String: Any]
    let created: [String: Any]
    let key: [String: Any]
    let secret = "sk-" + String(repeating: "f", count: 48)
    let requestID = String(repeating: "r", count: 43)
    let createdKeyID: String
    let createdKeyVersion: String
    var claudeLibrary: URL { route.home.appendingPathComponent("claude-library") }
    var failure: (Int, String)?
    var revokeProfile = false
    var blockCatalog = false
    var callbackTimesOut = false
    var exchangeFails = false
    var catalogModels: [String] = []
    private(set) var catalogStarted = false
    private(set) var catalogCancelled = false
    private(set) var exchangeCalls = 0
    private(set) var cancelCalls = 0
    private(set) var requests: [[String: String]] = []
    private(set) var keyReads = 0
    private(set) var browserOpens = 0
    private var issuedKey = false
    private var listener: CallbackListener?
    private let sessionLifetime: TimeInterval

    init(sample: [String: [String: Any]], sessionLifetime: TimeInterval = 600) throws {
        self.sessionLifetime = sessionLifetime
        account = try AccountFixture()
        route = try ToolRouteFixture()
        installer = try InstallerFixture()
        eligible = try XCTUnwrap(sample["eligible"])
        created = try XCTUnwrap(sample["created"])
        key = try XCTUnwrap((created["items"] as? [[String: Any]])?.first)
        createdKeyID = try XCTUnwrap(key["uuid"] as? String)
        createdKeyVersion = try XCTUnwrap(key["version"] as? String)
        try installer.makeApp("Codex.app", identifier: "com.openai.codex")
        try installer.makeApp("Claude.app", identifier: "com.anthropic.claudefordesktop", executable: "Claude")
    }

    deinit { installer.remove() }

    lazy var store: DesktopStore = {
        let http = AccountHTTP { [unowned self] in try await reply(to: $0) }
        let oauth = AccountOAuth(http: http, openBrowser: { [unowned self] in openBrowser($0) }, makeListener: { [unowned self] state, issuer in
            XCTAssertEqual(issuer, "https://beeaicloud.com")
            let callback = CallbackListener(state: state, timesOut: callbackTimesOut)
            listener = callback
            return callback
        })
        let accountService = DesktopAccountService(authorize: { [unowned self] in
            account.token = .init(pat: account.token.pat, expiresAt: Date().addingTimeInterval(sessionLifetime))
            return account.token
        }, api: AccountAPI(http: http),
                                                   credentials: account.credentials, snapshotFile: account.snapshotFile,
                                                   workspaceAPI: WorkspaceAPI(http: http), workKeyOAuth: oauth)
        var dependencies = installer.dependencies
        dependencies.validateCode = { _, _, _, _, _ in }
        return DesktopStore(accounts: accountService, routes: route.service(), installer: .init(dependencies: dependencies),
                            stats: DesktopUsageService(cacheDirectory: nil, now: { Date() }) { _, _ in throw WorkspaceError.unavailable },
                            recordsURL: route.home.appendingPathComponent("state.json"),
                            claudeDesktopLibrary: .init(libraryDirectory: claudeLibrary, stateDirectory: route.home.appendingPathComponent("claude-state")))
    }()

    private func openBrowser(_ url: URL) -> Bool {
        XCTAssertEqual(url.absoluteString, "https://beeaicloud.com/desktop/work-key/confirm?request_id=" + requestID)
        guard let fields = requests.last, let listener else { return false }
        XCTAssertEqual(fields["redirect_uri"], listener.redirectURI.absoluteString)
        XCTAssertEqual(fields["state"], listener.state)
        listener.browserOpened = true
        browserOpens += 1
        return true
    }

    private final class CallbackListener: AccountOAuthCallbackListener {
        let state: String
        let redirectURI = URL(string: "http://127.0.0.1:37723/beebridge/callback")!
        var browserOpened = false
        let timesOut: Bool

        init(state: String, timesOut: Bool) {
            self.state = state
            self.timesOut = timesOut
        }

        func wait(timeout: Duration) async throws -> AccountOAuthLoopback.Callback {
            try Task.checkCancellation()
            XCTAssertTrue(browserOpened)
            if timesOut { throw DesktopAccountError.authorizationTimedOut }
            return .code(String(repeating: "c", count: 43))
        }

        func close() {}
    }

    private func reply(to request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let identity = eligible.filter { ["account_id", "tenant_id", "member_id", "work_user_id", "version"].contains($0.key) }
        func response(_ data: Data, _ status: Int) -> (Data, HTTPURLResponse) {
            (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
        }
        if url.path == "/api/user/self" {
            if revokeProfile { return response(Data(#"{"success":false,"code":"AUTH_SESSION_REVOKED"}"#.utf8), 401) }
            return response(Data(account.profile(id: 21, quota: 1000).1.utf8), 200)
        }
        if url.path == "/v1/models" {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + secret)
            catalogStarted = true
            if blockCatalog {
                do { try await Task.sleep(for: .seconds(20)) }
                catch is CancellationError { catalogCancelled = true; throw CancellationError() }
            }
            let data = catalogModels.map { ["id": $0, "supported_endpoint_types": ["openai-response"]] as [String: Any] }
            return response(try JSONSerialization.data(withJSONObject: ["data": data]), 200)
        }
        if !url.path.hasPrefix("/desktop/v1/") {
            let (status, data) = try account.defaultReply(request)
            return response(Data(data.utf8), status)
        }
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + account.token.pat)
        let operation = url.lastPathComponent
        let fields: [String: Any]
        switch operation {
        case "workspaces":
            let member = identity.merging(["name": "企业 A", "role": "member"]) { _, value in value }
            fields = ["account_id": "21", "work_keys_enabled": true, "items": [member]]
        case "summary":
            fields = identity.merging(["days": 7, "balance_usd": "10.00", "requests": "0", "series": [], "models": []]) { _, value in value }
        case "keys":
            keyReads += 1
            fields = issuedKey ? created : eligible
        case "work-key-requests":
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
            requests.append(body)
            if let (status, code) = failure {
                return response(try JSONSerialization.data(withJSONObject: ["success": false, "code": code]), status)
            }
            fields = ["request_id": requestID, "authorization_url": "https://beeaicloud.com/desktop/work-key/confirm?request_id=" + requestID,
                      "expires_at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(60))]
        case "cancel":
            cancelCalls += 1
            fields = ["cancelled": true]
        case "exchange":
            exchangeCalls += 1
            let prior = try XCTUnwrap(requests.last)
            issuedKey = true
            if exchangeFails { return response(Data(), 502) }
            var receipt = identity.merging(["key_uuid": createdKeyID, "key_version": createdKeyVersion,
                                            "tool": try XCTUnwrap(prior["tool"]), "delivery": try XCTUnwrap(prior["delivery"]),
                                            "key": secret]) { _, value in value }
            receipt["key_source"] = prior["key_source"]
            fields = receipt
        default: throw URLError(.badURL)
        }
        return response(try JSONSerialization.data(withJSONObject: ["success": true, "data": fields]), 200)
    }
}
