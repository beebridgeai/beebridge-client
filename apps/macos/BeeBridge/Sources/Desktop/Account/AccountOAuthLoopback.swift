import Darwin
import Foundation

@MainActor
protocol AccountOAuthCallbackListener {
    var redirectURI: URL { get }
    func wait(timeout: Duration) async throws -> AccountOAuthLoopback.Callback
    func close()
}

@MainActor
final class AccountOAuthLoopback: AccountOAuthCallbackListener {
    enum Callback {
        case code(String)
        case error(String)
    }

    private struct Client {
        let source: DispatchSourceRead
        let timeout: Task<Void, Never>
        var header = Data()
    }

    private static let callbackPath = "/beebridge/callback"
    private static let headerEnd = Data([13, 10, 13, 10])
    private static let headerLimit = 8_192
    private static let clientLimit = 16

    let redirectURI: URL
    private let state: String
    private let issuer: String
    private let host: String
    private var socket: Int32?
    private var source: DispatchSourceRead?
    private var clients: [Int32: Client] = [:]
    private var continuation: CheckedContinuation<Callback, Error>?
    private var timeoutTask: Task<Void, Never>?
    private var deadline: ContinuousClock.Instant?

    init(state: String, issuer: String) throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw DesktopAccountError.callbackUnavailable }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
        var addressLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isListening = withUnsafeMutablePointer(to: &address) { addressPointer in
            addressPointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Self.configure(fd)
                    && Darwin.bind(fd, socketAddress, addressLength) == 0
                    && Darwin.listen(fd, Int32(Self.clientLimit)) == 0
                    && Darwin.getsockname(fd, socketAddress, &addressLength) == 0
            }
        }
        let port = UInt16(bigEndian: address.sin_port)
        guard isListening, port > 0 else {
            Darwin.close(fd)
            throw DesktopAccountError.callbackUnavailable
        }
        self.state = state
        self.issuer = issuer
        host = "127.0.0.1:\(port)"
        redirectURI = URL(string: "http://\(host)" + Self.callbackPath)!
        socket = fd
    }

    func wait(timeout: Duration) async throws -> Callback {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard let socket, self.continuation == nil else { throw CancellationError() }
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                deadline = ContinuousClock.now.advanced(by: timeout)
                let source = Self.readSource(socket) { [weak self] in self?.acceptClients(socket) }
                self.source = source
                source.activate()
                timeoutTask = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    self?.finish(.failure(DesktopAccountError.authorizationTimedOut))
                }
            }
        } onCancel: {
            Task { @MainActor in self.close() }
        }
    }

    func close() {
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<Callback, Error>) {
        guard let socket else { return }
        self.socket = nil
        if let source {
            source.cancel()
            self.source = nil
        } else {
            Darwin.close(socket)
        }
        timeoutTask?.cancel()
        timeoutTask = nil
        for client in Array(clients.keys) { closeClient(client) }
        let waiting = continuation
        continuation = nil
        waiting?.resume(with: result)
    }

    private func acceptClients(_ listener: Int32) {
        guard socket == listener else { return }
        // Limit work per event so a busy listener cannot starve the UI or deadline.
        for _ in 0..<Self.clientLimit {
            let fd = Darwin.accept(listener, nil, nil)
            if fd < 0 {
                if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR && errno != ECONNABORTED {
                    finish(.failure(DesktopAccountError.callbackUnavailable))
                }
                return
            }
            var suppressSigpipe: Int32 = 1
            guard clients.count < Self.clientLimit, Self.configure(fd),
                  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &suppressSigpipe, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                Darwin.close(fd)
                continue
            }
            let source = Self.readSource(fd) { [weak self] in self?.readClient(fd) }
            let timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                self?.closeClient(fd)
            }
            clients[fd] = Client(source: source, timeout: timeout)
            source.activate()
        }
    }

    private func readClient(_ fd: Int32) {
        guard var client = clients[fd] else { return }
        var bytes = [UInt8](repeating: 0, count: 2048)
        let received = bytes.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
        if received < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) { return }
        guard received > 0 else {
            closeClient(fd)
            return
        }
        client.header.append(contentsOf: bytes.prefix(received))
        guard client.header.count <= Self.headerLimit else {
            respond(fd, callback: nil)
            return
        }
        guard let end = client.header.range(of: Self.headerEnd)?.lowerBound else {
            clients[fd] = client
            return
        }
        guard let deadline, ContinuousClock.now < deadline else {
            finish(.failure(DesktopAccountError.authorizationTimedOut))
            return
        }
        let callback = parseCallback(client.header.prefix(end))
        respond(fd, callback: callback)
        if let callback { finish(.success(callback)) }
    }

    private func closeClient(_ fd: Int32) {
        guard let client = clients.removeValue(forKey: fd) else { return }
        client.timeout.cancel()
        client.source.cancel()
    }

    private func parseCallback(_ header: Data) -> Callback? {
        guard let text = String(data: header, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let request = first.split(separator: " ", omittingEmptySubsequences: false)
        guard request.count == 3, request[0] == "GET", request[2] == "HTTP/1.1",
              request[1].hasPrefix(Self.callbackPath + "?"),
              let target = URLComponents(string: "http://" + host + String(request[1])),
              target.fragment == nil, let items = target.queryItems else { return nil }
        let hostHeaders = lines.dropFirst().compactMap { line -> String? in
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0].lowercased() == "host" else { return nil }
            return parts[1].trimmingCharacters(in: .whitespaces)
        }
        let parameters = Dictionary(grouping: items, by: \.name)
        guard hostHeaders == [host],
              let states = parameters["state"], states.count == 1,
              let returnedState = states[0].value, returnedState.utf8.elementsEqual(state.utf8),
              let issuers = parameters["iss"], issuers.count == 1,
              let returnedIssuer = issuers[0].value, returnedIssuer.utf8.elementsEqual(issuer.utf8) else { return nil }
        let codes = parameters["code", default: []]
        let errors = parameters["error", default: []]
        if errors.isEmpty, codes.count == 1, let code = codes[0].value, AccountCredentialFormat.isOpaqueOAuthValue(code) {
            return .code(code)
        }
        if codes.isEmpty, errors.count == 1, let error = errors[0].value,
           !error.isEmpty, error.utf8.allSatisfy({ (33...126).contains($0) }) {
            return .error(error)
        }
        return nil
    }

    private static func configure(_ fd: Int32) -> Bool {
        let flags = fcntl(fd, F_GETFL)
        return flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0
    }

    private static func readSource(_ fd: Int32, handler: @escaping () -> Void) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler(handler: handler)
        source.setCancelHandler { Darwin.close(fd) }
        return source
    }

    private func respond(_ fd: Int32, callback: Callback?) {
        defer { closeClient(fd) }
        Self.sendResponse(OAuthPage.response(callback), to: fd)
    }

    static func sendResponse(_ response: Data, to fd: Int32) {
        let sent = response.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
        if sent == response.count || sent == 0 { return }
        if sent < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { return }

        // The read source owns fd and closes it when the listener finishes.
        let output = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard output >= 0 else { return }
        let writer = DispatchSource.makeWriteSource(fileDescriptor: output, queue: .main)
        var offset = max(0, sent)
        writer.setEventHandler {
            let written = response.withUnsafeBytes {
                Darwin.send(output, $0.baseAddress! + offset, $0.count - offset, 0)
            }
            if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) { return }
            if written <= 0 { writer.cancel(); return }
            offset += written
            if offset == response.count { writer.cancel() }
        }
        writer.setCancelHandler { Darwin.close(output) }
        writer.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { writer.cancel() }
    }
}
