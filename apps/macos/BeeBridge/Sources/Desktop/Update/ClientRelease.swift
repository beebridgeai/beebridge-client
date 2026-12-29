import Foundation

struct ClientVersion: Comparable, Sendable {
    let version: String
    let build: Int
    private let numbers: [Int]

    init?(_ version: String, build: String) {
        let parts = version.components(separatedBy: ".") + [build]
        let values = parts.compactMap(Int.init)
        guard parts.count == 4, values.count == 4,
              values.allSatisfy({ $0 >= 0 }), values.map(String.init) == parts,
              values[3] > 0 else { return nil }
        self.version = version
        self.build = values[3]
        numbers = values
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.numbers.lexicographicallyPrecedes(rhs.numbers) }
    var display: String { "\(version) (\(build))" }
    var tag: String { "macos-v\(version)-build\(build)" }

    static func read(_ bundle: Bundle) -> Self? {
        guard let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String,
              let build = bundle.infoDictionary?["CFBundleVersion"] as? String else { return nil }
        return Self(version, build: build)
    }
}

struct ClientRelease: Sendable, Equatable {
    static let repository = "https://github.com/beebridgeai/beebridge-client/releases"
    static let endpoint = URL(string: "https://api.github.com/repos/beebridgeai/beebridge-client/releases?per_page=100")!
    let version: ClientVersion
    let notes: String
    let size: Int64
    let sha256: String
    var fileName: String { "BeeBridge-\(version.version)-build\(version.build)-macos-universal2.dmg" }
    var url: URL { URL(string: "\(Self.repository)/download/\(version.tag)/\(fileName)")! }
    var page: URL { URL(string: "\(Self.repository)/tag/\(version.tag)")! }

    // Construct URLs from validated tags, never from links in release notes.
    static func latest(in data: Data) throws -> ClientRelease? {
        guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }
        return items.compactMap { item -> ClientRelease? in
            guard item["draft"] as? Bool == false, item["prerelease"] as? Bool == false,
                  let tag = item["tag_name"] as? String, tag.hasPrefix("macos-v"),
                  let assets = item["assets"] as? [[String: Any]] else { return nil }
            let parts = tag.dropFirst(7).components(separatedBy: "-build")
            guard parts.count == 2, let version = ClientVersion(parts[0], build: parts[1]),
                  version.tag == tag else { return nil }
            let name = "BeeBridge-\(version.version)-build\(version.build)-macos-universal2.dmg"
            let matches = assets.filter { $0["name"] as? String == name }
            guard matches.count == 1, let asset = matches.first, asset["state"] as? String == "uploaded",
                  let size = asset["size"] as? Int64, (1...536_870_912).contains(size),
                  let digest = asset["digest"] as? String,
                  digest.range(of: #"\Asha256:[0-9a-f]{64}\z"#, options: .regularExpression) != nil else { return nil }
            return Self(version: version, notes: String((item["body"] as? String ?? "").prefix(2000)),
                        size: size, sha256: String(digest.dropFirst(7)))
        }.max { $0.version < $1.version }
    }
}

struct ClientUpdateSchedule {
    var lastAttempt: Date?
    var retryAfter: Date?
    var deferredTag: String?
    var deferredUntil: Date?

    func due(at now: Date, manual: Bool) -> Bool {
        if let retryAfter, retryAfter > now { return false }
        guard let lastAttempt, lastAttempt <= now else { return true }
        return now.timeIntervalSince(lastAttempt) >= (manual ? 60 : 1800)
    }

    func muted(_ tag: String, at now: Date) -> Bool {
        tag == deferredTag && (deferredUntil ?? .distantPast) > now
    }
}

actor ClientReleaseService {
    private let session: URLSession
    private var etag: String?
    private var previous: ClientRelease?

    init() { self.init(configuration: .ephemeral) }

    init(configuration: URLSessionConfiguration) {
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 5
        session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    struct Throttled: Error { let until: Date }

    func fetch() async throws -> ClientRelease? {
        var request = URLRequest(url: ClientRelease.endpoint, timeoutInterval: 5)
        request.setValue("BeeBridge-Desktop", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 304, etag != nil { return previous }
        if [403, 429].contains(http.statusCode) {
            let seconds = Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 0
            let reset = Double(http.value(forHTTPHeaderField: "X-RateLimit-Reset") ?? "") ?? 0
            throw Throttled(until: max(Date().addingTimeInterval(max(1800, seconds)), Date(timeIntervalSince1970: reset)))
        }
        guard http.statusCode == 200 else { throw URLError(.badServerResponse) }
        guard http.expectedContentLength <= 4_194_304 else { throw URLError(.dataLengthExceedsMaximum) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 4_194_304 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        let latest = try ClientRelease.latest(in: data)
        etag = http.value(forHTTPHeaderField: "ETag")
        previous = latest
        return latest
    }
}
