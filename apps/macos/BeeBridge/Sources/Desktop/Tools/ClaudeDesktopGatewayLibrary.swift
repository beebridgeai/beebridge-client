import AppKit
import Darwin
import Foundation
#if SWIFT_PACKAGE
import CredentialVault
#endif

struct ClaudeDesktopGatewayStatus: Equatable, Sendable {
    // The local picker points to BeeBridge. Claude owns the running deployment mode.
    let usingBeeBridge: Bool
    let canApply: Bool
    let canRestore: Bool
    let canRecover: Bool
    let runningProcessIDs: Set<pid_t>
    var isRunning: Bool { !runningProcessIDs.isEmpty }
    var attribution: ToolKeyAttribution?
    var previousAttribution: ToolKeyAttribution?
    var previousWasBeeBridge = false
    var waitingForRelaunch = false
    var waitingForLaunch = false
    var modelAlias: String?
    var allowsManualImport: Bool { issue == .format }
    let model: String?
    let modelDiscoveryDisabled: Bool
    let activeProfileName: String?
    let originalProfileName: String?
    var conflict: Bool { issue?.isConflict == true }
    var detail: String? { issue?.localizedDescription }

    fileprivate let issue: ClaudeDesktopGatewayIssue?
    fileprivate let fingerprint: String?

    /// Compares the local Profile without considering running processes.
    func matchesLocalConfiguration(_ expected: Self) -> Bool {
        guard canApply, expected.canApply, !canRecover, !expected.canRecover, let fingerprint else { return false }
        return fingerprint == expected.fingerprint && usingBeeBridge == expected.usingBeeBridge
    }
}

private struct ClaudeProcess: Codable, Equatable, Sendable {
    let id: pid_t
    let launchedAt: Date?

    func matches(_ other: Self) -> Bool {
        id == other.id && (launchedAt == nil || other.launchedAt == nil || launchedAt == other.launchedAt)
    }
}

enum ClaudeDesktopGatewayIssue: LocalizedError, Equatable {
    case managed, format, conflict, missingOriginal, pending, busy, unsafe, noRestore, invalidSelection

    var isConflict: Bool {
        switch self {
        case .format, .conflict, .missingOriginal, .unsafe: true
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .managed: "检测到 Claude Desktop 的托管设置。请通过 Claude Desktop 或管理员更改 Gateway。"
        case .format: "无法识别 Claude Desktop 的本机 Profile 格式。请在 Claude Desktop 中管理配置。"
        case .conflict: "Claude Desktop 配置或蜂桥事务已发生变化。请重新读取，并在 Claude Desktop 中核对 Profile。"
        case .missingOriginal: "原 Claude Desktop Profile 已找不到或无法核验。请在 Claude Desktop 中选择可用配置。"
        case .pending: "上一次 Claude Desktop 配置操作尚未完成。可修复该操作，或在 Claude Desktop 中管理 Profile。"
        case .busy: "另一项 Claude Desktop 配置操作正在进行。请稍后重新读取。"
        case .unsafe: "无法安全访问 Claude Desktop 的本机配置。请检查文件权限或使用应用内配置。"
        case .noRestore: "当前配置没有可自动恢复的原 Profile。请在 Claude Desktop 中选择。"
        case .invalidSelection: "请选择有效的蜂桥 API Key，并核对高级模型设置。"
        }
    }
}

enum ClaudeDesktopGatewayCheckpoint: Sendable {
    case prepared, beforeProfile, profileWritten, beforeMetadata, metadataWritten
}

