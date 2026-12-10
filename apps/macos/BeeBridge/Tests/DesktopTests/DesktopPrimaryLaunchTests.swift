import Foundation
import XCTest
@testable import BeeBridgeDesktop

@MainActor
final class DesktopPrimaryLaunchTests: XCTestCase {
    func testCodexReopensThirdPartyAndBeeBridgeConfigurationsOfflineWithoutWrites() async throws {
        let fixture = try PrimaryLaunchFixture(tool: .codex)
        let store = fixture.store
        let config = fixture.route.config(.codex)
        let original = Data("""
        model_provider = 'private'
        model = 'private-model'

        [model_providers.private]
        base_url = 'https://third-party.invalid/v1'
        wire_api = 'responses'
        """.utf8)
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try original.write(to: config)
        try await fixture.start()
        XCTAssertEqual(store.tools[.codex]?.source, .other)

        try await assertOpensKeepingFiles(fixture, handoffCount: 2)
        _ = try await fixture.routes.apply(.codex, model: "desktop-model", key: "sk-SyntheticFixtureCodex", accountID: 41)
        store.detectInstallation(.tool(.codex))
        try await eventually { store.tools[.codex]?.source == .bee }

        try await assertOpensKeepingFiles(fixture, handoffCount: 4)
        let configured = try fixture.localFiles()
        store.openConflict(.codex)
        try await eventually { store.canConfirmRestore(.codex) }
        XCTAssertEqual(store.restorePreview?.source, .other)
        store.dismissSheet()
        XCTAssertEqual(try fixture.localFiles(), configured)
        store.openConflict(.codex)
        try await eventually { store.canConfirmRestore(.codex) }
        store.confirmRestore(.codex)
        try await eventually { store.tools[.codex]?.source == .other && store.tools[.codex]?.busy == false }
        XCTAssertEqual(try Data(contentsOf: config), original)
        XCTAssertEqual(fixture.handoffs, 4)
    }

    func testCodexOfficialRestoreRequiresPreviewAndConfirmation() async throws {
        let fixture = try PrimaryLaunchFixture(tool: .codex)
        let store = fixture.store
        _ = try await fixture.routes.apply(.codex, model: "desktop-model", key: "sk-SyntheticFixtureCodex", accountID: 41)
        try await fixture.start()
        let configured = try fixture.localFiles()
        store.selectSource(.official, for: .codex)
        XCTAssertEqual(store.sheet, .conflict(.codex))
        try await eventually { store.canConfirmRestore(.codex) }
        XCTAssertEqual(store.restorePreview?.source, .official)
        XCTAssertEqual(try fixture.localFiles(), configured)
        store.confirmRestore(.codex)
        try await eventually { store.tools[.codex]?.source == .official && store.tools[.codex]?.busy == false }
        XCTAssertEqual(fixture.handoffs, 0)
    }

    func testCodexOpenDeduplicatesAndRetriesWithoutRebinding() async throws {
        let fixture = try PrimaryLaunchFixture(tool: .codex)
        let store = fixture.store
        try await fixture.start()
        let files = try fixture.localFiles()
        var assessment: CheckedContinuation<Void, Never>?
        defer { assessment?.resume() }
        fixture.beforeCodexAssessment = { await withCheckedContinuation { assessment = $0 } }
        fixture.failNextOpen = true
        store.performDesktopAction(.codex)
        XCTAssertTrue(store.openingTools.contains(.codex))
        try await eventually { assessment != nil }
        store.performDesktopAction(.codex)
        store.openTool(.codex)
        let pending = assessment
        assessment = nil
        fixture.beforeCodexAssessment = nil
        pending?.resume()
        try await eventually { !store.openingTools.contains(.codex) }

        XCTAssertEqual(fixture.handoffs, 1)
        XCTAssertEqual(store.notice, InstallerOpenError.applicationFailed.localizedDescription)
        store.performDesktopAction(.codex)
        try await eventually { !store.openingTools.contains(.codex) }
        XCTAssertEqual(fixture.handoffs, 2)
        XCTAssertEqual(try fixture.localFiles(), files)
        XCTAssertTrue(fixture.account.requests.isEmpty)
        XCTAssertTrue(store.history.isEmpty)
    }

