import Foundation

public struct CodexAuth: Sendable, Equatable {
    public var accessToken: String
    public var accountId: String

    public init(accessToken: String, accountId: String) {
        self.accessToken = accessToken
        self.accountId = accountId
    }
}

/// Supplies ChatGPT credentials to the Codex client.
public protocol CodexCredentialSource: Sendable {
    /// A currently valid token, refreshed proactively when close to expiry.
    func currentAuth() async throws -> CodexAuth
    /// Called after a 401 with the credentials that were rejected. May reuse a newer token for the same account.
    func authAfterUnauthorized(rejected: CodexAuth) async throws -> CodexAuth
}

/// Shared nonpersistent HTTP policy for OAuth tokens and Codex responses.
enum CodexTransport {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        return URLSession(configuration: configuration)
    }()
}

/// Client for the ChatGPT-subscription Codex Responses endpoint (SSE streaming).
public struct CodexClient: LLMProvider {
    public static let defaultURL = URL(string: "https://chatgpt.com/backend-api/codex/responses")!

    let credentials: CodexCredentialSource
    let session: URLSession
    let url: URL
    private let onUsage: (@Sendable (UsageObservation) async -> Void)?

    public init(credentials: CodexCredentialSource, session: URLSession? = nil, url: URL = CodexClient.defaultURL,
                onUsage: (@Sendable (UsageObservation) async -> Void)? = nil) {
        self.credentials = credentials
        self.session = session ?? CodexTransport.session
        self.url = url
        self.onUsage = onUsage
    }

    public func stream(_ request: LLMRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await run(request, continuation: continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func body(for request: LLMRequest) throws -> Data {
        var text: [String: JSONValue] = ["verbosity": "low"]
        if let format = request.format {
            text["format"] = [
                "type": "json_schema", "name": .string(format.name), "schema": format.schema, "strict": true,
            ]
        }
        var body: [String: JSONValue] = [
            "model": .string(request.model.model),
            "store": false,
            "stream": true,
            "instructions": .string(request.instructions),
            "input": [
                ["role": "user", "content": [["type": "input_text", "text": .string(request.input)]]],
            ],
            "text": .object(text),
        ]
        if let effort = request.model.effort { body["reasoning"] = ["effort": .string(effort)] }
        return try JSONEncoder().encode(JSONValue.object(body))
    }

    func urlRequest(_ request: LLMRequest, auth: CodexAuth) throws -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.timeoutInterval = 60
        Self.applyAuth(auth, to: &r)
        r.setValue("responses=experimental", forHTTPHeaderField: "OpenAI-Beta")
        r.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("tolk", forHTTPHeaderField: "originator")
        r.httpBody = try Self.body(for: request)
        return r
    }

    private static func applyAuth(_ auth: CodexAuth, to request: inout URLRequest) {
        request.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(auth.accountId, forHTTPHeaderField: "chatgpt-account-id")
    }

    private func run(_ request: LLMRequest, continuation: AsyncThrowingStream<String, Error>.Continuation) async throws {
        var started = false
        var usage: UsageReport?
        let outcome: Result<Void, Error>
        do {
            var auth = try await credentials.currentAuth()
            let initialRequest = try urlRequest(request, auth: auth)
            started = true
            var (bytes, response) = try await session.bytes(for: initialRequest)
            if (response as? HTTPURLResponse)?.statusCode == 401 {
                auth = try await credentials.authAfterUnauthorized(rejected: auth)
                var retry = initialRequest
                Self.applyAuth(auth, to: &retry)
                (bytes, response) = try await session.bytes(for: retry)
            }
            guard let http = response as? HTTPURLResponse else { throw LLMError.invalidResponse("no HTTP response") }
            guard (200..<300).contains(http.statusCode) else {
                var data = Data()
                for try await byte in bytes {
                    data.append(byte)
                    if data.count > 64_000 { break }
                }
                throw Self.httpError(status: http.statusCode, body: data)
            }

            var parser = SSEParser()
            let decoder = JSONDecoder()
            var completed = false
            func handle(_ payload: String) throws {
                if try Self.handleEvent(payload, decoder: decoder, continuation: continuation, onUsage: { report in
                    // Aliased/duplicate terminal events are not additional requests.
                    // Prefer a usable report if an earlier alias omitted its metadata.
                    if case .reported? = usage { return }
                    if report != .notReported || usage == nil { usage = report }
                }) { completed = true }
            }
            for try await byte in bytes {
                if let payload = try parser.append(byte) { try handle(payload) }
            }
            for payload in try parser.finish() { try handle(payload) }
            try Task.checkCancellation()
            if !completed { throw LLMError.invalidResponse("stream ended before completion") }
            outcome = .success(())
        } catch { outcome = .failure(error) }
        // Do this before finishing the text stream, including on cancellation/failure.
        // Missing credentials never started a network request and must not inflate coverage gaps.
        if started, let onUsage {
            await onUsage(UsageObservation(model: request.model.model, report: usage ?? .notReported))
        }
        try outcome.get()
    }

    private struct EventHeader: Decodable {
        let type: String
        let delta: String?

        private enum CodingKeys: String, CodingKey { case type, delta }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            type = try fields.decode(String.self, forKey: .type)
            delta = type == "response.output_text.delta" ? try? fields.decodeIfPresent(String.self, forKey: .delta) : nil
        }
    }

