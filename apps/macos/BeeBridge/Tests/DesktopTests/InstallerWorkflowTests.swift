import CryptoKit
import Foundation
import XCTest
@testable import BeeBridgeDesktop

final class InstallerWorkflowTests: XCTestCase {
    func testTransportReportsReceivedBytesWithServerPinnedOrUnknownLength() async throws {
        let fixture = try InstallerFixture(temporaryDirectory: URL(fileURLWithPath: "/private/tmp"))
        defer { fixture.remove() }
        for name in ["sized", "pinned", "unknown"] {
            let source = InstallerDownload(url: URL(string: "https://installer.invalid/\(name)")!,
                                           contentTypes: ["application/octet-stream"], byteLimit: 200_000,
                                           exactSize: name == "pinned" ? 131_072 : nil)
            let target = fixture.home.appendingPathComponent(name)
            let events = InstallerTrace<InstallerDownloadProgress>()
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [InstallerChunkProtocol.self]
            try await InstallerTransport.download(source, to: target, configuration: configuration) { events.append($0) }
            let first = try XCTUnwrap(events.values.first)
            XCTAssertEqual(first.receivedBytes, 65_536)
            XCTAssertEqual(first.totalBytes, name == "unknown" ? nil : 131_072)
            XCTAssertEqual(first.fractionCompleted, name == "unknown" ? nil : 0.5)
            XCTAssertEqual(first.percent, name == "unknown" ? nil : 50)
            if name != "unknown" { XCTAssertEqual(events.values.last?.percent, 100) }
            XCTAssertEqual(try Data(contentsOf: target).count, 131_072)
        }
    }

