import AppKit
import CoreFoundation
import CoreServices
import Foundation
#if SWIFT_PACKAGE
import CredentialVault
#endif

struct InstallStatus: Equatable, Sendable {
    enum State: Equatable, Sendable { case missing, verified, unverified }

    let state: State
    let detail: String
    var installed: Bool { state == .verified }
    var canInstall: Bool { state == .missing }

    init(state: State, detail: String) {
        self.state = state
        self.detail = detail
    }

    init(installed: Bool, detail: String) {
        self.init(state: installed ? .verified : .missing, detail: detail)
    }
}

struct InstallProgress: Equatable, Sendable {
    enum Stage: Equatable, Sendable { case preparing, downloading, verifying, opening }

    let stage: Stage
    let detail: String
    var download: InstallerDownloadProgress? = nil
}

enum InstallerError: Error, LocalizedError, Equatable, Sendable {
    case alreadyPreparing, alreadyAvailable, unverifiedInstallation, serviceUnavailable, invalidDownload, invalidManifest
    case invalidPackage, invalidSignature, wrongArchitecture, launchFailed, preparationFailed, codexSystemAssessmentFailed

    var errorDescription: String? {
        switch self {
        case .alreadyPreparing: return "正在准备此工具的安装程序。"
        case .alreadyAvailable: return "已检测到可用的安装，请重新检测。"
        case .unverifiedInstallation: return "检测到现有安装，但未能验证。请检查安装后重新检测。"
        case .serviceUnavailable: return "无法连接官方安装服务。请重试或通过官方页面安装。"
        case .invalidDownload: return "下载来源、响应或文件大小校验失败。请通过官方页面安装。"
        case .invalidManifest: return "无法验证官方发布信息。请通过官方页面安装。"
        case .invalidPackage: return "安装包内容验证失败。请通过官方页面安装。"
        case .invalidSignature: return "无法验证安装包的开发者签名。请通过官方页面安装。"
        case .codexSystemAssessmentFailed: return "macOS 未批准此 Codex 安装包。请从 OpenAI 官方下载页获取最新版。"
        case .wrongArchitecture: return "安装包与这台 Mac 的芯片架构不匹配。请通过官方页面选择适用版本。"
        case .launchFailed: return "无法打开系统安装程序。请通过官方页面安装。"
        case .preparationFailed: return "无法准备安装程序。请重试或通过官方页面安装。"
        }
    }
}

enum InstallerHandoff: Sendable {
    case diskImage, terminal

