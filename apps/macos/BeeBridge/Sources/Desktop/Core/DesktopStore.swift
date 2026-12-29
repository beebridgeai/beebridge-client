import AppKit
import Combine
import Foundation
#if SWIFT_PACKAGE
import CredentialVault
#endif

@MainActor
final class DesktopStore: ObservableObject {
    typealias RouteInspection = @MainActor (DesktopRouteService, ClientTool, Int64?) async throws -> RouteSnapshot

    @Published var page: DesktopPage = .home
    @Published var sheet: DesktopSheet?
    @Published var notice: String?
    @Published private(set) var credentialsPending = false
    @Published private(set) var migratingCredentials = false
    @Published private(set) var migrationMessage: String?
    @Published private(set) var account: DesktopAccountInfo?
    @Published private(set) var accountMessage: String?
    @Published private(set) var busyAccount = false
    @Published private(set) var authorizingAccount = false
    @Published private(set) var needsReconnect = false
    @Published private(set) var overview: UsageReport?
    @Published private(set) var workspace = DesktopWorkspaceState()
    @Published private(set) var workBinding: DesktopWorkBinding?
    @Published private(set) var displayedWorkKey: String?
    @Published private(set) var codexBindingPreview: CodexBindingPreview?
    @Published var acceptsSeparateCodexProvider = false
    @Published private(set) var restorePreview: RouteRestorePreview?
    @Published private(set) var restoreOptions: RouteRestoreOptions?
    @Published private(set) var restoreMessage: String?
    @Published private(set) var busyRestorePreview = false
    @Published private(set) var contexts: [ClientTool: DesktopToolContext] = [:]
    @Published private(set) var tools: [ClientTool: DesktopToolState] = [:]
    @Published private(set) var workBuddyApp = DesktopToolState()
    @Published private(set) var workBuddyStatus = WorkBuddyStatus.unavailable("正在核对配置…")
    @Published private(set) var workBuddyVersion: String?
    @Published private(set) var workBuddyBusy = false
    private let workBuddyLibrary: WorkBuddyModelLibrary?
    private var workBuddyDetectionTask: Task<Void, Never>?
    private var workBuddyRevision = UUID()
    @Published private(set) var claudeApp = DesktopToolState()
    @Published private(set) var claudeDesktopLaunchError: String?
    @Published private(set) var claudeDesktopStatus: ClaudeDesktopGatewayStatus?
    @Published private(set) var checkingClaudeDesktopGateway = false
    @Published private(set) var claudeDesktopOperation: DesktopGatewayOperation?
    @Published private(set) var claudeDesktopResult: DesktopGatewayOperation?
    @Published private(set) var claudeDesktopNeedsRestart = false
    @Published private(set) var claudeDesktopOperationError: String?
    @Published private(set) var codexCLI: InstallStatus?
    @Published private(set) var openingTools: Set<ClientTool> = []
    @Published private(set) var openingCLIs: Set<ClientTool> = []
    @Published private(set) var history: [DesktopEvent] = []
    @Published private(set) var usage: UsageReport?
    @Published private(set) var usageRange: UsageRange = .last24Hours
    @Published private(set) var usageCalendarSpan: UsageCalendarSpan = .month
    @Published private(set) var usageCalendar: [UsageDay] = []
    @Published private(set) var busyUsage = false
    @Published private(set) var usageMessage: String?
    @Published private(set) var keys: [DesktopKey] = []
    @Published private(set) var selectedKeyID: Int64?
    @Published private(set) var models: [String] = []
    @Published var selectedModel = ""
    @Published var claudeDesktopAliasTarget = ""
    @Published private(set) var hasVerifiedClaudeDesktopKey = false
    @Published private(set) var bindingMessage: String?
    @Published private(set) var busyBinding = false
    @Published private(set) var hasVerifiedCodexKey = false
    @Published private(set) var hasManagedClaudeCLI = false

    private let accounts: DesktopAccountService
    private let routes: DesktopRouteService
    private let inspectRoute: RouteInspection
    private let installer: DesktopInstaller
    private let stats: DesktopUsageService
    private let recordsURL: URL
    private let claudeDesktopGateway: ClaudeDesktopGateway
    private let claudeDesktopLibrary: ClaudeDesktopGatewayLibrary?
    private let credentialMigration: CredentialMigration?
    private var credentialsReady: Bool { credentialMigration == nil || (started && !credentialsPending) }

    convenience init() {
        self.init(accounts: DesktopAccountService(), routes: DesktopRouteService(), installer: DesktopInstaller(),
                  stats: DesktopUsageService(), recordsURL: LocalRecords.location,
                  claudeDesktopLibrary: ClaudeDesktopGatewayLibrary(), credentialMigration: CredentialMigration(),
                  workBuddyLibrary: WorkBuddyModelLibrary())
    }
    init(accounts: DesktopAccountService, routes: DesktopRouteService, installer: DesktopInstaller,
         stats: DesktopUsageService, recordsURL: URL, claudeDesktopGateway: ClaudeDesktopGateway = .init(),
         claudeDesktopLibrary: ClaudeDesktopGatewayLibrary? = nil, inspectRoute: RouteInspection? = nil,
         credentialMigration: CredentialMigration? = nil, workBuddyLibrary: WorkBuddyModelLibrary? = nil) {
        self.workBuddyLibrary = workBuddyLibrary
        self.accounts = accounts; self.routes = routes; self.installer = installer; self.stats = stats; self.recordsURL = recordsURL
        self.inspectRoute = inspectRoute ?? { service, tool, accountID in
            try await service.inspect(tool, accountID: accountID)
        }
        self.claudeDesktopGateway = claudeDesktopGateway
        self.claudeDesktopLibrary = claudeDesktopLibrary
        self.credentialMigration = credentialMigration
    }
    private var session: AccountConnection? {
        didSet {
            if oldValue?.id != session?.id {
                for tool in ClientTool.allCases where tools[tool]?.canReactivate == true {
                    tools[tool]?.canReactivate = false
                }
                // Identity follows the account: identify when one connects or changes, reset on disconnect.
                if let user = session { Analytics.identify(accountID: user.id, name: user.name) }
                else { Analytics.reset() }
            }
        }
    }
    private var usageAccessDenied = false
    private var records = LocalRecords()
    private var recordsWritable = true
    private var initializedContexts = Set<ClientTool>()
    private var started = false
    private var pendingBinding: DesktopSheet?
    private var pendingCodexLoginPreview: CodexBindingPreview?
    private var generation = UUID()
    private var bindID = UUID()
    private var usageID = UUID()
    private var accountTask: Task<Void, Never>?
    private var directoryTask: Task<Void, Never>?
    private var workspaceTask: Task<Void, Never>?
    private var pendingWorkspaceRange: WorkspaceRange?
    private var directoryID = UUID()
    private var workspaceID = UUID()
    private var restoreWorkspacePreference = true
    private struct WorkspaceCacheKey: Hashable {
        let identity: WorkspaceIdentity
        let range: WorkspaceRange
    }
    private var workspaceCache: [WorkspaceCacheKey: WorkspaceSnapshot] = [:]
    private var usageTask: Task<Void, Never>?
    private var overviewTask: Task<Void, Never>?
    private var overviewID = UUID()
    private var previewID = UUID()
    private var bindTask: Task<Void, Never>?
    private var workBindingID = UUID()
    private var workBindingTask: Task<Void, Never>?
    private var workKeyExpiry: Task<Void, Never>?
    private var displayedWorkKeyExpiry: Task<Void, Never>?
    private var workKeyMaterial: (secret: String, expiresAt: Date)?
    private var workClaudePreview: ClaudeDesktopGatewayStatus?
    private var detectionTask: Task<Void, Never>?
    private var claudeAppDetectionTask: Task<Void, Never>?
    private var verifiedBindingKeyFingerprint: String?
    private var claudeDesktopProcessesNeedingRestart: Set<pid_t> = []
    private var installTasks: [DesktopInstallTarget: Task<Void, Never>] = [:]
    // Probes compare against the latest install even after its task has finished.
    private var installIDs: [DesktopInstallTarget: UUID] = [:]
    private var routeJobs = Set<ClientTool>()
    // A probe can return after a route job has completed and cleared its busy flag.
    private var routeRevisions: [ClientTool: UUID] = [:]
    private var lastProbe = Date.distantPast
    private var lastAccountAttempt = Date.distantPast
    private var lastOverviewAttempt: ContinuousClock.Instant?

    var canInstallClientUpdate: Bool {
        sheet == nil && !credentialsPending && !migratingCredentials && !authorizingAccount
            && !busyBinding && !busyRestorePreview && routeJobs.isEmpty && installTasks.isEmpty
            && !workBuddyBusy && claudeDesktopOperation == nil && workBinding == nil
            && openingTools.isEmpty && openingCLIs.isEmpty
    }

    func start() {
        guard !started else { return }
        started = true
        if let credentialMigration {
            do {
                finishMigration(try credentialMigration.prepare())
            } catch {
                credentialsPending = true
                migrationMessage = error.localizedDescription
                showCredentialMigration()
            }
            return
        }
        restoreAndDetect()
    }

    func showCredentialMigration() {
        if credentialsPending { sheet = .credentialMigration }
    }

    func migrateCredentials() {
        guard let credentialMigration, credentialsPending, sheet == .credentialMigration, !migratingCredentials else { return }
        migratingCredentials = true
        migrationMessage = nil
        Task {
            defer { migratingCredentials = false }
            do {
                let state = try await Task.detached { try await credentialMigration.migrateConfirmed() }.value
                finishMigration(state)
            } catch { migrationMessage = error.localizedDescription }
        }
    }

    private func finishMigration(_ state: CredentialMigration.State) {
        if state == .confirmationRequired {
            credentialsPending = true
            showCredentialMigration()
            return
        }
        credentialsPending = false
        if sheet == .credentialMigration { sheet = nil }
        restoreAndDetect()
        if state == .cleanupIncomplete {
            notice = "本机凭据已迁移。部分旧钥匙串条目未能清理，仍保留在钥匙串中。"
        }
    }

    private func restoreAndDetect() {
        do { records = try LocalRecords.load(from: recordsURL); history = records.events; contexts = records.contexts }
        catch { recordsWritable = false; notice = "本机记录无法读取，已保留原文件。" }
        do {
            if let saved = try accounts.restore() {
                accept(saved, at: accounts.snapshotUpdatedAt ?? .distantPast)
                accountMessage = "显示上次保存的账户数据。"
            }
        } catch DesktopAccountError.invalidPAT {
            if let saved = accounts.cachedSnapshot {
                account = accountInfo(id: saved.id, name: saved.name, quota: saved.quota, rate: saved.quotaPerUSD,
                                      at: accounts.snapshotUpdatedAt ?? .distantPast)
            }
            needsReconnect = true
            accountMessage = DesktopAccountError.invalidPAT.localizedDescription
        } catch { accountMessage = error.localizedDescription }
        detect()
        if session != nil { refresh() }
    }
    func activated() {
        guard started else { return }
        if Date().timeIntervalSince(lastProbe) > 2 { detect() }
    }
    func menuOpened() {
        start(); activated()
        if session != nil && Date().timeIntervalSince(lastAccountAttempt) > 60 { refresh() }
    }
    func openPage(_ requested: DesktopPage) {
        page = requested
        guard workspace.active == nil else { return }
        if requested == .usage { fetchUsage() }
        if requested == .home { fetchOverview() }
    }
    func detect() {
        guard credentialsReady else { return }
        detectWorkBuddy()
        detectClaudeApp()
        detectTools()
        Task { await refreshLegacyClaudeRestore() }
    }

    func detectInstallation(_ target: DesktopInstallTarget) {
        guard credentialsReady, target != .tool(.claude) else { return }
        if target == .workBuddy { detectWorkBuddy() }
        else if target == .claudeApp { detectClaudeApp() }
        else { detectTools() }
    }

    private func detectAfterCurrentProbe(_ target: DesktopInstallTarget) async {
        let observedInstall = installIDs[target]
        switch target {
        case .workBuddy: await workBuddyDetectionTask?.value
        case .claudeApp: await claudeAppDetectionTask?.value
        case .tool: await detectionTask?.value
        }
        if observedInstall == installIDs[target] { detectInstallation(target) }
    }

