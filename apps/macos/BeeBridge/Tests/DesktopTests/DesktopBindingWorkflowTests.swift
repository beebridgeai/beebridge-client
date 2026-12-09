import Foundation
import XCTest
@testable import BeeBridgeDesktop
#if SWIFT_PACKAGE
import CredentialVault
#endif

@MainActor
final class DesktopBindingWorkflowTests: XCTestCase {
    func testManualBindingAfterLoginUsesFirstUsableKeyInAPIOrderForBothTools() async throws {
        for tool in ClientTool.allCases {
            let fixture = try BindingFixture()
            let store = fixture.store
            defer { store.dismissSheet() }
            let modelIDs = tool == .codex ? ["first-model", "second-model"] : ["messages-model"]
            fixture.reply(keys: [(20, false), (90, true), (42, true)], catalogs: [90: modelIDs])
            try await fixture.start()

            store.retryBinding(tool)
            XCTAssertEqual(store.sheet, .account)
            XCTAssertTrue(fixture.bindingRequests.isEmpty)
            store.connect()
            try await waitUntil { store.sheet == .bind(tool) && !store.busyBinding }
            XCTAssertEqual(store.keys.map(\.id), [20, 90, 42])
            XCTAssertEqual(store.selectedKeyID, 90)
            XCTAssertEqual(store.models, modelIDs)
            XCTAssertEqual(fixture.bindingRequests, ["GET /api/token/", "POST /api/token/90/key", "GET /v1/models"])
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.route.config(tool).path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.recordsURL.path))
            XCTAssertTrue(store.history.isEmpty)
            guard store.selectedKeyID == 90, store.models == modelIDs else { continue }

