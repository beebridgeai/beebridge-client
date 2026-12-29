import Foundation

struct InstallerDownload: Sendable {
    let url: URL
    let contentTypes: Set<String>
    let byteLimit: Int64
    var exactSize: Int64? = nil
    var redirectTarget: (@Sendable (URLComponents) -> Bool)? = nil

    var allowsSignedRedirectQuery = false

    func permits(_ candidate: URL?, asRedirectDestination: Bool = false) -> Bool {
        guard let candidate,
              let components = URLComponents(url: candidate, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.port == nil || components.port == 443,
              components.user == nil, components.password == nil,
              components.percentEncodedQuery == nil || (asRedirectDestination && redirectTarget != nil && allowsSignedRedirectQuery),
              components.fragment == nil,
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

struct InstallerDownloadProgress: Equatable, Sendable {
    let receivedBytes: Int64
    let totalBytes: Int64?

    var fractionCompleted: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return Double(receivedBytes) / Double(totalBytes)
    }

    var percent: Int? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return Int(receivedBytes * 100 / totalBytes)
    }
}

enum InstallerTransport {
    static func download(
        _ asset: InstallerDownload,
        to destination: URL,
        configuration: URLSessionConfiguration = .ephemeral,
        progress: @escaping @Sendable (InstallerDownloadProgress) -> Void
    ) async throws {
        try Task.checkCancellation()
        guard asset.permits(asset.url) else { throw InstallerError.invalidDownload }
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 20 * 60
        // Completion-handler downloads skip didWriteData. Use the delegate for
        // incremental size checks and move the temporary file before it expires.
        let (updates, continuation) = AsyncThrowingStream<InstallerDownloadProgress, Error>.makeStream()
        let delegate = InstallerDownloadDelegate(asset: asset, destination: destination, updates: continuation)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.downloadTask(with: asset.url).resume()
        for try await update in updates {
            try Task.checkCancellation()
            progress(update)
        }
        try Task.checkCancellation()
    }
}

private final class InstallerDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let asset: InstallerDownload
    private let destination: URL
    private let updates: AsyncThrowingStream<InstallerDownloadProgress, Error>.Continuation
    // URLSession serializes these callbacks on its delegate queue.
    private var lastUpdate: ContinuousClock.Instant?
    private var fileError: Error? = InstallerError.invalidDownload

    init(asset: InstallerDownload, destination: URL,
         updates: AsyncThrowingStream<InstallerDownloadProgress, Error>.Continuation) {
        self.asset = asset
        self.destination = destination
        self.updates = updates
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
        let total = asset.exactSize ?? (totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil)
        if let total, totalBytesWritten > total {
            downloadTask.cancel()
            return
        }
        let now = ContinuousClock.now
        if let lastUpdate, totalBytesWritten != total, now - lastUpdate < .milliseconds(150) { return }
        lastUpdate = now
        updates.yield(.init(receivedBytes: totalBytesWritten, totalBytes: total))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        do {
            guard let response = downloadTask.response as? HTTPURLResponse, asset.accepts(response),
                  let size = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  asset.acceptsSize(Int64(size)) else { throw InstallerError.invalidDownload }
            try FileManager.default.moveItem(at: location, to: destination)
            fileError = nil
        } catch {
            fileError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        updates.finish(throwing: error ?? fileError)
    }
}