    var applicationURL: URL {
        let path: String
        switch self {
        case .diskImage: path = "/System/Library/CoreServices/DiskImageMounter.app"
        case .terminal: path = "/System/Applications/Utilities/Terminal.app"
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    @MainActor
    func open(_ url: URL) async throws {
        try Task.checkCancellation()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.promptsUserIfNeeded = true
        _ = try await NSWorkspace.shared.open([url], withApplicationAt: applicationURL, configuration: configuration)
    }
}

struct InstallerDependencies: Sendable {
    let home: URL
    let staging: URL
    let architecture: InstallerArchitecture
    var applicationDirectories = [URL(fileURLWithPath: "/Applications", isDirectory: true)]
    var systemBinDirectories = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"].map { URL(fileURLWithPath: $0) }
    var processPath = ""
    var codexNPM = InstallerCodexNPM()
    var codexCLIVersion: @Sendable (URL) -> String? = { InstallerValidation.codexCLIVersion(at: $0) }
    var registeredApplications: @MainActor @Sendable (String) -> [URL] = {
        NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0)
    }
    var download: @Sendable (InstallerDownload, URL, @escaping @Sendable (InstallerDownloadProgress) -> Void) async throws -> Void = {
        try await InstallerTransport.download($0, to: $1, progress: $2)
    }
    var run: @Sendable (InstallerProcess) async throws -> InstallerProcess.Result = { try await $0.run() }
    var validateCode: @Sendable (URL, InstallerCodeIdentity, InstallerArchitecture?, Bool,
                                 @Sendable (InstallerProcess) async throws -> InstallerProcess.Result) async throws -> Void = {
        try await InstallerValidation.code(at: $0, identity: $1, architecture: $2, requireNotarization: $3, run: $4)
    }
    var assessCodexExecution: @Sendable (URL, InstallerValidation.CodexAssessmentTarget,
                                         @Sendable (InstallerProcess) async throws -> InstallerProcess.Result) async throws -> Void = {
        try await InstallerValidation.assessCodexExecution(at: $0, target: $1, run: $2)
    }
    var validateDiskImage: @Sendable (URL, InstallerCodeIdentity, InstallerArchitecture,
                                      @escaping @Sendable (InstallerProcess) async throws -> InstallerProcess.Result) async throws -> Void = {
        try await InstallerValidation.diskImage(at: $0, identity: $1, architecture: $2, run: $3)
    }
    var quarantine: @Sendable (URL, URL) throws -> Void = {
        try InstallerValidation.quarantine($0, source: $1)
    }
    var handoff: @Sendable (InstallerHandoff, URL) async throws -> Void = { try await $0.open($1) }
    var environment: [String: String] = [:]
    var runningApplications: @MainActor @Sendable (String) -> [URL] = { _ in [] }
    var isApplicationRunning: @MainActor @Sendable (String) -> Bool = { _ in false }
    var requestApplicationTermination: @MainActor @Sendable (String) -> Void = { _ in }
    var observeApplicationTerminations: @MainActor @Sendable (@escaping @Sendable (String) -> Void) -> (() -> Void) = { _ in {} }
    var openApplication: @MainActor @Sendable (URL) async throws -> Void = { url in
        try Task.checkCancellation()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.allowsRunningApplicationSubstitution = false
        configuration.promptsUserIfNeeded = false
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }
    var openApplicationFolder: @MainActor @Sendable (URL, URL) async throws -> Void = { app, folder in
        try Task.checkCancellation()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.allowsRunningApplicationSubstitution = false
        configuration.promptsUserIfNeeded = false
        _ = try await NSWorkspace.shared.open([folder], withApplicationAt: app, configuration: configuration)
    }

    @MainActor
    fileprivate func waitForTermination(of identifier: String) async throws {
        try Task.checkCancellation()
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // Subscribe before taking the snapshot so an exit during setup cannot be lost.
        let stopObserving = observeApplicationTerminations { terminatedIdentifier in
            if terminatedIdentifier == identifier { continuation.yield() }
        }
        defer {
            stopObserving()
            continuation.finish()
        }
        var iterator = events.makeAsyncIterator()
        while isApplicationRunning(identifier) {
            _ = await iterator.next()
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
    }

    static var live: Self {
        let files = FileManager.default
        let cache = files.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let environment = ProcessInfo.processInfo.environment
        return Self(
            home: files.homeDirectoryForCurrentUser,
            staging: cache.appendingPathComponent("com.beeaicloud.beebridge/Installers", isDirectory: true),
            architecture: .current,
            processPath: environment["PATH"] ?? "",
            environment: environment.filter { ["CODEX_HOME", "CLAUDE_CONFIG_DIR", "CODEX_PROFILE"].contains($0.key) },
            runningApplications: { identifier in
                NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
                    .filter { !$0.isTerminated }.compactMap(\.bundleURL)
            },
            isApplicationRunning: { identifier in
                NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains { !$0.isTerminated }
            },
            requestApplicationTermination: { identifier in
                for app in NSRunningApplication.runningApplications(withBundleIdentifier: identifier) where !app.isTerminated {
                    app.terminate()
                }
            },
            observeApplicationTerminations: { onTermination in
                let center = NSWorkspace.shared.notificationCenter
                let observer = center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                                  object: nil, queue: .main) { notification in
                    if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                       let identifier = app.bundleIdentifier {
                        onTermination(identifier)
                    }
                }
                return { center.removeObserver(observer) }
            }
        )
    }
}

actor DesktopInstaller {
    static let claudeAppInstallURL = InstallerSources.claudeAppDownloadPage

    private static let detectionCancelled = InstallStatus(state: .unverified, detail: "检测已取消，请重新检测。")
    private static let missingCodexDesktop = "在常用安装位置未找到 Codex 桌面端。"
    private static let claudeDesktopIdentifier = InstallerCodeIdentity.claudeDesktop.identifiers[0]

    private let dependencies: InstallerDependencies
    private var preparing: Set<DesktopInstallTarget> = []

    init() { self.dependencies = .live }
    init(dependencies: InstallerDependencies) { self.dependencies = dependencies }

    static func manualInstallURL(for tool: ClientTool) -> URL {
        tool == .codex ? InstallerSources.codexDownloadPage : InstallerSources.claudeManualPage
    }

    static func officialInstallURL(for tool: ClientTool) -> URL {
        tool == .codex ? InstallerSources.codexOfficialPage : InstallerSources.claudeManualPage
    }

    func detect(_ tool: ClientTool) async -> InstallStatus {
        await detectInstallation(.tool(tool))
    }

    func detectClaudeApp() async -> InstallStatus {
        await detectInstallation(.claudeApp)
    }

    func detectCodex() async -> (primary: InstallStatus, cli: InstallStatus) {
        do {
            // Discover the CLI first so the app's normal selection is fresh when the results are published.
            let cli = try await discoverCLI(.codex, includeBundle: true)
            let app = try await desktopApp(.codex)
            try Task.checkCancellation()
            let cliStatus: InstallStatus
            if case .verified(let target, _) = cli, !target.isCurrent {
                cliStatus = InstallStatus(state: .unverified, detail: InstallerOpenError.unverifiedCodexCLI.localizedDescription)
            } else {
                cliStatus = cli.status(missingDetail: InstallerOpenError.missingCodexCLI.localizedDescription)
            }
            return (app.status(missingDetail: Self.missingCodexDesktop), cliStatus)
        } catch {
            return (Self.detectionCancelled, Self.detectionCancelled)
        }
    }

    func detectWorkBuddy() async -> (InstallStatus, String?) {
        do {
            let app = try await desktopApp(.workBuddy)
            let status = app.status(missingDetail: "未安装 WorkBuddy。")
            guard case .verified(let target, _) = app, target.isCurrent else { return (status, nil) }
            let info = CFBundleCopyInfoDictionaryInDirectory(target.url as CFURL) as? [String: Any]
            return (status, info?["CFBundleShortVersionString"] as? String)
        } catch { return (Self.detectionCancelled, nil) }
    }

    func openWorkBuddy() async throws {
        guard case .verified(let app, _) = try await desktopApp(.workBuddy), app.isCurrent else {
            throw InstallerError.unverifiedInstallation
        }
        try Task.checkCancellation()
        do { try await dependencies.openApplication(app.url) }
        catch { throw InstallerError.launchFailed }
    }

    private func detectInstallation(_ product: DesktopInstallTarget) async -> InstallStatus {
        do {
            let discovery: Discovery
            switch product {
            case .tool(.codex): discovery = try await desktopApp(.codex)
            case .tool(.claude): discovery = try await discoverCLI(.claude, includeBundle: false)
            case .workBuddy: discovery = try await desktopApp(.workBuddy)
            case .claudeApp: discovery = try await desktopApp(.claude)
            }
            try Task.checkCancellation()
            let missing = product == .tool(.codex) ? Self.missingCodexDesktop : "在常用安装位置未找到 \(product.name)。"
            return discovery.status(missingDetail: missing)
        } catch {
            return Self.detectionCancelled
        }
    }

    func preflightOpen(_ tool: ClientTool, context: DesktopToolContext) async throws {
        _ = try await applicationForLaunch(tool, context: context)
    }

    func open(_ tool: ClientTool, context: DesktopToolContext,
              beforeHandoff: (@MainActor @Sendable () async throws -> Void)? = nil) async throws {
        let (target, folder) = try await applicationForLaunch(tool, context: context)
        try await beforeHandoff?()
        try Task.checkCancellation()
        guard target.isCurrent else { throw InstallerOpenError.unverified(tool) }
        if let folder, (try? RouteDirectory.open(folder.path))?.path != folder.path {
            throw InstallerOpenError.invalidProjectDirectory
        }
        do {
            if let folder { try await dependencies.openApplicationFolder(target.url, folder) }
            else { try await dependencies.openApplication(target.url) }
        } catch {
            let failure = try openFailure(error, otherwise: tool == .codex ? .applicationFailed : .claudeApplicationFailed)
            let nativeError = error as NSError
            if folder != nil, nativeError.domain == NSOSStatusErrorDomain,
               nativeError.code == Int(kLSAppDoesNotClaimTypeErr) {
                throw InstallerOpenError.codexContextRequiresCLI
            }
            throw failure
        }
    }

    func restartClaudeDesktop() async throws {
        try await preflightOpen(.claude, context: .init())
        if await isClaudeDesktopRunning() {
            let dependencies = dependencies
            await dependencies.requestApplicationTermination(Self.claudeDesktopIdentifier)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await dependencies.waitForTermination(of: Self.claudeDesktopIdentifier) }
                group.addTask {
                    try await Task.sleep(for: .seconds(15))
                    throw RouteProblem("Claude Desktop 仍在运行。请保存工作并完全退出后，再重新打开。")
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        }
        try await open(.claude, context: .init())
    }

    func isClaudeDesktopRunning() async -> Bool {
        await dependencies.isApplicationRunning(Self.claudeDesktopIdentifier)
    }

    func waitForClaudeDesktopTermination() async throws {
        try await dependencies.waitForTermination(of: Self.claudeDesktopIdentifier)
    }

    private func applicationForLaunch(_ tool: ClientTool,
                                      context: DesktopToolContext) async throws -> (InstallerVerifiedPath, URL?) {
        try Task.checkCancellation()
        let folder: URL?
        if tool == .codex {
            let launch = try InstallerLaunchContext(tool, context: context, dependencies: dependencies)
            guard !launch.requiresCLI else { throw InstallerOpenError.codexContextRequiresCLI }
            folder = launch.projectURL
        } else {
            folder = nil
        }
        let discovery = try await desktopApp(tool == .codex ? .codex : .claude, requireFolderSupport: folder != nil)
        try Task.checkCancellation()
        let target: InstallerVerifiedPath
        switch discovery {
        case .verified(let app, _) where app.isCurrent: target = app
        case .verified, .unverified: throw InstallerOpenError.unverified(tool)
        case .incompatibleIntelApp: throw InstallerOpenError.incompatibleIntelApp
        case .unsupportedFolder: throw InstallerOpenError.codexContextRequiresCLI
        case .missing: throw InstallerOpenError.missing(tool)
        }
        if tool == .codex { try await approveCodexLaunch(target) }
        if let folder, (try? RouteDirectory.open(folder.path))?.path != folder.path {
            throw InstallerOpenError.invalidProjectDirectory
        }
        return (target, folder)
    }

    func openCLI(_ tool: ClientTool, context: DesktopToolContext) async throws {
        try Task.checkCancellation()
        let launch = try InstallerLaunchContext(tool, context: context, dependencies: dependencies)
        let discovery = try await discoverCLI(tool, includeBundle: tool == .codex)
        try Task.checkCancellation()
        switch discovery {
        case .verified(let target, _) where target.isCurrent:
            try await openInTerminal(tool, target: target, context: launch)
        case .missing:
            throw tool == .codex ? InstallerOpenError.missingCodexCLI : InstallerOpenError.missingClaudeCLI
        default:
            if tool == .claude { throw InstallerError.unverifiedInstallation }
            throw InstallerOpenError.unverifiedCodexCLI
        }
    }

    private func openInTerminal(_ tool: ClientTool, target: InstallerVerifiedPath, context: InstallerLaunchContext) async throws {
        if tool == .codex { try await approveCodexLaunch(target) }
        let checksum: String
        do { checksum = try target.checksum() }
        catch { throw try openFailure(error, otherwise: .unverified(tool)) }

        var staging: URL?
        var handedOff = false
        defer {
            if !handedOff, let staging { try? FileManager.default.removeItem(at: staging) }
        }
        do {
            _ = try RouteDirectory.scopedPath(dependencies.staging.path)
            let directory = try makeStagingDirectory()
            staging = directory
            let command = try context.writeCommand(executable: target.url, checksum: checksum, in: directory,
                                                   codexAssessmentURLs: tool == .codex ? target.codexAssessmentTargets.map(\.url) : [])
            try Task.checkCancellation()
            guard target.isCurrent else { throw InstallerOpenError.unverified(tool) }
            do { try await dependencies.handoff(.terminal, command) }
            catch { throw try openFailure(error, otherwise: .terminalFailed(tool)) }
            handedOff = true
        } catch let error as InstallerOpenError {
            throw error
        } catch {
            throw try openFailure(error, otherwise: .terminalFailed(tool))
        }
    }

    private func approveCodexLaunch(_ target: InstallerVerifiedPath) async throws {
        for subject in target.codexAssessmentTargets {
            try Task.checkCancellation()
            guard target.isCurrent else { throw InstallerOpenError.unverified(.codex) }
            let kind: InstallerValidation.CodexAssessmentTarget
            switch subject.codeIdentity {
            case .codexCLI: kind = .bundledCLI
            case let identity? where identity == .codexDesktop || identity == .codexDesktopBeta:
                kind = .application(identity)
            case nil where !subject.isApplication: kind = .standaloneCLI
            default: throw InstallerOpenError.unverified(.codex)
            }
            do {
                try await dependencies.assessCodexExecution(subject.url, kind, dependencies.run)
            } catch {
                throw try openFailure(error, otherwise: .codexSystemAssessmentFailed)
            }
        }
        try Task.checkCancellation()
        guard target.isCurrent else { throw InstallerOpenError.unverified(.codex) }
    }

    private func openFailure(_ error: Error, otherwise problem: InstallerOpenError) throws -> InstallerOpenError {
        try Task.checkCancellation()
        if error is CancellationError || (error as? CocoaError)?.code == .userCancelled { throw CancellationError() }
        if problem == .applicationFailed {
            let nativeError = error as NSError
            if nativeError.domain == NSOSStatusErrorDomain, nativeError.code == Int(kLSNoLaunchPermissionErr) {
                return .codexSystemAssessmentFailed
            }
        }
        return problem
    }

    private enum Discovery {
        case verified(InstallerVerifiedPath, detail: String)
        case unverified(String)
        case incompatibleIntelApp, unsupportedFolder
        case missing

        func status(missingDetail: String) -> InstallStatus {
            switch self {
            case .verified(_, let detail): return InstallStatus(state: .verified, detail: detail)
            case .unverified(let detail): return InstallStatus(state: .unverified, detail: detail)
            case .incompatibleIntelApp:
                return InstallStatus(state: .unverified, detail: InstallerOpenError.incompatibleIntelApp.localizedDescription)
            case .unsupportedFolder:
                return InstallStatus(state: .unverified, detail: InstallerOpenError.codexContextRequiresCLI.localizedDescription)
            case .missing: return InstallStatus(state: .missing, detail: missingDetail)
            }
        }
    }

    private func discoverCLI(_ tool: ClientTool, includeBundle: Bool) async throws -> Discovery {
        var possibleInstallation = Discovery.missing
        let identity: InstallerCodeIdentity = tool == .codex ? .codexCLI : .claudeCLI
        let bins = cliDirectories(tool)
        var npmRoots = Set<URL>()
        var npmPrefixes: [[String]] = []
        if tool == .codex {
            npmPrefixes = ([dependencies.home] + dependencies.systemBinDirectories.map { $0.deletingLastPathComponent() })
                .compactMap { InstallerCodexNPM.realURL($0)?.pathComponents }
            for bin in bins {
                let root = bin.deletingLastPathComponent().appendingPathComponent("lib/node_modules/@openai/codex")
                guard InstallerCodexNPM.entryExists(root) else { continue }
                if let allowed = InstallerCodexNPM.permittedPackageRoot(root, prefixes: npmPrefixes) {
                    npmRoots.insert(allowed)
                } else {
                    possibleInstallation = .unverified("检测到 Codex npm 安装，但无法验证其安装路径。")
                }
            }
        }
        for bin in bins {
            try Task.checkCancellation()
            let candidate = bin.appendingPathComponent(tool.rawValue)
            guard InstallerCodexNPM.entryExists(candidate) else { continue }
            let detail = tool == .codex ? InstallerOpenError.unverifiedCodexCLI.localizedDescription
                : "检测到 \(tool.name) 候选程序，无法验证其身份或版本。"
            possibleInstallation = .unverified(detail)
            guard let executable = InstallerCodexNPM.realURL(candidate) else { continue }
            if tool == .codex {
                // An alias into an app still needs discovery and validation of the enclosing app.
                let components = executable.pathComponents.dropLast()
                if components.contains(where: { $0.lowercased().hasSuffix(".app") }) { continue }
                if let root = InstallerCodexNPM.packageRoot(for: executable) ?? InstallerCodexNPM.packageRoot(forNativeCLI: executable),
                   let allowed = InstallerCodexNPM.permittedPackageRoot(root, prefixes: npmPrefixes) {
                    npmRoots.insert(allowed)
                }
                // A symlink straight to an npm native payload must still pass the package version checks.
                if components.contains("node_modules") { continue }
            }
            guard let target = InstallerVerifiedPath(executable) else { continue }
            do {
                let architecture = tool == .codex ? dependencies.architecture : nil
                try await dependencies.validateCode(executable, identity, architecture, false, dependencies.run)
                try Task.checkCancellation()
                guard target.isCurrent else { continue }
                if tool == .codex { return .verified(target, detail: "已检测到 Codex CLI。") }

                let output = try await probeClaudeVersion(executable)
                if target.isCurrent, let version = Self.claudeVersion(output) {
                    return .verified(target, detail: "Claude Code \(version)")
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
            }
        }
        for root in npmRoots.sorted(by: { $0.path < $1.path }) {
            try Task.checkCancellation()
            possibleInstallation = .unverified("检测到 Codex npm 安装，但无法验证启动器、可执行文件或版本。请按 OpenAI 官方 CLI 指南更新或重新安装。")
            do {
                let cli = try dependencies.codexNPM.locate(in: root, architecture: dependencies.architecture)
                guard let target = InstallerVerifiedPath(cli.executable) else { continue }
                try await dependencies.validateCode(target.url, .codexCLI, dependencies.architecture, false, dependencies.run)
                try Task.checkCancellation()
                // Both npm manifests are mutable. Require the verified native binary to declare the same version.
                guard target.isCurrent, dependencies.codexCLIVersion(target.url) == cli.version,
                      try dependencies.codexNPM.locate(in: root, architecture: dependencies.architecture) == cli,
                      target.isCurrent else { continue }
                return .verified(target, detail: "Codex CLI \(cli.version)（npm）")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
            }
        }
        try Task.checkCancellation()
        if includeBundle, let bundled = try await bundledCodexCLI() { return bundled }
        return possibleInstallation
    }

    private func probeClaudeVersion(_ executable: URL) async throws -> Data {
        try Task.checkCancellation()
        // The caller verifies Anthropic's signature. Also exclude Codex paths before any vendor probe.
        guard !executable.lastPathComponent.lowercased().hasPrefix("codex"),
              !cliDirectories(.codex).contains(where: {
                  InstallerCodexNPM.realURL($0.appendingPathComponent("codex"))?.path == executable.path
              }) else { throw InstallerError.unverifiedInstallation }
        var environment = InstallerProcess.systemEnvironment
        environment["HOME"] = dependencies.home.path
        let request = InstallerProcess(executable: executable, arguments: ["--version"], environment: environment,
                                       timeout: 5, outputLimit: 1024)
        let result = try await dependencies.run(request)
        try Task.checkCancellation()
        guard result.status == 0, result.output.count <= request.outputLimit else { throw InstallerError.unverifiedInstallation }
        return result.output
    }

    func install(_ tool: ClientTool) async throws {
        try await install(tool, onProgress: { _ in })
    }

    func install(_ tool: ClientTool, onProgress: @escaping @Sendable (InstallProgress) -> Void) async throws {
        try await installProduct(.tool(tool), onProgress: onProgress)
    }

    func installClaudeApp(onProgress: @escaping @Sendable (InstallProgress) -> Void) async throws {
        try await installProduct(.claudeApp, onProgress: onProgress)
    }

    func installWorkBuddy(onProgress: @escaping @Sendable (InstallProgress) -> Void) async throws {
        try await installProduct(.workBuddy, onProgress: onProgress)
    }

    private func installProduct(_ product: DesktopInstallTarget,
                                onProgress: @escaping @Sendable (InstallProgress) -> Void) async throws {
        try Task.checkCancellation()
        guard preparing.insert(product).inserted else { throw InstallerError.alreadyPreparing }
        defer { preparing.remove(product) }
        onProgress(InstallProgress(stage: .preparing, detail: "正在准备 \(product.name) 安装。"))
        var staging: URL?
        var handedOff = false
        defer {
            if !handedOff, let staging { try? FileManager.default.removeItem(at: staging) }
        }

        do {
            let existing = await detectInstallation(product)
            try Task.checkCancellation()
            if existing.installed { throw InstallerError.alreadyAvailable }
            guard existing.canInstall else { throw InstallerError.unverifiedInstallation }
            let directory = try makeStagingDirectory()
            staging = directory
            let artifact: URL
            switch product {
            case .tool(.codex):
                let source = InstallerSources.codexImage(dependencies.architecture)
                artifact = try await prepareDiskImage(source, filename: source.url.lastPathComponent,
                    identity: .codexDesktop, name: product.name, origin: InstallerSources.codexDownloadPage,
                    in: directory, onProgress: onProgress)
            case .tool(.claude):
                artifact = try await prepareClaude(in: directory, onProgress: onProgress)
            case .workBuddy:
                artifact = try await prepareDiskImage(InstallerSources.workBuddyImage(dependencies.architecture),
                    filename: "WorkBuddy.dmg", identity: .workBuddy, name: product.name, origin: InstallerSources.workBuddyPage,
                    in: directory, onProgress: onProgress)
            case .claudeApp:
                artifact = try await prepareDiskImage(InstallerSources.claudeAppImage, filename: "Claude.dmg",
                    identity: .claudeDesktop, name: product.name, origin: Self.claudeAppInstallURL,
                    in: directory, onProgress: onProgress)
            }
            try Task.checkCancellation()
            let handoff: InstallerHandoff = product == .tool(.claude) ? .terminal : .diskImage
            onProgress(InstallProgress(stage: .opening, detail: handoff == .diskImage
                ? "正在打开磁盘映像。" : "正在打开终端。"))
            do { try await dependencies.handoff(handoff, artifact) }
            catch is CancellationError { throw CancellationError() }
            catch {
                try Task.checkCancellation()
                throw InstallerError.launchFailed
            }
            // Once the OS accepts the handoff it owns the interactive step. Keep its input available.
            handedOff = true
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            if let error = error as? InstallerError { throw error }
            throw InstallerError.preparationFailed
        }
    }

    private enum DesktopProduct { case codex, claude, workBuddy }

    private func desktopApp(_ tool: DesktopProduct, requireFolderSupport: Bool = false) async throws -> Discovery {
        let name = tool == .workBuddy ? "WorkBuddy" : tool == .codex ? "Codex 桌面端" : "Claude 桌面端"
        let candidates = try await desktopCandidates(tool)
        // Apple Silicon can also open an installed Intel app under Rosetta.
        let requiredArchitecture: InstallerArchitecture? = dependencies.architecture == .x86_64 ? .x86_64 : nil
        var incompatibleCopies = 0
        var foundVerifiedAppWithoutFolderSupport = false
        for (app, identity, bundle) in candidates {
            try Task.checkCancellation()
            guard let target = InstallerVerifiedPath(app, isApplication: true, codeIdentity: identity,
                                                     applicationExecutable: bundle.executableURL) else { continue }
            do {
                try await dependencies.validateCode(app, identity, requiredArchitecture, false, dependencies.run)
                try Task.checkCancellation()
                guard target.isCurrent else { continue }
                if requireFolderSupport {
                    let types = bundle.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]] ?? []
                    if !types.contains(where: { ($0["LSItemContentTypes"] as? [String])?.contains("public.folder") == true }) {
                        foundVerifiedAppWithoutFolderSupport = true
                        continue
                    }
                }
                return .verified(target, detail: "已检测到 \(name)。")
            } catch InstallerError.wrongArchitecture where requiredArchitecture == .x86_64 && target.isCurrent {
                incompatibleCopies += 1
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
            }
        }
        try Task.checkCancellation()
        if foundVerifiedAppWithoutFolderSupport { return .unsupportedFolder }
        guard !candidates.isEmpty else { return .missing }
        if incompatibleCopies == candidates.count { return .incompatibleIntelApp }
        return .unverified(tool == .codex ? InstallerOpenError.unverified(.codex).localizedDescription : "检测到 \(name)，无法验证其签名。")
    }