    private func detectTools() {
        guard detectionTask == nil else { return }
        lastProbe = Date()
        detectionTask = Task {
            defer { detectionTask = nil }
            let tool = ClientTool.codex
            let target = tool.desktopInstallTarget
            guard installTasks[target] == nil, !routeJobs.contains(tool) else { return }
            let observedInstall = installIDs[target]
            let observedContext = contexts[tool]
            let observedRoute = routeRevisions[tool]
            @MainActor func probeIsCurrent() -> Bool {
                observedInstall == installIDs[target] && observedContext == contexts[tool]
                    && observedRoute == routeRevisions[tool] && !routeJobs.contains(tool)
            }
            if !initializedContexts.contains(tool) {
                if let observedContext {
                    do { try await applyContext(observedContext, tool: tool) }
                    catch {
                        let status = await detectCodex(observedInstall: observedInstall)
                        guard probeIsCurrent() else { return }
                        var row = DesktopToolState(); row.updateInstallation(status)
                        row.source = .conflict; row.detail = error.localizedDescription; tools[tool] = row
                        return
                    }
                }
                guard probeIsCurrent() else { return }
                initializedContexts.insert(tool)
            }
            let status = await detectCodex(observedInstall: observedInstall)
            guard probeIsCurrent() else { return }
            var current = tools[tool] ?? DesktopToolState()
            current.updateInstallation(status)
            if status.installed || status.state == .unverified {
                let accountID = session?.id
                do {
                    let route = try await inspectRoute(routes, tool, accountID)
                    if status.installed || route.restoreDestination != nil || route.source == .conflict {
                        applySnapshot(route, to: &current, accountID: accountID)
                    } else {
                        setUnknownRoute(&current, detail: status.detail)
                    }
                } catch {
                    setUnknownRoute(&current, detail: error.localizedDescription)
                }
            } else {
                setUnknownRoute(&current, detail: current.installPending ? "等待完成系统安装，再重新检测。" : status.detail)
            }
            if probeIsCurrent() { tools[tool] = current }
        }
    }
    private func detectCodex(observedInstall: UUID?) async -> InstallStatus {
        let status = await installer.detectCodex()
        if observedInstall == installIDs[.tool(.codex)] { codexCLI = status.cli }
        return status.primary
    }

    private func detectWorkBuddy() {
        guard let library = workBuddyLibrary, workBuddyDetectionTask == nil,
              installTasks[.workBuddy] == nil, !workBuddyBusy else { return }
        let install = installIDs[.workBuddy], revision = workBuddyRevision
        workBuddyDetectionTask = Task {
            defer { workBuddyDetectionTask = nil }
            let (status, version) = await installer.detectWorkBuddy()
            let config = await library.inspect(installed: status.installed)
            guard install == installIDs[.workBuddy], revision == workBuddyRevision else { return }
            workBuddyApp.updateInstallation(status)
            workBuddyApp.detail = workBuddyApp.installPending ? "等待完成系统安装，再重新检测。" : status.detail
            workBuddyVersion = version
            workBuddyStatus = config
        }
    }

    var workBuddyAction: DesktopPrimaryAction {
        if installTasks[.workBuddy] != nil || workBuddyApp.installPending { return .installProgress }
        if workBuddyApp.installed == nil { return .detecting }
        if workBuddyApp.installationUnverified { return .verifyInstallation }
        if workBuddyBusy { return .busy }
        return workBuddyApp.canInstall ? .install : .openApp
    }

    func openWorkBuddy() {
        guard workBuddyAction == .openApp else { return }
        workBuddyBusy = true
        Task {
            defer { workBuddyBusy = false }
            do { try await installer.openWorkBuddy() }
            catch { notice = "无法打开 WorkBuddy，请重新检测安装。" }
        }
    }

    func configureWorkBuddy() {
        guard workBuddyApp.installed == true, !workBuddyBusy, !busyBinding,
              sheet == nil || sheet == .workBuddy else { return }
        guard let user = session, !needsReconnect, user.expiresAt > Date() else {
            requestBindingLogin(.workBuddy)
            return
        }
        clearBinding()
        sheet = .workBuddy
        busyBinding = true
        let request = bindID, epoch = generation
        bindTask = Task {
            defer { finishBindingRequest(request) }
            do {
                let list = try await accounts.keys(user)
                guard isCurrentBinding(.workBuddy, request: request, epoch: epoch) else { return }
                keys = list
                guard let key = list.first(where: \.usable) else {
                    bindingMessage = "没有可用的 API Key，请在蜂桥控制台检查。"
                    return
                }
                selectKey(key.id)
            } catch {
                if isCurrentBinding(.workBuddy, request: request, epoch: epoch) {
                    reportBindingError(error, target: .workBuddy)
                }
            }
        }
    }

    var workBuddyCanWrite: Bool {
        workBuddyApp.installed == true && ["5.11.3", "5.13.2"].contains(workBuddyVersion ?? "")
            && workBuddyStatus.canEdit
    }

    private func workBuddyKey() throws -> String {
        guard sheet == .workBuddy, !busyBinding, !needsReconnect, let user = session,
              user.expiresAt > Date(), let id = selectedKeyID, !models.isEmpty,
              let key = try accounts.cachedModelKey(accountID: user.id, keyID: id),
              Self.keyFingerprint(key) == verifiedBindingKeyFingerprint else { throw DesktopAccountError.invalidKeySelection }
        return key
    }

    func copyWorkBuddyKey() {
        do { bindingMessage = try claudeDesktopGateway.copyKey(workBuddyKey()) ? "已复制，两分钟后自动清除。" : "复制失败。" }
        catch { bindingMessage = error.localizedDescription }
    }

    func changeWorkBuddy(expecting preview: WorkBuddyStatus, selection: Set<String> = [], tools: Set<String> = []) {
        let restoring = sheet == .workBuddyRestore
        guard let library = workBuddyLibrary, !workBuddyBusy, !busyBinding,
              restoring ? !preview.managed.isEmpty : workBuddyCanWrite && sheet == .workBuddy else { return }
        let chosen = models.filter(selection.contains)
        guard restoring || (!chosen.isEmpty && chosen.count == selection.count && tools.isSubset(of: selection)) else {
            bindingMessage = "可选模型已变化，请重新选择。"
            return
        }
        let key: String?
        do { key = restoring ? nil : try workBuddyKey() }
        catch { bindingMessage = error.localizedDescription; return }
        workBuddyBusy = true
        bindingMessage = nil
        workBuddyRevision = UUID()
        let epoch = generation, request = bindID, target = sheet, version = workBuddyVersion
        Task {
            defer { workBuddyBusy = false }
            do {
                if let key {
                    let (_, detected) = await installer.detectWorkBuddy()
                    guard generation == epoch, request == bindID, sheet == target else { return }
                    guard detected == version, workBuddyCanWrite else {
                        throw RouteProblem("WorkBuddy 安装已变化，请关闭窗口并重新检测。")
                    }
                    workBuddyStatus = try await library.apply(models: chosen, key: key, tools: tools, expecting: preview)
                } else {
                    workBuddyStatus = try await library.restore(expecting: preview)
                }
                guard generation == epoch, request == bindID, sheet == target else { return }
                clearBinding()
                sheet = nil
                notice = restoring ? "已移除蜂桥添加的 \(preview.managed.count) 个模型。请检查引用它们的任务。" :
                    "已配置 \(chosen.count) 个蜂桥模型。请在 WorkBuddy「新建任务」中选择一个蜂桥模型，后续新任务可沿用该选择。"
            } catch {
                workBuddyStatus = await library.inspect()
                if request == bindID && sheet == target { bindingMessage = error.localizedDescription }
            }
        }
    }

    private func detectClaudeApp() {
        guard claudeAppDetectionTask == nil, installTasks[.claudeApp] == nil else { return }
        let observedInstall = installIDs[.claudeApp]
        claudeAppDetectionTask = Task {
            defer { claudeAppDetectionTask = nil }
            let status = await installer.detectClaudeApp()
            guard observedInstall == installIDs[.claudeApp] else { return }
            claudeApp.updateInstallation(status)
            claudeApp.detail = claudeApp.installPending ? "等待完成系统安装，再重新检测。" : status.detail
            if status.installed { refreshClaudeDesktopGateway() }
        }
    }
    private func applySnapshot(_ route: RouteSnapshot, to state: inout DesktopToolState, accountID: Int64?) {
        state.source = route.source
        state.path = route.path
        state.detail = route.detail
        state.canRestore = route.canRestore
        state.attribution = route.attribution
        state.canReactivate = route.canReactivate && accountID == session?.id
        state.restoreDestination = route.restoreDestination
    }

    private func setUnknownRoute(_ state: inout DesktopToolState, detail: String) {
        state.source = .unknown
        state.detail = detail
        state.canRestore = false
        state.attribution = nil
        state.canReactivate = false
        state.restoreDestination = nil
    }

    func refreshLegacyClaudeRestore() async {
        guard credentialsReady, !routeJobs.contains(.claude) else { return }
        let revision = routeRevisions[.claude], context = contexts[.claude]
        do {
            if !initializedContexts.contains(.claude), let context { try await applyContext(context, tool: .claude) }
            guard routeRevisions[.claude] == revision, contexts[.claude] == context, !Task.isCancelled else { return }
            initializedContexts.insert(.claude)
            let managed = try await routes.hasManagedClaudeCLI()
            guard routeRevisions[.claude] == revision, contexts[.claude] == context, !Task.isCancelled else { return }
            hasManagedClaudeCLI = managed
        } catch {
            if routeRevisions[.claude] == revision && contexts[.claude] == context && !Task.isCancelled {
                hasManagedClaudeCLI = false
            }
        }
    }

    func openLegacyClaudeRestore() {
        guard hasManagedClaudeCLI, sheet == nil, !routeJobs.contains(.claude) else { return }
        openPage(.home)
        openConflict(.claude)
    }

    var configuredDesktopCount: Int {
        let codex = tools[.codex]?.installed == true && tools[.codex]?.source == .bee
        let claude = claudeApp.installed == true && claudeDesktopStatus?.usingBeeBridge == true
            && claudeDesktopStatus?.canApply == true && claudeDesktopStatus?.conflict == false
        let workBuddy = workBuddyApp.installed == true && !workBuddyStatus.managed.isEmpty
        return (codex ? 1 : 0) + (claude ? 1 : 0) + (workBuddy ? 1 : 0)
    }

    func primaryDesktopAction(for tool: ClientTool) -> DesktopPrimaryAction {
        let target = tool.desktopInstallTarget
        let state = installState(target)
        if installTasks[target] != nil || state.installPending { return .installProgress }
        if state.installed == nil { return .detecting }
        if state.installationUnverified { return .verifyInstallation }
        if state.canInstall { return .install }
        if state.busy || hasBusyDesktopTool(tool) { return .busy }
        return .openApp
    }

    private func hasBusyDesktopTool(_ tool: ClientTool) -> Bool {
        if openingTools.contains(tool) { return true }
        if tool == .codex { return routeJobs.contains(.codex) || openingCLIs.contains(.codex) }
        return claudeDesktopOperation != nil
    }

    func performDesktopAction(_ tool: ClientTool, presentInConnectionCenter: (() -> Void)? = nil) {
        switch primaryDesktopAction(for: tool) {
        case .openApp:
            openTool(tool)
        case .install, .installProgress, .verifyInstallation:
            guard credentialsReady else {
                showCredentialMigration()
                if sheet != nil { presentInConnectionCenter?() }
                return
            }
            let target = tool.desktopInstallTarget
            guard sheet == nil || sheet == .install(target) else { return }
            showInstall(target)
            if sheet != nil { presentInConnectionCenter?() }
        case .detecting, .busy:
            break
        }
    }

    private static func keyFingerprint(_ key: String) -> String { routeDigest(Data(key.utf8)) }

