import Darwin
import Foundation
#if SWIFT_PACKAGE
import CredentialVault
#endif
import XCTest
@testable import BeeBridgeDesktop

final class ToolRouteTests: XCTestCase {
    private let firstKey = "sk-synthetic-fixture-A"
    private let secondKey = "sk-synthetic-fixture-B"

    func testCodexSwitchAndOfflineRestorePreserveOfficialBytesAndAuth() async throws {
        let fixture = try ToolRouteFixture()
        let auth = fixture.home.appendingPathComponent(".codex/auth.json")
        let config = fixture.config(.codex)
        let original = "# intact\r\nmodel = 'official-model'\r\n[mcp_servers.existing]\r\ncommand = 'safe'\r\n"
        try write(original, to: config, mode: 0o644)
        try write("synthetic-official-login", to: auth)
        let service = fixture.service()
        let before = try await service.inspect(.codex)
        XCTAssertEqual(before.source, .official)
        XCTAssertFalse(before.canRestore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.storage.path))

        let changed = try await service.apply(.codex, model: "bee-model", key: firstKey)
        XCTAssertEqual(changed.source, .bee)
        XCTAssertTrue(changed.canRestore)
        XCTAssertEqual(try permissions(config), 0o644)
        let document = try parse(config, .codex)
        XCTAssertEqual(try document.value(at: ["model_providers", "beebridge", "wire_api"]), .string("responses"))
        XCTAssertEqual(try document.value(at: ["model_providers", "beebridge", "base_url"]), .string("https://api.beeaicloud.com/v1"))
        XCTAssertEqual(try document.value(at: ["mcp_servers", "existing", "command"]), .string("safe"))
        let helperArgs = try document.value(at: ["model_providers", "beebridge", "auth", "args"])
        XCTAssertEqual(firstKeyInFiles(fixture.storage), false)
        XCTAssertFalse(try Data(contentsOf: config).range(of: Data(firstKey.utf8)) != nil)

