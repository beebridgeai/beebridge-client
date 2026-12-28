import AppKit
import CryptoKit
import Foundation

extension ClientRelease {
    var download: InstallerDownload {
        InstallerDownload(url: url, contentTypes: ["application/octet-stream", "application/x-apple-diskimage"],
                          byteLimit: size, exactSize: size, redirectTarget: { components in
            components.host == "release-assets.githubusercontent.com"
                && components.percentEncodedPath.hasPrefix("/github-production-release-asset/")
        }, allowsSignedRedirectQuery: true)
    }
}

enum ClientUpdateInstaller {
    enum Failure: Error { case location, verification, install, rollback }

    static func prepare(_ release: ClientRelease, destination: URL,
                        progress: @escaping @Sendable (InstallerDownloadProgress) -> Void) async throws -> URL {
        let fm = FileManager.default
        let team = try CredentialHelper.runningReleaseTeam()
        guard destination.lastPathComponent == "BeeBridge.app",
              destination.path == destination.resolvingSymlinksInPath().path,
              fm.isWritableFile(atPath: destination.deletingLastPathComponent().path),
              let current = ClientVersion.read(.main), release.version > current else { throw Failure.location }
        let scratch = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                 appropriateFor: destination, create: true)
        let image = scratch.appendingPathComponent(release.fileName)
        let staged = scratch.appendingPathComponent("BeeBridge.app")
        var ready = false
        defer {
            let volume = scratch.appendingPathComponent("volume")
            if !ready, (try? volume.resourceValues(forKeys: [.isVolumeKey]).isVolume) != true {
                try? fm.removeItem(at: scratch)
            }
        }
        try await InstallerTransport.download(release.download, to: image, progress: progress)
        let bytes = try Data(contentsOf: image, options: .mappedIfSafe)
        guard SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == release.sha256 else {
            throw Failure.verification
        }

        // Authenticate the image before mounting it. Only accept the running app's Developer ID.
        let publisher = #"anchor apple generic and certificate leaf[subject.OU] = "\#(team)" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"#
        let imageRule = publisher + #" and identifier "com.beeaicloud.BeeBridge.DiskImage""#
        try await run("/usr/bin/codesign", ["--verify", "--strict", "-R", "=" + imageRule, image.path])
        try await run("/usr/bin/hdiutil", ["verify", image.path, "-quiet"])
        try await run("/usr/sbin/spctl", ["--assess", "--type", "open", "--context", "context:primary-signature", image.path])
        try await extract(image: image, to: staged, scratch: scratch)
        let appRule = publisher + #" and identifier "com.beeaicloud.BeeBridge" and notarized"#
        try await run("/usr/bin/codesign", ["--verify", "--strict", "--deep", "--all-architectures",
                                         "-R", "=" + appRule, staged.path])
        try await run("/usr/sbin/spctl", ["--assess", "--type", "execute", staged.path])
        func universal(_ url: URL) -> Bool {
            let slices = InstallerArchitecture.architectures(of: url)
            return InstallerArchitecture.allCases.allSatisfy { $0.isIncluded(in: slices) }
        }
        let helper = staged.appendingPathComponent("Contents/Helpers/BeeBridgeCredential")
        guard let bundle = Bundle(url: staged), bundle.bundleIdentifier == "com.beeaicloud.BeeBridge",
              ClientVersion.read(bundle) == release.version, let executable = bundle.executableURL,
              universal(executable), universal(helper) else { throw Failure.verification }
        _ = try CredentialHelper().verify(helper)
        try Task.checkCancellation()
        ready = true
        return staged
    }

    private static func run(_ path: String, _ args: [String]) async throws {
        let result = try await InstallerProcess(executable: URL(fileURLWithPath: path), arguments: args,
                                                environment: InstallerProcess.systemEnvironment, timeout: 120).run()
        guard result.status == 0 else { throw Failure.verification }
    }

    private static func extract(image: URL, to staged: URL, scratch: URL) async throws {
        let mount = scratch.appendingPathComponent("volume")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
        let tool = "/usr/bin/hdiutil"
        // Detach even when the caller cancelled. Never delete the contents of a live mount.
        do {
            try await run(tool, ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image.path])
            let app = mount.appendingPathComponent("BeeBridge.app")
            guard try app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { throw Failure.verification }
            try await run("/usr/bin/ditto", [app.path, staged.path])
        } catch {
            _ = await Task.detached { try? await run(tool, ["detach", mount.path]) }.value
            throw error
        }
        try await Task.detached { try await run(tool, ["detach", mount.path]) }.value
    }

    // Both paths are on the same volume. The previous bundle stays intact until launch succeeds.
    @MainActor static func install(_ staged: URL, to destination: URL) async throws {
        func swap() -> Bool { renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) == 0 }
        guard swap() else { throw Failure.install }
        do {
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            let running = try await NSWorkspace.shared.openApplication(at: destination, configuration: config)
            guard running.processIdentifier != ProcessInfo.processInfo.processIdentifier, !running.isTerminated
            else { throw Failure.install }
        } catch {
            guard swap() else { throw Failure.rollback }
            throw error
        }
        try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
        NSApp.terminate(nil)
    }
}