    func openTool(_ tool: ClientTool) {
        let target = tool.desktopInstallTarget
        let state = installState(target)
        guard state.installed == true, !state.busy, !state.installPending,
              installTasks[target] == nil, !hasBusyDesktopTool(tool) else { return }
        notice = nil
        if tool == .claude { claudeDesktopLaunchError = nil }
        openingTools.insert(tool)
        let context = tool == .codex ? contexts[tool] ?? DesktopToolContext() : DesktopToolContext()
        Task {
            defer { openingTools.remove(tool) }
            do {
                try await installer.open(tool, context: context)
                Analytics.capture("tool_opened", properties: ["tool": tool.id, "kind": "app"])
                if tool == .claude { refreshClaudeDesktopGateway() }
            } catch is CancellationError {
                return
            } catch {
                if tool == .claude && sheet?.isClaudeDesktopGateway == true {
                    claudeDesktopLaunchError = error.localizedDescription
                } else {
                    notice = error.localizedDescription
                }
                await detectAfterCurrentProbe(target)
            }
        }
    }

    func openCLI(_ tool: ClientTool) {
        let target = DesktopInstallTarget.tool(tool)
        let state = installState(target)
        let available = tool == .codex ? codexCLI?.installed == true : state.installed == true
        guard tool == .codex, available, !state.busy, !routeJobs.contains(tool), installTasks[target] == nil,
              !openingWithConfiguration(tool) else { return }
        openingCLIs.insert(tool)
        let context = contexts[tool] ?? DesktopToolContext()
        Task {
            defer { openingCLIs.remove(tool) }
            do {
                try await installer.openCLI(tool, context: context)
                Analytics.capture("tool_opened", properties: ["tool": tool.id, "kind": "cli"])
            }
            catch is CancellationError { return }
            catch {
                notice = error.localizedDescription
                await detectAfterCurrentProbe(target)
            }
        }
    }

    func installState(_ target: DesktopInstallTarget) -> DesktopToolState {
        switch target {
        case .workBuddy: workBuddyApp
        case .claudeApp: claudeApp
        case .tool(let tool): tools[tool] ?? DesktopToolState()
        }
    }

    private func updateInstallState(_ target: DesktopInstallTarget, _ update: (inout DesktopToolState) -> Void) {
        switch target {
        case .tool(let tool): update(&tools[tool, default: .init()])
        case .workBuddy: update(&workBuddyApp)
        case .claudeApp: update(&claudeApp)
        }
    }

    func showInstall(_ target: DesktopInstallTarget) {
        guard target != .tool(.claude) else { return }
        let state = installState(target)
        if installTasks[target] != nil || state.installPending || state.installationUnverified {
            sheet = .install(target)
        } else { install(target) }
    }

    func install(_ target: DesktopInstallTarget) {
        let state = installState(target)
        guard target != .tool(.claude), state.canInstall, !state.busy, installTasks[target] == nil,
              !(target.tool.map(hasBusyDesktopTool) ?? workBuddyBusy) else { return }
        let id = UUID()
        installIDs[target] = id
        updateInstallState(target) { state in
            state.busy = true
            state.downloadProgress = nil
            state.detail = "准备从指定来源下载安装程序…"
        }
        Analytics.capture("tool_install_started", properties: ["target": target.id])
        sheet = .install(target)
        installTasks[target] = Task {
            let reportProgress: @Sendable (InstallProgress) -> Void = { [weak self] progress in
                DispatchQueue.main.async {
                    guard let self, self.installIDs[target] == id, self.installTasks[target]?.isCancelled == false else { return }
                    self.updateInstallState(target) {
                        $0.downloadProgress = progress.download
                        $0.detail = progress.detail + (progress.download?.percent.map { " \($0)%" } ?? "")
                    }
                }
            }
            var recheckInstall = false
            do {
                switch target {
                case .tool(let tool): try await installer.install(tool, onProgress: reportProgress)
                case .workBuddy: try await installer.installWorkBuddy(onProgress: reportProgress)
                case .claudeApp: try await installer.installClaudeApp(onProgress: reportProgress)
                }
                updateInstallState(target) { state in
                    state.installPending = true
                    state.detail = "已打开安装程序。完成安装后请重新检测。"
                }
            } catch {
                updateInstallState(target) {
                    $0.detail = Task.isCancelled || error is CancellationError ? "已取消下载。" : error.localizedDescription
                }
                if let failure = error as? InstallerError {
                    recheckInstall = failure == .alreadyAvailable || failure == .unverifiedInstallation
                }
            }
            updateInstallState(target) {
                $0.busy = false
                $0.downloadProgress = nil
            }
            installTasks[target] = nil
            if recheckInstall || installState(target).installPending {
                await detectAfterCurrentProbe(target)
            }
        }
    }
    func endInstallWait(_ target: DesktopInstallTarget) {
        guard installTasks[target] == nil else { return }
        updateInstallState(target) { state in
            state.installPending = false
            state.detail = "已结束安装等待。"
        }
        if sheet == .install(target) { sheet = nil }
        detectInstallation(target)
    }
    func cancelInstall(_ target: DesktopInstallTarget) {
        if let task = installTasks[target] { task.cancel() }
        else if sheet == .install(target) { sheet = nil }
    }

    private func applyContext(_ context: DesktopToolContext, tool: ClientTool) async throws {
        let config = context.configDirectory.isEmpty ? nil : URL(fileURLWithPath: context.configDirectory, isDirectory: true)
        let project = context.projectDirectory.isEmpty ? nil : URL(fileURLWithPath: context.projectDirectory, isDirectory: true)
        try await routes.setContext(tool, configDirectory: config, projectDirectory: project, profile: context.profile.isEmpty ? nil : context.profile)
    }
    func setContext(_ tool: ClientTool, configDirectory: String, projectDirectory: String, profile: String) async -> String? {
        guard !openingWithConfiguration(tool), !routeJobs.contains(tool), !tools[tool, default: .init()].busy else { return "请等待当前工具操作完成。" }
        let item = DesktopToolContext(configDirectory: configDirectory.trimmingCharacters(in: .whitespacesAndNewlines),
                                      projectDirectory: projectDirectory.trimmingCharacters(in: .whitespacesAndNewlines),
                                      profile: profile.trimmingCharacters(in: .whitespacesAndNewlines))
        guard [item.configDirectory,item.projectDirectory].allSatisfy({ $0.isEmpty || $0.hasPrefix("/") }) else { return "请选择绝对目录。" }
        guard recordsWritable else { return "当前本机状态文件不可写，请先恢复文件权限。" }
        let before = contexts[tool] ?? .init()
        beginRouteJob(tool)
        defer { routeJobs.remove(tool); tools[tool, default: .init()].busy = false }
        do {
            try await applyContext(item, tool: tool)
            initializedContexts.insert(tool)
            var updated = records; updated.setContext(item, for: tool)
            try updated.save(to: recordsURL); records = updated; contexts = updated.contexts
            let accountID = session?.id
            let snapshot = try await inspectRoute(routes, tool, accountID)
            var row = tools[tool] ?? .init()
            applySnapshot(snapshot, to: &row, accountID: accountID)
            tools[tool] = row
            return nil
        } catch {
            if contexts[tool] != item { try? await applyContext(before, tool: tool) }
            return error.localizedDescription
        }
    }
    private func accept(_ value: AccountConnection, at date: Date, reauthorized: Bool = false) {
        let expired = value.expiresAt <= Date()
        let newAuthorization = reauthorized || session?.id != value.id || session?.pat != value.pat
        if newAuthorization || expired {
            resetUsage()
            usageAccessDenied = false
            resetWorkspaces()
        }
        if session?.id != value.id || (newAuthorization && (sheet == .claudeDesktopGateway || sheet == .workBuddy)) { clearBinding() }
        session = value; needsReconnect = expired || (needsReconnect && !newAuthorization)
        account = accountInfo(id: value.id, name: value.name, quota: value.quota, rate: value.quotaPerUSD, at: date)
    }
    private func accountInfo(id: Int64, name: String, quota: Int64, rate: Decimal?, at date: Date) -> DesktopAccountInfo {
        let usd = rate.flatMap { $0 > 0 ? Decimal(quota) / $0 : nil }
        return .init(id: id, name: name, balance: usd, updatedAt: date)
    }
    func connect(requestWorkspaceAccess: Bool = false) {
        guard credentialsReady else { showCredentialMigration(); return }
        guard !busyAccount else { return }
        generation = UUID(); let epoch = generation
        let codexLoginPreview = pendingBinding == .bind(.codex) ? pendingCodexLoginPreview : nil
        accountMessage = nil; busyAccount = true; authorizingAccount = true
        accountTask = Task {
            defer {
                if generation == epoch {
                    busyAccount = false; authorizingAccount = false; accountTask = nil
                }
            }
            do {
                if let codexLoginPreview, try await routes.previewCodexBinding() != codexLoginPreview {
                    throw RouteProblem("Codex 配置在核对后发生变化。请重新打开接入面板。")
                }
                let newSession = try await accounts.connect(requestWorkspaceAccess: requestWorkspaceAccess)
                guard generation == epoch else { return }
                let requestedBinding = pendingBinding
                accept(newSession, at: Date(), reauthorized: true); lastAccountAttempt = Date()
                Analytics.capture("account_connected")
                Analytics.logInfo("account connected")
                pendingBinding = nil
                pendingCodexLoginPreview = nil
                sheet = nil
                notice = "已连接蜂桥账户。"
                switch requestedBinding {
                case .bind(let tool): retryBinding(tool, previouslyReviewed: codexLoginPreview)
                case .workBuddy: configureWorkBuddy()
                case .claudeDesktopGateway: openClaudeDesktopGateway()
                default: break
                }
                refreshWorkspaceDirectory()
                if page == .usage { fetchUsage() } else { fetchOverview() }
            } catch {
                guard generation == epoch, !Task.isCancelled else { return }
                accountMessage = error.localizedDescription
            }
        }
    }
    func cancelLogin() {
        pendingBinding = nil
        pendingCodexLoginPreview = nil
        generation = UUID(); accounts.cancel(); accountTask?.cancel(); accountTask = nil; busyAccount = false
        authorizingAccount = false
        resetUsage(); clearBinding(); resetWorkspaces()
    }
    func disconnect() {
        guard credentialsReady else { return }
        cancelLogin()
        do {
            try accounts.disconnect()
            // Captured before `session = nil` below resets the analytics identity.
            Analytics.capture("account_disconnected")
            Analytics.logInfo("account disconnected")
            if let id = account?.id { records.forget(accountID: id); saveRecords() }
            account = nil; session = nil; accountMessage = nil; needsReconnect = false; sheet = nil
            notice = "账户已在此 Mac 断开。已配置工具可以从连接中心恢复。"
        } catch { accountMessage = error.localizedDescription }
    }
    func refresh() {
        refreshAccount()
        refreshWorkspaceDirectory()
        guard workspace.pending == nil else { return }
        if let membership = workspace.membership {
            selectWorkspace(membership, range: workspace.range, force: true)
            return
        }
        if page == .usage { fetchUsage(.manual) }
        else if page == .home { fetchOverview(force: true) }
    }
    private func refreshAccount() {
        guard let previous = session, !busyAccount else { return }
        let epoch = generation; busyAccount = true; lastAccountAttempt = Date()
        accountTask = Task {
            defer { if generation == epoch { busyAccount = false; accountTask = nil } }
            do {
                let fresh = try await accounts.refresh(previous)
                guard generation == epoch else { return }
                accept(fresh, at: Date()); accountMessage = nil
            } catch {
                guard generation == epoch, !Task.isCancelled else { return }
                accountMessage = error.localizedDescription
                if (error as? DesktopAccountError)?.requiresReconnect == true {
                    needsReconnect = true; resetUsage(); resetWorkspaces()
                }
            }
        }
    }
    func refreshWorkspaceDirectory() {
        guard let user = session, !needsReconnect, user.expiresAt > Date(), directoryTask == nil else { return }
        let epoch = generation
        directoryID = UUID()
        let request = directoryID
        directoryTask = Task {
            defer { if directoryID == request { directoryTask = nil } }
            do {
                guard let directory = try await accounts.workspaceDirectory(user) else { return }
                guard directoryID == request, generation == epoch, !Task.isCancelled else { return }
                applyWorkspaceDirectory(directory, user: user)
            } catch {
                guard directoryID == request, generation == epoch, !Task.isCancelled else { return }
                let problem = error as? WorkspaceError ?? .unavailable
                workspace.directoryError = problem
                if problem == .consentRequired || problem == .unauthorized {
                    stopWorkspaceRequest()
                    workspaceCache = [:]
                    let message = workspace.active != nil ? problem.localizedDescription : nil
                    workspace = .init(directoryError: problem, message: message)
                    clearWorkBindingAccess()
                }
            }
        }
    }

