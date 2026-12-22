import Foundation
#if SWIFT_PACKAGE
import CredentialVault
#endif

@MainActor
final class DesktopAccountService {
    private struct RequestContext {
        let session: AccountConnection
        let credentialID: UUID
        let generation: UUID
    }

    private let authorize: @MainActor () async throws -> AccountOAuthToken
    private let api: AccountAPI
    private let credentials: AccountCredentials
    private let snapshotFile: AccountSnapshotFile
    private var active: AccountSnapshot?
    private var invalidCredentialID: UUID?
    private var generation = UUID()
    private var refreshID = UUID()
    private var login: (id: UUID, task: Task<AccountConnection, Error>)?

    convenience init() {
        let http = AccountHTTP()
        let oauth = AccountOAuth(http: http)
        self.init(authorize: oauth.authorize, api: AccountAPI(http: http), credentials: AccountCredentials(vault: FileCredentialVault()),
                  snapshotFile: AccountSnapshotFile(url: AccountSnapshotFile.defaultURL))
    }

    init(authorize: @escaping @MainActor () async throws -> AccountOAuthToken, api: AccountAPI,
         credentials: AccountCredentials, snapshotFile: AccountSnapshotFile) {
        self.authorize = authorize
        self.api = api
        self.credentials = credentials
        self.snapshotFile = snapshotFile
    }

    var cachedSnapshot: AccountSnapshot? { active }

