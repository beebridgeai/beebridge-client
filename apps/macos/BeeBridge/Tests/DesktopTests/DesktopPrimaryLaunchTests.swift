import Foundation
import XCTest
@testable import BeeBridgeDesktop

@MainActor
final class DesktopPrimaryLaunchTests: XCTestCase {
    func testCodexRetryUsesVerifiedConfigurationWithoutRebinding() async throws {
        let fixture = try PrimaryLaunchFixture(tool: .codex)
        let store = fixture.store
        defer { store.cancelDesktopLaunch() }
        fixture.failNextOpen = true
        try await fixture.start()
        store.performDesktopAction(.codex)
        try await eventually { store.canConfirmBinding(.codex) }
        store.confirmBinding(.codex)
        try await eventually {
            if case .failed = store.desktopLaunchStatus { return true }
            return false
        }
        let config = fixture.route.config(.codex)
        let saved = try Data(contentsOf: config)
        let requests = fixture.account.requests
        let events = store.history.map(\.id)
        XCTAssertEqual(fixture.handoffs, 1)
        fixture.account.reply = { _ in throw URLError(.notConnectedToInternet) }
        store.retryDesktopLaunch()
        store.retryDesktopLaunch()
        try await eventually { !store.isDesktopLaunchActive }
        XCTAssertEqual(fixture.handoffs, 2)
        XCTAssertEqual(try Data(contentsOf: config), saved)
        XCTAssertEqual(store.history.map(\.id), events)
        XCTAssertEqual(fixture.account.requests, requests)
    }

