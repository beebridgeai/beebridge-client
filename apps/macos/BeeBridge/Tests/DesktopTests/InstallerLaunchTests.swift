import Foundation
import XCTest
@testable import BeeBridgeDesktop

final class InstallerLaunchTests: XCTestCase {
    func testDefaultCodexPrefersVerifiedRunningApp() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeApp("ChatGPT.app", identifier: "com.openai.codex")
        try fixture.makeApp("Codex (Beta).app", identifier: "com.openai.codex.beta")
        try fixture.makeCLI(.codex, text: "Unused CLI fixture")
        let running = fixture.home.appendingPathComponent("Applications/Codex (Beta).app")
        let trace = InstallerTrace<URL>()
        var dependencies = fixture.dependencies
        dependencies.runningApplications = { $0 == "com.openai.codex.beta" ? [running] : [] }
        dependencies.validateCode = { url, identity, _, _, _ in
            XCTAssertEqual(identity, .codexDesktopBeta)
            trace.append(url)
        }
        dependencies.openApplication = { trace.append($0) }

        let installer = DesktopInstaller(dependencies: dependencies)
        try await installer.open(.codex, context: .init())
        let expected = try XCTUnwrap(InstallerCodexNPM.realURL(running)).path
        XCTAssertEqual(trace.values.map(\.path), [expected, expected])
    }

    func testBlockedDesktopAppOrFolderHandoffDoesNotFallBackToCLI() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeApp("Codex.app", identifier: "com.openai.codex", opensFolders: true)
        try fixture.makeApp("Codex (Beta).app", identifier: "com.openai.codex.beta", opensFolders: true)
        try fixture.makeCLI(.codex, text: "fallback fixture")
        let checked = InstallerTrace<InstallerCodeIdentity>()
        let assessed = InstallerTrace<URL>()
        var dependencies = fixture.dependencies
        dependencies.validateCode = { _, identity, _, _, _ in checked.append(identity) }
        dependencies.assessCodexExecution = { url, kind, _ in
            XCTAssertEqual(kind, .application(.codexDesktop))
            assessed.append(url)
            throw InstallerError.codexSystemAssessmentFailed
        }
        for context in [DesktopToolContext(), .init(projectDirectory: fixture.home.path)] {
            await Self.assertOpenError(.codexSystemAssessmentFailed, .codex, context: context, dependencies: dependencies)
        }
        XCTAssertEqual(checked.values, [.codexDesktop, .codexDesktop])
        XCTAssertEqual(assessed.values.map(\.lastPathComponent), ["Codex.app", "Codex.app"])
        XCTAssertTrue(InstallerOpenError.codexSystemAssessmentFailed.localizedDescription.contains("OpenAI 官方"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dependencies.staging.path))
    }

    @MainActor
    func testStoreShowsOfficialReinstallMessageWhenMacOSDeniesCodex() async throws {
        let fixture = try InstallerFixture(), account = try AccountFixture(), route = try ToolRouteFixture()
        defer { fixture.remove() }
        try fixture.makeApp("Codex.app", identifier: "com.openai.codex")
        var dependencies = fixture.dependencies
        dependencies.validateCode = { _, _, _, _, _ in }
        dependencies.assessCodexExecution = { _, _, _ in throw InstallerError.codexSystemAssessmentFailed }
        let stats = DesktopUsageService(cacheDirectory: nil, now: { Date() }) { _, _ in throw URLError(.notConnectedToInternet) }
        let store = DesktopStore(accounts: account.service, routes: route.service(),
                                 installer: DesktopInstaller(dependencies: dependencies), stats: stats,
                                 recordsURL: fixture.home.appendingPathComponent("state.json"))
        store.start()
        try await Self.waitUntil { store.tools[.codex]?.installed == true }
        store.openTool(.codex)
        try await Self.waitUntil { store.openingTools.isEmpty }
        XCTAssertEqual(store.notice, InstallerOpenError.codexSystemAssessmentFailed.localizedDescription)
    }

    func testBlockedStandaloneCLIStopsBeforeProfileReadAndBundledFallback() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        _ = try Self.makeBundledCodex(in: fixture, text: "bundled fallback fixture")
        try fixture.makeCLI(.codex, text: "standalone fixture")
        let checked = InstallerTrace<URL>()
        var dependencies = fixture.dependencies
        dependencies.validateCode = { url, identity, architecture, _, _ in
            XCTAssertEqual(identity, .codexCLI)
            XCTAssertEqual(architecture, .arm64)
            checked.append(url)
        }
        dependencies.assessCodexExecution = { url, kind, _ in
            XCTAssertEqual(checked.values, [url])
            XCTAssertTrue(url.path.hasSuffix("/.local/bin/codex"))
            XCTAssertEqual(kind, .standaloneCLI)
            throw InstallerError.codexSystemAssessmentFailed
        }
        await Self.assertCodexCLIError(.codexSystemAssessmentFailed, DesktopInstaller(dependencies: dependencies),
                                       context: .init(profile: "work"))
        XCTAssertEqual(checked.values.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dependencies.staging.path))
    }

    func testBundledCLIRejectionStopsEvenWithAnotherBundledBinary() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let (app, native) = try Self.makeBundledCodex(in: fixture, text: "nested fixture")
        let bin = fixture.home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("codex"), withDestinationURL: native)
        let assessments = InstallerTrace<InstallerValidation.CodexAssessmentTarget>()
        let verified = InstallerTrace<String>()
        var dependencies = fixture.dependencies
        dependencies.validateCode = { url, _, _, _, _ in verified.append(url.path) }
        dependencies.assessCodexExecution = { _, kind, _ in
            assessments.append(kind)
            if kind == .bundledCLI { throw InstallerError.codexSystemAssessmentFailed }
        }
        await Self.assertCodexCLIError(.codexSystemAssessmentFailed, DesktopInstaller(dependencies: dependencies))
        XCTAssertEqual(assessments.values, [.application(.codexDesktop), .bundledCLI])
        XCTAssertEqual(verified.values, [app.path, native.path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dependencies.staging.path))
    }

    func testFlatBundledCLIRequiresApprovalOfOriginalExecutableAndDesktopApp() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let (app, native) = try Self.makeBundledCodex(in: fixture, text: "flat fixture")
        let flat = app.appendingPathComponent("Contents/Resources/codex")
        try FileManager.default.moveItem(at: native, to: flat)
        let assessed = InstallerTrace<URL>()
        var dependencies = fixture.dependencies
        dependencies.validateCode = { _, _, _, _, _ in }
        dependencies.assessCodexExecution = { url, kind, _ in
            assessed.append(url)
            if kind == .standaloneCLI { throw InstallerError.codexSystemAssessmentFailed }
        }
        await Self.assertCodexCLIError(.codexSystemAssessmentFailed, DesktopInstaller(dependencies: dependencies))
        XCTAssertEqual(assessed.values.map(\.path), [app.path, flat.path])
    }

    func testCodexCustomContextUsesNativeCLIFromVerifiedDesktopBundle() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let (app, native) = try Self.makeBundledCodex(in: fixture, text: "#!/bin/sh\nprintf '%s\\n' \"$CODEX_HOME\"\n")
        let config = try Self.makeDirectory("Codex's config", in: fixture.home)
        let checked = InstallerTrace<URL>(), opened = InstallerTrace<String>()
        var dependencies = fixture.dependencies
        dependencies.validateCode = { url, identity, architecture, _, _ in
            XCTAssertEqual(url.path, (identity == .codexDesktop ? app : native).path)
            XCTAssertTrue(identity == .codexDesktop || identity == .codexCLI)
            if identity == .codexCLI { XCTAssertEqual(architecture, .arm64) }
            checked.append(url)
        }
        dependencies.handoff = { target, command in
            XCTAssertEqual(target, .terminal)
            let result = try await Self.runCodexCommand(command)
            XCTAssertEqual(result.status, 0)
            opened.append(String(decoding: result.output, as: UTF8.self))
        }

        try await DesktopInstaller(dependencies: dependencies).open(.codex, context: .init(configDirectory: config.path))
        XCTAssertEqual(checked.values.map(\.path), [app.path, native.path])
        XCTAssertEqual(opened.values, [config.path + "\n"])
    }

    func testBundledCodexProfileUsesOriginalCLIWithoutVersionMetadata() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let (app, native) = try Self.makeBundledCodex(in: fixture, text: "synthetic CLI")
        let nested = native.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let assessments = InstallerTrace<InstallerValidation.CodexAssessmentTarget>()
        var dependencies = fixture.dependencies
        dependencies.validateCode = { path, identity, _, _, _ in
            XCTAssertEqual(path.path, (identity == .codexCLI ? native : app).path)
        }
        dependencies.assessCodexExecution = { url, target, _ in
            XCTAssertEqual(url.path, (target == .bundledCLI ? nested : app).path)
            assessments.append(target)
        }
        dependencies.codexCLIVersion = { _ in XCTFail("Bundled launch requested CLI version metadata"); return nil }
        dependencies.handoff = { handoff, command in
            XCTAssertEqual(handoff, .terminal)
            XCTAssertEqual(assessments.values, [.application(.codexDesktop), .bundledCLI])
            let script = try String(contentsOf: command, encoding: .utf8)
            XCTAssertTrue(script.contains(native.path))
            XCTAssertTrue(script.contains("'--profile=test'"))
        }
        try await DesktopInstaller(dependencies: dependencies).openCLI(.codex, context: .init(profile: "test"))
    }

    func testExplicitCodexCLIUsesStandaloneWithRunningAppAndBundledCLI() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let (app, _) = try Self.makeBundledCodex(in: fixture, text: "#!/bin/sh\nexit 99\n")
        try fixture.makeCLI(.codex, text: "#!/bin/sh\nprintf 'standalone\\n'\n")
        let opened = InstallerTrace<String>()
        var dependencies = fixture.dependencies
        dependencies.runningApplications = { $0 == "com.openai.codex" ? [app] : [] }
        dependencies.validateCode = { url, identity, _, _, _ in
            XCTAssertEqual(url.lastPathComponent, identity == .codexDesktop ? "ChatGPT.app" : "codex")
            if identity == .codexCLI { XCTAssertTrue(url.path.hasSuffix("/.local/bin/codex")) }
        }
        dependencies.openApplication = { opened.append($0.lastPathComponent) }
        dependencies.handoff = { target, command in
            XCTAssertEqual(target, .terminal)
            let result = try await Self.runCodexCommand(command)
            XCTAssertEqual(result.status, 0)
            opened.append(String(decoding: result.output, as: UTF8.self))
        }
        let installer = DesktopInstaller(dependencies: dependencies)
        let status = await installer.detectCodex()
        XCTAssertTrue(status.primary.installed)
        XCTAssertTrue(status.cli.installed)
        try await installer.open(.codex, context: .init())
        try await installer.openCLI(.codex, context: .init())
        XCTAssertEqual(opened.values, ["ChatGPT.app", "standalone\n"])
    }

    func testExplicitCodexCLIReportsMissingWithDesktopOnly() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeApp("ChatGPT.app", identifier: "com.openai.codex")
        var dependencies = fixture.dependencies
        dependencies.validateCode = { _, identity, _, _, _ in XCTAssertEqual(identity, .codexDesktop) }
        let installer = DesktopInstaller(dependencies: dependencies)
        let status = await installer.detectCodex()
        XCTAssertTrue(status.primary.installed)
        XCTAssertEqual(status.cli.state, .missing)
        await Self.assertCodexCLIError(.missingCodexCLI, installer)
    }

    func testExplicitCodexCLIRejectsClassicChatGPTAndUnverifiedBundledCode() async throws {
        enum Rejected: CaseIterable { case bundleID, desktopSignature, cliSignature, symlink }
        for rejected in Rejected.allCases {
            let fixture = try InstallerFixture()
            defer { fixture.remove() }
            let identifier = rejected == .bundleID ? "com.openai.chat" : "com.openai.codex"
            let (app, native) = try Self.makeBundledCodex(in: fixture, identifier: identifier, text: "#!/bin/sh\nexit 99\n")
            if rejected == .symlink {
                let outside = fixture.home.appendingPathComponent("codex")
                try FileManager.default.moveItem(at: native, to: outside)
                try FileManager.default.createSymbolicLink(at: native, withDestinationURL: outside)
            }
            let checked = InstallerTrace<URL>()
            var dependencies = fixture.dependencies
            dependencies.validateCode = { url, identity, _, _, _ in
                if url.path.hasSuffix("/codex-cli/bin/codex") { throw InstallerError.wrongArchitecture }
                checked.append(url)
                if (identity == .codexDesktop && rejected == .desktopSignature) ||
                    (identity == .codexCLI && rejected == .cliSignature) { throw InstallerError.invalidSignature }
            }
            await Self.assertCodexCLIError(rejected == .bundleID ? .missingCodexCLI : .unverifiedCodexCLI,
                                           DesktopInstaller(dependencies: dependencies))
            let expected: [URL] = switch rejected {
            case .bundleID: []
            case .desktopSignature, .symlink: [app]
            case .cliSignature: [app, native]
            }
            XCTAssertEqual(checked.values.map(\.path), expected.map(\.path))
        }
    }

    @MainActor
    func testStoreCLIUsesSavedContextAndBlocksDuplicateLaunchAndSourceChanges() async throws {
        let fixture = try InstallerFixture(), account = try AccountFixture(), route = try ToolRouteFixture()
        defer { fixture.remove() }
        let config = try Self.makeDirectory("Codex's config", in: route.home)
        let project = try Self.makeDirectory("project with spaces", in: route.home)
        let context = DesktopToolContext(configDirectory: config.path, projectDirectory: project.path, profile: "team's test")
        let recordsURL = route.home.appendingPathComponent("store/state.json")
        var records = LocalRecords()
        records.setContext(context, for: .codex)
        try records.save(to: recordsURL)
        try fixture.makeApp("ChatGPT.app", identifier: "com.openai.codex")
        try fixture.makeCLI(.codex, text: #"""
        #!/bin/sh
        [ "$#" = 1 ] && [ -z "${CODEX_PROFILE+x}" ] || exit 42
        printf '%s\n%s\n%s\n' "$PWD" "$CODEX_HOME" "$1"
        """#)
        let (resume, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let opened = InstallerTrace<String>()
        var dependencies = fixture.dependencies
        dependencies.validateCode = { _, _, _, _, _ in }
        dependencies.handoff = { target, command in
            XCTAssertEqual(target, .terminal)
            let result = try await Self.runCodexCommand(command, environment: ["CODEX_PROFILE": "other"])
            XCTAssertEqual(result.status, 0)
            opened.append(String(decoding: result.output, as: UTF8.self))
            var iterator = resume.makeAsyncIterator()
            _ = await iterator.next()
        }
        let stats = DesktopUsageService(cacheDirectory: nil, now: { Date() }) { _, _ in throw URLError(.notConnectedToInternet) }
        let store = DesktopStore(accounts: account.service, routes: route.service(), installer: DesktopInstaller(dependencies: dependencies),
                                 stats: stats, recordsURL: recordsURL)
        XCTAssertNil(store.codexCLI)
        store.start()
        try await Self.waitUntil { store.codexCLI?.installed == true && store.tools[.codex]?.installed == true }
        store.openCLI(.codex)
        store.openCLI(.codex)
        store.openTool(.codex)
        store.selectSource(.bee, for: .codex)
        XCTAssertEqual(store.openingCLIs, [.codex])
        XCTAssertTrue(store.openingTools.isEmpty)
        XCTAssertNil(store.sheet)
        try await Self.waitUntil { !opened.values.isEmpty }
        let rejected = await store.setContext(.codex, configDirectory: "", projectDirectory: "", profile: "")
        XCTAssertEqual(rejected, "请等待当前工具操作完成。")
        XCTAssertEqual(store.contexts[.codex], context)
        release.finish()
        try await Self.waitUntil { store.openingCLIs.isEmpty }
        XCTAssertEqual(opened.values, ["\(project.path)\n\(config.path)\n--profile=\(context.profile)\n"])
        XCTAssertEqual(try LocalRecords.load(from: recordsURL).contexts[.codex], context)
    }

    func testCodexProjectUsesVerifiedAppDeclaringFolderSupport() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeApp("Codex.app", identifier: "com.openai.codex")
        try fixture.makeApp("ChatGPT.app", identifier: "com.openai.codex", opensFolders: true)
        try fixture.makeCLI(.codex, text: "Unused CLI fixture")
        let project = try Self.makeDirectory("project with a quote ' and spaces", in: fixture.home)
        let app = try XCTUnwrap(InstallerCodexNPM.realURL(fixture.home.appendingPathComponent("Applications/ChatGPT.app")))
        let opened = InstallerTrace<URL>()
        var dependencies = fixture.dependencies
        dependencies.validateCode = { url, identity, _, _, _ in
            XCTAssertEqual(identity, .codexDesktop)
            XCTAssertEqual(url.path, app.path)
        }
        dependencies.openApplicationFolder = { appURL, folderURL in
            XCTAssertEqual(appURL.path, app.path)
            opened.append(folderURL)
        }
        try await DesktopInstaller(dependencies: dependencies).open(.codex, context: .init(projectDirectory: project.path))
        XCTAssertEqual(opened.values.map(\.path), [project.path])
    }

    func testCodexProjectFallsBackToCLIWhenAppDoesNotAcceptFolders() async throws {
        for declaresSupport in [false, true] {
            let fixture = try InstallerFixture()
            defer { fixture.remove() }
            try fixture.makeApp("Codex.app", identifier: "com.openai.codex", opensFolders: declaresSupport)
            try fixture.makeCLI(.codex, text: "#!/bin/sh\nprintf '%s\\n' \"$PWD\"\n")
            let project = try Self.makeDirectory("test project", in: fixture.home)
            let checked = InstallerTrace<InstallerCodeIdentity>()
            let opened = InstallerTrace<String>()
            var dependencies = fixture.dependencies
            dependencies.validateCode = { _, identity, _, _, _ in checked.append(identity) }
            if declaresSupport {
                dependencies.openApplicationFolder = { _, _ in throw NSError(domain: NSOSStatusErrorDomain, code: -10820) }
            }
            dependencies.handoff = { target, command in
                XCTAssertEqual(target, .terminal)
                let result = try await Self.runCodexCommand(command)
                XCTAssertEqual(result.status, 0)
                opened.append(String(decoding: result.output, as: UTF8.self))
            }
            try await DesktopInstaller(dependencies: dependencies).open(.codex, context: .init(projectDirectory: project.path))
            XCTAssertEqual(checked.values, declaresSupport ? [.codexDesktop, .codexCLI] : [.codexCLI])
            XCTAssertEqual(opened.values, [project.path + "\n"])
        }
    }

    func testCodexDefaultCLIPreservesTerminalEnvironmentAndUsesDefaultConfiguration() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeCLI(.codex, text: #"""
        #!/bin/sh
        [ "$#" = 0 ] && [ -z "${CODEX_HOME+x}${CODEX_PROFILE+x}${BEEBRIDGE_PAT+x}" ] || exit 42
        [ "$HTTPS_PROXY" = "http://proxy.invalid:8080" ] && [ "$SSL_CERT_FILE" = "/terminal/certs" ] || exit 43
        [ "$LANG" = "en_US.UTF-8" ] && [ "$PATH" = "/terminal/dev/bin:/usr/bin:/bin" ] || exit 44
        [ "$OPENAI_API_KEY" = "synthetic-terminal-login" ] || exit 45
        printf '%s\n%s\n' "$HOME" "$PWD"
        """#)
        var dependencies = fixture.dependencies
        dependencies.validateCode = { _, identity, _, _, _ in XCTAssertEqual(identity, .codexCLI) }
        dependencies.environment = ["BEEBRIDGE_PAT": "synthetic-app-pat", "OPENAI_API_KEY": "synthetic-app-key"]
        let opened = InstallerTrace<URL>()
        dependencies.handoff = { target, command in
            XCTAssertEqual(target, .terminal)
            let commandAttributes = try FileManager.default.attributesOfItem(atPath: command.path)
            let directoryAttributes = try FileManager.default.attributesOfItem(atPath: command.deletingLastPathComponent().path)
            XCTAssertEqual((commandAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
            XCTAssertEqual((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
            let script = try String(contentsOf: command, encoding: .utf8)
            XCTAssertFalse(script.contains("synthetic-app"))
            let home = try XCTUnwrap(InstallerCodexNPM.realURL(fixture.home)).path
            let result = try await Self.runCodexCommand(command, environment: [
                "HOME": home, "CODEX_HOME": "/wrong-config", "CODEX_PROFILE": "wrong-profile",
                "OPENAI_API_KEY": "synthetic-terminal-login", "PATH": "/terminal/dev/bin:/usr/bin:/bin",
                "HTTPS_PROXY": "http://proxy.invalid:8080", "SSL_CERT_FILE": "/terminal/certs", "LANG": "en_US.UTF-8"
            ])
            XCTAssertEqual(result.status, 0)
            XCTAssertEqual(String(decoding: result.output, as: UTF8.self), "\(home)\n\(home)\n")
            XCTAssertFalse(FileManager.default.fileExists(atPath: command.path))
            opened.append(command)
        }

        try await DesktopInstaller(dependencies: dependencies).open(.codex, context: .init())
        XCTAssertEqual(opened.values.count, 1)
    }

    func testExplicitClaudeCLIActionOpensInSelectedDirectoryWithQuotesAndConfig() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeApp("Claude.app", identifier: "com.anthropic.claudefordesktop")
        let project = try Self.makeDirectory("project Bob's \"notes\" $draft", in: fixture.home)
        let config = try Self.makeDirectory("Claude's config", in: fixture.home)
        let marker = "synthetic-config-token"
        let settings = config.appendingPathComponent("settings.json")
        try Data(marker.utf8).write(to: settings)
        try fixture.makeCLI(.claude, text: #"""
        #!/bin/sh
        [ "$#" = 0 ] && [ -z "${BEEBRIDGE_PAT+x}${ANTHROPIC_API_KEY+x}" ] || exit 42
        [ "$HTTPS_PROXY" = "http://proxy.invalid:8080" ] && [ "$ANTHROPIC_AUTH_TOKEN" = "terminal-auth" ] || exit 43
        printf '%s\n%s\n' "$PWD" "$CLAUDE_CONFIG_DIR"
        """#)
        let native = try XCTUnwrap(InstallerCodexNPM.realURL(fixture.home.appendingPathComponent(".local/bin/claude")))
        var dependencies = fixture.dependencies
        dependencies.environment = ["CLAUDE_CONFIG_DIR": "/ignored-inherited-config",
                                    "ANTHROPIC_API_KEY": "synthetic-app-key", "BEEBRIDGE_PAT": "synthetic-app-pat"]
        let trace = InstallerTrace<String>()
        dependencies.validateCode = { url, identity, _, _, _ in
            XCTAssertEqual(identity, .claudeCLI)
            XCTAssertEqual(url.path, native.path)
            trace.append("verify")
        }
        dependencies.run = { process in
            XCTAssertEqual(process.executable.path, native.path)
            XCTAssertEqual(process.arguments, ["--version"])
            XCTAssertNil(process.environment["ANTHROPIC_API_KEY"])
            XCTAssertNil(process.environment["BEEBRIDGE_PAT"])
            trace.append("version")
            return .init(status: 0, output: Data("2.1.337 (Claude Code)\n".utf8))
        }
        dependencies.handoff = { target, command in
            XCTAssertEqual(target, .terminal)
            let script = try String(contentsOf: command, encoding: .utf8)
            XCTAssertFalse(script.contains(marker))
            XCTAssertFalse(script.contains("synthetic-app"))
            let result = try await Self.runCommand(command, environment: [
                "HTTPS_PROXY": "http://proxy.invalid:8080", "ANTHROPIC_AUTH_TOKEN": "terminal-auth",
                "CLAUDE_CONFIG_DIR": "/wrong-config", "CDPATH": "/wrong-project"
            ])
            XCTAssertEqual(result.status, 0)
            XCTAssertEqual(String(decoding: result.output, as: UTF8.self), "\(project.path)\n\(config.path)\n")
            trace.append("terminal")
        }

        try await DesktopInstaller(dependencies: dependencies).openCLI(.claude, context: .init(
            configDirectory: config.path, projectDirectory: project.path
        ))
        XCTAssertEqual(trace.values, ["verify", "version", "terminal"])
        XCTAssertEqual(try String(contentsOf: settings, encoding: .utf8), marker)
    }

    @MainActor
    func testClaudeContextSavesOnlyAnExplicitDirectoryAndRestoresAutomaticLaunch() async throws {
        let fixture = try InstallerFixture(), account = try AccountFixture()
        defer { fixture.remove() }
        let home = try XCTUnwrap(InstallerCodexNPM.realURL(fixture.home))
        let inherited = try Self.makeDirectory("inherited config", in: home)
        let selected = try Self.makeDirectory("selected config", in: home)
        let project = try Self.makeDirectory("project", in: home)
        try fixture.makeCLI(.claude, text: #"""
        #!/bin/sh
        printf '%s\n%s\n' "$PWD" "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
        """#)

        let opened = InstallerTrace<String>()
        var dependencies = fixture.dependencies
        dependencies.validateCode = { _, identity, _, _, _ in XCTAssertEqual(identity, .claudeCLI) }
        dependencies.run = { process in
            XCTAssertEqual(process.arguments, ["--version"])
            return .init(status: 0, output: Data("2.1.337 (Claude Code)\n".utf8))
        }
        dependencies.handoff = { target, command in
            XCTAssertEqual(target, .terminal)
            let result = try await Self.runCommand(command, environment: [
                "HOME": home.path, "CLAUDE_CONFIG_DIR": "/synthetic-terminal-config"
            ])
            XCTAssertEqual(result.status, 0)
            opened.append(String(decoding: result.output, as: UTF8.self))
        }
        let stats = DesktopUsageService(cacheDirectory: nil, now: { Date() }) { _, _ in throw URLError(.notConnectedToInternet) }
        for environment in [[:], ["CLAUDE_CONFIG_DIR": inherited.path]] {
            dependencies.environment = environment
            let automatic = environment.isEmpty ? home.appendingPathComponent(".claude", isDirectory: true) : inherited
            let storage = home.appendingPathComponent(UUID().uuidString)
            let routes = DesktopRouteService(home: home.path, storage: storage.path, environment: environment,
                                             secrets: .init(read: { _, _ in XCTFail("Unexpected secret read"); return nil },
                                                            add: { _, _, _, _ in XCTFail("Unexpected secret write") },
                                                            remove: { _, _ in XCTFail("Unexpected secret removal") }),
                                             helper: { throw InstallerError.preparationFailed })
            let recordsURL = storage.appendingPathComponent("state.json")
            let installer = DesktopInstaller(dependencies: dependencies)
            let store = DesktopStore(accounts: account.service, routes: routes, installer: installer,
                                     stats: stats, recordsURL: recordsURL)
            let choices: [(DesktopToolContext, URL)] = [
                (.init(), automatic),
                (.init(configDirectory: selected.path), selected),
                (.init(projectDirectory: project.path), automatic)
            ]
            for (context, expected) in choices {
                let editor = DesktopToolContextEditor(tool: .claude, context: context, home: home.path,
                                                      environment: environment, save: { _ in nil }, close: {})
                let draft = editor.contextToSave
                let error = await store.setContext(.claude, configDirectory: draft.configDirectory,
                                                   projectDirectory: draft.projectDirectory, profile: draft.profile)
                XCTAssertNil(error)
                let persisted = try LocalRecords.load(from: recordsURL).contexts[.claude]
                XCTAssertEqual(persisted, context.isCustomized ? context : nil)
                XCTAssertEqual(store.tools[.claude]?.path, expected.appendingPathComponent("settings.json").path)
                try await installer.openCLI(.claude, context: persisted ?? .init())
                let cwd = context.projectDirectory.isEmpty ? home.path : project.path
                XCTAssertEqual(opened.values.last, "\(cwd)\n\(expected.path)\n")
            }
        }
        XCTAssertEqual(opened.values.count, 6)
    }

    func testClaudeDesktopOnlyDetectsAndOpensClaudeApp() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeApp("Claude.app", identifier: "com.anthropic.claudefordesktop")
        let expected = try XCTUnwrap(InstallerCodexNPM.realURL(fixture.home.appendingPathComponent("Applications/Claude.app")))
        let opened = InstallerTrace<URL>()
        var dependencies = fixture.dependencies
        dependencies.validateCode = { url, identity, architecture, requireNotarization, _ in
            XCTAssertEqual(url, expected)
            XCTAssertEqual(identity, .claudeDesktop)
            XCTAssertNil(architecture)
            XCTAssertFalse(requireNotarization)
        }
        dependencies.openApplication = { opened.append($0) }
        let installer = DesktopInstaller(dependencies: dependencies)

        let desktop = await installer.detectClaudeApp()
        let cli = await installer.detect(.claude)
        XCTAssertEqual(desktop.state, .verified)
        XCTAssertEqual(cli.state, .missing)
        try await installer.open(.claude, context: .init())
        XCTAssertEqual(opened.values, [expected])
    }

    func testClaudeCLIOnlyRemainsDetectableAndCannotOpenAsDesktop() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeCLI(.claude, text: "verified CLI fixture")
        let checked = InstallerTrace<InstallerCodeIdentity>()
        var dependencies = fixture.dependencies
        dependencies.validateCode = { _, identity, _, _, _ in checked.append(identity) }
        dependencies.run = { request in
            XCTAssertEqual(request.executable.lastPathComponent, "claude")
            XCTAssertEqual(request.arguments, ["--version"])
            return .init(status: 0, output: Data("2.1.337 (Claude Code)\n".utf8))
        }
        let installer = DesktopInstaller(dependencies: dependencies)

        let desktop = await installer.detectClaudeApp()
        let cli = await installer.detect(.claude)
        XCTAssertEqual(desktop.state, .missing)
        XCTAssertEqual(cli, InstallStatus(state: .verified, detail: "Claude Code 2.1.337"))
        await Self.assertOpenError(.missing(.claude), .claude, dependencies: dependencies)
        XCTAssertEqual(checked.values, [.claudeCLI])
    }

    func testClaudeWithBothInstallsPrefersVerifiedRunningAppWithCustomCLIContext() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeApp("Claude.app", identifier: "com.anthropic.claudefordesktop", opensFolders: true)
        try fixture.makeApp("Running Claude.app", identifier: "com.anthropic.claudefordesktop", opensFolders: true)
        try fixture.makeCLI(.claude, text: "unused CLI fixture")
        let running = fixture.home.appendingPathComponent("Applications/Running Claude.app")
        let expected = try XCTUnwrap(InstallerCodexNPM.realURL(running))
        let trace = InstallerTrace<URL>()
        var dependencies = fixture.dependencies
        dependencies.environment = ["CLAUDE_CONFIG_DIR": "/missing-inherited-config"]
        dependencies.runningApplications = { identifier in
            XCTAssertEqual(identifier, "com.anthropic.claudefordesktop")
            return [running]
        }
        dependencies.validateCode = { url, identity, _, _, _ in
            XCTAssertEqual(identity, .claudeDesktop)
            trace.append(url)
        }
        dependencies.openApplication = { trace.append($0) }
        let context = DesktopToolContext(configDirectory: fixture.home.appendingPathComponent("missing config").path,
                                         projectDirectory: fixture.home.path, profile: "custom profile")

        try await DesktopInstaller(dependencies: dependencies).open(.claude, context: context)
        XCTAssertEqual(trace.values, [expected, expected])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dependencies.staging.path))
    }

    func testClaudeDiscoveryRequiresAnApprovedLocationAndTheDesktopBundleID() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let approved = fixture.home.appendingPathComponent("Approved Apps", isDirectory: true)
        let external = fixture.home.appendingPathComponent("Approved Apps Copy", isDirectory: true)
        try fixture.makeApp("Claude.app", identifier: "com.anthropic.claude-code")
        try fixture.makeApp("Claude.app", identifier: "com.anthropic.claudefordesktop", in: external)
        try fixture.makeApp("Renamed Claude.app", identifier: "com.anthropic.claudefordesktop", in: approved)
        let outside = external.appendingPathComponent("Claude.app")
        let registered = approved.appendingPathComponent("Renamed Claude.app")
        let link = fixture.home.appendingPathComponent("Applications/Symlinked Claude.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        var dependencies = fixture.dependencies
        dependencies.applicationDirectories = [approved]
        dependencies.runningApplications = { _ in [outside] }
        dependencies.registeredApplications = { _ in [link] }
        let ignored = await DesktopInstaller(dependencies: dependencies).detectClaudeApp()
        XCTAssertEqual(ignored.state, .missing)

        let expected = try XCTUnwrap(InstallerCodexNPM.realURL(registered))
        dependencies.registeredApplications = { identifier in
            XCTAssertEqual(identifier, "com.anthropic.claudefordesktop")
            return [link, registered]
        }
        dependencies.validateCode = { url, identity, _, _, _ in
            XCTAssertEqual(url, expected)
            XCTAssertEqual(identity, .claudeDesktop)
        }
        let found = await DesktopInstaller(dependencies: dependencies).detectClaudeApp()
        XCTAssertEqual(found.state, .verified)
    }

    func testClaudeWithUnverifiedAppNeverFallsBackToCLI() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeApp("Claude.app", identifier: "com.anthropic.claudefordesktop")
        try fixture.makeCLI(.claude, text: "unused CLI fixture")
        var dependencies = fixture.dependencies
        dependencies.validateCode = { _, identity, _, _, _ in
            XCTAssertEqual(identity, .claudeDesktop)
            throw InstallerError.invalidSignature
        }
        let status = await DesktopInstaller(dependencies: dependencies).detectClaudeApp()
        XCTAssertEqual(status.state, .unverified)
        await Self.assertOpenError(.unverified(.claude), .claude, dependencies: dependencies)
    }

    func testClaudeLaunchFailureAndSystemCancellationNeverFallBackToCLI() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeApp("Claude.app", identifier: "com.anthropic.claudefordesktop", opensFolders: true)
        try fixture.makeCLI(.claude, text: "unused CLI fixture")
        var dependencies = fixture.dependencies
        dependencies.validateCode = { _, identity, _, _, _ in XCTAssertEqual(identity, .claudeDesktop) }
        let opened = InstallerTrace<URL>()
        dependencies.openApplication = { url in
            opened.append(url)
            throw NSError(domain: NSOSStatusErrorDomain, code: -10820,
                          userInfo: [NSLocalizedDescriptionKey: "private-path synthetic-key"])
        }
        await Self.assertOpenError(.claudeApplicationFailed, .claude,
                                   context: .init(projectDirectory: fixture.home.path), dependencies: dependencies)
        XCTAssertEqual(opened.values.map(\.lastPathComponent), ["Claude.app"])

        dependencies.openApplication = { _ in throw CocoaError(.userCancelled) }
        do {
            try await DesktopInstaller(dependencies: dependencies).open(.claude, context: .init())
            XCTFail("System cancellation was not propagated")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: dependencies.staging.path))
    }

    func testCustomCodexPassesValidatedProfileToApprovedOriginalCLI() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeApp("Codex.app", identifier: "com.openai.codex", opensFolders: true)
        try fixture.makeCLI(.codex, text: #"""
        #!/bin/sh
        [ "$#" = 1 ] && [ -z "${CODEX_PROFILE+x}" ] || exit 42
        printf '%s\n%s\n%s\n' "$PWD" "$CODEX_HOME" "$1"
        """#)
        let native = try XCTUnwrap(InstallerCodexNPM.realURL(fixture.home.appendingPathComponent(".local/bin/codex")))
        let project = try Self.makeDirectory("project with spaces", in: fixture.home)
        let config = try Self.makeDirectory("Codex's config", in: fixture.home)
        let profile = "team 'night' $draft"
        let assessments = InstallerTrace<URL>()
        var dependencies = fixture.dependencies
        dependencies.environment = ["CODEX_HOME": config.path, "CODEX_PROFILE": "ignored-profile"]
        let checked = InstallerTrace<URL>()
        dependencies.validateCode = { url, identity, _, _, _ in
            XCTAssertEqual(identity, .codexCLI)
            XCTAssertEqual(try Data(contentsOf: url), try Data(contentsOf: native))
            checked.append(url)
        }
        dependencies.assessCodexExecution = { url, kind, _ in
            XCTAssertEqual(checked.values, [url])
            XCTAssertEqual(url, native)
            XCTAssertEqual(kind, .standaloneCLI)
            assessments.append(url)
        }
        dependencies.codexCLIVersion = { _ in XCTFail("Standalone launch requested CLI version metadata"); return nil }
        dependencies.handoff = { target, command in
            XCTAssertEqual(target, .terminal)
            XCTAssertEqual(assessments.values, [native])
            let result = try await Self.runCodexCommand(command, environment: ["CODEX_PROFILE": "ignored-terminal-profile"])
            XCTAssertEqual(result.status, 0)
            XCTAssertEqual(String(decoding: result.output, as: UTF8.self), "\(project.path)\n\(config.path)\n--profile=\(profile)\n")
        }
        let context = DesktopToolContext(projectDirectory: project.path, profile: profile)
        try await DesktopInstaller(dependencies: dependencies).open(.codex, context: context)
        XCTAssertEqual(assessments.values, [native])
    }

    func testCustomCodexWithoutCLIRequiresCompatibleLauncher() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeApp("Codex.app", identifier: "com.openai.codex")
        var dependencies = fixture.dependencies
        dependencies.validateCode = { _, identity, _, _, _ in XCTAssertEqual(identity, .codexDesktop) }
        await Self.assertOpenError(.codexContextRequiresCLI, .codex, context: .init(projectDirectory: fixture.home.path), dependencies: dependencies)
        await Self.assertOpenError(.invalidProjectDirectory, .codex, context: .init(projectDirectory: "/does-not-exist"), dependencies: dependencies)
    }

    func testCodexChangedDuringAssessmentCannotReachNamedProfileHandoff() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeCLI(.codex, text: "verified fixture")
        let native = try XCTUnwrap(InstallerCodexNPM.realURL(fixture.home.appendingPathComponent(".local/bin/codex")))
        var dependencies = fixture.dependencies
        dependencies.validateCode = { _, _, _, _, _ in }
        dependencies.assessCodexExecution = { url, kind, _ in
            XCTAssertEqual(url, native)
            XCTAssertEqual(kind, .standaloneCLI)
            try fixture.makeCLI(.codex, text: "replaced executable")
        }
        await Self.assertCodexCLIError(.unverified(.codex), DesktopInstaller(dependencies: dependencies),
                                       context: .init(profile: "test"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dependencies.staging.path))
    }

    func testOpenRechecksMissingOrUntrustedExecutableAndNeverHandsOff() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeCLI(.codex, text: "verified fixture")
        let binary = fixture.home.appendingPathComponent(".local/bin/codex")
        var dependencies = fixture.dependencies
        dependencies.validateCode = { executable, _, _, _, _ in
            guard try String(contentsOf: executable, encoding: .utf8) == "verified fixture" else {
                throw InstallerError.invalidSignature
            }
        }
        let installer = DesktopInstaller(dependencies: dependencies)
        let before = await installer.detect(.codex)
        XCTAssertTrue(before.installed)

        try fixture.makeCLI(.codex, text: "different fixture")
        do {
            try await installer.open(.codex, context: .init())
            XCTFail("Changed CLI was accepted")
        } catch let error as InstallerOpenError { XCTAssertEqual(error, .unverified(.codex)) }

        try FileManager.default.removeItem(at: binary)
        do {
            try await installer.open(.codex, context: .init())
            XCTFail("Missing CLI was accepted")
        } catch let error as InstallerOpenError { XCTAssertEqual(error, .missing(.codex)) }
    }

    func testTerminalCommandStopsIfPolicyNowDeniesTheCLI() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeCLI(.codex, text: "#!/bin/sh\nprintf 'candidate must never run\\n'\n")
        var dependencies = fixture.dependencies
        dependencies.validateCode = { _, _, _, _, _ in }
        dependencies.handoff = { _, command in
            let result = try await Self.runCodexCommand(command, approved: false)
            XCTAssertEqual(result.status, 1)
            XCTAssertTrue(result.output.isEmpty)
        }
        try await DesktopInstaller(dependencies: dependencies).openCLI(.codex, context: .init())
    }

    func testTerminalCommandRefusesExecutableReplacedAfterHandoff() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeCLI(.codex, text: "#!/bin/sh\nprintf 'initial\n'\n")
        var dependencies = fixture.dependencies
        dependencies.validateCode = { _, _, _, _, _ in }
        dependencies.handoff = { _, command in
            try fixture.makeCLI(.codex, text: "#!/bin/sh\nprintf 'replacement\n'\n")
            let result = try await Self.runCodexCommand(command)
            XCTAssertEqual(result.status, 1)
            XCTAssertTrue(result.output.isEmpty)
        }
        try await DesktopInstaller(dependencies: dependencies).open(.codex, context: .init())
    }

    func testAppAndTerminalHandoffErrorsUseStableMessagesAndCleanUp() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeApp("Codex.app", identifier: "com.openai.codex")
        try fixture.makeCLI(.codex, text: "verified fixture")
        let nativeError = NSError(domain: NSOSStatusErrorDomain, code: -10810, userInfo: [NSLocalizedDescriptionKey: "private-path synthetic-key"])
        var dependencies = fixture.dependencies
        dependencies.validateCode = { _, _, _, _, _ in }
        dependencies.openApplication = { _ in throw nativeError }
        await Self.assertOpenError(.applicationFailed, .codex, dependencies: dependencies)

        dependencies.handoff = { _, _ in throw nativeError }
        await Self.assertOpenError(.terminalFailed(.codex), .codex,
                                   context: .init(projectDirectory: fixture.home.path), dependencies: dependencies)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dependencies.staging.path).isEmpty)
    }

    func testOpenCancellationBeforeHandoffAndSystemHandoffCancellation() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeCLI(.codex, text: "verified fixture")
        let checking = expectation(description: "signature verification started")
        var dependencies = fixture.dependencies
        dependencies.validateCode = { _, _, _, _, _ in
            checking.fulfill()
            try await Task.sleep(for: .seconds(30))
        }
        let installer = DesktopInstaller(dependencies: dependencies)
        let operation = Task { try await installer.open(.codex, context: .init()) }
        defer { operation.cancel() }
        await fulfillment(of: [checking], timeout: 3)
        operation.cancel()
        do {
            try await operation.value
            XCTFail("Opening was not cancelled")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: dependencies.staging.path))

        dependencies.validateCode = { _, _, _, _, _ in }
        dependencies.handoff = { _, _ in throw CocoaError(.userCancelled) }
        do {
            try await DesktopInstaller(dependencies: dependencies).open(.codex, context: .init())
            XCTFail("System cancellation was not propagated")
        } catch is CancellationError {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dependencies.staging.path).isEmpty)
    }

    private static func assertOpenError(_ expected: InstallerOpenError, _ tool: ClientTool,
                                        context: DesktopToolContext = .init(), dependencies: InstallerDependencies,
                                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await DesktopInstaller(dependencies: dependencies).open(tool, context: context)
            XCTFail("Expected an open error", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? InstallerOpenError, expected, file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains("synthetic-key"), file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains("private-path"), file: file, line: line)
        }
    }

    @MainActor
    private static func waitUntil(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard predicate() else {
            XCTFail("The expected launch state was not reached", file: file, line: line)
            throw URLError(.timedOut)
        }
    }

    private static func assertCodexCLIError(_ expected: InstallerOpenError, _ installer: DesktopInstaller,
                                            context: DesktopToolContext = .init(),
                                            file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await installer.openCLI(.codex, context: context)
            XCTFail("Expected a Codex CLI open error", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? InstallerOpenError, expected, file: file, line: line)
        }
    }

    private static func makeBundledCodex(in fixture: InstallerFixture, identifier: String = "com.openai.codex",
                                         text: String) throws -> (app: URL, native: URL) {
        try fixture.makeApp("ChatGPT.app", identifier: identifier)
        let app = try XCTUnwrap(InstallerCodexNPM.realURL(fixture.home.appendingPathComponent("Applications/ChatGPT.app")))
        let resource = app.appendingPathComponent("Contents/Resources/codex-cli")
        try fixture.makeApp("CodexCLI.app", identifier: "com.openai.codex.cli", in: resource, executable: "codex")
        for (path, contents) in [("bin/codex", "#!/bin/sh\nexit 99\n"), ("CodexCLI.app/Contents/MacOS/codex", text)] {
            let executable = resource.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }
        return (app, resource.appendingPathComponent("CodexCLI.app/Contents/MacOS/codex"))
    }

    private static func makeDirectory(_ name: String, in parent: URL) throws -> URL {
        let directory = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return try XCTUnwrap(InstallerCodexNPM.realURL(directory))
    }

    private static func runCodexCommand(_ command: URL, environment: [String: String] = [:],
                                        approved: Bool = true) async throws -> InstallerProcess.Result {
        var script = try String(contentsOf: command, encoding: .utf8)
        let queries = script.split(separator: "\n").filter { $0.contains("report=$(") }
        guard !queries.isEmpty else {
            XCTFail("The Codex command is missing the execution assessment")
            throw InstallerError.preparationFailed
        }
        let report = try PropertyListSerialization.data(fromPropertyList: [
            "assessment:verdict": approved,
            "assessment:authority": ["assessment:authority:source": "Notarized Developer ID"]
        ], format: .xml, options: 0)
        let xml = String(decoding: report, as: UTF8.self).replacingOccurrences(of: "'", with: "'\\''")
        // Keep the production plist and checksum checks. Substitute only the system query in this fixture.
        for query in queries {
            XCTAssertTrue(query.contains("/usr/sbin/spctl '--assess' '--type' 'execute' '--ignore-cache' '--no-cache' '--raw' '--'"))
            script = script.replacingOccurrences(of: String(query), with: "if ! report=$(/usr/bin/printf '%s' '\(xml)') ||")
        }
        guard !script.contains("/usr/sbin/spctl") else { throw InstallerError.preparationFailed }
        try Data(script.utf8).write(to: command)
        return try await runCommand(command, environment: environment)
    }

    private static func runCommand(_ command: URL, environment: [String: String] = [:]) async throws -> InstallerProcess.Result {
        try await InstallerProcess(executable: URL(fileURLWithPath: "/bin/sh"), arguments: [command.path],
                                   environment: environment, timeout: 5, outputLimit: 4096).run()
    }
}
