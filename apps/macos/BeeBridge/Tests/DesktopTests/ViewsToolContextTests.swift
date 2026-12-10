import AppKit
import SwiftUI
import XCTest
@testable import BeeBridgeDesktop
#if SWIFT_PACKAGE
import CredentialVault
#endif

final class ViewsToolContextTests: XCTestCase {
    func testProfileIsSpecificToCodexWhenEditingOrSavingALocation() {
        let context = DesktopToolContext(configDirectory: "/tmp/fixture/config", projectDirectory: "/tmp/fixture/project", profile: "work")
        XCTAssertEqual(context.forEditing(.codex), context)
        let claude = context.forEditing(.claude)
        XCTAssertEqual(claude.configDirectory, context.configDirectory)
        XCTAssertEqual(claude.projectDirectory, context.projectDirectory)
        XCTAssertEqual(claude.profile, "")
        XCTAssertFalse(DesktopToolContext().isCustomized)
        XCTAssertTrue(claude.isCustomized)
        XCTAssertTrue(DesktopToolContext(profile: "work").isCustomized)
    }

    @MainActor
    func testClaudeAutomaticConfigLabelMatchesTheRouteDirectory() async throws {
        let fixture = try ToolRouteFixture()
        let fallback = fixture.home.appendingPathComponent(".claude", isDirectory: true)
        let inherited = fixture.home.appendingPathComponent("Claude CLI override", isDirectory: true)
        try FileManager.default.createDirectory(at: inherited, withIntermediateDirectories: false)
        let inheritedAlias = inherited.path.replacingOccurrences(of: "/private/tmp/", with: "/tmp/", options: .anchored)
        let locations: [([String: String], URL)] = [
            ([:], fallback),
            (["CLAUDE_CONFIG_DIR": ""], fallback),
            (["CLAUDE_CONFIG_DIR": inheritedAlias], inherited)
        ]
        for (environment, expected) in locations {
            let editor = DesktopToolContextEditor(tool: .claude, context: .init(), home: fixture.home.path,
                                                  environment: environment, save: { _ in nil }, close: {})
            let route = try await fixture.service(environment: environment).inspect(.claude)
            XCTAssertEqual(editor.automaticConfigLabel, "自动 · \(expected.path)")
            XCTAssertEqual(editor.contextToSave, DesktopToolContext())
            XCTAssertEqual(route.path, expected.appendingPathComponent("settings.json").path)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fallback.path))
    }

    func testUnverifiedInstallationIsDistinctFromScanningAndConfirmedAbsence() {
        XCTAssertFalse(DesktopToolState().installationUnverified)
        XCTAssertFalse(DesktopToolState(installed: true).installationUnverified)
        XCTAssertFalse(DesktopToolState(installed: false, canInstall: true).installationUnverified)
        XCTAssertTrue(DesktopToolState(installed: false, canInstall: false).installationUnverified)
    }

    func testInstallHandoffControlsRequireAnIdleMissingTool() {
        var state = DesktopToolState(installed: false, canInstall: true, installPending: true)
        XCTAssertTrue(state.awaitingExternalInstall)
        state.busy = true
        XCTAssertFalse(state.awaitingExternalInstall)
        state.busy = false
        state.installed = true
        XCTAssertFalse(state.awaitingExternalInstall)
        state.installed = nil
        XCTAssertFalse(state.awaitingExternalInstall)
        state.installed = false
        state.canInstall = false
        XCTAssertTrue(state.installationUnverified)
        XCTAssertFalse(state.awaitingExternalInstall)
        state.canInstall = true
        state.installPending = false
        XCTAssertFalse(state.awaitingExternalInstall)
    }

    @MainActor
    func testCenterAndCompactInstallButtonsUseTheSameDesktopCommand() async throws {
        for compact in [false, true] {
            let account = try AccountFixture(), route = try ToolRouteFixture(), installer = try InstallerFixture()
            defer { installer.remove() }
            let stats = DesktopUsageService(cacheDirectory: nil, now: { Date() }, transport: { _, _ in throw URLError(.notConnectedToInternet) })
            let store = DesktopStore(accounts: account.service, routes: route.service(),
                                     installer: DesktopInstaller(dependencies: installer.dependencies),
                                     stats: stats, recordsURL: route.home.appendingPathComponent("records.json"))
            store.start()
            let deadline = ContinuousClock.now + .seconds(3)
            while store.primaryDesktopAction(for: .claude) == .detecting && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(store.primaryDesktopAction(for: .claude), .install)
            var presentations = 0
            let forward: (() -> Void)? = compact ? { presentations += 1 } : nil
            let row = DesktopToolRow(store: store, tool: .claude, compact: compact, showConnectionCenter: forward)
            let host = NSHostingView(rootView: row.frame(width: compact ? 288 : 540))
            XCTAssertGreaterThan(host.fittingSize.height, 0)
            XCTAssertLessThanOrEqual(host.fittingSize.width, compact ? 288 : 540)

            row.performPrimaryAction()
            XCTAssertEqual(store.sheet, .install(.claudeApp))
            XCTAssertEqual(presentations, compact ? 1 : 0)
            XCTAssertFalse(store.isDesktopLaunchActive)
            row.performPrimaryAction()
            XCTAssertEqual(store.sheet, .install(.claudeApp))
            XCTAssertEqual(presentations, compact ? 2 : 0)
            store.cancelInstall(.claudeApp)
            while store.claudeApp.busy && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(store.claudeApp.busy)
        }
    }

    func testDesktopPrimaryActionCopyAndEnabledState() {
        XCTAssertEqual(DesktopPrimaryAction.install.title, "下载安装")
        XCTAssertEqual(DesktopPrimaryAction.useBeeBridge.title, "使用蜂桥打开")
        XCTAssertEqual(DesktopPrimaryAction.useDefaultConfiguration.title, "默认配置打开")
        XCTAssertTrue(DesktopPrimaryAction.reviewConfiguration.isEnabled)
        XCTAssertTrue(DesktopPrimaryAction.verifyInstallation.isEnabled)
        XCTAssertFalse(DesktopPrimaryAction.detecting.isEnabled)
        XCTAssertFalse(DesktopPrimaryAction.busy.isEnabled)
    }
}