    func testCodexPreflightRejectsCustomDirectoryBeforeChangingConfiguration() async throws {
        let fixture = try PrimaryLaunchFixture(tool: .codex)
        let store = fixture.store
        try await fixture.start()
        let custom = fixture.route.home.appendingPathComponent("Custom Codex")
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: false)
        let locationError = await store.setContext(.codex, configDirectory: custom.path, projectDirectory: "", profile: "")
        XCTAssertNil(locationError)
        let requests = fixture.account.requests
        store.performDesktopAction(.codex)
        try await eventually { !store.isDesktopLaunchActive }
        XCTAssertEqual(store.notice, InstallerOpenError.codexContextRequiresCLI.localizedDescription)
        XCTAssertEqual(fixture.account.requests, requests)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.route.config(.codex).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: custom.appendingPathComponent("config.toml").path))
        XCTAssertEqual(fixture.handoffs, 0)
    }

    func testCodexConfigurationChangedDuringFinalAssessmentIsNotOpened() async throws {
        let fixture = try PrimaryLaunchFixture(tool: .codex)
        let store = fixture.store
        var assessment: CheckedContinuation<Void, Never>?
        defer { assessment?.resume(); store.cancelDesktopLaunch() }
        try await fixture.start()
        store.performDesktopAction(.codex)
        try await eventually { store.canConfirmBinding(.codex) }
        fixture.beforeCodexAssessment = {
            await withCheckedContinuation { assessment = $0 }
        }
        store.confirmBinding(.codex)
        try await eventually { assessment != nil }
        let config = fixture.route.config(.codex)
        let saved = try Data(contentsOf: config)
        try (saved + Data("\n# External edit during final native assessment\n".utf8)).write(to: config)
        fixture.beforeCodexAssessment = nil
        assessment?.resume()
        assessment = nil
        try await eventually { !store.isDesktopLaunchActive }
        XCTAssertEqual(fixture.handoffs, 0)
        XCTAssertTrue(store.notice?.contains("Codex 配置已变化") == true)
        store.retryDesktopLaunch()
        XCTAssertEqual(fixture.handoffs, 0)
    }

    func testCodexKeyChangedDuringFinalAssessmentIsNotOpened() async throws {
        let fixture = try PrimaryLaunchFixture(tool: .codex)
        let store = fixture.store
        var assessment: CheckedContinuation<Void, Never>?
        defer { assessment?.resume(); store.cancelDesktopLaunch() }
        try await fixture.start()
        store.performDesktopAction(.codex)
        try await eventually { store.canConfirmBinding(.codex) }
        fixture.beforeCodexAssessment = { await withCheckedContinuation { assessment = $0 } }
        store.confirmBinding(.codex)
        try await eventually { assessment != nil }
        try fixture.account.credentials.saveModelKey("sk-SyntheticFixtureRotated", accountID: 41, keyID: 42)
        fixture.beforeCodexAssessment = nil
        assessment?.resume()
        assessment = nil
        try await eventually { !store.isDesktopLaunchActive }
        XCTAssertEqual(fixture.handoffs, 0)
        XCTAssertTrue(store.notice?.contains("API Key 已变化") == true)
    }

    func testDelayedCodexBindingFromPreviousAccountCannotLaunchAfterReauthorization() async throws {
        let fixture = try PrimaryLaunchFixture(tool: .codex)
        let store = fixture.store
        try await fixture.start()
        let reply = try XCTUnwrap(fixture.account.reply)
        fixture.account.reply = { request in
            if request.url?.path == "/api/token/42/key" { return (401, #"{"success":false,"code":"AUTH_SESSION_REVOKED"}"#) }
            return try await reply(request)
        }
        store.performDesktopAction(.codex)
        try await eventually { store.needsReconnect && store.sheet == .account }
        fixture.account.token = .init(pat: "nap_" + String(repeating: "t", count: 43), expiresAt: fixture.account.token.expiresAt)
        fixture.account.reply = { request in
            if request.url?.path == "/api/user/self" { return fixture.account.profile(id: 52, quota: 1000) }
            return try await reply(request)
        }
        store.connect()
        try await eventually { store.account?.id == 52 && !store.busyAccount && !store.isDesktopLaunchActive }
        XCTAssertNil(store.sheet)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.route.config(.codex).path))
        XCTAssertEqual(fixture.handoffs, 0)
    }

    func testRunningClaudeWaitsOnceAndOpensOnlyAfterVerifiedExit() async throws {
        let fixture = try PrimaryLaunchFixture(tool: .claude, running: true)
        let store = fixture.store
        defer { store.cancelDesktopLaunch() }
        try await fixture.start()
        store.performDesktopAction(.claude)
        try await eventually { store.canApplyClaudeDesktopGateway }
        store.applyClaudeDesktopGateway()
        try await eventually { store.desktopLaunchStatus == .waitingForClaude && fixture.observerCount == 1 }
        let configured = try await fixture.library.inspect()
        XCTAssertTrue(configured.usingBeeBridge)
        XCTAssertEqual(fixture.handoffs, 0)
        store.performDesktopAction(.claude)
        XCTAssertEqual(fixture.observerCount, 1)
        fixture.notifyTermination("unrelated.fixture.app")
        XCTAssertEqual(fixture.handoffs, 0)
        fixture.quitClaude()
        try await eventually { fixture.handoffs == 1 && !store.isDesktopLaunchActive }
        XCTAssertEqual(fixture.observerCount, 0)
    }

    func testClaudeProfileChangedDuringKeySelectionCannotBeReplacedOrLaunched() async throws {
        let fixture = try PrimaryLaunchFixture(tool: .claude)
        let store = fixture.store
        defer { store.cancelDesktopLaunch() }
        try await fixture.start()
        store.performDesktopAction(.claude)
        try await eventually { store.canApplyClaudeDesktopGateway }
        _ = try await fixture.library.apply(model: "external-model", key: "sk-SyntheticFixtureExternalProfile")
        store.recheckClaudeDesktopGateway()
        try await eventually { !store.checkingClaudeDesktopGateway && store.claudeDesktopStatus?.model == "external-model" }
        store.applyClaudeDesktopGateway()
        try await eventually { !store.isDesktopLaunchActive }
        let configured = try await fixture.library.inspect()
        XCTAssertEqual(configured.model, "external-model")
        XCTAssertEqual(fixture.handoffs, 0)
    }

    func testClosingOrDisconnectingDuringClaudeQuitWaitCancelsTheOpen() async throws {
        for disconnect in [false, true] {
            let fixture = try PrimaryLaunchFixture(tool: .claude, running: true)
            let store = fixture.store
            defer { store.cancelDesktopLaunch() }
            try await fixture.start()
            store.performDesktopAction(.claude)
            try await eventually { store.canApplyClaudeDesktopGateway }
            store.applyClaudeDesktopGateway()
            try await eventually { store.desktopLaunchStatus == .waitingForClaude && fixture.observerCount == 1 }
            if disconnect { store.disconnect() } else { store.dismissSheet() }
            try await eventually { fixture.observerCount == 0 && !store.isDesktopLaunchActive }
            fixture.quitClaude()
            XCTAssertEqual(fixture.handoffs, 0)
            let configured = try await fixture.library.inspect()
            XCTAssertTrue(configured.usingBeeBridge)
        }
    }

    func testSettingsRestoreCannotConsumePrimaryClaudeRestorePreview() async throws {
        let fixture = try PrimaryLaunchFixture(tool: .claude, running: true)
        let store = fixture.store
        defer { store.cancelDesktopLaunch() }
        _ = try await fixture.library.apply(key: "sk-SyntheticFixtureLegacyProfile")
        try await fixture.start()
        XCTAssertEqual(store.configuredDesktopCount, 1)
        store.performDesktopAction(.claude)
        try await eventually { store.canConfirmClaudeDesktopRestore }
        XCTAssertFalse(store.canRestoreClaudeDesktopGateway)
        store.restoreClaudeDesktopGateway()
        XCTAssertNil(store.claudeDesktopOperation)
        store.confirmClaudeDesktopRestore()
        try await eventually { store.desktopLaunchStatus == .waitingForClaude && fixture.observerCount == 1 }
        XCTAssertEqual(store.configuredDesktopCount, 0)
        let restored = try await fixture.library.inspect()
        XCTAssertFalse(restored.usingBeeBridge)
        fixture.quitClaude()
        try await eventually { fixture.handoffs == 1 && !store.isDesktopLaunchActive }
    }

    func testProfileChangedDuringClaudeQuitWaitCannotBeLaunchedOrRetried() async throws {
        let fixture = try PrimaryLaunchFixture(tool: .claude, running: true)
        let store = fixture.store
        defer { store.cancelDesktopLaunch() }
        try await fixture.start()
        store.performDesktopAction(.claude)
        try await eventually { store.canApplyClaudeDesktopGateway }
        store.applyClaudeDesktopGateway()
        try await eventually { store.desktopLaunchStatus == .waitingForClaude && fixture.observerCount == 1 }
        _ = try await fixture.library.apply(key: "sk-SyntheticFixtureChangedProfile")
        fixture.quitClaude()
        try await eventually { !store.isDesktopLaunchActive }
        store.retryDesktopLaunch()
        XCTAssertEqual(fixture.handoffs, 0)
        XCTAssertTrue(store.notice?.contains("Profile 已变化") == true)
    }

    private func eventually(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !predicate() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard predicate() else {
            XCTFail("The desktop launch did not reach the expected state", file: file, line: line)
            throw URLError(.timedOut)
        }
    }
}