    var snapshotUpdatedAt: Date? {
        try? snapshotFile.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    /// Restores cached metadata and the PAT offline. Authenticated requests reject an expired session.
    func restore() throws -> AccountConnection? {
        cancel()
        active = try snapshotFile.load()
        guard let active else { return nil }
        guard let pat = try credentials.readPAT(accountID: active.id, credentialID: active.credentialID) else {
            throw DesktopAccountError.invalidPAT
        }
        return active.connection(pat: pat)
    }

    func connect() async throws -> AccountConnection {
        try Task.checkCancellation()
        guard login == nil else { throw DesktopAccountError.alreadyConnecting }
        let previous = active
        let attempt = UUID()
        generation = attempt
        let task = Task {
            let token = try await authorize()
            try checkGeneration(attempt)
            let profile = try await api.profile(pat: token.pat)
            try checkGeneration(attempt)
            let rate: Decimal?
            do {
                rate = try await api.quotaPerUSD()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                rate = previous?.id == profile.id ? previous?.quotaPerUSD : nil
            }
            return AccountConnection(id: profile.id, name: profile.name(excluding: token.pat), quota: profile.quota,
                                     quotaPerUSD: rate, pat: token.pat, expiresAt: token.expiresAt)
        }
        login = (attempt, task)
        defer { if login?.id == attempt { login = nil } }
        let session = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        try checkGeneration(attempt)
        guard session.expiresAt > Date() else { throw DesktopAccountError.invalidPAT }
        let next = makeSnapshot(session, credentialID: UUID())
        // The new credential is staged separately so a failed file write leaves the prior connection usable.
        try credentials.savePAT(AccountStoredPAT(token: session.pat, expiresAt: session.expiresAt),
                             accountID: next.id, credentialID: next.credentialID)
        do {
            try snapshotFile.save(next)
        } catch {
            try? credentials.removePAT(accountID: next.id, credentialID: next.credentialID)
            throw error
        }
        active = next
        invalidCredentialID = nil
        if let previous { try? credentials.removePAT(accountID: previous.id, credentialID: previous.credentialID) }
        return session
    }

    func refresh(_ session: AccountConnection) async throws -> AccountConnection {
        let context = try begin(session)
        let attempt = UUID()
        refreshID = attempt
        let profile = try await authenticated(context) { try await api.profile(pat: session.pat) }
        guard profile.id == session.id else { throw DesktopAccountError.invalidResponse }
        let rate = try await authenticated(context) { try await api.quotaPerUSD() }
        try check(context)
        guard refreshID == attempt else { throw CancellationError() }
        let updated = AccountConnection(id: session.id, name: profile.name(excluding: session.pat), quota: profile.quota,
                                        quotaPerUSD: rate, pat: session.pat, expiresAt: session.expiresAt)
        let snapshot = makeSnapshot(updated, credentialID: context.credentialID)
        try snapshotFile.save(snapshot)
        active = snapshot
        return updated
    }

    func keys(_ session: AccountConnection) async throws -> [DesktopKey] {
        let context = try begin(session)
        let pageSize = 100
        let now = Date()
        var keys = [DesktopKey]()
        var seen = Set<Int64>()
        var page = 1
        var end = Int.max
        repeat {
            let result = try await authenticated(context) { try await api.keyPage(pat: session.pat, page: page, pageSize: pageSize) }
            end = min(end, (max(1, result.total) - 1) / pageSize + 1)
            guard !result.items.isEmpty || page >= end else { throw DesktopAccountError.invalidResponse }
            for item in result.items where seen.insert(item.id).inserted {
                keys.append(item.display(at: now, pat: session.pat))
            }
            page += 1
        } while page <= end
        try check(context)
        return keys
    }

    func models(_ session: AccountConnection, keyID: Int64, tool: ClientTool) async throws -> [String] {
        try await models(session, keyID: keyID, cacheKeyForEmptyCatalog: false) { try await api.models(key: $0, tool: tool) }
    }

    func codexDesktopModels(_ session: AccountConnection, keyID: Int64) async throws -> [String] {
        try await models(session, keyID: keyID, cacheKeyForEmptyCatalog: true, load: api.codexDesktopModels)
    }

    func workBuddyModels(_ session: AccountConnection, keyID: Int64) async throws -> [String] {
        try await models(session, keyID: keyID, cacheKeyForEmptyCatalog: false, load: api.workBuddyModels)
    }

    func claudeDesktopModels(_ session: AccountConnection, keyID: Int64) async throws -> [String] {
        try await models(session, keyID: keyID, cacheKeyForEmptyCatalog: true, load: api.claudeDesktopModels)
    }

    private func models(_ session: AccountConnection, keyID: Int64, cacheKeyForEmptyCatalog: Bool,
                        load: (String) async throws -> [String]) async throws -> [String] {
        let context = try begin(session)
        let key = try await authenticated(context) { try await api.revealKey(pat: session.pat, keyID: keyID) }
        let models = try await authenticated(context) { try await load(key) }
        try check(context)
        if cacheKeyForEmptyCatalog || !models.isEmpty {
            try credentials.saveModelKey(key, accountID: session.id, keyID: keyID)
        }
        return models
    }

    func modelKey(_ session: AccountConnection, keyID: Int64) async throws -> String {
        let context = try begin(session)
        let key = try await authenticated(context) { try await api.revealKey(pat: session.pat, keyID: keyID) }
        try check(context)
        try credentials.saveModelKey(key, accountID: session.id, keyID: keyID)
        return key
    }

    /// Reads the cached Key for the specified account and binding without contacting BeeBridge.
    func cachedModelKey(accountID: Int64, keyID: Int64) throws -> String? {
        guard accountID > 0, keyID > 0 else { throw DesktopAccountError.invalidKeySelection }
        return try credentials.readModelKey(accountID: accountID, keyID: keyID)
    }

    func disconnect() throws {
        cancel()
        guard let current = try active ?? snapshotFile.load() else { return }
        try credentials.disconnect(accountID: current.id, credentialID: current.credentialID)
        invalidCredentialID = current.credentialID
        try snapshotFile.remove()
        active = nil
    }

    func cancel() {
        generation = UUID()
        login?.task.cancel()
        login = nil
    }

    private func begin(_ session: AccountConnection) throws -> RequestContext {
        try Task.checkCancellation()
        guard login == nil, let active, active.id == session.id else { throw CancellationError() }
        let context = RequestContext(session: session, credentialID: active.credentialID, generation: generation)
        guard let current = try credentials.readPAT(accountID: session.id, credentialID: active.credentialID) else {
            throw DesktopAccountError.invalidPAT
        }
        guard current.token == session.pat, current.expiresAt == session.expiresAt else { throw CancellationError() }
        try check(context)
        return context
    }

    private func checkGeneration(_ expected: UUID) throws {
        try Task.checkCancellation()
        guard generation == expected else { throw CancellationError() }
    }

    private func check(_ context: RequestContext) throws {
        try checkGeneration(context.generation)
        guard active?.credentialID == context.credentialID else { throw CancellationError() }
        guard invalidCredentialID != context.credentialID, context.session.expiresAt > Date() else {
            throw DesktopAccountError.invalidPAT
        }
    }

    private func authenticated<Result>(_ context: RequestContext, _ action: () async throws -> Result) async throws -> Result {
        try check(context)
        do {
            return try await action()
        } catch {
            try check(context)
            if (error as? DesktopAccountError)?.requiresReconnect == true { invalidCredentialID = context.credentialID }
            throw error
        }
    }

    private func makeSnapshot(_ session: AccountConnection, credentialID: UUID) -> AccountSnapshot {
        AccountSnapshot(id: session.id, name: session.name, quota: session.quota, quotaPerUSD: session.quotaPerUSD,
                        credentialID: credentialID)
    }
}
