import AppKit
import SwiftUI
import XCTest
@testable import BeeBridgeDesktop
#if SWIFT_PACKAGE
import CredentialVault
#endif

@MainActor
final class ClaudeDesktopGatewayTests: XCTestCase {
    func testSetupResumesAfterLoginAndExportsAProfileForDiscovery() async throws {
        let fixture = try GatewayFixture(cliInstalled: true, automaticConfiguration: false)
        let store = fixture.store
        try await fixture.start()
        XCTAssertFalse(store.hasManagedClaudeCLI)

        store.openClaudeDesktopGateway()
        XCTAssertEqual(store.sheet, .account)
        XCTAssertTrue(fixture.account.requests.isEmpty)
        store.connect()
        try await eventually { store.sheet == .claudeDesktopGateway && !store.busyBinding }
        XCTAssertEqual(store.selectedKeyID, 30)
        XCTAssertEqual(store.models, ["claude-sonnet-fixture", "route/claude-haiku-fixture"])
        XCTAssertTrue(store.selectedModel.isEmpty)
        let discoveryProfile = try XCTUnwrap(store.claudeDesktopImportProfile())
        let discoveryJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: discoveryProfile) as? [String: Any])
        XCTAssertNil(discoveryJSON["inferenceModels"])
        XCTAssertNil(discoveryJSON["modelDiscoveryEnabled"])
        XCTAssertNil(discoveryJSON["inferenceGatewayApiKey"])
        XCTAssertFalse(store.canApplyClaudeDesktopGateway)
        XCTAssertNotNil(store.claudeDesktopStatus?.detail)
        XCTAssertEqual(fixture.catalogRequests, ["POST /api/token/20/key", "GET /v1/models",
                                                  "POST /api/token/30/key", "GET /v1/models"])
        XCTAssertTrue(fixture.transfers.copied.isEmpty)
        XCTAssertTrue(fixture.transfers.opened.isEmpty)

        store.selectKey(40)
        try await eventually { store.selectedKeyID == 40 && !store.busyBinding }
        XCTAssertEqual(store.models, ["claude-opus-fixture", "route/custom\"model"])
        store.selectedModel = "route/custom\"model"
        store.claudeDesktopAliasTarget = "claude-opus-fixture"
        let profile = try XCTUnwrap(store.claudeDesktopImportProfile())
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: profile) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["inferenceProvider", "inferenceCredentialKind", "inferenceGatewayBaseUrl",
                                        "inferenceGatewayAuthScheme", "inferenceCustomHeaders", "inferenceModels"])
        XCTAssertEqual(json["inferenceProvider"] as? String, "gateway")
        XCTAssertEqual(json["inferenceCredentialKind"] as? String, "static")
        XCTAssertEqual(json["inferenceGatewayBaseUrl"] as? String, "https://api.beeaicloud.com")
        XCTAssertEqual(json["inferenceGatewayAuthScheme"] as? String, "x-api-key")
        XCTAssertEqual(json["inferenceCustomHeaders"] as? [String: String], [:])
        XCTAssertEqual(json["inferenceModels"] as? [[String: String]],
                       [["name": "route/custom\"model", "behavesAs": "claude-opus-fixture"]])
        XCTAssertTrue(fixture.transfers.copied.isEmpty)
        XCTAssertNil(store.claudeDesktopResult)
        try fixture.assertOriginalFiles()

        store.selectedModel = "SyntheticGateway40"
        XCTAssertNil(store.claudeDesktopImportProfile())
        store.selectedModel = "route/custom\"model"

        let requestsBeforeCopy = fixture.catalogRequests
        store.copyClaudeDesktopGatewayKey()
        XCTAssertEqual(fixture.transfers.copied, ["sk-SyntheticGateway40"])
        XCTAssertEqual(fixture.catalogRequests, requestsBeforeCopy)
        XCTAssertEqual(store.claudeApp.source, .unknown)
        XCTAssertTrue(store.history.isEmpty)
        try fixture.assertOriginalFiles()
    }

    func testFreshDesktopCanPreviewExportAndExplicitlyApplyAProfile() async throws {
        let fixture = try GatewayFixture(cliInstalled: true, firstSetup: true)
        let store = fixture.store
        try await fixture.openWithConnectedAccount()
        XCTAssertTrue(store.canApplyClaudeDesktopGateway)
        XCTAssertFalse(store.canRestoreClaudeDesktopGateway)
        XCTAssertNil(store.claudeDesktopStatus?.activeProfileName)
        XCTAssertNil(store.claudeDesktopResult)
        let draft = try XCTUnwrap(store.claudeDesktopImportProfile())
        let exported = try XCTUnwrap(JSONSerialization.jsonObject(with: draft) as? [String: Any])
        XCTAssertNil(exported["inferenceGatewayApiKey"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.metadata.deletingLastPathComponent().path))
        try fixture.assertOriginalFiles()

        store.applyClaudeDesktopGateway()
        try await eventually { store.claudeDesktopOperation == nil }
        XCTAssertEqual(store.claudeDesktopResult, .apply)
        XCTAssertNil(store.claudeDesktopOperationError)
        XCTAssertEqual(store.claudeDesktopStatus?.activeProfileName, "BeeBridge")
        XCTAssertNil(store.claudeDesktopStatus?.originalProfileName)
        XCTAssertEqual(try fixture.activeProfileName(), "BeeBridge")
        let saved = try fixture.savedProfile()
        XCTAssertEqual(saved["inferenceGatewayApiKey"] as? String, "sk-SyntheticGateway30")
        XCTAssertNil(saved["deploymentMode"])
        XCTAssertTrue(fixture.transfers.opened.isEmpty)
        XCTAssertTrue(fixture.transfers.copied.isEmpty)
        try fixture.assertOriginalFiles(metadataUnchanged: false)
    }

    func testOrdinaryClaudeOpenFromWindowAndMenuPreservesTheSelectedProfile() async throws {
        let fixture = try GatewayFixture(cliInstalled: true)
        let store = fixture.store
        _ = try await fixture.library.apply(key: "sk-SyntheticClaudeOpen")
        let metadata = try Data(contentsOf: fixture.metadata)
        let profile = try fixture.savedProfileData()
        let state = try Data(contentsOf: fixture.gatewayState)
        try await fixture.start()
        XCTAssertTrue(store.claudeDesktopStatus?.usingBeeBridge == true)

        var presentations = 0
        let center = DesktopToolRow(store: store, tool: .claude)
        let menu = DesktopToolRow(store: store, tool: .claude, compact: true, showConnectionCenter: { presentations += 1 })
        for (index, row) in [center, menu].enumerated() {
            row.performPrimaryAction()
            XCTAssertNil(store.sheet)
            try await eventually { fixture.transfers.opened.count >= index + 1 && store.openingTools.isEmpty }
            XCTAssertTrue(store.claudeDesktopStatus?.usingBeeBridge == true)
            XCTAssertEqual(try Data(contentsOf: fixture.metadata), metadata)
            XCTAssertEqual(try fixture.savedProfileData(), profile)
            XCTAssertEqual(try Data(contentsOf: fixture.gatewayState), state)
        }
        let app = try XCTUnwrap(InstallerCodexNPM.realURL(fixture.appURL))
        XCTAssertEqual(fixture.transfers.opened, [app, app])
        XCTAssertEqual(presentations, 0)
        XCTAssertTrue(fixture.account.requests.isEmpty)
        XCTAssertTrue(store.history.isEmpty)
        try fixture.assertOriginalFiles(metadataUnchanged: false)
    }

    func testDesktopOpenRemainsAvailableWhileViewingRestoreWithoutAnAccount() async throws {
        let fixture = try GatewayFixture()
        let store = fixture.store
        try await fixture.start()
        XCTAssertFalse(store.hasManagedClaudeCLI)

        store.openClaudeDesktopRestore()
        XCTAssertEqual(store.sheet, .claudeDesktopRestore)
        XCTAssertNotEqual(store.sheet?.id, DesktopSheet.conflict(.claude).id)
        XCTAssertNil(store.restorePreview)
        XCTAssertFalse(store.canConfirmClaudeDesktopRestore)
        store.confirmClaudeDesktopRestore()
        XCTAssertNil(store.claudeDesktopImportProfile())
        store.copyClaudeDesktopGatewayKey()
        store.performDesktopAction(.claude)
        try await eventually { !store.openingTools.contains(.claude) }
        let expected = try XCTUnwrap(InstallerCodexNPM.realURL(fixture.appURL))
        XCTAssertEqual(fixture.transfers.opened, [expected])
        XCTAssertTrue(fixture.transfers.copied.isEmpty)
        XCTAssertTrue(fixture.account.requests.isEmpty)
        XCTAssertEqual(store.sheet, .claudeDesktopRestore)
        XCTAssertEqual(store.claudeApp.source, .unknown)
        XCTAssertTrue(store.history.isEmpty)
        try fixture.assertOriginalFiles()
    }

    func testManualSelectionCancelsDiscoveryAndAnIncompatibleKeyCannotBeExported() async throws {
        let fixture = try GatewayFixture()
        let store = fixture.store
        let reply = try XCTUnwrap(fixture.account.reply)
        var releaseDefault: CheckedContinuation<Void, Never>?
        var defaultCatalogueCancelled: Bool?
        defer { releaseDefault?.resume() }
        fixture.account.reply = { request in
            if request.url?.path == "/v1/models",
               request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-SyntheticGateway20",
               releaseDefault == nil {
                await withCheckedContinuation { releaseDefault = $0 }
                defaultCatalogueCancelled = Task.isCancelled
            }
            return try await reply(request)
        }
        try await fixture.start()
        store.connect()
        try await eventually { store.account != nil && !store.busyAccount }
        store.openClaudeDesktopGateway()
        try await eventually { releaseDefault != nil }
        XCTAssertFalse(store.canPrepareClaudeDesktopGateway)
        store.selectKey(40)
        try await eventually { store.selectedKeyID == 40 && !store.busyBinding }
        releaseDefault?.resume()
        releaseDefault = nil
        try await eventually { defaultCatalogueCancelled != nil }
        XCTAssertEqual(defaultCatalogueCancelled, true)
        XCTAssertTrue(store.canPrepareClaudeDesktopGateway)

        // Switch the fixture back to its normal reply before explicitly selecting this same Key.
        fixture.account.reply = reply
        store.selectKey(20)
        try await eventually { store.selectedKeyID == 20 && !store.busyBinding }
        XCTAssertTrue(store.models.isEmpty)
        XCTAssertTrue(store.bindingMessage?.contains("Messages") == true)
        XCTAssertFalse(store.canPrepareClaudeDesktopGateway)
        XCTAssertNil(store.claudeDesktopImportProfile())
        store.copyClaudeDesktopGatewayKey()
        XCTAssertTrue(fixture.transfers.copied.isEmpty)
        try fixture.assertOriginalFiles()
    }

    func testExplicitApplyWhileClaudeIsRunningUsesSelectedOwnerKeyAndVerifiesTheSavedProfile() async throws {
        let fixture = try GatewayFixture(cliInstalled: true, running: true)
        let store = fixture.store
        try await fixture.openWithConnectedAccount()
        XCTAssertEqual(store.claudeDesktopStatus?.activeProfileName, "Prior Profile")
        XCTAssertTrue(store.claudeDesktopStatus?.isRunning == true)
        XCTAssertTrue(store.canApplyClaudeDesktopGateway)
        XCTAssertNil(store.claudeDesktopResult)
        try fixture.assertOriginalFiles()

        store.selectKey(40)
        try await eventually { store.selectedKeyID == 40 && !store.busyBinding }
        store.selectedModel = "route/custom\"model"
        store.claudeDesktopAliasTarget = "claude-opus-fixture"
        let requestsBeforeApply = fixture.catalogRequests.count
        store.applyClaudeDesktopGateway()
        store.applyClaudeDesktopGateway()
        try await eventually { store.claudeDesktopOperation == nil }
        XCTAssertEqual(Array(fixture.catalogRequests.dropFirst(requestsBeforeApply)), ["POST /api/token/40/key"])
        XCTAssertEqual(store.claudeDesktopResult, .apply)
        XCTAssertNil(store.claudeDesktopOperationError)
        XCTAssertTrue(store.claudeDesktopStatus?.usingBeeBridge == true)
        XCTAssertTrue(store.claudeDesktopStatus?.canRestore == true)
        XCTAssertTrue(store.claudeDesktopStatus?.isRunning == true)
        XCTAssertEqual(store.claudeDesktopStatus?.activeProfileName, "BeeBridge")
        XCTAssertEqual(store.claudeDesktopStatus?.originalProfileName, "Prior Profile")
        XCTAssertEqual(store.claudeDesktopStatus?.model, "route/custom\"model")
        let saved = try fixture.savedProfile()
        XCTAssertTrue(saved["inferenceGatewayApiKey"] as? String == "sk-SyntheticGateway40")
        XCTAssertEqual(saved["inferenceGatewayBaseUrl"] as? String, "https://api.beeaicloud.com")
        XCTAssertEqual(saved["inferenceModels"] as? [[String: String]],
                       [["name": "route/custom\"model", "behavesAs": "claude-opus-fixture"]])
        XCTAssertTrue(fixture.transfers.copied.isEmpty)
        XCTAssertTrue(fixture.transfers.opened.isEmpty)
        XCTAssertFalse(store.hasManagedClaudeCLI)
        XCTAssertTrue(store.history.isEmpty)
        try fixture.assertOriginalFiles(metadataUnchanged: false)
    }

    func testDiscoveryOnlyCatalogueCanApplyAndReadBackWithoutAModel() async throws {
        let fixture = try GatewayFixture()
        let store = fixture.store
        let reply = try XCTUnwrap(fixture.account.reply)
        fixture.account.reply = { request in
            if request.url?.path == "/v1/models",
               request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-SyntheticGateway30" {
                return (200, #"{"data":[{"id":"claude-sonnet-fixture","display_name":"Fixture Sonnet"}],"has_more":false}"#)
            }
            return try await reply(request)
        }

        try await fixture.openWithConnectedAccount()
        XCTAssertEqual(store.selectedKeyID, 30)
        XCTAssertTrue(store.selectedModel.isEmpty)
        XCTAssertNotNil(store.claudeDesktopImportProfile())
        store.applyClaudeDesktopGateway()
        try await eventually { store.claudeDesktopOperation == nil }
        XCTAssertEqual(store.claudeDesktopResult, .apply)
        XCTAssertEqual(store.claudeDesktopStatus?.conflict, false)
        XCTAssertEqual(store.claudeDesktopStatus?.canRestore, true)
        XCTAssertNil(store.claudeDesktopStatus?.model)
        XCTAssertNil(try fixture.savedProfile()["inferenceModels"])
        XCTAssertEqual(try fixture.savedProfile()["inferenceGatewayApiKey"] as? String, "sk-SyntheticGateway30")
        try fixture.assertOriginalFiles(metadataUnchanged: false)
    }

    func testEmptyCatalogueCanApplyAndRejectedKeyCannotReuseCachedVerification() async throws {
        let fixture = try GatewayFixture()
        let store = fixture.store
        let reply = try XCTUnwrap(fixture.account.reply)
        fixture.account.reply = { request in
            if request.url?.path == "/v1/models" {
                switch request.value(forHTTPHeaderField: "Authorization") {
                case "Bearer sk-SyntheticGateway30": return (200, #"{"data":[]}"#)
                case "Bearer sk-SyntheticGateway40": return (401, #"{"error":{"message":"Synthetic rejection"}}"#)
                default: break
                }
            }
            return try await reply(request)
        }
        try await fixture.openWithConnectedAccount()
        XCTAssertEqual(store.selectedKeyID, 30)
        XCTAssertTrue(store.models.isEmpty)
        XCTAssertTrue(store.canPrepareClaudeDesktopGateway)
        XCTAssertEqual(try fixture.account.credentials.readModelKey(accountID: 41, keyID: 30), "sk-SyntheticGateway30")
        XCTAssertNil(try fixture.account.credentials.readModelKey(accountID: 42, keyID: 30))
        store.selectKey(40)
        try await eventually { !store.busyBinding }
        XCTAssertFalse(store.canApplyClaudeDesktopGateway)
        XCTAssertNil(store.claudeDesktopImportProfile())
        XCTAssertNil(try fixture.account.credentials.readModelKey(accountID: 41, keyID: 40))
        try fixture.assertOriginalFiles()

        store.selectKey(30)
        try await eventually { store.canApplyClaudeDesktopGateway }
        store.applyClaudeDesktopGateway()
        try await eventually { store.claudeDesktopResult == .apply }
        XCTAssertNil(try fixture.savedProfile()["inferenceModels"])
    }

    func testAccountSwitchDuringApplyCannotWriteOrExportThePreviousKey() async throws {
        let fixture = try GatewayFixture()
        let store = fixture.store
        try await fixture.openWithConnectedAccount()
        let reply = try XCTUnwrap(fixture.account.reply)
        var release: CheckedContinuation<Void, Never>?
        defer { release?.resume() }
        fixture.account.reply = { request in
            if request.url?.path == "/api/token/30/key" {
                await withCheckedContinuation { release = $0 }
            }
            return try await reply(request)
        }
        store.applyClaudeDesktopGateway()
        try await eventually { release != nil }
        store.disconnect()
        fixture.account.reply = { [unowned account = fixture.account] request in
            if request.url?.path == "/api/user/self" { return account.profile(id: 42, quota: 1000) }
            return try await reply(request)
        }
        store.connect()
        try await eventually { store.account?.id == 42 && !store.busyAccount }
        release?.resume()
        release = nil
        try await eventually { store.claudeDesktopOperation == nil }
        XCTAssertFalse(store.hasVerifiedClaudeDesktopKey)
        XCTAssertNil(store.claudeDesktopImportProfile())
        XCTAssertNil(store.claudeDesktopResult)
        XCTAssertNil(try fixture.account.credentials.readModelKey(accountID: 42, keyID: 30))
        try fixture.assertOriginalFiles(recordsUnchanged: false)
    }

    func testSettingsCanRestoreOriginalProfileOfflineAfterConfirmation() async throws {
        let fixture = try GatewayFixture(running: true)
        let store = fixture.store
        try await fixture.openWithConnectedAccount()
        store.applyClaudeDesktopGateway()
        try await eventually { store.claudeDesktopResult == .apply && store.claudeDesktopOperation == nil }
        store.dismissSheet()
        store.disconnect()
        fixture.account.reply = { _ in throw URLError(.notConnectedToInternet) }
        XCTAssertNil(store.account)
        XCTAssertNil(store.sheet)
        let requestsBeforeRestore = fixture.account.requests

        store.recheckClaudeDesktopGateway()
        try await eventually { !store.checkingClaudeDesktopGateway }
        XCTAssertTrue(store.canRestoreClaudeDesktopGateway)
        let savedMetadata = try Data(contentsOf: fixture.metadata)
        store.openClaudeDesktopRestore()
        try await eventually { store.canConfirmClaudeDesktopRestore }
        XCTAssertEqual(store.claudeDesktopRestorePreview?.originalProfileName, "Prior Profile")
        XCTAssertEqual(try Data(contentsOf: fixture.metadata), savedMetadata)
        store.dismissSheet()
        store.confirmClaudeDesktopRestore()
        XCTAssertNil(store.claudeDesktopOperation)
        XCTAssertEqual(try Data(contentsOf: fixture.metadata), savedMetadata)

        store.openClaudeDesktopRestore()
        try await eventually { store.canConfirmClaudeDesktopRestore }
        store.confirmClaudeDesktopRestore()
        XCTAssertFalse(store.primaryDesktopAction(for: .claude).isEnabled)
        store.performDesktopAction(.claude)
        try await eventually { store.claudeDesktopOperation == nil }
        XCTAssertEqual(store.claudeDesktopResult, .restore)
        XCTAssertTrue(store.claudeDesktopNeedsRestart)
        XCTAssertNil(store.claudeDesktopOperationError)
        XCTAssertEqual(store.claudeDesktopStatus?.activeProfileName, "Prior Profile")
        XCTAssertEqual(store.claudeDesktopStatus?.usingBeeBridge, false)
        XCTAssertFalse(store.canRestoreClaudeDesktopGateway)
        XCTAssertEqual(fixture.account.requests, requestsBeforeRestore)
        XCTAssertTrue(fixture.transfers.opened.isEmpty)
        XCTAssertTrue(fixture.transfers.copied.isEmpty)
        XCTAssertEqual(try fixture.activeProfileName(), "Prior Profile")
        try fixture.assertOriginalFiles(metadataUnchanged: false, recordsUnchanged: false)
    }

    func testExpiredAuthorizationDuringApplyReturnsToConnectionWithoutWriting() async throws {
        let fixture = try GatewayFixture()
        let store = fixture.store
        try await fixture.openWithConnectedAccount()
        let reply = try XCTUnwrap(fixture.account.reply)
        fixture.account.reply = { request in
            if request.url?.path == "/api/token/30/key" {
                return (401, #"{"success":false,"code":"ACCESS_TOKEN_EXPIRED"}"#)
            }
            return try await reply(request)
        }

        store.applyClaudeDesktopGateway()
        try await eventually { store.claudeDesktopOperation == nil }
        XCTAssertEqual(store.sheet, .account)
        XCTAssertTrue(store.needsReconnect)
        XCTAssertFalse(store.canApplyClaudeDesktopGateway)
        XCTAssertNil(store.claudeDesktopResult)
        try fixture.assertOriginalFiles()
    }

    func testRotatedModelKeyRequiresReadingTheCatalogueAgainBeforeApplying() async throws {
        let fixture = try GatewayFixture()
        let store = fixture.store
        try await fixture.openWithConnectedAccount()
        let reply = try XCTUnwrap(fixture.account.reply)
        fixture.account.reply = { request in
            if request.url?.path == "/v1/models",
               request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-RotatedSyntheticGateway30" {
                return (200, #"{"data":[]}"#)
            }
            if request.url?.path == "/api/token/30/key" {
                return (200, #"{"success":true,"data":{"key":"sk-RotatedSyntheticGateway30"}}"#)
            }
            return try await reply(request)
        }

        store.applyClaudeDesktopGateway()
        try await eventually { store.claudeDesktopOperation == nil }
        XCTAssertEqual(store.sheet, .claudeDesktopGateway)
        XCTAssertTrue(store.bindingMessage?.contains("Key 已变化") == true)
        XCTAssertFalse(store.canApplyClaudeDesktopGateway)
        XCTAssertNil(store.claudeDesktopResult)
        try fixture.assertOriginalFiles()

        store.selectKey(30)
        try await eventually { store.canApplyClaudeDesktopGateway }
        store.applyClaudeDesktopGateway()
        try await eventually { store.claudeDesktopResult == .apply }
        XCTAssertEqual(try fixture.savedProfile()["inferenceGatewayApiKey"] as? String, "sk-RotatedSyntheticGateway30")
        XCTAssertNil(try fixture.savedProfile()["inferenceModels"])
    }

    func testExternalChangeAfterPreviewCannotBeReportedAsAnApplyOrRestore() async throws {
        let fixture = try GatewayFixture(running: true)
        let store = fixture.store
        try await fixture.openWithConnectedAccount()
        let changedBeforeApply = try fixture.renameActiveProfile("Changed in Claude Desktop")
        store.applyClaudeDesktopGateway()
        try await eventually { store.claudeDesktopOperation == nil }
        XCTAssertNotNil(store.claudeDesktopOperationError)
        XCTAssertNil(store.claudeDesktopResult)
        XCTAssertEqual(store.claudeDesktopStatus?.activeProfileName, "Changed in Claude Desktop")
        XCTAssertEqual(try Data(contentsOf: fixture.metadata), changedBeforeApply)

        store.recheckClaudeDesktopGateway()
        try await eventually { store.canApplyClaudeDesktopGateway }
        store.applyClaudeDesktopGateway()
        try await eventually { store.claudeDesktopResult == .apply && store.claudeDesktopOperation == nil }
        store.openClaudeDesktopRestore()
        try await eventually { store.canConfirmClaudeDesktopRestore }
        let changedBeforeRestore = try fixture.renameActiveProfile("Changed BeeBridge Profile")
        store.confirmClaudeDesktopRestore()
        try await eventually { store.claudeDesktopOperation == nil }
        XCTAssertNotNil(store.claudeDesktopOperationError)
        XCTAssertNil(store.claudeDesktopResult)
        XCTAssertEqual(try Data(contentsOf: fixture.metadata), changedBeforeRestore)
        XCTAssertTrue(store.claudeDesktopStatus?.usingBeeBridge == true)
        XCTAssertTrue(fixture.transfers.opened.isEmpty)
        try fixture.assertOriginalFiles(metadataUnchanged: false)
    }

    func testPreviewNeverFinishesAnInterruptedWriteUntilExplicitRepair() async throws {
        let fixture = try GatewayFixture(running: true, checkpoint: { phase in
            if case .profileWritten = phase { throw CocoaError(.fileWriteUnknown) }
        })
        let store = fixture.store
        try await fixture.openWithConnectedAccount()
        store.applyClaudeDesktopGateway()
        try await eventually { store.claudeDesktopOperation == nil }
        XCTAssertTrue(store.canRecoverClaudeDesktopGateway)
        XCTAssertNotNil(store.claudeDesktopOperationError)
        XCTAssertNil(store.claudeDesktopResult)
        XCTAssertEqual(try fixture.activeProfileName(), "Prior Profile")
        let requests = fixture.account.requests

        store.openClaudeDesktopRestore()
        try await eventually { !store.checkingClaudeDesktopGateway }
        XCTAssertEqual(try fixture.activeProfileName(), "Prior Profile")
        XCTAssertFalse(store.canRestoreClaudeDesktopGateway)
        XCTAssertTrue(store.canRecoverClaudeDesktopGateway)
        store.recoverClaudeDesktopGateway()
        try await eventually { store.claudeDesktopOperation == nil }
        XCTAssertEqual(store.claudeDesktopResult, .recover)
        XCTAssertTrue(store.canRestoreClaudeDesktopGateway)
        XCTAssertEqual(try fixture.activeProfileName(), "BeeBridge")
        XCTAssertEqual(fixture.account.requests, requests)
        XCTAssertTrue(fixture.transfers.opened.isEmpty)
        try fixture.assertOriginalFiles(metadataUnchanged: false)
    }

#if !SWIFT_PACKAGE
    func testMainWindowSheetCanApplyAndRestoreDiscoveryProfile() async throws {
        let fixture = try GatewayFixture(running: true)
        let store = fixture.store
        try await fixture.start()
        store.connect()
        try await eventually { store.account != nil && !store.busyAccount }

        let window = NSWindow(contentViewController: NSHostingController(rootView: DesktopWindowView(store: store)))
        window.setContentSize(NSSize(width: 1060, height: 720))
        window.center()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        store.openClaudeDesktopGateway()
        try await eventually { store.canApplyClaudeDesktopGateway && window.attachedSheet != nil }
        try await clickPrimaryButton(in: XCTUnwrap(window.attachedSheet))
        try await eventually { store.claudeDesktopResult == .apply && store.claudeDesktopOperation == nil }
        XCTAssertNil(store.claudeDesktopStatus?.model)
        XCTAssertEqual(store.claudeDesktopStatus?.conflict, false)
        XCTAssertNil(try fixture.savedProfile()["inferenceModels"])

        store.dismissSheet()
        try await eventually { window.attachedSheet == nil }
        store.openClaudeDesktopRestore()
        try await eventually { store.canConfirmClaudeDesktopRestore && window.attachedSheet != nil }
        try await clickPrimaryButton(in: XCTUnwrap(window.attachedSheet))
        try await eventually { store.claudeDesktopResult == .restore && store.claudeDesktopOperation == nil }
        XCTAssertEqual(try fixture.activeProfileName(), "Prior Profile")
        try fixture.assertOriginalFiles(metadataUnchanged: false)
    }

    private func clickPrimaryButton(in window: NSWindow) async throws {
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(100))
        let view = try XCTUnwrap(window.contentView)
        let y = view.isFlipped ? view.bounds.maxY - 36 : view.bounds.minY + 36
        let location = view.convert(NSPoint(x: view.bounds.maxX - 65, y: y), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        window.sendEvent(try event(.leftMouseDown))
    }
#endif

    func testDesktopGatewayControlsFitTheMainAndMenuRows() async throws {
        let fixture = try GatewayFixture(running: true)
        try await fixture.start()
        for label in ["当前配置 · Prior Profile", "当前配置 · 蜂桥"] {
            if label == "当前配置 · 蜂桥" {
                _ = try await fixture.library.apply(key: "sk-" + "SyntheticLayoutFixture")
                fixture.store.recheckClaudeDesktopGateway()
                try await eventually { fixture.store.claudeDesktopStatus?.usingBeeBridge == true }
            }
            for compact in [false, true] {
                let row = DesktopToolRow(store: fixture.store, tool: .claude, compact: compact)
                XCTAssertEqual(row.gatewayStatus, label)
                XCTAssertEqual(row.primaryTitle, "打开 Claude")
                let contentWidth: CGFloat = compact ? 288 : 498
                XCTAssertLessThanOrEqual(NSHostingView(rootView: row).fittingSize.width, contentWidth)
            }
        }
    }
}

@MainActor
private final class GatewayFixture {
    @MainActor final class Transfers {
        var copied: [String] = []
        var opened: [URL] = []
    }

    let account: AccountFixture
    let store: DesktopStore
    let appURL: URL
    let library: ClaudeDesktopGatewayLibrary
    let transfers: Transfers
    private let installer: InstallerFixture
    private let route: ToolRouteFixture
    private let cliInstalled: Bool
    private let firstSetup: Bool
    private let cliData = Data(#"{"env":{"ANTHROPIC_BASE_URL":"https://api.beeaicloud.com","ANTHROPIC_AUTH_TOKEN":"cli-fixture-key"}}"#.utf8)
    private let originalProfile = Data(#"{"inferenceProvider":"gateway","inferenceGatewayBaseUrl":"https://previous.invalid","inferenceGatewayApiKey":"previous-fixture-key","inferenceCustomHeaders":{"X-Tenant":"fixture"}}"#.utf8)
    private let activeProfile = Data(#"{"appliedId":"a8b00fbf-9842-4612-9ea6-218a5bb751ba","entries":[{"id":"a8b00fbf-9842-4612-9ea6-218a5bb751ba","name":"Prior Profile"}]}"#.utf8)
    private let priorProfiles: URL
    private var originalProfileURL: URL { priorProfiles.appendingPathComponent("a8b00fbf-9842-4612-9ea6-218a5bb751ba.json") }
    var metadata: URL { priorProfiles.appendingPathComponent("_meta.json") }
    var gatewayState: URL {
        let scope = routeDigest(Data(priorProfiles.path.utf8))
        return route.home.appendingPathComponent("gateway-state/\(scope)/state-v1.json")
    }

    init(cliInstalled: Bool = false, running: Bool = false, automaticConfiguration: Bool = true, firstSetup: Bool = false,
         checkpoint: @escaping @Sendable (ClaudeDesktopGatewayCheckpoint) throws -> Void = { _ in }) throws {
        let account = try AccountFixture(), route = try ToolRouteFixture(), installer = try InstallerFixture()
        self.account = account
        self.route = route
        self.installer = installer
        self.cliInstalled = cliInstalled
        self.firstSetup = firstSetup
        appURL = installer.home.appendingPathComponent("Applications/Claude.app")
        priorProfiles = route.home.appendingPathComponent("Claude-3p/configLibrary")
        let libraryPath = automaticConfiguration ? priorProfiles : route.home.appendingPathComponent("unsupported-profiles")
        library = ClaudeDesktopGatewayLibrary(
            libraryDirectory: libraryPath,
            stateDirectory: route.home.appendingPathComponent("gateway-state"), runningProcessIDs: { running ? [100] : [] }, checkpoint: checkpoint)
        let transfers = Transfers()
        self.transfers = transfers
        var dependencies = installer.dependencies
        dependencies.validateCode = { _, _, _, _, _ in }
        dependencies.run = { _ in .init(status: 0, output: Data("2.1.337 (Claude Code)\n".utf8)) }
        dependencies.openApplication = { transfers.opened.append($0) }
        let stats = DesktopUsageService(cacheDirectory: nil, now: { Date() }) { _, _ in throw URLError(.notConnectedToInternet) }
        store = DesktopStore(accounts: account.service, routes: route.service(), installer: .init(dependencies: dependencies),
                             stats: stats, recordsURL: route.home.appendingPathComponent("store.json"),
                             claudeDesktopGateway: .init(copyKey: { transfers.copied.append($0); return true }),
                             claudeDesktopLibrary: library)

        try installer.makeApp("Claude.app", identifier: "com.anthropic.claudefordesktop")
        if !firstSetup {
            try FileManager.default.createDirectory(at: priorProfiles, withIntermediateDirectories: true)
            try originalProfile.write(to: originalProfileURL)
            try activeProfile.write(to: metadata)
        }
        if !automaticConfiguration {
            try FileManager.default.createDirectory(at: libraryPath, withIntermediateDirectories: true)
            try Data(#"{"unsupportedSchema":1}"#.utf8).write(to: libraryPath.appendingPathComponent("_meta.json"))
        }
        if cliInstalled {
            try installer.makeCLI(.claude, text: "Verified CLI fixture")
            let settings = route.config(.claude)
            try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
            try cliData.write(to: settings)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settings.path)
        }

        account.reply = { [unowned account] request in
            switch request.url?.path {
            case "/api/token/", "/api/token":
                let keys = [10, 20, 30, 40].map { id in
                    #"{"id":\#(id),"name":"Fixture \#(id)","key":"ABCD**********WXYZ","status":\#(id == 10 ? 2 : 1),"expired_time":-1,"remain_quota":100,"unlimited_quota":true}"#
                }.joined(separator: ",")
                return (200, #"{"success":true,"data":{"page":1,"page_size":100,"total":4,"items":[\#(keys)]}}"#)
            case "/api/token/20/key", "/api/token/30/key", "/api/token/40/key":
                XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(account.token.pat)")
                let id = try XCTUnwrap(request.url?.deletingLastPathComponent().lastPathComponent)
                return (200, #"{"success":true,"data":{"key":"sk-SyntheticGateway\#(id)"}}"#)
            case "/v1/models":
                switch request.value(forHTTPHeaderField: "Authorization") {
                case "Bearer sk-SyntheticGateway20":
                    return (200, #"{"data":[{"id":"codex-only","supported_endpoint_types":["openai-response"]}]}"#)
                case "Bearer sk-SyntheticGateway30":
                    return (200, #"{"data":[{"id":"claude-sonnet-fixture","supported_endpoint_types":["anthropic"]},{"id":"route/claude-haiku-fixture","supported_endpoint_types":["anthropic"]}]}"#)
                case "Bearer sk-SyntheticGateway40":
                    return (200, #"{"data":[{"id":"claude-opus-fixture","supported_endpoint_types":["anthropic"]},{"id":"route/custom\"model","supported_endpoint_types":["anthropic"]}]}"#)
                default: throw URLError(.userAuthenticationRequired)
                }
            default: return try account.defaultReply(request)
            }
        }
    }

    deinit { installer.remove() }

    var catalogRequests: [String] {
        account.requests.filter { $0.hasSuffix("/key") || $0 == "GET /v1/models" }
    }

    func start() async throws {
        store.start()
        try await eventually {
            store.claudeApp.installed == true && store.claudeDesktopStatus != nil && !store.checkingClaudeDesktopGateway
        }
    }

    func openWithConnectedAccount() async throws {
        try await start()
        store.openClaudeDesktopGateway()
        XCTAssertEqual(store.sheet, .account)
        store.connect()
        try await eventually { store.sheet == .claudeDesktopGateway && store.canApplyClaudeDesktopGateway }
    }

    func activeProfileName() throws -> String? {
        let data = try metadataObject()
        return (data["entries"] as? [[String: String]])?.first { $0["id"] == (data["appliedId"] as? String) }?["name"]
    }

    func renameActiveProfile(_ title: String) throws -> Data {
        var data = try metadataObject()
        var entries = try XCTUnwrap(data["entries"] as? [[String: String]])
        let id = try XCTUnwrap(data["appliedId"] as? String)
        let index = try XCTUnwrap(entries.firstIndex { $0["id"] == id })
        entries[index]["name"] = title
        data["entries"] = entries
        let edited = try JSONSerialization.data(withJSONObject: data, options: .sortedKeys)
        try edited.write(to: metadata, options: .atomic)
        return edited
    }

    func savedProfile() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: savedProfileData()) as? [String: Any])
    }

    func savedProfileData() throws -> Data {
        let id = try XCTUnwrap(metadataObject()["appliedId"] as? String)
        return try Data(contentsOf: priorProfiles.appendingPathComponent(id + ".json"))
    }

    private func metadataObject() throws -> [String: Any] {
        let data = try Data(contentsOf: metadata)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func assertOriginalFiles(metadataUnchanged: Bool = true, recordsUnchanged: Bool = true,
                             file: StaticString = #filePath, line: UInt = #line) throws {
        if firstSetup {
            XCTAssertFalse(FileManager.default.fileExists(atPath: originalProfileURL.path), file: file, line: line)
            if metadataUnchanged { XCTAssertFalse(FileManager.default.fileExists(atPath: metadata.path), file: file, line: line) }
        } else {
            XCTAssertEqual(try Data(contentsOf: originalProfileURL), originalProfile, file: file, line: line)
            if metadataUnchanged {
                XCTAssertEqual(try Data(contentsOf: metadata), activeProfile, file: file, line: line)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: priorProfiles.path).sorted(),
                               ["_meta.json", originalProfileURL.lastPathComponent], file: file, line: line)
            }
        }
        if cliInstalled {
            XCTAssertEqual(try Data(contentsOf: route.config(.claude)), cliData, file: file, line: line)
        } else {
            XCTAssertFalse(FileManager.default.fileExists(atPath: route.config(.claude).path), file: file, line: line)
        }
        if recordsUnchanged {
            XCTAssertFalse(FileManager.default.fileExists(atPath: route.home.appendingPathComponent("store.json").path), file: file, line: line)
        }
    }
}

@MainActor
private func eventually(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
    let deadline = ContinuousClock.now + .seconds(4)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    guard condition() else {
        XCTFail("The expected Claude Desktop Gateway state was not reached", file: file, line: line)
        throw URLError(.timedOut)
    }
}