    private func applyWorkspaceDirectory(_ directory: WorkspaceDirectory, user: AccountConnection) {
        let members = Set(directory.items.map { $0.identity(accountID: user.id) })
        workspaceCache = workspaceCache.filter { members.contains($0.key.identity) }
        var next = workspace
        next.directory = directory
        next.directoryError = nil
        var reload: (membership: WorkspaceMembership, range: WorkspaceRange)?
        if let pending = next.pending, !directory.items.contains(pending) {
            if let refreshed = directory.items.first(where: pending.matchesMember) {
                reload = (refreshed, pendingWorkspaceRange ?? next.range)
            }
            stopWorkspaceRequest()
            next.pending = nil
            next.failed = nil
            next.failedRange = nil
        }
        if let active = next.active, !directory.items.contains(active.membership) {
            if let refreshed = directory.items.first(where: active.membership.matchesMember) {
                // The work account is the same. Keep its last snapshot visible while the new member version is read.
                next.stale = true
                if next.pending == nil, reload == nil { reload = (refreshed, active.range) }
            } else {
                next.active = nil
                next.stale = false
                next.message = "此工作空间的成员资格已失效，已切回个人空间。"
                if records.preferredWorkspace(accountID: user.id) == active.membership.id {
                    records.preferWorkspace(nil, accountID: user.id)
                    saveRecords()
                }
            }
        }
        let lostActive = workspace.active != nil && next.active == nil
        workspace = next
        if let binding = workBinding, !directory.items.contains(binding.membership) || !directory.workKeysEnabled {
            clearWorkBindingAccess()
        }
        if restoreWorkspacePreference {
            restoreWorkspacePreference = false
            if let preferred = records.preferredWorkspace(accountID: user.id),
               let membership = directory.items.first(where: { $0.id == preferred }) {
                selectWorkspace(membership)
            }
        } else if let reload {
            selectWorkspace(reload.membership, range: reload.range, force: true)
        } else if lostActive {
            if page == .usage { fetchUsage() } else { fetchOverview() }
        }
    }

    var canSelectWorkspace: Bool { sheet == nil && !authorizingAccount }

    func selectWorkspace(_ requestedMembership: WorkspaceMembership?, range: WorkspaceRange = .week, force: Bool = false) {
        guard let user = session, !needsReconnect, user.expiresAt > Date() else { return }
        guard let requestedMembership else {
            stopWorkspaceRequest()
            workspace = .init(directory: workspace.directory, directoryError: workspace.directoryError)
            restoreWorkspacePreference = false
            rememberWorkspace(nil, accountID: user.id)
            if page == .usage { fetchUsage() } else { fetchOverview() }
            return
        }
        guard let membership = workspace.items.first(where: requestedMembership.matchesMember) else { return }
        if !force && workspace.pending == nil && workspace.membership == membership && workspace.range == range { return }
        let changedSpace = workspace.membership?.matchesMember(membership) != true
        stopWorkspaceRequest()
        pendingWorkspaceRange = range
        let request = workspaceID
        let epoch = generation
        let cacheKey = WorkspaceCacheKey(identity: membership.identity(accountID: user.id), range: range)
        workspace.pending = membership
        workspace.failed = nil
        workspace.failedRange = nil
        workspace.message = nil
        workspaceTask = Task {
            defer {
                if workspaceID == request {
                    workspaceTask = nil
                    pendingWorkspaceRange = nil
                }
            }
            do {
                let value = try await accounts.workspaceSummary(user, workspace: membership, range: range)
                guard workspaceID == request, generation == epoch, workspace.items.contains(membership), !Task.isCancelled else { return }
                let snapshot = WorkspaceSnapshot(membership: membership, summary: value, range: range, updatedAt: Date())
                workspaceCache[cacheKey] = snapshot
                var complete = workspace
                complete.active = snapshot
                complete.pending = nil
                complete.stale = false
                if changedSpace { complete.message = "已切换至\(membership.name)。" }
                workspace = complete
                if changedSpace {
                    Task { [weak self] in
                        try? await Task.sleep(for: .seconds(3))
                        guard let self, self.workspaceID == request, self.workspace.failed == nil else { return }
                        self.workspace.message = nil
                    }
                }
                restoreWorkspacePreference = false
                rememberWorkspace(membership.id, accountID: user.id)
            } catch {
                guard workspaceID == request, generation == epoch, !Task.isCancelled else { return }
                var failed = workspace
                failed.pending = nil
                failed.failed = membership
                failed.failedRange = range
                failed.message = error.localizedDescription
                if failed.membership == membership && failed.range == range, let cached = workspaceCache[cacheKey],
                   (error as? WorkspaceError) == .unavailable {
                    failed.active = cached
                    failed.stale = true
                }
                workspace = failed
                if let failure = error as? WorkspaceError,
                   [.membershipLost, .consentRequired, .unauthorized].contains(failure) {
                    refreshWorkspaceDirectory()
                }
            }
        }
    }

    func retryWorkspace() {
        if let target = workspace.failed, let range = workspace.failedRange {
            selectWorkspace(target, range: range, force: true)
        } else {
            refreshWorkspaceDirectory()
        }
    }

    private func rememberWorkspace(_ id: UUID?, accountID: Int64) {
        guard records.preferredWorkspace(accountID: accountID) != id else { return }
        records.preferWorkspace(id, accountID: accountID)
        saveRecords()
    }

    private func stopWorkspaceRequest() {
        workspaceID = UUID()
        workspaceTask?.cancel()
        workspaceTask = nil
        pendingWorkspaceRange = nil
    }

    private func resetWorkspaces() {
        clearWorkBindingAccess()
        stopWorkspaceRequest()
        directoryID = UUID()
        directoryTask?.cancel()
        directoryTask = nil
        workspaceCache = [:]
        workspace = .init()
        restoreWorkspacePreference = true
    }

    private func usableUsageSession() -> AccountConnection? {
        guard let user = session, !needsReconnect else { return nil }
        guard user.expiresAt > Date() else {
            reportUsageError(DesktopUsageError.unauthorized)
            return nil
        }
        return user
    }

    private func fetchOverview(force: Bool = false) {
        guard let user = usableUsageSession(), (force || !usageAccessDenied), overviewTask == nil else { return }
        let now = ContinuousClock.now
        if !force, let lastOverviewAttempt, now - lastOverviewAttempt < .seconds(60) { return }
        lastOverviewAttempt = now
        overviewID = UUID(); let id = overviewID, epoch = generation
        overviewTask = Task {
            defer { if overviewID == id { overviewTask = nil } }
            do {
                let report = try await stats.overview(accountID: user.id, pat: user.pat, quotaPerUSD: user.quotaPerUSD, force: force)
                guard generation == epoch, overviewID == id, !Task.isCancelled, usableUsageSession() != nil else { return }
                usageAccessDenied = false
                overview = report
            } catch {
                if epoch == generation, overviewID == id, !Task.isCancelled,
                   (error as? DesktopUsageError)?.invalidatesAccount == true { reportUsageError(error) }
            }
        }
    }
    private func resetUsage() {
        overviewID = UUID(); overviewTask?.cancel(); overviewTask = nil; overview = nil; lastOverviewAttempt = nil
        usageID = UUID(); usageTask?.cancel(); usageTask = nil; busyUsage = false; usage = nil; usageMessage = nil
        usageCalendar = []; usageCalendarSpan = .month
    }
    func showUsage(range: UsageRange) {
        guard usageRange != range else { return }
        usage = nil
        usageRange = range
        fetchUsage(selectionChanged: true)
    }
    func showUsageCalendar(span: UsageCalendarSpan) {
        guard usageCalendarSpan != span else { return }
        usageCalendar = []
        usageCalendarSpan = span
        fetchUsage(selectionChanged: true)
    }
    func autoRefreshUsage() {
        guard page == .usage, workspace.pending == nil else { return }
        if workspace.active != nil {
            if let session, session.expiresAt <= Date() {
                needsReconnect = true
                resetUsage()
                resetWorkspaces()
                accountMessage = DesktopAccountError.invalidPAT.localizedDescription
            } else {
                refresh()
            }
            return
        }
        fetchUsage(.periodic)
    }

    private enum UsageRefresh { case open, manual, periodic }

    private func fetchUsage(_ refresh: UsageRefresh = .open, selectionChanged: Bool = false) {
        guard let user = usableUsageSession(), refresh == .manual || !usageAccessDenied else { return }
        if !selectionChanged {
            if busyUsage { return }
            if refresh == .open, let usage, usageMessage == nil, Date().timeIntervalSince(usage.updatedAt) < 60 { return }
        }
        let range = usageRange, span = usageCalendarSpan
        usageID = UUID(); let id = usageID; let epoch = generation
        usageTask?.cancel(); busyUsage = true; usageMessage = nil
        usageTask = Task {
            defer { if usageID == id { busyUsage = false; usageTask = nil } }
            do {
                let report: UsageReport
                switch refresh {
                case .open:
                    report = try await stats.load(accountID: user.id, pat: user.pat, range: range,
                                                  quotaPerUSD: user.quotaPerUSD, calendarSpan: span)
                case .manual:
                    report = try await stats.refresh(accountID: user.id, pat: user.pat, range: range,
                                                     quotaPerUSD: user.quotaPerUSD, calendarSpan: span)
                case .periodic:
                    report = try await stats.refreshRecent(accountID: user.id, pat: user.pat, range: range,
                                                           quotaPerUSD: user.quotaPerUSD, calendarSpan: span)
                }
                guard epoch == generation, id == usageID, !Task.isCancelled, usableUsageSession() != nil else { return }
                usageAccessDenied = false
                usage = report
                usageCalendar = report.calendar
                usageMessage = report.isStale ? "显示上次同步的数据。" : nil
            } catch {
                guard epoch == generation, id == usageID, !Task.isCancelled else { return }
                if usableUsageSession() != nil { reportUsageError(error) }
            }
        }
    }
    private func reportUsageError(_ error: Error) {
        if let failure = error as? DesktopUsageError, failure.invalidatesAccount {
            resetUsage()
            if failure == .forbidden { usageAccessDenied = true }
            else { needsReconnect = true; resetWorkspaces() }
        }
        usageMessage = error.localizedDescription
    }
    private func clearBinding() {
        bindID = UUID(); bindTask?.cancel(); bindTask = nil; busyBinding = false
        keys = []; selectedKeyID = nil; selectedModel = ""; models = []; bindingMessage = nil
        hasVerifiedCodexKey = false; hasVerifiedClaudeDesktopKey = false; claudeDesktopAliasTarget = ""
        verifiedBindingKeyFingerprint = nil
        clearCodexBindingPreview()
    }

    private func clearCodexBindingPreview() {
        codexBindingPreview = nil
        acceptsSeparateCodexProvider = false
    }

    private func clearRestorePreview() {
        previewID = UUID(); restorePreview = nil; restoreOptions = nil; restoreMessage = nil; busyRestorePreview = false
    }

    func dismissSheet() {
        guard !migratingCredentials, workBinding?.phase != .applying,
              !workBuddyBusy || (sheet != .workBuddy && sheet != .workBuddyRestore),
              sheet?.isClaudeDesktopGateway != true || claudeDesktopOperation == nil else { return }
        closeWorkBinding()
        pendingBinding = nil
        pendingCodexLoginPreview = nil
        clearBinding()
        clearRestorePreview()
        sheet = nil
    }

