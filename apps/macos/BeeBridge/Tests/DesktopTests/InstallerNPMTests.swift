import CryptoKit
import Foundation
import XCTest
@testable import BeeBridgeDesktop

final class InstallerNPMTests: XCTestCase {
    @MainActor
    func testPassiveNPMDiscoveryNeverExecutesDetectedCode() async throws {
        let fixture = try InstallerFixture(), account = try AccountFixture(), route = try ToolRouteFixture()
        defer { fixture.remove() }
        let npm = try NPMPackage(fixture)
        let recordsURL = fixture.home.appendingPathComponent("state.json")
        var records = LocalRecords()
        records.setContext(.init(profile: "work"), for: .codex)
        try records.save(to: recordsURL)
        let subprocesses = InstallerTrace<URL>()
        let validated = InstallerTrace<URL>()
        var dependencies = npm.dependencies
        dependencies.validateCode = { url, identity, _, _, _ in
            XCTAssertEqual(identity, .codexCLI)
            validated.append(url)
        }
        dependencies.assessCodexExecution = { _, _, _ in XCTFail("Passive discovery requested execution approval") }
        dependencies.run = { request in
            subprocesses.append(request.executable)
            return .init(status: 0, output: Data("codex-cli 0.174.0\n".utf8))
        }
        let stats = DesktopUsageService(cacheDirectory: nil, now: { Date() }) { _, _ in throw URLError(.notConnectedToInternet) }
        let store = DesktopStore(accounts: account.service, routes: route.service(),
                                 installer: DesktopInstaller(dependencies: dependencies), stats: stats,
                                 recordsURL: recordsURL)
        let initialDetection = expectation(description: "menu startup detects the CLI")
        let first = store.$tools.sink { if $0[.claude]?.installed == false { initialDetection.fulfill() } }
        store.menuOpened()
        await fulfillment(of: [initialDetection], timeout: 3)
        first.cancel()
        XCTAssertEqual(store.codexCLI?.state, .verified)
        XCTAssertEqual(validated.values.count, 1)

        let refreshed = expectation(description: "refresh detects the CLI again")
        let second = store.$codexCLI.dropFirst().sink { if $0?.installed == true { refreshed.fulfill() } }
        store.detect()
        await fulfillment(of: [refreshed], timeout: 3)
        second.cancel()
        XCTAssertEqual(store.contexts[.codex]?.profile, "work")
        XCTAssertEqual(validated.values.count, 2)
        XCTAssertTrue(subprocesses.values.isEmpty)
    }

    func testNVMDetectionWithDifferentAbsoluteSpellingsOfTemporaryHome() async throws {
        for (homeBase, pathBase) in [("/tmp", "/private/tmp"), ("/private/tmp", "/tmp")] {
            let fixture = try InstallerFixture(temporaryDirectory: URL(fileURLWithPath: homeBase, isDirectory: true))
            defer { fixture.remove() }
            let prefix = ".nvm/versions/node/v22.4.0"
            let npm = try NPMPackage(fixture, prefix: prefix)
            let alias = URL(fileURLWithPath: pathBase, isDirectory: true)
                .appendingPathComponent(fixture.home.lastPathComponent).appendingPathComponent(prefix + "/bin")
            var dependencies = npm.dependencies
            XCTAssertNotEqual(dependencies.processPath, alias.path)
            dependencies.processPath = alias.path
            dependencies.validateCode = { _, _, _, _, _ in }
            let status = await DesktopInstaller(dependencies: dependencies).detect(.codex)
            XCTAssertEqual(status.state, .verified, "HOME \(homeBase), PATH \(pathBase)")
            XCTAssertFalse(status.canInstall)
        }
    }