            store.selectKey(20)
            XCTAssertEqual(store.selectedKeyID, 90)
            if modelIDs.count > 1 {
                XCTAssertEqual(store.selectedModel, "")
                store.confirmBinding(tool)
                XCTAssertEqual(store.sheet, .bind(tool))
                XCTAssertTrue(store.history.isEmpty)
                store.selectedModel = "second-model"
            } else {
                XCTAssertEqual(store.selectedModel, "messages-model")
            }
            store.selectKey(90)
            store.confirmBinding(tool)
            try await waitUntil { store.tools[tool]?.source == .bee }
            let saved = try LocalRecords.load(from: fixture.recordsURL).binding(accountID: 41, tool: tool)
            XCTAssertEqual(saved, ToolBinding(keyID: 90, model: try XCTUnwrap(modelIDs.last)))
            XCTAssertEqual(fixture.bindingRequests, ["GET /api/token/", "POST /api/token/90/key", "GET /v1/models"])
        }
    }

    func testReeditingPreselectsSavedKeyAndValidModelAndSkipsRevokedKey() async throws {
        let fixture = try BindingFixture()
        let store = fixture.store
        defer { store.dismissSheet() }
        let saved = ToolBinding(keyID: 42, model: "saved-model")
        var records = LocalRecords()
        records.remember(accountID: 41, tool: .codex, binding: saved)
        records.remember(accountID: 41, tool: .claude, binding: .init(keyID: 75, model: "claude-model"))
        try records.save(to: fixture.recordsURL)
        try await fixture.start()
        try await fixture.connect()

        fixture.reply(keys: [(90, true), (75, true), (42, true)], catalogs: [42: ["alternate", "saved-model"]])
        store.retryBinding(.codex)
        try await waitUntil { !store.busyBinding }
        XCTAssertEqual(store.selectedKeyID, 42)
        XCTAssertEqual(store.selectedModel, "saved-model")
        XCTAssertEqual(fixture.bindingRequests, ["GET /api/token/", "POST /api/token/42/key", "GET /v1/models"])
        store.dismissSheet()

        fixture.reply(keys: [(90, true), (42, true)], catalogs: [42: ["alternate", "new-model"]])
        store.retryBinding(.codex)
        try await waitUntil { !store.busyBinding }
        XCTAssertEqual(store.selectedKeyID, 42)
        XCTAssertEqual(store.models, ["alternate", "new-model"])
        XCTAssertEqual(store.selectedModel, "")
        store.dismissSheet()

        fixture.reply(keys: [(42, false), (90, true), (75, true)], catalogs: [90: ["fallback-model"]])
        let requestCount = fixture.bindingRequests.count
        store.retryBinding(.codex)
        try await waitUntil { !store.busyBinding }
        XCTAssertEqual(store.selectedKeyID, 90)
        XCTAssertEqual(store.selectedModel, "fallback-model")
        XCTAssertEqual(Array(fixture.bindingRequests.dropFirst(requestCount)),
                       ["GET /api/token/", "POST /api/token/90/key", "GET /v1/models"])
        store.dismissSheet()
        XCTAssertEqual(try LocalRecords.load(from: fixture.recordsURL).binding(accountID: 41, tool: .codex), saved)
    }

    func testRevokedSessionResumesBindingForTheNewAccount() async throws {
        let fixture = try BindingFixture()
        let store = fixture.store
        let account = fixture.account
        defer { store.dismissSheet() }
        var records = LocalRecords()
        records.remember(accountID: 41, tool: .claude, binding: .init(keyID: 42, model: "old-model"))
        records.remember(accountID: 52, tool: .claude, binding: .init(keyID: 75, model: "current-model"))
        records.remember(accountID: 52, tool: .codex, binding: .init(keyID: 90, model: "codex-model"))
        try records.save(to: fixture.recordsURL)
        try await fixture.start()
        try await fixture.connect()
        fixture.reply(keys: [(42, true)], catalogs: [42: ["old-model"]])
        let firstReply = try XCTUnwrap(account.reply)
        account.reply = { request in
            if request.url?.path == "/api/token/42/key" {
                return (401, #"{"success":false,"code":"AUTH_SESSION_REVOKED"}"#)
            }
            return try await firstReply(request)
        }
        store.retryBinding(.claude)
        try await waitUntil { !store.busyBinding }
        XCTAssertEqual(store.sheet, .account)
        XCTAssertTrue(store.needsReconnect)
        XCTAssertNil(store.selectedKeyID)
        XCTAssertTrue(store.models.isEmpty)
        store.confirmBinding(.claude)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.route.config(.claude).path))

        account.token = .init(pat: "nap_" + String(repeating: "q", count: 43), expiresAt: account.token.expiresAt)
        fixture.reply(keys: [(90, true), (42, true), (75, true)], catalogs: [75: ["alternate", "current-model"]])
        let secondReply = try XCTUnwrap(account.reply)
        account.reply = { [unowned account] request in
            if request.url?.path == "/api/user/self" { return account.profile(id: 52, quota: 1000) }
            return try await secondReply(request)
        }
        store.connect()
        try await waitUntil { store.account?.id == 52 && !store.busyAccount && !store.busyBinding }
        XCTAssertEqual(store.sheet, .bind(.claude))
        XCTAssertEqual(store.selectedKeyID, 75)
        XCTAssertEqual(store.selectedModel, "current-model")
        XCTAssertEqual(fixture.bindingRequests, ["GET /api/token/", "POST /api/token/42/key", "GET /api/token/",
                                                 "POST /api/token/75/key", "GET /v1/models"])
    }

    func testManualKeyWinsWhileDefaultModelsAreLoadingForBothTools() async throws {
        for tool in ClientTool.allCases {
            let fixture = try BindingFixture()
            let store = fixture.store
            let config = fixture.route.config(tool)
            let original = Data((tool == .codex ? #"model_provider = "ollama""#
                                 : #"{"env":{"ANTHROPIC_BASE_URL":"https://third-party.invalid"}}"#).utf8)
            try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try original.write(to: config)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
            var finishDefault: CheckedContinuation<Void, Never>?
            var defaultWasCancelled: Bool?
            defer { store.dismissSheet(); finishDefault?.resume() }
            fixture.reply(keys: [(90, true), (42, true)], catalogs: [90: ["late-default"], 42: ["manual-model"]]) { id in
                if id == 90 {
                    await withCheckedContinuation { finishDefault = $0 }
                    defaultWasCancelled = Task.isCancelled
                }
            }
            try await fixture.start()
            try await fixture.connect()
            XCTAssertEqual(store.tools[tool]?.source, .other)

            store.retryBinding(tool)
            try await waitUntil { store.keys.count == 2 }
            XCTAssertEqual(store.selectedKeyID, 90)
            if store.selectedKeyID != 90 { continue }
            try await waitUntil { finishDefault != nil }
            XCTAssertTrue(store.busyBinding)
            store.selectKey(90)
            store.confirmBinding(tool)
            XCTAssertEqual(store.sheet, .bind(tool))
            store.selectKey(42)
            store.selectKey(42)
            store.retryBinding(tool)
            try await waitUntil { !store.busyBinding }
            XCTAssertEqual(store.selectedKeyID, 42)
            XCTAssertEqual(store.models, ["manual-model"])
            XCTAssertEqual(store.selectedModel, "manual-model")
            XCTAssertTrue(store.history.isEmpty)

            finishDefault?.resume()
            finishDefault = nil
            try await waitUntil { defaultWasCancelled != nil }
            XCTAssertEqual(defaultWasCancelled, true)
            XCTAssertEqual(store.selectedKeyID, 42)
            XCTAssertEqual(store.models, ["manual-model"])
            XCTAssertNil(try fixture.account.service.cachedModelKey(accountID: 41, keyID: 90))
            XCTAssertEqual(fixture.bindingRequests, ["GET /api/token/", "POST /api/token/90/key", "GET /v1/models",
                                                     "POST /api/token/42/key", "GET /v1/models"])
            store.dismissSheet()
            XCTAssertEqual(try Data(contentsOf: config), original)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.recordsURL.path))
        }
    }

    func testCancelReeditingKeepsActiveRouteAndSavedBinding() async throws {
        let fixture = try BindingFixture()
        let store = fixture.store
        defer { store.dismissSheet() }
        let saved = ToolBinding(keyID: 42, model: "original-model")
        let settings = fixture.route.config(.claude)
        _ = try await fixture.routes.apply(.claude, model: saved.model, key: "sk-SyntheticOriginal", accountID: 41)
        let originalSettings = try Data(contentsOf: settings)
        var records = LocalRecords()
        records.remember(accountID: 41, tool: .claude, binding: saved)
        try records.save(to: fixture.recordsURL)
        let originalRecords = try Data(contentsOf: fixture.recordsURL)
        fixture.reply(keys: [(42, true), (90, true)], catalogs: [42: ["original-model"], 90: ["replacement"]])
        try await fixture.start()
        try await fixture.connect()
        XCTAssertEqual(store.tools[.claude]?.source, .bee)

        store.retryBinding(.claude)
        try await waitUntil { !store.busyBinding }
        store.selectKey(90)
        try await waitUntil { !store.busyBinding && store.selectedModel == "replacement" }
        store.dismissSheet()
        store.confirmBinding(.claude)
        XCTAssertNil(store.sheet)
        XCTAssertTrue(store.history.isEmpty)
        XCTAssertEqual(try Data(contentsOf: settings), originalSettings)
        XCTAssertEqual(try Data(contentsOf: fixture.recordsURL), originalRecords)
    }

    func testReadbackConflictDoesNotRecordSuccessfulSelection() async throws {
        let route = try ToolRouteFixture()
        let config = route.config(.claude)
        let fixture = try BindingFixture(route: route, checkpoint: { step in
            if step == .verified {
                let text = try String(contentsOf: config, encoding: .utf8)
                try text.replacingOccurrences(of: "chosen-model", with: "external-setting")
                    .write(to: config, atomically: false, encoding: .utf8)
            }
        })
        fixture.reply(keys: [(42, true)], catalogs: [42: ["chosen-model"]])
        try await fixture.start(); try await fixture.connect()
        let store = fixture.store
        store.retryBinding(.claude)
        try await waitUntil { !store.busyBinding && store.selectedModel == "chosen-model" }
        store.confirmBinding(.claude)
        try await waitUntil { store.tools[.claude]?.source == .conflict && store.tools[.claude]?.busy == false }
        XCTAssertEqual(store.sheet, .conflict(.claude))
        XCTAssertTrue(store.history.isEmpty)
        XCTAssertTrue(store.notice?.contains("核对") == true)
        XCTAssertNil(try LocalRecords.load(from: fixture.recordsURL).binding(accountID: 41, tool: .claude))
        store.dismissSheet()
    }

    func testLateCLIProbeCannotOverwriteApplyAndFreshProbeSeesExternalEdit() async throws {
        for tool in ClientTool.allCases {
            let probe = RouteProbeGate(tool: tool)
            defer { probe.release() }
            let fixture = try BindingFixture(inspectRoute: probe.inspect)
            let store = fixture.store
            fixture.reply(keys: [(42, true)], catalogs: [42: ["chosen-model"]])
            try await fixture.start(); try await fixture.connect()
            store.retryBinding(tool)
            try await waitUntil { store.canConfirmBinding(tool) }

            let stale = try await probe.captureNext(in: store)
            XCTAssertEqual(stale.source, .official)
            store.confirmBinding(tool)
            try await waitUntil { store.tools[tool]?.busy == false }
            XCTAssertEqual(store.tools[tool]?.source, .bee)
            XCTAssertEqual(store.tools[tool]?.canRestore, true)
            XCTAssertEqual(store.history.map(\.to), [.bee])

            let config = fixture.route.config(tool)
            let text = try String(contentsOf: config, encoding: .utf8)
            try text.replacingOccurrences(of: "chosen-model", with: "external-setting")
                .write(to: config, atomically: false, encoding: .utf8)
            probe.release()
            let fresh = try await probe.captureNext(in: store)
            XCTAssertEqual(fresh.source, .conflict)
            XCTAssertEqual(store.tools[tool]?.source, .bee)
            XCTAssertEqual(store.tools[tool]?.canRestore, true)
            probe.release()
            try await waitUntil { store.tools[tool]?.source == .conflict }
        }
    }

    func testCodexLauncherOnlyCanPreviewSwitchAndReturnWithoutBeeBridgeLogin() async throws {
        let fixture = try BindingFixture(codexApp: false)
        let store = fixture.store
        let config = fixture.route.config(.codex)
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data("""
        model_provider = 'beebridge'
        model = 'bee-model'
        [model_providers.beebridge]
        base_url = 'https://api.beeaicloud.com/v1'
        env_key = 'BEEBRIDGE_API_KEY'
        """.utf8)
        try original.write(to: config)
        store.start()
        try await waitUntil { store.tools[.codex]?.installed == false }
        XCTAssertEqual(store.codexCLI?.state, .unverified)
        XCTAssertEqual(store.tools[.codex]?.source, .bee)
        store.selectSource(.official, for: .codex)
        XCTAssertEqual(store.sheet, .conflict(.codex))
        guard store.sheet == .conflict(.codex) else { return }
        try await waitUntil { store.canConfirmRestore(.codex) }
        XCTAssertEqual(try Data(contentsOf: config), original)
        store.dismissSheet()
        XCTAssertEqual(try Data(contentsOf: config), original)

        store.selectSource(.official, for: .codex)
        try await waitUntil { store.canConfirmRestore(.codex) }
        XCTAssertEqual(store.restorePreview?.source, .official)
        store.confirmRestore(.codex)
        try await waitUntil { store.sheet == nil && store.tools[.codex]?.busy == false }
        XCTAssertEqual(store.tools[.codex]?.source, .official)
        XCTAssertTrue(store.notice?.contains("自己的") == true)
        XCTAssertEqual(store.codexCLI?.state, .unverified)
        store.openCLI(.codex)
        XCTAssertFalse(store.openingCLIs.contains(.codex))

        store.selectSource(.bee, for: .codex)
        XCTAssertEqual(store.sheet, .conflict(.codex))
        try await waitUntil { store.canConfirmRestore(.codex) }
        XCTAssertEqual(store.restorePreview?.source, .bee)
        store.confirmRestore(.codex)
        try await waitUntil { store.sheet == nil && store.tools[.codex]?.busy == false }
        XCTAssertEqual(store.tools[.codex]?.source, .bee)
        XCTAssertEqual(store.history.map(\.to), [.bee, .official])
        XCTAssertEqual(try Data(contentsOf: config), original)
        XCTAssertTrue(fixture.bindingRequests.isEmpty)
    }

    func testLateClaudeCLIProbeCannotOverwriteThirdPartyOrBeeRestore() async throws {
        for (host, source) in [("third-party.invalid", ToolSource.other), ("api.beeaicloud.com", .bee)] {
            let probe = RouteProbeGate(tool: .claude)
            defer { probe.release() }
            let fixture = try BindingFixture(inspectRoute: probe.inspect)
            let store = fixture.store
            let settings = fixture.route.config(.claude)
            try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let original = Data(#"{"model":"previous","env":{"ANTHROPIC_BASE_URL":"https://\#(host)"}}"#.utf8)
            try original.write(to: settings)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settings.path)
            _ = try await fixture.routes.apply(.claude, model: "applied", key: "sk-SyntheticRoute")
            try await fixture.start()
            store.selectSource(.official, for: .claude)
            try await waitUntil { store.canConfirmRestore(.claude) }
            XCTAssertEqual(store.restorePreview?.source, source)

            let stale = try await probe.captureNext(in: store)
            XCTAssertEqual(stale.source, .bee)
            XCTAssertTrue(stale.canRestore)
            store.confirmRestore(.claude)
            try await waitUntil { store.sheet == nil && store.tools[.claude]?.busy == false }
            XCTAssertEqual(store.tools[.claude]?.source, source)
            XCTAssertEqual(try Data(contentsOf: settings), original)

            probe.release()
            let fresh = try await probe.captureNext(in: store)
            XCTAssertEqual(fresh.source, source)
            XCTAssertEqual(store.tools[.claude]?.source, source)
            XCTAssertEqual(store.tools[.claude]?.canRestore, false)
            XCTAssertNil(store.tools[.claude]?.restoreDestination)
            XCTAssertEqual(store.history.map(\.to), [source])
        }
    }

    func testFailedCLIRestorePublishesReadbackOrUnknownDespiteLateProbe() async throws {
        for readbackFails in [false, true] {
            let probe = RouteProbeGate(tool: .claude)
            defer { probe.release() }
            let route = try ToolRouteFixture()
            _ = try await route.service().apply(.claude, model: "applied", key: "sk-SyntheticRoute")
            let interrupted = RouteProblem("Synthetic interruption after publishing the restore")
            let fixture = try BindingFixture(route: route, checkpoint: { step in
                if step == .verified { throw interrupted }
            }, inspectRoute: probe.inspect)
            let store = fixture.store
            try await fixture.start()
            store.selectSource(.official, for: .claude)
            try await waitUntil { store.canConfirmRestore(.claude) }
            let stale = try await probe.captureNext(in: store)
            XCTAssertEqual(stale.source, .bee)
            probe.rejectNextReadback = readbackFails
            store.confirmRestore(.claude)
            try await waitUntil { store.tools[.claude]?.busy == false }
            let expected: ToolSource = readbackFails ? .unknown : .official
            XCTAssertFalse(FileManager.default.fileExists(atPath: route.config(.claude).path))
            XCTAssertEqual(store.tools[.claude]?.source, expected)
            XCTAssertEqual(store.restoreMessage, interrupted.message)
            XCTAssertNil(store.restorePreview)
            XCTAssertTrue(store.history.isEmpty)

            probe.release()
            let fresh = try await probe.captureNext(in: store)
            XCTAssertEqual(fresh.source, .official)
            XCTAssertEqual(store.tools[.claude]?.source, expected)
            XCTAssertEqual(store.tools[.claude]?.canRestore, false)
            XCTAssertNil(store.tools[.claude]?.restoreDestination)
            if readbackFails { XCTAssertEqual(store.tools[.claude]?.canReactivate, false) }
        }
    }

    func testLateCLIProbeCannotOfferThePreviousAccountsReactivation() async throws {
        let probe = RouteProbeGate(tool: .codex)
        defer { probe.release() }
        let fixture = try BindingFixture(inspectRoute: probe.inspect)
        let store = fixture.store
        _ = try await fixture.routes.apply(.codex, model: "account-41", key: "sk-SyntheticRoute", accountID: 41)
        _ = try await fixture.routes.restore(.codex, accountID: 41)
        try await fixture.start(); try await fixture.connect()
        let eligible = try await probe.captureNext(in: store)
        XCTAssertTrue(eligible.canReactivate)
        probe.release()
        try await waitUntil { store.tools[.codex]?.canReactivate == true }
        let stale = try await probe.captureNext(in: store)
        XCTAssertTrue(stale.canReactivate)

        let account = fixture.account
        account.reply = { [unowned account] request in
            if request.url?.path == "/api/user/self" { return account.profile(id: 52, quota: 1000) }
            return try account.defaultReply(request)
        }
        store.connect()
        try await waitUntil { store.account?.id == 52 && !store.busyAccount }
        XCTAssertEqual(store.tools[.codex]?.canReactivate, false)
        probe.release()
        let fresh = try await probe.captureNext(in: store)
        XCTAssertEqual(fresh.source, .official)
        XCTAssertFalse(fresh.canReactivate)
        XCTAssertEqual(store.tools[.codex]?.source, .official)
        XCTAssertEqual(store.tools[.codex]?.canReactivate, false)
    }

    func testManualBindingRespectsRouteBusyAndConflict() async throws {
        let fixture = try BindingFixture()
        let store = fixture.store
        defer { store.dismissSheet() }
        let settings = fixture.route.config(.claude)
        _ = try await fixture.routes.apply(.claude, model: "original-model", key: "sk-SyntheticOriginal", accountID: 41)
        try await fixture.start()
        try await fixture.connect()

        store.selectSource(.official, for: .claude)
        try await waitUntil { store.canConfirmRestore(.claude) }
        store.confirmRestore(.claude)
        XCTAssertEqual(store.tools[.claude]?.busy, true)
        store.retryBinding(.claude)
        XCTAssertEqual(store.sheet, .conflict(.claude))
        try await waitUntil { store.sheet == nil && store.tools[.claude]?.source == .official && store.tools[.claude]?.busy == false }
        XCTAssertTrue(fixture.bindingRequests.isEmpty)

        _ = try await fixture.routes.apply(.claude, model: "original-model", key: "sk-SyntheticOriginal", accountID: 41)
        let contents = try String(contentsOf: settings, encoding: .utf8)
        try contents.replacingOccurrences(of: "original-model", with: "externally-edited").write(to: settings, atomically: false, encoding: .utf8)
        store.detect()
        try await waitUntil { store.tools[.claude]?.source == .conflict }
        store.retryBinding(.claude)
        XCTAssertEqual(store.sheet, .conflict(.claude))
        XCTAssertTrue(fixture.bindingRequests.isEmpty)
    }
}