    func openClaudeDesktopGateway() {
        guard claudeApp.installed == true, !claudeApp.busy, claudeDesktopOperation == nil,
              sheet == nil || sheet == .account || sheet == .claudeDesktopRestore
                || (sheet == .claudeDesktopGateway && !busyBinding) else { return }
        claudeDesktopResult = nil
        recheckClaudeDesktopGateway()
        let target = DesktopSheet.claudeDesktopGateway
        guard let user = session, !needsReconnect, user.expiresAt > Date() else { requestBindingLogin(target); return }
        clearBinding()
        pendingBinding = nil
        claudeDesktopLaunchError = nil
        sheet = target
        busyBinding = true
        let request = bindID, epoch = generation
        bindTask = Task {
            defer { finishBindingRequest(request) }
            do {
                guard isCurrentBinding(target, request: request, epoch: epoch) else { return }
                let list = try await accounts.keys(user)
                guard isCurrentBinding(target, request: request, epoch: epoch) else { return }
                keys = list
                for key in list where key.usable {
                    guard isCurrentBinding(target, request: request, epoch: epoch) else { return }
                    let options: [String]
                    do {
                        options = try await accounts.claudeDesktopModels(user, keyID: key.id)
                    } catch DesktopAccountError.modelKeyRejected {
                        continue
                    } catch DesktopAccountError.modelCompatibilityPending(.claude) {
                        continue
                    } catch DesktopAccountError.noMessagesModels {
                        continue
                    }
                    guard isCurrentBinding(target, request: request, epoch: epoch) else { return }
                    verifiedBindingKeyFingerprint = try bindingKeyFingerprint(accountID: user.id, keyID: key.id)
                    selectedKeyID = key.id
                    models = options
                    hasVerifiedClaudeDesktopKey = true
                    return
                }
                if isCurrentBinding(target, request: request, epoch: epoch) {
                    bindingMessage = "未找到支持 Messages 的可用 API Key。请选择其他 Key 或在蜂桥检查 Key 状态。"
                }
            } catch {
                guard isCurrentBinding(target, request: request, epoch: epoch) else { return }
                reportBindingError(error, target: target)
            }
        }
    }

    func openClaudeDesktopRestore() {
        guard claudeDesktopOperation == nil, sheet == nil || sheet?.isClaudeDesktopGateway == true else { return }
        clearBinding()
        claudeDesktopLaunchError = nil
        sheet = .claudeDesktopRestore
        recheckClaudeDesktopGateway()
    }

    func recheckClaudeDesktopGateway() {
        guard credentialsReady else { return }
        guard claudeDesktopOperation == nil else { return }
        claudeDesktopOperationError = nil
        refreshClaudeDesktopGateway()
    }

    private func refreshClaudeDesktopGateway() {
        guard let library = claudeDesktopLibrary, claudeDesktopOperation == nil, !checkingClaudeDesktopGateway else { return }
        checkingClaudeDesktopGateway = true
        Task {
            defer { checkingClaudeDesktopGateway = false }
            await readClaudeDesktopGateway(library)
        }
    }

    private func readClaudeDesktopGateway(_ library: ClaudeDesktopGatewayLibrary) async {
        do {
            let status = try await library.inspect()
            if !status.canApply || status.conflict || status.canRecover || status.usingBeeBridge != claudeDesktopStatus?.usingBeeBridge
                || status.activeProfileName != claudeDesktopStatus?.activeProfileName || status.model != claudeDesktopStatus?.model
                || status.modelDiscoveryDisabled != claudeDesktopStatus?.modelDiscoveryDisabled {
                claudeDesktopResult = nil
            }
            if let previous = claudeDesktopStatus, status.matchesLocalConfiguration(previous) {
                claudeDesktopProcessesNeedingRestart.formIntersection(status.runningProcessIDs)
            } else {
                claudeDesktopProcessesNeedingRestart.removeAll()
            }
            claudeDesktopNeedsRestart = status.waitingForRelaunch || !claudeDesktopProcessesNeedingRestart.isEmpty
            claudeDesktopStatus = status
        } catch {
            claudeDesktopProcessesNeedingRestart.removeAll()
            claudeDesktopNeedsRestart = false
            claudeDesktopStatus = nil
            claudeDesktopResult = nil
            if claudeDesktopOperationError == nil { claudeDesktopOperationError = "无法读取 Claude Desktop 的本机 Gateway 配置。" }
        }
    }

    var canApplyClaudeDesktopGateway: Bool {
        canPrepareClaudeDesktopGateway && canModifyClaudeDesktopGateway && claudeDesktopStatus?.canApply == true
    }

    var canRestoreClaudeDesktopGateway: Bool {
        canModifyClaudeDesktopGateway && claudeDesktopStatus?.canRestore == true
    }

    var canRecoverClaudeDesktopGateway: Bool {
        canModifyClaudeDesktopGateway && claudeDesktopStatus?.canRecover == true
    }

    private var canModifyClaudeDesktopGateway: Bool {
        claudeDesktopLibrary != nil && claudeDesktopStatus?.conflict == false && !checkingClaudeDesktopGateway
            && claudeDesktopOperation == nil && !openingTools.contains(.claude)
    }

    func applyClaudeDesktopGateway() {
        guard canApplyClaudeDesktopGateway, let library = claudeDesktopLibrary,
              let expected = claudeDesktopStatus,
              let user = session, let id = selectedKeyID, let selected = keys.first(where: { $0.id == id }) else { return }
        let target = DesktopSheet.claudeDesktopGateway
        guard user.expiresAt > Date() else { reportBindingError(DesktopAccountError.invalidPAT, target: target); return }
        let model = claudeDesktopExplicitModel, request = bindID, epoch = generation
        startClaudeDesktopOperation(.apply)
        bindTask = Task {
            defer {
                claudeDesktopOperation = nil
                finishBindingRequest(request)
            }
            let key: String
            do {
                guard isCurrentBinding(target, request: request, epoch: epoch) else { return }
                let verified = try cachedClaudeDesktopKey(accountID: user.id, keyID: id)
                key = try await accounts.modelKey(user, keyID: id)
                guard isCurrentBinding(target, request: request, epoch: epoch), let current = session,
                      current.id == user.id, current.pat == user.pat, selectedKeyID == id,
                      claudeDesktopExplicitModel == model else { return }
                guard current.expiresAt > Date() else { throw DesktopAccountError.invalidPAT }
                guard key == verified, key != user.pat else {
                    hasVerifiedClaudeDesktopKey = false
                    models = []; selectedModel = ""; claudeDesktopAliasTarget = ""
                    bindingMessage = "所选 API Key 已变化。请重新验证此 Key 后再应用。"
                    return
                }
            } catch {
                if isCurrentBinding(target, request: request, epoch: epoch) && !(error is CancellationError) {
                    reportBindingError(error, target: target)
                }
                return
            }
            let attribution = ToolKeyAttribution.personal(accountID: user.id, key: selected, excluding: key)
            await finishClaudeDesktopOperation(.apply, library: library, expected: expected, model: model?.name) {
                try await library.apply(model: model?.name, behavesAs: model?.behavesAs, key: key, expecting: expected,
                                        attribution: attribution)
            }
        }
    }

    var claudeDesktopRestorePreview: ClaudeDesktopGatewayStatus? {
        guard sheet == .claudeDesktopRestore, !checkingClaudeDesktopGateway else { return nil }
        return claudeDesktopStatus
    }

    var canConfirmClaudeDesktopRestore: Bool {
        canRestoreClaudeDesktopGateway && claudeDesktopRestorePreview?.canRestore == true
    }

    func confirmClaudeDesktopRestore(expecting preview: ClaudeDesktopGatewayStatus? = nil) {
        guard canConfirmClaudeDesktopRestore, let library = claudeDesktopLibrary,
              let expected = preview ?? claudeDesktopRestorePreview, expected.canRestore else { return }
        startClaudeDesktopOperation(.restore)
        Task {
            defer { claudeDesktopOperation = nil }
            await finishClaudeDesktopOperation(.restore, library: library, expected: expected) {
                try await library.restore(expecting: expected)
            }
        }
    }

    func recoverClaudeDesktopGateway() {
        guard canRecoverClaudeDesktopGateway,
              let library = claudeDesktopLibrary, let expected = claudeDesktopStatus else { return }
        startClaudeDesktopOperation(.recover)
        Task {
            defer { claudeDesktopOperation = nil }
            await finishClaudeDesktopOperation(.recover, library: library, expected: expected) {
                try await library.recover(expecting: expected)
            }
        }
    }

    private func startClaudeDesktopOperation(_ operation: DesktopGatewayOperation) {
        if operation == .apply { bindingMessage = nil }
        claudeDesktopOperationError = nil
        claudeDesktopResult = nil
        claudeDesktopOperation = operation
    }

    private func finishClaudeDesktopOperation(_ operation: DesktopGatewayOperation, library: ClaudeDesktopGatewayLibrary,
                                              expected: ClaudeDesktopGatewayStatus, model: String? = nil,
                                              action: () async throws -> ClaudeDesktopGatewayStatus) async {
        do {
            let status = try await action()
            claudeDesktopStatus = status
            let matches: Bool
            switch operation {
            case .apply:
                matches = status.usingBeeBridge && status.canRestore && !status.modelDiscoveryDisabled
                    && status.model.map { Data($0.utf8) } == model.map { Data($0.utf8) }
            case .restore:
                matches = !status.usingBeeBridge && !status.canRestore
                    && expected.originalProfileName.map { $0 == status.activeProfileName } != false
            case .recover:
                matches = status.canApply
            }
            if matches && status.canApply && !status.conflict && !status.canRecover {
                claudeDesktopResult = operation
                Analytics.capture("claude_desktop_gateway_changed", properties: ["operation": String(describing: operation)])
                claudeDesktopProcessesNeedingRestart = status.runningProcessIDs
                claudeDesktopNeedsRestart = status.waitingForRelaunch || status.isRunning
            } else {
                claudeDesktopOperationError = "Claude Desktop 配置回读与预期不符。请核对当前 Profile。"
            }
        } catch is CancellationError {
            return
        } catch {
            claudeDesktopOperationError = (error as? LocalizedError)?.errorDescription
                ?? "无法确认 Claude Desktop 本机配置操作的结果。请核对当前 Profile。"
            await readClaudeDesktopGateway(library)
        }
    }

    var claudeDesktopExplicitModel: ClaudeDesktopGateway.Model? {
        guard !selectedModel.isEmpty else { return nil }
        return .init(name: selectedModel, behavesAs: claudeDesktopAliasTarget.isEmpty ? nil : claudeDesktopAliasTarget)
    }

    var canPrepareClaudeDesktopGateway: Bool {
        guard sheet == .claudeDesktopGateway, claudeApp.installed == true, !claudeApp.busy,
              !busyBinding, claudeDesktopOperation == nil, session != nil, !needsReconnect, let id = selectedKeyID,
              keys.contains(where: { $0.id == id && $0.usable }), hasVerifiedClaudeDesktopKey else { return false }
        if let model = claudeDesktopExplicitModel { return model.isValid() }
        return claudeDesktopAliasTarget.isEmpty
    }

    func claudeDesktopImportProfile() -> Data? {
        guard canPrepareClaudeDesktopGateway, let user = session, let id = selectedKeyID else { return nil }
        guard user.expiresAt > Date() else {
            reportBindingError(DesktopAccountError.invalidPAT, target: .claudeDesktopGateway)
            return nil
        }
        do {
            let key = try cachedClaudeDesktopKey(accountID: user.id, keyID: id)
            return try ClaudeDesktopGateway.importProfile(model: claudeDesktopExplicitModel, excluding: key)
        } catch {
            reportBindingError(error, target: .claudeDesktopGateway)
            return nil
        }
    }

    func copyClaudeDesktopGatewayKey() {
        guard canPrepareClaudeDesktopGateway, let user = session, let id = selectedKeyID else { return }
        guard user.expiresAt > Date() else {
            reportBindingError(DesktopAccountError.invalidPAT, target: .claudeDesktopGateway)
            return
        }
        do {
            let key = try cachedClaudeDesktopKey(accountID: user.id, keyID: id)
            bindingMessage = claudeDesktopGateway.copyKey(key)
                ? "已复制所选 Key，请粘贴到 Claude Desktop 的 Gateway API key。"
                : "无法复制 API Key，请重试。"
        } catch {
            reportBindingError(error, target: .claudeDesktopGateway)
        }
    }