    private func bundledCodexCLI() async throws -> Discovery? {
        var found = false
        for (app, identity, bundle) in try await desktopCandidates(.codex) {
            try Task.checkCancellation()
            let cliApp = app.appendingPathComponent("Contents/Resources/codex-cli/CodexCLI.app", isDirectory: true)
            let nestedExecutable = cliApp.appendingPathComponent("Contents/MacOS/codex")
            let candidates = [nestedExecutable, app.appendingPathComponent("Contents/Resources/codex"),
                              app.appendingPathComponent("Contents/Resources/codex-cli/bin/codex")]
            guard candidates.contains(where: InstallerCodexNPM.entryExists) else { continue }
            found = true
            guard let bundleTarget = InstallerVerifiedPath(app, isApplication: true, codeIdentity: identity,
                                                           applicationExecutable: bundle.executableURL) else { continue }
            let cliTargets = candidates.compactMap { candidate -> InstallerVerifiedPath? in
                guard InstallerCodexNPM.realURL(candidate)?.path == candidate.path else { return nil }
                var enclosingApplications = [bundleTarget]
                if candidate == nestedExecutable {
                    guard let nested = InstallerVerifiedPath(cliApp, isApplication: true, codeIdentity: .codexCLI,
                                                              applicationExecutable: candidate), nested.isCurrent else { return nil }
                    let metadata = CFBundleCopyInfoDictionaryInDirectory(cliApp as CFURL) as? [String: Any]
                    guard metadata?["CFBundleExecutable"] as? String == "codex",
                          metadata?["CFBundlePackageType"] as? String == "APPL", nested.isCurrent else { return nil }
                    enclosingApplications.append(nested)
                }
                return InstallerVerifiedPath(candidate, enclosingApplications: enclosingApplications)
            }
            guard !cliTargets.isEmpty else { continue }
            do {
                try await dependencies.validateCode(app, identity, nil, false, dependencies.run)
                try Task.checkCancellation()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                continue
            }
            for target in cliTargets where bundleTarget.isCurrent && target.isCurrent {
                do {
                    try await dependencies.validateCode(target.url, .codexCLI, dependencies.architecture, false, dependencies.run)
                    try Task.checkCancellation()
                    guard bundleTarget.isCurrent, target.isCurrent else { continue }
                    return .verified(target, detail: "已验证 Codex 桌面端内置 CLI。")
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                }
            }
        }
        return found ? .unverified("检测到内置 Codex CLI，但无法核验桌面端或 CLI。请重新安装或按官方指南安装独立 CLI。") : nil
    }

