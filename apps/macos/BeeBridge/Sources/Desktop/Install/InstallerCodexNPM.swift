import CryptoKit
import Darwin
import Foundation

/// Matches package files as data. Only the verified native payload can become a process target.
struct InstallerCodexNPM: Sendable {
    enum Layout: Sendable {
        case legacyVendor, vendor, transitional, modern

        var binaryDirectories: [String] {
            switch self {
            case .legacyVendor, .vendor: return ["codex"]
            case .transitional: return ["bin", "codex"]
            case .modern: return ["bin"]
            }
        }
    }

    struct NativeCLI: Equatable {
        let executable: URL
        let version: String
    }

    // SHA-256 of the published bin/codex.js bytes, never of a local user-supplied script.
    // Source: github.com/openai/codex/blob/rust-v<VERSION>/codex-cli/bin/codex.js
    // The same entrypoint is used by multiple releases. An unknown revision needs verification.
    var launcherLayouts: [String: Layout] = [
        "a4c15c85742dfb9e7e984716117cab4033ee6a5d4d3e0f30259ba35c8a7b2ff4": .legacyVendor, // 0.72
        "69b5cbe73a947e9532b1be337e27a1988bfba98a77148f8a96804fdfbf7a6903": .legacyVendor, // 0.98
        "baefc109b871e73a7bab298ee19b8bf73c8b647c4f8649a9794fc5db01db17b9": .vendor,       // 0.115
        "7106921154740a91fc4c1b343109b4a067b1100afdaa85a367faed7c9be9c216": .vendor,       // 0.131
        "aa3c64b122c9d06bf48eaf988f5970aa69556d69506c3118cf07d10b2401b48a": .transitional, // 0.135
        "d3be844c45c4fd89392536e56e1010963f94785592596b50cd0c45bb8a341406": .modern,       // 0.140
        "134063e133f0b4244fa3b251acf973d4fe4b4aeeacbdc135211bf480f59f1477": .modern,       // 0.150
        "61b0194f3bb6534439c8d26a3ed57d0805f84b884588b761795323eeb92fcf70": .modern,       // 0.160
        "e14fc83739c13c1074b12bd1acce4010c893c7f6fbfc1593b4a31d74cabb57af": .modern,       // 0.170
        "0e0c66f50074965a40cbd12f625b0a35963baf41bbd8c201a93e32fddbe2e073": .modern,       // 0.173
        "2df5872e22d0da48d1a4bcc4791ce30ae7e00f9b9214b2dd261ba6d9baae590b": .modern        // 0.174
    ]

    static func packageRoot(for launcher: URL) -> URL? {
        guard launcher.pathComponents.suffix(5).elementsEqual(["node_modules", "@openai", "codex", "bin", "codex.js"]) else {
            return nil
        }
        return launcher.deletingLastPathComponent().deletingLastPathComponent()
    }

    static func packageRoot(forNativeCLI executable: URL) -> URL? {
        let components = executable.pathComponents
        guard let package = components.indices.dropFirst(2).last(where: { index in
            components[index] == "codex" && components[index - 1] == "@openai" && components[index - 2] == "node_modules"
        }) else { return nil }
        return URL(fileURLWithPath: NSString.path(withComponents: Array(components.prefix(package + 1))), isDirectory: true)
    }

    static func permittedPackageRoot(_ url: URL, prefixes: [[String]]) -> URL? {
        guard let physical = realURL(url) else { return nil }
        let parts = physical.pathComponents
        guard parts.suffix(3).elementsEqual(["node_modules", "@openai", "codex"]),
              prefixes.contains(where: { parts.starts(with: $0) }) else { return nil }
        return physical
    }