    private func cachedClaudeDesktopKey(accountID: Int64, keyID: Int64) throws -> String {
        do {
            guard let key = try accounts.cachedModelKey(accountID: accountID, keyID: keyID) else {
                throw DesktopAccountError.localStorage
            }
            guard Self.keyFingerprint(key) == verifiedBindingKeyFingerprint else {
                throw RouteProblem("所选 API Key 已变化。请重新验证此 Key 后再应用。")
            }
            return key
        } catch {
            hasVerifiedClaudeDesktopKey = false
            throw error
        }
    }

    private func bindingKeyFingerprint(accountID: Int64, keyID: Int64) throws -> String {
        guard let key = try accounts.cachedModelKey(accountID: accountID, keyID: keyID) else {
            throw DesktopAccountError.localStorage
        }
        return Self.keyFingerprint(key)
    }

    func openConflict(_ tool: ClientTool) {
        guard tool == .codex || hasManagedClaudeCLI else { return }
        sheet = .conflict(tool)
        prepareRestore(tool)
    }

    func prepareRestore(_ tool: ClientTool) {
        guard sheet == .conflict(tool) else { return }
        clearRestorePreview()
        let request = previewID
        busyRestorePreview = true
        Task {
            defer { if previewID == request, sheet == .conflict(tool) { busyRestorePreview = false } }
            do {
                guard initializedContexts.contains(tool) else {
                    throw RouteProblem("请先核对并保存此工具的配置位置，再重新读取。")
                }
                if tool == .claude {
                    guard try await routes.hasManagedClaudeCLI() else {
                        if previewID == request { hasManagedClaudeCLI = false }
                        throw RouteProblem("没有可恢复的受管 Claude Code CLI 配置。")
                    }
                    let accountID = session?.id
                    let snapshot = try await inspectRoute(routes, tool, accountID)
                    guard previewID == request, sheet == .conflict(tool) else { return }
                    var row = tools[tool] ?? .init()
                    applySnapshot(snapshot, to: &row, accountID: accountID)
                    tools[tool] = row
                }
                let options = try await routes.restoreOptions(tool)
                guard previewID == request, sheet == .conflict(tool) else { return }
                restoreOptions = options
                restorePreview = options.preview
                restoreMessage = options.message
            } catch {
                if previewID == request, sheet == .conflict(tool) {
                    restoreMessage = error.localizedDescription
                }
            }
        }
    }

    func selectRestorePreview(_ preview: RouteRestorePreview, for tool: ClientTool) {
        guard sheet == .conflict(tool), !busyRestorePreview, !routeJobs.contains(tool),
              [restoreOptions?.preview?.id, restoreOptions?.earlier?.id].contains(preview.id) else { return }
        restoreMessage = restoreOptions?.message
        restorePreview = preview
    }

    func selectRestoreBackup(_ url: URL, for tool: ClientTool) {
        guard tool == .claude, sheet == .conflict(tool), restoreOptions?.canSelectBackup == true,
              hasManagedClaudeCLI, !routeJobs.contains(tool), !openingWithConfiguration(tool) else { return }
        previewID = UUID(); let request = previewID
        restorePreview = nil; restoreMessage = nil; busyRestorePreview = true
        Task {
            defer { if previewID == request, sheet == .conflict(tool) { busyRestorePreview = false } }
            do {
                guard try await routes.hasManagedClaudeCLI() else {
                    if previewID == request { hasManagedClaudeCLI = false }
                    throw RouteProblem("没有可恢复的受管 Claude Code CLI 配置。")
                }
                let preview = try await routes.previewClaudeBackup(url)
                if previewID == request, sheet == .conflict(tool) { restorePreview = preview }
            } catch {
                if previewID == request, sheet == .conflict(tool) { restoreMessage = error.localizedDescription }
            }
        }
    }

    func restoreBackupPickerFailed(_ tool: ClientTool) {
        guard sheet == .conflict(tool) else { return }
        previewID = UUID(); restorePreview = nil; busyRestorePreview = false
        restoreMessage = "无法打开所选备份。请重新选择 Claude Code 设置文件。"
    }

    private func availableBindingRoute(_ tool: ClientTool) -> DesktopToolState? {
        guard let row = tools[tool], row.installed == true, !row.busy,
              !routeJobs.contains(tool), !openingWithConfiguration(tool) else { return nil }
        return row
    }

    private func availableRestoreRoute(_ tool: ClientTool) -> DesktopToolState? {
        if tool == .claude, hasManagedClaudeCLI && !routeJobs.contains(tool) { return tools[tool] ?? DesktopToolState() }
        if let row = availableBindingRoute(tool) { return row }
        // Installing or launching a verified binary is independent of editing Codex's local TOML.
        guard tool == .codex, let row = tools[tool], row.installationUnverified,
              row.restoreDestination != nil, !row.busy, !routeJobs.contains(tool),
              !openingWithConfiguration(tool) else { return nil }
        return row
    }

    func selectSource(_ source: ToolSource, for tool: ClientTool) {
        if tool == .claude {
            if source == .official { openLegacyClaudeRestore() }
            return
        }
        guard sheet == nil, let row = availableRestoreRoute(tool), row.source != source else { return }
        if source == .official || row.source == .conflict || row.restoreDestination == .bee {
            openConflict(tool)
        } else if source == .bee {
            retryBinding(tool)
        }
    }

    private func requestBindingLogin(_ target: DesktopSheet) {
        pendingCodexLoginPreview = target == .bind(.codex) ? codexBindingPreview : nil
        clearBinding()
        pendingBinding = target
        sheet = .account
    }

    var codexBindingNeedsLogin: Bool {
        guard let session else { return true }
        return needsReconnect || session.expiresAt <= Date()
    }

    var hasConfirmedCodexBindingPreview: Bool {
        guard let codexBindingPreview else { return false }
        return !codexBindingPreview.createsSeparateProvider || acceptsSeparateCodexProvider
    }

    func continueCodexBindingLogin() {
        guard sheet == .bind(.codex), !busyBinding, codexBindingNeedsLogin, hasConfirmedCodexBindingPreview else { return }
        requestBindingLogin(.bind(.codex))
    }

    func retryBinding(_ tool: ClientTool, previouslyReviewed: CodexBindingPreview? = nil) {
        guard tool == .codex, let row = availableBindingRoute(tool),
              sheet == nil || sheet == .account || (sheet == .bind(tool) && !busyBinding) else { return }
        if row.source == .conflict {
            dismissSheet()
            openConflict(tool)
            return
        }
        let target = DesktopSheet.bind(tool)
        clearBinding()
        pendingBinding = nil
        pendingCodexLoginPreview = nil
        sheet = target
        busyBinding = true
        let request = bindID, epoch = generation
        bindTask = Task {
            defer { finishBindingRequest(request) }
            do {
                let preview = try await routes.previewCodexBinding()
                guard request == bindID, epoch == generation, sheet == target, !Task.isCancelled else { return }
                codexBindingPreview = preview
                acceptsSeparateCodexProvider = preview.createsSeparateProvider && preview == previouslyReviewed
                guard let user = session, !codexBindingNeedsLogin else {
                    if hasConfirmedCodexBindingPreview { requestBindingLogin(target) }
                    return
                }
                let list = try await accounts.keys(user)
                guard isCurrentBinding(target, request: request, epoch: epoch) else { return }
                keys = list
                let saved = records.binding(accountID: user.id, tool: tool)
                let preferred = list.first { $0.id == saved?.keyID && $0.usable }
                guard let key = preferred ?? list.first(where: \.usable) else {
                    bindingMessage = "没有可用的模型 Key。请在蜂桥控制台检查额度和状态。"
                    return
                }
                selectKey(key.id)
            } catch {
                guard request == bindID, epoch == generation, sheet == target, !Task.isCancelled else { return }
                reportBindingError(error, target: target)
            }
        }
    }

    func selectKey(_ id: Int64) {
        guard let target = sheet, let user = session, !needsReconnect,
              keys.contains(where: { $0.id == id && $0.usable }) else { return }
        let selectionReady = target == .claudeDesktopGateway ? hasVerifiedClaudeDesktopKey : hasVerifiedCodexKey
        if id == selectedKeyID && (busyBinding || selectionReady) { return }
        let saved: ToolBinding?
        switch target {
        case .bind(let current):
            guard current == .codex else { return }
            saved = records.binding(accountID: user.id, tool: current)
        case .workBuddy:
            guard !workBuddyBusy else { return }
            saved = nil
        case .claudeDesktopGateway:
            guard claudeDesktopOperation == nil else { return }
            saved = nil
        default: return
        }
        bindTask?.cancel()
        bindID = UUID()
        let request = bindID, epoch = generation
        hasVerifiedCodexKey = false; hasVerifiedClaudeDesktopKey = false; claudeDesktopAliasTarget = ""
        verifiedBindingKeyFingerprint = nil
        selectedKeyID = id; models = []; selectedModel = ""; busyBinding = true; bindingMessage = nil
        bindTask = Task {
            defer { finishBindingRequest(request) }
            do {
                guard isCurrentBinding(target, request: request, epoch: epoch) else { return }
                if target == .workBuddy {
                    let options = try await accounts.workBuddyModels(user, keyID: id)
                    guard isCurrentBinding(target, request: request, epoch: epoch) else { return }
                    verifiedBindingKeyFingerprint = try bindingKeyFingerprint(accountID: user.id, keyID: id)
                    models = options
                    return
                }
                if target == .claudeDesktopGateway {
                    let options = try await accounts.claudeDesktopModels(user, keyID: id)
                    guard isCurrentBinding(target, request: request, epoch: epoch) else { return }
                    verifiedBindingKeyFingerprint = try bindingKeyFingerprint(accountID: user.id, keyID: id)
                    models = options
                    hasVerifiedClaudeDesktopKey = true
                    return
                }
                let options = try await accounts.codexDesktopModels(user, keyID: id)
                guard isCurrentBinding(target, request: request, epoch: epoch) else { return }
                verifiedBindingKeyFingerprint = try bindingKeyFingerprint(accountID: user.id, keyID: id)
                models = options
                hasVerifiedCodexKey = true
                if let saved, saved.keyID == id, let model = saved.model, options.contains(model) {
                    selectedModel = model
                }
            } catch {
                guard isCurrentBinding(target, request: request, epoch: epoch) else { return }
                reportBindingError(error, target: target)
            }
        }
    }

    private func isCurrentBinding(_ target: DesktopSheet, request: UUID, epoch: UUID) -> Bool {
        request == bindID && epoch == generation && sheet == target && !needsReconnect && !Task.isCancelled
    }

    private func finishBindingRequest(_ request: UUID) {
        guard request == bindID else { return }
        bindTask = nil
        busyBinding = false
    }

    private func reportBindingError(_ error: Error, target: DesktopSheet) {
        if (error as? DesktopAccountError)?.requiresReconnect == true {
            needsReconnect = true
            resetUsage()
            resetWorkspaces()
            accountMessage = error.localizedDescription
            if target == .bind(.codex), codexBindingPreview?.createsSeparateProvider == true, !acceptsSeparateCodexProvider {
                keys = []; selectedKeyID = nil; models = []; hasVerifiedCodexKey = false
                bindingMessage = error.localizedDescription
            } else {
                requestBindingLogin(target)
            }
        } else {
            bindingMessage = error.localizedDescription
        }
    }

    func canConfirmBinding(_ tool: ClientTool) -> Bool {
        guard tool == .codex, sheet == .bind(tool), !busyBinding, !codexBindingNeedsLogin, hasVerifiedCodexKey,
              hasConfirmedCodexBindingPreview,
              let row = availableBindingRoute(tool), row.source != .conflict,
              let id = selectedKeyID, keys.contains(where: { $0.id == id && $0.usable }) else { return false }
        return selectedModel.isEmpty || models.contains(selectedModel)
    }

