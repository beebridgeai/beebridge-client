import Foundation

@MainActor
struct AccountHTTP {
    typealias Loader = @MainActor (URLRequest) async throws -> (Data, HTTPURLResponse)

    static let issuer = "https://beeaicloud.com"
    static let resource = "https://api.beeaicloud.com"
    private nonisolated static let responseLimit = 2 * 1024 * 1024
    private let load: Loader

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration, delegate: AccountRejectRedirects(), delegateQueue: nil)
        self.init { request in try await Self.loadResponse(session, request: request) }
    }

    private nonisolated static func loadResponse(_ session: URLSession, request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse,
              http.expectedContentLength <= Int64(responseLimit) else {
            throw DesktopAccountError.invalidResponse
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < responseLimit else { throw DesktopAccountError.invalidResponse }
            data.append(byte)
        }
        return (data, http)
    }

    init(load: @escaping Loader) {
        self.load = load
    }

    func response(to input: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        var request = input
        request.httpShouldHandleCookies = false
        request.setValue(nil, forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        do {
            let (data, response) = try await load(request)
            try Task.checkCancellation()
            guard response.url == request.url, data.count <= Self.responseLimit,
                  !(300...399).contains(response.statusCode) else {
                throw DesktopAccountError.invalidResponse
            }
            return (data, response)
        } catch let error as DesktopAccountError {
            throw error
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw DesktopAccountError.unavailable
        }
    }
}

private final class AccountRejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
