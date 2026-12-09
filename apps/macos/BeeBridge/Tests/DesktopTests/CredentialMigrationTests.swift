import Foundation
import Security
import XCTest
@testable import BeeBridgeDesktop
#if SWIFT_PACKAGE
import CredentialVault
#endif

final class CredentialMigrationTests: XCTestCase {
    @MainActor
    func testStartupDefersWithoutReadingAndMissingPATLeavesReconnectableSummary() async throws {
        let fixture = try AccountFixture()
        let legacy = SyntheticLegacyCredentials()
        let migration = CredentialMigration(home: fixture.directory.path, storage: fixture.directory.appendingPathComponent("BeeBridge").path,
                                            environment: [:], legacy: legacy.store)
        let summary = AccountSnapshot(id: 41, name: "Synthetic", quota: 150, quotaPerUSD: 10, credentialID: UUID())
        let records = URL(fileURLWithPath: migration.storage).appendingPathComponent("Desktop/state.json")
        let snapshots = AccountSnapshotFile(url: records.deletingLastPathComponent().appendingPathComponent("account.json"))
        try snapshots.save(summary)
        let config = fixture.directory.appendingPathComponent(".codex/config.toml")
        try write(Data("unrelated = [".utf8), to: config)
        let modelID = LegacyCredentialStore.ID.modelKey(accountID: 41, keyID: 11)
        legacy.put(Data("sk-SyntheticModel11".utf8), at: modelID)
        let routes = try ToolRouteFixture()
        let installs = try InstallerFixture()
        defer { installs.remove() }
        let stats = DesktopUsageService(cacheDirectory: nil, now: { Date() }) { _, _ in throw URLError(.notConnectedToInternet) }
        let store = DesktopStore(accounts: fixture.makeService(snapshotFile: snapshots), routes: routes.service(),
                                 installer: DesktopInstaller(dependencies: installs.dependencies), stats: stats,
                                 recordsURL: records, credentialMigration: migration)
        store.start()
        XCTAssertEqual(store.sheet, .credentialMigration)
        store.dismissSheet()
        store.activated()
        store.detect()
        store.refresh()
        XCTAssertNil(store.sheet)
        XCTAssertTrue(store.credentialsPending)
        XCTAssertNil(store.account)
        XCTAssertTrue(legacy.operations.isEmpty)
        XCTAssertTrue(fixture.requests.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.credentials.vault.directoryPath))

