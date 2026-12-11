import AppKit
import CoreFoundation
import CoreServices
import CryptoKit
import Foundation
import Security

enum InstallerValidation {
    static func code(
        at url: URL,
        identity: InstallerCodeIdentity,
        architecture: InstallerArchitecture?,
        requireNotarization: Bool = false,
        run: @Sendable (InstallerProcess) async throws -> InstallerProcess.Result
    ) async throws {
        try Task.checkCancellation()
        let executable: URL
        if identity.isDesktopApp {
            guard let bundle = Bundle(url: url),
                  let identifier = bundle.bundleIdentifier, identity.identifiers.contains(identifier),
                  bundle.infoDictionary?["CFBundlePackageType"] as? String == "APPL", let main = bundle.executableURL else {
                throw InstallerError.invalidSignature
            }
            executable = main
        } else {
            executable = url
        }
        let slices = InstallerArchitecture.architectures(of: executable)
        guard !slices.isEmpty else { throw identity.isDesktopApp ? InstallerError.invalidSignature : .wrongArchitecture }
        let matches = architecture?.isIncluded(in: slices) ?? true
        if !identity.isDesktopApp && !matches { throw InstallerError.wrongArchitecture }
        let requirement = requireNotarization ? identity.requirement + " and notarized" : identity.requirement
        var arguments = ["--verify", "--strict", "--all-architectures", "-R=\(requirement)"]
        if requireNotarization { arguments.append("--check-notarization") }
        if identity.isDesktopApp { arguments.append("--deep") }
        arguments += ["--", url.path]
        let request = InstallerProcess(
            executable: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: arguments,
            environment: InstallerProcess.systemEnvironment,
            timeout: identity.isDesktopApp ? 120 : 30
        )
        guard try await run(request).status == 0 else { throw InstallerError.invalidSignature }
        // Only report an incompatible app after its publisher signature has been verified.
        guard matches else { throw InstallerError.wrongArchitecture }
    }

    // The Info.plist requirement binds this version to the verified code on every architecture.
    // Core Foundation reads the embedded Mach-O plist for a standalone CLI without loading it.
    static func codexCLIVersion(at url: URL) -> String? {
        let metadata = CFBundleCopyInfoDictionaryForURL(url as CFURL) as? [String: Any]
        guard let version = metadata?["CFBundleShortVersionString"] as? String,
              version.utf8.count <= 64,
              version.range(of: #"\A[0-9]{1,6}(?:\.[0-9]{1,6}){2}(?:-[a-z0-9]+(?:\.[a-z0-9]+)*)?\z"#,
                            options: .regularExpression) != nil else { return nil }
        let expression = InstallerCodeIdentity.codexCLI.requirement + " and info[CFBundleShortVersionString] = \"\(version)\""
        var requirement: SecRequirement?
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code, SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else { return nil }
        return version
    }

    enum CodexAssessmentTarget: Sendable, Equatable {
        case application(InstallerCodeIdentity), bundledCLI, standaloneCLI

        var usesAppBundle: Bool { self != .standaloneCLI }
    }

    static let gatekeeper = URL(fileURLWithPath: "/usr/sbin/spctl")
    static let assessmentVerdictKey = "assessment:verdict"
    static let assessmentSourceKey = "assessment:authority.assessment:authority:source"
    static let assessmentOverrideKey = "assessment:authority.assessment:authority:override"

    static func codexGatekeeperArguments(at url: URL) -> [String] {
        ["--assess", "--type", "execute", "--ignore-cache", "--no-cache", "--raw", "--", url.path]
    }

