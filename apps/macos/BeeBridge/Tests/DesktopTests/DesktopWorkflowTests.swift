import Foundation
import XCTest
@testable import BeeBridgeDesktop
#if SWIFT_PACKAGE
import CredentialVault
#endif

@MainActor
final class DesktopWorkflowTests: XCTestCase {
    func testPrimaryDesktopActionCanAuthorizeConnectAndRestoreOfflineWithoutDuplicatingLaunch() async throws {
        let account = try AccountFixture(), route = try ToolRouteFixture(), install = try InstallerFixture()
        defer { install.remove() }
        var dependencies = install.dependencies
        try install.makeApp("Codex.app", identifier: "com.openai.codex")
        dependencies.validateCode = { _, _, _, _, _ in }
        let launches = InstallerTrace<String>()
        dependencies.openApplication = { launches.append($0.lastPathComponent) }
        let stats = DesktopUsageService(cacheDirectory: nil, now: { Date() }) { _, _ in throw URLError(.notConnectedToInternet) }
        let file = route.home.appendingPathComponent("store/state.json")
        let store = DesktopStore(accounts: account.service, routes: route.service(), installer: DesktopInstaller(dependencies: dependencies), stats: stats, recordsURL: file)
        let secret = "sk-SyntheticDesktopWorkflow00042"
        account.reply = { [unowned account] request in
            switch request.url?.path {
            case "/api/token", "/api/token/":
                return (200, #"{"success":true,"data":{"page":1,"page_size":100,"total":1,"items":[{"id":42,"name":"本机测试","key":"ABCD**********WXYZ","status":1,"expired_time":-1,"remain_quota":100,"unlimited_quota":true,"group":"auto"}]}}"#)
            case "/api/token/42/key": return (200, #"{"success":true,"data":{"key":"\#(secret)"}}"#)
            case "/v1/models": return (200, #"{"data":[{"id":"compatible-model"}]}"#)
            default: return try account.defaultReply(request)
            }
        }
        store.start()
        try await waitUntil { store.tools[.codex]?.source == .official }
        XCTAssertEqual(store.primaryDesktopAction(for: .codex), .useBeeBridge)
        store.performDesktopAction(.codex, presentInConnectionCenter: nil)
        store.performDesktopAction(.codex, presentInConnectionCenter: nil)
        try await waitUntil { store.sheet == .account }
        XCTAssertTrue(launches.values.isEmpty)
        XCTAssertFalse(account.requests.contains { $0.contains("/42/key") })
        store.connect()
        try await waitUntil { store.sheet == .bind(.codex) && !store.busyBinding }
        XCTAssertEqual(store.selectedKeyID, 42)
        XCTAssertTrue(store.selectedModel.isEmpty)
        XCTAssertTrue(store.canConfirmBinding(.codex))
        store.confirmBinding(.codex)
        try await waitUntil { store.tools[.codex]?.source == .bee && store.history.count == 1 && launches.values.count == 1 && !store.isDesktopLaunchActive }
        XCTAssertEqual(account.requests.filter { $0 == "POST /api/token/42/key" }.count, 1)
        XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains(secret))
        store.openPage(.history); store.menuOpened()
        account.reply = { _ in throw URLError(.notConnectedToInternet) }
        store.performDesktopAction(.codex, presentInConnectionCenter: nil)
        try await waitUntil { store.tools[.codex]?.source == .official && store.history.count == 2 && launches.values.count == 2 && !store.isDesktopLaunchActive }
        store.performDesktopAction(.codex, presentInConnectionCenter: nil)
        try await waitUntil { store.tools[.codex]?.source == .bee && store.history.count == 3 && launches.values.count == 3 && !store.isDesktopLaunchActive }
        XCTAssertEqual(launches.values, ["Codex.app", "Codex.app", "Codex.app"])
        XCTAssertEqual(account.requests.filter { $0 == "POST /api/token/42/key" }.count, 1)
        store.disconnect(); XCTAssertNil(store.account); XCTAssertNil(store.usage); XCTAssertNil(store.overview)
        store.performDesktopAction(.codex, presentInConnectionCenter: nil)
        try await waitUntil { store.tools[.codex]?.source == .official && store.history.count == 4 && launches.values.count == 4 && !store.isDesktopLaunchActive }
        XCTAssertEqual(try LocalRecords.load(from: file).events.map(\.to), [.official,.bee,.official,.bee])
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
        store.openTool(.codex)
        store.openTool(.codex)
        store.selectSource(.bee, for: .codex)
        XCTAssertEqual(store.openingTools, [.codex])
        XCTAssertNil(store.sheet)
        try await waitUntil { !handoffs.values.isEmpty }
        await gate.waitForProbe()
        await gate.release()
        try await waitUntil { store.openingTools.isEmpty }
        XCTAssertEqual(handoffs.values.map(\.lastPathComponent), ["Codex.app"])
        XCTAssertEqual(store.tools[.codex]?.source, source)
        XCTAssertTrue(store.history.isEmpty)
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

        store.openTool(.claude)
        XCTAssertTrue(store.openingTools.isEmpty)
        store.showInstall(.claudeApp)
        XCTAssertEqual(store.sheet, .install(.claudeApp))
        XCTAssertFalse(store.claudeApp.busy)
        XCTAssertFalse(store.claudeApp.canInstall)
        store.dismissSheet()
        store.openLegacyClaudeRestore()
        XCTAssertNil(store.sheet)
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
        var deps = install.dependencies
        deps.download = { asset, url, progress in
            let isClaude = asset.url == InstallerSources.claudeAppImage.url
            progress(isClaude ? 0.25 : 0.5)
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
        store.showInstall(.claudeApp)
        try await waitUntil { store.claudeApp.detail.hasSuffix("25%") }
        store.dismissSheet()
        store.showInstall(.tool(.codex))
        try await waitUntil { store.installState(.tool(.codex)).detail.hasSuffix("50%") }
        store.cancelInstall(.claudeApp)
        claudeGate.finish()
        try await waitUntil { !store.claudeApp.busy }
        XCTAssertEqual(store.sheet, .install(.tool(.codex)))
        XCTAssertTrue(store.installState(.tool(.codex)).busy)
        XCTAssertFalse(store.claudeApp.installPending)
        codexGate.finish()
        try await waitUntil { store.installState(.tool(.codex)).awaitingExternalInstall }
        XCTAssertEqual(handoffs.values, [.diskImage])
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
