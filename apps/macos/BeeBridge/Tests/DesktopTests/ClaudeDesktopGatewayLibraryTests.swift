import Darwin
import Foundation
import XCTest
@testable import BeeBridgeDesktop
#if SWIFT_PACKAGE
import CredentialVault
#endif

final class ClaudeDesktopGatewayLibraryTests: XCTestCase {
    func testFreshLibraryIsCreatedOnlyOnApplyAndRestoresToNoActiveProfile() async throws {
        let fixture = try Fixture(initialized: false)
        let firstParty = fixture.root.appendingPathComponent("Claude/claude_desktop_config.json")
        let firstPartyConfig = Data(#"{"deploymentMode":"1p","customSetting":"fixture"}"#.utf8)
        try fixture.write(firstPartyConfig, to: firstParty)
        let service = fixture.service()
        let before = try await service.inspect()
        XCTAssertTrue(before.canApply)
        XCTAssertFalse(before.usingBeeBridge)
        XCTAssertFalse(before.canRestore)
        XCTAssertFalse(before.canRecover)
        XCTAssertNil(before.activeProfileName)
        XCTAssertNil(before.detail)
        await rejects(.noRestore) { _ = try await service.restore() }
        await rejects(.noRestore) { _ = try await service.recover() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.library.deletingLastPathComponent().path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.path))

        let applied = try await service.apply(key: "sk-SyntheticFirstSetup", expecting: before)
        XCTAssertTrue(applied.usingBeeBridge)
        XCTAssertTrue(applied.canRestore)
        XCTAssertNil(applied.originalProfileName)
        XCTAssertEqual(applied.activeProfileName, "BeeBridge")
        let id = try fixture.activeID()
        XCTAssertEqual(try fixture.profileFiles(), [id])
        XCTAssertEqual(try fixture.metadata(), ["appliedId": .string(id),
                                              "entries": .array([.object(["id": .string(id), "name": .string("BeeBridge")])])])
        let profile = try fixture.profile(id)
        XCTAssertEqual(profile["inferenceGatewayApiKey"], .string("sk-SyntheticFirstSetup"))
        XCTAssertNil(profile["inferenceModels"])
        XCTAssertNil(profile["deploymentMode"])
        XCTAssertEqual(try fixture.mode(fixture.library), 0o700)
        XCTAssertEqual(try fixture.mode(fixture.library.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(try fixture.mode(fixture.meta), 0o600)
        XCTAssertEqual(try fixture.mode(fixture.file(id)), 0o600)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.library.deletingLastPathComponent()
            .appendingPathComponent("claude_desktop_config.json").path))
        try fixture.assertPrivateJournal()

        let restarted = fixture.service()
        let readback = try await restarted.inspect()
        XCTAssertEqual(readback, applied)
        let restored = try await restarted.restore(expecting: readback)
        XCTAssertFalse(restored.usingBeeBridge)
        XCTAssertFalse(restored.canRestore)
        XCTAssertNil(restored.activeProfileName)
        XCTAssertEqual(try fixture.activeID(), "")
        XCTAssertEqual(try fixture.profile(id), profile)

        _ = try await restarted.apply(key: "sk-SyntheticFirstSetupAgain", expecting: restored)
        XCTAssertEqual(try fixture.activeID(), id)
        XCTAssertEqual(try fixture.profileFiles(), [id])
        XCTAssertEqual(try Data(contentsOf: firstParty), firstPartyConfig)
    }

