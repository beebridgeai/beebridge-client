import Foundation
import XCTest
@testable import BeeBridgeDesktop

final class InstallerIntelTests: XCTestCase {
    func testDownloadsTargetTheHardwareWhenRunningNativelyOrUnderRosetta() async throws {
        let armProbe = InstallerProcess(executable: URL(fileURLWithPath: "/usr/bin/arch"),
                                        arguments: ["-arm64", "/usr/bin/true"], environment: InstallerProcess.systemEnvironment)
        let supportsARM = try await armProbe.run().status == 0
        XCTAssertEqual(InstallerArchitecture.current, supportsARM ? .arm64 : .x86_64)
        XCTAssertEqual(InstallerSources.codexImage(.current).url.lastPathComponent,
                       supportsARM ? "Codex.dmg" : "Codex-latest-x64.dmg")
    }

    func testIntelSelectsRunnableDesktopCopiesAndRechecksAReplacement() async throws {
        let fixture = try InstallerFixture(.x86_64, temporaryDirectory: URL(fileURLWithPath: "/private/tmp"))
        defer { fixture.remove() }
        let programs = try await buildPrograms(in: fixture.home)
        let first = fixture.home.appendingPathComponent("First/Applications")
        let second = fixture.home.appendingPathComponent("Applications")
        var dependencies = fixture.dependencies
        dependencies.applicationDirectories = [first]
        dependencies.validateCode = { app, identity, architecture, notarized, _ in
            try await InstallerValidation.code(at: app, identity: identity, architecture: architecture,
                                               requireNotarization: notarized) { request in
                XCTAssertEqual(request.executable.path, "/usr/bin/codesign")
                return .init(status: 0, output: Data())
            }
        }
        let opened = InstallerTrace<URL>()
        dependencies.openApplication = { opened.append($0) }
        let installer = DesktopInstaller(dependencies: dependencies)

        for tool in [ClientTool.claude, .codex] {
            let bundle = tool == .claude ? "Claude.app" : "Codex.app"
            let identifier = tool == .claude ? "com.anthropic.claudefordesktop" : "com.openai.codex"
            let app = first.appendingPathComponent(bundle)
            let other = second.appendingPathComponent(bundle)
            func detect() async -> InstallStatus {
                if tool == .claude { return await installer.detectClaudeApp() }
                return await installer.detectCodex().primary
            }
            func put(_ program: URL, in application: URL) throws {
                try fixture.makeApp(bundle, identifier: identifier, in: application.deletingLastPathComponent(), executable: "Tool")
                let binaries = application.appendingPathComponent("Contents/MacOS")
                try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
                let executable = binaries.appendingPathComponent("Tool")
                if FileManager.default.fileExists(atPath: executable.path) { try FileManager.default.removeItem(at: executable) }
                try FileManager.default.copyItem(at: program, to: executable)
            }

            try put(programs.arm, in: app)
            let mismatch = await detect()
            XCTAssertEqual(mismatch.state, .unverified)
            XCTAssertTrue(mismatch.detail.contains("Intel"), mismatch.detail)
            XCTAssertFalse(mismatch.canInstall)
            let identity: InstallerCodeIdentity = tool == .claude ? .claudeDesktop : .codexDesktop
            do {
                try await InstallerValidation.code(at: app, identity: identity, architecture: .x86_64) { _ in
                    .init(status: 1, output: Data())
                }
                XCTFail("Invalid publisher signature was accepted")
            } catch let error as InstallerError { XCTAssertEqual(error, .invalidSignature) }
            let previous = opened.values
            do {
                try await installer.preflightOpen(tool, context: .init())
                XCTFail("Incompatible desktop passed preflight")
            } catch { XCTAssertTrue(error.localizedDescription.contains("Intel")) }
            do {
                try await installer.open(tool, context: .init())
                XCTFail("Incompatible desktop was opened")
            } catch { XCTAssertTrue(error.localizedDescription.contains("Intel")) }
            XCTAssertEqual(opened.values, previous)

            try put(programs.universal, in: other)
            let withAlternative = await detect()
            XCTAssertTrue(withAlternative.installed)
            try await installer.open(tool, context: .init())
            XCTAssertEqual(opened.values.last?.path, InstallerCodexNPM.realURL(other)?.path)

            try FileManager.default.removeItem(at: other)
            try put(programs.intel, in: app)
            let replaced = await detect()
            XCTAssertTrue(replaced.installed)
            try await installer.open(tool, context: .init())
            XCTAssertEqual(opened.values.last?.path, InstallerCodexNPM.realURL(app)?.path)
        }
    }

    private func buildPrograms(in directory: URL) async throws -> (arm: URL, intel: URL, universal: URL) {
        let source = directory.appendingPathComponent("fixture.c")
        try Data("int main(void) { return 0; }\n".utf8).write(to: source)
        let universal = directory.appendingPathComponent("universal")
        let arm = directory.appendingPathComponent("arm64")
        let intel = directory.appendingPathComponent("x86_64")
        for arguments in [["clang", "-arch", "arm64", "-arch", "x86_64", "-mmacosx-version-min=14.0", source.path, "-o", universal.path],
                          ["lipo", universal.path, "-thin", "arm64", "-output", arm.path],
                          ["lipo", universal.path, "-thin", "x86_64", "-output", intel.path]] {
            let command = InstallerProcess(executable: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: arguments,
                                           environment: InstallerProcess.systemEnvironment)
            let result = try await command.run()
            XCTAssertEqual(result.status, 0, "Could not prepare Mach-O fixture using \(arguments[0])")
        }
        return (arm, intel, universal)
    }
}
