import Foundation
import XCTest
@testable import BeeBridgeDesktop
#if SWIFT_PACKAGE
import CredentialVault
#endif

@MainActor
final class DesktopWorkflowTests: XCTestCase {
    func testOrdinaryCodexOpenFromWindowAndMenuPreservesTheManagedRoute() async throws {
        let account = try AccountFixture(), route = try ToolRouteFixture(), install = try InstallerFixture()
        defer { install.remove() }
        let config = route.config(.codex)
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: false)
        try Data("model = 'original-model'\n# Keep this comment\n".utf8).write(to: config)
        let routes = route.service()
        let managed = try await routes.apply(.codex, model: "bee-model", key: "sk-SyntheticCodexOpen")
        let savedConfig = try Data(contentsOf: config)
        let journal = route.storage.appendingPathComponent("Routes")
            .appendingPathComponent(RouteJournal.scope(path: managed.path, tool: .codex))
        let journalState = journal.appendingPathComponent(RouteJournal.stateName)
        let savedState = try Data(contentsOf: journalState)
        let savedJournalEntries = try FileManager.default.contentsOfDirectory(atPath: journal.path).sorted()
        let records = route.home.appendingPathComponent("store/state.json")
        try LocalRecords().save(to: records)
        let savedRecords = try Data(contentsOf: records)

        try install.makeApp("Codex.app", identifier: "com.openai.codex")
        let launches = InstallerTrace<String>()
        var dependencies = install.dependencies
        dependencies.validateCode = { _, _, _, _, _ in }
        dependencies.openApplication = { launches.append($0.lastPathComponent) }
        let store = makeStore(account, routes: routes, installer: dependencies, recordsURL: records)
        store.start()
        try await waitUntil { store.tools[.codex]?.source == .bee && store.tools[.codex]?.installed == true }

