import Darwin
import Foundation
#if SWIFT_PACKAGE
import CredentialVault
#endif

enum InstallerOpenError: Error, LocalizedError, Equatable, Sendable {
    case missingCodexCLI, unverifiedCodexCLI, missingClaudeCLI, missing(ClientTool), unverified(ClientTool), applicationFailed, claudeApplicationFailed, terminalFailed(ClientTool)
    case codexSystemAssessmentFailed, incompatibleIntelApp
    case invalidConfigDirectory, invalidProjectDirectory, invalidProfile, codexContextRequiresCLI

    var errorDescription: String? {
        switch self {
        case .incompatibleIntelApp: return "这份应用无法在 Intel Mac 上运行，请安装 Intel 或通用版本。"
        case .missingCodexCLI: return "未找到可用的 Codex CLI。请按 OpenAI 官方 CLI 指南安装（npm install -g @openai/codex）后重新检测。"
        case .unverifiedCodexCLI: return "无法核验 Codex CLI。请检查安装，或按 OpenAI 官方 CLI 指南重新安装。"
        case .missingClaudeCLI: return "未找到 Claude Code CLI。请安装后重新检测。"
        case .missing(.claude): return "未找到 Claude 桌面端。请安装后重新检测。"
        case .unverified(.claude): return "无法核验 Claude 桌面端。请检查安装后重新检测。"
        case .missing(.codex): return "未找到 Codex 桌面端。请安装后重新检测。"
        case .unverified(.codex): return "无法核验 Codex 的安装。请从 OpenAI 官方来源更新或重新安装后重试。"
        case .applicationFailed: return "无法打开 Codex 桌面端。请从 OpenAI 官方下载页更新或重新安装后重试。"
        case .codexSystemAssessmentFailed: return "macOS 未批准打开此 Codex 安装。请从 OpenAI 官方下载页或按官方 CLI 指南更新或重新安装后重试。"
        case .claudeApplicationFailed: return "无法打开 Claude 桌面端。请检查应用后重试。"
        case .terminalFailed(let tool): return "无法在终端打开 \(tool.name)。请检查终端和工具安装后重试。"
        case .invalidConfigDirectory: return "用户配置目录不存在或无法访问。请重新选择配置目录。"
        case .invalidProjectDirectory: return "工作目录不存在或无法访问。请重新选择项目目录。"
        case .invalidProfile: return "请选择有效的 Codex Profile 名称。"
        case .codexContextRequiresCLI: return "当前 Codex 桌面端无法按此上下文打开。请使用「在终端中打开」，或调整配置位置后重试。"
        }
    }
}

struct InstallerVerifiedPath {
    let url: URL
    let isApplication: Bool
    let codeIdentity: InstallerCodeIdentity?
    let enclosingApplications: [InstallerVerifiedPath]
    private let identity: FileIdentity
    private let bundleFiles: [URL: FileIdentity]

    init?(_ url: URL, isApplication: Bool = false, codeIdentity: InstallerCodeIdentity? = nil,
          enclosingApplications: [InstallerVerifiedPath] = [], applicationExecutable: URL? = nil) {
        guard let identity = Self.identity(at: url),
              identity.mode & S_IFMT == (isApplication ? S_IFDIR : S_IFREG),
              isApplication || FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        self.url = url
        self.isApplication = isApplication
        self.codeIdentity = codeIdentity
        self.enclosingApplications = enclosingApplications
        self.identity = identity
        var bundleFiles: [URL: FileIdentity] = [:]
        if isApplication, codeIdentity != nil {
            let plist = url.appendingPathComponent("Contents/Info.plist")
            guard let metadata = Self.identity(at: plist), metadata.mode & S_IFMT == S_IFREG else { return nil }
            bundleFiles[plist] = metadata
            if let applicationExecutable {
                // Bundle may abbreviate a verified /private/tmp or /private/var parent. Keep
                // the executable's relative path intact so links inside the bundle stay rejected.
                let prefix = url.resolvingSymlinksInPath().path + "/"
                let path = applicationExecutable.path
                let executable: URL
                if path.hasPrefix(prefix) {
                    executable = url.appendingPathComponent(String(path.dropFirst(prefix.count)))
                } else {
                    executable = applicationExecutable
                }
                guard let main = InstallerVerifiedPath(executable), main.isCurrent else { return nil }
                bundleFiles[main.url] = main.identity
            }
        }
        self.bundleFiles = bundleFiles
    }

    var isCurrent: Bool {
        Self.isCurrent(url, identity) && enclosingApplications.allSatisfy(\.isCurrent)
            && bundleFiles.allSatisfy { Self.isCurrent($0.key, $0.value) }
    }

    private static func isCurrent(_ url: URL, _ identity: FileIdentity) -> Bool {
        InstallerCodexNPM.realURL(url)?.path == url.path && Self.identity(at: url) == identity
    }

    var cliApplication: URL? {
        guard let app = enclosingApplications.last, app.codeIdentity == .codexCLI else { return nil }
        return app.url
    }

    // An app bundle covers its main executable. Flat resources also need assessment as bare Mach-O.
    var codexAssessmentTargets: [InstallerVerifiedPath] {
        cliApplication == nil ? enclosingApplications + [self] : enclosingApplications
    }