        store.showCredentialMigration()
        store.migrateCredentials()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.migratingCredentials, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(store.credentialsPending, store.migrationMessage ?? "")
        XCTAssertTrue(store.needsReconnect)
        XCTAssertEqual(store.account?.name, "Synthetic")
        XCTAssertEqual(store.account?.balance, 15)
        XCTAssertEqual(try snapshots.load()?.credentialID, summary.credentialID)
        XCTAssertEqual(try fixture.credentials.readModelKey(accountID: 41, keyID: 11), "sk-SyntheticModel11")
        XCTAssertTrue(fixture.requests.isEmpty)
        XCTAssertEqual(legacy.deleted, [modelID])
    }

    func testInterruptedMigrationKeepsLegacyAndUpdatesActualHelperForSeveralScopesAndOldUUID() async throws {
        let fixture = try ToolRouteFixture()
        let legacy = SyntheticLegacyCredentials()
        let source = try builtHelper()
        let helperBytes = try Data(contentsOf: source)
        let oldBytes = Data("#!/bin/sh\nexit 7\n".utf8)
        let verify = HelperVerification(packaged: helperBytes, old: oldBytes, reject: true)
        let helper = CredentialHelper(source: source, verify: { try verify.check($0) })
        let migration = CredentialMigration(home: fixture.home.path, storage: fixture.storage.path, environment: [:],
                                            legacy: legacy.store, helper: helper)
        let vault = FileCredentialVault(home: fixture.home.path)
        let keys = ["sk-SyntheticCodex1", "sk-SyntheticCodex2", "sk-SyntheticCodex3"].map { Data($0.utf8) }
        let original = Data("model = \"original\"\n".utf8)
        let referenced = fixture.home.appendingPathComponent("Historical location/" + CredentialHelper.name)
        let standard = CredentialHelper.location(in: fixture.storage.path)
        let secondConfig = fixture.home.appendingPathComponent("Alternate Codex/config.toml")
        let codex = DesktopRouteService(home: fixture.home.path, storage: fixture.storage.path, secrets: legacy.routeSecrets,
                                        helper: { referenced })
        let alternate = DesktopRouteService(home: fixture.home.path, storage: fixture.storage.path, secrets: legacy.routeSecrets,
                                            helper: { standard })
        try write(oldBytes, to: referenced, mode: 0o700)
        try write(oldBytes, to: standard, mode: 0o700)
        try write(original, to: fixture.config(.codex))
        try write(original, to: secondConfig)
        try await alternate.setContext(.codex, configDirectory: secondConfig.deletingLastPathComponent(), projectDirectory: nil, profile: nil)
        _ = try await codex.apply(.codex, model: "selected", key: String(decoding: keys[0], as: UTF8.self), accountID: 41)
        _ = try await alternate.apply(.codex, model: "unselected", key: String(decoding: keys[1], as: UTF8.self), accountID: 42)
        let configs = try [fixture.config(.codex), secondConfig].map { try Data(contentsOf: $0) }
        let ids = try configs.map { try bindingID(in: $0) } + [UUID()]
        let historicalID = LegacyCredentialStore.ID.route(.codexKey, ids[2].uuidString.lowercased())
        legacy.put(keys[2], at: historicalID)
        let invalidID = LegacyCredentialStore.ID.route(.codexKey, UUID().uuidString.lowercased())
        legacy.put(Data([0]), at: invalidID)
        let unrelated = LegacyCredentialStore.ID(service: "synthetic.other-app", account: "must-not-be-read")
        legacy.put(Data("not-a-beebridge-credential".utf8), at: unrelated)
        let scopes = [fixture.config(.codex), secondConfig].map { RouteJournal.scope(path: $0.path, tool: .codex) }
        let backups = try scopes.map { scope in
            let url = fixture.storage.appendingPathComponent("Routes/\(scope)/state-v1")
            return (url, try Data(contentsOf: url))
        }

        XCTAssertEqual(try migration.prepare(), .confirmationRequired)
        XCTAssertTrue(legacy.operations.isEmpty)
        let (damagedBackup, savedHead) = backups[1]
        try Data("damaged".utf8).write(to: damagedBackup)
        await expectFailure { try await migration.migrateConfirmed() }
        XCTAssertTrue(legacy.deleted.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: vault.directoryPath))
        try savedHead.write(to: damagedBackup)

        await expectFailure { try await migration.migrateConfirmed() }
        XCTAssertEqual(try migration.prepare(), .confirmationRequired)
        XCTAssertTrue(legacy.deleted.isEmpty)
        XCTAssertEqual(try Data(contentsOf: referenced), oldBytes)
        XCTAssertEqual(try vault.load()[.codexKey, ids[0].uuidString.lowercased()], keys[0])

        verify.allow()
        let result = try await migration.migrateConfirmed()
        XCTAssertEqual(result, .ready)
        XCTAssertEqual(try Data(contentsOf: fixture.config(.codex)), configs[0])
        XCTAssertEqual(try Data(contentsOf: secondConfig), configs[1])
        XCTAssertEqual(try Data(contentsOf: referenced), helperBytes)
        XCTAssertEqual(try Data(contentsOf: standard), helperBytes)
        XCTAssertTrue(legacy.deleted.contains(historicalID))
        XCTAssertTrue(legacy.contains(invalidID))
        XCTAssertTrue(legacy.contains(unrelated))
        let targets = [referenced, standard, standard]
        for index in ids.indices {
            let matches = try await helper.matches(id: ids[index], key: keys[index], at: targets[index], home: fixture.home.path)
            XCTAssertTrue(matches)
        }
        let restarted = DesktopRouteService(home: fixture.home.path, storage: fixture.storage.path, secrets: .file(vault), helper: { referenced })
        let restored = try await restarted.restore(.codex)
        XCTAssertEqual(restored.source, .official)
        XCTAssertEqual(try Data(contentsOf: fixture.config(.codex)), original)
        let readCount = legacy.operations.count
        try FileManager.default.removeItem(atPath: vault.directoryPath + "/credentials.json")
        XCTAssertEqual(try migration.prepare(), .ready)
        let afterDeletion = try await migration.migrateConfirmed()
        XCTAssertEqual(afterDeletion, .ready)
        XCTAssertEqual(legacy.operations.count, readCount)
    }

    func testMissingExternalHelperIsNeverCreated() async throws {
        let fixture = try ToolRouteFixture()
        let legacy = SyntheticLegacyCredentials()
        let missing = fixture.home.appendingPathComponent("missing/" + CredentialHelper.name)
        let source = try builtHelper()
        let path = CredentialHelper.location(in: fixture.storage.path)
        let migration = CredentialMigration(home: fixture.home.path, storage: fixture.storage.path, environment: [:],
                                            legacy: legacy.store, helper: .init(source: source, verify: { _ in Data() }))
        let routes = DesktopRouteService(home: fixture.home.path, storage: fixture.storage.path, secrets: legacy.routeSecrets, helper: { missing })
        _ = try await routes.apply(.codex, model: "selected", key: "sk-SyntheticMissingHelper")
        await expectFailure { try await migration.migrateConfirmed() }
        XCTAssertEqual(try migration.prepare(), .confirmationRequired)
        XCTAssertTrue(legacy.deleted.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.deletingLastPathComponent().path))
        // The default copy may already have been staged and verified before reaching the external path.
        if FileManager.default.fileExists(atPath: path.path) { XCTAssertEqual(try Data(contentsOf: path), try Data(contentsOf: source)) }
    }

    func testFileVaultPreservesDamagedFileSymlinkAndRestrictivePermissions() throws {
        let fixture = try ToolRouteFixture()
        let vault = FileCredentialVault(home: fixture.home.path)
        let url = URL(fileURLWithPath: vault.directoryPath).appendingPathComponent("credentials.json")
        let key = Data("sk-SyntheticFixture".utf8)
        let id = UUID().uuidString.lowercased()
        try vault.update { $0[.codexKey, id] = key }
        XCTAssertEqual(try mode(of: url.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(try mode(of: url), 0o600)
        let bad = Data("{\"version\":1".utf8)
        try bad.write(to: url)
        XCTAssertThrowsError(try vault.update { $0[.codexKey, id] = nil })
        XCTAssertEqual(try Data(contentsOf: url), bad)
        let target = fixture.home.appendingPathComponent("unrelated")
        try FileManager.default.moveItem(at: url, to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        XCTAssertThrowsError(try vault.load())
        XCTAssertThrowsError(try vault.update { $0[.codexKey, id] = key })
        XCTAssertEqual(try Data(contentsOf: target), bad)
    }

    private func expectFailure(_ migrate: () async throws -> CredentialMigration.State, line: UInt = #line) async {
        do { _ = try await migrate(); XCTFail("Expected migration to stop", line: line) }
        catch {}
    }

    private func builtHelper() throws -> URL {
        #if SWIFT_PACKAGE
        let directory = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let url = directory.appendingPathComponent(CredentialHelper.name)
        #else
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/" + CredentialHelper.name)
        #endif
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: url.path))
        return url
    }

    private func bindingID(in file: Data) throws -> UUID {
        let value = try RouteValue.parse(file, for: .codex).value(at: RoutePolicy.codexProvider + ["auth", "args"])
        guard case .array(let args) = value else { throw RouteProblem.invalid }
        return try XCTUnwrap(args.last?.string.flatMap(UUID.init(uuidString:)))
    }

    private func write(_ bytes: Data, to url: URL, mode: Int = 0o600) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: bytes, attributes: [.posixPermissions: mode]))
    }

    private func mode(of url: URL) throws -> Int? {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
    }
}

