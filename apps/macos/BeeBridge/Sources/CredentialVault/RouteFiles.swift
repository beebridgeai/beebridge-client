import CryptoKit
import Darwin
import Foundation

public struct RouteProblem: LocalizedError {
    public let message: String
    public var errorDescription: String? { message }
    public init(_ message: String) { self.message = message }

    public static let invalid = Self("配置文件格式无效或含有重复字段。请检查原文件。")
    public static let unsafe = Self("配置或备份路径的归属、权限或文件类型不安全。请检查路径。")
    public static let io = Self("无法读取或写入本机配置。请检查文件权限和磁盘空间。")
    public static let drift = Self("配置在操作期间发生变化。请刷新状态后重试。")
    public static let damaged = Self("本机配置事务或备份无法验证。请保留本机备份。")
    public static let noRestore = Self("未找到可恢复的蜂桥本机备份。")
    public static let changedRestore = Self("预览后配置或备份已变化。请重新预览并确认。")
    public static let interrupted = Self("上一次切换尚未完成，而且原文件已经变化。请保留备份并检查配置。")
}

public func routeDigest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

public struct RouteFileVersion: Codable, Equatable {
    public let bytes: Data?
    public let mode: UInt16?
    public let digest: String

    public init(_ bytes: Data? = nil, mode: UInt16? = nil) {
        self.bytes = bytes
        self.mode = mode
        digest = routeDigest(bytes ?? Data())
    }

    public var valid: Bool {
        (bytes == nil) == (mode == nil) && (mode ?? 0) <= 0o777 &&
            (bytes?.count ?? 0) <= RouteDirectory.configLimit && digest == routeDigest(bytes ?? Data())
    }
}

private struct RouteFileIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
    let user: uid_t
    let group: gid_t
    let mode: mode_t
    let size: off_t
    let modifiedSeconds: Int
    let modifiedNanos: Int
    let changedSeconds: Int
    let changedNanos: Int
    let links: nlink_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        user = info.st_uid
        group = info.st_gid
        mode = info.st_mode
        size = info.st_size
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
        links = info.st_nlink
    }
}

public struct RouteFileRead: Equatable {
    public let version: RouteFileVersion
    fileprivate let identity: RouteFileIdentity?
    public static let missing = Self(version: .init(), identity: nil)

    public var stamp: String {
        guard let identity else { return "missing" }
        return "\(version.digest):\(identity.device):\(identity.inode):\(identity.mode):\(identity.changedSeconds):\(identity.changedNanos)"
    }
}

/// Keep lookups and the eventual replacement relative to a directory descriptor. Walking
/// the path with O_NOFOLLOW rejects symlinks rather than following a later path change.
public final class RouteDirectory {
    public static let configLimit = 8 * 1024 * 1024
    public let path: String
    private let descriptor: Int32

    deinit { close(descriptor) }

    public static func cleanPath(_ input: String) throws -> String {
        guard input.hasPrefix("/"), !input.utf8.contains(0) else { throw RouteProblem.unsafe }
        var parts = [Substring]()
        for part in input.split(separator: "/") {
            switch part {
            case ".": continue
            case "..": throw RouteProblem.unsafe
            default: parts.append(part)
            }
        }
        // These are system aliases on macOS. Follow neither arbitrary parent symlinks nor user aliases.
        if let first = parts.first, first == "var" || first == "tmp" { parts.insert("private", at: 0) }
        return "/" + parts.joined(separator: "/")
    }

    /// Use the filesystem spelling of existing components, including on case-insensitive APFS.
    public static func scopedPath(_ path: String) throws -> String {
        let (canonical, descriptor) = try walk(path, create: false)
        if let descriptor { close(descriptor) }
        return canonical
    }

    public static func open(_ path: String, create: Bool = false, privateMode: Bool = false) throws -> RouteDirectory? {
        var (canonical, fd) = try walk(path, create: create)
        guard let descriptor = fd else { return nil }
        defer { if let fd { close(fd) } }
        if privateMode {
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(),
                  info.st_mode & 0o7777 == 0o700 else { throw RouteProblem.unsafe }
            try requireNoACL(descriptor)
        }
        fd = nil
        return RouteDirectory(path: canonical, descriptor: descriptor)
    }

    private init(path: String, descriptor: Int32) {
        self.path = path
        self.descriptor = descriptor
    }

    private static func walk(_ input: String, create: Bool) throws -> (path: String, fd: Int32?) {
        let path = try cleanPath(input)
        let parts = path.split(separator: "/")
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var dir = Darwin.open("/", flags)
        guard dir >= 0 else { throw RouteProblem.io }
        defer { if dir >= 0 { close(dir) } }
        for (index, part) in parts.enumerated() {
            let component = String(part)
            var child = openat(dir, component, flags)
            if child < 0, errno == ENOENT {
                if !create {
                    let existing = try descriptorPath(dir)
                    return ((existing == "/" ? "" : existing) + "/" + parts[index...].joined(separator: "/"), nil)
                }
                if mkdirat(dir, component, 0o700) != 0, errno != EEXIST { throw RouteProblem.io }
                child = openat(dir, component, flags)
            }
            guard child >= 0 else { throw RouteProblem.unsafe }
            var info = stat()
            guard fstat(child, &info) == 0,
                  info.st_uid == 0 || info.st_uid == geteuid(),
                  info.st_mode & 0o022 == 0 || info.st_mode & UInt16(S_ISVTX) != 0 else {
                close(child)
                throw RouteProblem.unsafe
            }
            close(dir)
            dir = child
        }
        let canonical = try descriptorPath(dir)
        let descriptor = dir
        dir = -1
        return (canonical, descriptor)
    }