    static func assessCodexExecution(
        at url: URL, target: CodexAssessmentTarget,
        run: @Sendable (InstallerProcess) async throws -> InstallerProcess.Result
    ) async throws {
        try Task.checkCancellation()
        do {
            if target.usesAppBundle {
                // On macOS 14+, distribution checks Gatekeeper and XProtect for an app bundle.
                let policy = InstallerProcess(executable: URL(fileURLWithPath: "/usr/bin/syspolicy_check"),
                                              arguments: ["distribution", url.path],
                                              environment: InstallerProcess.systemEnvironment, timeout: 120)
                guard try await run(policy).status == 0 else { throw InstallerError.codexSystemAssessmentFailed }
            }
            // Explicitly validate the current notarization ticket for this signed code. This
            // is essential for bare Mach-O files, which have no app-bundle assessment target.
            let identity: InstallerCodeIdentity
            if case .application(let appIdentity) = target { identity = appIdentity }
            else { identity = .codexCLI }
            try await code(at: url, identity: identity, architecture: nil, requireNotarization: true, run: run)
            let request = InstallerProcess(
                executable: gatekeeper, arguments: codexGatekeeperArguments(at: url),
                environment: InstallerProcess.systemEnvironment, timeout: 60, outputLimit: 16 * 1024
            )
            let assessment = try await run(request)
            try Task.checkCancellation()
            guard assessment.status == 0,
                  assessment.output.count <= request.outputLimit,
                  let report = try PropertyListSerialization.propertyList(from: assessment.output, format: nil) as? [String: Any],
                  let verdict = report[assessmentVerdictKey] as? NSNumber,
                  CFGetTypeID(verdict) == CFBooleanGetTypeID(), verdict.boolValue,
                  let authority = report["assessment:authority"] as? [String: Any],
                  authority["assessment:authority:source"] as? String == "Notarized Developer ID",
                  authority["assessment:authority:override"] == nil else {
                throw InstallerError.codexSystemAssessmentFailed
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw InstallerError.codexSystemAssessmentFailed
        }
    }

    static func diskImage(
        at url: URL,
        identity: InstallerCodeIdentity,
        architecture: InstallerArchitecture,
        run: @escaping @Sendable (InstallerProcess) async throws -> InstallerProcess.Result
    ) async throws {
        try Task.checkCancellation()
        guard identity.isDesktopApp else { throw InstallerError.invalidSignature }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        guard size > 512 else { throw InstallerError.invalidPackage }
        try file.seek(toOffset: size - 512)
        guard try file.read(upToCount: 4) == Data("koly".utf8) else { throw InstallerError.invalidPackage }

        let mountPoint = url.deletingLastPathComponent().appendingPathComponent("inspection", isDirectory: true)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: false)
        let hdiutil = URL(fileURLWithPath: "/usr/bin/hdiutil")
        let attach = InstallerProcess(
            executable: hdiutil,
            arguments: ["attach", url.path, "-readonly", "-nobrowse", "-noautoopen", "-noautofsck", "-verify",
                        "-mount", "required", "-mountpoint", mountPoint.path, "-plist"],
            environment: InstallerProcess.systemEnvironment,
            timeout: 180,
            outputLimit: 64 * 1024
        )
        let detach = InstallerProcess(
            executable: hdiutil,
            arguments: ["detach", mountPoint.path, "-force"],
            environment: InstallerProcess.systemEnvironment
        )

        do {
            let contents = try await run(attach)
            guard contents.status == 0, mountsOnly(contents.output, at: mountPoint) else {
                throw InstallerError.invalidPackage
            }
            let app = try diskImageApp(at: mountPoint)
            try await code(at: app, identity: identity, architecture: architecture, run: run)
            if identity == .codexDesktop || identity == .codexDesktopBeta {
                try await assessCodexExecution(at: app, target: .application(identity), run: run)
            } else {
                let gatekeeper = InstallerProcess(
                    executable: URL(fileURLWithPath: "/usr/sbin/spctl"),
                    arguments: ["--assess", "--type", "execute", "--", app.path],
                    environment: InstallerProcess.systemEnvironment,
                    timeout: 60
                )
                guard try await run(gatekeeper).status == 0 else { throw InstallerError.invalidSignature }
            }
            guard try await run(detach).status == 0 else { throw InstallerError.invalidPackage }
        } catch {
            // hdiutil may have attached the image before its task was cancelled or its output was read.
            await Task.detached { _ = try? await run(detach) }.value
            throw error
        }
    }

    static func diskImageApp(at mountPoint: URL) throws -> URL {
        let finderFiles: Set<String> = [".DS_Store", ".background", ".VolumeIcon.icns", ".fseventsd"]
        let files = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let urls = try files.contentsOfDirectory(at: mountPoint, includingPropertiesForKeys: Array(keys))
        var application: URL?
        for url in urls {
            let name = url.lastPathComponent
            let values = try url.resourceValues(forKeys: keys)
            if name == "Applications", values.isSymbolicLink == true,
               try files.destinationOfSymbolicLink(atPath: url.path) == "/Applications" { continue }
            guard values.isSymbolicLink == false else { throw InstallerError.invalidPackage }
            if finderFiles.contains(name) || (name == ".background.tiff" && values.isRegularFile == true) { continue }
            guard application == nil, values.isDirectory == true, url.pathExtension.lowercased() == "app" else {
                throw InstallerError.invalidPackage
            }
            application = url
        }
        guard let application else { throw InstallerError.invalidPackage }
        return application
    }

    private static func mountsOnly(_ result: Data, at mountPoint: URL) -> Bool {
        guard let plist = try? PropertyListSerialization.propertyList(from: result, format: nil),
              let image = plist as? [String: Any],
              let entities = image["system-entities"] as? [[String: Any]],
              let mount = entities.compactMap({ $0["mount-point"] as? String }).onlyElement else { return false }
        return URL(fileURLWithPath: mount).resolvingSymlinksInPath().path
            == mountPoint.resolvingSymlinksInPath().path
    }

    static func matchesHash(_ url: URL, hex: String) throws -> Bool {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try sha256(file) == hex
    }

    static func sha256(_ file: FileHandle) throws -> String {
        var sha256 = SHA256()
        while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            sha256.update(data: data)
        }
        return sha256.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func quarantine(_ destination: URL, source: URL) throws {
        var destination = destination
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
            kLSQuarantineAgentNameKey as String: "BeeBridge",
            kLSQuarantineOriginURLKey as String: source
        ]
        try destination.setResourceValues(values)
    }
}

private extension Array {
    var onlyElement: Element? { count == 1 ? first : nil }
}