        var presentations = 0
        let center = DesktopToolRow(store: store, tool: .codex)
        let menu = DesktopToolRow(store: store, tool: .codex, compact: true, showConnectionCenter: { presentations += 1 })
        for (index, row) in [center, menu].enumerated() {
            row.performPrimaryAction()
            XCTAssertNil(store.sheet)
            try await waitUntil { launches.values.count >= index + 1 && store.openingTools.isEmpty }
            XCTAssertEqual(store.tools[.codex]?.source, .bee)
            XCTAssertEqual(try Data(contentsOf: config), savedConfig)
            XCTAssertEqual(try Data(contentsOf: journalState), savedState)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: journal.path).sorted(), savedJournalEntries)
            XCTAssertEqual(try Data(contentsOf: records), savedRecords)
        }

        XCTAssertEqual(launches.values, ["Codex.app", "Codex.app"])
        XCTAssertEqual(presentations, 0)
        XCTAssertTrue(account.requests.isEmpty)
    }

    func testOpenFromWindowOrMenuUsesOneHandoffWithoutAccountOrSourceChange() async throws {
        let account = try AccountFixture(), route = try ToolRouteFixture(), install = try InstallerFixture()
        defer { install.remove() }
        try install.makeApp("Codex.app", identifier: "com.openai.codex")
        let handoffs = InstallerTrace<URL>(), gate = DetectionGate()
        var dependencies = install.dependencies
        dependencies.validateCode = { _, _, _, _, _ in }
        dependencies.openApplication = { url in
            handoffs.append(url)
            await gate.pause()
        }
        let stats = DesktopUsageService(cacheDirectory: nil, now: { Date() }) { _, _ in throw URLError(.notConnectedToInternet) }
        let store = DesktopStore(accounts: account.service, routes: route.service(), installer: DesktopInstaller(dependencies: dependencies),
                                 stats: stats, recordsURL: route.home.appendingPathComponent("store/state.json"))
        store.start()
        try await waitUntil { store.tools[.codex]?.installed == true && store.claudeApp.installed == false }
        let source = store.tools[.codex]?.source
        store.openTool(.claude)
        XCTAssertTrue(store.openingTools.isEmpty)
        var menuPresentations = 0
        let center = DesktopToolRow(store: store, tool: .codex)
        let menu = DesktopToolRow(store: store, tool: .codex, compact: true, showConnectionCenter: { menuPresentations += 1 })
        center.performPrimaryAction()
        menu.performPrimaryAction()
        store.selectSource(.bee, for: .codex)
        XCTAssertEqual(store.openingTools, [.codex])
        XCTAssertNil(store.sheet)
        try await waitUntil { !handoffs.values.isEmpty }
        await gate.waitForProbe()
        await gate.release()
        try await waitUntil { store.openingTools.isEmpty }
        XCTAssertEqual(handoffs.values.map(\.lastPathComponent), ["Codex.app"])
        XCTAssertEqual(menuPresentations, 0)
        XCTAssertEqual(store.tools[.codex]?.source, source)
        XCTAssertTrue(store.history.isEmpty)
        XCTAssertTrue(account.requests.isEmpty)
        XCTAssertNil(store.account)
    }

    func testClaudeAppAndCLIAvailabilityAreIndependent() async throws {
        let account = try AccountFixture()
        let route = try ToolRouteFixture()
        let recordsURL = route.home.appendingPathComponent("state.json")
        let settings = try route.writeClaudeSettings()
        let original = try Data(contentsOf: settings)
        for (appInstalled, cliInstalled) in [(false, false), (false, true), (true, false), (true, true)] {
            let install = try InstallerFixture()
            defer { install.remove() }
            if appInstalled { try install.makeApp("Claude.app", identifier: "com.anthropic.claudefordesktop") }
            if cliInstalled { try install.makeCLI(.claude, text: "Verified CLI fixture") }
            let launches = InstallerTrace<URL>()
            var dependencies = install.dependencies
            dependencies.validateCode = { _, _, _, _, _ in }
            dependencies.run = { process in
                XCTAssertEqual(process.executable.lastPathComponent, "claude")
                XCTAssertEqual(process.arguments, ["--version"])
                return .init(status: 0, output: Data("2.1.337 (Claude Code)\n".utf8))
            }
            dependencies.openApplication = { launches.append($0) }
            let store = makeStore(account, routes: route.service(), installer: dependencies, recordsURL: recordsURL)
            store.start()
            try await waitUntil { store.claudeApp.installed != nil && store.tools[.codex]?.installed != nil }

            XCTAssertEqual(store.claudeApp.installed, appInstalled)
            XCTAssertEqual(store.claudeApp.canInstall, !appInstalled)
            XCTAssertFalse(store.hasManagedClaudeCLI)
            store.openTool(.claude)
            XCTAssertEqual(store.openingTools.contains(.claude), appInstalled)
            try await waitUntil { store.openingTools.isEmpty }
            XCTAssertEqual(launches.values.map(\.lastPathComponent), appInstalled ? ["Claude.app"] : [])

            store.openLegacyClaudeRestore()
            XCTAssertNil(store.sheet)
            XCTAssertEqual(try Data(contentsOf: settings), original)
            XCTAssertTrue(store.history.isEmpty)
        }
    }

    func testUnverifiedClaudeAppOffersDetailsEvenWithASeparateCLI() async throws {
        let account = try AccountFixture(), route = try ToolRouteFixture(), install = try InstallerFixture()
        defer { install.remove() }
        try install.makeApp("Claude.app", identifier: "com.anthropic.claudefordesktop")
        try install.makeCLI(.claude, text: "Verified CLI fixture")
        var dependencies = install.dependencies
        dependencies.validateCode = { url, _, _, _, _ in
            if url.lastPathComponent == "Claude.app" { throw InstallerError.invalidSignature }
        }
        dependencies.run = { _ in .init(status: 0, output: Data("2.1.337 (Claude Code)\n".utf8)) }
        let store = makeStore(account, routes: route.service(), installer: dependencies, recordsURL: route.home.appendingPathComponent("state.json"))
        store.start()
        try await waitUntil { store.claudeApp.installationUnverified }

        XCTAssertEqual(store.primaryDesktopAction(for: .claude), .verifyInstallation)
        store.performDesktopAction(.claude)
        XCTAssertEqual(store.sheet, .install(.claudeApp))
        XCTAssertTrue(store.openingTools.isEmpty)
        XCTAssertFalse(store.claudeApp.busy)
        XCTAssertFalse(store.claudeApp.canInstall)
        store.dismissSheet()
        store.openLegacyClaudeRestore()
        XCTAssertNil(store.sheet)
    }

    func testIntelMismatchKeepsInstallationGuidanceAndExistingCodexRecovery() async throws {
        let account = try AccountFixture(), route = try ToolRouteFixture(), install = try InstallerFixture(.x86_64)
        defer { install.remove() }
        let routes = route.service()
        _ = try await routes.apply(.codex, model: "bee-model", key: "sk-SyntheticIntelRecovery")
        let config = route.config(.codex)
        let configured = try Data(contentsOf: config)
        let replacement = InstallerTrace<Bool>()
        var dependencies = install.dependencies
        dependencies.validateCode = { _, _, architecture, _, _ in
            XCTAssertEqual(architecture, .x86_64)
            if replacement.values.isEmpty { throw InstallerError.wrongArchitecture }
        }
        try install.makeApp("Codex.app", identifier: "com.openai.codex")
        try install.makeApp("Claude.app", identifier: "com.anthropic.claudefordesktop")
        let store = makeStore(account, routes: routes, installer: dependencies, recordsURL: route.home.appendingPathComponent("state.json"))
        store.start()
        try await waitUntil { store.tools[.codex]?.source == .bee && store.claudeApp.installationUnverified }
        for tool in [ClientTool.codex, .claude] {
            let status = store.installState(tool.desktopInstallTarget)
            XCTAssertEqual(status.installationDetail, InstallerOpenError.incompatibleIntelApp.localizedDescription)
            XCTAssertEqual(store.primaryDesktopAction(for: tool), .verifyInstallation)
            store.performDesktopAction(tool)
            XCTAssertEqual(store.sheet, .install(tool.desktopInstallTarget))
            store.dismissSheet()
        }
        store.openConflict(.codex)
        try await waitUntil { store.canConfirmRestore(.codex) }
        XCTAssertEqual(store.restorePreview?.source, .official)
        store.dismissSheet()
        replacement.append(true)
        store.detectInstallation(.tool(.codex))
        store.detectInstallation(.claudeApp)
        try await waitUntil { store.tools[.codex]?.installed == true && store.claudeApp.installed == true }
        for tool in [ClientTool.codex, .claude] {
            XCTAssertNil(store.installState(tool.desktopInstallTarget).installationIssue)
            XCTAssertEqual(store.primaryDesktopAction(for: tool), .openApp)
        }
        XCTAssertEqual(try Data(contentsOf: config), configured)
    }

    func testUpgradeCanRestoreManagedCustomCLIConfigAfterTheCLIIsUninstalled() async throws {
        let account = try AccountFixture(), route = try ToolRouteFixture(), install = try InstallerFixture()
        defer { install.remove() }
        let settings = try route.writeClaudeSettings(in: "custom CLI settings")
        let original = try Data(contentsOf: settings)
        let oldService = route.service()
        try await oldService.setContext(.claude, configDirectory: settings.deletingLastPathComponent(), projectDirectory: nil, profile: nil)
        _ = try await oldService.apply(.claude, model: "old-model", key: "sk-synthetic-fixture-upgrade", accountID: 41)
        let managed = try Data(contentsOf: settings)
        let url = route.home.appendingPathComponent("store/state.json")
        var records = LocalRecords()
        records.setContext(.init(configDirectory: settings.deletingLastPathComponent().path), for: .claude)
        records.record(.init(date: Date(), tool: .claude, from: .official, to: .bee, detail: "旧版接入记录"))
        try records.save(to: url)

        let store = makeStore(account, routes: route.service(), installer: install.dependencies, recordsURL: url)
        store.start()
        try await waitUntil { store.hasManagedClaudeCLI && store.claudeApp.installed == false }
        store.openLegacyClaudeRestore()
        try await waitUntil { store.canConfirmRestore(.claude) }
        XCTAssertEqual(store.restorePreview?.source, .official)
        XCTAssertEqual(try Data(contentsOf: settings), managed)
        store.confirmRestore(.claude)
        try await waitUntil { store.sheet == nil && !store.hasManagedClaudeCLI }
        XCTAssertEqual(try Data(contentsOf: settings), original)
        XCTAssertEqual(try LocalRecords.load(from: url).events.map(\.to), [.official, .bee])
        store.openLegacyClaudeRestore()
        XCTAssertNil(store.sheet)
        XCTAssertTrue(account.requests.isEmpty)
    }

    func testIdenticalClaudeRestoreEndsManagementButModeOnlyRestoreRecordsAnEdit() async throws {
        for originalMode in [0o600, 0o700] {
            let fixture = try ToolRouteFixture(), service = fixture.service(), settings = try fixture.writeClaudeSettings()
            let policy = RoutePolicy(tool: .claude), key = "synthetic-unchanged-key"
            var document = RouteValue.object([:])
            let values = try policy.fields(model: "unchanged", key: key, helper: nil, id: UUID())
            for (path, value) in zip(policy.ownedPaths, values) { try document.set(value, at: path[...]) }
            try document.encode(for: .claude).write(to: settings)
            try FileManager.default.setAttributes([.posixPermissions: originalMode], ofItemAtPath: settings.path)
            _ = try await service.apply(.claude, model: "unchanged", key: key)
            let directory = try XCTUnwrap(RouteDirectory.open(settings.deletingLastPathComponent().path))
            let activeFile = try directory.read(settings.lastPathComponent)
            let recordsURL = fixture.home.appendingPathComponent("records.json")
            var records = LocalRecords()
            records.record(.init(date: Date(), tool: .codex, from: .official, to: .bee, detail: "earlier event"))
            try records.save(to: recordsURL)
            let initialLedger = try Data(contentsOf: recordsURL)
            let install = try InstallerFixture(), account = try AccountFixture()
            defer { install.remove() }
            try install.makeCLI(.claude, text: "Synthetic CLI")
            var deps = install.dependencies
            deps.validateCode = { _, identity, _, _, _ in XCTAssertEqual(identity, .claudeCLI) }
            deps.run = { _ in .init(status: 0, output: Data("2.1.337 (Claude Code)\n".utf8)) }
            let store = makeStore(account, routes: service, installer: deps, recordsURL: recordsURL)
            store.start()
            try await waitUntil { store.hasManagedClaudeCLI }
            store.openLegacyClaudeRestore()
            try await waitUntil { store.canConfirmRestore(.claude) }
            XCTAssertTrue(try XCTUnwrap(store.restorePreview).changes.isEmpty)
            store.confirmRestore(.claude)
            try await waitUntil { store.sheet == nil && !store.hasManagedClaudeCLI }
            let result = try await service.inspect(.claude)
            XCTAssertEqual(result.source, .bee)
            let after = try directory.read(settings.lastPathComponent)
            XCTAssertEqual(after.version.mode, UInt16(originalMode))
            if originalMode == 0o600 {
                XCTAssertEqual(after, activeFile)
                XCTAssertEqual(store.history.map(\.tool), [.codex])
                XCTAssertEqual(try Data(contentsOf: recordsURL), initialLedger)
                XCTAssertTrue(store.notice?.contains("已结束") == true)
            } else {
                XCTAssertEqual(store.history.map(\.tool), [.claude, .codex])
            }
        }
    }

    func testHandWrittenClaudeCLIConfigDoesNotOfferLegacyRecovery() async throws {
        let account = try AccountFixture(), route = try ToolRouteFixture(), install = try InstallerFixture()
        defer { install.remove() }
        let settings = try route.writeClaudeSettings()
        let original = Data(#"{"model":"bee","env":{"ANTHROPIC_BASE_URL":"https://api.beeaicloud.com"},"hooks":{"keep":true}}"#.utf8)
        try original.write(to: settings)
        let store = makeStore(account, routes: route.service(), installer: install.dependencies, recordsURL: route.home.appendingPathComponent("events.json"))
        store.start()
        await store.refreshLegacyClaudeRestore()
        XCTAssertFalse(store.hasManagedClaudeCLI)
        store.openLegacyClaudeRestore()
        XCTAssertNil(store.sheet)
        XCTAssertEqual(try Data(contentsOf: settings), original)
        XCTAssertTrue(store.history.isEmpty)
        XCTAssertTrue(account.requests.isEmpty)
    }

    func testClaudeRestoreSheetCanSelectHistoryOrImportWithActiveBeeBaseline() async throws {
        let account = try AccountFixture(), route = try ToolRouteFixture(), install = try InstallerFixture()
        defer { install.remove() }
        let settings = try route.writeClaudeSettings(), service = route.service()
        try Data(#"{"model":"original","env":{"ANTHROPIC_BASE_URL":"https://previous.invalid"}}"#.utf8).write(to: settings)
        _ = try await service.apply(.claude, model: "bee", key: "synthetic-test-bee")
        let original = try await service.previewRestore(.claude)
        _ = try await service.restore(.claude, confirming: original)
        try Data(#"{"model":"manual","env":{"ANTHROPIC_BASE_URL":"https://api.beeaicloud.com"}}"#.utf8).write(to: settings)
        _ = try await service.apply(.claude, model: "managed", key: "synthetic-managed-key")
        let before = try Data(contentsOf: settings)
        try install.makeCLI(.claude, text: "Verified CLI fixture")
        var dependencies = install.dependencies
        dependencies.validateCode = { _, identity, _, _, _ in XCTAssertEqual(identity, .claudeCLI) }
        dependencies.run = { _ in .init(status: 0, output: Data("2.1.337 (Claude Code)\n".utf8)) }
        let store = makeStore(account, routes: service, installer: dependencies, recordsURL: route.home.appendingPathComponent("events.json"))
        store.start()
        try await waitUntil { store.hasManagedClaudeCLI }
        store.openLegacyClaudeRestore()
        try await waitUntil { store.restoreOptions?.earlier != nil }
        let baseline = try XCTUnwrap(store.restorePreview), earlier = try XCTUnwrap(store.restoreOptions?.earlier)
        XCTAssertEqual(baseline.source, .bee)
        XCTAssertEqual(earlier.source, .other)
        let backup = route.home.appendingPathComponent("chosen.bak")
        try Data(#"{"model":"user-choice"}"#.utf8).write(to: backup)
        store.selectRestoreBackup(backup, for: .claude)
        try await waitUntil { store.restorePreview?.origin == .backupFile(backup) }
        XCTAssertEqual(store.restorePreview?.source, .official)
        store.selectRestorePreview(baseline, for: .claude)
        XCTAssertEqual(store.restorePreview?.source, .bee)
        store.selectRestorePreview(earlier, for: .claude)
        XCTAssertEqual(store.restorePreview?.origin, .history)
        XCTAssertEqual(try Data(contentsOf: settings), before)
        store.confirmRestore(.claude)
        try await waitUntil { store.sheet == nil && !store.hasManagedClaudeCLI }
        let restored = try RouteValue.parse(Data(contentsOf: settings), for: .claude)
        XCTAssertEqual(try restored.value(at: ["model"]), .string("original"))
        XCTAssertEqual(store.history.map(\.to), [.other])
    }

    func testTwoDesktopInstallationsKeepTheirProgressAndCancellationIndependent() async throws {
        let account = try AccountFixture(), route = try ToolRouteFixture(), install = try InstallerFixture()
        defer { install.remove() }
        let (codexStream, codexGate) = AsyncStream<Void>.makeStream()
        let (claudeStream, claudeGate) = AsyncStream<Void>.makeStream()
        defer { codexGate.finish(); claudeGate.finish() }
        let handoffs = InstallerTrace<InstallerHandoff>()
        let downloads = InstallerTrace<URL>()
        var deps = install.dependencies
        deps.download = { asset, url, progress in
            downloads.append(asset.url)
            let isClaude = asset.url == InstallerSources.claudeAppImage.url
            progress(.init(receivedBytes: isClaude ? 1 : 2, totalBytes: 4))
            var stream = (isClaude ? claudeStream : codexStream).makeAsyncIterator()
            _ = await stream.next()
            try Task.checkCancellation()
            try Data("Synthetic DMG".utf8).write(to: url)
        }
        deps.validateCode = { _,_,_,_,_ in }
        deps.validateDiskImage = { _,_,_,_ in }
        deps.quarantine = { _,_ in }
        deps.handoff = { target,_ in handoffs.append(target) }
        let store = makeStore(account, routes: route.service(), installer: deps, recordsURL: route.home.appendingPathComponent("events.json"))
        store.start()
        try await waitUntil { store.claudeApp.canInstall && store.installState(.tool(.codex)).canInstall }
        store.performDesktopAction(.claude)
        try await waitUntil { store.claudeApp.detail.hasSuffix("25%") }
        XCTAssertEqual(store.claudeApp.downloadProgress?.fractionCompleted, 0.25)
        store.performDesktopAction(.claude)
        XCTAssertEqual(store.sheet, .install(.claudeApp))
        store.dismissSheet()
        store.performDesktopAction(.codex)
        try await waitUntil { store.installState(.tool(.codex)).detail.hasSuffix("50%") }
        store.performDesktopAction(.codex)
        XCTAssertEqual(store.sheet, .install(.tool(.codex)))
        store.cancelInstall(.claudeApp)
        claudeGate.finish()
        try await waitUntil { !store.claudeApp.busy }
        XCTAssertNil(store.claudeApp.downloadProgress)
        XCTAssertEqual(store.installState(.tool(.codex)).downloadProgress?.percent, 50)
        XCTAssertEqual(store.sheet, .install(.tool(.codex)))
        XCTAssertTrue(store.installState(.tool(.codex)).busy)
        XCTAssertFalse(store.claudeApp.installPending)
        codexGate.finish()
        try await waitUntil { store.installState(.tool(.codex)).awaitingExternalInstall }
        XCTAssertNil(store.installState(.tool(.codex)).downloadProgress)
        XCTAssertEqual(handoffs.values, [.diskImage])
        XCTAssertEqual(downloads.values.count, 2)
        XCTAssertEqual(downloads.values.first, InstallerSources.claudeAppImage.url)
        try install.makeApp("Codex.app", identifier: "com.openai.codex")
        try await waitUntil { store.detectInstallation(.tool(.codex)); return store.tools[.codex]?.installed == true }
        XCTAssertFalse(store.installState(.tool(.codex)).installPending)
        XCTAssertEqual(store.claudeApp.installed, false)
    }

    func testCodexInstallRechecksAfterDiscardingAnInFlightProbe() async throws {
        enum Outcome: CaseIterable { case alreadyAvailable, unverified, handedOff }
        let target = DesktopInstallTarget.tool(.codex)
        for outcome in Outcome.allCases {
            let account = try AccountFixture(), route = try ToolRouteFixture(), install = try InstallerFixture()
            defer { install.remove() }
            let checkingCLI = expectation(description: "Old Codex probe started before \(outcome)")
            let (resumeProbe, releaseProbe) = AsyncStream<Void>.makeStream()
            defer { releaseProbe.finish() }
            var dependencies = install.dependencies
            dependencies.validateCode = { _, identity, _, _, _ in
                if identity == .codexCLI {
                    checkingCLI.fulfill()
                    var resume = resumeProbe.makeAsyncIterator()
                    _ = await resume.next()
                } else if outcome == .unverified {
                    throw InstallerError.invalidSignature
                }
            }
            if outcome == .handedOff {
                dependencies.download = { _, destination, _ in try Data("fixture DMG".utf8).write(to: destination) }
                dependencies.validateDiskImage = { _, _, _, _ in }
                dependencies.quarantine = { _, _ in }
                dependencies.handoff = { _, _ in try install.makeApp("Codex.app", identifier: "com.openai.codex") }
            }
            let store = makeStore(account, routes: route.service(), installer: dependencies, recordsURL: route.home.appendingPathComponent("state.json"))
            store.start()
            try await waitUntil { store.installState(target).canInstall && store.claudeApp.installed != nil }

            try install.makeCLI(.codex, text: "stale Codex probe fixture")
            store.detectInstallation(target)
            await fulfillment(of: [checkingCLI], timeout: 3)
            try FileManager.default.removeItem(at: install.home.appendingPathComponent(".local/bin/codex"))
            if outcome != .handedOff { try install.makeApp("Codex.app", identifier: "com.openai.codex") }

            store.showInstall(target)
            try await waitUntil { !store.installState(target).busy }
            XCTAssertEqual(store.installState(target).installPending, outcome == .handedOff)
            releaseProbe.finish()
            try await waitUntil { !store.installState(target).canInstall }
            XCTAssertEqual(store.installState(target).installed, outcome != .unverified)
            XCTAssertFalse(store.installState(target).installPending)
        }
    }

    func testDelayedProbeCannotReapplyPreviousConfigurationDirectory() async throws {
        let account = try AccountFixture(), route = try ToolRouteFixture(), install = try InstallerFixture()
        defer { install.remove() }
        let old = route.home.appendingPathComponent("old"), new = route.home.appendingPathComponent("new")
        for path in [old, new] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
        var saved = LocalRecords()
        saved.setContext(.init(configDirectory: old.path), for: .codex)
        let url = route.home.appendingPathComponent("store/state.json"); try saved.save(to: url)
        try install.makeApp("Codex.app", identifier: "com.openai.codex")
        let gate = DetectionGate()
        var deps = install.dependencies; deps.validateCode = { _,_,_,_,_ in await gate.pause() }
        let routes = route.service()
        let stats = DesktopUsageService(cacheDirectory: nil, now: { Date() }) { _,_ in throw URLError(.notConnectedToInternet) }
        let store = DesktopStore(accounts: account.service, routes: routes, installer: DesktopInstaller(dependencies: deps), stats: stats, recordsURL: url)
        store.start(); await gate.waitForProbe()
        let failure = await store.setContext(.codex, configDirectory: new.path, projectDirectory: "", profile: "")
        XCTAssertNil(failure)
        await gate.release()
        try await waitUntil { store.claudeApp.installed == false }
        let config = try await routes.inspect(.codex)
        XCTAssertEqual(config.path, new.appendingPathComponent("config.toml").path)
        XCTAssertEqual(store.contexts[.codex]?.configDirectory, new.path)
    }

    private func waitUntil(_ predicate: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let end = ContinuousClock.now + .seconds(3)
        while !predicate(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        try XCTSkipIf(Task.isCancelled)
        if !predicate() { XCTFail("The expected workflow state was not reached", file: file, line: line); throw URLError(.timedOut) }
    }

    private func makeStore(_ account: AccountFixture, routes: DesktopRouteService,
                           installer: InstallerDependencies, recordsURL: URL) -> DesktopStore {
        let stats = DesktopUsageService(cacheDirectory: nil, now: { Date() }) { _, _ in throw URLError(.notConnectedToInternet) }
        return DesktopStore(accounts: account.service, routes: routes, installer: DesktopInstaller(dependencies: installer),
                            stats: stats, recordsURL: recordsURL)
    }
}

private extension ToolRouteFixture {
    func writeClaudeSettings(in directoryName: String? = nil) throws -> URL {
        let file = directoryName.map { home.appendingPathComponent($0).appendingPathComponent("settings.json") }
            ?? config(.claude)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try Data(#"{"unrelated":true}"#.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return file
    }
}

private actor DetectionGate {
    private var probe: CheckedContinuation<Void,Never>?
    private var entered: CheckedContinuation<Void,Never>?
    func pause() async {
        await withCheckedContinuation { continuation in
            probe = continuation; entered?.resume(); entered = nil
        }
    }
    func waitForProbe() async {
        if probe == nil { await withCheckedContinuation { entered = $0 } }
    }
    func release() { probe?.resume(); probe = nil }
}
