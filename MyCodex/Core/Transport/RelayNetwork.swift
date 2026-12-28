import Foundation

protocol RelaySocket: Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> String
    func ping() async throws
    func close() async
}

/// Opens the Relay WebSocket named by a Cloud ticket. The single-use ticket travels only in the
/// Authorization header; the URL carries no parameters. TLS uses the system trust policy.
enum RelayWebSocket {
    static func open(_ ticket: RelayTicket) throws -> any RelaySocket {
        guard let scheme = ticket.url.scheme, scheme == "wss" || scheme == "ws", ticket.url.query == nil else {
            throw TransportError.invalidEndpoint
        }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 8
        let delegate = RedirectRejection()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        var request = URLRequest(url: ticket.url)
        request.setValue("Bearer \(ticket.token)", forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = SecureProtocol.maxWireBytes
        task.resume()
        return SystemRelaySocket(session: session, task: task)
    }

    static func classify(_ error: any Error) -> TransportError {
        if let error = error as? TransportError { return error }
        if error is CancellationError { return .cancelled }
        if let error = error as? URLError {
            if [.serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
                .serverCertificateNotYetValid, .secureConnectionFailed].contains(error.code) { return .trustFailure }
            return error.code == .cancelled ? .cancelled : .network
        }
        return .network
    }
}

private final class RedirectRejection: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private final class SystemRelaySocket: Sendable, RelaySocket {
    private let session: URLSession
    let task: URLSessionWebSocketTask
    init(session: URLSession, task: URLSessionWebSocketTask) { self.session = session; self.task = task }
    deinit { session.invalidateAndCancel() }

    func send(_ text: String) async throws {
        do { try await task.send(.string(text)) }
        catch { throw failure(error) }
    }
    func receive() async throws -> String {
        do {
            switch try await task.receive() {
            case .string(let text):
                guard text.utf8.count <= SecureProtocol.maxWireBytes else { throw TransportError.invalidResponse }
                return text
            case .data: throw TransportError.invalidResponse
            @unknown default: throw TransportError.invalidResponse
            }
        } catch { throw failure(error) }
    }
    func ping() async throws {
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                task.sendPing { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }
            }
        } catch { throw failure(error) }
    }
    func close() async {
        task.cancel(with: .goingAway, reason: nil)
        session.finishTasksAndInvalidate()
    }
    private func failure(_ error: any Error) -> TransportError {
        if let error = error as? TransportError { return error }
        let code = task.closeCode.rawValue
        if code != 0 { return .closed(code) }
        return RelayWebSocket.classify(error)
    }
}