    func testClaudeOpensCurrentProfileWhileRunningWithoutWaitingForExit() async throws {
        let fixture = try PrimaryLaunchFixture(tool: .claude, running: true)
        let store = fixture.store
        try fixture.writeThirdPartyClaudeProfile()
        try await fixture.start()
        XCTAssertEqual(store.claudeDesktopStatus?.activeProfileName, "Third-party Profile")
        try await assertOpensKeepingFiles(fixture, handoffCount: 2)

        _ = try await fixture.library.apply(key: "sk-SyntheticFixtureClaudeProfile")
        store.recheckClaudeDesktopGateway()
        try await eventually { store.claudeDesktopStatus?.usingBeeBridge == true && !store.checkingClaudeDesktopGateway }
        try await assertOpensKeepingFiles(fixture, handoffCount: 4)
        XCTAssertEqual(fixture.observerCount, 0)

        let configured = try fixture.localFiles()
        store.openClaudeDesktopRestore()
        try await eventually { !store.checkingClaudeDesktopGateway }
        XCTAssertEqual(store.claudeDesktopStatus?.originalProfileName, "Third-party Profile")
        XCTAssertEqual(try fixture.localFiles(), configured)
        store.dismissSheet()
        XCTAssertEqual(try fixture.localFiles(), configured)
        store.openClaudeDesktopRestore()
        try await eventually { store.canConfirmClaudeDesktopRestore }
        store.confirmClaudeDesktopRestore()
        try await eventually { store.claudeDesktopResult == .restore && store.claudeDesktopOperation == nil }
        XCTAssertEqual(store.claudeDesktopStatus?.activeProfileName, "Third-party Profile")
        XCTAssertEqual(store.claudeDesktopStatus?.isRunning, true)
        XCTAssertEqual(fixture.handoffs, 4)
        XCTAssertEqual(fixture.observerCount, 0)
        XCTAssertTrue(store.claudeDesktopNeedsRestart)
        store.dismissSheet()

        // Claude can be relaunched from Finder before the next probe observes it stopped.
        fixture.setClaudeProcessIDs([200])
        store.recheckClaudeDesktopGateway()
        try await eventually { !store.checkingClaudeDesktopGateway }
        XCTAssertEqual(store.claudeDesktopStatus?.isRunning, true)
        XCTAssertFalse(store.claudeDesktopNeedsRestart)
        try await assertOpensKeepingFiles(fixture, handoffCount: 6)
    }

    func testOrdinaryOpenAllowsConfigurationConflicts() async throws {
        for tool in [ClientTool.codex, .claude] {
            let fixture = try PrimaryLaunchFixture(tool: tool)
            let file = tool == .codex ? fixture.route.config(.codex) : fixture.claudeProfiles.appendingPathComponent("_meta.json")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("invalid configuration".utf8).write(to: file)
            try await fixture.start()
            if tool == .codex { XCTAssertEqual(fixture.store.tools[.codex]?.source, .conflict) }
            else { XCTAssertEqual(fixture.store.claudeDesktopStatus?.conflict, true) }
            try await assertOpensKeepingFiles(fixture, handoffCount: 2)
        }
    }

    private func assertOpensKeepingFiles(_ fixture: PrimaryLaunchFixture, handoffCount: Int) async throws {
        let store = fixture.store
        let files = try fixture.localFiles()
        for _ in 0..<2 {
            var presentedConnectionCenter = false
            store.performDesktopAction(fixture.tool) { presentedConnectionCenter = true }
            XCTAssertTrue(store.openingTools.contains(fixture.tool), "The primary action should launch immediately")
            XCTAssertFalse(presentedConnectionCenter)
            XCTAssertNil(store.sheet)
            try await eventually { !store.openingTools.contains(fixture.tool) }
        }
        XCTAssertEqual(fixture.handoffs, handoffCount)
        XCTAssertEqual(try fixture.localFiles(), files)
        XCTAssertNil(store.account)
        XCTAssertTrue(fixture.account.requests.isEmpty)
        XCTAssertTrue(store.history.isEmpty)
    }