    func checksum() throws -> String {
        try Task.checkCancellation()
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw InstallerError.unverifiedInstallation }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, FileIdentity(info) == identity else { throw InstallerError.unverifiedInstallation }
        let digest = try InstallerValidation.sha256(file)
        guard isCurrent else { throw InstallerError.unverifiedInstallation }
        return digest
    }

    private static func identity(at url: URL) -> FileIdentity? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? FileIdentity(info) : nil
    }

    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanos: Int
        let changedSeconds: Int
        let changedNanos: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            mode = info.st_mode
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanos = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
        }
    }
}

struct InstallerLaunchContext {
    private let home: String
    private let projectDirectory: String?
    private let configDirectory: String?
    private let configVariable: String
    private let profile: String?

    var requiresCLI: Bool { configDirectory != nil || profile != nil }
    var projectURL: URL? { projectDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) } }

    init(_ tool: ClientTool, context: DesktopToolContext, dependencies: InstallerDependencies) throws {
        let policy = RoutePolicy(tool: tool)
        configVariable = policy.rootVariable
        home = InstallerCodexNPM.realURL(dependencies.home)?.path ?? dependencies.home.path
        let requestedConfig = context.configDirectory.isEmpty ? dependencies.environment[policy.rootVariable] ?? "" : context.configDirectory
        configDirectory = try Self.directory(requestedConfig, error: .invalidConfigDirectory)
        projectDirectory = try Self.directory(context.projectDirectory, error: .invalidProjectDirectory)
        let name = tool == .codex && context.profile.isEmpty ? dependencies.environment["CODEX_PROFILE"] ?? "" : context.profile
        if !name.isEmpty {
            guard tool == .codex, name.utf8.count <= 256,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw InstallerOpenError.invalidProfile
            }
        }
        profile = name.isEmpty ? nil : name
    }

    private static func directory(_ path: String, error: InstallerOpenError) throws -> String? {
        guard !path.isEmpty else { return nil }
        if let directory = try? RouteDirectory.open(path) { return directory.path }
        throw error
    }

    func writeCommand(executable: URL, checksum: String, in directory: URL, codexAssessmentURLs: [URL] = []) throws -> URL {
        guard let staging = try RouteDirectory.open(directory.path, privateMode: true) else {
            throw InstallerError.preparationFailed
        }
        let command = URL(fileURLWithPath: staging.path, isDirectory: true).appendingPathComponent("Open.command")
        let cwd = Self.quote(projectDirectory ?? home)
        let arguments = profile.map { " " + Self.quote("--profile=" + $0) } ?? ""
        let configure = configDirectory.map { path in
            #"""
            if ! (cd -P -- \#(Self.quote(path)) 2>/dev/null && [ "$PWD" = \#(Self.quote(path)) ]); then
              printf '%s\n' '用户配置目录已变化或无法访问。请返回蜂桥重新选择配置目录。' >&2
              exit 1
            fi
            export \#(configVariable)=\#(Self.quote(path))
            """#
        } ?? "unset " + configVariable
        let clearProfile = configVariable == "CODEX_HOME" ? "unset CODEX_PROFILE" : ""
        // Terminal may open the wrapper later. Recheck the original code's policy before exec.
        let recheck = codexAssessmentURLs.map { target in
            let assess = InstallerValidation.codexGatekeeperArguments(at: target).map(Self.quote).joined(separator: " ")
            return #"""
            if ! report=$(/usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C \#(InstallerValidation.gatekeeper.path) \#(assess) 2>/dev/null) ||
               ! printf '%s' "$report" | /usr/bin/plutil -extract '\#(InstallerValidation.assessmentVerdictKey)' raw -expect bool -o - - 2>/dev/null | /usr/bin/grep -Fxq true ||
               ! printf '%s' "$report" | /usr/bin/plutil -extract '\#(InstallerValidation.assessmentSourceKey)' raw -expect string -o - - 2>/dev/null | /usr/bin/grep -Fxq 'Notarized Developer ID' ||
               printf '%s' "$report" | /usr/bin/plutil -type '\#(InstallerValidation.assessmentOverrideKey)' - 2>/dev/null | /usr/bin/grep -q .; then
              printf '%s\n' '\#(InstallerOpenError.codexSystemAssessmentFailed.localizedDescription)' >&2
              exit 1
            fi
            """#
        }.joined(separator: "\n")
        let script = #"""
        #!/bin/sh
        set -eu
        /bin/rm -f -- \#(Self.quote(command.path)) 2>/dev/null || true
        /bin/rmdir -- \#(Self.quote(staging.path)) 2>/dev/null || true
        executable=\#(Self.quote(executable.path))
        cwd=\#(cwd)
        if ! cd -P -- "$cwd" 2>/dev/null || [ "$PWD" != "$cwd" ]; then
          printf '%s\n' '工作目录已变化或无法访问。请返回蜂桥重新选择项目目录。' >&2
          exit 1
        fi
        \#(configure)
        \#(clearProfile)
        \#(recheck)
        if [ ! -f "$executable" ] || [ ! -x "$executable" ] || [ -L "$executable" ] ||
           ! digest=$(/usr/bin/env -i PATH=/usr/bin:/bin /usr/bin/shasum -a 256 2>/dev/null < "$executable") ||
           [ "${digest%% *}" != '\#(checksum)' ]; then
          printf '%s\n' '工具程序已变化或无法核验。请返回蜂桥重新检测。' >&2
          exit 1
        fi
        exec "$executable"\#(arguments)
        """#
        try Data((script + "\n").utf8).write(to: command, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
        return command
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
