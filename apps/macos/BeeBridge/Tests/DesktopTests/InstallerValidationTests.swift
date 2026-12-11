import Darwin
import Foundation
import XCTest
@testable import BeeBridgeDesktop

final class InstallerValidationTests: XCTestCase {
    func testDownloadProvenanceRejectsRedirectsAndUnexpectedResponses() {
        let sources = [InstallerSources.codexImage(.arm64), InstallerSources.codexImage(.x86_64),
                       InstallerSources.claudeLatest, InstallerSources.claudeManifest("2.1.337"),
                       InstallerSources.claudeBinary("2.1.337", .x86_64, size: 41)]
        for asset in sources {
            XCTAssertTrue(asset.permits(asset.url))
            let host = asset.url.host!
            let path = asset.url.path
            let candidates = ["http://\(host)\(path)", "https://\(host).example.test\(path)",
                              "https://other.example.test\(path)", "https://u@\(host)\(path)",
                              "https://\(host):444\(path)", "https://\(host)\(path)?x=1",
                              "https://\(host)\(path)#fragment", "https://\(host)\(path)/other"]
            for url in candidates {
                XCTAssertFalse(asset.permits(URL(string: url)), url)
            }

            let mime = asset.contentTypes.sorted()[0]
            let validLength = String(asset.exactSize ?? 41)
            func response(_ status: Int = 200, type: String, size: String = validLength) -> HTTPURLResponse {
                HTTPURLResponse(url: asset.url, statusCode: status, httpVersion: "HTTP/2",
                                headerFields: ["Content-Type": type, "Content-Length": size])!
            }
            XCTAssertTrue(asset.accepts(response(type: mime)))
            XCTAssertFalse(asset.accepts(response(302, type: mime)))
            XCTAssertFalse(asset.accepts(response(206, type: mime)))
            XCTAssertFalse(asset.accepts(response(type: "text/html")))
            XCTAssertFalse(asset.accepts(response(type: mime, size: String(asset.byteLimit + 1))))
        }
        XCTAssertFalse(sources.last!.acceptsSize(42))
    }

