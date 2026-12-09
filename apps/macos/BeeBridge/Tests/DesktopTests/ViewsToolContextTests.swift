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

    func testSourceSwitchNamesTheActualRouteAndActualRestoreDestination() {
        let cases: [(ToolSource, ToolSource?, String, String)] = [
            (.official, nil, "当前配置 · 官方", "官方"),
            (.other, nil, "当前配置 · 其他服务", "其他服务"),
            (.bee, .official, "当前配置 · 蜂桥", "官方"),
            (.bee, .other, "当前配置 · 蜂桥", "其他服务"),
            (.bee, nil, "当前配置 · 蜂桥", "原配置"),
            (.unknown, nil, "配置来源待确认", "原配置")
        ]
        for (current, destination, status, alternate) in cases {
            let row = DesktopToolState(installed: true, source: current, restoreDestination: destination)
            XCTAssertEqual(row.source.configurationStatus, status)
            XCTAssertEqual(row.alternateServiceLabel, alternate)
        }
    }

    @MainActor
    func testBeeSourceSwitchOpensClaudeRecoveryInBothLayoutsEvenWithoutABaseline() {
        for compact in [false, true] {
            for canRestore in [false, true] {
                let state = DesktopToolState(installed: true, source: .bee, canRestore: canRestore,
                                             restoreDestination: canRestore ? .bee : nil)
                var requests = [ToolSource]()
                let control = DesktopSourceSwitch(tool: .claude, state: state, compact: compact) { requests.append($0) }
                XCTAssertTrue(control.canChange)
                XCTAssertEqual(control.alternateTitle, "恢复配置…")
                XCTAssertTrue(control.actionHint.contains("恢复选项"))
                let toggle = control.routeToggle
                XCTAssertEqual(toggle.identifier, "claude.source.switch")
                XCTAssertEqual(toggle.label, "Claude Code CLI 服务来源")
                XCTAssertEqual(toggle.value, "当前配置 · 蜂桥")
                toggle.requestChange()
                XCTAssertEqual(requests, [.official])
                XCTAssertTrue(toggle.isOn)
                var busy = state
                busy.busy = true
                let pending = DesktopSourceSwitch(tool: .claude, state: busy, compact: compact) { _ in XCTFail("Busy switch") }
                XCTAssertFalse(pending.canChange)
                pending.routeToggle.requestChange()
            }
        }
    }

    @MainActor
    func testCodexOfficialDefaultsSwitchWorksWithOnlyAnUnverifiedLauncher() throws {
        for compact in [false, true] {
            for installed in [true, false] {
                let state = DesktopToolState(installed: installed, source: .bee, restoreDestination: .official)
                var requests = [ToolSource]()
                let row = DesktopToolRow(tool: .codex, state: state, compact: compact, opening: false,
                                         openTool: { XCTFail("Route switching should not launch the tool") }, recheck: {},
                                         choose: { requests.append($0) }, showInstall: { _ in }, showConflict: {})
                let host = NSHostingView(rootView: row)
                host.setFrameSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
                guard let control = nativeSwitch(in: host, id: "codex.source.switch") else {
                    XCTFail("Codex route switch is missing when installed = \(installed)")
                    continue
                }
                XCTAssertTrue(control.isEnabled)
                XCTAssertEqual(control.state, .on)
                XCTAssertTrue(control.accessibilityPerformPress())
                XCTAssertEqual(requests, [.official])
                XCTAssertEqual(control.state, .on)
            }
        }
    }

    @MainActor
    func testGatewayStatusReportsVerifiedReadbackAndUnavailableReasons() async throws {
        let fixture = try ToolRouteFixture()
        let library = fixture.home.appendingPathComponent("gateway-library")
        let metadata = library.appendingPathComponent("_meta.json")
        let policy = fixture.home.appendingPathComponent("managed.plist")
        let gateway = ClaudeDesktopGatewayLibrary(libraryDirectory: library, stateDirectory: fixture.storage,
                                                  managedPreferences: [policy])
        let uninitialized = try await gateway.inspect()
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        func writeMetadata(_ content: String) throws {
            try Data(content.utf8).write(to: metadata, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metadata.path)
        }
        try writeMetadata(#"{"appliedId":"","entries":[]}"#)
        let before = try await gateway.inspect()
        let applied = try await gateway.apply(key: "sk-SyntheticGatewaySwitch", expecting: before)
        let restored = try await gateway.restore(expecting: applied)
        let managedPolicy = try PropertyListSerialization.data(fromPropertyList: ["inferenceProvider": "1p"],
                                                                format: .binary, options: 0)
        try managedPolicy.write(to: policy)
        let managed = try await gateway.inspect()
        try FileManager.default.removeItem(at: policy)
        try writeMetadata(#"{"unexpected":true}"#)
        let conflict = try await gateway.inspect()

        for compact in [false, true] {
            var gatewayActions = [String]()
            var row = DesktopToolRow(tool: .claude, state: .init(installed: true, source: .bee),
                                     claudeApp: .init(installed: true), compact: compact, opening: false,
                                     openTool: {}, recheck: {}, choose: { _ in XCTFail("Gateway action reached CLI") },
                                     showInstall: { _ in }, showConflict: { XCTFail("Gateway action reached CLI recovery") },
                                     showClaudeDesktopGateway: { gatewayActions.append("setup") },
                                     showClaudeDesktopRestore: { gatewayActions.append("restore") })
            XCTAssertNil(row.claudeDesktopSourceSwitch)
            row.claudeDesktopStatus = uninitialized
            XCTAssertEqual(row.claudeDesktopGatewayStatus, "Gateway · 可接入蜂桥")
            let firstSetup = try XCTUnwrap(row.claudeDesktopSourceSwitch)
            XCTAssertFalse(firstSetup.isOn)
            XCTAssertTrue(firstSetup.canChange)
            row.claudeDesktopStatus = managed
            XCTAssertTrue(row.claudeDesktopGatewayStatus.contains("托管设置"))
            XCTAssertNil(row.claudeDesktopSourceSwitch)
            row.claudeDesktopStatus = conflict
            XCTAssertEqual(row.claudeDesktopGatewayStatus, "Gateway · 配置冲突")
            XCTAssertNil(row.claudeDesktopSourceSwitch)

            row.claudeDesktopStatus = before
            let off = try XCTUnwrap(row.claudeDesktopSourceSwitch)
            XCTAssertEqual(off.identifier, "claude-desktop.gateway.switch")
            XCTAssertEqual(off.label, "Claude Desktop Gateway 服务来源")
            XCTAssertEqual(off.value, "可接入蜂桥")
            XCTAssertFalse(off.isOn)
            let host = NSHostingView(rootView: row)
            host.setFrameSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let offControl = try XCTUnwrap(nativeSwitch(in: host, id: off.identifier))
            XCTAssertEqual(offControl.accessibilitySubrole(), .switch)
            XCTAssertTrue(offControl.accessibilityPerformPress())
            XCTAssertEqual(offControl.state, .off)
            XCTAssertEqual(gatewayActions, ["setup"])
            XCTAssertEqual(row.claudeDesktopSourceSwitch?.isOn, false)
            row.checkingClaudeDesktopGateway = true
            let checking = try XCTUnwrap(row.claudeDesktopSourceSwitch)
            XCTAssertFalse(checking.canChange)
            checking.requestChange()
            row.checkingClaudeDesktopGateway = false

            row.claudeDesktopStatus = applied
            row.claudeDesktopGatewayError = "合成的操作反馈"
            XCTAssertEqual(row.claudeDesktopGatewayStatus, "Gateway · 本机已选蜂桥")
            let on = try XCTUnwrap(row.claudeDesktopSourceSwitch)
            XCTAssertTrue(on.isOn)
            XCTAssertEqual(on.value, "本机已选蜂桥")
            host.rootView = row
            host.layoutSubtreeIfNeeded()
            let onControl = try XCTUnwrap(nativeSwitch(in: host, id: on.identifier))
            XCTAssertEqual(onControl.state, .on)
            XCTAssertEqual(onControl.accessibilityValueDescription(), "本机已选蜂桥")
            XCTAssertTrue(onControl.accessibilityPerformPress())
            XCTAssertEqual(onControl.state, .on)
            XCTAssertEqual(gatewayActions, ["setup", "restore"])
            XCTAssertEqual(row.claudeDesktopSourceSwitch?.isOn, true)
            row.claudeDesktopOperation = .restore
            let restoring = try XCTUnwrap(row.claudeDesktopSourceSwitch)
            XCTAssertTrue(restoring.isOn)
            XCTAssertFalse(restoring.canChange)
            restoring.requestChange()

            row.claudeDesktopStatus = restored
            row.claudeDesktopOperation = nil
            XCTAssertEqual(row.claudeDesktopSourceSwitch?.isOn, false)
            host.rootView = row
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(nativeSwitch(in: host, id: off.identifier)?.state, .off)
            XCTAssertEqual(nativeSwitch(in: host, id: "claude.source.switch")?.state, .on)
            XCTAssertEqual(gatewayActions, ["setup", "restore"])
        }
    }

    @MainActor
    func testCLISwitchFollowsActualRouteReadback() async throws {
        let fixture = try ToolRouteFixture()
        let routes = fixture.service()
        let before = try await routes.inspect(.claude)
        let applied = try await routes.apply(.claude, model: "claude-fixture", key: "sk-SyntheticCLISwitch")
        let preview = try await routes.previewRestore(.claude)
        let restored = try await routes.restore(.claude, confirming: preview)
        for compact in [false, true] {
            var requests = [ToolSource]()
            for (snapshot, isOn) in [(before, false), (applied, true), (restored, false)] {
                let state = DesktopToolState(installed: true, source: snapshot.source, canRestore: snapshot.canRestore)
                let control = DesktopSourceSwitch(tool: .claude, state: state, compact: compact) { requests.append($0) }
                XCTAssertEqual(control.routeToggle.isOn, isOn)
                control.routeToggle.requestChange()
                XCTAssertEqual(control.routeToggle.isOn, isOn)
            }
            XCTAssertEqual(requests, [.bee, .official, .bee])
            for source in [ToolSource.unknown, .conflict] {
                let control = DesktopSourceSwitch(tool: .claude, state: .init(installed: true, source: source),
                                                  compact: compact) { _ in XCTFail("Unknown route triggered a switch") }
                XCTAssertFalse(control.canChange)
                control.routeToggle.requestChange()
            }
            let codex = DesktopSourceSwitch(tool: .codex, state: .init(installed: true, source: .other), compact: compact) {
                XCTAssertEqual($0, .bee)
            }
            XCTAssertFalse(codex.routeToggle.isOn)
            XCTAssertEqual(codex.routeToggle.value, "当前配置 · 其他服务")
            codex.routeToggle.requestChange()
        }
    }

    @MainActor
    func testSourceSwitchHasNativeAccessibilityAndUsesReadbackAfterActivation() throws {
        var requests = [ToolSource]()
        func row(source: ToolSource, tool: ClientTool = .claude) -> DesktopSourceSwitch {
            DesktopSourceSwitch(tool: tool, state: .init(installed: true, source: source, canRestore: true), compact: true) {
                requests.append($0)
            }
        }
        let host = NSHostingView(rootView: row(source: .official))
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let switchView = try XCTUnwrap(nativeSwitch(in: host, id: "claude.source.switch"))
        let ax: NSAccessibilityProtocol = switchView
        XCTAssertEqual(ax.accessibilitySubrole(), .switch)
        XCTAssertEqual(ax.accessibilityIdentifier(), "claude.source.switch")
        XCTAssertEqual(ax.accessibilityLabel(), "Claude Code CLI 服务来源")
        XCTAssertEqual(ax.accessibilityValueDescription(), "当前配置 · 官方")
        switchView.performClick(nil)
        XCTAssertEqual(requests, [.bee])
        XCTAssertEqual(switchView.state, .off)
        XCTAssertEqual(ax.accessibilityValue() as? Int, 0)
        XCTAssertTrue(ax.accessibilityPerformPress())
        XCTAssertEqual(requests, [.bee, .bee])

        host.rootView = row(source: .bee)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(switchView.state, .on)
        XCTAssertEqual(ax.accessibilityValueDescription(), "当前配置 · 蜂桥")
        switchView.performClick(nil)
        XCTAssertEqual(requests, [.bee, .bee, .official])
        XCTAssertEqual(switchView.state, .on)
        XCTAssertEqual(ax.accessibilityValue() as? Int, 1)

        host.rootView = row(source: .bee, tool: .codex)
        host.layoutSubtreeIfNeeded()
        let codex = try XCTUnwrap(nativeSwitch(in: host, id: "codex.source.switch"))
        XCTAssertEqual(codex.accessibilitySubrole(), .switch)
        XCTAssertTrue(codex.accessibilityPerformPress())
        XCTAssertEqual(requests, [.bee, .bee, .official, .official])
        XCTAssertEqual(codex.state, .on)
    }

    @MainActor
    private func nativeSwitch(in root: NSView, id: String) -> NSSwitch? {
        if let control = root as? NSSwitch, control.accessibilityIdentifier() == id { return control }
        return root.subviews.lazy.compactMap { self.nativeSwitch(in: $0, id: id) }.first
    }

    @MainActor
    func testClaudeRowFitsTheMenuAndLabelsDesktopAndCLIActions() {
        let verified = DesktopToolState(installed: true, source: .official)
        let missing = DesktopToolState(installed: false, canInstall: true)
        let unverified = DesktopToolState(installed: false)
        let running = DesktopToolState(installed: false, canInstall: true, busy: true)
        let unmanagedBee = DesktopToolState(installed: true, source: .bee)
        XCTAssertEqual(DesktopInstallTarget.claudeApp.name, "Claude")
        XCTAssertEqual(ClientTool.claude.configurationName, "Claude Code CLI")
        XCTAssertEqual(missing.installButtonTitle(for: .claudeApp), "安装")
        XCTAssertEqual(missing.installButtonTitle(for: .tool(.claude)), "安装 CLI")
        XCTAssertNotEqual(DesktopSheet.install(.claudeApp).id, DesktopSheet.install(.tool(.claude)).id)

        for (app, cli, title) in [(verified, missing, "桌面应用已安装"), (missing, verified, "桌面应用未安装"),
                                  (verified, verified, "桌面应用已安装"), (verified, unmanagedBee, "桌面应用已安装"),
                                  (missing, missing, "桌面应用未安装"),
                                  (unverified, verified, "桌面应用待核验"), (running, running, "正在准备桌面安装")] {
            let row = DesktopToolRow(tool: .claude, state: cli, claudeApp: app, compact: true, opening: false,
                                     openTool: {}, recheck: {}, choose: { _ in }, showInstall: { _ in }, showConflict: {}, openCLI: {})
            XCTAssertEqual(row.claudeAppStatus, title)
            XCTAssertLessThanOrEqual(NSHostingView(rootView: row).fittingSize.width, 316 - 28)

            let mainRow = DesktopToolRow(tool: .claude, state: cli, claudeApp: app, opening: false,
                                         openTool: {}, recheck: {}, choose: { _ in }, showInstall: { _ in }, showConflict: {},
                                         replaceBinding: {}, editContext: {}, openCLI: {})
            XCTAssertLessThanOrEqual(NSHostingView(rootView: mainRow).fittingSize.width, 720 - 154 - 2 * (19 + 15))
        }
    }
}
