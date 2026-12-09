import Foundation

enum DesktopUsageError: LocalizedError, Equatable {
    case invalidInput, accountMismatch, unauthorized, forbidden
    case invalidResponse, unavailable, overBudget, aggregateLimit, unsupportedWindow

    var errorDescription: String? {
        switch self {
        case .invalidInput: return "无法读取此账户的用量。"
        case .accountMismatch: return "账户与授权不一致，请重新连接。"
        case .unauthorized: return "账户授权已失效，请重新连接。"
        case .forbidden: return "当前授权无法读取用量。"
        case .invalidResponse, .unsupportedWindow: return "用量服务返回的数据不完整。"
        case .unavailable: return "暂时无法获取用量，请稍后重试。"
        case .overBudget, .aggregateLimit: return "用量超出单次同步范围。"
        }
    }

    var invalidatesAccount: Bool {
        self == .accountMismatch || self == .unauthorized || self == .forbidden
    }
}

struct UsageHTTPResponse: Sendable {
    let status: Int
    let mediaType: String?
    let data: Data
    var supportsExactWindow = false
}

typealias UsageTransport = @Sendable (URLRequest, Int) async throws -> UsageHTTPResponse

struct UsageHTTPSession: Sendable {
    static let shared = UsageHTTPSession()

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config, delegate: RedirectGuard(), delegateQueue: nil)
    }()

    private final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    func send(_ request: URLRequest, limit: Int) async throws -> UsageHTTPResponse {
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else {
            bytes.task.cancel()
            throw DesktopUsageError.invalidResponse
        }
        let status = response.statusCode
        let mediaType = response.mimeType
        let supportsExactWindow = status == 422 && response.value(forHTTPHeaderField: "X-BeeBridge-Supports-Exact-Window") == "true"
        if status == 401 || status == 403 {
            bytes.task.cancel()
            return UsageHTTPResponse(status: status, mediaType: mediaType, data: Data())
        }
        // Bound error responses too. Preserve an HTTP error status if its body
        // exceeds the allowance, without handing a partial body to decoders.
        if response.expectedContentLength > Int64(limit), status == 200 {
            bytes.task.cancel()
            throw DesktopUsageError.overBudget
        }
        var data = Data()
        data.reserveCapacity(max(0, min(limit, Int(response.expectedContentLength))))
        var buffer: [UInt8] = []
        buffer.reserveCapacity(16_384)
        for try await byte in bytes {
            guard data.count + buffer.count < limit else {
                bytes.task.cancel()
                if status != 200 {
                    data.append(contentsOf: buffer)
                    return UsageHTTPResponse(status: status, mediaType: mediaType, data: data, supportsExactWindow: supportsExactWindow)
                }
                throw DesktopUsageError.overBudget
            }
            buffer.append(byte)
            if buffer.count == 16_384 {
                data.append(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        data.append(contentsOf: buffer)
        return UsageHTTPResponse(status: status, mediaType: mediaType, data: data, supportsExactWindow: supportsExactWindow)
    }
}

// One sequential budget spans all native calls and any aggregate fallback.
final class UsageHTTPBudget {
    static let maxRequests = 10
    static let maxBytes = 5 * 1_024 * 1_024
    private let base: URL
    private let pat: String
    private let transport: UsageTransport
    private var requests = 0
    private var availableBytes = maxBytes
    var allowsUsernameStat = false

    var remainingRequests: Int { Self.maxRequests - requests }

    init(base: URL, pat: String, transport: @escaping UsageTransport) {
        self.base = base
        self.pat = pat
        self.transport = transport
    }

    func get(_ path: String, query: [URLQueryItem] = [], accept: String = "application/json",
             authenticated: Bool = true, limit: Int, allowMissing: Bool = false) async throws -> UsageHTTPResponse? {
        try Task.checkCancellation()
        let responseLimit = min(limit, availableBytes)
        guard remainingRequests > 0, responseLimit > 0 else { throw DesktopUsageError.overBudget }
        guard var url = URLComponents(url: base, resolvingAgainstBaseURL: false) else { throw DesktopUsageError.invalidInput }
        url.path = path
        url.queryItems = query.isEmpty ? nil : query
        guard let target = url.url else { throw DesktopUsageError.invalidInput }
        var request = URLRequest(url: target)
        request.httpMethod = "GET"
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if authenticated { request.setValue("Bearer \(pat)", forHTTPHeaderField: "Authorization") }
        requests += 1
        let result: UsageHTTPResponse
        do {
            result = try await transport(request, responseLimit)
        } catch let error as DesktopUsageError where error.invalidatesAccount {
            throw error
        } catch DesktopUsageError.overBudget {
            availableBytes -= responseLimit
            throw DesktopUsageError.overBudget
        } catch {
            try Task.checkCancellation()
            // A failed transfer may have consumed the response allowance.
            availableBytes -= responseLimit
            throw DesktopUsageError.unavailable
        }
        if result.status == 401 { throw DesktopUsageError.unauthorized }
        if result.status == 403 { throw DesktopUsageError.forbidden }
        guard result.data.count <= responseLimit else {
            availableBytes -= responseLimit
            throw DesktopUsageError.overBudget
        }
        availableBytes -= result.data.count
        if path == "/desktop/v1/usage" {
            if result.status == 422, result.supportsExactWindow { throw DesktopUsageError.aggregateLimit }
            if result.status == 400, result.mediaType == "application/json",
               let failure = try? JSONDecoder().decode(UsageAggregateFailure.self, from: result.data),
               !failure.success, failure.code == "DESKTOP_USAGE_WINDOW_INVALID" { throw DesktopUsageError.unsupportedWindow }
        }
        switch result.status {
        case 200: return result
        case 404 where allowMissing: return nil
        case 422: throw DesktopUsageError.overBudget
        default: throw DesktopUsageError.unavailable
        }
    }
}

private struct UsageAggregateFailure: Decodable {
    let success: Bool
    let code: String
}

struct UsageEnvelope<Value: Decodable>: Decodable {
    let success: Bool
    let data: Value?
}

func usageDecode<T: Decodable>(_ type: T.Type, response: UsageHTTPResponse?) throws -> T? {
    guard let response, response.mediaType == "application/json" else { return nil }
    guard let envelope = try? JSONDecoder().decode(UsageEnvelope<T>.self, from: response.data) else {
        throw DesktopUsageError.invalidResponse
    }
    return envelope.success ? envelope.data : nil
}

// Status/field validation failures make a source unavailable. Credential failures
// propagate so the caller can discard the account's cached view.
func optionalUsageSource<T>(_ operation: () async throws -> T?) async throws -> T? {
    do { return try await operation() }
    catch let error as DesktopUsageError where !error.invalidatesAccount { return nil }
}