@MainActor
private final class PrimaryLaunchFixture {
    static let claudeIdentifier = "com.anthropic.claudefordesktop"
    let account: AccountFixture
    let route: ToolRouteFixture
    let library: ClaudeDesktopGatewayLibrary
    private let installer: InstallerFixture
    private let tool: ClientTool
    private let running: InstallerTrace<Bool>
    private var observers: [UUID: @Sendable (String) -> Void] = [:]
    var observerCount: Int { observers.count }
    var handoffs = 0
    var failNextOpen = false
    var beforeCodexAssessment: (() async -> Void)?

    lazy var store: DesktopStore = {
        var dependencies = installer.dependencies
        dependencies.validateCode = { _, _, _, _, _ in }
        dependencies.assessCodexExecution = { [weak self] _, _, _ in await self?.beforeCodexAssessment?() }
        dependencies.openApplication = { [unowned self] _ in
            handoffs += 1
            if failNextOpen {
                failNextOpen = false
                throw InstallerOpenError.applicationFailed
            }
        }
        dependencies.isApplicationRunning = { [running] _ in running.values.last == true }
        dependencies.observeApplicationTerminations = { [unowned self] observer in
            let id = UUID()
            observers[id] = observer
            return { [weak self] in self?.observers.removeValue(forKey: id) }
        }
        let stats = DesktopUsageService(cacheDirectory: nil, now: { Date() }, transport: { _, _ in throw URLError(.notConnectedToInternet) })
        return DesktopStore(accounts: account.service, routes: route.service(), installer: DesktopInstaller(dependencies: dependencies),
                            stats: stats, recordsURL: route.home.appendingPathComponent("store/state.json"), claudeDesktopLibrary: library)
    }()

    init(tool: ClientTool, running isRunning: Bool = false) throws {
        self.tool = tool
        account = try AccountFixture()
        route = try ToolRouteFixture()
        installer = try InstallerFixture()
        if tool == .codex { try installer.makeApp("Codex.app", identifier: "com.openai.codex") }
        else { try installer.makeApp("Claude.app", identifier: Self.claudeIdentifier) }
        let running = InstallerTrace<Bool>()
        running.append(isRunning)
        self.running = running
        library = ClaudeDesktopGatewayLibrary(libraryDirectory: route.home.appendingPathComponent("Profiles"),
                                              stateDirectory: route.home.appendingPathComponent("Gateway"),
                                              isRunning: { running.values.last == true })
        let key = "sk-SyntheticFixtureDesktopLaunch"
        account.reply = { [unowned account] request in
            switch request.url?.path {
            case "/api/token/", "/api/token":
                return (200, #"{"success":true,"data":{"page":1,"page_size":100,"total":1,"items":[{"id":42,"name":"Fixture","key":"ABCD**********WXYZ","status":1,"expired_time":-1,"remain_quota":100,"unlimited_quota":true,"group":"auto"}]}}"#)
            case "/api/token/42/key": return (200, #"{"success":true,"data":{"key":"\#(key)"}}"#)
            case "/v1/models": return (200, #"{"data":[{"id":"desktop-model","supported_endpoint_types":["openai-response","anthropic"]}]}"#)
            default: return try account.defaultReply(request)
            }
        }
    }

    deinit { installer.remove() }

    func start() async throws {
        store.start()
        store.connect()
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            let configured = tool == .codex ? store.tools[.codex]?.installed == true : store.claudeDesktopStatus?.canApply == true
            if configured && store.account != nil && !store.busyAccount { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw URLError(.timedOut)
    }

    func notifyTermination(_ identifier: String) {
        for observer in observers.values { observer(identifier) }
    }

    func quitClaude() {
        running.append(false)
        notifyTermination(Self.claudeIdentifier)
        notifyTermination(Self.claudeIdentifier)
    }
}
