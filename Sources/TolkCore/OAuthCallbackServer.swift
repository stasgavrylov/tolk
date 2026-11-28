import Foundation
import Network

/// One-shot localhost HTTP listener that receives the OAuth redirect.
public final class OAuthCallbackServer: @unchecked Sendable {
    public enum CallbackError: Error, LocalizedError {
        case portUnavailable(String)
        case stateMismatch
        case denied(String)
        case cancelled

        public var errorDescription: String? {
            switch self {
            case .portUnavailable(let d): "Port \(CodexOAuth.callbackPort) is unavailable (\(d)). Close Codex CLI login, or paste the redirect URL."
            case .stateMismatch: "Login state mismatch. Please try again."
            case .denied(let d): "Login was not completed: \(d)"
            case .cancelled: "Login cancelled."
            }
        }
    }

    private let listener: NWListener
    private let expectedState: String
    private let requestedPort: UInt16
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private static let headerLimit = 16_384
    private let queue = DispatchQueue(label: "dev.stas.tolk.oauth")
    private var continuation: CheckedContinuation<String, Error>?
    private var pending: Result<String, Error>?
    private var finished = false
    private var startContinuation: CheckedContinuation<Void, Error>?

    public init(state: String, port: UInt16 = CodexOAuth.callbackPort) throws {
        expectedState = state
        requestedPort = port
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            throw CallbackError.portUnavailable("invalid port")
        }
        let params = NWParameters.tcp
        params.acceptLocalOnly = true
        params.allowLocalEndpointReuse = true
        do {
            listener = try NWListener(using: params, on: endpointPort)
        } catch {
            throw CallbackError.portUnavailable(error.localizedDescription)
        }
    }

    /// Starts listening; returns once the listener is ready, failed, or was stopped.
    public func start() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            // All state lives on `queue`, which also runs the listener handlers.
            queue.async {
                guard !self.finished else { cont.resume(throwing: CallbackError.cancelled); return }
                self.startContinuation = cont
                self.listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.resumeStart(nil)
                    case .failed(let error):
                        let failure = CallbackError.portUnavailable(error.localizedDescription)
                        if self.startContinuation != nil { self.resumeStart(failure) } else { self.complete(.failure(failure)) }
                    case .cancelled:
                        self.resumeStart(CallbackError.cancelled)
                    default: break
                    }
                }
                self.listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
                self.listener.start(queue: self.queue)
            }
        }
    }

    /// Call on `queue`.
    private func resumeStart(_ error: Error?) {
        guard let start = startContinuation else { return }
        startContinuation = nil
        if let error { start.resume(throwing: error) } else { start.resume() }
    }

    /// Waits for the authorization code.
    public func waitForCode() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                queue.async {
                    if let pending = self.pending { cont.resume(with: pending) }
                    else { self.continuation = cont }
                }
            }
        } onCancel: {
            self.complete(.failure(CallbackError.cancelled))
        }
    }

    /// Stops listening and releases any caller still waiting in `start()` or `waitForCode()`.
    public func stop() {
        complete(.failure(CallbackError.cancelled))
    }

    private func complete(_ result: Result<String, Error>) {
        queue.async { self.finish(result) }
    }

    private func finish(_ result: Result<String, Error>, replyingTo reply: ObjectIdentifier? = nil) {
        guard !finished else { return }
        finished = true
        pending = result
        if let c = continuation { continuation = nil; c.resume(with: result) }
        resumeStart(CallbackError.cancelled)
        listener.cancel()
        for id in Array(connections.keys) where id != reply { closeConnection(id) }
    }

    private func closeConnection(_ id: ObjectIdentifier) {
        connections.removeValue(forKey: id)?.cancel()
    }

    private func handle(_ connection: NWConnection) {
        guard !finished, connections.count < 16 else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { [weak self, weak connection] in
            guard let self, let connection, self.connections[id] === connection else { return }
            self.closeConnection(id)
        }
        receiveHeader(from: connection, id: id, buffered: Data())
    }

    private func receiveHeader(from connection: NWConnection, id: ObjectIdentifier, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.headerLimit - buffered.count) {
            [weak self, weak connection] data, _, ended, error in
            guard let self, let connection, self.connections[id] === connection else { return }
            guard error == nil, let data, !data.isEmpty else { self.closeConnection(id); return }
            var request = buffered
            request.append(data)
            guard let end = request.range(of: Data("\r\n\r\n".utf8)) else {
                if ended || request.count >= Self.headerLimit { self.closeConnection(id) }
                else { self.receiveHeader(from: connection, id: id, buffered: request) }
                return
            }
            let (status, body, result) = self.route(String(decoding: request[..<end.lowerBound], as: UTF8.self),
                                                   port: self.listener.port?.rawValue ?? self.requestedPort)
            let headers = ["HTTP/1.1 \(status)", "Content-Type: text/html; charset=utf-8",
                           "Content-Length: \(body.utf8.count)", "Connection: close", "Cache-Control: no-store",
                           "Referrer-Policy: no-referrer", "X-Content-Type-Options: nosniff",
                           "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'"]
            let response = headers.joined(separator: "\r\n") + "\r\n\r\n" + body
            connection.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] _ in
                self?.closeConnection(id)
            })
            if let result { self.finish(result, replyingTo: id) }
        }
    }

    /// Pure routing for testability: (HTTP status line, HTML body, completion result if any).
    func route(_ request: String, port: UInt16? = nil) -> (String, String, Result<String, Error>?) {
        let lines = request.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count == 3, parts[0] == "GET", parts[2] == "HTTP/1.1",
              let components = URLComponents(string: String(parts[1])), components.scheme == nil,
              components.host == nil, components.fragment == nil, components.path == CodexOAuth.callbackPath
        else { return ("404 Not Found", Self.page("Not found"), nil) }
        let hosts = lines.dropFirst().compactMap { line -> String? in
            let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, pair[0].lowercased() == "host" else { return nil }
            return pair[1].trimmingCharacters(in: .whitespaces).lowercased()
        }
        let authority = ["localhost", "127.0.0.1", "[::1]"].map { "\($0):\(port ?? requestedPort)" }
        guard hosts.count == 1, authority.contains(hosts[0]) else {
            return ("400 Bad Request", Self.page("Invalid callback host."), nil)
        }
        let items = components.queryItems ?? []
        func item(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard Set(items.map(\.name)).count == items.count, item("state") == expectedState else {
            return ("400 Bad Request", Self.page("State mismatch. Return to Tolk and try again."), nil)
        }
        if let error = item("error") {
            let detail = item("error_description") ?? error
            return ("400 Bad Request", Self.page("Sign-in failed: \(detail)"), .failure(CallbackError.denied(detail)))
        }
        guard let code = item("code"), !code.isEmpty else {
            return ("400 Bad Request", Self.page("Missing authorization code."), nil)
        }
        return ("200 OK", Self.page("Signed in to Tolk. You can close this tab."), .success(code))
    }

    static func page(_ message: String) -> String {
        let escaped = message.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
        return "<!doctype html><html><head><meta charset=utf-8><title>Tolk</title></head><body style=\"font:16px -apple-system;margin:4em;text-align:center\"><h2>\(escaped)</h2></body></html>"
    }
}