    private func desktopCandidates(_ tool: DesktopProduct) async throws -> [(URL, InstallerCodeIdentity, Bundle)] {
        let identities: [InstallerCodeIdentity], bundleNames: [String]
        switch tool {
        case .codex: identities = [.codexDesktop, .codexDesktopBeta]; bundleNames = InstallerCodeIdentity.codexBundleNames
        case .claude: identities = [.claudeDesktop]; bundleNames = ["Claude.app"]
        case .workBuddy: identities = [.workBuddy]; bundleNames = ["WorkBuddy.app"]
        }
        let locations = dependencies.applicationDirectories + [dependencies.home.appendingPathComponent("Applications")]
        let allowedLocations = locations.compactMap { InstallerCodexNPM.realURL($0)?.pathComponents }
        let known = locations.flatMap { directory in
            bundleNames.map { directory.appendingPathComponent($0, isDirectory: true) }
        }
        var running: [(URL, InstallerCodeIdentity)] = []
        var installed: [(URL, InstallerCodeIdentity)] = []
        for identity in identities {
            try Task.checkCancellation()
            guard let identifier = identity.identifiers.first else { continue }
            running += await dependencies.runningApplications(identifier).map { ($0, identity) }
            let registered = await dependencies.registeredApplications(identifier)
            installed += (registered + known).map { ($0, identity) }
        }

        var checked = Set<String>()
        return (running + installed).compactMap { candidate, identity in
            guard candidate.isFileURL, let app = InstallerCodexNPM.realURL(candidate),
                  allowedLocations.contains(where: { app.pathComponents.count > $0.count && app.pathComponents.starts(with: $0) }),
                  let bundle = Bundle(url: app), let identifier = bundle.bundleIdentifier,
                  identity.identifiers.contains(identifier), checked.insert(app.path).inserted else { return nil }
            return (app, identity, bundle)
        }
    }