    private static func descriptorPath(_ descriptor: Int32) throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let status = buffer.withUnsafeMutableBufferPointer { fcntl(descriptor, F_GETPATH, $0.baseAddress!) }
        guard status == 0, let path = String(validatingUTF8: buffer) else { throw RouteProblem.io }
        return path
    }

    public func read(_ name: String, limit: Int = configLimit, privateMode: UInt16? = nil) throws -> RouteFileRead {
        let fd = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return .missing }
        guard fd >= 0 else { throw RouteProblem.unsafe }
        defer { close(fd) }
        let initial = try fileIdentity(fd)
        guard initial.size >= 0, initial.size <= limit else { throw RouteProblem.invalid }
        let mode = initial.mode & 0o777
        if let privateMode, privateMode != mode { throw RouteProblem.unsafe }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw RouteProblem.io }
            if count == 0 { break }
            guard data.count + count <= limit else { throw RouteProblem.invalid }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard data.count == initial.size, try fileIdentity(fd) == initial,
              try namedIdentity(name) == initial else { throw RouteProblem.drift }
        return RouteFileRead(version: .init(data, mode: mode), identity: initial)
    }

    public func withLock<T>(_ name: String, _ operation: () throws -> T) throws -> T {
        let lock = try lockFile(name)
        defer { try? lock.close() }
        return try operation()
    }

    public func lockFile(_ name: String) throws -> FileHandle {
        let fd = openat(descriptor, name, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw RouteProblem.unsafe }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let info = try fileIdentity(fd)
        guard info.mode & 0o777 == 0o600 else { throw RouteProblem.unsafe }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw RouteProblem("另一项本机配置操作正在进行。请稍后重试。")
        }
        guard try namedIdentity(name) == fileIdentity(fd) else { throw RouteProblem.drift }
        return handle
    }

    public func names() throws -> [String] {
        try verifyDirectory()
        let names = try FileManager.default.contentsOfDirectory(atPath: path)
        try verifyDirectory()
        return names
    }

    /// Publish the staged file only after verifying the currently named file matches the read snapshot.
    public func replace(
        _ name: String, with version: RouteFileVersion, expected: RouteFileRead,
        limit: Int = configLimit, stage: String = ".beebridge-" + UUID().uuidString,
        beforePublish: (() throws -> Void)? = nil, didPublish: (() -> Void)? = nil
    ) throws {
        if let data = version.bytes, let mode = version.mode {
            let fd = openat(descriptor, stage, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw RouteProblem.io }
            defer {
                close(fd)
                _ = unlinkat(descriptor, stage, 0)
            }
            try Self.requireNoACL(fd)
            try data.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                var offset = 0
                while offset < buffer.count {
                    let count = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { throw RouteProblem.io }
                    offset += count
                }
            }
            if let group = expected.identity?.group {
                var staged = stat()
                guard fstat(fd, &staged) == 0 else { throw RouteProblem.io }
                if staged.st_gid != group, fchown(fd, uid_t.max, group) != 0 { throw RouteProblem.unsafe }
            }
            guard fchmod(fd, mode_t(mode)) == 0, fsync(fd) == 0 else { throw RouteProblem.io }
            try beforePublish?()
            try compare(name, expected: expected, limit: limit)
            guard try namedIdentity(stage) == fileIdentity(fd) else { throw RouteProblem.drift }
            let status = expected.identity == nil
                ? renameatx_np(descriptor, stage, descriptor, name, UInt32(RENAME_EXCL))
                : renameat(descriptor, stage, descriptor, name)
            guard status == 0 else { throw errno == EEXIST ? RouteProblem.drift : RouteProblem.io }
        } else {
            try beforePublish?()
            try compare(name, expected: expected, limit: limit)
            if expected.identity != nil, unlinkat(descriptor, name, 0) != 0 { throw RouteProblem.io }
        }
        didPublish?()
        guard fsync(descriptor) == 0 else { throw RouteProblem.io }
        try verifyDirectory()
        guard try read(name, limit: limit).version == version else { throw RouteProblem.drift }
    }

    public func removeStage(_ name: String) throws {
        guard try namedIdentity(name) != nil else { return }
        guard unlinkat(descriptor, name, 0) == 0, fsync(descriptor) == 0 else { throw RouteProblem.io }
    }

    public func compare(_ name: String, expected: RouteFileRead, limit: Int = configLimit) throws {
        guard try read(name, limit: limit) == expected else { throw RouteProblem.drift }
        try verifyDirectory()
        guard try namedIdentity(name) == expected.identity else { throw RouteProblem.drift }
    }

    private func verifyDirectory() throws {
        guard let reopened = try Self.open(path) else { throw RouteProblem.drift }
        var current = stat()
        var named = stat()
        guard fstat(descriptor, &current) == 0, fstat(reopened.descriptor, &named) == 0,
              current.st_dev == named.st_dev, current.st_ino == named.st_ino else { throw RouteProblem.drift }
    }

    private func namedIdentity(_ name: String) throws -> RouteFileIdentity? {
        var info = stat()
        if fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw RouteProblem.io
        }
        try checkFile(info)
        return RouteFileIdentity(info)
    }

    private func fileIdentity(_ fd: Int32) throws -> RouteFileIdentity {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw RouteProblem.io }
        try checkFile(info)
        try Self.requireNoACL(fd)
        return RouteFileIdentity(info)
    }

    private func checkFile(_ info: stat) throws {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & 0o7022 == 0 else { throw RouteProblem.unsafe }
    }

    private static func requireNoACL(_ fd: Int32) throws {
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
            guard errno == ENOENT || errno == ENOTSUP else { throw RouteProblem.unsafe }
            return
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        guard acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &entry) == -1, errno == EINVAL else { throw RouteProblem.unsafe }
    }
}
