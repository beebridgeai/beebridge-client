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
    @Published var sheet: DesktopSheet? {
        didSet {
            if sheet != oldValue && !changingLaunchSheet && desktopLaunch != nil {
                abandonDesktopLaunch(closeSheet: false)
                clearBinding()
                clearRestorePreview()
            }
        }
    }
    @Published var notice: String?
    @Published private(set) var credentialsPending = false
    @Published private(set) var migratingCredentials = false
    @Published private(set) var migrationMessage: String?
    @Published private(set) var account: DesktopAccountInfo?
    @Published private(set) var accountMessage: String?
    @Published private(set) var busyAccount = false
    @Published private(set) var needsReconnect = false
    @Published private(set) var overview: UsageReport?
    @Published private(set) var restorePreview: RouteRestorePreview?
    @Published private(set) var restoreOptions: RouteRestoreOptions?
    @Published private(set) var restoreMessage: String?
    @Published private(set) var busyRestorePreview = false
    @Published private(set) var contexts: [ClientTool: DesktopToolContext] = [:]
    @Published private(set) var tools: [ClientTool: DesktopToolState] = [:]
    @Published private(set) var claudeApp = DesktopToolState()
    @Published private(set) var claudeDesktopLaunchError: String?
    @Published private(set) var claudeDesktopStatus: ClaudeDesktopGatewayStatus?
    @Published private(set) var checkingClaudeDesktopGateway = false
    @Published private(set) var claudeDesktopOperation: DesktopGatewayOperation?
    @Published private(set) var claudeDesktopResult: DesktopGatewayOperation?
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
    @Published private var desktopLaunch: DesktopLaunchRequest?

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
                  claudeDesktopLibrary: ClaudeDesktopGatewayLibrary(), credentialMigration: CredentialMigration())
    }
    init(accounts: DesktopAccountService, routes: DesktopRouteService, installer: DesktopInstaller,
         stats: DesktopUsageService, recordsURL: URL, claudeDesktopGateway: ClaudeDesktopGateway = .init(),
         claudeDesktopLibrary: ClaudeDesktopGatewayLibrary? = nil, inspectRoute: RouteInspection? = nil,
         credentialMigration: CredentialMigration? = nil) {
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
            }
        }
    }
    private var usageAccessDenied = false
    private var records = LocalRecords()
    private var recordsWritable = true
    private var initializedContexts = Set<ClientTool>()
    private var started = false
    private var pendingBinding: DesktopSheet?
    private var generation = UUID()
    private var bindID = UUID()
    private var usageID = UUID()
    private var accountTask: Task<Void, Never>?
    private var loginLaunchID: UUID?
    private var usageTask: Task<Void, Never>?
    private var overviewTask: Task<Void, Never>?
    private var overviewID = UUID()
    private var previewID = UUID()
    private var bindTask: Task<Void, Never>?
    private var detectionTask: Task<Void, Never>?
    private var claudeAppDetectionTask: Task<Void, Never>?
    private var desktopLaunchTask: Task<Void, Never>?
    private var changingLaunchSheet = false
    private var verifiedBindingKeyFingerprint: String?
    private var installTasks: [DesktopInstallTarget: Task<Void, Never>] = [:]
    // Probes compare against the latest install even after its task has finished.
    private var installIDs: [DesktopInstallTarget: UUID] = [:]
    private var routeJobs = Set<ClientTool>()
    // A probe can return after a route job has completed and cleared its busy flag.
    private var routeRevisions: [ClientTool: UUID] = [:]
    private var lastProbe = Date.distantPast
    private var lastAccountAttempt = Date.distantPast
    private var lastOverviewAttempt: ContinuousClock.Instant?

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
        if session != nil && Date().timeIntervalSince(lastAccountAttempt) > 60 { refreshAccount() }
    }
    func openPage(_ requested: DesktopPage) {
        page = requested
        if requested == .usage { fetchUsage() }
        if requested == .home { fetchOverview() }
    }
    func detect() {
        guard credentialsReady else { return }
        detectClaudeApp()
        detectTools()
        Task { await refreshLegacyClaudeRestore() }
    }

    func detectInstallation(_ target: DesktopInstallTarget) {
        guard credentialsReady, target != .tool(.claude) else { return }
        if target == .claudeApp { detectClaudeApp() }
        else { detectTools() }
    }

    private func detectAfterCurrentProbe(_ target: DesktopInstallTarget) async {
        let observedInstall = installIDs[target]
        switch target {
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
                        var row = DesktopToolState(); row.installed = status.installed; row.canInstall = status.canInstall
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
            current.installed = status.installed; current.canInstall = status.canInstall
            if status.installed || !status.canInstall { current.installPending = false }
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

    private func detectClaudeApp() {
        guard claudeAppDetectionTask == nil, installTasks[.claudeApp] == nil else { return }
        let observedInstall = installIDs[.claudeApp]
        claudeAppDetectionTask = Task {
            defer { claudeAppDetectionTask = nil }
            let status = await installer.detectClaudeApp()
            guard observedInstall == installIDs[.claudeApp] else { return }
            claudeApp.installed = status.installed
            claudeApp.canInstall = status.canInstall
            if status.installed || !status.canInstall { claudeApp.installPending = false }
            claudeApp.detail = claudeApp.installPending ? "等待完成系统安装，再重新检测。" : status.detail
            if status.installed { refreshClaudeDesktopGateway() }
        }
    }
    private func applySnapshot(_ route: RouteSnapshot, to state: inout DesktopToolState, accountID: Int64?) {
        state.source = route.source
        state.path = route.path
        state.detail = route.detail
        state.canRestore = route.canRestore
        state.canReactivate = route.canReactivate && accountID == session?.id
        state.restoreDestination = route.restoreDestination
    }

    private func setUnknownRoute(_ state: inout DesktopToolState, detail: String) {
        state.source = .unknown
        state.detail = detail
        state.canRestore = false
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
        return (codex ? 1 : 0) + (claude ? 1 : 0)
    }

    var isDesktopLaunchActive: Bool { desktopLaunch != nil }
    var desktopLaunchStatus: DesktopLaunchStatus? { desktopLaunch?.status }
    func bindingWillLaunch(_ tool: ClientTool) -> Bool { desktopLaunch?.tool == tool }

    func primaryDesktopAction(for tool: ClientTool) -> DesktopPrimaryAction {
        if let desktopLaunch {
            if desktopLaunch.tool == tool, sheet != nil { return .launchProgress }
            return .busy
        }
        let state = installState(tool.desktopInstallTarget)
        if installTasks[tool.desktopInstallTarget] != nil || state.installPending { return .installProgress }
        if state.installed == nil { return .detecting }
        if state.installationUnverified { return .verifyInstallation }
        if state.canInstall { return .install }
        if hasBusyDesktopTool(tool) { return .busy }
        if tool == .codex {
            switch state.source {
            case .bee: return .useDefaultConfiguration
            case .official, .other: return .useBeeBridge
            case .conflict, .unknown: return .reviewConfiguration
            }
        }
        guard let status = claudeDesktopStatus, status.canApply, !status.conflict, !status.canRecover else {
            return .reviewConfiguration
        }
        if status.usingBeeBridge { return status.canRestore ? .useDefaultConfiguration : .reviewConfiguration }
        return .useBeeBridge
    }

    private func hasBusyDesktopTool(_ tool: ClientTool) -> Bool {
        if openingTools.contains(tool) { return true }
        if tool == .codex { return routeJobs.contains(.codex) || openingCLIs.contains(.codex) }
        return claudeDesktopOperation != nil || checkingClaudeDesktopGateway
    }

    func performDesktopAction(_ tool: ClientTool, presentInConnectionCenter: (() -> Void)? = nil) {
        guard credentialsReady else {
            showCredentialMigration()
            if sheet != nil { presentInConnectionCenter?() }
            return
        }
        if let desktopLaunch {
            guard desktopLaunch.tool == tool else { return }
            if sheet != nil { presentInConnectionCenter?() }
            return
        }
        let action = primaryDesktopAction(for: tool)
        guard action.isEnabled else { return }
        if let sheet {
            if case .install = sheet, action == .install || action == .installProgress || action == .verifyInstallation {
                showInstall(tool.desktopInstallTarget)
                presentInConnectionCenter?()
            } else if sheet == .install(tool.desktopInstallTarget) || sheet == .conflict(tool)
                || (tool == .claude && sheet.isClaudeDesktopGateway)
                || sheet == .bind(tool) || sheet == .account {
                presentInConnectionCenter?()
            }
            return
        }
        switch action {
        case .install, .installProgress, .verifyInstallation:
            showInstall(tool.desktopInstallTarget)
        case .reviewConfiguration:
            if tool == .codex {
                if let context = contexts[.codex], !context.profile.isEmpty {
                    notice = InstallerOpenError.codexContextRequiresCLI.localizedDescription
                    presentInConnectionCenter?()
                    return
                }
                openConflict(tool)
            } else { openClaudeDesktopRestore() }
        case .useBeeBridge, .useDefaultConfiguration:
            let request = DesktopLaunchRequest(tool: tool, target: action == .useBeeBridge ? .bee : .original,
                                               context: launchContext(tool), accountID: account?.id, accountGeneration: generation)
            desktopLaunch = request
            notice = nil
            showLaunchSheet(.desktopLaunch(tool))
            presentInConnectionCenter?()
            desktopLaunchTask = Task { await prepareDesktopLaunch(request) }
            return
        case .detecting, .busy, .launchProgress:
            return
        }
        if sheet != nil { presentInConnectionCenter?() }
    }

    private func launchContext(_ tool: ClientTool) -> DesktopToolContext {
        tool == .codex ? contexts[tool] ?? .init() : .init()
    }

    private func prepareDesktopLaunch(_ request: DesktopLaunchRequest) async {
        let id = request.id
        do {
            try await installer.preflightOpen(request.tool, context: request.context)
            try requireCurrentLaunch(id)
            if request.tool == .codex {
                let current = try await inspectRoute(routes, .codex, request.accountID)
                try requireCurrentLaunch(id)
                var row = tools[.codex] ?? .init()
                applySnapshot(current, to: &row, accountID: request.accountID)
                tools[.codex] = row
                let canBegin = request.usesBeeBridge ? current.source == .official || current.source == .other : current.source == .bee
                guard canBegin else { throw RouteProblem("Codex 配置已变化。请核对当前来源。") }
                if request.usesBeeBridge {
                    desktopLaunch?.codexBindingBaseline = current.configurationFingerprint
                    desktopLaunchTask = nil
                    if let user = session, !needsReconnect, user.expiresAt > Date() {
                        if current.canReactivate {
                            performSwitch(.codex, to: .bee, key: nil, binding: nil, launchID: id)
                            return
                        }
                        let saved = records.binding(accountID: user.id, tool: .codex)
                        if let saved, let key = try? accounts.cachedModelKey(accountID: user.id, keyID: saved.keyID) {
                            setLaunchSelection(id, keyID: saved.keyID, verifiedKey: key)
                            performSwitch(.codex, to: .bee, key: key, binding: saved, launchID: id)
                            return
                        }
                    }
                    retryBinding(.codex, launchID: id)
                } else if current.canRestore && !row.restoresOriginalService {
                    let preview = try await routes.previewRestore(.codex)
                    try requireCurrentLaunch(id)
                    guard preview.source == .official, preview.origin == .baseline, !preview.hasConflicts else {
                        desktopLaunchTask = nil
                        openConflict(.codex, launchID: id)
                        return
                    }
                    desktopLaunchTask = nil
                    performSwitch(.codex, to: .official, key: nil, binding: nil, confirmed: preview, launchID: id)
                } else {
                    desktopLaunchTask = nil
                    openConflict(.codex, launchID: id)
                }
            } else {
                guard let library = claudeDesktopLibrary else { throw ClaudeDesktopGatewayIssue.unsafe }
                await readClaudeDesktopGateway(library)
                try requireCurrentLaunch(id)
                guard let status = claudeDesktopStatus, status.canApply, !status.conflict, !status.canRecover,
                      request.usesBeeBridge ? !status.usingBeeBridge : status.canRestore else {
                    throw RouteProblem(claudeDesktopStatus?.detail ?? "Claude Desktop 的本机 Profile 已变化。请重新核对。")
                }
                desktopLaunchTask = nil
                desktopLaunch?.claudeConfigurationBaseline = status
                if request.usesBeeBridge { openClaudeDesktopGateway(launchID: id) }
                else { openClaudeDesktopRestore(launchID: id) }
            }
        } catch {
            guard desktopLaunch?.id == id else { return }
            abandonDesktopLaunch()
            if !(error is CancellationError) { notice = error.localizedDescription }
        }
    }

    func cancelDesktopLaunch() {
        guard let request = desktopLaunch else { return }
        if sheet == .account && busyAccount {
            cancelLogin()
        } else {
            abandonDesktopLaunch()
        }
        if request.status == .waitingForClaude {
            notice = "已取消重新打开。Claude Desktop 下次完整启动时会读取已保存的配置。"
        }
    }

    private func abandonDesktopLaunch(closeSheet: Bool = true) {
        guard let request = desktopLaunch else { return }
        desktopLaunch = nil
        desktopLaunchTask?.cancel()
        desktopLaunchTask = nil
        pendingBinding = nil
        if loginLaunchID == request.id {
            loginLaunchID = nil
            generation = UUID()
            accounts.cancel()
            accountTask?.cancel()
            accountTask = nil
            busyAccount = false
        }
        if closeSheet && request.owns(sheet) {
            clearBinding()
            clearRestorePreview()
            sheet = nil
        }
    }

    private func showLaunchSheet(_ next: DesktopSheet) {
        changingLaunchSheet = true
        sheet = next
        changingLaunchSheet = false
    }

    private func requireCurrentLaunch(_ id: UUID) throws {
        try Task.checkCancellation()
        guard let request = desktopLaunch, request.id == id, request.context == launchContext(request.tool),
              request.accountID == account?.id, request.accountGeneration == generation,
              request.owns(sheet) else { throw CancellationError() }
        if request.usesBeeBridge, request.keyID != nil || request.status == .updatingConfiguration || request.readback != nil {
            guard !needsReconnect, let user = session, user.expiresAt > Date() else { throw DesktopAccountError.invalidPAT }
            if let keyID = request.keyID,
               try accounts.cachedModelKey(accountID: user.id, keyID: keyID).map(Self.keyFingerprint) != request.keyFingerprint {
                throw RouteProblem("所选 API Key 已变化。请重新验证。")
            }
        }
    }

    private func setLaunchSelection(_ id: UUID, keyID: Int64, verifiedKey: String) {
        guard desktopLaunch?.id == id else { return }
        desktopLaunch?.keyID = keyID
        desktopLaunch?.keyFingerprint = Self.keyFingerprint(verifiedKey)
    }

    var claudeDesktopRestorePreview: ClaudeDesktopGatewayStatus? {
        desktopLaunch?.usesBeeBridge == false ? desktopLaunch?.claudeConfigurationBaseline : nil
    }

    private static func keyFingerprint(_ key: String) -> String { routeDigest(Data(key.utf8)) }

    private func beginDesktopConfiguration(_ id: UUID) {
        guard desktopLaunch?.id == id, let tool = desktopLaunch?.tool else { return }
        desktopLaunch?.status = .updatingConfiguration
        showLaunchSheet(.desktopLaunch(tool))
    }

    private func endDesktopConfiguration(_ id: UUID, message: String) {
        guard desktopLaunch?.id == id else { return }
        abandonDesktopLaunch()
        notice = message
    }

    private func openAfterConfiguration(_ readback: DesktopLaunchReadback, id: UUID) {
        guard desktopLaunch?.id == id else { return }
        desktopLaunch?.readback = readback
        startVerifiedDesktopLaunch(id)
    }

    func retryDesktopLaunch() {
        guard let request = desktopLaunch, case .failed = request.status, request.readback != nil,
              desktopLaunchTask == nil else { return }
        startVerifiedDesktopLaunch(request.id)
    }

    private func startVerifiedDesktopLaunch(_ id: UUID) {
        guard let request = desktopLaunch, request.id == id, let readback = request.readback,
              desktopLaunchTask == nil else { return }
        notice = "本机配置已保存并回读。"
        desktopLaunch?.status = .opening
        showLaunchSheet(.desktopLaunch(request.tool))
        desktopLaunchTask = Task {
            defer { if desktopLaunch?.id == id { desktopLaunchTask = nil } }
            do {
                while true {
                    if request.tool == .claude { try await waitForClaudeBeforeLaunch(id) }
                    do {
                        try await installer.open(request.tool, context: request.context, beforeHandoff: { [weak self] in
                            guard let self else { throw CancellationError() }
                            try await self.verifyDesktopLaunchReadback(readback, id: id)
                        })
                        break
                    } catch DesktopLaunchGate.claudeRunning {
                        // The app restarted during verification. Observe its exit before verifying a fresh target.
                        continue
                    }
                }
                try requireCurrentLaunch(id)
                abandonDesktopLaunch()
                notice = "已使用\(request.usesBeeBridge ? "蜂桥" : "恢复的")配置打开 \(request.tool.desktopAppName)。"
                if request.tool == .claude { refreshClaudeDesktopGateway() }
            } catch {
                guard desktopLaunch?.id == id else { return }
                if error is CancellationError { abandonDesktopLaunch(); return }
                if error is RouteProblem || error is DesktopAccountError {
                    endDesktopConfiguration(id, message: error.localizedDescription)
                } else {
                    desktopLaunch?.status = .failed(error.localizedDescription)
                }
            }
        }
    }

    private func waitForClaudeBeforeLaunch(_ id: UUID) async throws {
        try requireCurrentLaunch(id)
        if await installer.isClaudeDesktopRunning() {
            try requireCurrentLaunch(id)
            desktopLaunch?.status = .waitingForClaude
            try await installer.waitForClaudeDesktopTermination()
        }
        try requireCurrentLaunch(id)
        desktopLaunch?.status = .opening
    }

    private func verifyDesktopLaunchReadback(_ readback: DesktopLaunchReadback, id: UUID) async throws {
        try requireCurrentLaunch(id)
        switch readback {
        case .codex(let expected):
            let current = try await inspectRoute(routes, .codex, session?.id)
            try requireCurrentLaunch(id)
            var row = tools[.codex] ?? .init()
            applySnapshot(current, to: &row, accountID: session?.id)
            tools[.codex] = row
            guard current.source == expected.source, current.path == expected.path,
                  current.configurationFingerprint != nil,
                  current.configurationFingerprint == expected.configurationFingerprint else {
                throw RouteProblem("Codex 配置已变化。请核对当前来源。")
            }
        case .claude(let expected):
            guard let library = claudeDesktopLibrary else { throw RouteProblem("无法读取 Claude Desktop 的本机 Profile。") }
            let current = try await library.inspect()
            try requireCurrentLaunch(id)
            claudeDesktopStatus = current
            guard current.matchesLocalConfiguration(expected) else {
                throw RouteProblem("Claude Desktop Profile 已变化。请核对当前配置。")
            }
            if await installer.isClaudeDesktopRunning() { throw DesktopLaunchGate.claudeRunning }
            try requireCurrentLaunch(id)
        }
    }
    func openTool(_ tool: ClientTool) {
        let target: DesktopInstallTarget = tool == .claude ? .claudeApp : .tool(tool)
        let state = installState(target)
        guard desktopLaunch == nil, state.installed == true, !state.busy,
              tool == .claude ? claudeDesktopOperation == nil : (!routeJobs.contains(tool) && !openingCLIs.contains(tool)),
              !openingTools.contains(tool) else { return }
        if tool == .claude { claudeDesktopLaunchError = nil }
        openingTools.insert(tool)
        let context = tool == .codex ? contexts[tool] ?? DesktopToolContext() : DesktopToolContext()
        Task {
            defer { openingTools.remove(tool) }
            do {
                try await installer.open(tool, context: context)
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
        guard tool == .codex, desktopLaunch == nil, available, !state.busy, !routeJobs.contains(tool), installTasks[target] == nil,
              !openingWithConfiguration(tool) else { return }
        openingCLIs.insert(tool)
        let context = contexts[tool] ?? DesktopToolContext()
        Task {
            defer { openingCLIs.remove(tool) }
            do { try await installer.openCLI(tool, context: context) }
            catch is CancellationError { return }
            catch {
                notice = error.localizedDescription
                await detectAfterCurrentProbe(target)
            }
        }
    }

    func installState(_ target: DesktopInstallTarget) -> DesktopToolState {
        target == .claudeApp ? claudeApp : tools[target.tool] ?? DesktopToolState()
    }

    private func updateInstallState(_ target: DesktopInstallTarget, _ update: (inout DesktopToolState) -> Void) {
        switch target {
        case .tool(let tool): update(&tools[tool, default: .init()])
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
        guard target != .tool(.claude), desktopLaunch == nil, state.canInstall, !state.busy, installTasks[target] == nil,
              target == .claudeApp || !openingWithConfiguration(target.tool) else { return }
        let id = UUID()
        installIDs[target] = id
        updateInstallState(target) { state in
            state.busy = true
            state.detail = "准备从指定来源下载安装程序…"
        }
        sheet = .install(target)
        installTasks[target] = Task {
            let reportProgress: @Sendable (InstallProgress) -> Void = { [weak self] progress in
                Task { @MainActor in
                    guard let self, self.installIDs[target] == id, self.installTasks[target]?.isCancelled == false else { return }
                    let percent = progress.fractionCompleted.map { " \(Int($0 * 100))%" } ?? ""
                    self.updateInstallState(target) { $0.detail = progress.detail + percent }
                }
            }
            var recheckInstall = false
            do {
                switch target {
                case .tool(let tool): try await installer.install(tool, onProgress: reportProgress)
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
            updateInstallState(target) { $0.busy = false }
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
        if before != item, desktopLaunch?.tool == tool { cancelDesktopLaunch() }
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
        }
        if let launch = desktopLaunch, !reauthorized,
           (launch.accountID != value.id || newAuthorization || (expired && launch.usesBeeBridge)) {
            cancelDesktopLaunch()
        }
        if session?.id != value.id || (newAuthorization && sheet == .claudeDesktopGateway) { clearBinding() }
        session = value; needsReconnect = expired || (needsReconnect && !newAuthorization)
        account = accountInfo(id: value.id, name: value.name, quota: value.quota, rate: value.quotaPerUSD, at: date)
    }
    private func accountInfo(id: Int64, name: String, quota: Int64, rate: Decimal?, at date: Date) -> DesktopAccountInfo {
        let usd = rate.flatMap { $0 > 0 ? Decimal(quota) / $0 : nil }
        return .init(id: id, name: name, balance: usd, updatedAt: date)
    }
    func connect() {
        guard credentialsReady else { showCredentialMigration(); return }
        guard !busyAccount else { return }
        let launchID = sheet == .account && pendingBinding != nil ? desktopLaunch?.id : nil
        if launchID == nil { abandonDesktopLaunch() }
        generation = UUID(); let epoch = generation
        if launchID != nil { desktopLaunch?.accountGeneration = epoch }
        loginLaunchID = launchID
        accountMessage = nil; busyAccount = true
        accountTask = Task {
            defer { if generation == epoch { busyAccount = false; accountTask = nil; loginLaunchID = nil } }
            do {
                let newSession = try await accounts.connect()
                guard generation == epoch else { return }
                loginLaunchID = nil
                let requestedBinding = pendingBinding
                if let launchID, let launch = desktopLaunch, launch.id == launchID {
                    if let accountID = launch.accountID, accountID != newSession.id {
                        abandonDesktopLaunch()
                    } else {
                        desktopLaunch?.accountID = newSession.id
                    }
                }
                accept(newSession, at: Date(), reauthorized: true); lastAccountAttempt = Date()
                pendingBinding = nil
                if desktopLaunch == nil { sheet = nil }
                notice = "已连接蜂桥账户。"
                if launchID == nil || desktopLaunch?.id == launchID {
                    switch requestedBinding {
                    case .bind(let tool): retryBinding(tool, launchID: launchID)
                    case .claudeDesktopGateway: openClaudeDesktopGateway(launchID: launchID)
                    default: break
                    }
                }
                if page == .usage { fetchUsage() } else { fetchOverview() }
            } catch {
                guard generation == epoch, !Task.isCancelled else { return }
                accountMessage = error.localizedDescription
            }
        }
    }
    func cancelLogin() {
        abandonDesktopLaunch()
        loginLaunchID = nil
        pendingBinding = nil
        generation = UUID(); accounts.cancel(); accountTask?.cancel(); accountTask = nil; busyAccount = false
        resetUsage(); clearBinding()
    }
    func disconnect() {
        guard credentialsReady else { return }
        cancelLogin()
        do {
            try accounts.disconnect()
            if let id = account?.id { records.forget(accountID: id); saveRecords() }
            account = nil; session = nil; accountMessage = nil; needsReconnect = false; sheet = nil
            notice = "账户已在此 Mac 断开。已配置工具可以从连接中心恢复。"
        } catch { accountMessage = error.localizedDescription }
    }
    func refresh() {
        refreshAccount()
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
                    needsReconnect = true; resetUsage()
                    if desktopLaunch?.usesBeeBridge == true { cancelDesktopLaunch() }
                }
            }
        }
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
        guard page == .usage else { return }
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
            else {
                needsReconnect = true
                if desktopLaunch?.usesBeeBridge == true { cancelDesktopLaunch() }
            }
        }
        usageMessage = error.localizedDescription
    }
    private func clearBinding() {
        bindID = UUID(); bindTask?.cancel(); bindTask = nil; busyBinding = false
        keys = []; selectedKeyID = nil; selectedModel = ""; models = []; bindingMessage = nil
        hasVerifiedCodexKey = false; hasVerifiedClaudeDesktopKey = false; claudeDesktopAliasTarget = ""
        verifiedBindingKeyFingerprint = nil
    }
    private func clearRestorePreview() {
        previewID = UUID(); restorePreview = nil; restoreOptions = nil; restoreMessage = nil; busyRestorePreview = false
    }

    func dismissSheet() {
        guard !migratingCredentials else { return }
        if desktopLaunch != nil { cancelDesktopLaunch(); return }
        guard sheet?.isClaudeDesktopGateway != true || claudeDesktopOperation == nil else { return }
        pendingBinding = nil
        clearBinding()
        clearRestorePreview()
        sheet = nil
    }

    func openClaudeDesktopGateway() { openClaudeDesktopGateway(launchID: nil) }

    private func openClaudeDesktopGateway(launchID: UUID?) {
        guard claudeApp.installed == true, !claudeApp.busy, claudeDesktopOperation == nil,
              desktopLaunch?.id == launchID,
              sheet == nil || sheet == .account || sheet == .claudeDesktopRestore || sheet == .desktopLaunch(.claude)
                || (sheet == .claudeDesktopGateway && !busyBinding) else { return }
        claudeDesktopResult = nil
        if launchID == nil { recheckClaudeDesktopGateway() }
        let target = DesktopSheet.claudeDesktopGateway
        guard let user = session, !needsReconnect, user.expiresAt > Date() else { requestBindingLogin(target); return }
        clearBinding()
        pendingBinding = nil
        claudeDesktopLaunchError = nil
        if launchID != nil { showLaunchSheet(target) } else { sheet = target }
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

    func openClaudeDesktopRestore() { openClaudeDesktopRestore(launchID: nil) }

    private func openClaudeDesktopRestore(launchID: UUID?) {
        guard desktopLaunch?.id == launchID, claudeDesktopOperation == nil,
              sheet == nil || sheet?.isClaudeDesktopGateway == true || sheet == .desktopLaunch(.claude) else { return }
        clearBinding()
        claudeDesktopLaunchError = nil
        if launchID != nil { showLaunchSheet(.claudeDesktopRestore) }
        else { sheet = .claudeDesktopRestore; recheckClaudeDesktopGateway() }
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
            claudeDesktopStatus = status
        } catch {
            claudeDesktopStatus = nil
            claudeDesktopResult = nil
            if claudeDesktopOperationError == nil { claudeDesktopOperationError = "无法读取 Claude Desktop 的本机 Gateway 配置。" }
        }
    }

    var canApplyClaudeDesktopGateway: Bool {
        canPrepareClaudeDesktopGateway && canModifyClaudeDesktopGateway && claudeDesktopStatus?.canApply == true
    }

    var canRestoreClaudeDesktopGateway: Bool {
        desktopLaunch == nil && canModifyClaudeDesktopGateway && claudeDesktopStatus?.canRestore == true
    }

    var canRecoverClaudeDesktopGateway: Bool {
        desktopLaunch == nil && canModifyClaudeDesktopGateway && claudeDesktopStatus?.canRecover == true
    }

    private var canModifyClaudeDesktopGateway: Bool {
        claudeDesktopLibrary != nil && claudeDesktopStatus?.conflict == false && !checkingClaudeDesktopGateway
            && claudeDesktopOperation == nil && !openingTools.contains(.claude)
    }

    func applyClaudeDesktopGateway() {
        guard canApplyClaudeDesktopGateway, let library = claudeDesktopLibrary,
              let expected = desktopLaunch?.claudeConfigurationBaseline ?? claudeDesktopStatus,
              let user = session, let id = selectedKeyID else { return }
        let target = DesktopSheet.claudeDesktopGateway
        guard user.expiresAt > Date() else { reportBindingError(DesktopAccountError.invalidPAT, target: target); return }
        let model = claudeDesktopExplicitModel, request = bindID, epoch = generation
        let launchID = desktopLaunch?.tool == .claude && desktopLaunch?.usesBeeBridge == true ? desktopLaunch?.id : nil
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
                if let launchID {
                    setLaunchSelection(launchID, keyID: id, verifiedKey: key)
                    try requireCurrentLaunch(launchID)
                    beginDesktopConfiguration(launchID)
                }
            } catch {
                if isCurrentBinding(target, request: request, epoch: epoch) && !(error is CancellationError) {
                    reportBindingError(error, target: target)
                }
                return
            }
            await finishClaudeDesktopOperation(.apply, library: library, expected: expected, model: model?.name, launchID: launchID) {
                try await library.apply(model: model?.name, behavesAs: model?.behavesAs, key: key, expecting: expected)
            }
        }
    }

    func restoreClaudeDesktopGateway() {
        guard canRestoreClaudeDesktopGateway, let library = claudeDesktopLibrary, let expected = claudeDesktopStatus else { return }
        restoreClaudeDesktopGateway(library, expecting: expected, launchID: nil)
    }

    var canConfirmClaudeDesktopRestore: Bool {
        sheet == .claudeDesktopRestore && desktopLaunch?.tool == .claude && desktopLaunch?.usesBeeBridge == false
            && claudeDesktopRestorePreview?.canRestore == true && canModifyClaudeDesktopGateway
    }

    func confirmClaudeDesktopRestore() {
        guard canConfirmClaudeDesktopRestore, let request = desktopLaunch,
              let library = claudeDesktopLibrary, let expected = claudeDesktopRestorePreview else { return }
        restoreClaudeDesktopGateway(library, expecting: expected, launchID: request.id)
    }

    private func restoreClaudeDesktopGateway(_ library: ClaudeDesktopGatewayLibrary,
                                            expecting expected: ClaudeDesktopGatewayStatus, launchID: UUID?) {
        startClaudeDesktopOperation(.restore)
        if let launchID { beginDesktopConfiguration(launchID) }
        let task = Task {
            defer { claudeDesktopOperation = nil }
            await finishClaudeDesktopOperation(.restore, library: library, expected: expected, launchID: launchID) {
                try await library.restore(expecting: expected)
            }
        }
        if launchID != nil { desktopLaunchTask = task }
    }

    func recoverClaudeDesktopGateway() {
        guard desktopLaunch == nil, canRecoverClaudeDesktopGateway,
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
                                              launchID: UUID? = nil,
                                              action: () async throws -> ClaudeDesktopGatewayStatus) async {
        do {
            if let launchID { try requireCurrentLaunch(launchID) }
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
                if let launchID, desktopLaunch?.id == launchID {
                    try requireCurrentLaunch(launchID)
                    desktopLaunchTask = nil
                    openAfterConfiguration(.claude(status), id: launchID)
                }
            } else {
                claudeDesktopOperationError = "Claude Desktop 配置回读与预期不符。请核对当前 Profile。"
                if let launchID, let message = claudeDesktopOperationError { endDesktopConfiguration(launchID, message: message) }
            }
        } catch is CancellationError {
            if let launchID, desktopLaunch?.id == launchID { abandonDesktopLaunch() }
        } catch {
            claudeDesktopOperationError = (error as? LocalizedError)?.errorDescription
                ?? "无法确认 Claude Desktop 本机配置操作的结果。请核对当前 Profile。"
            await readClaudeDesktopGateway(library)
            if let launchID, let message = claudeDesktopOperationError { endDesktopConfiguration(launchID, message: message) }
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

    func openConflict(_ tool: ClientTool) { openConflict(tool, launchID: nil) }

    private func openConflict(_ tool: ClientTool, launchID: UUID?) {
        guard desktopLaunch?.id == launchID, tool == .codex || hasManagedClaudeCLI else { return }
        if launchID != nil { showLaunchSheet(.conflict(tool)) } else { sheet = .conflict(tool) }
        prepareRestore(tool)
    }

    func prepareRestore(_ tool: ClientTool) {
        guard sheet == .conflict(tool) else { return }
        clearRestorePreview()
        let request = previewID
        let launchID = desktopLaunch?.id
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
                if launchID != nil, options.preview?.source != .official && options.preview?.source != .other {
                    abandonDesktopLaunch(closeSheet: false)
                }
            } catch {
                if previewID == request, sheet == .conflict(tool) {
                    restoreMessage = error.localizedDescription
                    if launchID != nil { abandonDesktopLaunch(closeSheet: false) }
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
        guard desktopLaunch == nil else { return }
        if tool == .claude {
            if source == .official { openLegacyClaudeRestore() }
            return
        }
        if case .bind = sheet { return }
        guard let row = availableRestoreRoute(tool), row.source != source else { return }
        if row.source == .conflict { openConflict(tool); return }
        if tool == .codex && source == .bee && row.restoreDestination == .bee { openConflict(tool); return }
        if source == .official {
            if row.source == .bee && (tool == .claude || !row.canRestore) { openConflict(tool); return }
            guard row.canRestore else { notice = "这款工具没有已保存的官方基线，请先核对当前服务。"; return }
            if row.restoreDestination != .official { openConflict(tool); return }
            performSwitch(tool, to: source, key: nil, binding: nil); return
        }
        guard source == .bee else { return }
        guard let session, !needsReconnect else { requestBindingLogin(.bind(tool)); return }
        if row.canReactivate { performSwitch(tool, to: .bee, key: nil, binding: nil); return }
        if let binding = records.binding(accountID: session.id, tool: tool),
           let key = try? accounts.cachedModelKey(accountID: session.id, keyID: binding.keyID) {
            performSwitch(tool, to: .bee, key: key, binding: binding); return
        }
        retryBinding(tool)
    }

    private func requestBindingLogin(_ target: DesktopSheet) {
        clearBinding()
        pendingBinding = target
        if desktopLaunch?.owns(target) == true { showLaunchSheet(.account) } else { sheet = .account }
    }

    func retryBinding(_ tool: ClientTool) {
        let launchID = sheet == .bind(tool) && desktopLaunch?.tool == tool ? desktopLaunch?.id : nil
        retryBinding(tool, launchID: launchID)
    }

    private func retryBinding(_ tool: ClientTool, launchID: UUID?) {
        guard tool == .codex, desktopLaunch?.id == launchID, let row = availableBindingRoute(tool),
              sheet == nil || sheet == .account || sheet == .desktopLaunch(tool)
                || (sheet == .bind(tool) && !busyBinding) else { return }
        if row.source == .conflict {
            dismissSheet()
            openConflict(tool)
            return
        }
        let target = DesktopSheet.bind(tool)
        guard let user = session, !needsReconnect, user.expiresAt > Date() else { requestBindingLogin(target); return }
        clearBinding()
        pendingBinding = nil
        if launchID != nil { showLaunchSheet(target) } else { sheet = target }
        busyBinding = true
        let request = bindID, epoch = generation
        bindTask = Task {
            defer { finishBindingRequest(request) }
            do {
                guard isCurrentBinding(target, request: request, epoch: epoch) else { return }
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
                guard isCurrentBinding(target, request: request, epoch: epoch) else { return }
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
            accountMessage = error.localizedDescription
            if desktopLaunch?.keyID != nil { abandonDesktopLaunch() }
            requestBindingLogin(target)
        } else {
            bindingMessage = error.localizedDescription
        }
    }

    func canConfirmBinding(_ tool: ClientTool) -> Bool {
        guard tool == .codex, sheet == .bind(tool), !busyBinding, session != nil, !needsReconnect, hasVerifiedCodexKey,
              let row = availableBindingRoute(tool), row.source != .conflict,
              let id = selectedKeyID, keys.contains(where: { $0.id == id && $0.usable }) else { return false }
        return selectedModel.isEmpty || models.contains(selectedModel)
    }

    func confirmBinding(_ tool: ClientTool) {
        guard canConfirmBinding(tool), let user = session, let keyID = selectedKeyID else { return }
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
            let launchID = desktopLaunch?.id
            if let launchID {
                setLaunchSelection(launchID, keyID: keyID, verifiedKey: key)
                try requireCurrentLaunch(launchID)
                clearBinding()
            } else { dismissSheet() }
            performSwitch(tool, to: .bee, key: key, binding: binding, launchID: launchID)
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
        let launchID = desktopLaunch?.tool == tool ? desktopLaunch?.id : nil
        performSwitch(tool, to: preview.source, key: nil, binding: nil, confirmed: preview, restoreRequest: request, launchID: launchID)
    }
    private func openingWithConfiguration(_ tool: ClientTool) -> Bool {
        openingCLIs.contains(tool) || (tool == .codex && openingTools.contains(tool))
    }

    private func beginRouteJob(_ tool: ClientTool) {
        routeRevisions[tool] = UUID()
        routeJobs.insert(tool)
        tools[tool, default: .init()].busy = true
    }

    private func performSwitch(_ tool: ClientTool, to target: ToolSource, key: String?, binding: ToolBinding?,
                               confirmed: RouteRestorePreview? = nil, restoreRequest: UUID? = nil, launchID: UUID? = nil) {
        guard desktopLaunch?.id == launchID, !routeJobs.contains(tool), !openingWithConfiguration(tool) else { return }
        beginRouteJob(tool)
        if let launchID { beginDesktopConfiguration(launchID) }
        let before = tools[tool]?.source ?? .unknown, owner = session?.id, epoch = generation
        let task = Task {
            defer { routeJobs.remove(tool); tools[tool, default: .init()].busy = false }
            do {
                if let launchID {
                    try requireCurrentLaunch(launchID)
                    if tool == .codex, target == .bee {
                        let current = try await inspectRoute(routes, .codex, owner)
                        try requireCurrentLaunch(launchID)
                        guard current.configurationFingerprint != nil,
                              current.configurationFingerprint == desktopLaunch?.codexBindingBaseline else {
                            throw RouteProblem("Codex 配置已变化。请核对当前来源。")
                        }
                    }
                }
                if tool == .claude, try await !routes.hasManagedClaudeCLI() {
                    hasManagedClaudeCLI = false
                    throw RouteProblem("没有可恢复的受管 Claude Code CLI 配置。")
                }
                let next: RouteSnapshot
                if let confirmed { next = try await routes.restore(tool, confirming: confirmed, accountID: owner) }
                else if target == .bee, let key, let binding { next = try await routes.apply(tool, model: binding.model, key: key, accountID: owner) }
                else if target == .bee { next = try await routes.reactivate(tool, accountID: owner) }
                else { next = try await routes.restore(tool, expecting: .official, accountID: owner) }
                var row = tools[tool] ?? .init()
                applySnapshot(next, to: &row, accountID: owner)
                tools[tool] = row
                if tool == .claude { hasManagedClaudeCLI = (try? await routes.hasManagedClaudeCLI()) == true }
                guard next.source == target else {
                    notice = "配置回读与预期不一致，请核对当前来源。"
                    if let launchID { endDesktopConfiguration(launchID, message: notice ?? next.detail) }
                    if next.source == .conflict, sheet == nil { openConflict(tool) }
                    return
                }
                if launchID == nil, previewID == restoreRequest, sheet == .conflict(tool) { dismissSheet() }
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
                records.record(.init(date: Date(), tool: tool, from: before, to: next.source, detail: message))
                history = records.events; notice = message; saveRecords()
                if let launchID, desktopLaunch?.id == launchID {
                    try requireCurrentLaunch(launchID)
                    desktopLaunchTask = nil
                    clearRestorePreview()
                    openAfterConfiguration(.codex(next), id: launchID)
                }
            } catch is CancellationError {
                if let launchID, desktopLaunch?.id == launchID { abandonDesktopLaunch() }
            } catch {
                let message = error.localizedDescription
                let accountID = session?.id
                do {
                    let snapshot = try await inspectRoute(routes, tool, accountID)
                    var row = tools[tool] ?? .init()
                    applySnapshot(snapshot, to: &row, accountID: accountID)
                    tools[tool] = row
                    if confirmed == nil && snapshot.source == .conflict && launchID == nil && sheet == nil { openConflict(tool) }
                } catch {
                    setUnknownRoute(&tools[tool, default: .init()], detail: error.localizedDescription)
                }
                if previewID == restoreRequest, sheet == .conflict(tool) {
                    clearRestorePreview()
                    restoreMessage = message
                }
                if let launchID { endDesktopConfiguration(launchID, message: message) }
                else { notice = message }
            }
        }
        if launchID != nil { desktopLaunchTask = task }
    }
    private func saveRecords() {
        guard recordsWritable else { return }
        do { try records.save(to: recordsURL) }
        catch { notice = "本机记录未能保存。请检查应用支持目录权限。" }
    }
}

private struct DesktopLaunchRequest {
    enum Target { case bee, original }

    let id = UUID()
    let tool: ClientTool
    let target: Target
    let context: DesktopToolContext
    var accountID: Int64?
    var accountGeneration: UUID
    var keyID: Int64?
    var keyFingerprint: String?
    var codexBindingBaseline: String?
    var claudeConfigurationBaseline: ClaudeDesktopGatewayStatus?
    var readback: DesktopLaunchReadback?
    var status = DesktopLaunchStatus.preparing

    var usesBeeBridge: Bool { target == .bee }

    func owns(_ sheet: DesktopSheet?) -> Bool {
        if sheet == .desktopLaunch(tool) { return true }
        if tool == .codex { return usesBeeBridge ? sheet == .account || sheet == .bind(tool) : sheet == .conflict(tool) }
        return usesBeeBridge ? sheet == .account || sheet == .claudeDesktopGateway : sheet == .claudeDesktopRestore
    }
}

private enum DesktopLaunchReadback: Sendable {
    case codex(RouteSnapshot)
    case claude(ClaudeDesktopGatewayStatus)
}

private enum DesktopLaunchGate: Error { case claudeRunning }