@MainActor
private final class BindingFixture {
    let account: AccountFixture
    let route: ToolRouteFixture
    let routes: DesktopRouteService
    let store: DesktopStore
    let recordsURL: URL
    private let installer: InstallerFixture

    init(route suppliedRoute: ToolRouteFixture? = nil, codexApp: Bool = true,
         checkpoint: @escaping @Sendable (RouteCheckpoint) throws -> Void = { _ in },
         inspectRoute: DesktopStore.RouteInspection? = nil) throws {
        account = try AccountFixture()
        route = try suppliedRoute ?? ToolRouteFixture()
        routes = route.service(checkpoint: checkpoint)
        recordsURL = route.home.appendingPathComponent("store/state.json")
        installer = try InstallerFixture()
        if codexApp { try installer.makeApp("Codex.app", identifier: "com.openai.codex") }
        else { try installer.makeCLI(.codex, text: "#!/bin/sh\nexit 99\n") }
        try installer.makeCLI(.claude, text: "Verified CLI fixture")
        var dependencies = installer.dependencies
        dependencies.validateCode = { url, identity, architecture, notarized, run in
            if !codexApp && identity == .codexCLI {
                try await InstallerValidation.code(at: url, identity: identity, architecture: architecture,
                                                   requireNotarization: notarized, run: run)
            }
        }
        dependencies.run = { _ in .init(status: 0, output: Data("2.1.337 (Claude Code)\n".utf8)) }
        let stats = DesktopUsageService(cacheDirectory: nil, now: { Date() }) { _, _ in throw URLError(.notConnectedToInternet) }
        store = DesktopStore(accounts: account.service, routes: routes, installer: DesktopInstaller(dependencies: dependencies),
                             stats: stats, recordsURL: recordsURL, inspectRoute: inspectRoute)
    }