    func testPreviouslyRegisteredLibraryCannotBecomeAFreshInstall() async throws {
        let fixture = try Fixture(initialized: false)
        let service = fixture.service()
        _ = try await service.apply(key: "sk-SyntheticPreviouslyRegistered")
        try FileManager.default.removeItem(at: fixture.library)
        let before = try fixture.diskSnapshot()
        let missing = try await service.inspect()
        XCTAssertTrue(missing.conflict)
        XCTAssertFalse(missing.canApply)
        await rejects(.conflict) { _ = try await service.apply(key: "sk-SyntheticShouldNotRecreate") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.library.path))
        XCTAssertEqual(try fixture.diskSnapshot(), before)
    }

    func testFreshPreviewDetectsAProfileThatClaudeCreatedBeforeApply() async throws {
        let fixture = try Fixture(initialized: false)
        let service = fixture.service()
        await rejects(.invalidSelection) { _ = try await service.apply(key: "invalid-key") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.library.path))
        let preview = try await service.inspect()
        try fixture.initializeOriginal()
        let manual = try fixture.diskSnapshot()
        await rejects(.conflict) { _ = try await service.apply(key: "sk-SyntheticStaleFresh", expecting: preview) }
        XCTAssertEqual(try fixture.diskSnapshot(), manual)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.path))

        let refreshed = try await service.inspect()
        XCTAssertEqual(refreshed.activeProfileName, "Original")
        let applied = try await service.apply(key: "sk-SyntheticFreshWithPrior", expecting: refreshed)
        XCTAssertEqual(applied.originalProfileName, "Original")
        _ = try await service.restore(expecting: applied)
        XCTAssertEqual(try fixture.activeID(), Fixture.originalID)
        try fixture.assertOriginalAndExtras()
    }

    func testEmptyPrivateLibraryCanBeInitializedWithoutAPriorIndex() async throws {
        let fixture = try Fixture(initialized: false)
        try FileManager.default.createDirectory(at: fixture.library, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let service = fixture.service()
        let preview = try await service.inspect()
        XCTAssertTrue(preview.canApply)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.meta.path))
        let applied = try await service.apply(key: "sk-SyntheticEmptyUnindexed", expecting: preview)
        XCTAssertTrue(applied.usingBeeBridge)
        XCTAssertEqual(try fixture.profileFiles().count, 1)
    }

    func testFreshApplyRespectsManagedPreferencesAndAnUnsafeLibraryParent() async throws {
        let fixture = try Fixture(initialized: false)
        let parent = fixture.library.deletingLastPathComponent()
        let managed = fixture.root.appendingPathComponent("managed.plist")
        let service = fixture.service(managed: [managed])
        let preview = try await service.inspect()
        XCTAssertTrue(preview.canApply)
        try fixture.writePlist(["disableDeploymentModeChooser": true], to: managed)
        let blocked = try await service.inspect()
        XCTAssertFalse(blocked.canApply)
        await rejects(.managed) { _ = try await service.apply(key: "sk-SyntheticManagedFirstSetup", expecting: preview) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: parent.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.path))

        try FileManager.default.removeItem(at: managed)
        let personal = fixture.root.appendingPathComponent("Claude")
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: personal)
        let linked = try await service.inspect()
        XCTAssertTrue(linked.conflict)
        do {
            _ = try await service.apply(key: "sk-SyntheticLinkedFirstSetup")
            XCTFail("Expected an unsafe path error")
        } catch let issue as RouteProblem {
            XCTAssertEqual(issue.message, RouteProblem.unsafe.message)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: personal.path), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.path))
    }

    func testInterruptedFirstApplyIsRecoveredOnlyAfterExplicitRepair() async throws {
        for phase: ClaudeDesktopGatewayCheckpoint in [.prepared, .beforeProfile, .profileWritten, .beforeMetadata, .metadataWritten] {
            let fixture = try Fixture(initialized: false)
            let interrupted = fixture.service(checkpoint: { if $0 == phase { throw Failure.interrupted } })
            do {
                _ = try await interrupted.apply(key: "sk-SyntheticInterruptedFirstSetup")
                XCTFail("Expected an interruption")
            } catch Failure.interrupted {}
            let service = fixture.service()
            let files = try fixture.diskSnapshot()
            let pending = try await service.inspect()
            XCTAssertTrue(pending.canRecover)
            XCTAssertFalse(pending.canApply)
            XCTAssertEqual(pending.usingBeeBridge, phase == .metadataWritten)
            XCTAssertEqual(try fixture.diskSnapshot(), files)
            await rejects(.pending) { _ = try await service.apply(key: "sk-SyntheticPendingFirstSetup") }

            let repaired = try await service.recover(expecting: pending)
            XCTAssertTrue(repaired.canApply)
            XCTAssertFalse(repaired.canRecover)
            XCTAssertEqual(repaired.canRestore, repaired.usingBeeBridge)
            if phase == .prepared || phase == .beforeProfile {
                XCTAssertFalse(repaired.usingBeeBridge)
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.meta.path))
                XCTAssertEqual(try fixture.profileFiles(), [])
                let retried = try await service.apply(key: "sk-SyntheticRetriedFirstSetup", expecting: repaired)
                XCTAssertTrue(retried.usingBeeBridge)
            } else {
                XCTAssertTrue(repaired.usingBeeBridge)
                XCTAssertEqual(try fixture.profileFiles(), [try fixture.activeID()])
                XCTAssertEqual(try fixture.mode(fixture.meta), 0o600)
            }
            try fixture.assertPrivateJournal()
        }
    }

    func testClaudeCanInitializeItsOwnProfileDuringFirstApplyWithoutBeingOverwritten() async throws {
        let fixture = try Fixture(initialized: false)
        let racing = fixture.service(checkpoint: { phase in
            if phase == .beforeMetadata { try fixture.initializeOriginal() }
        })
        do {
            _ = try await racing.apply(key: "sk-SyntheticRacedFirstSetup")
            XCTFail("Expected a conflict")
        } catch let issue as RouteProblem {
            XCTAssertEqual(issue.message, RouteProblem.drift.message)
        }
        let manual = try Data(contentsOf: fixture.meta)
        let service = fixture.service()
        let pending = try await service.inspect()
        XCTAssertTrue(pending.canRecover)
        XCTAssertFalse(pending.usingBeeBridge)
        XCTAssertEqual(try fixture.profileFiles().count, 2)
        let repaired = try await service.recover(expecting: pending)
        XCTAssertFalse(repaired.usingBeeBridge)
        XCTAssertEqual(repaired.activeProfileName, "Original")
        XCTAssertEqual(try Data(contentsOf: fixture.meta), manual)
        XCTAssertEqual(try fixture.profileFiles(), [Fixture.originalID])
        try fixture.assertOriginalAndExtras()
    }

    func testFirstApplyWithIndependentJournalsUsesTheSameLibraryLock() async throws {
        let fixture = try Fixture(initialized: false)
        let preview = try await fixture.service().inspect()
        let independentlyScoped = ClaudeDesktopGatewayLibrary(libraryDirectory: fixture.library,
            stateDirectory: fixture.root.appendingPathComponent("other-journal"))
        let secondPreview = try await independentlyScoped.inspect()
        let prepared = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let first = fixture.service(checkpoint: { phase in
            guard phase == .prepared else { return }
            prepared.signal()
            guard resume.wait(timeout: .now() + 8) == .success else { throw Failure.interrupted }
        })
        let inFlight = Task.detached { try await first.apply(key: "sk-SyntheticFirstWriter", expecting: preview) }
        defer { resume.signal() }
        XCTAssertEqual(prepared.wait(timeout: .now() + 8), .success)
        await rejects(.busy) {
            _ = try await independentlyScoped.apply(key: "sk-SyntheticSecondWriter", expecting: secondPreview)
        }
        resume.signal()
        let applied = try await inFlight.value
        XCTAssertTrue(applied.usingBeeBridge)
        let id = try fixture.activeID()
        XCTAssertEqual(try fixture.profileFiles(), [id])
        await rejects(.conflict) {
            _ = try await independentlyScoped.apply(key: "sk-SyntheticSecondWriter", expecting: secondPreview)
        }
        XCTAssertEqual(try fixture.profile(id)["inferenceGatewayApiKey"], .string("sk-SyntheticFirstWriter"))
    }

    func testRunningClaudeCanApplyUpdateAndRestoreItsPreviousProfile() async throws {
        let fixture = try Fixture()
        let library = fixture.service(running: { true })
        let before = try await library.inspect()
        XCTAssertTrue(before.canApply)
        XCTAssertTrue(before.isRunning)
        XCTAssertFalse(before.usingBeeBridge)
        XCTAssertEqual(before.activeProfileName, "Original")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.path))

        let applied = try await library.apply(model: "claude-sonnet-test", key: "sk-SyntheticBeeBridgeOne", expecting: before)
        XCTAssertTrue(applied.usingBeeBridge)
        XCTAssertTrue(applied.canRestore)
        XCTAssertTrue(applied.isRunning)
        XCTAssertEqual(applied.model, "claude-sonnet-test")
        XCTAssertEqual(applied.activeProfileName, "BeeBridge")
        XCTAssertEqual(applied.originalProfileName, "Original")
        let id = try fixture.activeID()
        XCTAssertNotNil(UUID(uuidString: id))
        XCTAssertNotEqual(id, Fixture.originalID)
        let profile = try fixture.profile(id)
        XCTAssertEqual(Set(profile.keys), ["inferenceProvider", "inferenceCredentialKind", "inferenceGatewayBaseUrl",
                                           "inferenceGatewayAuthScheme", "inferenceGatewayApiKey", "inferenceCustomHeaders", "inferenceModels"])
        XCTAssertEqual(profile["inferenceProvider"]?.string, "gateway")
        XCTAssertEqual(profile["inferenceCredentialKind"]?.string, "static")
        XCTAssertEqual(profile["inferenceGatewayBaseUrl"]?.string, "https://api.beeaicloud.com")
        XCTAssertEqual(profile["inferenceGatewayAuthScheme"]?.string, "x-api-key")
        XCTAssertEqual(profile["inferenceGatewayApiKey"]?.string, "sk-SyntheticBeeBridgeOne")
        XCTAssertEqual(profile["inferenceCustomHeaders"], .object([:]))
        XCTAssertEqual(try fixture.mode(fixture.file(id)), 0o600)
        try fixture.assertOriginalAndExtras()

        // Simulate the vendor sealing the credential and the user renaming the BeeBridge Profile.
        var sealed = profile
        sealed["inferenceGatewayApiKey"] = .string("__sealed__:v1:synthetic")
        sealed["deploymentDisplayName"] = .string("Personal display name")
        try fixture.write(.object(sealed), to: fixture.file(id))
        try fixture.editMeta { meta in
            guard case .array(let entries) = meta["entries"] else { throw Failure.fixture }
            meta["entries"] = .array(entries.map { entry in
                guard var values = entry.object, values["id"]?.string == id else { return entry }
                values["name"] = .string("My BeeBridge")
                values["futureEntryKey"] = .number("9007199254740993")
                return .object(values)
            })
        }
        let selected = try await library.inspect()
        let updated = try await library.apply(model: "claude-haiku-test", key: "sk-SyntheticBeeBridgeTwo", expecting: selected)
        XCTAssertEqual(updated.model, "claude-haiku-test")
        XCTAssertEqual(updated.originalProfileName, "Original")
        XCTAssertEqual(updated.activeProfileName, "My BeeBridge")
        XCTAssertEqual(try fixture.activeID(), id)
        XCTAssertEqual(try fixture.profile(id)["inferenceGatewayApiKey"]?.string, "sk-SyntheticBeeBridgeTwo")
        XCTAssertEqual(try fixture.profile(id)["deploymentDisplayName"]?.string, "Personal display name")
        let afterUpdate = try Data(contentsOf: fixture.file(id))

        let restored = try await fixture.service(running: { true }).restore(expecting: updated)
        XCTAssertFalse(restored.usingBeeBridge)
        XCTAssertFalse(restored.canRestore)
        XCTAssertTrue(restored.isRunning)
        XCTAssertEqual(try fixture.activeID(), Fixture.originalID)
        XCTAssertEqual(try Data(contentsOf: fixture.file(id)), afterUpdate)
        try fixture.assertOriginalAndExtras()
        try fixture.assertPrivateJournal()
    }

    func testWorkAttributionSurvivesBeeBridgeRestartAndWaitsForClaudeRelaunch() async throws {
        let fixture = try Fixture()
        let closed = fixture.service()
        let personal = ToolKeyAttribution(accountID: 41, reference: .personal(id: 1), name: "Personal", masked: "****0001", workspaceName: nil)
        let work = ToolKeyAttribution(accountID: 41,
                                      reference: .workspace(tenantID: UUID(), memberID: UUID(), workUserID: "42", keyID: UUID()),
                                      name: "Work", masked: "****0002", workspaceName: "Workspace")
        _ = try await closed.apply(model: "test-model", behavesAs: "sonnet", key: "sk-SyntheticPersonal", attribution: personal)
        let running = fixture.service(running: { true })
        let previous = try await running.inspect()
        _ = try await running.apply(model: previous.model, behavesAs: previous.modelAlias, key: "sk-SyntheticWork",
                                   expecting: previous, attribution: work)
        let stillRunning = try await fixture.service(running: { true }).inspect()
        XCTAssertTrue(stillRunning.waitingForRelaunch)
        XCTAssertEqual(stillRunning.previousAttribution, personal)
        XCTAssertEqual(stillRunning.attribution, work)
        XCTAssertEqual(stillRunning.modelAlias, "sonnet")
        let stopped = try await closed.inspect()
        XCTAssertTrue(stopped.waitingForLaunch)
        XCTAssertFalse(stopped.waitingForRelaunch)
        let restarted = ClaudeDesktopGatewayLibrary(libraryDirectory: fixture.library, stateDirectory: fixture.state,
                                                   runningProcessIDs: { [101] })
        let loaded = try await restarted.inspect()
        XCTAssertFalse(loaded.waitingForLaunch)
        XCTAssertFalse(loaded.waitingForRelaunch)
        XCTAssertEqual(loaded.attribution, work)
        let id = try fixture.activeID()
        var externallyEdited = try fixture.profile(id)
        externallyEdited["inferenceGatewayApiKey"] = .string("sk-SyntheticExternalReplacement")
        try fixture.write(.object(externallyEdited), to: fixture.file(id))
        let changed = try await restarted.inspect()
        XCTAssertNil(changed.attribution)
        _ = try await restarted.restore(expecting: changed)
        XCTAssertEqual(try fixture.activeID(), Fixture.originalID)
    }

    func testReapplyingBuild10ProfileEnablesDiscoveryAndPreservesItsOriginal() async throws {
        let fixture = try Fixture()
        let library = fixture.service()
        _ = try await library.apply(model: "claude-old-build10", key: "sk-SyntheticBuild10")
        let beeID = try fixture.activeID()
        var legacy = try fixture.profile(beeID)
        legacy["inferenceGatewayApiKey"] = .string("__sealed__:v1:synthetic")
        legacy["modelDiscoveryEnabled"] = .bool(false)
        legacy["deploymentDisplayName"] = .string("Personal fixture")
        try fixture.write(.object(legacy), to: fixture.file(beeID))
        let metadata = try Data(contentsOf: fixture.meta)
        let legacyBytes = try Data(contentsOf: fixture.file(beeID))

        let preview = try await library.inspect()
        XCTAssertTrue(preview.canApply)
        XCTAssertTrue(preview.canRestore)
        XCTAssertEqual(preview.model, "claude-old-build10")
        XCTAssertTrue(preview.modelDiscoveryDisabled)
        XCTAssertEqual(try Data(contentsOf: fixture.file(beeID)), legacyBytes)

        let updated = try await fixture.service().apply(key: "sk-SyntheticDiscovery11", expecting: preview)
        XCTAssertTrue(updated.usingBeeBridge)
        XCTAssertTrue(updated.canRestore)
        XCTAssertFalse(updated.conflict)
        XCTAssertNil(updated.model)
        XCTAssertFalse(updated.modelDiscoveryDisabled)
        XCTAssertEqual(try fixture.activeID(), beeID)
        XCTAssertEqual(try Data(contentsOf: fixture.meta), metadata)
        let refreshed = try fixture.profile(beeID)
        XCTAssertNil(refreshed["inferenceModels"])
        XCTAssertNil(refreshed["modelDiscoveryEnabled"])
        XCTAssertEqual(refreshed["deploymentDisplayName"], legacy["deploymentDisplayName"])
        XCTAssertEqual(refreshed["inferenceGatewayApiKey"], .string("sk-SyntheticDiscovery11"))

        let restored = try await library.restore(expecting: updated)
        XCTAssertFalse(restored.usingBeeBridge)
        XCTAssertEqual(try fixture.activeID(), Fixture.originalID)
        XCTAssertEqual(try fixture.profile(beeID), refreshed)
        try fixture.assertOriginalAndExtras()
    }

    func testReadbackAcceptsLegacyStringEntriesAndAnEmptyModelList() async throws {
        let fixture = try Fixture()
        let library = fixture.service()
        _ = try await library.apply(key: "sk-SyntheticReadback")
        let id = try fixture.activeID()
        var saved = try fixture.profile(id)
        saved["inferenceModels"] = .array([.string("claude-legacy-fixture")])
        try fixture.write(.object(saved), to: fixture.file(id))
        let explicit = try await library.inspect()
        XCTAssertEqual(explicit.model, "claude-legacy-fixture")
        XCTAssertTrue(explicit.canRestore)

        saved["inferenceModels"] = .array([])
        try fixture.write(.object(saved), to: fixture.file(id))
        let discovery = try await library.inspect()
        XCTAssertNil(discovery.model)
        XCTAssertTrue(discovery.canRestore)
        XCTAssertFalse(discovery.conflict)
    }

    func testEmptyInitializedLibraryCanBeRestoredToItsEmptyAppliedPointer() async throws {
        let fixture = try Fixture()
        try fixture.editMeta { meta in meta["appliedId"] = .string(""); meta["entries"] = .array([]) }
        let service = fixture.service()
        let initial = try await service.inspect()
        XCTAssertTrue(initial.canApply)
        let applied = try await service.apply(model: "claude-test", key: "sk-SyntheticEmptyLibrary", expecting: initial)
        XCTAssertTrue(applied.canRestore)
        let restored = try await service.restore(expecting: applied)
        XCTAssertFalse(restored.usingBeeBridge)
        XCTAssertTrue(restored.canApply)
        XCTAssertEqual(try fixture.activeID(), "")
        XCTAssertEqual(try fixture.profileFiles().count, 2)
    }

    func testPreviewRejectsMetadataReplacementAndOriginalProfileDrift() async throws {
        let fixture = try Fixture()
        let service = fixture.service()
        let initial = try await service.inspect()
        let running = try await fixture.service(running: { true }).inspect()
        XCTAssertTrue(running.matchesLocalConfiguration(initial))
        let originalMeta = try Data(contentsOf: fixture.meta)
        try fixture.write(originalMeta, to: fixture.meta)
        let replaced = try await service.inspect()
        XCTAssertFalse(replaced.matchesLocalConfiguration(initial))
        await rejects(.conflict) {
            _ = try await service.apply(model: "claude-test", key: "sk-SyntheticStaleMeta", expecting: initial)
        }
        XCTAssertEqual(try fixture.activeID(), Fixture.originalID)
        XCTAssertEqual(try fixture.profileFiles(), [Fixture.originalID])

        let applied = try await service.apply(model: "claude-test", key: "sk-SyntheticRestore")
        let beeID = try fixture.activeID()
        try fixture.write(Data("opaque-replacement".utf8), to: fixture.file(Fixture.originalID))
        await rejects(.conflict) { _ = try await service.restore(expecting: applied) }
        XCTAssertEqual(try fixture.activeID(), beeID)
        let refreshed = try await service.inspect()
        XCTAssertTrue(refreshed.canRestore)
        _ = try await service.restore(expecting: refreshed)
        XCTAssertEqual(try fixture.activeID(), Fixture.originalID)
        XCTAssertEqual(try Data(contentsOf: fixture.file(Fixture.originalID)), Data("opaque-replacement".utf8))
    }

    func testMissingOriginalAndModifiedBeeBridgeRouteRefuseToOverwrite() async throws {
        let fixture = try Fixture()
        let service = fixture.service()
        _ = try await service.apply(model: "claude-test", key: "sk-SyntheticConflict")
        let beeID = try fixture.activeID()
        let before = try Data(contentsOf: fixture.meta)
        try FileManager.default.removeItem(at: fixture.file(Fixture.originalID))
        let missing = try await service.inspect()
        XCTAssertTrue(missing.conflict)
        XCTAssertFalse(missing.canRestore)
        await rejects(.missingOriginal) { _ = try await service.restore() }
        XCTAssertEqual(try Data(contentsOf: fixture.meta), before)

        try fixture.write(Data("opaque-original".utf8), to: fixture.file(Fixture.originalID))
        var edited = try fixture.profile(beeID)
        edited["inferenceGatewayBaseUrl"] = .string("https://other.invalid")
        edited["inferenceCustomHeaders"] = .object(["X-Auth": .string("synthetic-other-header")])
        try fixture.write(.object(edited), to: fixture.file(beeID))
        let conflict = try await service.inspect()
        XCTAssertTrue(conflict.conflict)
        XCTAssertFalse(conflict.canApply)
        await rejects(.conflict) { _ = try await service.apply(model: "claude-test", key: "sk-SyntheticNew") }
        XCTAssertEqual(try fixture.profile(beeID), edited)
        XCTAssertEqual(try Data(contentsOf: fixture.meta), before)
    }

    func testAnExternalProfileSwitchDoesNotReplaceTheRecordedOriginal() async throws {
        let fixture = try Fixture()
        let service = fixture.service()
        let applied = try await service.apply(model: "claude-test", key: "sk-SyntheticOriginalCheck")
        let another = "b3531814-5dbb-4914-9a2b-98d342741216"
        try fixture.write(Data("another-profile".utf8), to: fixture.file(another))
        try fixture.editMeta { meta in
            guard case .array(let entries) = meta["entries"] else { throw Failure.fixture }
            meta["entries"] = .array(entries + [.object(["id": .string(another), "name": .string("Another")])])
            meta["appliedId"] = .string(another)
        }
        let status = try await service.inspect()
        XCTAssertTrue(status.conflict)
        await rejects(.conflict) { _ = try await service.restore(expecting: applied) }
        await rejects(.conflict) { _ = try await service.apply(model: "claude-test", key: "sk-SyntheticOther") }
        XCTAssertEqual(try fixture.activeID(), another)
        try fixture.assertOriginalAndExtras()
    }

    func testManagedPreferencesOnlyBlockWhenTheySetMoreThanAppBehavior() async throws {
        let fixture = try Fixture()
        let managed = fixture.root.appendingPathComponent("managed.plist")
        let service = fixture.service(managed: [managed])
        try fixture.writePlist(["disableAutoUpdates": true, "egressProxyPacUrl": ""], to: managed)
        let allowed = try await service.inspect()
        XCTAssertTrue(allowed.canApply)
        for preference in ["inferenceProvider", "inferenceModels", "modelDiscoveryEnabled", "deploymentMode", "bootstrapUrl",
                           "bootstrapHeadersHelper", "selfHostedUrl", "unknownFuturePolicy"] {
            try fixture.writePlist(["disableAutoUpdates": true, preference: "1p"], to: managed)
            let blocked = try await service.inspect()
            XCTAssertFalse(blocked.canApply)
            XCTAssertFalse(blocked.conflict)
            await rejects(.managed) { _ = try await service.apply(model: "claude-test", key: "sk-SyntheticManaged") }
            XCTAssertEqual(try fixture.activeID(), Fixture.originalID)
        }
        try fixture.write(Data("broken-policy".utf8), to: managed)
        let unreadable = try await service.inspect()
        XCTAssertFalse(unreadable.canApply)
        await rejects(.unsafe) { _ = try await service.apply(model: "claude-test", key: "sk-SyntheticManaged") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.path))
    }

    func testUnindexedExistingFilesAndUnknownMetadataArePreserved() async throws {
        let fixture = try Fixture()
        let service = fixture.service()
        try FileManager.default.removeItem(at: fixture.meta)
        let original = try fixture.diskSnapshot()
        let unindexed = try await service.inspect()
        XCTAssertFalse(unindexed.canApply)
        XCTAssertTrue(unindexed.conflict)
        await rejects(.format) { _ = try await service.apply(model: "claude-test", key: "sk-SyntheticMissing") }
        XCTAssertEqual(try fixture.diskSnapshot(), original)

        for raw in [#"{"appliedConfigId":"","configs":[]}"#,
                    #"{"appliedId":"","appliedId":"","entries":[]}"#,
                    #"{"appliedId":null,"entries":[]}"#,
                    #"{"appliedId":"../../etc/passwd","entries":[{"id":"../../etc/passwd","name":"Unknown"}]}"#] {
            let bytes = Data(raw.utf8)
            try fixture.write(bytes, to: fixture.meta)
            let invalid = try await service.inspect()
            XCTAssertTrue(invalid.conflict)
            XCTAssertFalse(invalid.canApply)
            await rejects(.format) { _ = try await service.apply(model: "claude-test", key: "sk-SyntheticUnknown") }
            XCTAssertEqual(try Data(contentsOf: fixture.meta), bytes)
        }
        try fixture.write(Data(#"{"appliedId":"","entries":[],"hybridPointer":{"bootstrapUrl":"https://bootstrap.invalid"}}"#.utf8), to: fixture.meta)
        await rejects(.managed) { _ = try await service.apply(model: "claude-test", key: "sk-SyntheticHybrid") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.path))
    }

    func testInspectIsReadOnlyAtEachInterruptedWriteAndRecoveryIsExplicit() async throws {
        for phase: ClaudeDesktopGatewayCheckpoint in [.prepared, .beforeProfile, .profileWritten, .beforeMetadata, .metadataWritten] {
            let fixture = try Fixture()
            let interrupted = fixture.service(running: { true }) { if $0 == phase { throw Failure.interrupted } }
            do {
                _ = try await interrupted.apply(model: "claude-test", key: "sk-SyntheticInterrupted")
                XCTFail("Expected an interruption")
            } catch Failure.interrupted {}
            let restarted = fixture.service(running: { true })
            let files = try fixture.diskSnapshot()
            let pending = try await restarted.inspect()
            XCTAssertTrue(pending.canRecover)
            XCTAssertFalse(pending.canApply)
            XCTAssertFalse(pending.canRestore)
            XCTAssertEqual(pending.usingBeeBridge, phase == .metadataWritten)
            XCTAssertEqual(try fixture.diskSnapshot(), files)
            await rejects(.pending) { _ = try await restarted.apply(model: "claude-test", key: "sk-SyntheticAnother") }
            XCTAssertEqual(try fixture.diskSnapshot(), files)

            let recovered = try await restarted.recover(expecting: pending)
            XCTAssertFalse(recovered.canRecover)
            XCTAssertTrue(recovered.canApply)
            XCTAssertEqual(recovered.usingBeeBridge, phase != .prepared && phase != .beforeProfile)
            try fixture.assertOriginalAndExtras()
            try fixture.assertPrivateJournal()
            if recovered.usingBeeBridge { _ = try await restarted.restore(expecting: recovered) }
            XCTAssertEqual(try fixture.activeID(), Fixture.originalID)
        }
    }

    func testInterruptedRestoreUpdatesOnlyTheAppliedPointer() async throws {
        let fixture = try Fixture()
        let service = fixture.service()
        _ = try await service.apply(key: "sk-SyntheticRestoreInterrupt")
        let id = try fixture.activeID()
        let savedProfile = try Data(contentsOf: fixture.file(id))
        let interrupted = fixture.service(checkpoint: { if $0 == .beforeMetadata { throw Failure.interrupted } })
        do {
            _ = try await interrupted.restore()
            XCTFail("Expected an interruption")
        } catch Failure.interrupted {}
        let pending = try await service.inspect()
        XCTAssertTrue(pending.canRecover)
        XCTAssertTrue(pending.usingBeeBridge)
        XCTAssertEqual(try fixture.activeID(), id)
        let recovered = try await service.recover(expecting: pending)
        XCTAssertFalse(recovered.usingBeeBridge)
        XCTAssertFalse(recovered.canRecover)
        XCTAssertEqual(try fixture.activeID(), Fixture.originalID)
        XCTAssertEqual(try Data(contentsOf: fixture.file(id)), savedProfile)
    }

    func testNativeWriterChangingMetadataDuringApplyIsNotOverwritten() async throws {
        let fixture = try Fixture()
        let racing = fixture.service(running: { true }) { phase in
            if phase == .beforeMetadata { try fixture.editMeta { $0["changedByClaude"] = .bool(true) } }
        }
        do {
            _ = try await racing.apply(model: "claude-test", key: "sk-SyntheticRace")
            XCTFail("Expected a conflict")
        } catch {}
        XCTAssertEqual(try fixture.activeID(), Fixture.originalID)
        XCTAssertEqual(try fixture.metadata()["changedByClaude"], .bool(true))
        let service = fixture.service()
        let state = try await service.inspect()
        XCTAssertTrue(state.canRecover)
        XCTAssertFalse(state.canApply)
        XCTAssertEqual(try fixture.profileFiles().count, 2)
        let recovered = try await service.recover(expecting: state)
        XCTAssertFalse(recovered.usingBeeBridge)
        XCTAssertTrue(recovered.canApply)
        XCTAssertEqual(try fixture.profileFiles(), [Fixture.originalID])
        XCTAssertEqual(try fixture.metadata()["changedByClaude"], .bool(true))
        try fixture.assertOriginalAndExtras()
    }

    func testAnotherWriterCannotApplyWhileLibraryLockIsHeld() async throws {
        let fixture = try Fixture()
        let fd = open(fixture.library.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else { throw Failure.fixture }
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        let service = fixture.service()
        await rejects(.busy) { _ = try await service.apply(model: "claude-test", key: "sk-SyntheticBusy") }
        XCTAssertEqual(try fixture.activeID(), Fixture.originalID)
        XCTAssertEqual(try fixture.profileFiles(), [Fixture.originalID])
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        let result = try await service.apply(model: "claude-test", key: "sk-SyntheticBusy")
        XCTAssertTrue(result.usingBeeBridge)
    }

    func testExplicitRecoveryHandlesStartupSealingWithoutRewritingTheKey() async throws {
        let fixture = try Fixture()
        let interrupted = fixture.service(running: { true }, checkpoint: { phase in
            if phase == .metadataWritten { throw Failure.interrupted }
        })
        do {
            _ = try await interrupted.apply(key: "sk-SyntheticStartup")
            XCTFail("Expected an interruption")
        } catch Failure.interrupted {}

        let id = try fixture.activeID()
        var sealed = try fixture.profile(id)
        sealed["inferenceGatewayApiKey"] = .string("__sealed__:v1:synthetic")
        try fixture.write(.object(sealed), to: fixture.file(id))
        let service = fixture.service()
        let pending = try await service.inspect()
        XCTAssertTrue(pending.canRecover)
        XCTAssertTrue(pending.usingBeeBridge)
        let recovered = try await service.recover(expecting: pending)
        XCTAssertTrue(recovered.usingBeeBridge)
        XCTAssertTrue(recovered.canRestore)
        XCTAssertFalse(recovered.canRecover)
        XCTAssertEqual(try fixture.profile(id), sealed)
        try fixture.assertOriginalAndExtras()
    }

    func testPATAndNonBeeBridgeCredentialFormatAreRejectedBeforeWriting() async throws {
        let fixture = try Fixture()
        let service = fixture.service()
        for key in ["nap_" + String(repeating: "p", count: 43), "SyntheticWithoutPrefix", "sk-Synthetic\nHeader"] {
            await rejects(.invalidSelection) { _ = try await service.apply(model: "claude-test", key: key) }
        }
        XCTAssertEqual(try fixture.activeID(), Fixture.originalID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.path))
    }

    func testSymlinkedOriginalProfileAndMetadataAreRejected() async throws {
        let fixture = try Fixture()
        let original = fixture.file(Fixture.originalID)
        let elsewhere = fixture.root.appendingPathComponent("other-file")
        try FileManager.default.moveItem(at: original, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: original, withDestinationURL: elsewhere)
        let service = fixture.service()
        let linkedProfile = try await service.inspect()
        XCTAssertTrue(linkedProfile.conflict)
        await rejects(.unsafe) { _ = try await service.apply(model: "claude-test", key: "sk-SyntheticLink") }
        try FileManager.default.removeItem(at: original)
        try FileManager.default.moveItem(at: fixture.meta, to: original)
        try FileManager.default.createSymbolicLink(at: fixture.meta, withDestinationURL: original)
        let linkedMeta = try await service.inspect()
        XCTAssertTrue(linkedMeta.conflict)
        XCTAssertFalse(linkedMeta.canApply)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.path))
    }

    private func rejects(_ expected: ClaudeDesktopGatewayIssue, _ operation: () async throws -> Void,
                         file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("Expected a gateway error", file: file, line: line)
        } catch let issue as ClaudeDesktopGatewayIssue {
            XCTAssertEqual(issue, expected, file: file, line: line)
        } catch {
            XCTFail("Unexpected gateway error type: \(type(of: error))", file: file, line: line)
        }
    }
}