    private func cliDirectories(_ tool: ClientTool) -> [URL] {
        var locations = [".local/bin", "bin"].map { dependencies.home.appendingPathComponent($0) }
            + dependencies.systemBinDirectories
        if tool == .codex {
            locations += InstallerCodexNPM.binDirectories(home: dependencies.home, path: dependencies.processPath)
        }
        var seen = Set<String>()
        return locations.filter { seen.insert($0.path).inserted }
    }

    private func prepareDiskImage(
        _ source: InstallerDownload, filename: String, identity: InstallerCodeIdentity, name: String, origin: URL,
        in directory: URL, onProgress: @escaping @Sendable (InstallProgress) -> Void
    ) async throws -> URL {
        let image = directory.appendingPathComponent(filename)
        try await fetch(source, to: image, detail: "正在下载 \(name) 磁盘映像。", onProgress: onProgress)
        onProgress(InstallProgress(stage: .verifying, detail: "正在验证 \(name) 磁盘映像和应用签名。"))
        try await dependencies.validateDiskImage(image, identity, dependencies.architecture, dependencies.run)
        try Task.checkCancellation()
        try dependencies.quarantine(image, origin)
        return image
    }

    private func prepareClaude(in directory: URL, onProgress: @escaping @Sendable (InstallProgress) -> Void) async throws -> URL {
        let latest = directory.appendingPathComponent("latest")
        let manifestFile = directory.appendingPathComponent("manifest.json")
        try await fetch(InstallerSources.claudeLatest, to: latest,
                        detail: "正在获取 Claude Code 官方发布信息。", onProgress: onProgress)
        guard let version = String(data: try Data(contentsOf: latest), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines), Self.isStableVersion(version) else {
            throw InstallerError.invalidManifest
        }
        try await fetch(InstallerSources.claudeManifest(version), to: manifestFile,
                        detail: "正在读取 Claude Code 校验清单。", onProgress: onProgress)
        let manifest = try? JSONDecoder().decode(ClaudeRelease.self, from: Data(contentsOf: manifestFile))
        guard manifest?.version == version, let platform = manifest?.platforms[dependencies.architecture.claudePlatform],
              platform.binary == "claude", platform.checksum.range(of: #"\A[a-f0-9]{64}\z"#, options: .regularExpression) != nil,
              platform.size > 0, platform.size <= 2_000_000_000 else { throw InstallerError.invalidManifest }

        let binary = directory.appendingPathComponent("claude")
        let source = InstallerSources.claudeBinary(version, dependencies.architecture, size: platform.size)
        try await fetch(source, to: binary, detail: "正在下载 Claude Code 原生安装程序。", onProgress: onProgress)
        onProgress(InstallProgress(stage: .verifying, detail: "正在验证 Claude Code 校验值和开发者签名。"))
        guard try InstallerValidation.matchesHash(binary, hex: platform.checksum) else { throw InstallerError.invalidPackage }
        try await dependencies.validateCode(binary, .claudeCLI, dependencies.architecture, true, dependencies.run)
        try dependencies.quarantine(binary, source.url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        return try makeClaudeCommand(version: version, checksum: platform.checksum, in: directory)
    }

    private func fetch(_ asset: InstallerDownload, to destination: URL, detail: String,
                       onProgress: @escaping @Sendable (InstallProgress) -> Void) async throws {
        do {
            onProgress(InstallProgress(stage: .downloading, detail: detail,
                                       download: .init(receivedBytes: 0, totalBytes: asset.exactSize)))
            try await dependencies.download(asset, destination) { download in
                onProgress(InstallProgress(stage: .downloading, detail: detail, download: download))
            }
            try Task.checkCancellation()
            guard let size = try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  asset.acceptsSize(Int64(size)) else { throw InstallerError.invalidDownload }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            if let error = error as? InstallerError { throw error }
            if let error = error as? URLError, error.code == .cancelled { throw InstallerError.invalidDownload }
            throw InstallerError.serviceUnavailable
        }
    }

    private func makeStagingDirectory() throws -> URL {
        let files = FileManager.default
        let root = dependencies.staging
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let entries = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey])
        let expiry = Date().addingTimeInterval(-7 * 24 * 60 * 60)
        for entry in entries where UUID(uuidString: entry.lastPathComponent) != nil {
            if let values = try? entry.resourceValues(forKeys: [.creationDateKey, .isDirectoryKey, .isSymbolicLinkKey]),
               values.isDirectory == true, values.isSymbolicLink == false,
               let creation = values.creationDate, creation < expiry {
                try? files.removeItem(at: entry)
            }
        }
        let result = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: result, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return result
    }