actor ClaudeDesktopGatewayLibrary {
    private static let bundleID = "com.anthropic.claudefordesktop"
    private static let metaName = "_meta.json"
    private static let stateName = "state-v1.json"
    private static let stateLimit = 8 * 1024

    private let libraryDirectory: URL
    private let stateDirectory: URL
    private let managedPreferences: [URL]
    private let checkForcedPreferences: Bool
    private let runningClaude: @Sendable () -> [ClaudeProcess]

    private func runningClaudeProcessIDs() -> Set<pid_t> { Set(runningClaude().map(\.id)) }
    private let checkpoint: @Sendable (ClaudeDesktopGatewayCheckpoint) throws -> Void

    init() {
        let support = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let managed = URL(fileURLWithPath: "/Library/Managed Preferences", isDirectory: true)
        let plist = Self.bundleID + ".plist"
        libraryDirectory = support.appendingPathComponent("Claude-3p/configLibrary")
        stateDirectory = support.appendingPathComponent("BeeBridge/Desktop/ClaudeDesktopGateway")
        managedPreferences = [managed.appendingPathComponent(plist),
                              managed.appendingPathComponent(NSUserName()).appendingPathComponent(plist)]
        checkForcedPreferences = true
        runningClaude = {
            NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID)
                .filter { !$0.isTerminated && $0.processIdentifier > 0 }
                .map { ClaudeProcess(id: $0.processIdentifier, launchedAt: $0.launchDate) }
        }
        checkpoint = { _ in }
    }

    init(libraryDirectory: URL, stateDirectory: URL, managedPreferences: [URL] = [],
         runningProcessIDs: @escaping @Sendable () -> Set<pid_t> = { [] },
         checkpoint: @escaping @Sendable (ClaudeDesktopGatewayCheckpoint) throws -> Void = { _ in }) {
        self.libraryDirectory = libraryDirectory
        self.stateDirectory = stateDirectory
        self.managedPreferences = managedPreferences
        self.checkForcedPreferences = false
        runningClaude = { runningProcessIDs().map { ClaudeProcess(id: $0, launchedAt: nil) } }
        self.checkpoint = checkpoint
    }

    func inspect() throws -> ClaudeDesktopGatewayStatus {
        let running = runningClaudeProcessIDs()
        do {
            let path = try checkedLibraryPath()
            let library = try RouteDirectory.open(path)
            let state = try openJournal(for: path, create: false).map(loadState)
            if let state, let pending = state.value.pending {
                guard let library else { throw ClaudeDesktopGatewayIssue.conflict }
                return try recoveryStatus(library, state: state, pending: pending, running: running)
            }
            return try context(library, path: path, state: state?.value ?? State(), running: running).status
        } catch let issue as ClaudeDesktopGatewayIssue {
            return unavailable(issue, running: runningClaudeProcessIDs())
        } catch let error as RouteProblem {
            if error.message == RouteProblem.drift.message { return unavailable(.conflict, running: runningClaudeProcessIDs()) }
            return unavailable(.unsafe, running: runningClaudeProcessIDs())
        }
    }

    func apply(model: String? = nil, behavesAs: String? = nil, key: String,
               expecting: ClaudeDesktopGatewayStatus? = nil, attribution: ToolKeyAttribution? = nil) throws -> ClaudeDesktopGatewayStatus {
        let selection = model.map { ClaudeDesktopGateway.Model(name: $0, behavesAs: behavesAs) }
        guard AccountCredentialFormat.modelKey(key) == key, selection?.isValid(excluding: key) != false,
              model != nil || behavesAs == nil,
              attribution?.isSafe(for: attribution?.accountID, excluding: key) != false else {
            throw ClaudeDesktopGatewayIssue.invalidSelection
        }
        return try mutate(expecting: expecting, creatingLibrary: true) { library, journal, state, current in
            var record: Record
            if let registered = state.value.record {
                record = registered
            } else {
                record = Record(id: UUID().uuidString.lowercased(), previousID: current.meta.activeID,
                                canReturnToOriginal: true)
            }
            if current.meta.activeID != record.id {
                record.previousID = current.meta.activeID
                record.canReturnToOriginal = true
            }
            let profile = try Profile.make(model: selection, key: key, existing: current.profile)
            let metaAfter = try current.meta.applying(record.id, registering: state.value.record == nil)
            if current.meta.activeID != record.id || profile != current.profile?.version || record.attribution != attribution {
                record.activation = transition(from: current.status)
            }
            record.attribution = attribution
            record.keyFingerprint = attribution.map { _ in routeDigest(Data(key.utf8)) }
            return try commit(library, journal: journal, state: state, current: current, record: record, activeAfter: record.id,
                              metaAfter: metaAfter, profileAfter: profile)
        }
    }

    func restore(expecting: ClaudeDesktopGatewayStatus? = nil) throws -> ClaudeDesktopGatewayStatus {
        try mutate(expecting: expecting) { library, journal, state, current in
            guard current.status.canRestore, var record = state.value.record else {
                throw current.status.issue ?? ClaudeDesktopGatewayIssue.noRestore
            }
            let originalID = record.previousID
            let metaAfter = try current.meta.applying(originalID)
            record.previousID = nil
            record.canReturnToOriginal = false
            record.activation = transition(from: current.status)
            record.attribution = nil
            record.keyFingerprint = nil
            return try commit(library, journal: journal, state: state, current: current, record: record, activeAfter: originalID,
                              metaAfter: metaAfter, profileAfter: nil)
        }
    }

    func recover(expecting: ClaudeDesktopGatewayStatus? = nil) throws -> ClaudeDesktopGatewayStatus {
        try Task.checkCancellation()
        let path = try checkedLibraryPath()
        guard let journal = try openJournal(for: path, create: false) else { throw ClaudeDesktopGatewayIssue.noRestore }
        guard let library = try RouteDirectory.open(path) else { throw ClaudeDesktopGatewayIssue.conflict }
        return try withLibraryLock(library, journal: journal) {
            try checkManaged()
            let state = try loadState(journal)
            guard let pending = state.value.pending else { throw ClaudeDesktopGatewayIssue.conflict }
            let plan = try recoveryPlan(library, pending: pending, state: state)
            if let expecting, expecting.fingerprint != plan.fingerprint { throw ClaudeDesktopGatewayIssue.conflict }
            return try finishRecovery(plan, library: library, journal: journal, state: state, pending: pending)
        }
    }

    private func checkedLibraryPath() throws -> String {
        try checkManaged()
        for url in [libraryDirectory, stateDirectory] {
            let host = url.host(percentEncoded: false) ?? ""
            guard url.isFileURL, host.isEmpty || host.lowercased() == "localhost" else { throw ClaudeDesktopGatewayIssue.unsafe }
        }
        let library = try RouteDirectory.scopedPath(libraryDirectory.path)
        let state = try RouteDirectory.scopedPath(stateDirectory.path)
        let libraryComparison = library.lowercased()
        let stateComparison = state.lowercased()
        guard stateComparison != libraryComparison, !stateComparison.hasPrefix(libraryComparison + "/"),
              !libraryComparison.hasPrefix(stateComparison + "/") else { throw ClaudeDesktopGatewayIssue.unsafe }
        return library
    }

    private func openJournal(for path: String, create: Bool) throws -> RouteDirectory? {
        let scope = routeDigest(Data(path.utf8))
        return try RouteDirectory.open(stateDirectory.appendingPathComponent(scope).path, create: create, privateMode: true)
    }

    private func checkManaged() throws {
        try ClaudeDesktopManagedPreferences.check(files: managedPreferences, forcedDomain: checkForcedPreferences ? Self.bundleID : nil)
    }

    private func mutate(expecting: ClaudeDesktopGatewayStatus?, creatingLibrary: Bool = false,
                        _ action: (RouteDirectory, RouteDirectory, StateRead, Context) throws -> ClaudeDesktopGatewayStatus) throws -> ClaudeDesktopGatewayStatus {
        try Task.checkCancellation()
        let path = try checkedLibraryPath()
        let existing = try RouteDirectory.open(path)
        let existingJournal = try openJournal(for: path, create: false)
        var baseline = expecting
        if existing == nil || existingJournal == nil {
            let state = try existingJournal.map(loadState)?.value ?? State()
            guard state.pending == nil else { throw ClaudeDesktopGatewayIssue.pending }
            let current = try context(existing, path: path, state: state, running: runningClaudeProcessIDs())
            try verifyPreview(expecting, current: current.status)
            guard creatingLibrary else { throw ClaudeDesktopGatewayIssue.noRestore }
            baseline = current.status
        }
        try checkManaged()
        try Task.checkCancellation()
        guard let library = try existing ?? RouteDirectory.open(path, create: true, privateMode: true),
              library.path == path else { throw ClaudeDesktopGatewayIssue.conflict }
        guard let journal = try existingJournal ?? openJournal(for: path, create: true) else { throw RouteProblem.io }
        return try withLibraryLock(library, journal: journal) {
            try checkManaged()
            let state = try loadState(journal)
            guard state.value.pending == nil else { throw ClaudeDesktopGatewayIssue.pending }
            let current = try context(library, path: path, state: state.value, running: runningClaudeProcessIDs())
            try verifyPreview(baseline, current: current.status)
            return try action(library, journal, state, current)
        }
    }

    private func verifyPreview(_ expecting: ClaudeDesktopGatewayStatus?, current: ClaudeDesktopGatewayStatus) throws {
        if let expecting, !expecting.canApply || expecting.fingerprint != current.fingerprint {
            throw ClaudeDesktopGatewayIssue.conflict
        }
    }

    private func withLibraryLock<T>(_ library: RouteDirectory, journal: RouteDirectory, _ action: () throws -> T) throws -> T {
        // The directory lock serializes BeeBridge writers even across different state directories.
        let fd = open(library.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ClaudeDesktopGatewayIssue.unsafe }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ClaudeDesktopGatewayIssue.busy }
        defer { _ = flock(fd, LOCK_UN) }
        return try journal.withLock("lock", action)
    }

    private func unavailable(_ issue: ClaudeDesktopGatewayIssue, running: Set<pid_t>) -> ClaudeDesktopGatewayStatus {
        .init(usingBeeBridge: false, canApply: false, canRestore: false, canRecover: false, runningProcessIDs: running,
              model: nil, modelDiscoveryDisabled: false, activeProfileName: nil, originalProfileName: nil, issue: issue, fingerprint: nil)
    }

    private struct Context {
        let meta: Meta
        let profile: RouteFileRead?
        let status: ClaudeDesktopGatewayStatus
        let originals: [String: OpaqueClaudeProfile]
    }

    private func context(_ library: RouteDirectory?, path: String, state: State, running: Set<pid_t>) throws -> Context {
        let record = state.record
        guard library != nil || record == nil else { throw ClaudeDesktopGatewayIssue.conflict }
        let meta = try Meta.read(library, allowedWithoutIndex: record == nil ? [] : nil)
        if let record, !meta.contains(record.id) { throw ClaudeDesktopGatewayIssue.conflict }
        let usingBeeBridge = record.map { meta.activeID == $0.id } ?? false
        if let record, record.canReturnToOriginal, !usingBeeBridge, meta.activeID != record.previousID {
            throw ClaudeDesktopGatewayIssue.conflict
        }
        if let originalID = record?.previousID, meta.activeID == record?.id, !meta.contains(originalID) {
            throw ClaudeDesktopGatewayIssue.missingOriginal
        }
        var originals: [String: OpaqueClaudeProfile] = [:]
        for id in [meta.activeID, usingBeeBridge ? record?.previousID : nil].compactMap({ $0 }) where id != record?.id {
            guard let library, let original = try OpaqueClaudeProfile.read(id, in: library) else {
                throw ClaudeDesktopGatewayIssue.missingOriginal
            }
            originals[id] = original
        }
        let profile = try record.flatMap { try library?.read($0.id + ".json", privateMode: 0o600) }
        let models = try profile.map { try Profile.models(from: $0) }
        let fingerprint = ([path, meta.file.stamp, record?.id ?? "", record?.previousID ?? "",
                            record?.canReturnToOriginal == true ? "recorded" : "", profile?.stamp ?? ""] +
                           originals.keys.sorted().compactMap { originals[$0]?.stamp }).joined(separator: "\0")
        var status = ClaudeDesktopGatewayStatus(usingBeeBridge: usingBeeBridge, canApply: true,
                                               canRestore: usingBeeBridge && record?.canReturnToOriginal == true,
                                               canRecover: false, runningProcessIDs: running,
                                               model: usingBeeBridge ? models?.explicit : nil,
                                               modelDiscoveryDisabled: usingBeeBridge && models?.discoveryDisabled == true,
                                               activeProfileName: meta.name(for: meta.activeID),
                                               originalProfileName: usingBeeBridge ? meta.name(for: record?.previousID) : nil, issue: nil,
                                               fingerprint: routeDigest(Data(fingerprint.utf8)))
        if usingBeeBridge, let profile, let record, let binding = record.attribution,
           let expected = record.keyFingerprint, try Profile.keyFingerprint(profile) == expected {
            status.attribution = binding
        }
        status.modelAlias = usingBeeBridge ? models?.alias : nil
        if let activation = record?.activation {
            let processes = runningClaude()
            let oldRunning = processes.contains { process in
                activation.oldProcesses.contains(where: { $0.matches(process) })
                    || process.launchedAt.map { $0 <= activation.startedAt } == true
            }
            status.waitingForRelaunch = oldRunning
            status.waitingForLaunch = processes.isEmpty
            if oldRunning {
                status.previousAttribution = activation.previousAttribution
                status.previousWasBeeBridge = activation.previousWasBeeBridge
            }
        }
        return Context(meta: meta, profile: profile, status: status, originals: originals)
    }

    private func transition(from current: ClaudeDesktopGatewayStatus) -> Activation {
        .init(startedAt: Date(), oldProcesses: runningClaude(), previousAttribution: current.waitingForRelaunch
              ? current.previousAttribution : current.attribution,
              previousWasBeeBridge: current.waitingForRelaunch ? current.previousWasBeeBridge : current.usingBeeBridge)
    }

    private struct Activation: Codable, Equatable {
        let startedAt: Date
        let oldProcesses: [ClaudeProcess]
        let previousAttribution: ToolKeyAttribution?
        let previousWasBeeBridge: Bool
    }

    private struct Record: Codable, Equatable {
        let id: String
        var previousID: String?
        var canReturnToOriginal: Bool
        var attribution: ToolKeyAttribution?
        var keyFingerprint: String?
        var activation: Activation?

        var valid: Bool {
            Meta.validID(id) && previousID != id && (canReturnToOriginal || previousID == nil) &&
                (previousID.map(Meta.validID) ?? true)
        }
    }

    private struct Pending: Codable, Equatable {
        let id: UUID
        let next: Record
        let activeBefore: String?
        let activeAfter: String?
        let metadataBefore: String
        let metadataBeforeIdentity: String
        let metadataAfter: String
        let profileBefore: String
        let profileBeforeIdentity: String
        let profileAfter: String
        let profileAfterWithoutKey: String?
        let originalStamps: [String: String]

        var stagePrefix: String { ".beebridge-gateway-" + id.uuidString.lowercased() }
        var unindexedFiles: Set<String>? {
            guard metadataBefore == "missing" else { return nil }
            return [next.id + ".json", stagePrefix + ".profile", stagePrefix + ".meta"]
        }
    }

    private struct State: Codable, Equatable {
        var record: Record?
        var pending: Pending?
    }

    private typealias StateRead = (value: State, file: RouteFileRead)

    private func loadState(_ journal: RouteDirectory) throws -> StateRead {
        let file = try journal.read(Self.stateName, limit: Self.stateLimit, privateMode: 0o600)
        guard let bytes = file.version.bytes else { return (State(), file) }
        guard let fields = try? RouteValue.parse(bytes, for: .claude).object,
              Set(fields.keys).isSubset(of: ["record", "pending"]),
              let state = try? JSONDecoder().decode(State.self, from: bytes), state.record?.valid != false else {
            throw ClaudeDesktopGatewayIssue.conflict
        }
        if let pending = state.pending {
            guard pending.next.valid, state.record?.id == nil || state.record?.id == pending.next.id,
                  [pending.activeBefore, pending.activeAfter].compactMap({ $0 }).allSatisfy(Meta.validID),
                  pending.originalStamps.keys.allSatisfy(Meta.validID),
                  pending.originalStamps.keys.allSatisfy({ $0 != pending.next.id }),
                  pending.metadataBefore != "missing" || (state.record == nil && pending.activeBefore == nil &&
                      pending.metadataBeforeIdentity == "missing" && pending.profileBefore == "missing"),
                  [pending.metadataBefore, pending.metadataAfter, pending.profileBefore, pending.profileAfter].allSatisfy(Self.validStamp) else {
                throw ClaudeDesktopGatewayIssue.conflict
            }
        }
        return (state, file)
    }

    private static func validStamp(_ stamp: String) -> Bool {
        stamp.range(of: #"\A(?:missing|[a-f0-9]{64}:[0-9]+)\z"#, options: .regularExpression) != nil
    }

    private static func contentStamp(_ version: RouteFileVersion) -> String {
        version.mode.map { "\(version.digest):\($0)" } ?? "missing"
    }

    private func saveState(_ value: State, in journal: RouteDirectory, expected: RouteFileRead) throws -> StateRead {
        let bytes = try JSONEncoder().encode(value)
        try journal.replace(Self.stateName, with: .init(bytes, mode: 0o600), expected: expected, limit: Self.stateLimit)
        let result = try loadState(journal)
        guard result.value == value else { throw ClaudeDesktopGatewayIssue.conflict }
        return result
    }

    private func commit(_ library: RouteDirectory, journal: RouteDirectory, state: StateRead, current: Context,
                        record: Record, activeAfter: String?, metaAfter: RouteValue,
                        profileAfter: RouteFileVersion?) throws -> ClaudeDesktopGatewayStatus {
        let before = current.profile ?? .missing
        let after = profileAfter ?? before.version
        let metaVersion = metaAfter == current.meta.document ? current.meta.file.version
            : try current.meta.replacement(with: metaAfter)
        let pending = Pending(id: UUID(), next: record,
                              activeBefore: current.meta.activeID, activeAfter: activeAfter,
                              metadataBefore: Self.contentStamp(current.meta.file.version), metadataBeforeIdentity: current.meta.file.stamp,
                              metadataAfter: Self.contentStamp(metaVersion), profileBefore: Self.contentStamp(before.version),
                              profileBeforeIdentity: before.stamp, profileAfter: Self.contentStamp(after),
                              profileAfterWithoutKey: profileAfter == nil ? nil : try Profile.fingerprintWithoutKey(after),
                              originalStamps: current.originals.mapValues(\.stamp))
        let prepared = try saveState(State(record: state.value.record, pending: pending), in: journal, expected: state.file)
        try checkpoint(.prepared)
        let name = record.id + ".json"
        if before.version != after {
            try library.replace(name, with: after, expected: before, stage: pending.stagePrefix + ".profile") {
                try self.checkpoint(.beforeProfile)
                try self.verifyBaseline(library, current: current, pending: pending)
            }
        }
        try checkpoint(.profileWritten)
        let writtenProfile = try library.read(name, privateMode: 0o600)
        guard try matchesWrittenProfile(writtenProfile, pending: pending) else { throw ClaudeDesktopGatewayIssue.conflict }
        if current.meta.file.version != metaVersion {
            try library.replace(Self.metaName, with: metaVersion, expected: current.meta.file, stage: pending.stagePrefix + ".meta") {
                try self.checkpoint(.beforeMetadata)
                try self.verifyBaseline(library, current: current, pending: pending)
                try library.compare(name, expected: writtenProfile)
            }
        } else {
            try library.compare(Self.metaName, expected: current.meta.file)
        }
        try checkpoint(.metadataWritten)
        try checkManaged()
        let verified = try context(library, path: library.path, state: State(record: record), running: runningClaudeProcessIDs())
        guard verified.meta.file.version == metaVersion, verified.meta.activeID == pending.activeAfter,
              let finalProfile = verified.profile,
              try matchesWrittenProfile(finalProfile, pending: pending),
              verified.originals.allSatisfy({ current.originals[$0.key] == $0.value }) else {
            throw ClaudeDesktopGatewayIssue.conflict
        }
        _ = try saveState(State(record: record), in: journal, expected: prepared.file)
        return try readBack(library, record: record, expecting: verified)
    }

    private func verifyBaseline(_ library: RouteDirectory, current: Context, pending: Pending) throws {
        try checkManaged()
        if let allowed = pending.unindexedFiles {
            try Meta.verifyUnindexed(library, allowing: allowed)
        } else {
            try library.compare(Self.metaName, expected: current.meta.file)
        }
        for (id, identity) in current.originals {
            guard try OpaqueClaudeProfile.read(id, in: library) == identity else { throw ClaudeDesktopGatewayIssue.conflict }
        }
        try Task.checkCancellation()
    }

    private enum RecoveryAction { case discard, removeUnregisteredProfile, publishMetadata, commit }

    private struct RecoveryPlan {
        let action: RecoveryAction
        let meta: Meta
        let profile: RouteFileRead
        let metadataToPublish: RouteFileVersion?
        let fingerprint: String
    }

    private func recoveryStatus(_ library: RouteDirectory, state: StateRead, pending: Pending,
                                running: Set<pid_t>) throws -> ClaudeDesktopGatewayStatus {
        let plan = try recoveryPlan(library, pending: pending, state: state)
        let usingBeeBridge = plan.meta.activeID == pending.next.id
        let models = usingBeeBridge ? try Profile.models(from: plan.profile) : nil
        return .init(usingBeeBridge: usingBeeBridge, canApply: false, canRestore: false, canRecover: true,
                     runningProcessIDs: running, model: models?.explicit, modelDiscoveryDisabled: models?.discoveryDisabled == true,
                     activeProfileName: plan.meta.name(for: plan.meta.activeID),
                     originalProfileName: plan.meta.name(for: pending.next.previousID),
                     issue: .pending, fingerprint: plan.fingerprint)
    }

    private func recoveryPlan(_ library: RouteDirectory, pending: Pending, state: StateRead) throws -> RecoveryPlan {
        let meta = try Meta.read(library, allowedWithoutIndex: pending.unindexedFiles)
        let profile = try library.read(pending.next.id + ".json", privateMode: 0o600)
        let metadata = Self.contentStamp(meta.file.version)
        let content = Self.contentStamp(profile.version)
        let action: RecoveryAction
        var metadataToPublish: RouteFileVersion?
        if metadata == pending.metadataAfter, meta.activeID == pending.activeAfter,
           pending.metadataBefore != pending.metadataAfter || meta.file.stamp == pending.metadataBeforeIdentity,
           try matchesWrittenProfile(profile, pending: pending) {
            action = .commit
        } else {
            if content == pending.profileBefore, profile.stamp == pending.profileBeforeIdentity {
                // Pointer-only operations can finish from the metadata and profile already on disk.
                action = pending.profileBefore == pending.profileAfter && pending.metadataBefore != pending.metadataAfter
                    ? .publishMetadata : .discard
            } else if pending.profileAfter != pending.profileBefore, try matchesWrittenProfile(profile, pending: pending) {
                action = .publishMetadata
            } else {
                throw ClaudeDesktopGatewayIssue.conflict
            }
            if action == .publishMetadata {
                if meta.file.stamp == pending.metadataBeforeIdentity, metadata == pending.metadataBefore,
                   meta.activeID == pending.activeBefore {
                    let updated = try meta.applying(pending.activeAfter, registering: state.value.record == nil)
                    let version = try meta.replacement(with: updated)
                    guard Self.contentStamp(version) == pending.metadataAfter else { throw ClaudeDesktopGatewayIssue.conflict }
                    metadataToPublish = version
                } else if state.value.record == nil, pending.profileBefore == "missing", content == pending.profileAfter,
                          !meta.contains(pending.next.id) {
                    // Claude changed the picker after we created our file. Discard only the verified, unregistered copy.
                    return .init(action: .removeUnregisteredProfile, meta: meta, profile: profile,
                                 metadataToPublish: nil, fingerprint: recoveryFingerprint(library, state: state, meta: meta, profile: profile))
                } else {
                    throw ClaudeDesktopGatewayIssue.conflict
                }
            }
        }
        if action != .discard {
            try validateOriginals(pending, library: library)
            _ = try Profile.models(from: profile)
        }
        return RecoveryPlan(action: action, meta: meta, profile: profile, metadataToPublish: metadataToPublish,
                            fingerprint: recoveryFingerprint(library, state: state, meta: meta, profile: profile))
    }

    private func recoveryFingerprint(_ library: RouteDirectory, state: StateRead, meta: Meta, profile: RouteFileRead) -> String {
        routeDigest(Data([library.path, state.file.stamp, meta.file.stamp, profile.stamp].joined(separator: "\0").utf8))
    }

    private func finishRecovery(_ plan: RecoveryPlan, library: RouteDirectory, journal: RouteDirectory,
                                state: StateRead, pending: Pending) throws -> ClaudeDesktopGatewayStatus {
        let name = pending.next.id + ".json"
        let metaStage = pending.stagePrefix + ".meta"
        try checkManaged()
        try library.compare(name, expected: plan.profile)
        try library.compare(Self.metaName, expected: plan.meta.file)
        let discard = plan.action == .discard || plan.action == .removeUnregisteredProfile
        if !discard { try validateOriginals(pending, library: library) }
        // A hard exit before rename can leave a protected stage behind.
        try library.removeStage(pending.stagePrefix + ".profile")
        try library.removeStage(metaStage)
        if plan.action == .removeUnregisteredProfile {
            try library.replace(name, with: RouteFileVersion(), expected: plan.profile) {
                try self.checkManaged()
                try library.compare(Self.metaName, expected: plan.meta.file)
            }
        }
        if let after = plan.metadataToPublish {
            try library.replace(Self.metaName, with: after, expected: plan.meta.file, stage: metaStage) {
                try self.checkManaged()
                try library.compare(name, expected: plan.profile)
                if let allowed = pending.unindexedFiles { try Meta.verifyUnindexed(library, allowing: allowed) }
                try self.validateOriginals(pending, library: library)
            }
        }
        let record = discard ? state.value.record : pending.next
        let verified = try context(library, path: library.path, state: State(record: record), running: runningClaudeProcessIDs())
        let expectedMetadata = discard ? Self.contentStamp(plan.meta.file.version) : pending.metadataAfter
        guard Self.contentStamp(verified.meta.file.version) == expectedMetadata else { throw ClaudeDesktopGatewayIssue.conflict }
        if !discard {
            guard let profile = verified.profile, try matchesWrittenProfile(profile, pending: pending) else {
                throw ClaudeDesktopGatewayIssue.conflict
            }
        }
        _ = try saveState(State(record: record), in: journal, expected: state.file)
        return try readBack(library, record: record, expecting: verified)
    }

    private func readBack(_ library: RouteDirectory, record: Record?, expecting verified: Context) throws -> ClaudeDesktopGatewayStatus {
        try checkManaged()
        let final = try context(library, path: library.path, state: State(record: record), running: runningClaudeProcessIDs())
        guard final.status.fingerprint == verified.status.fingerprint else { throw ClaudeDesktopGatewayIssue.conflict }
        return final.status
    }

    private func validateOriginals(_ pending: Pending, library: RouteDirectory) throws {
        for (id, stamp) in pending.originalStamps {
            guard try OpaqueClaudeProfile.read(id, in: library)?.stamp == stamp else { throw ClaudeDesktopGatewayIssue.conflict }
        }
    }

    private func matchesWrittenProfile(_ profile: RouteFileRead, pending: Pending) throws -> Bool {
        if Self.contentStamp(profile.version) == pending.profileAfter { return true }
        // Claude may seal the now-applied Profile before BeeBridge finishes recording the result.
        guard let expected = pending.profileAfterWithoutKey else { return false }
        return try Profile.matchesSealedProfile(profile.version, fingerprint: expected)
    }

    private struct Meta {
        private static let appliedKey = "appliedId"
        private static let entriesKey = "entries"
        private static let defaultName = "BeeBridge"

        let file: RouteFileRead
        let document: RouteValue
        let activeID: String?
        let entries: [RouteValue]

        static func read(_ directory: RouteDirectory?, allowedWithoutIndex: Set<String>?) throws -> Self {
            let file = try directory?.read(ClaudeDesktopGatewayLibrary.metaName) ?? .missing
            guard let bytes = file.version.bytes else {
                guard let allowedWithoutIndex else { throw ClaudeDesktopGatewayIssue.format }
                if let directory { try verifyUnindexed(directory, allowing: allowedWithoutIndex) }
                // Claude Desktop 18.35363.2 uses this empty index before adding its first entry.
                // Keep it in memory until the real Profile can be registered in the same transaction.
                return Self(file: file, document: .object([appliedKey: .string(""), entriesKey: .array([])]),
                            activeID: nil, entries: [])
            }
            guard let document = try? RouteValue.parse(bytes, for: .claude), let object = document.object,
                  case .array(let entries) = object[entriesKey] else { throw ClaudeDesktopGatewayIssue.format }
            if ["hybridPointer", "enterpriseConfig"].contains(where: { object[$0].map { $0 != .null } ?? false }) {
                throw ClaudeDesktopGatewayIssue.managed
            }
            let ids = entries.compactMap { entry -> String? in
                guard let entry = entry.object, entry["name"]?.string != nil else { return nil }
                return entry["id"]?.string
            }
            guard ids.count == entries.count, ids.allSatisfy(validID), Set(ids).count == ids.count else {
                throw ClaudeDesktopGatewayIssue.format
            }
            guard let active = object[appliedKey]?.string else { throw ClaudeDesktopGatewayIssue.format }
            let activeID = active.isEmpty ? nil : active
            guard activeID.map(ids.contains) ?? true else { throw ClaudeDesktopGatewayIssue.format }
            return Self(file: file, document: document, activeID: activeID, entries: entries)
        }

        static func verifyUnindexed(_ directory: RouteDirectory, allowing files: Set<String>) throws {
            guard try RouteDirectory.open(directory.path, privateMode: true) != nil else { throw ClaudeDesktopGatewayIssue.conflict }
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            try directory.compare(ClaudeDesktopGatewayLibrary.metaName, expected: .missing)
            guard Set(names).isSubset(of: files) else { throw ClaudeDesktopGatewayIssue.format }
        }

        func replacement(with value: RouteValue) throws -> RouteFileVersion {
            .init(try value.encode(for: .claude), mode: file.version.mode ?? 0o600)
        }

        static func validID(_ id: String) -> Bool {
            UUID(uuidString: id) != nil && id == id.lowercased()
        }

        func contains(_ id: String) -> Bool { entries.contains { $0.object?["id"]?.string == id } }

        func name(for id: String?) -> String? {
            guard let id, let name = entries.first(where: { $0.object?["id"]?.string == id })?.object?["name"]?.string,
                  ClaudeDesktopGateway.displayable(name) else { return nil }
            return name
        }

        func applying(_ id: String?, registering: Bool = false) throws -> RouteValue {
            guard var object = document.object else { throw ClaudeDesktopGatewayIssue.format }
            if registering, let id {
                guard !contains(id) else { throw ClaudeDesktopGatewayIssue.conflict }
                object[Self.entriesKey] = .array(entries + [.object(["id": .string(id), "name": .string(Self.defaultName)])])
            } else if let id, !contains(id) {
                throw ClaudeDesktopGatewayIssue.missingOriginal
            }
            object[Self.appliedKey] = .string(id ?? "")
            return .object(object)
        }
    }

    private struct Profile {
        static func make(model: ClaudeDesktopGateway.Model?, key: String, existing: RouteFileRead?) throws -> RouteFileVersion {
            var config: [String: RouteValue] = [:]
            if let existing { config = try read(existing) }
            config["inferenceProvider"] = .string("gateway")
            config["inferenceCredentialKind"] = .string("static")
            config["inferenceGatewayBaseUrl"] = .string(ClaudeDesktopGateway.baseURL)
            config["inferenceGatewayAuthScheme"] = .string(ClaudeDesktopGateway.authScheme)
            config["inferenceGatewayApiKey"] = .string(key)
            config["inferenceCustomHeaders"] = .object([:])
            if config["modelDiscoveryEnabled"] == .bool(false) { config.removeValue(forKey: "modelDiscoveryEnabled") }
            config["inferenceModels"] = model.map { selection in
                var entry = ["name": RouteValue.string(selection.name)]
                entry["behavesAs"] = selection.behavesAs.map(RouteValue.string)
                return .array([.object(entry)])
            }
            return .init(try RouteValue.object(config).encode(for: .claude), mode: 0o600)
        }

        static func models(from profile: RouteFileRead) throws -> (explicit: String?, alias: String?, discoveryDisabled: Bool) {
            let config = try read(profile)
            let disabled = config["modelDiscoveryEnabled"] == .bool(false)
            guard let selection = config["inferenceModels"], selection != .null else { return (nil, nil, disabled) }
            guard case .array(let entries) = selection else { throw ClaudeDesktopGatewayIssue.conflict }
            guard let first = entries.first else { return (nil, nil, disabled) }
            guard let model = first.string ?? first.object?["name"]?.string, ClaudeDesktopGateway.displayable(model) else {
                throw ClaudeDesktopGatewayIssue.conflict
            }
            let alias = first.object?["behavesAs"]?.string.flatMap { ClaudeDesktopGateway.displayable($0) ? $0 : nil }
            return (model, alias, disabled)
        }

        static func keyFingerprint(_ profile: RouteFileRead) throws -> String? {
            let config = try read(profile)
            guard let key = config["inferenceGatewayApiKey"]?.string,
                  AccountCredentialFormat.modelKey(key) == key else { return nil }
            return routeDigest(Data(key.utf8))
        }

        static func fingerprintWithoutKey(_ profile: RouteFileVersion) throws -> String {
            guard let bytes = profile.bytes, var config = try RouteValue.parse(bytes, for: .claude).object else {
                throw ClaudeDesktopGatewayIssue.conflict
            }
            config.removeValue(forKey: "inferenceGatewayApiKey")
            return routeDigest(try RouteValue.object(config).encode(for: .claude))
        }

        static func matchesSealedProfile(_ profile: RouteFileVersion, fingerprint: String) throws -> Bool {
            guard profile.mode == 0o600, let bytes = profile.bytes,
                  let config = try RouteValue.parse(bytes, for: .claude).object,
                  config["inferenceGatewayApiKey"]?.string?.hasPrefix("__sealed__:v1:") == true else { return false }
            return try fingerprintWithoutKey(profile) == fingerprint
        }

        private static func read(_ profile: RouteFileRead) throws -> [String: RouteValue] {
            guard let bytes = profile.version.bytes, let config = try? RouteValue.parse(bytes, for: .claude).object,
                  config["inferenceProvider"] == .string("gateway"),
                  config["inferenceCredentialKind"] == .string("static"),
                  config["inferenceGatewayBaseUrl"] == .string(ClaudeDesktopGateway.baseURL),
                  config["inferenceGatewayAuthScheme"] == .string(ClaudeDesktopGateway.authScheme),
                  config["inferenceGatewayApiKey"]?.string?.isEmpty == false,
                  config["inferenceCustomHeaders"] == nil || config["inferenceCustomHeaders"] == .object([:]),
                  ["bootstrapUrl", "inferenceCredentialHelper", "inferenceGatewayOidc", "inferenceIdpOidc"].allSatisfy({ config[$0] == nil }) else {
                throw ClaudeDesktopGatewayIssue.conflict
            }
            return config
        }
    }
}