private enum Failure: Error { case fixture, interrupted }

private final class Fixture: Sendable {
    static let originalID = "c4b45660-f74c-4374-b548-4ce87ae18746"
    let root: URL
    let library: URL
    let meta: URL
    let state: URL
    // An opaque file verifies that the previous provider's configuration is never parsed.
    private let original = Data("opaque-original-fixture".utf8)
    private let originalEntry = RouteValue.object([
        "id": .string(originalID), "name": .string("Original"),
        "futureEntry": .array([.null, .bool(true)])
    ])
    private let extras = RouteValue.object(["count": .number("9007199254740993"), "value": .null])

    init(initialized: Bool = true) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("claude-gateway-\(UUID().uuidString)")
        library = root.appendingPathComponent("Claude-3p/configLibrary")
        meta = library.appendingPathComponent("_meta.json")
        state = root.appendingPathComponent("BeeBridge/Desktop/ClaudeDesktopGateway")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Claude"), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        if initialized { try initializeOriginal() }
    }

    func initializeOriginal() throws {
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try write(original, to: file(Self.originalID))
        try write(.object(["appliedId": .string(Self.originalID), "entries": .array([originalEntry]), "future": extras]), to: meta)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func service(managed: [URL] = [], running: @escaping @Sendable () -> Bool = { false },
                 checkpoint: @escaping @Sendable (ClaudeDesktopGatewayCheckpoint) throws -> Void = { _ in }) -> ClaudeDesktopGatewayLibrary {
        .init(libraryDirectory: library, stateDirectory: state, managedPreferences: managed,
              runningProcessIDs: { running() ? [100] : [] }, checkpoint: checkpoint)
    }

    func file(_ id: String) -> URL { library.appendingPathComponent(id + ".json") }

    func metadata() throws -> [String: RouteValue] { try profile("_meta") }

    func activeID() throws -> String { try XCTUnwrap(try metadata()["appliedId"]?.string) }

    func profile(_ id: String) throws -> [String: RouteValue] {
        try XCTUnwrap(RouteValue.parse(Data(contentsOf: file(id)), for: .claude).object)
    }

    func editMeta(_ edit: (inout [String: RouteValue]) throws -> Void) throws {
        var current = try metadata()
        try edit(&current)
        try write(.object(current), to: meta)
    }

    func writePlist(_ values: [String: Any], to url: URL) throws {
        try write(PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0), to: url)
    }

    func write(_ value: RouteValue, to url: URL) throws { try write(value.encode(for: .claude), to: url) }

    func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func mode(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    func profileFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: library.path)
            .filter { $0 != "_meta.json" && $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
    }

    func diskSnapshot() throws -> [String: Data] {
        let paths = try FileManager.default.subpathsOfDirectory(atPath: root.path)
        var result: [String: Data] = [:]
        for path in paths {
            let url = root.appendingPathComponent(path)
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { result[path] = try Data(contentsOf: url) }
        }
        return result
    }

    func assertOriginalAndExtras(file source: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try Data(contentsOf: file(Self.originalID)), original, file: source, line: line)
        let meta = try metadata()
        XCTAssertEqual(meta["future"], extras, file: source, line: line)
        guard case .array(let entries) = meta["entries"] else { throw Failure.fixture }
        XCTAssertTrue(entries.contains(originalEntry), file: source, line: line)
        XCTAssertNil(meta["selected"], file: source, line: line)
        XCTAssertNil(meta["session"], file: source, line: line)
    }

    func assertPrivateJournal(file: StaticString = #filePath, line: UInt = #line) throws {
        let snapshot = try diskSnapshot()
        let records = snapshot.filter { $0.key.hasSuffix("state-v1.json") }
        XCTAssertEqual(records.count, 1, file: file, line: line)
        for (name, bytes) in records {
            XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("sk-Synthetic"), file: file, line: line)
            XCTAssertEqual(try mode(root.appendingPathComponent(name)), 0o600, file: file, line: line)
        }
    }
}