private final class SyntheticLegacyCredentials: @unchecked Sendable {
    typealias ID = LegacyCredentialStore.ID
    private let lock = NSLock()
    private var items: [ID: LegacyCredentialStore.Entry] = [:]
    private var calls: [String] = []
    private var removals: Set<ID> = []
    var operations: [String] { lock.withLock { calls } }
    var deleted: Set<ID> { lock.withLock { removals } }

    func put(_ data: Data, at id: ID) {
        lock.withLock { items[id] = .init(data: data, reference: Data(UUID().uuidString.utf8)) }
    }

    func contains(_ id: ID) -> Bool { lock.withLock { items[id] != nil } }

    var routeSecrets: RouteSecrets {
        .init(read: { [self] item, account in lock.withLock { items[.route(item, account)]?.data } },
              add: { [self] data, item, account in put(data, at: .route(item, account)) }, remove: { [self] item, account in
                  _ = lock.withLock { items.removeValue(forKey: .route(item, account)) }
              })
    }

    var store: LegacyCredentialStore {
        LegacyCredentialStore(operations: .init(copy: { [self] query, result in
            lock.withLock {
                let attributes = query as NSDictionary
                guard let service = attributes[kSecAttrService] as? String, service.hasPrefix("com.beeaicloud.BeeBridge.") else {
                    XCTFail("Unscoped keychain lookup"); return errSecParam
                }
                calls.append(service)
                if attributes[kSecReturnAttributes] as? Bool == true {
                    XCTAssertNil(attributes[kSecReturnData])
                    XCTAssertNil(attributes[kSecAttrAccount])
                    let rows = items.keys.filter { $0.service == service }.map { [kSecAttrAccount as String: $0.account] }
                    if rows.isEmpty { return errSecItemNotFound }
                    result?.pointee = rows as CFArray
                } else {
                    guard let account = attributes[kSecAttrAccount] as? String, attributes[kSecReturnData] as? Bool == true else {
                        XCTFail("Password query lacks exact account"); return errSecParam
                    }
                    guard let entry = items[ID(service: service, account: account)] else { return errSecItemNotFound }
                    result?.pointee = [kSecValueData as String: entry.data, kSecValuePersistentRef as String: entry.reference] as CFDictionary
                }
                return errSecSuccess
            }
        }, delete: { [self] query in
            lock.withLock {
                let attributes = query as NSDictionary
                guard let service = attributes[kSecAttrService] as? String,
                      let account = attributes[kSecAttrAccount] as? String,
                      let refs = attributes[kSecMatchItemList] as? [Data], let ref = refs.first, refs.count == 1 else {
                    XCTFail("Cleanup lacks exact item identity"); return errSecParam
                }
                let id = ID(service: service, account: account)
                guard items[id]?.reference == ref else { return errSecItemNotFound }
                items[id] = nil
                removals.insert(id)
                return errSecSuccess
            }
        }))
    }
}

private final class HelperVerification: @unchecked Sendable {
    private let lock = NSLock()
    private let packaged: Data
    private let old: Data
    private var rejected: Bool

    init(packaged: Data, old: Data, reject: Bool) { self.packaged = packaged; self.old = old; rejected = reject }
    func allow() { lock.withLock { rejected = false } }
    func check(_ url: URL) throws -> Data {
        let contents = try Data(contentsOf: url)
        guard lock.withLock({ !rejected }), contents == packaged || contents == old else {
            throw FileCredentialVault.VaultError.invalidHelper
        }
        return Data("synthetic-requirement".utf8)
    }
}