    // This includes npm's usual user prefixes and active version-manager prefixes exposed in PATH.
    // Inspect exact filenames in these locations without enumerating HOME or invoking a shell.
    static func binDirectories(home: URL, path: String) -> [URL] {
        guard let physicalHome = realURL(home) else { return [] }
        let homeParts = physicalHome.pathComponents
        let fixed = [".npm-global/bin", ".npm/bin", ".nvm/current/bin"]
        let candidates = fixed.map { physicalHome.appendingPathComponent($0) } + path
            .split(separator: ":", maxSplits: 64).prefix(64).filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: String($0), isDirectory: true) }
        var seen = Set<String>()
        return candidates.compactMap { candidate in
            let bin: URL
            if let resolved = realURL(candidate) {
                bin = resolved
            } else {
                // A partial npm install can have package.json before npm has created its bin directory.
                guard candidate.lastPathComponent == "bin", !entryExists(candidate),
                      let parent = realURL(candidate.deletingLastPathComponent()) else { return nil }
                bin = parent.appendingPathComponent("bin", isDirectory: true)
            }
            let parts = bin.pathComponents
            guard parts.starts(with: homeParts) else { return nil }
            let relative = Array(parts.dropFirst(homeParts.count))
            let isVersionBin = relative.count == 5 && relative.last == "bin" &&
                (relative.starts(with: [".nvm", "versions", "node"]) || relative.starts(with: [".asdf", "installs", "nodejs"])) &&
                relative[3].range(of: #"\Av?[0-9]+(?:\.[0-9]+){1,2}\z"#, options: .regularExpression) != nil
            guard fixed.contains(relative.joined(separator: "/")) || isVersionBin,
                  seen.insert(bin.path).inserted else { return nil }
            return bin
        }
    }

    // realpath preserves physical ancestry across /tmp, /var and user-created symlinks.
    static func realURL(_ url: URL) -> URL? {
        guard let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        return URL(fileURLWithFileSystemRepresentation: resolved, isDirectory: false, relativeTo: nil)
    }

    func locate(in root: URL, architecture: InstallerArchitecture) throws -> NativeCLI {
        let manifest = try readManifest(in: root)
        guard manifest.name == "@openai/codex", let entry = manifest.bin?["codex"],
              ["bin/codex.js", "./bin/codex.js"].contains(entry),
              manifest.version.range(of: #"\A[0-9]{1,6}(?:\.[0-9]{1,6}){2}(?:-[a-z0-9]+(?:\.[a-z0-9]+)*)?\z"#,
                                     options: .regularExpression) != nil, manifest.version.utf8.count <= 64 else {
            throw InstallerError.unverifiedInstallation
        }
        let launcher = try file(in: root, relativePath: "bin/codex.js")
        guard FileManager.default.isExecutableFile(atPath: launcher.path) else { throw InstallerError.unverifiedInstallation }
        let bytes = try readBounded(launcher)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard let layout = launcherLayouts[digest] else { throw InstallerError.unverifiedInstallation }

        let cpu = architecture == .arm64 ? "arm64" : "x64"
        let triple = architecture == .arm64 ? "aarch64-apple-darwin" : "x86_64-apple-darwin"
        var vendorOwner = root
        if layout != .legacyVendor {
            let alias = "@openai/codex-darwin-\(cpu)"
            let platformVersion = manifest.version + "-darwin-" + cpu
            let candidates = [root.appendingPathComponent("node_modules/" + alias),
                              root.deletingLastPathComponent().appendingPathComponent("codex-darwin-" + cpu)]
            if let platform = candidates.first(where: { Self.entryExists($0) }) {
                // npm installs an aliased @openai/codex release inside the architecture-specific directory.
                guard Self.realURL(platform)?.path == platform.path,
                      manifest.optionalDependencies?[alias] == "npm:@openai/codex@" + platformVersion else {
                    throw InstallerError.unverifiedInstallation
                }
                let native = try readManifest(in: platform)
                guard native.name == "@openai/codex", native.version == platformVersion,
                      native.os == ["darwin"], native.cpu == [cpu] else { throw InstallerError.unverifiedInstallation }
                vendorOwner = platform
            }
        }
        for directory in layout.binaryDirectories {
            let relative = "vendor/\(triple)/\(directory)/codex"
            guard Self.entryExists(vendorOwner.appendingPathComponent(relative)) else { continue }
            let binary = try file(in: vendorOwner, relativePath: relative)
            guard FileManager.default.isExecutableFile(atPath: binary.path),
                  let size = try binary.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  (1...1_073_741_824).contains(size) else { throw InstallerError.unverifiedInstallation }
            return NativeCLI(executable: binary, version: manifest.version)
        }
        throw InstallerError.unverifiedInstallation
    }

    static func entryExists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private func file(in root: URL, relativePath: String) throws -> URL {
        let url = root.appendingPathComponent(relativePath)
        guard Self.realURL(url)?.path == url.path,
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw InstallerError.unverifiedInstallation
        }
        return url
    }

    private func readManifest(in root: URL) throws -> PackageManifest {
        let path = try file(in: root, relativePath: "package.json")
        return try JSONDecoder().decode(PackageManifest.self, from: readBounded(path))
    }

    private func readBounded(_ url: URL) throws -> Data {
        let limit = 128 * 1024
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw InstallerError.unverifiedInstallation }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit,
              let data = try handle.read(upToCount: limit + 1), data.count <= limit else {
            throw InstallerError.unverifiedInstallation
        }
        return data
    }

    private struct PackageManifest: Decodable {
        let name: String
        let version: String
        let bin: [String: String]?
        let optionalDependencies: [String: String]?
        let os: [String]?
        let cpu: [String]?
    }
}