    func testTransportRejectsTruncatedImageWithoutContentLength() async throws {
        let fixture = try InstallerFixture(temporaryDirectory: URL(fileURLWithPath: "/private/tmp"))
        defer { fixture.remove() }
        let source = InstallerDownload(url: URL(string: "https://installer.invalid/truncated")!,
                                       contentTypes: ["application/octet-stream"], byteLimit: 200_000, exactSize: 150_000)
        let target = fixture.home.appendingPathComponent("truncated")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [InstallerChunkProtocol.self]
        do {
            try await InstallerTransport.download(source, to: target, configuration: configuration) { _ in }
            XCTFail("Truncated download succeeded")
        } catch InstallerError.invalidDownload {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testTransportCancellationDuringDownloadDoesNotPublishFile() async throws {
        let fixture = try InstallerFixture(temporaryDirectory: URL(fileURLWithPath: "/private/tmp"))
        defer { fixture.remove() }
        let source = InstallerDownload(url: URL(string: "https://installer.invalid/paused")!,
                                       contentTypes: ["application/octet-stream"], byteLimit: 200_000)
        let target = fixture.home.appendingPathComponent("cancelled")
        let started = expectation(description: "First chunk received")
        let task = Task {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [InstallerChunkProtocol.self]
            try await InstallerTransport.download(source, to: target, configuration: configuration) { _ in started.fulfill() }
        }
        await fulfillment(of: [started], timeout: 3)
        task.cancel()
        do {
            try await task.value
            XCTFail("Cancelled download succeeded")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testExistingCodexCLIDoesNotBlockVerifiedDesktopDownloadOrCountAsInstalledApp() async throws {
        for architecture in InstallerArchitecture.allCases {
            let fixture = try InstallerFixture(architecture)
            defer { fixture.remove() }
            try fixture.makeCLI(.codex, text: "standalone CLI fixture")
            var dependencies = fixture.dependencies
            let trace = InstallerTrace<String>()
            let stages = InstallerTrace<InstallProgress>()
            let expected = architecture == .arm64 ? "Codex.dmg" : "Codex-latest-x64.dmg"
            dependencies.download = { asset, destination, progress in
                XCTAssertEqual(asset.url.host, "persistent.oaistatic.com")
                XCTAssertEqual(asset.url.path, "/codex-app-prod/\(expected)")
                trace.append("download")
                progress(.init(receivedBytes: 1, totalBytes: 2))
                try Data("fixture disk image".utf8).write(to: destination)
            }
            dependencies.validateDiskImage = { url, identity, selectedArchitecture, _ in
                XCTAssertEqual(identity, .codexDesktop)
                XCTAssertEqual(selectedArchitecture, architecture)
                XCTAssertEqual(url.lastPathComponent, expected)
                XCTAssertEqual(try Data(contentsOf: url), Data("fixture disk image".utf8))
                trace.append("validate")
            }
            dependencies.quarantine = { _, source in
                XCTAssertEqual(source.absoluteString, "https://codex-cn.ai/download")
                trace.append("quarantine")
            }
            dependencies.handoff = { handoff, image in
                XCTAssertEqual(handoff, .diskImage)
                XCTAssertEqual(handoff.applicationURL.lastPathComponent, "DiskImageMounter.app")
                XCTAssertTrue(FileManager.default.fileExists(atPath: image.path))
                trace.append("open")
            }
            dependencies.validateCode = { _, identity, selectedArchitecture, requireNotarization, _ in
                XCTAssertEqual(identity, .codexDesktop)
                XCTAssertEqual(selectedArchitecture, architecture == .x86_64 ? .x86_64 : nil)
                XCTAssertFalse(requireNotarization)
            }

            let installer = DesktopInstaller(dependencies: dependencies)
            try await installer.install(.codex, onProgress: { stages.append($0) })
            XCTAssertEqual(trace.values, ["download", "validate", "quarantine", "open"])
            XCTAssertEqual(stages.values.map(\.stage), [.preparing, .downloading, .downloading, .verifying, .opening])
            XCTAssertEqual(stages.values[2].download?.fractionCompleted, 0.5)
            let afterHandoff = await installer.detect(.codex)
            XCTAssertEqual(afterHandoff.state, .missing)
            XCTAssertTrue(afterHandoff.canInstall)

            try fixture.makeApp("ChatGPT.app", identifier: "com.openai.codex")
            let afterInstall = await installer.detect(.codex)
            XCTAssertTrue(afterInstall.installed)
            do {
                try await installer.install(.codex)
                XCTFail("Existing desktop app was ignored")
            } catch let error as InstallerError { XCTAssertEqual(error, .alreadyAvailable) }
            XCTAssertEqual(trace.values, ["download", "validate", "quarantine", "open"])
        }
    }

    func testRejectedCodexImageIsCleanedWithoutHandoff() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        for failure: InstallerError in [.invalidPackage, .invalidSignature, .wrongArchitecture, .codexSystemAssessmentFailed] {
            var dependencies = fixture.dependencies
            dependencies.download = { _, destination, _ in try Data([0]).write(to: destination) }
            dependencies.validateDiskImage = { _, _, _, _ in throw failure }
            do {
                try await DesktopInstaller(dependencies: dependencies).install(.codex)
                XCTFail("Invalid image was accepted")
            } catch let error as InstallerError {
                XCTAssertEqual(error, failure)
            }
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dependencies.staging.path).isEmpty)
        }
    }

    func testCodexDesktopSignatureFailureIsIndependentOfCLIStatusAndBlocksInstall() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeApp("ChatGPT.app", identifier: "com.openai.chat")
        try fixture.makeApp("Codex.app", identifier: "com.openai.codex")
        try fixture.makeCLI(.codex, text: "#!/bin/sh\nprintf 'codex-cli 9.9.9\\n'\n")
        for cliIsVerified in [true, false] {
            var dependencies = fixture.dependencies
            let checked = InstallerTrace<InstallerCodeIdentity>()
            dependencies.validateCode = { _, identity, _, _, _ in
                checked.append(identity)
                if identity == .codexDesktop || !cliIsVerified { throw InstallerError.invalidSignature }
            }
            let installer = DesktopInstaller(dependencies: dependencies)
            let status = await installer.detectCodex()
            XCTAssertEqual(status.primary.state, .unverified)
            XCTAssertEqual(status.cli.state, cliIsVerified ? .verified : .unverified)
            do {
                try await installer.install(.codex)
                XCTFail("Unverified desktop installation was ignored")
            } catch let error as InstallerError { XCTAssertEqual(error, .unverifiedInstallation) }
            XCTAssertEqual(checked.values, [.codexCLI, .codexDesktop, .codexDesktop])
            XCTAssertFalse(FileManager.default.fileExists(atPath: dependencies.staging.path))
        }
    }