    private func eventually(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !predicate() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard predicate() else {
            XCTFail("The desktop workflow did not reach the expected state", file: file, line: line)
            throw URLError(.timedOut)
        }
    }
}

@MainActor
private final class PrimaryLaunchFixture {
    let tool: ClientTool
    let account: AccountFixture
    let route: ToolRouteFixture
    let library: ClaudeDesktopGatewayLibrary
    let routes: DesktopRouteService
    let claudeProfiles: URL
    private let installer: InstallerFixture
    private(set) var observerCount = 0
    private(set) var handoffs = 0
    var failNextOpen = false
    var beforeCodexAssessment: (() async -> Void)?

    lazy var store: DesktopStore = {
        var dependencies = installer.dependencies
        dependencies.validateCode = { _, _, _, _, _ in }
        dependencies.assessCodexExecution = { [weak self] _, _, _ in await self?.beforeCodexAssessment?() }
        dependencies.openApplication = { [weak self] _ in
            guard let self else { return }
            handoffs += 1
            if failNextOpen {
                failNextOpen = false
                throw tool == .codex ? InstallerOpenError.applicationFailed : InstallerOpenError.claudeApplicationFailed
            }
        }
        dependencies.isApplicationRunning = { [running] _ in running.values.last?.isEmpty == false }
        dependencies.observeApplicationTerminations = { [weak self] _ in
            self?.observerCount += 1
            return { }
        }
        let stats = DesktopUsageService(cacheDirectory: nil, now: { Date() }, transport: { _, _ in throw URLError(.notConnectedToInternet) })
        return DesktopStore(accounts: account.service, routes: routes, installer: DesktopInstaller(dependencies: dependencies),
                            stats: stats, recordsURL: route.home.appendingPathComponent("store/state.json"), claudeDesktopLibrary: library)
    }()

    private let running = InstallerTrace<Set<pid_t>>()

    init(tool: ClientTool, running: Bool = false) throws {
        self.tool = tool
        account = try AccountFixture()
        route = try ToolRouteFixture()
        installer = try InstallerFixture()
        if tool == .codex { try installer.makeApp("Codex.app", identifier: "com.openai.codex") }
        else { try installer.makeApp("Claude.app", identifier: "com.anthropic.claudefordesktop") }
        self.running.append(running ? [100] : [])
        let profiles = route.home.appendingPathComponent("Profiles")
        claudeProfiles = profiles
        routes = route.service()
        library = ClaudeDesktopGatewayLibrary(libraryDirectory: profiles, stateDirectory: route.home.appendingPathComponent("Gateway"),
                                              runningProcessIDs: { [running = self.running] in running.values.last ?? [] })
        account.reply = { _ in throw URLError(.notConnectedToInternet) }
    }

    deinit { installer.remove() }

    func start() async throws {
        store.start()
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            let ready = tool == .codex ? store.tools[.codex]?.installed == true
                : store.claudeDesktopStatus != nil && !store.checkingClaudeDesktopGateway
            if ready { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw URLError(.timedOut)
    }

    func setClaudeProcessIDs(_ ids: Set<pid_t>) { running.append(ids) }

    func writeThirdPartyClaudeProfile() throws {
        let id = "a8b00fbf-9842-4612-9ea6-218a5bb751ba"
        try FileManager.default.createDirectory(at: claudeProfiles, withIntermediateDirectories: true)
        try Data(#"{"inferenceProvider":"gateway","inferenceGatewayBaseUrl":"https://previous.invalid","inferenceGatewayApiKey":"previous-fixture-key"}"#.utf8)
            .write(to: claudeProfiles.appendingPathComponent(id + ".json"))
        try Data(#"{"appliedId":"\#(id)","entries":[{"id":"\#(id)","name":"Third-party Profile"}]}"#.utf8)
            .write(to: claudeProfiles.appendingPathComponent("_meta.json"))
    }

    func localFiles() throws -> [String: Data] {
        var files: [String: Data] = [:]
        for (prefix, root) in [("route/", route.home), ("account/", account.directory)] {
            guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            for case let file as URL in entries where try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                let relativePath = String(file.path.dropFirst(root.path.count))
                files[prefix + relativePath] = try Data(contentsOf: file)
            }
        }
        return files
    }
}