    func testNVMVersionAndCurrentSymlinksCannotEscapeHome() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let external = try InstallerFixture()
        defer { external.remove() }
        let prefix = ".nvm/versions/node/v22.4.0"
        let npm = try NPMPackage(external, prefix: prefix)
        let externalPrefix = external.home.appendingPathComponent(prefix)
        let version = fixture.home.appendingPathComponent(prefix)
        try FileManager.default.createDirectory(at: version.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: version, withDestinationURL: externalPrefix)
        try FileManager.default.createSymbolicLink(at: fixture.home.appendingPathComponent(".nvm/current"), withDestinationURL: version)
        var dependencies = fixture.dependencies
        dependencies.processPath = version.appendingPathComponent("bin").path
        dependencies.codexNPM = npm.dependencies.codexNPM
        let status = await DesktopInstaller(dependencies: dependencies).detect(.codex)
        XCTAssertEqual(status.state, .missing)
    }

    func testStandardPrefixCannotAdoptPackageFromOutsidePermittedRoots() async throws {
        let fixture = try InstallerFixture(), external = try InstallerFixture()
        defer { fixture.remove(); external.remove() }
        let npm = try NPMPackage(external)
        let bin = fixture.home.appendingPathComponent(".npm-global/bin")
        let package = fixture.home.appendingPathComponent(".npm-global/lib/node_modules/@openai/codex")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: package.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("codex"), withDestinationURL: npm.launcher)
        try FileManager.default.createSymbolicLink(at: package, withDestinationURL: npm.root)
        var dependencies = fixture.dependencies
        dependencies.codexNPM = npm.dependencies.codexNPM
        let status = await DesktopInstaller(dependencies: dependencies).detect(.codex)
        XCTAssertEqual(status.state, .unverified)
        XCTAssertFalse(status.canInstall)
    }

    func testNestedAndHoistedPlatformPackagesUseStaticVersionOfOriginalBinary() async throws {
        for architecture in InstallerArchitecture.allCases {
            let fixture = try InstallerFixture(architecture)
            defer { fixture.remove() }
            let prefix = architecture == .arm64 ? ".nvm/versions/node/v22.4.0" : ".npm-global"
            let npm = try NPMPackage(fixture, prefix: prefix, hoisted: architecture == .x86_64)
            let installed = try XCTUnwrap(InstallerCodexNPM.realURL(npm.binary))
            var dependencies = npm.dependencies
            let verified = InstallerTrace<URL>()
            dependencies.validateCode = { executable, identity, requestedArchitecture, _, _ in
                XCTAssertEqual(identity, .codexCLI)
                XCTAssertEqual(requestedArchitecture, architecture)
                XCTAssertEqual(executable, installed)
                XCTAssertEqual(try Data(contentsOf: executable), NPMPackage.nativeBytes)
                verified.append(executable)
            }
            let readVersion = dependencies.codexCLIVersion
            dependencies.codexCLIVersion = { executable in
                XCTAssertEqual(verified.values, [executable])
                return readVersion(executable)
            }
            let status = await DesktopInstaller(dependencies: dependencies).detect(.codex)
            XCTAssertEqual(status, InstallStatus(state: .verified, detail: "Codex CLI 0.174.0（npm）"))
            XCTAssertFalse(status.canInstall)
        }
    }

    func testOpenAssessesAndPassesProfileToOriginalNPMNativeBinary() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let npm = try NPMPackage(fixture, version: "0.175.0")
        try fixture.makeApp("ChatGPT.app", identifier: "com.openai.codex")
        let installed = try XCTUnwrap(InstallerCodexNPM.realURL(npm.binary))
        let events = InstallerTrace<String>()
        var dependencies = npm.dependencies
        dependencies.validateCode = { executable, identity, architecture, _, _ in
            XCTAssertEqual(identity, .codexCLI)
            XCTAssertEqual(architecture, .arm64)
            XCTAssertEqual(executable, installed)
            XCTAssertEqual(try Data(contentsOf: executable), NPMPackage.nativeBytes)
            events.append("signature")
        }
        dependencies.assessCodexExecution = { url, target, _ in
            XCTAssertEqual(url, installed)
            XCTAssertEqual(target, .standaloneCLI)
            events.append("assessment")
        }
        dependencies.handoff = { target, command in
            XCTAssertEqual(target, .terminal)
            let script = try String(contentsOf: command, encoding: .utf8)
            XCTAssertTrue(script.contains(installed.path))
            XCTAssertTrue(script.contains("'--profile=work'"))
            XCTAssertFalse(script.contains(npm.launcher.lastPathComponent))
            events.append("terminal")
        }
        try await DesktopInstaller(dependencies: dependencies).openCLI(.codex, context: .init(profile: "work"))
        XCTAssertEqual(events.values, ["signature", "assessment", "terminal"])
    }

    func testBlockedNPMNativeBinaryStopsBeforeAnotherInstallCanBeSelected() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let first = try NPMPackage(fixture, prefix: ".npm-global")
        let second = try NPMPackage(fixture, prefix: ".npm")
        let selected = try XCTUnwrap(InstallerCodexNPM.realURL(first.binary))
        let checked = InstallerTrace<URL>()
        var dependencies = first.dependencies
        dependencies.validateCode = { url, _, _, _, _ in checked.append(url) }
        dependencies.assessCodexExecution = { url, kind, _ in
            XCTAssertEqual(url, selected)
            XCTAssertEqual(kind, .standaloneCLI)
            throw InstallerError.codexSystemAssessmentFailed
        }
        do {
            try await DesktopInstaller(dependencies: dependencies).openCLI(.codex, context: .init())
            XCTFail("A blocked install reached Terminal")
        } catch let error as InstallerOpenError { XCTAssertEqual(error, .codexSystemAssessmentFailed) }
        XCTAssertEqual(checked.values, [selected])
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.binary.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dependencies.staging.path))
    }

    func testOpenRejectsReplacedNPMNativeBinaryAndUnknownLauncher() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let npm = try NPMPackage(fixture)
        var dependencies = npm.dependencies
        dependencies.validateCode = { _, _, _, _, _ in
            try Data("new NPM binary".utf8).write(to: npm.binary, options: .atomic)
        }
        do {
            try await DesktopInstaller(dependencies: dependencies).open(.codex, context: .init())
            XCTFail("Replaced native binary reached Terminal")
        } catch let error as InstallerOpenError {
            XCTAssertEqual(error, .unverified(.codex))
        }

        try Data("unknown npm launcher".utf8).write(to: npm.launcher)
        do {
            try await DesktopInstaller(dependencies: npm.dependencies).open(.codex, context: .init())
            XCTFail("Unknown npm launcher reached Terminal")
        } catch let error as InstallerOpenError {
            XCTAssertEqual(error, .unverified(.codex))
        }
    }

    func testStandardBinSymlinkToBundledLegacyVendorPreventsDuplicateInstall() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let npm = try NPMPackage(fixture, prefix: "version managed/node", layout: .legacyVendor)
        let link = fixture.home.appendingPathComponent(".local/bin/codex")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: npm.launcher)
        var dependencies = npm.dependencies
        dependencies.processPath = ""
        dependencies.validateCode = { binary, identity, architecture, _, _ in
            XCTAssertEqual(try Data(contentsOf: binary), NPMPackage.nativeBytes)
            XCTAssertEqual(identity, .codexCLI)
            XCTAssertEqual(architecture, .arm64)
        }
        let installer = DesktopInstaller(dependencies: dependencies)
        let status = await installer.detect(.codex)
        XCTAssertEqual(status.state, .verified)
        do {
            try await installer.install(.codex)
            XCTFail("Existing npm install was ignored")
        } catch let error as InstallerError { XCTAssertEqual(error, .alreadyAvailable) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dependencies.staging.path))
    }

    func testUnknownWrapperMalformedManifestsAndExternalVendorLinksAreUnverified() async throws {
        enum Change: CaseIterable { case wrapper, name, bin, alias, platformName, cpu, platformVersion, escapingBinary, missingBinary }
        for change in Change.allCases {
            let fixture = try InstallerFixture()
            defer { fixture.remove() }
            let npm = try NPMPackage(fixture)
            switch change {
            case .wrapper: try Data("#!/usr/bin/env node\n// modified\n".utf8).write(to: npm.launcher)
            case .name: try npm.changeManifest(at: npm.root, key: "name", to: "@example/codex")
            case .bin: try npm.changeManifest(at: npm.root, key: "bin", to: ["codex": "../custom.js"])
            case .alias: try npm.changeManifest(at: npm.root, key: "optionalDependencies", to: [:] as [String: String])
            case .platformName: try npm.changeManifest(at: npm.platformRoot, key: "name", to: "@example/codex")
            case .cpu: try npm.changeManifest(at: npm.platformRoot, key: "cpu", to: ["x64"])
            case .platformVersion: try npm.changeManifest(at: npm.platformRoot, key: "version", to: "0.173.0-darwin-arm64")
            case .escapingBinary:
                let outside = fixture.home.appendingPathComponent("external")
                try FileManager.default.moveItem(at: npm.binary, to: outside)
                try FileManager.default.createSymbolicLink(at: npm.binary, withDestinationURL: outside)
            case .missingBinary: try FileManager.default.removeItem(at: npm.binary)
            }
            let status = await DesktopInstaller(dependencies: npm.dependencies).detect(.codex)
            XCTAssertEqual(status.state, .unverified, "\(change)")
            XCTAssertFalse(status.canInstall)
        }
    }

    func testRejectedSignatureAndWrongBinaryArchitectureStayUnverified() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let npm = try NPMPackage(fixture)
        for failure: InstallerError in [.wrongArchitecture, .invalidSignature] {
            var dependencies = npm.dependencies
            dependencies.validateCode = { _, identity, architecture, _, _ in
                XCTAssertEqual(identity, .codexCLI)
                XCTAssertEqual(architecture, .arm64)
                throw failure
            }
            let status = await DesktopInstaller(dependencies: dependencies).detect(.codex)
            XCTAssertEqual(status.state, .unverified)
            XCTAssertFalse(status.canInstall)
        }
    }

    func testMissingOrMismatchedSignedVersionStaysUnverified() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let npm = try NPMPackage(fixture)
        var dependencies = npm.dependencies
        dependencies.validateCode = { _, _, _, _, _ in }
        for nativeVersion: String? in [nil, "0.173.0", "0.174.0\nsk-synthetic"] {
            dependencies.codexCLIVersion = { _ in nativeVersion }
            let status = await DesktopInstaller(dependencies: dependencies).detectCodex()
            XCTAssertEqual(status.primary.state, .unverified)
            XCTAssertEqual(status.cli.state, .unverified)
            XCTAssertFalse(status.cli.canInstall)
            XCTAssertFalse(status.cli.detail.contains("sk-synthetic"))
        }
    }

    func testPackageMetadataChangingDuringStaticVerificationStaysUnverified() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let npm = try NPMPackage(fixture)
        var dependencies = npm.dependencies
        dependencies.validateCode = { _, _, _, _, _ in
            try npm.changeManifest(at: npm.root, key: "version", to: "0.173.0")
        }
        let status = await DesktopInstaller(dependencies: dependencies).detectCodex()
        XCTAssertEqual(status.cli.state, .unverified)
    }

    func testArbitraryPATHEntryIsIgnoredAndMissingCanInstall() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let npm = try NPMPackage(fixture, prefix: "project/tools")
        let status = await DesktopInstaller(dependencies: npm.dependencies).detect(.codex)
        XCTAssertEqual(status.state, .missing)
        XCTAssertTrue(status.canInstall)
    }

    func testDirectSymlinkToNativeNPMPayloadStillRequiresMatchingPackageVersion() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let npm = try NPMPackage(fixture, prefix: "custom/node", layout: .legacyVendor)
        let bin = fixture.home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("codex"), withDestinationURL: npm.binary)
        var dependencies = npm.dependencies
        dependencies.processPath = ""
        dependencies.validateCode = { _, identity, architecture, _, _ in
            XCTAssertEqual(identity, .codexCLI)
            XCTAssertEqual(architecture, .arm64)
        }
        let installer = DesktopInstaller(dependencies: dependencies)
        let valid = await installer.detectCodex()
        XCTAssertTrue(valid.cli.installed)
        try npm.changeManifest(at: npm.root, key: "version", to: "0.173.0")
        let mismatch = await installer.detectCodex()
        XCTAssertEqual(mismatch.cli.state, .unverified)
    }

    func testIncompleteNPMSetupPreventsDuplicateDownload() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let prefix = fixture.home.appendingPathComponent(".npm-global")
        let package = prefix.appendingPathComponent("lib/node_modules/@openai/codex")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data(#"{"name":"@openai/codex","version":"0.174.0","bin":{"codex":"bin/codex.js"}}"#.utf8)
            .write(to: package.appendingPathComponent("package.json"))
        var dependencies = fixture.dependencies
        dependencies.download = { _, _, _ in XCTFail("Duplicate download"); throw InstallerError.serviceUnavailable }
        let installer = DesktopInstaller(dependencies: dependencies)
        let status = await installer.detect(.codex)
        XCTAssertEqual(status.state, .unverified)
        XCTAssertFalse(status.installed)
        XCTAssertFalse(status.canInstall)
        do {
            try await installer.install(.codex)
            XCTFail("Incomplete npm installation was overwritten")
        } catch let error as InstallerError { XCTAssertEqual(error, .unverifiedInstallation) }
    }
}