    func testClaudeHandoffValidatesOfficialReleaseAndTerminalRunsOnlyVerifiedBinary() async throws {
        let fixture = try InstallerFixture(.x86_64)
        defer { fixture.remove() }
        let payload = Data(#"""
        #!/bin/sh
        [ "$#" = 2 ] && [ "$1" = install ] && [ "$2" = 2.1.337 ] || exit 31
        [ -z "$ANTHROPIC_API_KEY" ] || exit 32
        printf '%s' "$1" > "$HOME/installed-mock"
        printf '%s\n' 'synthetic credential in stdout'
        printf '%s\n' 'synthetic credential in stderr' >&2
        """#.utf8)
        let checksum = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        var dependencies = fixture.claudeDependencies(binary: payload, checksum: checksum)
        let trace = InstallerTrace<String>()
        dependencies.validateCode = { url, identity, architecture, requireNotarization, _ in
            XCTAssertEqual(identity, .claudeCLI)
            XCTAssertEqual(architecture, .x86_64)
            XCTAssertTrue(requireNotarization)
            XCTAssertEqual(try Data(contentsOf: url), payload)
            trace.append("signed payload")
        }
        dependencies.quarantine = { url, source in
            XCTAssertEqual(url.lastPathComponent, "claude")
            XCTAssertEqual(source.path, "/claude-code-releases/2.1.337/darwin-x64/claude")
            trace.append("quarantine payload")
        }
        dependencies.handoff = { target, command in
            XCTAssertEqual(target, .terminal)
            XCTAssertEqual(target.applicationURL.path, "/System/Applications/Utilities/Terminal.app")
            XCTAssertEqual(command.pathExtension, "command")
            let invocation = InstallerProcess(
                executable: URL(fileURLWithPath: "/bin/sh"), arguments: [command.path],
                environment: ["HOME": fixture.home.path, "ANTHROPIC_API_KEY": "sk-synthetic"],
                outputLimit: 1024
            )
            let output = try await invocation.run()
            XCTAssertEqual(output.status, 0)
            XCTAssertFalse(String(decoding: output.output, as: UTF8.self).contains("synthetic"))
            XCTAssertEqual(try String(contentsOf: fixture.home.appendingPathComponent("installed-mock"), encoding: .utf8), "install")
            trace.append("terminal accepted")
        }
        let installer = DesktopInstaller(dependencies: dependencies)
        try await installer.install(.claude)
        XCTAssertEqual(trace.values, ["signed payload", "quarantine payload", "terminal accepted"])
        let status = await installer.detect(.claude)
        XCTAssertFalse(status.installed)
    }

    func testClaudeAppInstallerUsesUniversalDesktopImageAndIndependentDetection() async throws {
        for architecture in InstallerArchitecture.allCases {
            let fixture = try InstallerFixture(architecture)
            defer { fixture.remove() }
            try fixture.makeCLI(.claude, text: "unused CLI fixture")
            var dependencies = fixture.dependencies
            let trace = InstallerTrace<String>()
            let stages = InstallerTrace<InstallProgress>()
            dependencies.download = { asset, destination, progress in
                XCTAssertEqual(asset.url.absoluteString, "https://claude.ai/api/desktop/darwin/universal/dmg/latest/redirect")
                XCTAssertEqual(destination.lastPathComponent, "Claude.dmg")
                trace.append("download")
                progress(.init(receivedBytes: 1, totalBytes: 2))
                try Data("fixture desktop image".utf8).write(to: destination)
            }
            dependencies.validateDiskImage = { image, identity, selectedArchitecture, _ in
                XCTAssertEqual(image.lastPathComponent, "Claude.dmg")
                XCTAssertEqual(identity, .claudeDesktop)
                XCTAssertEqual(selectedArchitecture, architecture)
                XCTAssertEqual(try Data(contentsOf: image), Data("fixture desktop image".utf8))
                trace.append("validate")
            }
            dependencies.quarantine = { image, source in
                XCTAssertEqual(image.lastPathComponent, "Claude.dmg")
                XCTAssertEqual(source, DesktopInstaller.claudeAppInstallURL)
                trace.append("quarantine")
            }
            dependencies.handoff = { handoff, image in
                XCTAssertEqual(handoff, .diskImage)
                XCTAssertTrue(FileManager.default.fileExists(atPath: image.path))
                trace.append("open")
            }
            dependencies.validateCode = { _, identity, _, _, _ in XCTAssertEqual(identity, .claudeDesktop) }

            let installer = DesktopInstaller(dependencies: dependencies)
            try await installer.installClaudeApp(onProgress: { stages.append($0) })
            XCTAssertEqual(trace.values, ["download", "validate", "quarantine", "open"])
            XCTAssertEqual(stages.values.map(\.stage), [.preparing, .downloading, .downloading, .verifying, .opening])
            XCTAssertEqual(stages.values[2].download?.fractionCompleted, 0.5)
            let afterHandoff = await installer.detectClaudeApp()
            XCTAssertEqual(afterHandoff.state, .missing)

            try fixture.makeApp("Claude.app", identifier: "com.anthropic.claudefordesktop")
            let afterInstall = await installer.detectClaudeApp()
            XCTAssertEqual(afterInstall.state, .verified)
        }
    }

    func testExistingClaudeDesktopBlocksOnlyItsOwnInstallation() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeApp("Claude.app", identifier: "com.anthropic.claudefordesktop")
        let payload = Data("fixture CLI installer".utf8)
        let checksum = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        for appIsVerified in [true, false] {
            var dependencies = fixture.claudeDependencies(binary: payload, checksum: checksum)
            dependencies.validateCode = { _, identity, _, _, _ in
                if identity == .claudeDesktop && !appIsVerified { throw InstallerError.invalidSignature }
            }
            let handoffs = InstallerTrace<InstallerHandoff>()
            dependencies.quarantine = { _, _ in }
            dependencies.handoff = { handoff, _ in handoffs.append(handoff) }
            let installer = DesktopInstaller(dependencies: dependencies)
            do {
                try await installer.installClaudeApp(onProgress: { _ in })
                XCTFail("Existing desktop installation was ignored")
            } catch let error as InstallerError {
                XCTAssertEqual(error, appIsVerified ? .alreadyAvailable : .unverifiedInstallation)
            }
            try await installer.install(.claude)
            XCTAssertEqual(handoffs.values, [.terminal])
        }
    }

    func testClaudeAppRejectionRemovesStagingWithoutHandoff() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        for failure: InstallerError in [.invalidPackage, .invalidSignature, .wrongArchitecture] {
            var dependencies = fixture.dependencies
            dependencies.download = { _, destination, _ in try Data([0]).write(to: destination) }
            dependencies.validateDiskImage = { _, identity, _, _ in
                XCTAssertEqual(identity, .claudeDesktop)
                throw failure
            }
            do {
                try await DesktopInstaller(dependencies: dependencies).installClaudeApp(onProgress: { _ in })
                XCTFail("Rejected Claude image reached handoff")
            } catch let error as InstallerError {
                XCTAssertEqual(error, failure)
            }
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dependencies.staging.path).isEmpty)
        }
    }

    func testClaudeAppCancellationDuringVerificationCleansStagingAndAllowsRetry() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let verifying = expectation(description: "Claude DMG verification started")
        let checks = InstallerTrace<InstallerCodeIdentity>()
        var dependencies = fixture.dependencies
        dependencies.download = { _, destination, _ in try Data([0]).write(to: destination) }
        dependencies.validateDiskImage = { _, identity, _, _ in
            checks.append(identity)
            if checks.values.count == 1 {
                verifying.fulfill()
                try await Task.sleep(for: .seconds(30))
            }
            throw InstallerError.invalidSignature
        }
        let installer = DesktopInstaller(dependencies: dependencies)
        let operation = Task { try await installer.installClaudeApp(onProgress: { _ in }) }
        defer { operation.cancel() }
        await fulfillment(of: [verifying], timeout: 3)
        do {
            try await installer.installClaudeApp(onProgress: { _ in })
            XCTFail("A duplicate desktop installation started")
        } catch let error as InstallerError {
            XCTAssertEqual(error, .alreadyPreparing)
        }
        operation.cancel()
        do {
            try await operation.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dependencies.staging.path).isEmpty)

        do {
            try await installer.installClaudeApp(onProgress: { _ in })
            XCTFail("Rejected Claude image reached handoff")
        } catch let error as InstallerError {
            XCTAssertEqual(error, .invalidSignature)
        }
        XCTAssertEqual(checks.values, [.claudeDesktop, .claudeDesktop])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dependencies.staging.path).isEmpty)
    }

    func testClaudeRejectsUntrustedVersionAndChecksumBeforeHandoff() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        var dependencies = fixture.dependencies
        dependencies.download = { asset, destination, _ in
            XCTAssertTrue(asset.url.path.hasSuffix("/latest"))
            try Data("2.1.10/../../somewhere".utf8).write(to: destination)
        }
        do {
            try await DesktopInstaller(dependencies: dependencies).install(.claude)
            XCTFail("Invalid release pointer was accepted")
        } catch let error as InstallerError {
            XCTAssertEqual(error, .invalidManifest)
        }

        dependencies = fixture.claudeDependencies(binary: Data("modified".utf8), checksum: String(repeating: "a", count: 64))
        do {
            try await DesktopInstaller(dependencies: dependencies).install(.claude)
            XCTFail("Modified binary was accepted")
        } catch let error as InstallerError {
            XCTAssertEqual(error, .invalidPackage)
        }
    }

    func testClaudeDiscoveryNeverProbesAnAliasToDetectedCodex() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let native = fixture.home.appendingPathComponent("renamed-native")
        try Data("synthetic fixture".utf8).write(to: native)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: native.path)
        let bin = fixture.home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in ["claude", "codex"] {
            try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent(name), withDestinationURL: native)
        }
        var dependencies = fixture.dependencies
        dependencies.validateCode = { _, identity, _, _, _ in XCTAssertEqual(identity, .claudeCLI) }
        let status = await DesktopInstaller(dependencies: dependencies).detect(.claude)
        XCTAssertEqual(status.state, .unverified)
    }

    func testClaudeDetectionFollowsNativeSymlinkAndOnlyReturnsParsedVersion() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let binary = fixture.home.appendingPathComponent(".local/share/claude/versions/2.1.337")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0]).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let link = fixture.home.appendingPathComponent(".local/bin/claude")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: binary)

        let resolved = try XCTUnwrap(InstallerCodexNPM.realURL(binary))
        var dependencies = fixture.dependencies
        dependencies.validateCode = { url, identity, _, _, _ in
            XCTAssertEqual(url.path, resolved.path)
            XCTAssertEqual(identity, .claudeCLI)
        }
        dependencies.run = { invocation in
            XCTAssertEqual(invocation.executable.path, resolved.path)
            XCTAssertEqual(invocation.arguments, ["--version"])
            XCTAssertEqual(invocation.timeout, 5)
            XCTAssertEqual(invocation.outputLimit, 1024)
            XCTAssertEqual(invocation.environment["HOME"], fixture.home.path)
            XCTAssertNil(invocation.environment["ANTHROPIC_API_KEY"])
            return InstallerProcess.Result(status: 0, output: Data("2.1.337 (Claude Code)\n".utf8))
        }
        let status = await DesktopInstaller(dependencies: dependencies).detect(.claude)
        XCTAssertEqual(status, InstallStatus(installed: true, detail: "Claude Code 2.1.337"))

        dependencies.run = { _ in
            InstallerProcess.Result(status: 0, output: Data("2.1.337 (Claude Code)\nsk-synthetic\n".utf8))
        }
        let unparsed = await DesktopInstaller(dependencies: dependencies).detect(.claude)
        XCTAssertFalse(unparsed.installed)
        XCTAssertFalse(unparsed.detail.contains("sk-synthetic"))
    }

    func testCancellationPropagatesToDownloadAndRemovesPartialFile() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        var dependencies = fixture.dependencies
        let started = expectation(description: "download started")
        dependencies.download = { _, destination, _ in
            try Data([0]).write(to: destination)
            started.fulfill()
            try await Task.sleep(for: .seconds(30))
        }
        let installer = DesktopInstaller(dependencies: dependencies)
        let operation = Task { try await installer.install(.codex) }
        defer { operation.cancel() }
        await fulfillment(of: [started], timeout: 3)
        operation.cancel()
        do {
            try await operation.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dependencies.staging.path).isEmpty)
    }
}

private final class InstallerChunkProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        var headers = ["Content-Type": "application/octet-stream"]
        if url.path == "/sized" { headers["Content-Length"] = "131072" }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let chunk = Data(repeating: 1, count: 65_536)
        client?.urlProtocol(self, didLoad: chunk)
        if url.path == "/paused" { return }
        client?.urlProtocol(self, didLoad: chunk)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

struct InstallerFixture: Sendable {
    let home: URL
    let dependencies: InstallerDependencies

    init(_ architecture: InstallerArchitecture = .arm64, temporaryDirectory: URL = FileManager.default.temporaryDirectory) throws {
        home = temporaryDirectory.appendingPathComponent("installer tests \(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        dependencies = InstallerDependencies(
            home: home, staging: home.appendingPathComponent("staging"), architecture: architecture,
            applicationDirectories: [], systemBinDirectories: [], registeredApplications: { _ in [] },
            download: { _, _, _ in throw InstallerError.serviceUnavailable },
            run: { _ in XCTFail("Unexpected subprocess"); throw InstallerError.preparationFailed },
            validateCode: { _, _, _, _, _ in XCTFail("Unexpected code check"); throw InstallerError.invalidSignature },
            assessCodexExecution: { _, _, _ in },
            validateDiskImage: { _, _, _, _ in XCTFail("Unexpected image check"); throw InstallerError.invalidPackage },
            quarantine: { _, _ in XCTFail("Unexpected quarantine") },
            handoff: { _, _ in XCTFail("Unexpected external handoff"); throw InstallerError.launchFailed },
            openApplication: { _ in XCTFail("Unexpected application launch"); throw InstallerOpenError.applicationFailed },
            openApplicationFolder: { _, _ in XCTFail("Unexpected application launch"); throw InstallerOpenError.applicationFailed }
        )
    }

    func remove() { try? FileManager.default.removeItem(at: home) }

    func makeApp(_ name: String, identifier: String, in directory: URL? = nil, opensFolders: Bool = false,
                 executable: String = "Codex") throws {
        let parent = directory ?? home.appendingPathComponent("Applications", isDirectory: true)
        let contents = parent.appendingPathComponent("\(name)/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var metadata: [String: Any] = [
            "CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL", "CFBundleExecutable": executable
        ]
        if opensFolders {
            metadata["CFBundleDocumentTypes"] = [["CFBundleTypeRole": "Viewer", "LSItemContentTypes": ["public.folder"]]]
        }
        let plist = try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
    }

    func makeCLI(_ tool: ClientTool, text: String) throws {
        let directory = home.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cli = directory.appendingPathComponent(tool.rawValue)
        try Data(text.utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
    }

    func claudeDependencies(binary: Data, checksum: String) -> InstallerDependencies {
        var dependencies = dependencies
        let platform = dependencies.architecture.claudePlatform
        dependencies.download = { asset, destination, _ in
            XCTAssertEqual(asset.url.host, "downloads.claude.ai")
            let base = "/claude-code-releases"
            switch asset.url.path {
            case "\(base)/latest":
                try Data("2.1.337".utf8).write(to: destination)
            case "\(base)/2.1.337/manifest.json":
                let manifest: [String: Any] = ["version": "2.1.337", "platforms": [platform: [
                    "binary": "claude", "checksum": checksum, "size": binary.count
                ]]]
                try JSONSerialization.data(withJSONObject: manifest).write(to: destination)
            case "\(base)/2.1.337/\(platform)/claude":
                XCTAssertEqual(asset.exactSize, Int64(binary.count))
                try binary.write(to: destination)
            default:
                XCTFail("Unexpected release endpoint")
                throw InstallerError.serviceUnavailable
            }
        }
        return dependencies
    }
}

final class InstallerTrace<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Value] = []

    func append(_ item: Value) { lock.withLock { items.append(item) } }
    var values: [Value] { lock.withLock { items } }
}