    deinit { installer.remove() }

    var bindingRequests: [String] {
        account.requests.filter { $0.contains("/api/token/") || $0 == "GET /v1/models" }
    }

    func start() async throws {
        store.start()
        try await waitUntil { ClientTool.allCases.allSatisfy { store.tools[$0]?.installed == true } }
    }

    func connect() async throws {
        store.connect()
        try await waitUntil { store.account != nil && !store.busyAccount }
    }

    func reply(keys: [(id: Int64, usable: Bool)], catalogs: [Int64: [String]],
               beforeCatalog: @escaping @MainActor (Int64) async -> Void = { _ in }) {
        let rows = keys.map { id, usable in
            #"{"id":\#(id),"name":"Fixture \#(id)","key":"ABCD**********WXYZ","status":\#(usable ? 1 : 2),"expired_time":-1,"remain_quota":100,"unlimited_quota":true}"#
        }.joined(separator: ",")
        account.reply = { [unowned account] request in
            let path = request.url?.path
            if path == "/api/token" || path == "/api/token/" {
                return (200, #"{"success":true,"data":{"page":1,"page_size":100,"total":\#(keys.count),"items":[\#(rows)]}}"#)
            }
            for (id, catalog) in catalogs {
                let key = "sk-SyntheticBinding\(id)"
                if path == "/api/token/\(id)/key" { return (200, #"{"success":true,"data":{"key":"\#(key)"}}"#) }
                if path == "/v1/models", request.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)" {
                    await beforeCatalog(id)
                    let models = catalog.map { #"{"id":"\#($0)","supported_endpoint_types":["openai-response","anthropic"]}"# }
                        .joined(separator: ",")
                    return (200, #"{"data":[\#(models)]}"#)
                }
            }
            return try account.defaultReply(request)
        }
    }
}

@MainActor
private final class RouteProbeGate {
    private let tool: ClientTool
    private var capture = false
    private var snapshot: RouteSnapshot?
    private var continuation: CheckedContinuation<Void, Never>?
    var rejectNextReadback = false

    init(tool: ClientTool) { self.tool = tool }

    func inspect(_ routes: DesktopRouteService, _ tool: ClientTool, _ accountID: Int64?) async throws -> RouteSnapshot {
        if tool == self.tool && rejectNextReadback {
            rejectNextReadback = false
            throw RouteProblem.io
        }
        let snapshot = try await routes.inspect(tool, accountID: accountID)
        if tool == self.tool && capture {
            capture = false
            self.snapshot = snapshot
            await withCheckedContinuation { continuation = $0 }
        }
        return snapshot
    }

    func captureNext(in store: DesktopStore) async throws -> RouteSnapshot {
        snapshot = nil
        capture = true
        try await waitUntil {
            if self.snapshot == nil { store.detect() }
            return self.snapshot != nil
        }
        return try XCTUnwrap(snapshot)
    }

    func release() {
        capture = false
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    guard condition() else {
        XCTFail("The expected binding state was not reached", file: file, line: line)
        throw URLError(.timedOut)
    }
}