    func testClaudeDesktopDownloadOnlyAcceptsTheOfficialDMGRedirect() throws {
        let asset = InstallerSources.claudeAppImage
        let cdn = "https://downloads.claude.ai"
        let path = "/releases/darwin/universal/18.35363.2/Claude-46c892d3651cef29a7cebafbbdd8b13e91f4be30.dmg"
        let destination = try XCTUnwrap(URL(string: cdn + path))
        XCTAssertEqual(DesktopInstaller.claudeAppInstallURL.absoluteString, "https://claude.com/download")
        XCTAssertEqual(DesktopInstaller.manualInstallURL(for: .claude).absoluteString, "https://claude.com/product/claude-code")
        XCTAssertTrue(asset.permits(asset.url))
        XCTAssertTrue(asset.permitsRedirect(from: asset.url, to: destination))
        XCTAssertFalse(asset.permits(destination))
        XCTAssertFalse(asset.permitsRedirect(from: destination, to: destination))
        XCTAssertFalse(asset.permitsRedirect(from: asset.url, to: asset.url))
        XCTAssertFalse(InstallerSources.claudeLatest.permitsRedirect(from: InstallerSources.claudeLatest.url, to: destination))

        let wrongDestinations = [
            "http://downloads.claude.ai" + path, "https://other.example.test" + path,
            "https://downloads.claude.ai.example.test" + path, "https://user@downloads.claude.ai" + path,
            "https://downloads.claude.ai:444" + path, cdn + path + "?x=1", cdn + path + "#fragment",
            cdn + path.replacingOccurrences(of: "universal", with: "arm64"),
            cdn + path.replacingOccurrences(of: ".dmg", with: ".zip"),
            cdn + path.replacingOccurrences(of: ".dmg", with: "%2edmg"),
            cdn + "/releases/darwin/universal/18.35363.2/Claude-latest.dmg"
        ]
        for url in wrongDestinations {
            XCTAssertFalse(asset.permitsRedirect(from: asset.url, to: URL(string: url)), url)
        }

        func response(at url: URL, status: Int = 200, type: String = "application/octet-stream") -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/2", headerFields: ["Content-Type": type])!
        }
        XCTAssertTrue(asset.accepts(response(at: destination)))
        XCTAssertTrue(asset.accepts(response(at: destination, type: "application/x-apple-diskimage")))
        XCTAssertFalse(asset.accepts(response(at: destination, type: "text/html")))
        XCTAssertFalse(asset.accepts(response(at: destination, status: 206)))
        XCTAssertFalse(asset.accepts(response(at: asset.url, status: 403, type: "text/html")))
        XCTAssertFalse(asset.accepts(response(at: asset.url)))
    }

    func testPublisherIdentityAndArchitectureGateBeforeExecutingAnything() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        let executable = temp.appendingPathComponent("claude")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/ls"), to: executable)

        try await InstallerValidation.code(at: executable, identity: .claudeCLI, architecture: .current, requireNotarization: true) { request in
            XCTAssertEqual(request.executable.path, "/usr/bin/codesign")
            XCTAssertTrue(request.arguments.contains("--all-architectures"))
            XCTAssertTrue(request.arguments.contains("--check-notarization"))
            XCTAssertTrue(request.arguments.contains(where: {
                $0.contains("anchor apple generic") && $0.contains("Q6L2SF6YDW")
                    && $0.contains("com.anthropic.claude-code") && $0.hasSuffix(" and notarized")
            }))
            return InstallerProcess.Result(status: 0, output: Data())
        }
        do {
            try await InstallerValidation.code(at: executable, identity: .codexCLI, architecture: .current) { try await $0.run() }
            XCTFail("Apple-signed fixture was accepted as Codex")
        } catch let error as InstallerError { XCTAssertEqual(error, .invalidSignature) }

        let wrapper = temp.appendingPathComponent("codex")
        try Data("#!/bin/sh\nprintf 'codex-cli 1.0.0\\n'\n".utf8).write(to: wrapper)
        do {
            try await InstallerValidation.code(at: wrapper, identity: .codexCLI, architecture: .current) { _ in
                XCTFail("Script reached signature check")
                return InstallerProcess.Result(status: 0, output: Data())
            }
            XCTFail("Shell wrapper was accepted as a native executable")
        } catch let error as InstallerError { XCTAssertEqual(error, .wrongArchitecture) }
    }

    func testCodexExecutionAssessmentRequiresPositiveSystemVerdictForEachArtifactType() async throws {
        let fixture = try InstallerFixture(InstallerArchitecture.current)
        defer { fixture.remove() }
        try fixture.makeApp("Codex.app", identifier: "com.openai.codex")
        try fixture.makeApp("CodexCLI.app", identifier: "codex", executable: "codex")
        let applications = fixture.home.appendingPathComponent("Applications")
        let app = applications.appendingPathComponent("Codex.app")
        let cliApp = applications.appendingPathComponent("CodexCLI.app")
        let native = fixture.home.appendingPathComponent("codex")
        for binary in [app.appendingPathComponent("Contents/MacOS/Codex"),
                       cliApp.appendingPathComponent("Contents/MacOS/codex"), native] {
            try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/ls"), to: binary)
        }
        let distribution = "/usr/bin/syspolicy_check", signing = "/usr/bin/codesign", gatekeeper = "/usr/sbin/spctl"
        let cases: [(URL, InstallerValidation.CodexAssessmentTarget, [String])] = [
            (app, .application(.codexDesktop), [distribution, signing, gatekeeper]),
            (cliApp, .bundledCLI, [distribution, signing, gatekeeper]),
            (native, .standaloneCLI, [signing, gatekeeper])
        ]
        let approved = try Self.assessmentReport(verdict: true)
        for (url, target, path) in cases {
            for rejected in path.map(Optional.some) + [nil] {
                let events = InstallerTrace<String>()
                do {
                    try await InstallerValidation.assessCodexExecution(at: url, target: target) { request in
                        let command = request.executable.path
                        events.append(command)
                        XCTAssertEqual(request.arguments.last, url.path)
                        XCTAssertEqual(request.environment, InstallerProcess.systemEnvironment)
                        switch command {
                        case distribution:
                            XCTAssertEqual(request.arguments, ["distribution", url.path])
                        case signing:
                            XCTAssertTrue(request.arguments.contains("--strict"))
                            XCTAssertTrue(request.arguments.contains("--all-architectures"))
                            XCTAssertTrue(request.arguments.contains("--check-notarization"))
                            XCTAssertTrue(request.arguments.contains { $0.contains("2DC432GLL2") && $0.hasSuffix(" and notarized") })
                        case gatekeeper:
                            XCTAssertEqual(request.arguments, ["--assess", "--type", "execute", "--ignore-cache", "--no-cache", "--raw", "--", url.path])
                        default:
                            XCTFail("Unexpected assessment subprocess")
                        }
                        return .init(status: command == rejected ? 3 : 0, output: command == gatekeeper ? approved : Data())
                    }
                    XCTAssertNil(rejected)
                } catch let error as InstallerError {
                    XCTAssertNotNil(rejected)
                    XCTAssertEqual(error, .codexSystemAssessmentFailed)
                }
                let expected = rejected.flatMap { path.firstIndex(of: $0) }.map { Array(path[...$0]) } ?? path
                XCTAssertEqual(events.values, expected)
            }
        }
    }

    func testCodexAssessmentRejectsEmptyDeniedOrOverriddenVerdictEvenWithZeroStatus() async throws {
        let fixture = try InstallerFixture(InstallerArchitecture.current)
        defer { fixture.remove() }
        let native = fixture.home.appendingPathComponent("codex")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/ls"), to: native)
        let invalid = [Data(), try Self.assessmentReport(verdict: false),
                       try Self.assessmentReport(verdict: true, source: "Developer ID"),
                       try Self.assessmentReport(verdict: true, overridden: true)]
        for report in invalid {
            do {
                try await InstallerValidation.assessCodexExecution(at: native, target: .standaloneCLI) { request in
                    .init(status: 0, output: request.executable.path == "/usr/sbin/spctl" ? report : Data())
                }
                XCTFail("Unapproved execution was accepted")
            } catch let error as InstallerError { XCTAssertEqual(error, .codexSystemAssessmentFailed) }
        }
    }

    func testCodexVersionIgnoresMetadataWithoutMatchingDeveloperIDSignature() throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        try fixture.makeApp("CodexCLI.app", identifier: "codex", executable: "codex")
        let app = fixture.home.appendingPathComponent("Applications/CodexCLI.app")
        let plist = app.appendingPathComponent("Contents/Info.plist")
        var metadata = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any])
        metadata["CFBundleShortVersionString"] = "0.174.0"
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0).write(to: plist)
        XCTAssertNil(InstallerValidation.codexCLIVersion(at: app))
        XCTAssertNil(InstallerValidation.codexCLIVersion(at: URL(fileURLWithPath: "/bin/ls")))
    }

    private static func assessmentReport(verdict: Bool, source: String = "Notarized Developer ID", overridden: Bool = false) throws -> Data {
        var authority: [String: Any] = ["assessment:authority:source": source]
        if overridden { authority["assessment:authority:override"] = "security disabled" }
        return try PropertyListSerialization.data(fromPropertyList: ["assessment:verdict": verdict, "assessment:authority": authority],
                                                  format: .xml, options: 0)
    }

    func testImageLayoutRejectsExtraPayloadsAndSymlinkApplications() throws {
        let mount = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let files = FileManager.default
        defer { try? files.removeItem(at: mount) }
        let app = mount.appendingPathComponent("ChatGPT.app", isDirectory: true)
        let shortcut = mount.appendingPathComponent("Applications")
        try files.createDirectory(at: app, withIntermediateDirectories: true)
        try files.createSymbolicLink(atPath: shortcut.path, withDestinationPath: "/Applications")
        XCTAssertEqual(try InstallerValidation.diskImageApp(at: mount).resolvingSymlinksInPath().path,
                       app.resolvingSymlinksInPath().path)

        let extra = mount.appendingPathComponent("Launcher.pkg")
        try Data([0]).write(to: extra)
        XCTAssertThrowsError(try InstallerValidation.diskImageApp(at: mount))
        try files.removeItem(at: extra)
        try files.removeItem(at: app)
        try files.createSymbolicLink(atPath: app.path, withDestinationPath: "/Applications/Fake.app")
        XCTAssertThrowsError(try InstallerValidation.diskImageApp(at: mount))
    }

    func testCodexIntelDiskImageAcceptsItsFinderBackgroundAsARegularFile() throws {
        let fixture = try InstallerFixture(.x86_64, temporaryDirectory: URL(fileURLWithPath: "/private/tmp"))
        defer { fixture.remove() }
        let mount = fixture.home.appendingPathComponent("image", isDirectory: true)
        try fixture.makeApp("ChatGPT.app", identifier: "com.openai.codex", in: mount)
        try FileManager.default.createSymbolicLink(atPath: mount.appendingPathComponent("Applications").path,
                                                   withDestinationPath: "/Applications")
        let background = mount.appendingPathComponent(".background.tiff")
        try Data([0x49, 0x49, 0x2a, 0]).write(to: background)
        XCTAssertEqual(try InstallerValidation.diskImageApp(at: mount).lastPathComponent, "ChatGPT.app")
        try FileManager.default.removeItem(at: background)
        try FileManager.default.createDirectory(at: background, withIntermediateDirectories: false)
        XCTAssertThrowsError(try InstallerValidation.diskImageApp(at: mount))
        try FileManager.default.removeItem(at: background)
        try FileManager.default.createSymbolicLink(at: background, withDestinationURL: mount.appendingPathComponent("ChatGPT.app"))
        XCTAssertThrowsError(try InstallerValidation.diskImageApp(at: mount))
    }

    func testImageValidationUsesReadOnlyMountAndAlwaysDetachesRejectedBundle() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let image = directory.appendingPathComponent("Codex.dmg")
        let mountPoint = directory.appendingPathComponent("inspection", isDirectory: true)
        let events = InstallerTrace<String>()
        var payload = Data(repeating: 0, count: 1024)
        payload.replaceSubrange(512..<516, with: Data("koly".utf8))
        try payload.write(to: image)

        do {
            try await InstallerValidation.diskImage(at: image, identity: .codexDesktop, architecture: .current) { invocation in
                switch invocation.arguments.first {
                case "attach":
                    events.append("attach")
                    XCTAssertEqual(invocation.executable.path, "/usr/bin/hdiutil")
                    for argument in ["-readonly", "-nobrowse", "-noautoopen", "-verify"] {
                        XCTAssertTrue(invocation.arguments.contains(argument))
                    }
                    let bundle = mountPoint.appendingPathComponent("Codex.app/Contents", isDirectory: true)
                    try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
                    let plist = try PropertyListSerialization.data(fromPropertyList: [
                        "CFBundleIdentifier": "com.openai.chat", "CFBundlePackageType": "APPL"
                    ], format: .xml, options: 0)
                    try plist.write(to: bundle.appendingPathComponent("Info.plist"))
                    let mounts = try PropertyListSerialization.data(fromPropertyList: [
                        "system-entities": [["mount-point": mountPoint.path]]
                    ], format: .xml, options: 0)
                    return InstallerProcess.Result(status: 0, output: mounts)
                case "detach":
                    events.append("detach")
                    XCTAssertEqual(invocation.arguments, ["detach", mountPoint.path, "-force"])
                    return InstallerProcess.Result(status: 0, output: Data())
                default:
                    XCTFail("Classic ChatGPT reached signing or launch")
                    return InstallerProcess.Result(status: 1, output: Data())
                }
            }
            XCTFail("Accepted the wrong product")
        } catch let error as InstallerError { XCTAssertEqual(error, .invalidSignature) }
        XCTAssertEqual(events.values, ["attach", "detach"])
    }

    func testClaudeImageRequiresExactDesktopBundleAndSignatureBeforeGatekeeper() async throws {
        let desktopID = "com.anthropic.claudefordesktop"
        for (identifier, trustedSignature) in [(desktopID, true), (desktopID, false),
                                                ("com.anthropic.claude-code", true), ("com.openai.codex", true)] {
            let fixture = try InstallerFixture()
            defer { fixture.remove() }
            let image = fixture.home.appendingPathComponent("Claude.dmg")
            let mount = fixture.home.appendingPathComponent("inspection", isDirectory: true)
            let app = mount.appendingPathComponent("Claude.app")
            let checked = InstallerTrace<String>()
            var payload = Data(repeating: 0, count: 1024)
            payload.replaceSubrange(512..<516, with: Data("koly".utf8))
            try payload.write(to: image)

            do {
                try await InstallerValidation.diskImage(at: image, identity: .claudeDesktop, architecture: .current) { request in
                    if request.arguments.first == "attach" {
                        checked.append("attach")
                        try fixture.makeApp("Claude.app", identifier: identifier, in: mount)
                        let binaries = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
                        try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: false)
                        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/ls"), to: binaries.appendingPathComponent("Codex"))
                        let plist = try PropertyListSerialization.data(fromPropertyList: [
                            "system-entities": [["mount-point": mount.path]]
                        ], format: .xml, options: 0)
                        return .init(status: 0, output: plist)
                    }
                    if request.arguments.first == "detach" {
                        checked.append("detach")
                        XCTAssertEqual(request.arguments, ["detach", mount.path, "-force"])
                        return .init(status: 0, output: Data())
                    }
                    let checkedPath = try XCTUnwrap(request.arguments.last)
                    XCTAssertEqual(URL(fileURLWithPath: checkedPath).resolvingSymlinksInPath().path,
                                   app.resolvingSymlinksInPath().path)
                    switch request.executable.path {
                    case "/usr/bin/codesign":
                        checked.append("codesign")
                        XCTAssertTrue(request.arguments.contains("--deep"))
                        let requirement = try XCTUnwrap(request.arguments.first(where: { $0.hasPrefix("-R=") }))
                        XCTAssertTrue(requirement.contains("certificate leaf[subject.OU] = \"Q6L2SF6YDW\""))
                        XCTAssertTrue(requirement.hasSuffix("(identifier \"com.anthropic.claudefordesktop\")"))
                        return .init(status: trustedSignature ? 0 : 1, output: Data())
                    case "/usr/sbin/spctl":
                        checked.append("gatekeeper")
                        return .init(status: 0, output: Data())
                    default:
                        XCTFail("Unexpected image validation command")
                        return .init(status: 1, output: Data())
                    }
                }
                XCTAssertEqual(identifier, desktopID)
                XCTAssertTrue(trustedSignature)
            } catch let error as InstallerError {
                XCTAssertFalse(identifier == desktopID && trustedSignature)
                XCTAssertEqual(error, .invalidSignature)
            }
            let validation = identifier == desktopID ? (trustedSignature ? ["codesign", "gatekeeper"] : ["codesign"]) : []
            XCTAssertEqual(checked.values, ["attach"] + validation + ["detach"])
        }
    }

    func testQuarantineMarksSyntheticArtifactForSystemAssessment() throws {
        var file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data([1, 2, 3]).write(to: file)
        let source = URL(string: "https://example.test/installer.dmg")!
        try InstallerValidation.quarantine(file, source: source)
        file.removeAllCachedResourceValues()
        let properties = try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        XCTAssertNotNil(properties)
    }

    func testProcessTimeoutAndCancellationStopTheChild() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let pidFile = directory.appendingPathComponent("pid")
        let script = #"printf '%s' "$$" > "$1"; exec /bin/sleep 30"#
        let environment = InstallerProcess.systemEnvironment.merging(["HOME": directory.path]) { _, value in value }
        let timeout = InstallerProcess(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script, "fixture", pidFile.path], environment: environment, timeout: 0.5)
        do {
            _ = try await timeout.run()
            XCTFail("Hanging process reached normal completion")
        } catch {}
        let firstPID = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8)))
        XCTAssertEqual(kill(firstPID, 0), -1)
        XCTAssertEqual(errno, ESRCH)

        try FileManager.default.removeItem(at: pidFile)
        var cancel = timeout
        cancel.timeout = 10
        let cancellable = cancel
        let task = Task { try await cancellable.run() }
        defer { task.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !FileManager.default.fileExists(atPath: pidFile.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        let secondPID = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8)))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(kill(secondPID, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testVersionParserRejectsExtraOutputAndUnexpectedTokens() {
        XCTAssertEqual(DesktopInstaller.claudeVersion(Data("2.1.337 (Claude Code)\r\n".utf8)), "2.1.337")
        for unsafe in ["2.1.337\nsk-synthetic", "sk-synthetic (Claude Code)", "echo 2.1.337 (Claude Code)",
                       "<html>maintenance</html>", "2.1.337 (Claude Code)\n2.1.337 (Claude Code)"] {
            XCTAssertNil(DesktopInstaller.claudeVersion(Data(unsafe.utf8)))
        }
    }
}