private struct NPMPackage: Sendable {
    static let nativeBytes = Data("native Codex fixture".utf8)
    let dependencies: InstallerDependencies
    let root: URL
    let platformRoot: URL
    let launcher: URL
    let binary: URL

    init(_ fixture: InstallerFixture, prefix: String = ".npm-global", layout: InstallerCodexNPM.Layout = .modern,
         hoisted: Bool = false, version: String = "0.174.0") throws {
        let files = FileManager.default
        let directory = fixture.home.appendingPathComponent(prefix)
        let cpu = fixture.dependencies.architecture == .arm64 ? "arm64" : "x64"
        let triple = cpu == "arm64" ? "aarch64-apple-darwin" : "x86_64-apple-darwin"
        let alias = "@openai/codex-darwin-" + cpu
        let versioned = version + "-darwin-" + cpu
        let launcherBytes = Data("#!/usr/bin/env node\nthrow new Error('fixture launcher must never run');\n".utf8)
        let nodeModules = directory.appendingPathComponent("lib/node_modules")
        root = nodeModules.appendingPathComponent("@openai/codex")
        launcher = root.appendingPathComponent("bin/codex.js")
        let platformModules = hoisted ? nodeModules : root.appendingPathComponent("node_modules")
        platformRoot = layout == .legacyVendor ? root : platformModules.appendingPathComponent(alias)
        let binarySubdir = layout == .modern ? "bin" : "codex"
        binary = platformRoot.appendingPathComponent("vendor/\(triple)/\(binarySubdir)/codex")
        try files.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bin = directory.appendingPathComponent("bin")
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: bin.appendingPathComponent("codex"), withDestinationURL: launcher)
        try launcherBytes.write(to: launcher)
        try Self.nativeBytes.write(to: binary)
        for file in [launcher, binary] { try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path) }
        var manifest: [String: Any] = ["name": "@openai/codex", "version": version, "bin": ["codex": "bin/codex.js"]]
        if layout != .legacyVendor {
            manifest["optionalDependencies"] = [alias: "npm:@openai/codex@" + versioned]
            let platform: [String: Any] = ["name": "@openai/codex", "version": versioned, "cpu": [cpu], "os": ["darwin"]]
            try JSONSerialization.data(withJSONObject: platform).write(to: platformRoot.appendingPathComponent("package.json"))
        }
        try JSONSerialization.data(withJSONObject: manifest).write(to: root.appendingPathComponent("package.json"))
        var dependencies = fixture.dependencies
        dependencies.processPath = bin.path
        let digest = SHA256.hash(data: launcherBytes).map { String(format: "%02x", $0) }.joined()
        dependencies.codexNPM.launcherLayouts = [digest: layout]
        let nativePath = try XCTUnwrap(InstallerCodexNPM.realURL(binary)).path
        dependencies.codexCLIVersion = { $0.path == nativePath ? version : nil }
        self.dependencies = dependencies
    }

    func changeManifest(at directory: URL, key: String, to value: Any) throws {
        let url = directory.appendingPathComponent("package.json")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        object[key] = value
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }
}