    private func makeClaudeCommand(version: String, checksum: String, in directory: URL) throws -> URL {
        // Launch Services hands this local wrapper to Terminal. No AppleScript or login-shell setup is needed here.
        let script = #"""
        #!/bin/sh
        set -eu
        umask 077
        if [ "$(/usr/bin/id -u)" = 0 ]; then
          printf '%s\n' 'Run the Claude Code installer as your normal macOS user.' >&2
          exit 1
        fi
        unset CDPATH
        cd -P -- "$(/usr/bin/dirname -- "$0")"
        if ! printf '%s  claude\n' '\#(checksum)' | /usr/bin/shasum -a 256 -c - >/dev/null 2>&1; then
          printf '%s\n' 'Claude Code installer verification failed. Download it again in BeeBridge.' >&2
          exit 1
        fi
        if ! /usr/bin/env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin ./claude install '\#(version)' </dev/null >/dev/null 2>&1; then
          printf '%s\n' 'Claude Code setup failed. Retry in BeeBridge or use the official setup instructions.' >&2
          exit 1
        fi
        printf '%s\n' 'Claude Code setup exited successfully. Return to BeeBridge to check the installation.'
        """#
        let wrapper = directory.appendingPathComponent("Install Claude Code.command")
        try Data((script + "\n").utf8).write(to: wrapper, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        return wrapper
    }

    private static func isStableVersion(_ version: String) -> Bool {
        version.range(of: #"\A[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}\z"#, options: .regularExpression) != nil
    }

    static func claudeVersion(_ data: Data) -> String? {
        guard data.count <= 1024, let text = String(data: data, encoding: .utf8) else { return nil }
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = " (Claude Code)"
        guard line.hasSuffix(suffix) else { return nil }
        let version = String(line.dropLast(suffix.count))
        return isStableVersion(version) ? version : nil
    }
}

private struct ClaudeRelease: Decodable {
    struct Platform: Decodable {
        let binary: String
        let checksum: String
        let size: Int64
    }

    let version: String
    let platforms: [String: Platform]
}
