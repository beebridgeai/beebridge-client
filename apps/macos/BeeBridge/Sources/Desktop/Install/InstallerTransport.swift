import Foundation

struct InstallerDownload: Sendable {
    let url: URL
    let contentTypes: Set<String>
    let byteLimit: Int64
    var exactSize: Int64? = nil
    var redirectTarget: (@Sendable (URLComponents) -> Bool)? = nil

    func permits(_ candidate: URL?, asRedirectDestination: Bool = false) -> Bool {
        guard let candidate,
              let components = URLComponents(url: candidate, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.port == nil || components.port == 443,
              components.user == nil, components.password == nil,
              components.percentEncodedQuery == nil, components.fragment == nil,
              let expected = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        if let redirectTarget, asRedirectDestination { return redirectTarget(components) }
        return components.host?.lowercased() == expected.host?.lowercased()
            && components.percentEncodedPath == expected.percentEncodedPath
    }

    func permitsRedirect(from source: URL?, to destination: URL?) -> Bool {
        permits(source) && permits(destination, asRedirectDestination: true)
    }

    func accepts(_ response: HTTPURLResponse) -> Bool {
        guard response.statusCode == 200, permits(response.url, asRedirectDestination: true),
              let mimeType = response.mimeType?.lowercased(), contentTypes.contains(mimeType) else {
            return false
        }
        let expectedLength = response.expectedContentLength
        return expectedLength == -1 || acceptsSize(expectedLength)
    }

    func acceptsSize(_ size: Int64) -> Bool {
        size > 0 && size <= byteLimit && (exactSize == nil || size == exactSize)
    }
}

enum InstallerTransport {
    static func download(
        _ asset: InstallerDownload,
        to destination: URL,
        progress: @escaping @Sendable (Double?) -> Void
    ) async throws {
        try Task.checkCancellation()
        guard asset.permits(asset.url) else { throw InstallerError.invalidDownload }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 20 * 60
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let delegate = InstallerDownloadDelegate(asset: asset, progress: progress)
        let (location, response) = try await session.download(for: URLRequest(url: asset.url), delegate: delegate)
        defer { try? FileManager.default.removeItem(at: location) }
        try Task.checkCancellation()
        guard let response = response as? HTTPURLResponse, asset.accepts(response),
              let size = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              asset.acceptsSize(Int64(size)) else { throw InstallerError.invalidDownload }
        try FileManager.default.moveItem(at: location, to: destination)
    }
}

private final class InstallerDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let asset: InstallerDownload
    private let progress: @Sendable (Double?) -> Void
    private var lastPercent = -1

    init(asset: InstallerDownload, progress: @escaping @Sendable (Double?) -> Void) {
        self.asset = asset
        self.progress = progress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(asset.permitsRedirect(from: response.url, to: request.url) ? request : nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > (asset.exactSize ?? asset.byteLimit) ||
            (totalBytesExpectedToWrite > 0 && !asset.acceptsSize(totalBytesExpectedToWrite)) {
            downloadTask.cancel()
            return
        }
        let total = asset.exactSize ?? totalBytesExpectedToWrite
        guard total > 0, totalBytesWritten <= total else { return }
        let fraction = Double(totalBytesWritten) / Double(total)
        let percent = Int(fraction * 100)
        guard percent > lastPercent else { return }
        lastPercent = percent
        progress(fraction)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {}
}
