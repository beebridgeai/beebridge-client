import Darwin
import Foundation

struct AccountSnapshot: Codable {
    let id: Int64
    let name: String
    let quota: Int64
    let quotaPerUSD: Decimal?
    let credentialID: UUID

    func connection(pat: AccountStoredPAT) -> AccountConnection {
        AccountConnection(id: id, name: name, quota: quota, quotaPerUSD: quotaPerUSD, pat: pat.token, expiresAt: pat.expiresAt)
    }
}

struct AccountSnapshotFile {
    let url: URL

    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BeeBridge/Desktop/account.json")
    }

    func load() throws -> AccountSnapshot? {
        do {
            let result = try JSONDecoder().decode(AccountSnapshot.self, from: Data(contentsOf: url))
            guard result.id > 0 else { throw DesktopAccountError.localStorage }
            return result
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        } catch {
            throw DesktopAccountError.localStorage
        }
    }

    func save(_ snapshot: AccountSnapshot) throws {
        let directory = url.deletingLastPathComponent()
        let staged = directory.appendingPathComponent(".account-\(UUID().uuidString)")
        let files = FileManager.default
        defer { try? files.removeItem(at: staged) }
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(snapshot)
            guard files.createFile(atPath: staged.path, contents: data, attributes: [.posixPermissions: 0o600]),
                  Darwin.rename(staged.path, url.path) == 0 else { throw DesktopAccountError.localStorage }
        } catch {
            throw DesktopAccountError.localStorage
        }
    }

    func remove() throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return
        } catch {
            throw DesktopAccountError.localStorage
        }
    }
}