    func confirmBinding(_ tool: ClientTool) {
        guard canConfirmBinding(tool), let user = session, let keyID = selectedKeyID, let preview = codexBindingPreview,
              let selected = keys.first(where: { $0.id == keyID }) else { return }
        guard user.expiresAt > Date() else { reportBindingError(DesktopAccountError.invalidPAT, target: .bind(tool)); return }
        let binding = ToolBinding(keyID: keyID, model: selectedModel.isEmpty ? nil : selectedModel)
        do {
            // Successful discovery cached the credential for this account and Key.
            guard let key = try accounts.cachedModelKey(accountID: user.id, keyID: keyID) else {
                throw DesktopAccountError.localStorage
            }
            guard Self.keyFingerprint(key) == verifiedBindingKeyFingerprint else {
                throw RouteProblem("所选 API Key 已变化。请重新验证。")
            }
            let attribution = ToolKeyAttribution.personal(accountID: user.id, key: selected, excluding: key)
            dismissSheet()
            performSwitch(tool, to: .bee, binding: binding) { owner in
                try await self.routes.apply(tool, model: binding.model, key: key, accountID: owner, attribution: attribution, confirming: preview)
            }
        } catch {
            models = []; selectedModel = ""; hasVerifiedCodexKey = false
            reportBindingError(error, target: .bind(tool))
        }
    }
    func canConfirmRestore(_ tool: ClientTool) -> Bool {
        sheet == .conflict(tool) && restorePreview != nil && !busyRestorePreview && availableRestoreRoute(tool) != nil
    }

    func confirmRestore(_ tool: ClientTool) {
        guard canConfirmRestore(tool), let preview = restorePreview else { return }
        let request = previewID
        performSwitch(tool, to: preview.source, confirmed: preview, restoreRequest: request) { owner in
            try await self.routes.restore(tool, confirming: preview, accountID: owner)
        }
    }
    private func openingWithConfiguration(_ tool: ClientTool) -> Bool {
        openingCLIs.contains(tool) || (tool == .codex && openingTools.contains(tool))
    }

    private func beginRouteJob(_ tool: ClientTool) {
        routeRevisions[tool] = UUID()
        routeJobs.insert(tool)
        tools[tool, default: .init()].busy = true
    }

    private func performSwitch(_ tool: ClientTool, to target: ToolSource, binding: ToolBinding? = nil,
                               confirmed: RouteRestorePreview? = nil, restoreRequest: UUID? = nil,
                               change: @escaping (Int64?) async throws -> RouteSnapshot) {
        guard !routeJobs.contains(tool), !openingWithConfiguration(tool) else { return }
        beginRouteJob(tool)
        let before = tools[tool]?.source ?? .unknown, owner = session?.id, epoch = generation
        Task {
            defer { routeJobs.remove(tool); tools[tool, default: .init()].busy = false }
            do {
                if tool == .claude, try await !routes.hasManagedClaudeCLI() {
                    hasManagedClaudeCLI = false
                    throw RouteProblem("没有可恢复的受管 Claude Code CLI 配置。")
                }
                let next = try await change(owner)
                var row = tools[tool] ?? .init()
                applySnapshot(next, to: &row, accountID: owner)
                tools[tool] = row
                if tool == .claude { hasManagedClaudeCLI = (try? await routes.hasManagedClaudeCLI()) == true }
                guard next.source == target else {
                    notice = "配置回读与预期不一致，请核对当前来源。"
                    if next.source == .conflict, sheet == nil { openConflict(tool) }
                    return
                }
                if previewID == restoreRequest, sheet == .conflict(tool) { dismissSheet() }
                if tool == .claude, confirmed?.endsManagementOnly == true {
                    notice = "已结束本次 Claude Code CLI 配置管理，文件内容和权限已与快照一致。"
                    return
                }
                if let owner, epoch == generation, let binding { records.remember(accountID: owner, tool: tool, binding: binding) }
                let message: String
                if confirmed?.origin == .codexOfficialDefaults {
                    message = "已切回 Codex 官方默认。请打开新的 Codex 会话。若提示登录，请使用你自己的 ChatGPT 账号。"
                } else {
                    message = tool == .claude ? "Claude Code CLI 配置已恢复并回读。" : "本机配置已回读，请在新会话中使用。"
                }
                Analytics.capture("tool_route_switched", properties: [
                    "tool": tool.id, "from_source": before.rawValue, "to_source": next.source.rawValue
                ])
                Analytics.logInfo("tool route switched", attributes: [
                    "tool": tool.id, "from_source": before.rawValue, "to_source": next.source.rawValue
                ])
                records.record(.init(date: Date(), tool: tool, from: before, to: next.source, detail: message))
                history = records.events; notice = message; saveRecords()
            } catch is CancellationError {
                return
            } catch {
                let message = error.localizedDescription
                let accountID = session?.id
                do {
                    let snapshot = try await inspectRoute(routes, tool, accountID)
                    var row = tools[tool] ?? .init()
                    applySnapshot(snapshot, to: &row, accountID: accountID)
                    tools[tool] = row
                    if confirmed == nil && snapshot.source == .conflict && sheet == nil { openConflict(tool) }
                } catch {
                    setUnknownRoute(&tools[tool, default: .init()], detail: error.localizedDescription)
                }
                if previewID == restoreRequest, sheet == .conflict(tool) {
                    clearRestorePreview()
                    restoreMessage = message
                }
                notice = message
            }
        }
    }
    var hasWorkBindingTarget: Bool {
        guard let active = workspace.membership else { return false }
        return workspace.canConfigureWorkKeys && workspace.items.contains(active)
    }

    func toolAttribution(_ tool: ClientTool) -> ToolKeyAttribution? {
        guard let owner = account?.id else { return nil }
        let binding: ToolKeyAttribution?
        if tool == .codex {
            binding = tools[tool]?.attribution
        } else if let status = claudeDesktopStatus, status.waitingForRelaunch {
            binding = status.previousAttribution
        } else {
            binding = claudeDesktopStatus?.attribution
        }
        return binding?.accountID == owner ? binding : nil
    }

    var pendingClaudeAttribution: ToolKeyAttribution? {
        guard let owner = account?.id, let status = claudeDesktopStatus,
              status.waitingForRelaunch || status.waitingForLaunch,
              status.attribution?.accountID == owner else { return nil }
        return status.attribution
    }

    func attributionUnavailable(_ binding: ToolKeyAttribution) -> Bool {
        guard binding.isWork, workspace.directory != nil else { return false }
        return !workspace.items.contains(where: binding.belongs(to:))
    }

    func openWorkBinding(_ tool: ClientTool) {
        guard sheet == nil, let membership = workspace.membership, let user = session, !needsReconnect,
              user.expiresAt > Date(), hasWorkBindingTarget else { return }
        if tool == .codex {
            guard let row = availableBindingRoute(tool), row.source != .conflict else { return }
        } else {
            guard claudeApp.installed == true, !hasBusyDesktopTool(.claude), claudeDesktopLibrary != nil else { return }
        }
        sheet = .workBinding(tool)
        loadWorkBinding(tool, membership: membership, user: user)
    }

    func reloadWorkBinding() {
        guard let binding = workBinding, let user = session, binding.phase == .choosing else { return }
        loadWorkBinding(binding.tool, membership: binding.membership, user: user)
    }

    private func loadWorkBinding(_ tool: ClientTool, membership: WorkspaceMembership, user: AccountConnection,
                                 message: String? = nil) {
        let createdDefaultKey = workBinding?.createdDefaultKey == true
        let manualKeyDisplayed = workBinding?.manualKeyDisplayed == true
        let attemptedSave = workBinding?.attemptedSave == true
        stopWorkAuthorization()
        let request = workBindingID
        let epoch = generation
        workBinding = .init(tool: tool, membership: membership)
        workBinding?.createdDefaultKey = createdDefaultKey
        workBinding?.manualKeyDisplayed = manualKeyDisplayed
        workBinding?.attemptedSave = attemptedSave
        clearCodexBindingPreview()
        workClaudePreview = nil
        workBindingTask = Task {
            do {
                var draft = DesktopWorkBinding(tool: tool, membership: membership)
                draft.createdDefaultKey = createdDefaultKey
                draft.manualKeyDisplayed = manualKeyDisplayed
                draft.attemptedSave = attemptedSave
                draft.message = message
                if tool == .codex {
                    let preview = try await routes.previewCodexBinding()
                    guard currentWorkBinding(request, epoch, user: user, membership: membership) else { return }
                    codexBindingPreview = preview
                    draft.routeLabel = preview.path
                    draft.model = preview.explicitModel ?? ""
                    draft.inheritedCodexModel = preview.inheritedModel
                } else if let library = claudeDesktopLibrary {
                    let preview = try await library.inspect()
                    guard currentWorkBinding(request, epoch, user: user, membership: membership) else { return }
                    guard preview.canApply || preview.allowsManualImport else {
                        throw RouteProblem(preview.detail ?? "请先核对当前 Claude Desktop Profile。")
                    }
                    workClaudePreview = preview.canApply ? preview : nil
                    draft.useManualImport = !preview.canApply
                    draft.allowsManualImport = true
                    draft.routeLabel = preview.activeProfileName
                    draft.model = preview.model ?? ""
                    draft.alias = preview.modelAlias ?? ""
                }
                draft.keyList = try await accounts.workspaceKeys(user, workspace: membership)
                if draft.keys.count == 1 { draft.selectedKeyID = draft.keys.first?.uuid }
                guard currentWorkBinding(request, epoch, user: user, membership: membership) else { return }
                draft.phase = .choosing
                workBinding = draft
            } catch {
                reportWorkFailure(error, request: request, epoch: epoch, user: user, membership: membership)
            }
        }
    }

    func chooseWorkKey(_ id: UUID?) {
        guard var binding = workBinding, binding.phase == .choosing || binding.phase == .reviewing,
              id == nil || binding.keys.contains(where: { $0.uuid == id }), binding.selectedKeyID != id else { return }
        stopWorkAuthorization()
        binding.selectedKeyID = id
        binding.profileExported = false
        binding.phase = .choosing
        binding.models = []
        binding.message = nil
        workBinding = binding
    }

    func chooseWorkModel(_ model: String) {
        guard var binding = workBinding, binding.phase == .reviewing else { return }
        if binding.model != model { binding.alias = "" }
        binding.model = model
        binding.message = binding.modelCompatibilityMessage
        workBinding = binding
    }

    func chooseWorkAlias(_ alias: String) {
        guard workBinding?.phase == .reviewing else { return }
        workBinding?.alias = alias
    }

    func useManualWorkImport() {
        guard var binding = workBinding, binding.allowsManualImport,
              binding.phase == .choosing || binding.phase == .reviewing else { return }
        stopWorkAuthorization()
        binding.useManualImport = true
        binding.phase = .choosing
        binding.models = []
        binding.message = nil
        workBinding = binding
    }

    func workImportProfile() throws -> Data {
        guard let binding = workBinding, binding.tool == .claude, binding.useManualImport,
              binding.phase == .choosing, binding.source != nil else { throw WorkspaceError.keyChanged }
        return try ClaudeDesktopGateway.importProfile()
    }

    func didExportWorkProfile() {
        guard workBinding?.tool == .claude, workBinding?.useManualImport == true else { return }
        workBinding?.profileExported = true
    }