/// The previous provider's profile is used only as a selectable ID. Its bytes are never read.
private struct OpaqueClaudeProfile: Equatable {
    let stamp: String

    static func read(_ id: String, in library: RouteDirectory) throws -> Self? {
        let path = library.path + "/" + id + ".json"
        var probe = stat()
        if lstat(path, &probe) != 0, errno == ENOENT { return nil }
        guard probe.st_mode & S_IFMT == S_IFREG else { throw ClaudeDesktopGatewayIssue.unsafe }
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if descriptor < 0, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw ClaudeDesktopGatewayIssue.unsafe }
        defer { close(descriptor) }
        var info = stat()
        var named = stat()
        guard fstat(descriptor, &info) == 0, lstat(path, &named) == 0,
              info.st_dev == probe.st_dev, info.st_ino == probe.st_ino,
              info.st_dev == named.st_dev, info.st_ino == named.st_ino,
              info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & 0o7022 == 0, info.st_size > 0, info.st_size <= RouteDirectory.configLimit else {
            throw ClaudeDesktopGatewayIssue.unsafe
        }
        try requireNoACL(descriptor)
        return Self(stamp: "\(info.st_dev):\(info.st_ino):\(info.st_mode):\(info.st_size):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)")
    }

    private static func requireNoACL(_ fd: Int32) throws {
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
            guard errno == ENOENT || errno == ENOTSUP else { throw ClaudeDesktopGatewayIssue.unsafe }
            return
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        guard acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &entry) == 0 else { throw ClaudeDesktopGatewayIssue.unsafe }
    }
}