    /// Returns true when the event marks the end of the response.
    private static func handleEvent(_ payload: String, decoder: JSONDecoder,
                                    continuation: AsyncThrowingStream<String, Error>.Continuation,
                            onUsage: ((UsageReport) -> Void)? = nil) throws -> Bool {
        guard payload != "[DONE]" else { return true }
        let data = Data(payload.utf8)
        guard let header = try? decoder.decode(EventHeader.self, from: data) else { return false }
        if header.type == "response.output_text.delta" {
            if let delta = header.delta { continuation.yield(delta) }
            return false
        }
        // Dynamic metadata retains its existing tolerant usage and error interpretation.
        guard ["response.completed", "response.done", "response.incomplete", "response.failed", "error"].contains(header.type),
              let event = try? decoder.decode(JSONValue.self, from: data) else { return false }
        switch header.type {
        case "response.completed", "response.done":
            onUsage?(usageReport(in: event))
            return true
        case "response.incomplete":
            onUsage?(usageReport(in: event))
            let reason = event["response"]?["incomplete_details"]?["reason"]?.stringValue ?? "unknown"
            throw LLMError.server(code: "incomplete", message: "Response incomplete (\(reason))")
        case "response.failed":
            onUsage?(usageReport(in: event))
            let error = event["response"]?["error"]
            throw serverError(code: error?["code"]?.stringValue, message: error?["message"]?.stringValue)
        case "error":
            let error = event["error"] ?? event
            throw serverError(code: error["code"]?.stringValue, message: error["message"]?.stringValue)
        default:
            break
        }
        return false
    }

    private static func usageReport(in event: JSONValue) -> UsageReport {
        guard let response = event["response"], response != .null else { return .notReported }
        guard case .object = response else { return .invalid }
        return UsageReport.parse(response["usage"])
    }

    static func serverError(code: String?, message: String?) -> LLMError {
        if let code, ["usage_limit_reached", "usage_not_included", "rate_limit_exceeded"].contains(code) {
            return .usageLimit(message: message ?? code, resetsInSeconds: nil)
        }
        return .server(code: code, message: message ?? code ?? "unknown error")
    }

    static func httpError(status: Int, body: Data) -> LLMError {
        let json = try? JSONDecoder().decode(JSONValue.self, from: body)
        let error = json?["error"]
        let message = error?["message"]?.stringValue ?? json?["detail"]?.stringValue
            ?? String(decoding: body.prefix(500), as: UTF8.self)
        let type = error?["type"]?.stringValue ?? error?["code"]?.stringValue
        if status == 401 { return .unauthorized }
        if status == 429 || type == "usage_limit_reached" || type == "usage_not_included" {
            let resets = error?["resets_in_seconds"]?.numberValue.map { Int($0) }
            return .usageLimit(message: message, resetsInSeconds: resets)
        }
        return .http(status: status, message: message)
    }
}
