import Foundation

public struct FileCredentialVault: Sendable {
    public enum Item: String, Sendable {
        case binding = "com.beeaicloud.BeeBridge.route-binding.v1"
        case journalKey = "com.beeaicloud.BeeBridge.route-journal.v1"
        case codexKey = "com.beeaicloud.BeeBridge.codex-key.v1"
    }

    public struct PAT: Codable, Sendable, Equatable {
        public let token: String
        public let expiresAt: Date

        public init(token: String, expiresAt: Date) {
            self.token = token
            self.expiresAt = expiresAt
        }
    }

    public struct Contents: Codable, Sendable, Equatable {
        fileprivate var version = 1
        public var pats = [String: [String: PAT]]()
        public var modelKeys = [String: [String: String]]()
        private var bindings = [String: Data]()
        private var journalKeys = [String: Data]()
        private var codexKeys = [String: Data]()

        public init() {}

        public subscript(item: Item, account: String) -> Data? {
            get {
                switch item {
                case .binding: bindings[account]
                case .journalKey: journalKeys[account]
                case .codexKey: codexKeys[account]
                }
            }
            set {
                switch item {
                case .binding: bindings[account] = newValue
                case .journalKey: journalKeys[account] = newValue
                case .codexKey: codexKeys[account] = newValue
                }
            }
        }
    }

    public enum VaultError: LocalizedError {
        case unavailable, duplicate, invalidHelper

        public var errorDescription: String? {
            switch self {
            case .unavailable: "无法安全读取或保存本机凭据文件。请检查 ~/.beebridge/credentials.json。"
            case .duplicate: "本机凭据文件已有不同的凭据，已保留原文件。"
            case .invalidHelper: "无法验证蜂桥凭据助手的签名或读取结果。请检查原助手和完整蜂桥应用。"
            }
        }
    }

    private static let name = "credentials.json"
    public let directoryPath: String

    public init(home: String = NSHomeDirectory()) {
        directoryPath = (home as NSString).appendingPathComponent(".beebridge")
    }

    public static func validKey(_ key: String) -> Bool {
        (8...4096).contains(key.utf8.count) && key.utf8.allSatisfy { (33...126).contains($0) }
    }

    public func load() throws -> Contents {
        do {
            guard let directory = try RouteDirectory.open(directoryPath, privateMode: true) else { return Contents() }
            return try decode(directory.read(Self.name, privateMode: 0o600))
        } catch { throw VaultError.unavailable }
    }

    @discardableResult
    public func update(_ transform: (inout Contents) throws -> Void) throws -> Contents {
        do {
            guard let directory = try RouteDirectory.open(directoryPath, create: true, privateMode: true) else {
                throw VaultError.unavailable
            }
            return try directory.withLock("credentials.lock") {
                let previous = try directory.read(Self.name, privateMode: 0o600)
                let current = try decode(previous)
                let stage = ".credentials-stage"
                if try directory.read(stage, privateMode: 0o600).version.bytes != nil {
                    try directory.removeStage(stage)
                }
                var next = current
                try transform(&next)
                if next == current { return next }
                let version = RouteFileVersion(try JSONEncoder().encode(next), mode: 0o600)
                try directory.replace(Self.name, with: version, expected: previous, stage: stage, beforePublish: {
                    guard try decode(directory.read(stage, privateMode: 0o600)) == next else {
                        throw VaultError.unavailable
                    }
                })
                let verified = try decode(directory.read(Self.name, privateMode: 0o600))
                guard verified == next else { throw VaultError.unavailable }
                return verified
            }
        } catch let error as VaultError { throw error }
        catch { throw VaultError.unavailable }
    }

    private func decode(_ file: RouteFileRead) throws -> Contents {
        guard let bytes = file.version.bytes else { return Contents() }
        guard let contents = try? JSONDecoder().decode(Contents.self, from: bytes), contents.version == 1 else {
            throw VaultError.unavailable
        }
        return contents
    }
}