    func authorizeWorkBinding(delivery: WorkKeyDelivery = .configure) {
        guard let draft = workBinding, let source = draft.source, let user = session, draft.phase == .choosing,
              displayedWorkKey == nil, draft.tool != .codex || hasConfirmedCodexBindingPreview,
              workspace.items.contains(draft.membership), workspace.canConfigureWorkKeys, !needsReconnect, user.expiresAt > Date(),
              delivery == .configure ? !draft.useManualImport : (draft.useManualImport && draft.profileExported) else { return }
        stopWorkAuthorization()
        workBinding?.phase = .authorizing
        workBinding?.message = nil
        let request = workBindingID
        let epoch = generation
        let codexPreview = codexBindingPreview
        scheduleWorkKeyExpiry(at: user.expiresAt, request: request)
        workBindingTask = Task {
            do {
                if let codexPreview {
                    guard try await routes.previewCodexBinding() == codexPreview else { throw RouteProblem.drift }
                    guard currentWorkBinding(request, epoch, user: user, membership: draft.membership) else { return }
                }
                let authorized = try await accounts.workKey(user, workspace: draft.membership, source: source,
                                                            tool: draft.tool, delivery: delivery)
                guard currentWorkBinding(request, epoch, user: user, membership: draft.membership) else { return }
                let secret = authorized.secret
                if source.createsDefault {
                    workBinding?.createdDefaultKey = true
                    workBinding?.keyList = .init(items: [authorized.key], defaultState: .available, defaultGroup: authorized.key.group)
                    workBinding?.selectedKeyID = authorized.key.uuid
                }
                let lifetime: TimeInterval = delivery == .manualDisplay ? 90 : 180
                let expiresAt = min(user.expiresAt, authorized.receivedAt.addingTimeInterval(lifetime))
                scheduleWorkKeyExpiry(at: expiresAt, request: request)
                if delivery == .manualDisplay {
                    _ = try await accounts.workKeyModels(secret, tool: .claude)
                    guard currentWorkBinding(request, epoch, user: user, membership: draft.membership) else { return }
                    let seconds = expiresAt.timeIntervalSinceNow
                    guard seconds > 0 else { throw WorkspaceError.requestExpired }
                    workKeyExpiry?.cancel()
                    workKeyExpiry = nil
                    workBinding?.phase = .choosing
                    workBinding?.manualKeyDisplayed = true
                    displayedWorkKey = secret
                    displayedWorkKeyExpiry = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(seconds))
                        guard !Task.isCancelled else { return }
                        self?.hideDisplayedWorkKey()
                    }
                } else {
                    let models = try await accounts.workKeyModels(secret, tool: draft.tool)
                    guard currentWorkBinding(request, epoch, user: user, membership: draft.membership) else { return }
                    guard expiresAt > Date() else { throw WorkspaceError.requestExpired }
                    workKeyMaterial = (secret, expiresAt)
                    workBinding?.models = models
                    workBinding?.phase = .reviewing
                    let compatibilityMessage = workBinding?.modelCompatibilityMessage
                    workBinding?.message = compatibilityMessage
                }
            } catch {
                let failure = error as? WorkspaceError
                let timedOut = (error as? DesktopAccountError) == .authorizationTimedOut
                let needsReload = timedOut || failure == .exchangeUncertain || failure == .requestExpired
                    || source.createsDefault && (failure == .invalidResponse || failure == .unavailable)
                if (error is RouteProblem || error is FileCredentialVault.VaultError),
                   currentWorkBinding(request, epoch, user: user, membership: draft.membership) {
                    clearCodexBindingPreview()
                }
                reportWorkFailure(error, request: request, epoch: epoch, user: user, membership: draft.membership,
                                  needsReload: needsReload)
            }
        }
    }

    func claudeDesktopProcessChanged() {
        if started && credentialsReady { refreshClaudeDesktopGateway() }
    }

    func restartConfiguredClaude() {
        guard claudeApp.installed == true, !hasBusyDesktopTool(.claude), claudeDesktopOperation == nil else { return }
        openingTools.insert(.claude)
        Task {
            defer { openingTools.remove(.claude) }
            do {
                try await installer.restartClaudeDesktop()
                refreshClaudeDesktopGateway()
            } catch {
                if workBinding?.tool == .claude {
                    workBinding?.message = error.localizedDescription
                } else {
                    notice = error.localizedDescription
                }
            }
        }
    }

    func hideDisplayedWorkKey() {
        displayedWorkKeyExpiry?.cancel()
        displayedWorkKeyExpiry = nil
        displayedWorkKey = nil
    }

    func cancelWorkAuthorization() {
        guard workBinding?.phase != .applying else { return }
        let mayHaveCreatedKey = workBinding?.phase == .authorizing && workBinding?.source?.createsDefault == true
        stopWorkAuthorization()
        workBinding?.phase = .choosing
        if mayHaveCreatedKey { workBinding?.needsKeyReload = true }
        if workBinding?.createdDefaultKey == true {
            workBinding?.message = Self.createdKeyNotice
        } else if mayHaveCreatedKey {
            workBinding?.message = "本机已结束授权。请重新读取工作 Key 确认浏览器中的创建结果。"
        }
    }

    private static let createdKeyNotice = "默认工作 Key 已创建，工具仍使用原配置。"

    var canApplyWorkBinding: Bool {
        guard let binding = workBinding, binding.phase == .reviewing, let material = workKeyMaterial,
              material.expiresAt > Date(), let user = session, user.expiresAt > Date(), !needsReconnect,
              binding.key != nil, binding.modelCompatibilityMessage == nil else { return false }
        if binding.tool == .codex { return hasConfirmedCodexBindingPreview && availableBindingRoute(.codex) != nil }
        return workClaudePreview != nil && binding.advancedModel?.isValid(excluding: material.secret) != false
            && (binding.advancedModel != nil || binding.alias.isEmpty)
            && !checkingClaudeDesktopGateway && !hasBusyDesktopTool(.claude)
    }

    func applyWorkBinding() {
        guard canApplyWorkBinding, let draft = workBinding, let key = draft.key, let material = workKeyMaterial,
              let user = session else { return }
        let target = draft.tool
        let codexPreview = codexBindingPreview
        let request = workBindingID
        let epoch = generation
        workKeyMaterial = nil
        workBinding?.phase = .applying
        workBinding?.message = nil
        if target == .codex { beginRouteJob(.codex) } else { startClaudeDesktopOperation(.apply) }
        workBindingTask = Task {
            defer {
                if workBindingID == request {
                    workKeyExpiry?.cancel()
                    workKeyExpiry = nil
                }
                if target == .codex {
                    routeJobs.remove(.codex)
                    tools[.codex, default: .init()].busy = false
                } else {
                    claudeDesktopOperation = nil
                }
            }
            do {
                let liveKeys = try await accounts.workspaceKeys(user, workspace: draft.membership)
                guard currentWorkBinding(request, epoch, user: user, membership: draft.membership) else {
                    if workBindingID == request {
                        workBinding?.phase = .choosing
                        workBinding?.message = WorkspaceError.membershipLost.localizedDescription
                    }
                    return
                }
                guard material.expiresAt > Date() else { throw WorkspaceError.requestExpired }
                guard let current = liveKeys.items.first(where: { $0.uuid == key.uuid }), current.version == key.version,
                      current.name == key.name, current.group == key.group else {
                    throw WorkspaceError.keyChanged
                }
                let attribution = ToolKeyAttribution.work(accountID: user.id, membership: draft.membership, key: current)
                if target == .codex, let codexPreview {
                    workBinding?.attemptedSave = true
                    let previous = tools[.codex]?.source ?? .unknown
                    let result = try await routes.apply(.codex, model: draft.model.isEmpty ? nil : draft.model, key: material.secret,
                                                       accountID: user.id, attribution: attribution, confirming: codexPreview)
                    var state = tools[.codex] ?? .init()
                    applySnapshot(result, to: &state, accountID: user.id)
                    tools[.codex] = state
                    guard result.source == .bee, result.attribution == attribution else {
                        throw RouteProblem("配置已写入，工作 Key 归属待核验。")
                    }
                    records.record(.init(date: Date(), tool: .codex, from: previous, to: .bee,
                                         detail: "已配置工作 Key，请在新的 Codex 会话中使用。"))
                    history = records.events
                    saveRecords()
                } else if target == .claude, let library = claudeDesktopLibrary, let expected = workClaudePreview {
                    workBinding?.attemptedSave = true
                    let model = draft.advancedModel
                    let status = try await library.apply(model: model?.name, behavesAs: model?.behavesAs, key: material.secret,
                                                         expecting: expected, attribution: attribution)
                    claudeDesktopStatus = status
                    claudeDesktopProcessesNeedingRestart = []
                    claudeDesktopNeedsRestart = status.waitingForRelaunch
                    guard status.usingBeeBridge, status.attribution == attribution else {
                        throw RouteProblem("配置已写入，工作 Key 归属待核验。")
                    }
                } else {
                    throw RouteProblem("配置预览已失效，请重新核对。")
                }
                guard workBindingID == request else { return }
                workBinding?.phase = .complete
            } catch {
                if target == .codex, error is RouteProblem || error is FileCredentialVault.VaultError,
                   currentWorkBinding(request, epoch, user: user, membership: draft.membership) {
                    clearCodexBindingPreview()
                }
                reportWorkFailure(error, request: request, epoch: epoch, user: user, membership: draft.membership)
            }
        }
    }

    private func currentWorkBinding(_ request: UUID, _ epoch: UUID, user: AccountConnection,
                                    membership: WorkspaceMembership) -> Bool {
        workBindingID == request && generation == epoch && session?.id == user.id && session?.pat == user.pat
            && sheet == workBinding.map { .workBinding($0.tool) } && workspace.items.contains(membership)
            && workspace.membership == membership
            && workspace.canConfigureWorkKeys && !needsReconnect && user.expiresAt > Date() && !Task.isCancelled
    }

    private func reportWorkFailure(_ error: Error, request: UUID, epoch: UUID, user: AccountConnection,
                                   membership: WorkspaceMembership, needsReload: Bool = false) {
        guard currentWorkBinding(request, epoch, user: user, membership: membership) else { return }
        let failure = error as? WorkspaceError
        workKeyExpiry?.cancel()
        workKeyExpiry = nil
        let message = needsReload ? "请重新读取工作 Key，确认本次授权的结果。" : error.localizedDescription
        if failure == .keyChanged, let binding = workBinding, binding.phase != .loading {
            loadWorkBinding(binding.tool, membership: membership, user: user, message: message)
        } else {
            workBinding?.phase = .choosing
            workBinding?.message = message
            let needsCodexPreview = workBinding?.tool == .codex && codexBindingPreview == nil
            workBinding?.needsKeyReload = needsReload || needsCodexPreview || failure == .cachePending || failure == .keyChanged
        }
        if failure == .membershipLost || failure == .unauthorized || failure == .consentRequired { refreshWorkspaceDirectory() }
    }

    private func scheduleWorkKeyExpiry(at deadline: Date, request: UUID) {
        workKeyExpiry?.cancel()
        workKeyExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
            guard !Task.isCancelled, let self, workBindingID == request, let binding = workBinding else { return }
            let authorizationPending = binding.phase == .authorizing && !binding.createdDefaultKey
            stopWorkAuthorization()
            workBinding?.phase = .choosing
            workBinding?.needsKeyReload = authorizationPending
            workBinding?.message = authorizationPending
                ? "工作 Key 授权已过期。请重新读取列表，确认本次授权的结果。"
                : "工作 Key 授权已过期。请检查蜂桥账户授权后重试。"
        }
    }

    private func clearWorkBindingAccess() {
        closeWorkBinding()
        if case .workBinding = sheet { sheet = nil }
    }

    private func stopWorkAuthorization() {
        workBindingID = UUID()
        workBindingTask?.cancel()
        workBindingTask = nil
        workKeyExpiry?.cancel()
        workKeyExpiry = nil
        workKeyMaterial = nil
        hideDisplayedWorkKey()
    }

    private func closeWorkBinding() {
        guard let binding = workBinding else { return }
        if binding.createdDefaultKey, binding.phase != .complete, !binding.manualKeyDisplayed, !binding.attemptedSave {
            notice = Self.createdKeyNotice
        } else if binding.phase == .authorizing, binding.source?.createsDefault == true {
            notice = "本机已结束授权。请重新读取工作 Key 确认浏览器中的创建结果。"
        }
        stopWorkAuthorization()
        workBinding = nil
        clearCodexBindingPreview()
        workClaudePreview = nil
    }

    private func saveRecords() {
        guard recordsWritable else { return }
        do { try records.save(to: recordsURL) }
        catch { notice = "本机记录未能保存。请检查应用支持目录权限。" }
    }
}