        let offline = fixture.service()
        let restored = try await offline.restore(.codex)
        XCTAssertEqual(restored.source, .official)
        XCTAssertTrue(restored.canReactivate)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), original)
        XCTAssertEqual(try String(contentsOf: auth, encoding: .utf8), "synthetic-official-login")
        _ = try await offline.reactivate(.codex)
        XCTAssertEqual(try parse(config, .codex).value(at: ["model_providers", "beebridge", "auth", "args"]), helperArgs)
    }

    func testWorkBindingReadbackPreservesBaselineAndRequiresFreshPreview() async throws {
        let fixture = try ToolRouteFixture()
        let service = fixture.service()
        let config = fixture.config(.codex)
        try write("model = 'original'\n", to: config)
        let personal = ToolKeyAttribution(accountID: 41, reference: .personal(id: 1), name: "Personal", masked: "****0001", workspaceName: nil)
        let work = ToolKeyAttribution(accountID: 41,
                                      reference: .workspace(tenantID: UUID(), memberID: UUID(), workUserID: "42", keyID: UUID()),
                                      name: "Work", masked: "****0002", workspaceName: "Workspace")
        let initial = try await service.apply(.codex, model: "reviewed-model", key: firstKey, accountID: 41, attribution: personal)
        XCTAssertEqual(initial.attribution, personal)
        let updated = try await service.apply(.codex, model: initial.explicitModel, key: secondKey, accountID: 41,
                                              attribution: work, expecting: initial.configurationFingerprint)
        XCTAssertEqual(updated.attribution, work)
        XCTAssertEqual(updated.explicitModel, "reviewed-model")
        try await rejects {
            try await service.apply(.codex, model: nil, key: firstKey, accountID: 41,
                                    attribution: personal, expecting: initial.configurationFingerprint)
        }
        let reopened = fixture.service()
        let observed = try await reopened.inspect(.codex, accountID: 41)
        XCTAssertEqual(observed.attribution, work)
        let restored = try await reopened.restore(.codex, accountID: 41)
        XCTAssertNil(restored.attribution)
        XCTAssertFalse(restored.canReactivate)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "model = 'original'\n")
    }

    func testSeparateCodexProviderPreservesLegacyEnvironmentProfileAndMCPAndRestoresOffline() async throws {
        let fixture = try ToolRouteFixture(), config = fixture.config(.codex), service = fixture.service()
        let preserved = """
        [model_providers.beebridge]
        name = 'Local BeeBridge' # original spelling
        base_url = 'https://api.beeaicloud.com/v1'
        wire_api = 'responses'
        env_key = 'OLD_BEEBRIDGE_KEY'
        [profiles.explicit]
        model_provider = 'beebridge'
        [mcp_servers.existing]
        command = '/not-a-test-command'
        """
        let original = "model_provider = 'beebridge' # retained comment\nmodel = 'old-model'\n" + preserved + "\n"
        try write(original, to: config)
        let auth = config.deletingLastPathComponent().appendingPathComponent("auth.json")
        try write("synthetic personal login", to: auth)
        let preview = try await service.previewCodexBinding()
        XCTAssertTrue(preview.createsSeparateProvider)
        XCTAssertEqual(preview.provider, .desktop)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.storage.path))
        try await rejects { try await service.apply(.codex, model: nil, key: firstKey, accountID: 41) }
        try await rejects { try await service.apply(.codex, model: "changed", key: firstKey, accountID: 41, confirming: preview) }
        XCTAssertEqual(try Data(contentsOf: config), Data(original.utf8))

        let changed = try await service.apply(.codex, model: nil, key: firstKey, accountID: 41, confirming: preview)
        XCTAssertEqual(changed.source, .bee)
        XCTAssertTrue(changed.canRestore)
        XCTAssertEqual(changed.restoreDestination, .bee)
        let text = try String(contentsOf: config, encoding: .utf8)
        XCTAssertTrue(text.contains(preserved))
        XCTAssertTrue(text.contains("# retained comment"))
        XCTAssertFalse(text.contains(firstKey))
        XCTAssertFalse(firstKeyInFiles(fixture.storage))
        let document = try parse(config, .codex)
        XCTAssertEqual(try document.value(at: ["model_provider"]), .string("beebridge_desktop"))
        XCTAssertEqual(try document.value(at: CodexProvider.desktop.path + ["name"]), .string("BeeBridge Desktop"))
        XCTAssertEqual(try document.value(at: CodexProvider.desktop.path + ["http_headers", "x-openai-actor-authorization"]),
                       .string("local-image-extension"))
        XCTAssertNil(try document.value(at: CodexProvider.desktop.path + ["model_catalog_url"]))
        XCTAssertNil(try document.value(at: ["model_providers", "http_headers"]))
        XCTAssertEqual(try document.value(at: CodexProvider.desktop.path + ["auth", "command"])?.string,
                       CredentialHelper.location(in: fixture.storage.path, provider: .desktop).path)
        let offline = fixture.service()
        let restore = try await offline.previewRestore(.codex)
        XCTAssertEqual(restore.source, .bee)
        XCTAssertTrue(restore.usesExactBaseline)
        XCTAssertTrue(restore.statusNote?.contains("原凭据") == true)
        XCTAssertTrue(restore.statusNote?.contains("计费钱包归属待核验") == true)
        _ = try await offline.restore(.codex, confirming: restore)
        XCTAssertEqual(try Data(contentsOf: config), Data(original.utf8))
        XCTAssertEqual(try Data(contentsOf: auth), Data("synthetic personal login".utf8))
    }

    func testSeparateCodexProviderNeverReusesOrDeletesABindingReferencedByTheOriginalRoute() async throws {
        let fixture = try ToolRouteFixture(), config = fixture.config(.codex), service = fixture.service()
        _ = try await service.apply(.codex, model: nil, key: firstKey, accountID: 41)
        let oldRoute = try Data(contentsOf: config)
        let old = try parse(config, .codex)
        let oldIDs = try RoutePolicy.referencedCodexBindings(in: old)
        let oldID = try XCTUnwrap(oldIDs.first)
        let oldAccount = oldID.uuidString.lowercased()
        let oldHelper = URL(fileURLWithPath: try XCTUnwrap(old.value(at: CodexProvider.standard.path + ["auth", "command"])?.string))
        let oldHelperBytes = Data("synthetic old executable".utf8)
        try write(oldHelperBytes, to: oldHelper, mode: 0o700)
        _ = try await service.restore(.codex, accountID: 41)
        try write(oldRoute, to: config)

        let preview = try await service.previewCodexBinding()
        _ = try await service.apply(.codex, model: nil, key: firstKey, accountID: 41, confirming: preview)
        let updated = try parse(config, .codex)
        let bindings = try RoutePolicy.referencedCodexBindings(in: updated)
        let desktopID = try XCTUnwrap(bindings.subtracting(oldIDs).first)
        XCTAssertEqual(bindings, [oldID, desktopID])
        XCTAssertEqual(try fixture.vault.access.read(.codexKey, oldAccount), Data(firstKey.utf8))
        XCTAssertEqual(try fixture.vault.access.read(.codexKey, desktopID.uuidString.lowercased()), Data(firstKey.utf8))
        let next = try await service.previewCodexBinding()
        XCTAssertFalse(next.createsSeparateProvider)
        _ = try await service.apply(.codex, model: nil, key: secondKey, accountID: 41, confirming: next)
        XCTAssertNil(try fixture.vault.access.read(.codexKey, desktopID.uuidString.lowercased()))
        XCTAssertEqual(try fixture.vault.access.read(.codexKey, oldAccount), Data(firstKey.utf8))
        _ = try await fixture.service().restore(.codex, accountID: 41)
        XCTAssertEqual(try Data(contentsOf: config), oldRoute)
        XCTAssertEqual(try Data(contentsOf: oldHelper), oldHelperBytes)
    }

    func testCodexKeyRotationRetainsTheBindingReferencedByAnotherManagedBaseline() async throws {
        let fixture = try ToolRouteFixture()
        let rootA = fixture.config(.codex).deletingLastPathComponent()
        let rootB = fixture.home.appendingPathComponent("Copied Codex")
        let configA = fixture.config(.codex)
        let configB = rootB.appendingPathComponent("config.toml")
        let serviceA = fixture.service()
        let serviceB = fixture.service()
        _ = try await serviceA.apply(.codex, model: nil, key: firstKey, accountID: 41)
        let copied = try Data(contentsOf: configA)
        let oldID = try XCTUnwrap(RoutePolicy.referencedCodexBindings(in: parse(configA, .codex)).first)
        try write(copied, to: configB)
        try await serviceB.setContext(.codex, configDirectory: rootB, projectDirectory: nil, profile: nil)
        let preview = try await serviceB.previewCodexBinding()
        let work = ToolKeyAttribution(accountID: 41,
                                      reference: .workspace(tenantID: UUID(), memberID: UUID(), workUserID: "42", keyID: UUID()),
                                      name: "Work", masked: "****0002", workspaceName: "Workspace")
        _ = try await serviceB.apply(.codex, model: nil, key: secondKey, accountID: 41, attribution: work, confirming: preview)
        let idsB = try RoutePolicy.referencedCodexBindings(in: parse(configB, .codex))
        XCTAssertEqual(idsB.count, 2)
        XCTAssertTrue(idsB.contains(oldID))
        let activeID = try XCTUnwrap(idsB.subtracting([oldID]).first)
        XCTAssertEqual(try fixture.vault.access.read(.codexKey, activeID.uuidString.lowercased()), Data(secondKey.utf8))

        let reopenedA = fixture.service()
        try await reopenedA.setContext(.codex, configDirectory: rootA, projectDirectory: nil, profile: nil)
        _ = try await reopenedA.apply(.codex, model: nil, key: secondKey, accountID: 41)
        XCTAssertFalse(try RoutePolicy.referencedCodexBindings(in: parse(configA, .codex)).contains(oldID))
        XCTAssertEqual(try fixture.vault.access.read(.codexKey, oldID.uuidString.lowercased()), Data(firstKey.utf8))
        XCTAssertNotNil(try fixture.vault.access.read(.binding, oldID.uuidString.lowercased()))

        let restore = try await serviceB.previewRestore(.codex)
        let restored = try await serviceB.restore(.codex, confirming: restore, accountID: 41)
        XCTAssertEqual(try Data(contentsOf: configB), copied)
        XCTAssertEqual(try fixture.vault.access.read(.codexKey, oldID.uuidString.lowercased()), Data(firstKey.utf8))
        XCTAssertNil(restored.attribution)
        XCTAssertFalse(restored.canReactivate)
        try await rejects { try await serviceB.reactivate(.codex, accountID: 41) }
    }

    func testConcurrentCodexRotationProtectsTheOtherRootsPendingBaseline() async throws {
        let fixture = try ToolRouteFixture(), configA = fixture.config(.codex), serviceA = fixture.service()
        let rootB = fixture.home.appendingPathComponent("Pending Codex")
        let configB = rootB.appendingPathComponent("config.toml")
        _ = try await serviceA.apply(.codex, model: nil, key: firstKey, accountID: 41)
        let copied = try Data(contentsOf: configA)
        let oldID = try XCTUnwrap(RoutePolicy.referencedCodexBindings(in: parse(configA, .codex)).first)
        try write(copied, to: configB)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let switching = fixture.service { checkpoint in
            if checkpoint == .replaced {
                entered.signal()
                guard release.wait(timeout: .now() + 3) == .success else { throw TestFault.fixture }
                throw TestFault.interrupted
            }
        }
        try await switching.setContext(.codex, configDirectory: rootB, projectDirectory: nil, profile: nil)
        let preview = try await switching.previewCodexBinding()
        let key = secondKey
        let attempt = Task.detached { try await switching.apply(.codex, model: nil, key: key, accountID: 41, confirming: preview) }
        defer { release.signal(); attempt.cancel() }
        let enteredCheckpoint = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: entered.wait(timeout: .now() + 3) == .success) }
        }
        XCTAssertTrue(enteredCheckpoint)
        try await rejects { try await serviceA.apply(.codex, model: nil, key: secondKey, accountID: 41) }
        release.signal()
        do {
            _ = try await attempt.value
            XCTFail("Expected interrupted publication")
        } catch TestFault.interrupted {}

        _ = try await serviceA.apply(.codex, model: nil, key: secondKey, accountID: 41)
        XCTAssertEqual(try fixture.vault.access.read(.codexKey, oldID.uuidString.lowercased()), Data(firstKey.utf8))
        let offline = fixture.service()
        try await offline.setContext(.codex, configDirectory: rootB, projectDirectory: nil, profile: nil)
        let restore = try await offline.previewRestore(.codex)
        _ = try await offline.restore(.codex, confirming: restore)
        XCTAssertEqual(try Data(contentsOf: configB), copied)
    }

    func testSeparateCodexProviderPreflightRejectsConflictsAndFingerprintDrift() async throws {
        let fixture = try ToolRouteFixture(), config = fixture.config(.codex), service = fixture.service()
        let original = "model_provider = 'beebridge'\n[model_providers.beebridge]\nbase_url = 'https://api.beeaicloud.com/v1'\nenv_key = 'ORIGINAL'\n"
        for conflicting in [original + "[model_providers.beebridge_desktop]\nname = 'Already here'\n",
                            original + "[profiles.inherits]\nmodel = 'inherits-provider'\n",
                            original + "[profiles.future]\nmodel_provider = 'beebridge_desktop'\n",
                            original.replacingOccurrences(of: "https://api.beeaicloud.com", with: "https://elsewhere.invalid")] {
            try write(conflicting, to: config)
            try await rejects { try await service.previewCodexBinding() }
            XCTAssertEqual(try Data(contentsOf: config), Data(conflicting.utf8))
        }
        try write(original, to: config)
        let managed = config.deletingLastPathComponent().appendingPathComponent("requirements.toml")
        try write("# managed", to: managed)
        try await rejects { try await service.previewCodexBinding() }
        try FileManager.default.removeItem(at: managed)
        try await rejects { try await fixture.service(environment: ["CODEX_MODEL_PROVIDER": "openai"]).previewCodexBinding() }
        let preview = try await service.previewCodexBinding()
        let modified = original + "# changed after review\n"
        try write(modified, to: config)
        try await rejects { try await service.apply(.codex, model: nil, key: firstKey, confirming: preview) }
        XCTAssertEqual(try Data(contentsOf: config), Data(modified.utf8))
        XCTAssertNil(try fixture.vault.access.read(.journalKey, RouteJournal.scope(path: config.path, tool: .codex)))
    }

    func testSeparateCodexProviderRejectsExternalRouteEditsEvenAfterFreshRestorePreview() async throws {
        let fixture = try ToolRouteFixture(), config = fixture.config(.codex), service = fixture.service()
        let original = "model_provider = 'beebridge'\n[model_providers.beebridge]\nbase_url = 'https://api.beeaicloud.com/v1'\nenv_key = 'ORIGINAL'\n"
        try write(original, to: config)
        let binding = try await service.previewCodexBinding()
        _ = try await service.apply(.codex, model: nil, key: firstKey, confirming: binding)
        let restore = try await service.previewRestore(.codex)
        var document = try parse(config, .codex)
        let baseURL = CodexProvider.desktop.path + ["base_url"]
        try document.set(.string("https://third-party.invalid/v1"), at: baseURL[...])
        let changed = try document.encode(for: .codex)
        try write(changed, to: config)
        try await rejects { try await service.previewRestore(.codex) }
        try await rejects { try await service.restore(.codex, confirming: restore) }
        try await rejects { try await service.restore(.codex) }
        XCTAssertEqual(try Data(contentsOf: config), changed)
        let status = try await service.inspect(.codex)
        XCTAssertEqual(status.source, .conflict)
        XCTAssertFalse(status.canRestore)
    }

    func testSeparateCodexProviderPreflightAcceptsSingleLegacyAuthenticationAndRejectsMixes() async throws {
        let fixture = try ToolRouteFixture(), config = fixture.config(.codex), service = fixture.service()
        let original = "model_provider = 'beebridge'\n[model_providers.beebridge]\nbase_url = 'https://api.beeaicloud.com/v1'\n"
        let envKey = "env_key = 'LEGACY_KEY'\n"
        let helper = "[model_providers.beebridge.auth]\ncommand = '/no-legacy-binary-will-run'\nargs = ['credential', '--id', '\(UUID().uuidString.lowercased())']\n"
        for auth in [envKey, helper, "requires_openai_auth = false\n" + envKey] {
            try write(original + auth, to: config)
            let preview = try await service.previewCodexBinding()
            XCTAssertTrue(preview.createsSeparateProvider)
            XCTAssertEqual(try Data(contentsOf: config), Data((original + auth).utf8))
        }
        for auth in [envKey + helper, "requires_openai_auth = true\n" + helper,
                     "experimental_bearer_token = 'legacy-token'\n" + envKey,
                     "http_headers = { Authorization = 'synthetic' }\n" + envKey] {
            let unsafe = original + auth
            try write(unsafe, to: config)
            try await rejects { try await service.previewCodexBinding() }
            XCTAssertEqual(try Data(contentsOf: config), Data(unsafe.utf8))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.storage.path))
    }

    func testInterruptedSeparateProviderPublicationRetainsAnOfflineRestore() async throws {
        let fixture = try ToolRouteFixture(), config = fixture.config(.codex)
        let original = "model_provider = 'beebridge'\n[model_providers.beebridge]\nbase_url = 'https://api.beeaicloud.com/v1'\nenv_key = 'ORIGINAL'\n"
        try write(original, to: config)
        let interrupted = fixture.service { if $0 == .replaced { throw TestFault.interrupted } }
        let preview = try await interrupted.previewCodexBinding()
        try await rejects { try await interrupted.apply(.codex, model: nil, key: firstKey, confirming: preview) }
        let reopened = fixture.service()
        let observed = try await reopened.inspect(.codex)
        XCTAssertEqual(observed.source, .bee)
        XCTAssertEqual(try parse(config, .codex).value(at: ["model_provider"]), .string("beebridge_desktop"))
        let restore = try await reopened.previewRestore(.codex)
        _ = try await reopened.restore(.codex, confirming: restore)
        XCTAssertEqual(try Data(contentsOf: config), Data(original.utf8))
    }

    func testCodexFollowPreservesModelEditsWhenRefreshingKeysRestoringThirdPartyAndReactivating() async throws {
        let fixture = try ToolRouteFixture(), config = fixture.config(.codex), service = fixture.service()
        let initialModel = "  'model' = 'third-party-initial' # local spelling\r\n"
        let latestModel = "  'model' = 'third-party-current' # edited while following\r\n"
        let provider = "[model_providers.private]\r\nbase_url = 'https://third-party.invalid/v1'\r\n# retain provider comments\r\nretry = 0x10\r\n"
        try write(initialModel + "model_provider = 'private'\r\n" + provider, to: config)
        _ = try await service.apply(.codex, model: nil, key: firstKey, accountID: 41)
        let applied = try String(contentsOf: config, encoding: .utf8)
        XCTAssertTrue(applied.contains(initialModel))
        XCTAssertTrue(applied.contains(provider))
        let current = applied.replacingOccurrences(of: initialModel, with: latestModel)
        try write(current, to: config)

        let offline = fixture.service()
        let inspected = try await offline.inspect(.codex)
        XCTAssertEqual(inspected.source, .bee)
        _ = try await offline.apply(.codex, model: nil, key: secondKey, accountID: 41)
        let preview = try await offline.previewRestore(.codex)
        XCTAssertEqual(preview.source, .other)
        XCTAssertFalse(preview.hasConflicts)
        XCTAssertFalse(preview.changes.contains { $0.field == "model" })
        let restored = try await offline.restore(.codex, confirming: preview, accountID: 41)
        XCTAssertTrue(restored.canReactivate)
        XCTAssertEqual(restored.source, .other)
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8).contains(latestModel))
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8).contains(provider))

        try await rejects { try await offline.reactivate(.codex, accountID: 42) }
        _ = try await offline.reactivate(.codex, accountID: 41)
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8).contains(latestModel))
        XCTAssertFalse(firstKeyInFiles(fixture.storage, containing: secondKey))
    }

    func testCodexExplicitOwnershipCapturesEachTakeoverAndRestoresAnAbsentModel() async throws {
        let fixture = try ToolRouteFixture(), config = fixture.config(.codex), service = fixture.service()
        let model = RoutePolicy.codexModel
        try write("model = 'initial'\n", to: config)
        _ = try await service.apply(.codex, model: nil, key: firstKey)
        func editModel(_ value: RouteValue?) throws {
            var document = try parse(config, .codex)
            try document.set(value, at: model[...])
            try write(try document.encode(for: .codex), to: config)
        }
        try editModel(nil)
        _ = try await service.apply(.codex, model: "managed-first", key: firstKey)
        _ = try await service.apply(.codex, model: "managed-second", key: secondKey)
        _ = try await fixture.service().apply(.codex, model: nil, key: secondKey)
        XCTAssertNil(try parse(config, .codex).value(at: model))
        try editModel(.string("external-after-release"))
        let status = try await service.inspect(.codex)
        XCTAssertEqual(status.source, .bee)
        _ = try await service.apply(.codex, model: "managed-third", key: firstKey)
        _ = try await service.apply(.codex, model: "managed-fourth", key: secondKey)
        let preview = try await fixture.service().previewRestore(.codex)
        XCTAssertEqual(preview.changes.first { $0.field == "model" }?.restored, "external-after-release")
        _ = try await service.restore(.codex, confirming: preview)
        XCTAssertEqual(try parse(config, .codex).value(at: model), .string("external-after-release"))
    }

    func testLegacyCodexJournalRestoresTheModelFromItsOriginalBaseline() async throws {
        let fixture = try ToolRouteFixture(), config = fixture.config(.codex), service = fixture.service()
        let policy = RoutePolicy(tool: .codex), id = UUID()
        let original = Data("model = 'legacy-original'\n".utf8)
        let before = try RouteValue.parse(original, for: .codex)
        let values = try policy.fields(model: "legacy-explicit", key: firstKey, helper: "/synthetic/BeeBridgeCredential", id: id)
        let fields = try zip(policy.ownedPaths, values).map { path, value in
            RouteField(path: path, before: try before.value(at: path), after: value)
        }
        var document = before
        for field in fields { try document.set(field.after, at: field.path[...]) }
        let applied = try document.encode(for: .codex)
        try write(applied, to: config)
        let scope = RouteJournal.scope(path: config.path, tool: .codex)
        let directory = try XCTUnwrap(RouteDirectory.open(fixture.storage.path + "/Routes/" + scope, create: true, privateMode: true))
        let journal = RouteJournal(directory: directory, scope: scope, policy: policy, path: config.path, secrets: fixture.vault.access)
        let pointers = RoutePointers(active: id, baseline: id, activeSelection: id, selections: ["local": id])
        try journal.save(.init(id: id, tool: .codex, path: config.path, kind: .apply,
                               before: .init(original, mode: 0o600), after: .init(applied, mode: 0o600),
                               old: .init(), next: pointers, fields: fields, removedParents: [], newSelectionAccount: "local"))
        try journal.saveState(.init(pointers: pointers), expecting: .missing)
        let selection = id.uuidString.lowercased()
        try fixture.vault.access.add(Data(#"{"model":"legacy-explicit"}"#.utf8), .binding, selection)
        try fixture.vault.access.add(Data(firstKey.utf8), .codexKey, selection)

        let status = try await service.inspect(.codex)
        XCTAssertEqual(status.source, .bee)
        _ = try await service.apply(.codex, model: nil, key: firstKey)
        XCTAssertEqual(try parse(config, .codex).value(at: RoutePolicy.codexModel), .string("legacy-original"))
        _ = try await service.restore(.codex)
        // The legacy writer already reformatted the file. After release, keep the live model spelling.
        XCTAssertEqual(try parse(config, .codex), before)
    }

    func testCodexModelOwnershipTransitionsRecoverAcrossCommitPoints() async throws {
        for stage in RouteCheckpoint.allCases {
            let fixture = try ToolRouteFixture(), config = fixture.config(.codex), service = fixture.service()
            try write("model = 'original'\n", to: config)
            _ = try await service.apply(.codex, model: "original", key: firstKey)
            let interrupted = fixture.service { if $0 == stage { throw TestFault.interrupted } }
            try await rejects { try await interrupted.apply(.codex, model: nil, key: secondKey) }
            let completed = stage == .replaced || stage == .verified
            var doc = try parse(config, .codex)
            if completed {
                try doc.set(.string("external-after-publish"), at: RoutePolicy.codexModel[...])
            } else {
                try doc.set(.bool(true), at: ["feature_flag"][...])
            }
            try write(try doc.encode(for: .codex), to: config)
            let inspected = try await service.inspect(.codex)
            XCTAssertEqual(inspected.source, .bee, stage.rawValue)
            let preview = try await service.previewRestore(.codex)
            XCTAssertFalse(preview.hasConflicts, stage.rawValue)
            _ = try await service.restore(.codex, confirming: preview)
            XCTAssertEqual(try parse(config, .codex).value(at: RoutePolicy.codexModel),
                           .string(completed ? "external-after-publish" : "original"), stage.rawValue)
        }
    }

    func testCodexReconnectDropsOnlyThePreviouslyManagedCatalog() async throws {
        let fixture = try ToolRouteFixture(), config = fixture.config(.codex), service = fixture.service()
        let policy = RoutePolicy(tool: .codex), id = UUID()
        let original = Data("model = 'original'\nmodel_providers.user.model_catalog_url = 'https://example.org/mine'\n".utf8)
        let before = try RouteValue.parse(original, for: .codex)
        let values = try policy.fields(model: nil, key: firstKey, helper: "/synthetic/BeeBridgeCredential", id: id)
        let base = try zip(policy.codexFollowPaths, values.dropFirst()).map { path, value in
            RouteField(path: path, before: try before.value(at: path), after: value)
        }
        let fields = base + [policy.previousCatalog] + policy.codexProviderOptions + RoutePolicy.codexPreferences
        var document = before
        for field in fields { try document.set(field.after, at: field.path[...]) }
        let applied = try RouteValue.editManagedCodexRoute(original, fields: fields, expecting: document)
        try write(applied, to: config)
        let scope = RouteJournal.scope(path: config.path, tool: .codex)
        let directory = try XCTUnwrap(RouteDirectory.open(fixture.storage.path + "/Routes/" + scope, create: true, privateMode: true))
        let journal = RouteJournal(directory: directory, scope: scope, policy: policy, path: config.path, secrets: fixture.vault.access)
        let pointers = RoutePointers(active: id, baseline: id, activeSelection: id, selections: ["local": id], codexModel: .follow)
        try journal.save(.init(id: id, tool: .codex, path: config.path, kind: .apply,
                               before: .init(original, mode: 0o600), after: .init(applied, mode: 0o600),
                               old: .init(), next: pointers, fields: fields, removedParents: [], newSelectionAccount: "local"))
        try journal.saveState(.init(pointers: pointers), expecting: .missing)
        let selection = id.uuidString.lowercased()
        try fixture.vault.access.add(Data(#"{"model":null}"#.utf8), .binding, selection)
        try fixture.vault.access.add(Data(firstKey.utf8), .codexKey, selection)
        _ = try await service.apply(.codex, model: nil, key: firstKey)
        let current = try parse(config, .codex)
        XCTAssertNil(try current.value(at: policy.previousCatalog.path))
        XCTAssertEqual(try current.value(at: ["model_providers", "user", "model_catalog_url"]), .string("https://example.org/mine"))
        _ = try await service.restore(.codex)
        XCTAssertEqual(try parse(config, .codex), before)
    }

    func testCodexAddsMissingOptionsAndKeepsUserOverridesOnRotationAndRestore() async throws {
        let fixture = try ToolRouteFixture(), config = fixture.config(.codex), service = fixture.service()
        let original = "model = 'gpt-6.3-astra'\nreview_model = 'my-review'\nfeatures = { goals = false, other = 1 }\n" +
            "[sandbox_workspace_write]\nnetwork_access = false # keep\n"
        try write(original, to: config)
        _ = try await service.apply(.codex, model: nil, key: firstKey)
        let current = try parse(config, .codex)
        XCTAssertEqual(try current.value(at: ["review_model"]), .string("my-review"))
        XCTAssertEqual(try current.value(at: ["features", "goals"]), .bool(false))
        XCTAssertEqual(try current.value(at: ["features", "image_generation"]), .bool(true))
        XCTAssertEqual(try current.value(at: ["features", "api_key_model_discovery"]), .bool(true))
        XCTAssertEqual(try current.value(at: ["sandbox_workspace_write", "network_access"]), .bool(false))
        XCTAssertEqual(try current.value(at: ["web_search"]), .string("live"))
        let saved = try String(contentsOf: config, encoding: .utf8)
        try write(saved.replacingOccurrences(of: "web_search = \"live\"", with: "web_search = 'cached'"), to: config)
        _ = try await service.apply(.codex, model: nil, key: secondKey)
        _ = try await service.restore(.codex)
        let result = try parse(config, .codex)
        XCTAssertEqual(try result.value(at: ["web_search"]), .string("cached"))
        XCTAssertEqual(try result.value(at: ["features"]), .object(["goals": .bool(false), "other": .number("1")]))
        XCTAssertEqual(try result.value(at: ["model"]), .string("gpt-6.3-astra"))
        XCTAssertNil(try result.value(at: RoutePolicy.codexProvider))
    }

    func testCodexFollowDoesNotWriteModelAndKeepsModelAddedAfterCreatingConfig() async throws {
        let fixture = try ToolRouteFixture(), config = fixture.config(.codex), service = fixture.service()
        _ = try await service.apply(.codex, model: nil, key: firstKey)
        XCTAssertNil(try parse(config, .codex).value(at: RoutePolicy.codexModel))
        let applied = try parse(config, .codex)
        XCTAssertEqual(try applied.value(at: ["review_model"]), .string("gpt-6.2-sol"))
        XCTAssertEqual(try applied.value(at: ["sandbox_workspace_write", "network_access"]), .bool(true))
        XCTAssertEqual(try applied.value(at: ["features", "goals"]), .bool(true))
        XCTAssertEqual(try applied.value(at: RoutePolicy.codexProvider + ["requires_openai_auth"]), .bool(false))
        XCTAssertNil(try applied.value(at: RoutePolicy.codexProvider + ["model_catalog_url"]))
        XCTAssertEqual(try applied.value(at: RoutePolicy.codexProvider + ["http_headers", "x-openai-actor-authorization"]),
                       .string("local-image-extension"))
        let base = try String(contentsOf: config, encoding: .utf8)
        let external = "model = 'user-model' # use this model\n"
        try write(external + base, to: config)
        _ = try await service.restore(.codex)
        XCTAssertEqual(try Data(contentsOf: config), Data(external.utf8))
        _ = try await service.reactivate(.codex)
        XCTAssertEqual(try parse(config, .codex).value(at: RoutePolicy.codexModel), .string("user-model"))
    }

    func testCodexConfigurationFingerprintIncludesLocalEditsAndTheJournal() async throws {
        let fixture = try ToolRouteFixture(), config = fixture.config(.codex), service = fixture.service()
        let initiallyAbsent = try await service.inspect(.codex)
        XCTAssertNotNil(initiallyAbsent.configurationFingerprint)
        let applied = try await service.apply(.codex, model: nil, key: firstKey)
        let inspected = try await fixture.service().inspect(.codex)
        XCTAssertEqual(applied.configurationFingerprint, inspected.configurationFingerprint)
        let restored = try await service.restore(.codex)
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.path))
        XCTAssertNotNil(restored.configurationFingerprint)
        XCTAssertNotEqual(restored.configurationFingerprint, initiallyAbsent.configurationFingerprint)
        let offline = try await fixture.service().inspect(.codex)
        XCTAssertEqual(restored.configurationFingerprint, offline.configurationFingerprint)
        try write("model = 'external'\n", to: config)
        let edited = try await service.inspect(.codex)
        XCTAssertEqual(edited.source, .official)
        XCTAssertNotEqual(edited.configurationFingerprint, offline.configurationFingerprint)
        try write("model = \"unterminated", to: config)
        let invalid = try await service.inspect(.codex)
        XCTAssertNil(invalid.configurationFingerprint)
    }

    func testCodexMetadataOnlyRestoreKeepsFollowModelAndPublishesTheJournal() async throws {
        let fixture = try ToolRouteFixture(), config = fixture.config(.codex), service = fixture.service()
        try write("model = 'initial'\n", to: config)
        _ = try await service.apply(.codex, model: nil, key: firstKey)
        try write("model = 'external' # kept through metadata-only recovery\n", to: config)
        let directory = try XCTUnwrap(RouteDirectory.open(config.deletingLastPathComponent().path))
        let before = try directory.read(config.lastPathComponent)
        let preview = try await service.previewRestore(.codex)
        XCTAssertTrue(preview.endsManagementOnly)
        let interrupted = fixture.service { if $0 == .verified { throw TestFault.interrupted } }
        try await rejects { try await interrupted.restore(.codex, confirming: preview) }
        XCTAssertEqual(try directory.read(config.lastPathComponent), before)
        let recovered = try await service.previewRestore(.codex)
        XCTAssertTrue(recovered.endsManagementOnly)
        let restored = try await service.restore(.codex, confirming: recovered)
        XCTAssertEqual(restored.source, .official)
        XCTAssertTrue(restored.canReactivate)
        XCTAssertEqual(try directory.read(config.lastPathComponent), before)
    }

    func testCodexFollowPreservesInlineDottedAndEmptyProviderLayouts() async throws {
        let layouts = [
            "model_providers = { private = { base_url = 'https://private.invalid/v1', retry = 0x10 } } # inline provider\n",
            "model_providers.'private'.retry = 0x10 # dotted provider\n",
            "model_providers = { } # empty inline provider\n",
            "[model_providers] # empty provider table\n",
            "[model_providers.private] # empty child table\n",
            "[[features.'quoted.key']]\nvalue = { label = 'unrelated', retry = 0x10 } # array of tables\n"
        ]
        for layout in layouts {
            let fixture = try ToolRouteFixture(), config = fixture.config(.codex), service = fixture.service()
            let original = "'model' = 'start' # model formatting\n# unrelated spacing\n" + layout
            let edited = "'model' = 'follow edit' # keep this comment"
            try write(original, to: config)
            _ = try await service.apply(.codex, model: nil, key: firstKey)
            let applied = try String(contentsOf: config, encoding: .utf8)
            if !layout.hasPrefix("model_providers =") { XCTAssertTrue(applied.contains(layout), layout) }
            XCTAssertTrue(applied.contains("'model' = 'start' # model formatting"), layout)
            try write(applied.replacingOccurrences(of: "'model' = 'start' # model formatting", with: edited), to: config)
            _ = try await service.apply(.codex, model: nil, key: secondKey)
            _ = try await service.restore(.codex)
            let restored = try String(contentsOf: config, encoding: .utf8)
            let expected = original.replacingOccurrences(of: "'model' = 'start' # model formatting", with: edited)
            XCTAssertEqual(try RouteValue.parse(Data(restored.utf8), for: .codex),
                           try RouteValue.parse(Data(expected.utf8), for: .codex), layout)
            XCTAssertTrue(restored.contains(edited), layout)
            XCTAssertTrue(restored.contains("# unrelated spacing"), layout)
            XCTAssertTrue(restored.contains(layout), layout)
        }
    }

    func testManagedClaudeCLIDetectionRequiresActiveJournalAndWorksOffline() async throws {
        let fixture = try ToolRouteFixture(), config = fixture.config(.claude), service = fixture.service()
        let original = #"{"env":{"ANTHROPIC_BASE_URL":"https://api.beeaicloud.com","ANTHROPIC_AUTH_TOKEN":"sk-synthetic-previous"}}"#
        try write(original, to: config)
        let unmanaged = try await service.hasManagedClaudeCLI()
        XCTAssertFalse(unmanaged)
        _ = try await service.apply(.claude, model: "fixture-messages", key: firstKey, accountID: 41)
        let offline = fixture.service(environment: ["PATH": ""])
        let managed = try await offline.hasManagedClaudeCLI()
        XCTAssertTrue(managed)
        let managedSettings = config.deletingLastPathComponent().appendingPathComponent("managed-settings.json")
        try write("{}", to: managedSettings)
        let stillManaged = try await offline.hasManagedClaudeCLI()
        XCTAssertTrue(stillManaged)
        try await rejects { try await offline.restoreOptions(.claude) }
        try FileManager.default.removeItem(at: managedSettings)
        let preview = try await offline.previewRestore(.claude)
        _ = try await offline.restore(.claude, confirming: preview)
        let restored = try await offline.hasManagedClaudeCLI()
        XCTAssertFalse(restored)
        XCTAssertEqual(try Data(contentsOf: config), Data(original.utf8))
    }

    func testUnmanagedCodexCanPreviewOfficialDefaultsAndReturnToExistingRoute() async throws {
        let fixture = try ToolRouteFixture()
        let service = fixture.service()
        let config = fixture.config(.codex)
        let auth = config.deletingLastPathComponent().appendingPathComponent("auth.json")
        let backup = config.deletingLastPathComponent().appendingPathComponent("config.toml.backup")
        let unrelated = #"""
        model_reasoning_effort = 'high'
        # Keep the original quoting and comments.
        [model_providers.beebridge]
        base_url = 'https://api.beeaicloud.com/v1'
        env_key = 'BEEBRIDGE_API_KEY'
        experimental_bearer_token = 'fixture-credential-without-a-key-prefix'
        [model_providers.private]
        base_url = 'https://private.invalid/v1'
        env_key = 'PRIVATE_KEY'
        [profiles.inactive]
        model = 'inactive-model'
        model_provider = 'beebridge'
        [mcp_servers.fixture]
        command = 'safe'
        """#
        let original = Data(("model = 'bee-model'\nreview_model = 'bee-review'\nmodel_provider = 'beebridge'\n\n" + unrelated + "\n").utf8)
        try write(original, to: config)
        try write("synthetic existing backup", to: backup)
        let inspected = try await service.inspect(.codex)
        XCTAssertEqual(inspected.source, .bee)
        XCTAssertEqual(inspected.restoreDestination, .official)
        let initialOptions = try await service.restoreOptions(.codex)
        let preview = try XCTUnwrap(initialOptions.preview)
        XCTAssertEqual(preview.source, .official)
        XCTAssertFalse(preview.usesExactBaseline)
        XCTAssertEqual(Set(preview.changes.map(\.field)), ["model", "review_model", "model_provider"])
        XCTAssertEqual(try Data(contentsOf: config), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.storage.path))
        try await rejects { try await service.restore(.codex, expecting: .official) }
        XCTAssertEqual(try Data(contentsOf: config), original)

        let switched = try await service.restore(.codex, confirming: preview)
        XCTAssertEqual(switched.source, .official)
        XCTAssertEqual(switched.restoreDestination, .bee)
        XCTAssertFalse(FileManager.default.fileExists(atPath: auth.path))
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "\n" + unrelated + "\n")
        XCTAssertEqual(try String(contentsOf: backup, encoding: .utf8), "synthetic existing backup")
        XCTAssertFalse(firstKeyInFiles(fixture.storage, containing: "fixture-credential-without-a-key-prefix"))

        let reopened = fixture.service()
        let options = try await reopened.restoreOptions(.codex)
        let returnPreview = try XCTUnwrap(options.preview)
        XCTAssertEqual(returnPreview.source, .bee)
        XCTAssertTrue(returnPreview.statusNote?.contains("原凭据") == true)
        XCTAssertTrue(returnPreview.statusNote?.contains("计费钱包归属待核验") == true)
        XCTAssertFalse(returnPreview.usesExactBaseline)
        XCTAssertEqual(Set(returnPreview.changes.map(\.field)), ["model", "review_model", "model_provider"])
        let returned = try await reopened.restore(.codex, confirming: returnPreview)
        XCTAssertEqual(returned.source, .bee)
        XCTAssertEqual(try Data(contentsOf: config), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: auth.path))
        XCTAssertEqual(try String(contentsOf: backup, encoding: .utf8), "synthetic existing backup")
    }

    func testUnmanagedCodexTopLevelEndpointsAreClearedForOfficialDefaults() async throws {
        for (route, endpoint) in [("openai_base_url", "https://api.beeaicloud.com/v1"),
                                  ("chatgpt_base_url", "https://api.beeaicloud.com/")] {
            let fixture = try ToolRouteFixture()
            let service = fixture.service()
            let config = fixture.config(.codex)
            let original = "# root endpoint\r\n\"\(route)\" = '\(endpoint)'\r\nmodel = 'bee-model'\r\n# keep me\r\n"
            try write(original, to: config, mode: 0o644)
            let preview = try await service.previewRestore(.codex)
            XCTAssertEqual(preview.source, .official)
            XCTAssertEqual(preview.changes.first { $0.field == route }?.current, "api.beeaicloud.com")
            let applied = try await service.restore(.codex, confirming: preview)
            XCTAssertEqual(applied.source, .official)
            XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "# root endpoint\r\n# keep me\r\n")
            XCTAssertEqual(try permissions(config), 0o644)
        }
    }

    func testUnmanagedCodexReturnMergesRouteWithoutOverwritingLaterTOML() async throws {
        let fixture = try ToolRouteFixture()
        let config = fixture.config(.codex)
        let service = fixture.service()
        let provider = "[model_providers.gateway]\nbase_url = 'https://api.beeaicloud.com/v1'\nwire_api = 'responses'\n"
        try write("model_provider = 'gateway'\nmodel = 'bee-model'\n" + provider, to: config)
        let stale = try await service.previewRestore(.codex)
        let edited = "model = 'new-bee-model'\nmodel_provider = 'gateway'\n" + provider
        try write(edited, to: config)
        try await rejects { try await service.restore(.codex, confirming: stale) }
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), edited)

        let defaults = try await service.previewRestore(.codex)
        _ = try await service.restore(.codex, confirming: defaults)
        let later = #"""
        model = 'user-selected-official-model'
        note = """
        model = 'text in a multiline string'
        [brackets are text here]
        """
        # a new comment
        """# + "\n" + provider
        try write(later, to: config)
        let returning = try await service.previewRestore(.codex)
        XCTAssertEqual(returning.source, .bee)
        XCTAssertEqual(returning.changes.first { $0.field == "model" }?.restored, "new-bee-model")
        _ = try await service.restore(.codex, confirming: returning)
        let result = try String(contentsOf: config, encoding: .utf8)
        XCTAssertTrue(result.hasSuffix(String(later.dropFirst("model = 'user-selected-official-model'\n".count))))
        XCTAssertEqual(try parse(config, .codex).value(at: ["model"]), .string("new-bee-model"))
    }

    func testUnmanagedCodexLeavesAnExplicitOfficialEndpointAndAuthFile() async throws {
        let fixture = try ToolRouteFixture()
        let config = fixture.config(.codex)
        let auth = config.deletingLastPathComponent().appendingPathComponent("auth.json")
        let service = fixture.service()
        let official = "openai_base_url = 'https://api.openai.com/v1'\n"
        try write(official + "chatgpt_base_url = 'https://api.beeaicloud.com/v1'\n", to: config)
        try write("synthetic existing official login", to: auth)
        let preview = try await service.previewRestore(.codex)
        XCTAssertEqual(preview.changes.map(\.field), ["chatgpt_base_url"])
        let restored = try await service.restore(.codex, confirming: preview)
        XCTAssertEqual(restored.source, .official)
        XCTAssertEqual(try Data(contentsOf: config), Data(official.utf8))
        XCTAssertEqual(try String(contentsOf: auth, encoding: .utf8), "synthetic existing official login")
    }

    func testUnmanagedCodexRefusesUnknownProfileAndCompetingEndpoint() async throws {
        let fixture = try ToolRouteFixture()
        let config = fixture.config(.codex)
        let service = fixture.service()
        for content in [
            "model_provider = 'unknown'\n",
            "profile = 'work'\nopenai_base_url = 'https://api.beeaicloud.com/v1'\n",
            "openai_base_url = 'https://api.beeaicloud.com/v1'\nchatgpt_base_url = 'https://third-party.invalid'\n",
            "model_provider = 'bee'\nopenai_base_url = 'https://third-party.invalid/v1'\n[model_providers.bee]\nbase_url = 'https://api.beeaicloud.com/v1'\n"
        ] {
            try write(content, to: config)
            let status = try await service.inspect(.codex)
            XCTAssertNil(status.restoreDestination)
            try await rejects { try await service.previewRestore(.codex) }
            XCTAssertEqual(try Data(contentsOf: config), Data(content.utf8))
        }
    }

    func testUnmanagedCodexSwitchRecoversInterruptedJournalAndRejectsStagedEdit() async throws {
        let fixture = try ToolRouteFixture()
        let config = fixture.config(.codex)
        let service = fixture.service()
        let original = "openai_base_url = 'https://api.beeaicloud.com/v1'\nmodel = 'bee-model'\n"
        try write(original, to: config)
        let stale = try await service.previewRestore(.codex)
        let edited = original + "# an edit during confirmation\n"
        let duringStage = fixture.service { step in
            if step == .staged { try Data(edited.utf8).write(to: config) }
        }
        try await rejects { try await duringStage.restore(.codex, confirming: stale) }
        XCTAssertEqual(try Data(contentsOf: config), Data(edited.utf8))

        let preview = try await service.previewRestore(.codex)
        let afterPublish = fixture.service { step in
            if step == .replaced { throw TestFault.interrupted }
        }
        try await rejects { try await afterPublish.restore(.codex, confirming: preview) }
        let recovered = try await service.inspect(.codex)
        XCTAssertEqual(recovered.source, .official)
        XCTAssertEqual(recovered.restoreDestination, .bee)
        let returnPreview = try await service.previewRestore(.codex)
        _ = try await service.restore(.codex, confirming: returnPreview)
        XCTAssertEqual(try Data(contentsOf: config), Data(edited.utf8))
    }

    func testClaudeThirdPartyBaselineAndNumericPrecision() async throws {
        let fixture = try ToolRouteFixture()
        let config = fixture.config(.claude)
        let initial = #"{"counter":9007199254740993,"long":1.234567890123456789,"model":"old","env":{"ANTHROPIC_BASE_URL":"https://third-party.invalid","ANTHROPIC_API_KEY":"sk-synthetic-old","OTHER":"keep"},"hooks":{},"permissions":{"allow":["Read"]}}"#
        try write(initial, to: config)
        let service = fixture.service()
        let before = try await service.inspect(.claude)
        XCTAssertEqual(before.source, .other)
        let applied = try await service.apply(.claude, model: "messages-model", key: firstKey)
        XCTAssertEqual(applied.source, .bee)
        XCTAssertEqual(try permissions(config), 0o600)
        var document = try parse(config, .claude)
        XCTAssertEqual(try document.value(at: ["env", "ANTHROPIC_AUTH_TOKEN"]), .string(firstKey))
        XCTAssertNil(try document.value(at: ["env", "ANTHROPIC_API_KEY"]))
        XCTAssertEqual(try document.value(at: ["env", "ANTHROPIC_DEFAULT_OPUS_MODEL"]), .string("messages-model"))
        XCTAssertEqual(try document.value(at: ["counter"]), .number("9007199254740993"))
        XCTAssertEqual(try document.value(at: ["long"]), .number("1.234567890123456789"))
        try document.set(.string("new"), at: ["env", "ADDED"][...])
        try write(try document.encode(for: .claude), to: config)
        let restored = try await service.restore(.claude)
        XCTAssertEqual(restored.source, .other)
        document = try parse(config, .claude)
        XCTAssertEqual(try document.value(at: ["env", "ADDED"]), .string("new"))
        XCTAssertEqual(try document.value(at: ["env", "OTHER"]), .string("keep"))
        XCTAssertEqual(try document.value(at: ["env", "ANTHROPIC_API_KEY"]), .string("sk-synthetic-old"))
        XCTAssertEqual(try document.value(at: ["permissions", "allow"]), .array([.string("Read")]))
        XCTAssertFalse(firstKeyInFiles(fixture.storage))
    }

    func testManagedFieldConflictRequiresMatchingRedactedPreview() async throws {
        let fixture = try ToolRouteFixture()
        let config = fixture.config(.claude)
        try write(#"{"model":"original","env":{"ANTHROPIC_AUTH_TOKEN":"sk-synthetic-old"}}"#, to: config)
        let service = fixture.service()
        _ = try await service.apply(.claude, model: "current", key: firstKey)
        var edited = try parse(config, .claude)
        try edited.set(.string(secondKey), at: ["env", "ANTHROPIC_AUTH_TOKEN"][...])
        try edited.set(.string("my-model"), at: ["model"][...])
        try write(try edited.encode(for: .claude), to: config)
        let conflicted = try await service.inspect(.claude)
        XCTAssertEqual(conflicted.source, .conflict)
        XCTAssertTrue(conflicted.canRestore)
        try await rejects { try await service.restore(.claude) }
        let preview = try await service.previewRestore(.claude)
        XCTAssertTrue(preview.hasConflicts)
        XCTAssertEqual(preview.source, .official)
        XCTAssertEqual(preview.changes.first { $0.field == "model" }?.current, "my-model")
        XCTAssertEqual(preview.changes.first { $0.field == "model" }?.restored, "original")
        for line in preview.changes {
            XCTAssertFalse(line.current.contains("sk-synthetic"))
            XCTAssertFalse(line.restored.contains("sk-synthetic"))
        }
        try edited.set(.bool(true), at: ["unrelated"][...])
        try write(try edited.encode(for: .claude), to: config)
        let before = try Data(contentsOf: config)
        try await rejects { try await service.restore(.claude, confirming: preview) }
        XCTAssertEqual(try Data(contentsOf: config), before)
        let updatedPreview = try await service.previewRestore(.claude)
        let restored = try await service.restore(.claude, confirming: updatedPreview)
        XCTAssertEqual(restored.source, .official)
        XCTAssertEqual(try parse(config, .claude).value(at: ["unrelated"]), .bool(true))
    }

    func testCodexProviderChildrenAndTOMLTypesSurviveMergeAndRestore() async throws {
        let fixture = try ToolRouteFixture()
        let config = fixture.config(.codex)
        let original = #"""
        model_provider = "private"
        model = "original"
        retry = 0x10
        clock = 01:02:03.003
        polar = -0.0
        float_flags = [+inf, -inf, nan]
        [model_providers.private]
        base_url = "https://third-party.invalid/v1"
        wire_api = "responses"
        [[features.'quoted.key']]
        value = { label = 'compact', when = 2024-01-31T00:00:00Z }
        [[features.'quoted.key']]
        value.label = """
        line one
        line two"""
        """#
        try write(original, to: config)
        let before = try parse(config, .codex)
        let service = fixture.service()
        _ = try await service.apply(.codex, model: "first", key: firstKey)
        var configured = try parse(config, .codex)
        XCTAssertEqual(try configured.value(at: ["features", "quoted.key"]), try before.value(at: ["features", "quoted.key"]))
        XCTAssertEqual(try configured.value(at: ["features", "image_generation"]), .bool(true))
        XCTAssertEqual(try configured.value(at: ["clock"]), try before.value(at: ["clock"]))
        try configured.set(.number("7"), at: ["model_providers", "beebridge", "request_max_retries"][...])
        try configured.set(.string("keep"), at: ["model_providers", "beebridge", "auth", "future_setting"][...])
        try write(try configured.encode(for: .codex), to: config)
        _ = try await service.apply(.codex, model: "second", key: secondKey)
        let restored = try await service.restore(.codex)
        XCTAssertEqual(restored.source, .other)
        let result = try parse(config, .codex)
        XCTAssertEqual(try result.value(at: ["model_providers", "beebridge", "request_max_retries"]), .number("7"))
        XCTAssertEqual(try result.value(at: ["model_providers", "beebridge", "auth", "future_setting"]), .string("keep"))
        XCTAssertNil(try result.value(at: ["model_providers", "beebridge", "auth", "command"]))
        _ = try await service.reactivate(.codex)
        let reactivated = try parse(config, .codex)
        XCTAssertEqual(try reactivated.value(at: ["model_providers", "beebridge", "request_max_retries"]), .number("7"))
        XCTAssertEqual(try reactivated.value(at: ["model_providers", "beebridge", "auth", "future_setting"]), .string("keep"))
    }

    func testAbsentConfigIsRestoredAndNewSiblingsSurvive() async throws {
        for tool in ClientTool.allCases {
            let fixture = try ToolRouteFixture()
            let config = fixture.config(tool)
            let service = fixture.service()
            _ = try await service.apply(tool, model: "new", key: firstKey)
            _ = try await service.restore(tool)
            XCTAssertFalse(FileManager.default.fileExists(atPath: config.path))
            _ = try await service.reactivate(tool)
            var doc = try parse(config, tool)
            let path = tool == .codex ? ["model_providers", "other", "name"] : ["env", "UNRELATED"]
            try doc.set(.string("keep"), at: path[...])
            try write(try doc.encode(for: tool), to: config)
            _ = try await service.restore(tool)
            XCTAssertEqual(try parse(config, tool).value(at: path), .string("keep"))
        }
    }

    func testAccountAndConfigRootScopeOfflineReactivation() async throws {
        let fixture = try ToolRouteFixture()
        let first = fixture.home.appendingPathComponent("alternate-codex")
        let second = fixture.home.appendingPathComponent("alternate-claude")
        let env = ["CODEX_HOME": first.path, "CLAUDE_CONFIG_DIR": second.path]
        let service = fixture.service(environment: env)
        let config = first.appendingPathComponent("config.toml")
        try write("model = 'prior'\n", to: config)
        _ = try await service.apply(.codex, model: "new", key: firstKey, accountID: 41)
        _ = try await service.apply(.claude, model: "new", key: secondKey, accountID: 42)
        let firstRestore = try await service.restore(.codex, accountID: 41)
        XCTAssertTrue(firstRestore.canReactivate)
        let wrong = try await service.inspect(.codex, accountID: 42)
        XCTAssertFalse(wrong.canReactivate)
        try await rejects { try await service.reactivate(.codex, accountID: 42) }
        let correct = try await fixture.service(environment: env).reactivate(.codex, accountID: 41)
        XCTAssertEqual(correct.source, .bee)
        let status = try await service.inspect(.claude, accountID: 42)
        XCTAssertEqual(status.source, .bee)
        XCTAssertEqual(status.path, second.appendingPathComponent("settings.json").path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.config(.codex).path))
        let defaultConfig = try await fixture.service().inspect(.codex, accountID: 41)
        XCTAssertFalse(defaultConfig.canReactivate)
        XCTAssertFalse(defaultConfig.canRestore)
    }

    func testRepeatedSameSelectionDoesNotWrite() async throws {
        let fixture = try ToolRouteFixture()
        let service = fixture.service()
        _ = try await service.apply(.codex, model: "one", key: firstKey)
        let filesBefore = try FileManager.default.subpathsOfDirectory(atPath: fixture.storage.path).sorted()
        let scope = try XCTUnwrap(RouteDirectory.open(fixture.config(.codex).deletingLastPathComponent().path))
        let before = try scope.read("config.toml")
        _ = try await service.apply(.codex, model: "one", key: firstKey)
        XCTAssertEqual(try scope.read("config.toml"), before)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: fixture.storage.path).sorted(), filesBefore)
    }

    func testInterruptedApplyRecoversEveryCommitPoint() async throws {
        for stage in RouteCheckpoint.allCases {
            let fixture = try ToolRouteFixture()
            let original = #"{"model":"original"}"#
            let config = fixture.config(.claude)
            try write(original, to: config)
            let interrupted = fixture.service { if $0 == stage { throw TestFault.interrupted } }
            try await rejects { try await interrupted.apply(.claude, model: "bee", key: firstKey) }
            let service = fixture.service()
            let status = try await service.inspect(.claude)
            let published = stage == .replaced || stage == .verified
            XCTAssertEqual(status.source, published ? .bee : .official, stage.rawValue)
            if !published { _ = try await service.apply(.claude, model: "bee", key: firstKey) }
            _ = try await service.restore(.claude)
            XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), original)
        }
    }

    func testInterruptedRestoreAndStagedExternalEdit() async throws {
        let fixture = try ToolRouteFixture()
        let config = fixture.config(.claude)
        let service = fixture.service()
        _ = try await service.apply(.claude, model: "bee", key: firstKey)
        let interrupted = fixture.service { if $0 == .replaced { throw TestFault.interrupted } }
        try await rejects { try await interrupted.restore(.claude) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.path))
        let recovered = try await service.inspect(.claude)
        XCTAssertTrue(recovered.canReactivate)

        let external = #"{"model":"external"}"#
        let editing = fixture.service { step in
            if step == .staged { try Data(external.utf8).write(to: config); _ = chmod(config.path, 0o600) }
        }
        try await rejects { try await editing.apply(.claude, model: "later", key: secondKey) }
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), external)
        _ = try await service.reactivate(.claude)
        _ = try await service.restore(.claude)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), external)
    }

    func testDamagedJournalConflictsWithoutTouchingConfig() async throws {
        let fixture = try ToolRouteFixture()
        let config = fixture.config(.codex)
        let service = fixture.service()
        _ = try await service.apply(.codex, model: "bee", key: firstKey)
        let before = try Data(contentsOf: config)
        let snapshot = try XCTUnwrap(FileManager.default.subpathsOfDirectory(atPath: fixture.storage.path).first { $0.hasSuffix(".snapshot") })
        let url = fixture.storage.appendingPathComponent(snapshot)
        var ciphertext = try Data(contentsOf: url)
        ciphertext[ciphertext.startIndex] ^= 1
        try write(ciphertext, to: url)
        let status = try await service.inspect(.codex)
        XCTAssertEqual(status.source, .conflict)
        XCTAssertFalse(status.canRestore)
        try await rejects { try await service.restore(.codex) }
        XCTAssertEqual(try Data(contentsOf: config), before)
    }

    func testRejectsSymlinksReadOnlyDuplicateAndUnknownProvider() async throws {
        let fixture = try ToolRouteFixture()
        let service = fixture.service()
        let codex = fixture.config(.codex)
        let claude = fixture.config(.claude)
        let external = fixture.home.appendingPathComponent("outside.json")
        try write("{}", to: external)
        try FileManager.default.createDirectory(at: claude.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: claude, withDestinationURL: external)
        try await rejects { try await service.apply(.claude, model: "bee", key: firstKey) }
        XCTAssertEqual(try String(contentsOf: external, encoding: .utf8), "{}")
        try FileManager.default.removeItem(at: claude)
        for invalid in [#"{"env":{"ANTHROPIC_MODEL":"one","\u0041NTHROPIC_MODEL":"two"}}"#, #"{"env":[],"model":"one"}"#, #"{"model":"one"}{}"#] {
            try write(invalid, to: claude)
            try await rejects { try await service.apply(.claude, model: "bee", key: firstKey) }
            XCTAssertEqual(try String(contentsOf: claude, encoding: .utf8), invalid)
        }
        for mode: UInt16 in [0o644, 0o400] {
            try write("{}", to: claude, mode: mode)
            try await rejects { try await service.apply(.claude, model: "bee", key: firstKey) }
            XCTAssertEqual(try permissions(claude), mode)
        }
        let unknown = "model_provider = 'missing'\n"
        try write(unknown, to: codex)
        let status = try await service.inspect(.codex)
        XCTAssertEqual(status.source, .unknown)
        try await rejects { try await service.apply(.codex, model: "new", key: firstKey) }
        let collision = "[model_providers.beebridge]\nname='custom'\n[model_providers.beebridge.auth]\ncommand='/bin/false'\n"
        try write(collision, to: codex)
        try await rejects { try await service.apply(.codex, model: "new", key: firstKey) }
        XCTAssertEqual(try String(contentsOf: codex, encoding: .utf8), collision)
    }

    func testProjectAndManagedOverridesAreTargetSpecific() async throws {
        let fixture = try ToolRouteFixture()
        let project = fixture.home.appendingPathComponent("project/nested")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try write("{}", to: project.deletingLastPathComponent().appendingPathComponent(".claude/settings.local.json"))
        let service = fixture.service(project: project.path)
        try await rejects { try await service.apply(.claude, model: "bee", key: firstKey) }
        _ = try await service.apply(.codex, model: "bee", key: firstKey)
        try write("", to: fixture.config(.codex).deletingLastPathComponent().appendingPathComponent("requirements.toml"))
        try await rejects { try await service.restore(.codex) }
        let relative = fixture.service(environment: ["CODEX_HOME": "relative"])
        try await rejects { try await relative.apply(.codex, model: "bee", key: firstKey) }
    }

    func testDiskLockSerializesIndependentServices() async throws {
        let fixture = try ToolRouteFixture()
        let entered = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let held = fixture.service { stage in
            if stage == .prepared {
                entered.signal()
                guard resume.wait(timeout: .now() + 3) == .success else { throw TestFault.fixture }
            }
        }
        let key = firstKey
        let attempt = Task.detached { try await held.apply(.claude, model: "first", key: key) }
        let acquired = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: entered.wait(timeout: .now() + 3) == .success)
            }
        }
        guard acquired else { throw TestFault.fixture }
        let competing = fixture.service()
        try await rejects { try await competing.apply(.claude, model: "second", key: secondKey) }
        resume.signal()
        let result = try await attempt.value
        XCTAssertEqual(result.source, .bee)
        XCTAssertEqual(try parse(fixture.config(.claude), .claude).value(at: ["model"]), .string("first"))
    }

    func testOldAccountSelectionSurvivesNewAccountSwitch() async throws {
        let fixture = try ToolRouteFixture()
        let service = fixture.service()
        _ = try await service.apply(.claude, model: "first-account", key: firstKey, accountID: 1)
        _ = try await service.apply(.claude, model: "second-account", key: secondKey, accountID: 2)
        _ = try await service.restore(.claude)
        _ = try await service.reactivate(.claude, accountID: 1)
        XCTAssertEqual(try parse(fixture.config(.claude), .claude).value(at: ["model"]), .string("first-account"))
        _ = try await service.restore(.claude)
        _ = try await service.reactivate(.claude, accountID: 2)
        XCTAssertEqual(try parse(fixture.config(.claude), .claude).value(at: ["model"]), .string("second-account"))
    }

    func testScopedPathClosesExistingDirectoryDescriptors() throws {
        let fixture = try ToolRouteFixture()
        let directory = fixture.home.path
        func openDescriptorsForDirectory() throws -> Int {
            var expected = stat()
            guard stat(directory, &expected) == 0 else { throw TestFault.fixture }
            let entries = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd")
            return entries.compactMap { Int32($0) }.filter { fd in
                var info = stat()
                return fstat(fd, &info) == 0 && info.st_dev == expected.st_dev && info.st_ino == expected.st_ino
            }.count
        }
        let before = try openDescriptorsForDirectory()
        for _ in 0..<64 {
            XCTAssertEqual(try RouteDirectory.scopedPath(directory), directory)
            XCTAssertEqual(try RouteDirectory.scopedPath(directory + "/new"), directory + "/new")
        }
        XCTAssertEqual(try openDescriptorsForDirectory(), before)
    }

    func testPendingApplyWithExternalHooksResolvesBeforeAndAfter() async throws {
        for checkpoint: RouteCheckpoint in [.credential, .replaced] {
            let fixture = try ToolRouteFixture()
            let config = fixture.config(.claude)
            try write(#"{"model":"original","hooks":{}}"#, to: config)
            let interrupted = fixture.service { if $0 == checkpoint { throw TestFault.interrupted } }
            try await rejects { try await interrupted.apply(.claude, model: "bee", key: firstKey) }
            var edited = try parse(config, .claude)
            try edited.set(.string("external"), at: ["hooks", "later"][...])
            let current = try edited.encode(for: .claude)
            try write(current, to: config)
            let service = fixture.service()
            let state = try await service.inspect(.claude)
            XCTAssertEqual(state.source, checkpoint == .replaced ? .bee : .official)
            XCTAssertEqual(state.canRestore, checkpoint == .replaced)
            XCTAssertEqual(try Data(contentsOf: config), current)
            if checkpoint == .credential { _ = try await service.apply(.claude, model: "bee", key: firstKey) }
            _ = try await service.restore(.claude)
            let restored = try parse(config, .claude)
            XCTAssertEqual(try restored.value(at: ["hooks", "later"]), .string("external"))
            XCTAssertEqual(try restored.value(at: ["model"]), .string("original"))
        }
    }

    func testPendingRestoreWithExternalHooksResolvesBeforeAndAfter() async throws {
        for checkpoint: RouteCheckpoint in [.prepared, .verified] {
            let fixture = try ToolRouteFixture()
            let config = fixture.config(.claude)
            let service = fixture.service()
            try write(#"{"model":"original"}"#, to: config)
            _ = try await service.apply(.claude, model: "bee", key: firstKey)
            let interrupted = fixture.service { if $0 == checkpoint { throw TestFault.interrupted } }
            try await rejects { try await interrupted.restore(.claude) }
            var edited = try parse(config, .claude)
            try edited.set(.number("17"), at: ["hooks", "external"][...])
            try write(try edited.encode(for: .claude), to: config)
            let inspected = try await service.inspect(.claude)
            XCTAssertEqual(inspected.source, checkpoint == .prepared ? .bee : .official)
            if checkpoint == .verified { _ = try await service.reactivate(.claude) }
            _ = try await service.restore(.claude)
            XCTAssertEqual(try parse(config, .claude).value(at: ["hooks", "external"]), .number("17"))
        }
    }

    func testPendingRecoveryRefusesPartialStateModeDriftAndUnprovenExistence() async throws {
        let fixture = try ToolRouteFixture()
        let config = fixture.config(.claude)
        try write(#"{"model":"official","env":{"OTHER":"keep"}}"#, to: config)
        let interrupted = fixture.service { if $0 == .replaced { throw TestFault.interrupted } }
        try await rejects { try await interrupted.apply(.claude, model: "bee", key: firstKey) }
        let service = fixture.service()
        var doc = try parse(config, .claude)
        try doc.set(.string("changed"), at: ["hooks", "later"][...])
        let afterWithHooks = try doc.encode(for: .claude)
        // Some owned fields have after values and one has the before value.
        try doc.set(.string("official"), at: ["model"][...])
        try write(try doc.encode(for: .claude), to: config)
        let partial = try await service.inspect(.claude)
        XCTAssertEqual(partial.source, .conflict)
        try await rejects { try await service.restore(.claude) }
        XCTAssertEqual(try parse(config, .claude), doc)
        // The complete owned projection alone cannot establish the side if the mode or existence differs.
        try write(afterWithHooks, to: config, mode: 0o640)
        let changedMode = try await service.inspect(.claude)
        XCTAssertEqual(changedMode.source, .conflict)
        try FileManager.default.removeItem(at: config)
        let deleted = try await service.inspect(.claude)
        XCTAssertEqual(deleted.source, .conflict)
        // Keeping the pending record allows resolution once the evidence is complete again.
        try write(afterWithHooks, to: config)
        let reconciled = try await service.restore(.claude)
        XCTAssertEqual(reconciled.source, .official)
        XCTAssertEqual(try parse(config, .claude).value(at: ["hooks", "later"]), .string("changed"))
    }

    func testUnpublishedMetadataOnlySelectionKeepsPreviousAccountBinding() async throws {
        let fixture = try ToolRouteFixture()
        let service = fixture.service()
        let config = fixture.config(.claude)
        _ = try await service.apply(.claude, model: "m", key: firstKey, accountID: 1)
        // Both accounts deliberately select the same synthetic token and model. The file cannot show which account was selected.
        let interrupted = fixture.service { if $0 == .prepared { throw TestFault.interrupted } }
        try await rejects { try await interrupted.apply(.claude, model: "m", key: firstKey, accountID: 2) }
        var doc = try parse(config, .claude)
        try doc.set(.bool(true), at: ["hooks", "later"][...])
        try write(try doc.encode(for: .claude), to: config)
        let result = try await service.restore(.claude, accountID: 1)
        XCTAssertTrue(result.canReactivate)
        try await rejects { try await service.reactivate(.claude, accountID: 2) }
        XCTAssertEqual(try parse(config, .claude).value(at: ["hooks", "later"]), .bool(true))
    }

    func testExpectedOfficialDestinationRequiresFreshPreviewAfterEndpointEdit() async throws {
        let fixture = try ToolRouteFixture()
        let service = fixture.service()
        let config = fixture.config(.codex)
        _ = try await service.apply(.codex, model: "m", key: firstKey)
        let inspected = try await service.inspect(.codex)
        XCTAssertEqual(inspected.restoreDestination, .official)
        let oldPreview = try await service.previewRestore(.codex)
        var doc = try parse(config, .codex)
        try doc.set(.string("https://new-third-party.invalid/v1"), at: ["openai_base_url"][...])
        let external = try doc.encode(for: .codex)
        try write(external, to: config)
        try await rejects { try await service.restore(.codex, expecting: .official, accountID: 7) }
        try await rejects { try await service.restore(.codex) }
        try await rejects { try await service.restore(.codex, confirming: oldPreview) }
        XCTAssertEqual(try Data(contentsOf: config), external)
        let preview = try await service.previewRestore(.codex)
        XCTAssertEqual(preview.source, .other)
        let restored = try await service.restore(.codex, confirming: preview, accountID: 7)
        XCTAssertEqual(restored.source, .other)
        XCTAssertEqual(try parse(config, .codex).value(at: ["openai_base_url"]), .string("https://new-third-party.invalid/v1"))
    }

    func testExpectedRestoreRejectsAnEditDuringStaging() async throws {
        let fixture = try ToolRouteFixture()
        let service = fixture.service()
        let config = fixture.config(.codex)
        _ = try await service.apply(.codex, model: "m", key: firstKey)
        let editing = fixture.service { step in
            if step == .staged {
                var current = try RouteValue.parse(Data(contentsOf: config), for: .codex)
                try current.set(.string("https://changed.invalid/v1"), at: ["openai_base_url"][...])
                try current.encode(for: .codex).write(to: config)
            }
        }
        try await rejects { try await editing.restore(.codex, expecting: .official) }
        let remaining = try await service.inspect(.codex)
        XCTAssertEqual(remaining.source, .bee)
        XCTAssertEqual(remaining.restoreDestination, .other)
    }

    func testPerToolContextOverridesAndClearsToLaunchEnvironment() async throws {
        let fixture = try ToolRouteFixture()
        let codexLaunch = fixture.home.appendingPathComponent("launch-codex")
        let claudeLaunch = fixture.home.appendingPathComponent("launch-claude")
        let selectedRoot = fixture.home.appendingPathComponent("a different directory")
        let project = fixture.home.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let service = fixture.service(environment: ["CODEX_HOME": codexLaunch.path, "CLAUDE_CONFIG_DIR": claudeLaunch.path])
        try await service.setContext(.codex, configDirectory: selectedRoot, projectDirectory: project, profile: nil)
        let chosen = try await service.apply(.codex, model: "m", key: firstKey)
        XCTAssertEqual(chosen.path, selectedRoot.appendingPathComponent("config.toml").path)
        XCTAssertTrue(chosen.detail.contains("已检查所选项目目录"))
        let other = try await service.inspect(.claude)
        XCTAssertEqual(other.path, claudeLaunch.appendingPathComponent("settings.json").path)
        XCTAssertTrue(other.detail.contains("未选择项目目录"))
        try await service.setContext(.codex, configDirectory: nil, projectDirectory: nil, profile: nil)
        let cleared = try await service.inspect(.codex)
        XCTAssertEqual(cleared.path, codexLaunch.appendingPathComponent("config.toml").path)
        XCTAssertFalse(cleared.canRestore)
        try await service.setContext(.codex, configDirectory: selectedRoot, projectDirectory: nil, profile: nil)
        let restored = try await service.restore(.codex, expecting: .official)
        XCTAssertEqual(restored.source, .official)
    }

    func testContextRejectsInvalidPathsAndRetainsPreviousChoice() async throws {
        let fixture = try ToolRouteFixture()
        let service = fixture.service()
        let target = fixture.home.appendingPathComponent("selected")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try await service.setContext(.claude, configDirectory: target, projectDirectory: nil, profile: nil)
        let alias = fixture.home.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let file = fixture.home.appendingPathComponent("regular")
        try write("{}", to: file)
        for url in [URL(fileURLWithPath: "relative-root"), URL(string: "https://example.invalid/dir")!,
                    URL(string: "file://other-host/private/tmp/test")!, target.appendingPathComponent("../sibling"), file, alias] {
            do {
                try await service.setContext(.claude, configDirectory: url, projectDirectory: nil, profile: nil)
                XCTFail("expected invalid configuration directory")
            } catch { XCTAssertTrue(error is RouteProblem) }
        }
        do {
            try await service.setContext(.claude, configDirectory: nil, projectDirectory: target.appendingPathComponent("missing"), profile: nil)
            XCTFail("expected missing project to fail")
        } catch { XCTAssertTrue(error is RouteProblem) }
        let stillSelected = try await service.inspect(.claude)
        XCTAssertEqual(stillSelected.path, target.appendingPathComponent("settings.json").path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.storage.path))
    }

    func testProjectOverrideAndActiveProfileRequireExplicitResolution() async throws {
        let fixture = try ToolRouteFixture()
        let service = fixture.service()
        let project = fixture.home.appendingPathComponent("project/subdir")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let settings = project.deletingLastPathComponent().appendingPathComponent(".claude/settings.local.json")
        try write("{}", to: settings)
        try await service.setContext(.claude, configDirectory: nil, projectDirectory: project, profile: nil)
        let blocked = try await service.inspect(.claude)
        XCTAssertEqual(blocked.source, .conflict)
        try await rejects { try await service.apply(.claude, model: "m", key: firstKey) }
        try FileManager.default.removeItem(at: settings)
        try await service.setContext(.codex, configDirectory: nil, projectDirectory: project, profile: "work")
        let profile = try await service.inspect(.codex)
        XCTAssertEqual(profile.source, .conflict)
        XCTAssertTrue(profile.detail.contains("profile"))
        try await rejects { try await service.apply(.codex, model: "m", key: firstKey) }
        let claude = try await service.apply(.claude, model: "m", key: secondKey)
        XCTAssertEqual(claude.source, .bee)
        try await service.setContext(.codex, configDirectory: nil, projectDirectory: nil, profile: nil)
        try write("profile = 'selected'\n[profiles.selected]\nmodel_provider = 'alternate'\n", to: fixture.config(.codex))
        let configured = try await service.inspect(.codex)
        XCTAssertEqual(configured.source, .conflict)
        try write("[profiles.inactive]\nmodel_provider = 'alternate'\n", to: fixture.config(.codex))
        let inactive = try await service.inspect(.codex)
        XCTAssertEqual(inactive.source, .official)
        let launched = try await fixture.service(environment: ["CODEX_PROFILE": "work"]).inspect(.codex)
        XCTAssertEqual(launched.source, .conflict)
    }

    func testProjectOverrideCreatedAfterInspectionStopsPublication() async throws {
        let fixture = try ToolRouteFixture()
        let project = fixture.home.appendingPathComponent("project")
        let projectSettings = project.appendingPathComponent(".claude/settings.local.json")
        try FileManager.default.createDirectory(at: projectSettings.deletingLastPathComponent(), withIntermediateDirectories: true)
        let service = fixture.service { stage in
            if stage == .staged { try Data("{}".utf8).write(to: projectSettings) }
        }
        try await service.setContext(.claude, configDirectory: nil, projectDirectory: project, profile: nil)
        try await rejects { try await service.apply(.claude, model: "m", key: firstKey) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.config(.claude).path))
    }

    func testClaudeBeeBaselinePreviewsAndRestoresBeeValuesOffline() async throws {
        let fixture = try ToolRouteFixture(), service = fixture.service(), config = fixture.config(.claude)
        let original = #"{"model":"previous","env":{"ANTHROPIC_BASE_URL":"https://api.beeaicloud.com","ANTHROPIC_AUTH_TOKEN":"sk-synthetic-previous"}}"#
        try write(original, to: config)
        _ = try await service.apply(.claude, model: "current", key: firstKey)
        let applied = try Data(contentsOf: config)
        let options = try await fixture.service().restoreOptions(.claude)
        let preview = try XCTUnwrap(options.preview)
        XCTAssertTrue(options.canSelectBackup)
        XCTAssertNil(options.earlier)
        XCTAssertEqual(preview.source, .bee)
        XCTAssertEqual(preview.origin, .baseline)
        try await rejects { try await service.restore(.claude) }
        XCTAssertEqual(try Data(contentsOf: config), applied)
        let restored = try await service.restore(.claude, confirming: preview)
        XCTAssertEqual(restored.source, .bee)
        XCTAssertFalse(restored.canRestore)
        XCTAssertEqual(try Data(contentsOf: config), Data(original.utf8))
        let completed = try await fixture.service().restoreOptions(.claude)
        XCTAssertNil(completed.preview)
        XCTAssertNil(completed.earlier)
        XCTAssertTrue(completed.canSelectBackup)
    }

    func testClaudeUnknownProviderInVerifiedJournalRequiresConfirmation() async throws {
        let fixture = try ToolRouteFixture(), service = fixture.service(), config = fixture.config(.claude)
        let original = #"{"model":"one","env":{"ANTHROPIC_BASE_URL":"${CUSTOM_GATEWAY}","ANTHROPIC_AUTH_TOKEN":"sk-synthetic-old"},"other":41}"#
        let policy = RoutePolicy(tool: .claude)
        let applied = #"{"model":"current","env":{"ANTHROPIC_BASE_URL":"https://api.beeaicloud.com","ANTHROPIC_AUTH_TOKEN":"sk-synthetic-current"},"other":41}"#
        try write(applied, to: config)
        // A previously authenticated transaction can contain a provider the current classifier cannot resolve.
        let scope = routeDigest(Data(("claude\0" + config.path).utf8))
        let directory = try XCTUnwrap(RouteDirectory.open(fixture.storage.path + "/Routes/" + scope, create: true, privateMode: true))
        let journal = RouteJournal(directory: directory, scope: scope, policy: policy, path: config.path, secrets: fixture.vault.access)
        let before = try RouteValue.parse(Data(original.utf8), for: .claude), after = try parse(config, .claude)
        let id = UUID(), pointers = RoutePointers(active: id, baseline: id, activeSelection: id, selections: ["local": id])
        let fields = try policy.ownedPaths.map { RouteField(path: $0, before: try before.value(at: $0), after: try after.value(at: $0)) }
        try journal.save(.init(id: id, tool: .claude, path: config.path, kind: .apply,
                               before: .init(Data(original.utf8), mode: 0o600), after: .init(Data(applied.utf8), mode: 0o600),
                               old: .init(), next: pointers, fields: fields, removedParents: [], newSelectionAccount: "local"))
        try journal.saveState(.init(pointers: pointers), expecting: .missing)
        let state = try await service.inspect(.claude)
        XCTAssertTrue(state.canRestore)
        XCTAssertEqual(state.restoreDestination, .unknown)
        let preview = try await service.previewRestore(.claude)
        XCTAssertEqual(preview.source, .unknown)
        try await rejects { try await service.restore(.claude) }
        let restored = try await service.restore(.claude, confirming: preview)
        XCTAssertEqual(restored.source, .unknown)
        XCTAssertEqual(try Data(contentsOf: config), Data(original.utf8))
    }

    func testClaudeRestoreUsesHeaderFromAuthenticatedLegacyBaseline() async throws {
        let fixture = try ToolRouteFixture(), service = fixture.service(), config = fixture.config(.claude)
        let header = ["env", "ANTHROPIC_CUSTOM_HEADERS"]
        let original = #"{"env":{"ANTHROPIC_BASE_URL":"https://previous.invalid","ANTHROPIC_CUSTOM_HEADERS":"Authorization: Bearer baseline-only"},"keep":1}"#
        var applied = try RouteValue.parse(Data(original.utf8), for: .claude)
        try applied.set(.string(RoutePolicy.gateway), at: ["env", "ANTHROPIC_BASE_URL"][...])
        let appliedBytes = try applied.encode(for: .claude)
        let scope = routeDigest(Data(("claude\0" + config.path).utf8))
        let directory = try XCTUnwrap(RouteDirectory.open(fixture.storage.path + "/Routes/" + scope, create: true, privateMode: true))
        let policy = RoutePolicy(tool: .claude)
        let journal = RouteJournal(directory: directory, scope: scope, policy: policy, path: config.path, secrets: fixture.vault.access)
        let before = try RouteValue.parse(Data(original.utf8), for: .claude)
        let legacyPaths = policy.ownedPaths.filter { $0 != header }
        let fields = try legacyPaths.map { RouteField(path: $0, before: try before.value(at: $0), after: try applied.value(at: $0)) }
        let id = UUID(), pointers = RoutePointers(active: id, baseline: id, activeSelection: id, selections: ["local": id])
        try journal.save(.init(id: id, tool: .claude, path: config.path, kind: .apply, before: .init(Data(original.utf8), mode: 0o600),
                               after: .init(appliedBytes, mode: 0o600), old: .init(), next: pointers, fields: fields,
                               removedParents: [], newSelectionAccount: "local"))
        try journal.saveState(.init(pointers: pointers), expecting: .missing)
        try applied.set(.string("Authorization: Bearer current-only"), at: header[...])
        try applied.set(.bool(true), at: ["hooks", "keep"][...])
        try write(try applied.encode(for: .claude), to: config)
        let preview = try await service.previewRestore(.claude)
        let change = try XCTUnwrap(preview.changes.first { $0.field == header.joined(separator: ".") })
        XCTAssertTrue(change.conflict)
        XCTAssertEqual(change.current, "已设置（隐藏）")
        XCTAssertEqual(change.restored, "已设置（隐藏）")
        XCTAssertFalse(String(reflecting: preview).contains("baseline-only"))
        XCTAssertFalse(String(reflecting: preview).contains("current-only"))
        try await rejects { try await service.restore(.claude) }
        _ = try await service.restore(.claude, confirming: preview)
        let restored = try parse(config, .claude)
        XCTAssertEqual(try restored.value(at: header), try before.value(at: header))
        XCTAssertEqual(try restored.value(at: ["env", "ANTHROPIC_BASE_URL"]), .string("https://previous.invalid"))
        XCTAssertEqual(try restored.value(at: ["hooks", "keep"]), .bool(true))
        let (state, _) = try journal.state()
        let receipt = try journal.transaction(XCTUnwrap(state.pointers.restored))
        XCTAssertEqual(receipt.fields.last?.path, header)
    }

    func testClaudeHistoryUsesTheOriginalHeaderWhenALegacyReceiptCarriedALaterOne() async throws {
        let fixture = try ToolRouteFixture(), service = fixture.service(), config = fixture.config(.claude)
        let header = ["env", "ANTHROPIC_CUSTOM_HEADERS"], policy = RoutePolicy(tool: .claude)
        try write(#"{"env":{"ANTHROPIC_BASE_URL":"https://historical.invalid"},"onlyThen":true}"#, to: config)
        let baselineBytes = try Data(contentsOf: config)
        _ = try await service.apply(.claude, model: "managed", key: firstKey)
        let scope = routeDigest(Data(("claude\0" + config.path).utf8))
        let directory = try XCTUnwrap(RouteDirectory.open(fixture.storage.path + "/Routes/" + scope, privateMode: true))
        let journal = RouteJournal(directory: directory, scope: scope, policy: policy, path: config.path, secrets: fixture.vault.access)
        let (old, head) = try journal.state()
        // Model an already committed legacy restore. Its verified after-file contains a Bee header
        // introduced after apply, which the old field list simply carried into the previous endpoint.
        var before = try parse(config, .claude), after = try RouteValue.parse(baselineBytes, for: .claude)
        let carried = RouteValue.string("X-Synthetic: carried-from-bee")
        try before.set(carried, at: header[...])
        try after.set(carried, at: header[...])
        let id = UUID(), next = RoutePointers(restored: id, selections: old.pointers.selections)
        let fields = try policy.ownedPaths.map { RouteField(path: $0, before: try before.value(at: $0), after: try after.value(at: $0)) }
        try journal.save(.init(id: id, tool: .claude, path: config.path, kind: .restore,
                               before: .init(try before.encode(for: .claude), mode: 0o600),
                               after: .init(try after.encode(for: .claude), mode: 0o600), old: old.pointers, next: next,
                               fields: fields, removedParents: [], newSelectionAccount: nil))
        try journal.saveState(.init(pointers: next), expecting: head)
        try write(#"{"env":{"ANTHROPIC_BASE_URL":"https://api.beeaicloud.com","ANTHROPIC_CUSTOM_HEADERS":"X-Synthetic: live-bee"},"onlyNow":true}"#, to: config)
        let options = try await service.restoreOptions(.claude)
        let preview = try XCTUnwrap(options.earlier)
        XCTAssertEqual(preview.source, .other)
        XCTAssertEqual(preview.changes.first { $0.field == "env.ANTHROPIC_CUSTOM_HEADERS" }?.restored, "缺省")
        let restored = try await service.restore(.claude, confirming: preview)
        XCTAssertEqual(restored.source, .other)
        let final = try parse(config, .claude)
        XCTAssertNil(try final.value(at: header))
        XCTAssertNil(try final.value(at: ["onlyThen"]))
        XCTAssertEqual(try final.value(at: ["onlyNow"]), .bool(true))
    }

    func testClaudeImportedProviderTakesOnlySelectedHeadersAndRejectsHeaderDrift() async throws {
        for archivedHeader in [nil, "X-Provider-Auth: backup-only"] as [String?] {
            let fixture = try ToolRouteFixture(), service = fixture.service(), config = fixture.config(.claude)
            let backup = fixture.home.appendingPathComponent("settings.json.bak"), header = ["env", "ANTHROPIC_CUSTOM_HEADERS"]
            try write(#"{"env":{"ANTHROPIC_BASE_URL":"https://api.beeaicloud.com","ANTHROPIC_CUSTOM_HEADERS":"X-Bee-Auth: live-only","UNRELATED":"keep"}}"#, to: config)
            var archived = RouteValue.object(["env": .object(["ANTHROPIC_BASE_URL": .string("https://private-provider.invalid")])])
            try archived.set(archivedHeader.map(RouteValue.string), at: header[...])
            try write(try archived.encode(for: .claude), to: backup)
            let preview = try await service.previewClaudeBackup(backup)
            let change = try XCTUnwrap(preview.changes.first { $0.field == "env.ANTHROPIC_CUSTOM_HEADERS" })
            XCTAssertEqual(change.current, "已设置（隐藏）")
            XCTAssertEqual(change.restored, archivedHeader == nil ? "缺省" : "已设置（隐藏）")
            XCTAssertFalse(String(reflecting: preview).contains("live-only"))
            XCTAssertFalse(String(reflecting: preview).contains("backup-only"))
            let editing = fixture.service { step in
                if step == .staged {
                    var edited = try RouteValue.parse(Data(contentsOf: config), for: .claude)
                    try edited.set(.string("X-Bee-Auth: edited-only"), at: header[...])
                    try edited.encode(for: .claude).write(to: config)
                }
            }
            try await rejects { try await editing.restore(.claude, confirming: preview) }
            XCTAssertEqual(try parse(config, .claude).value(at: ["env", "ANTHROPIC_BASE_URL"]), .string(RoutePolicy.gateway))
            let fresh = try await service.previewClaudeBackup(backup)
            let result = try await service.restore(.claude, confirming: fresh)
            XCTAssertEqual(result.source, archivedHeader == nil ? .other : .unknown)
            let restored = try parse(config, .claude)
            XCTAssertEqual(try restored.value(at: header), archivedHeader.map(RouteValue.string))
            XCTAssertEqual(try restored.value(at: ["env", "ANTHROPIC_BASE_URL"]), .string("https://private-provider.invalid"))
            XCTAssertEqual(try restored.value(at: ["env", "UNRELATED"]), .string("keep"))
        }
    }

    func testClaudeVerifiedHistoryIsASeparateChoiceAcrossBeeApplications() async throws {
        let fixture = try ToolRouteFixture(), service = fixture.service(), config = fixture.config(.claude)
        let third = #"{"model":"old","env":{"ANTHROPIC_BASE_URL":"https://other.invalid","ANTHROPIC_API_KEY":"sk-synthetic-prior"},"historicalOnly":1}"#
        let bee = #"{"model":"manual","env":{"ANTHROPIC_BASE_URL":"https://api.beeaicloud.com"},"hooks":{"local":true}}"#
        try write(third, to: config)
        _ = try await service.apply(.claude, model: "m1", key: firstKey)
        let initial = try await service.previewRestore(.claude)
        _ = try await service.restore(.claude, confirming: initial)
        try write(bee, to: config)
        let inactive = try await service.restoreOptions(.claude)
        XCTAssertNil(inactive.preview)
        XCTAssertEqual(inactive.earlier?.source, .other)
        XCTAssertTrue(inactive.canSelectBackup)
        // The more recent completed application and the new active baseline both began on Bee.
        _ = try await service.apply(.claude, model: "m2", key: secondKey)
        let backToBee = try await service.previewRestore(.claude)
        _ = try await service.restore(.claude, confirming: backToBee)
        _ = try await service.apply(.claude, model: "m3", key: firstKey)
        let options = try await fixture.service().restoreOptions(.claude)
        XCTAssertTrue(options.canSelectBackup)
        XCTAssertEqual(options.preview?.source, .bee)
        let earlier = try XCTUnwrap(options.earlier)
        XCTAssertEqual(earlier.origin, .history)
        XCTAssertEqual(earlier.source, .other)
        XCTAssertEqual(earlier.changes.first { $0.field == "env.ANTHROPIC_API_KEY" }?.restored, "已设置（隐藏）")
        let restored = try await service.restore(.claude, confirming: earlier)
        XCTAssertEqual(restored.source, .other)
        let document = try parse(config, .claude)
        XCTAssertNil(try document.value(at: ["historicalOnly"]))
        XCTAssertEqual(try document.value(at: ["model"]), .string("old"))
        XCTAssertEqual(try document.value(at: ["hooks", "local"]), .bool(true))
        let reusable = try await fixture.service().inspect(.claude)
        XCTAssertTrue(reusable.canReactivate)
    }

    func testClaudeSelectedBackupMergesOnlyOwnedValuesWithLocalMetadata() async throws {
        let fixture = try ToolRouteFixture(), service = fixture.service(), config = fixture.config(.claude)
        let backup = fixture.home.appendingPathComponent("settings.json.bak.20261109-154223.25167.9550")
        let current = #"{"model":"live","env":{"ANTHROPIC_BASE_URL":"https://api.beeaicloud.com","ANTHROPIC_AUTH_TOKEN":"sk-synthetic-fixture-A","LOCAL":"keep"},"hooks":{"local":true},"counter":9007199254740993}"#
        let archived = #"{"model":"older","apiKeyHelper":"private-helper-command","env":{"ANTHROPIC_BASE_URL":"https://username:password@provider.invalid/private-path?param=secret-query","ANTHROPIC_API_KEY":"sk-synthetic-backup","NEVER_IMPORT":"private-field"},"hooks":{"historical":true}}"#
        try write(current, to: config, mode: 0o700)
        try write(archived, to: backup, mode: 0o400)
        let attrs = try FileManager.default.attributesOfItem(atPath: config.path)
        let missing = try await service.restoreOptions(.claude)
        XCTAssertTrue(missing.canSelectBackup)
        XCTAssertNil(missing.preview)
        XCTAssertNil(missing.earlier)
        let preview = try await service.previewClaudeBackup(backup)
        XCTAssertEqual(preview.origin, .backupFile(backup))
        XCTAssertEqual(preview.source, .other)
        XCTAssertEqual(preview.changes.first { $0.field == "env.ANTHROPIC_BASE_URL" }?.restored, "provider.invalid")
        let display = String(reflecting: preview)
        for secret in ["sk-synthetic", "private-helper-command", "password", "username", "private-path", "secret-query", "private-field"] {
            XCTAssertFalse(display.contains(secret))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.storage.path))
        XCTAssertEqual(try Data(contentsOf: config), Data(current.utf8))
        let restored = try await service.restore(.claude, confirming: preview)
        XCTAssertEqual(restored.source, .other)
        XCTAssertFalse(restored.canReactivate)
        let after = try parse(config, .claude)
        XCTAssertEqual(try after.value(at: ["model"]), .string("older"))
        XCTAssertEqual(try after.value(at: ["env", "ANTHROPIC_API_KEY"]), .string("sk-synthetic-backup"))
        XCTAssertNil(try after.value(at: ["env", "ANTHROPIC_AUTH_TOKEN"]))
        XCTAssertEqual(try after.value(at: ["env", "LOCAL"]), .string("keep"))
        XCTAssertNil(try after.value(at: ["env", "NEVER_IMPORT"]))
        XCTAssertEqual(try after.value(at: ["hooks"]), .object(["local": .bool(true)]))
        XCTAssertEqual(try after.value(at: ["counter"]), .number("9007199254740993"))
        let afterAttrs = try FileManager.default.attributesOfItem(atPath: config.path)
        for key in [FileAttributeKey.posixPermissions, .ownerAccountID, .groupOwnerAccountID] {
            XCTAssertEqual(attrs[key] as? NSNumber, afterAttrs[key] as? NSNumber)
        }
        XCTAssertEqual(try Data(contentsOf: backup), Data(archived.utf8))
        XCTAssertEqual(try permissions(backup), 0o400)
        XCTAssertFalse(firstKeyInFiles(fixture.storage))
        try await rejects { try await service.restore(.claude, confirming: preview) }
    }

    func testClaudeBackupAndCurrentIdentityAreComparedAtConfirmationAndPublication() async throws {
        let fixture = try ToolRouteFixture(), service = fixture.service(), config = fixture.config(.claude)
        let backup = fixture.home.appendingPathComponent("settings.json.bak")
        let bee = #"{"env":{"ANTHROPIC_BASE_URL":"https://api.beeaicloud.com"},"hooks":"local"}"#
        let other = #"{"env":{"ANTHROPIC_BASE_URL":"https://elsewhere.invalid"},"model":"old"}"#
        for staged in [false, true] {
            for target in [config, backup] {
                try write(bee, to: config)
                try write(other, to: backup)
                let preview = try await service.previewClaudeBackup(backup)
                let replace: @Sendable () throws -> Void = {
                    // Content and mode deliberately match. A replacement still invalidates consent.
                    let bytes = try Data(contentsOf: target)
                    try bytes.write(to: target, options: .atomic)
                    guard chmod(target.path, 0o600) == 0 else { throw TestFault.fixture }
                }
                if !staged { try replace() }
                let confirming = fixture.service { if $0 == .staged && staged { try replace() } }
                try await rejects { try await confirming.restore(.claude, confirming: preview) }
                XCTAssertEqual(try Data(contentsOf: config), Data(bee.utf8))
                let status = try await service.inspect(.claude)
                XCTAssertEqual(status.source, .bee)
                XCTAssertFalse(status.canRestore)
            }
        }
        let stale = try await service.previewClaudeBackup(backup)
        try write(#"{"env":{"ANTHROPIC_BASE_URL":"https://api.beeaicloud.com"},"hooks":"external edit"}"#, to: config)
        try await rejects { try await service.restore(.claude, confirming: stale) }
        let fresh = try await service.previewClaudeBackup(backup)
        _ = try await service.restore(.claude, confirming: fresh)
        XCTAssertEqual(try parse(config, .claude).value(at: ["hooks"]), .string("external edit"))
    }

    func testClaudeInterruptedImportKeepsThePreWriteOrPostWriteJournal() async throws {
        for stop in [RouteCheckpoint.prepared, .replaced] {
            let fixture = try ToolRouteFixture(), config = fixture.config(.claude)
            let backup = fixture.home.appendingPathComponent("settings.json.bak")
            try write(#"{"env":{"ANTHROPIC_BASE_URL":"https://api.beeaicloud.com"},"keep":true}"#, to: config)
            try write(#"{"env":{"ANTHROPIC_BASE_URL":"https://earlier.invalid"}}"#, to: backup)
            let interrupted = fixture.service { if $0 == stop { throw TestFault.interrupted } }
            let preview = try await interrupted.previewClaudeBackup(backup)
            try await rejects { try await interrupted.restore(.claude, confirming: preview) }
            let reopened = fixture.service()
            let observed = try await reopened.inspect(.claude)
            XCTAssertEqual(observed.source, stop == .prepared ? .bee : .other)
            var document = try parse(config, .claude)
            try document.set(.string("post-interruption"), at: ["localNote"][...])
            try write(try document.encode(for: .claude), to: config)
            if stop == .prepared {
                let fresh = try await reopened.previewClaudeBackup(backup)
                _ = try await reopened.restore(.claude, confirming: fresh)
            }
            let final = try await reopened.inspect(.claude)
            XCTAssertEqual(final.source, .other)
            XCTAssertEqual(try parse(config, .claude).value(at: ["localNote"]), .string("post-interruption"))
        }
    }

    func testClaudeMissingUnsafeManagedAndUnreadableSourcesNeverBecomeBlankBackups() async throws {
        let fixture = try ToolRouteFixture(), service = fixture.service(), config = fixture.config(.claude)
        let backup = fixture.home.appendingPathComponent("before.bak")
        let bee = #"{"env":{"ANTHROPIC_BASE_URL":"https://api.beeaicloud.com"}}"#
        try write(bee, to: config)
        try await rejects { try await service.previewClaudeBackup(backup) }
        try await rejects { try await service.previewClaudeBackup(config) }
        for invalid in ["", " \n", "[]", #"{"env":[]}"#, #"{"env":{},"env":{}}"#, bee] {
            try write(invalid, to: backup)
            try await rejects { try await service.previewClaudeBackup(backup) }
        }
        let linked = fixture.home.appendingPathComponent("alias.bak")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: backup)
        try write("{}", to: backup)
        try await rejects { try await service.previewClaudeBackup(linked) }
        let explicitEmptyObject = try await service.previewClaudeBackup(backup)
        XCTAssertEqual(explicitEmptyObject.source, .official)
        XCTAssertEqual(explicitEmptyObject.changes.first { $0.field == "env.ANTHROPIC_BASE_URL" }?.restored, "缺省")
        let managed = config.deletingLastPathComponent().appendingPathComponent("managed-settings.json")
        try write("{}", to: managed)
        let blocked = try await service.inspect(.claude)
        XCTAssertFalse(blocked.canRestore)
        XCTAssertTrue(blocked.detail.contains("托管配置"))
        try await rejects { try await service.restoreOptions(.claude) }
        try await rejects { try await service.restore(.claude, confirming: explicitEmptyObject) }
        try FileManager.default.removeItem(at: managed)
        _ = try await service.apply(.claude, model: "bee", key: firstKey)
        let contents = try Data(contentsOf: config)
        let validOptions = try await service.restoreOptions(.claude)
        XCTAssertNotNil(validOptions.preview)
        let names = try FileManager.default.subpathsOfDirectory(atPath: fixture.storage.path)
        let snapshot = try XCTUnwrap(names.first { $0.hasSuffix(".snapshot") })
        try write("corrupt", to: fixture.storage.appendingPathComponent(snapshot))
        let corrupt = try await service.inspect(.claude)
        XCTAssertFalse(corrupt.canRestore)
        XCTAssertEqual(corrupt.detail, RouteProblem.damaged.message)
        try await rejects { try await service.previewClaudeBackup(backup) }
        XCTAssertEqual(try Data(contentsOf: config), contents)
    }

    private func rejects<T>(_ operation: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async throws {
        do { _ = try await operation(); XCTFail("expected rejection", file: file, line: line) }
        catch { XCTAssertFalse(error.localizedDescription.contains("sk-synthetic"), file: file, line: line) }
    }

    private func parse(_ url: URL, _ tool: ClientTool) throws -> RouteValue {
        try RouteValue.parse(Data(contentsOf: url), for: tool)
    }

    private func permissions(_ url: URL) throws -> UInt16 {
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw TestFault.fixture }
        return info.st_mode & 0o777
    }

    private func write(_ string: String, to url: URL, mode: UInt16 = 0o600) throws {
        try write(Data(string.utf8), to: url, mode: mode)
    }

    private func write(_ bytes: Data, to url: URL, mode: UInt16 = 0o600) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url, options: .atomic)
        guard chmod(url.path, mode) == 0 else { throw TestFault.fixture }
    }

    private func firstKeyInFiles(_ url: URL, containing key: String? = nil) -> Bool {
        let needle = Data((key ?? firstKey).utf8)
        let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey])
        while let item = files?.nextObject() as? URL {
            if let data = try? Data(contentsOf: item), data.range(of: needle) != nil { return true }
        }
        return false
    }
}

private enum TestFault: Error { case fixture, interrupted }

final class ToolRouteFixture {
    let home: URL
    let storage: URL
    fileprivate let vault = MemorySecrets()

    init() throws {
        home = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("beebridge-route-test-" + UUID().uuidString)
        storage = home.appendingPathComponent("BeeBridge")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: home) }

    func config(_ tool: ClientTool) -> URL {
        home.appendingPathComponent(tool == .codex ? ".codex/config.toml" : ".claude/settings.json")
    }

    func service(environment: [String: String] = [:], project: String? = nil,
                 checkpoint: @escaping @Sendable (RouteCheckpoint) throws -> Void = { _ in }) -> DesktopRouteService {
        let helper = home.appendingPathComponent("Signed test helper/BeeBridgeCredential")
        return DesktopRouteService(home: home.path, storage: storage.path, environment: environment,
                                   projectDirectory: project, secrets: vault.access,
                                   helper: { helper }, desktopHelper: { [storage] _ in CredentialHelper.location(in: storage.path, provider: .desktop) },
                                   checkpoint: checkpoint)
    }
}

private final class MemorySecrets: @unchecked Sendable {
    private let lock = NSLock()
    private var entries = [String: Data]()

    var access: RouteSecrets {
        .init(read: { item, account in self.lock.withLock { self.entries[item.rawValue + account] } },
              add: { data, item, account in
                  try self.lock.withLock {
                      let key = item.rawValue + account
                      guard self.entries[key] == nil else { throw TestFault.fixture }
                      self.entries[key] = data
                  }
              }, remove: { item, account in
                  _ = self.lock.withLock { self.entries.removeValue(forKey: item.rawValue + account) }
              })
    }
}
