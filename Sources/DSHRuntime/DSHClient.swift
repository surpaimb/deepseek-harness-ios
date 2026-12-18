import Foundation

public struct DSHModelConfiguration: Sendable {
    public enum InputModality: String, Codable, Sendable {
        case text, image
    }

    public let provider: String
    public let model: String
    public let baseURL: URL?
    public let apiKey: String?
    public let inputModalities: [InputModality]?

    public init(
        provider: String, model: String, baseURL: URL? = nil, apiKey: String? = nil,
        inputModalities: [InputModality]? = nil
    ) {
        self.provider = provider
        self.model = model
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.inputModalities = inputModalities
    }
}

public enum DSHApproval: String, Sendable {
    case allowOnce = "allowed-once"
    case reject = "rejected"
    case cancel = "cancelled"
}

public final class DSHClient: Sendable {
    private let endpoint: URL
    private let token: String
    private let session: URLSession

    public init(port: Int, token: String) throws {
        guard (1...65535).contains(port), !token.isEmpty,
              let endpoint = URL(string: "http://127.0.0.1:\(port)") else {
            throw DSHTransportError.invalidEndpoint
        }
        self.endpoint = endpoint
        self.token = token
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration, delegate: LoopbackDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    @discardableResult
    public func call(_ method: String, params: [String: DSHValue] = [:]) async throws -> DSHValue {
        let id = UUID().uuidString
        var request = request(path: "rpc", timeout: 120)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        request.httpBody = try encoder.encode(
            DSHValue.object(["id": .string(id), "method": .string(method), "params": .object(params)])
        )
        let (data, response) = try await session.data(for: request)
        try Self.check(response)
        let reply = try JSONDecoder().decode(RPCReply.self, from: data)
        guard reply.id == id else { throw DSHTransportError.unexpectedResponse }
        if let error = reply.error { throw error }
        return reply.result ?? .null
    }

    /// Waits for the server to accept the stream before returning. Subscribe before prompting.
    public func events() async throws -> AsyncThrowingStream<DSHMessage, Error> {
        var request = request(path: "events", timeout: 120)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        try Self.check(response)
        guard let response = response as? HTTPURLResponse, response.mimeType == "text/event-stream" else {
            throw DSHTransportError.unexpectedResponse
        }
        return AsyncThrowingStream(bufferingPolicy: .bufferingOldest(512)) { continuation in
            let reader = Task {
                do {
                    let decoder = JSONDecoder()
                    for try await line in bytes.lines where line.hasPrefix("data:") {
                        let value = line.dropFirst(5)
                        let event = try decoder.decode(DSHMessage.self, from: Data(value.utf8))
                        switch continuation.yield(event) {
                        case .dropped: throw DSHTransportError.eventsLost
                        case .terminated: return
                        default: break
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in reader.cancel() }
        }
    }

    /// Open the same Agent Client Protocol used by the official desktop DSH.
    /// Initialize the host workspace and model before calling this method.
    public func openACP() async throws -> DSHACPConnection {
        var output = request(path: "acp/output", timeout: 120)
        output.setValue("application/x-ndjson", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: output)
        try Self.check(response)
        guard let response = response as? HTTPURLResponse,
              response.mimeType == "application/x-ndjson",
              let connectionID = response.value(forHTTPHeaderField: "DSH-ACP-Connection") else {
            throw DSHTransportError.unexpectedResponse
        }
        let (frames, continuation) = AsyncThrowingStream<DSHValue, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(512)
        )
        let reader = Task {
            do {
                let decoder = JSONDecoder()
                for try await line in bytes.lines where !line.isEmpty {
                    let frame = try decoder.decode(DSHValue.self, from: Data(line.utf8))
                    switch continuation.yield(frame) {
                    case .dropped: throw DSHTransportError.eventsLost
                    case .terminated: return
                    default: break
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in reader.cancel() }
        return DSHACPConnection(frames: frames, reader: reader) { frame in
            var input = self.request(path: "acp/input", timeout: 30)
            input.httpMethod = "POST"
            input.setValue("application/json", forHTTPHeaderField: "Content-Type")
            input.setValue(connectionID, forHTTPHeaderField: "DSH-ACP-Connection")
            input.httpBody = try JSONEncoder().encode(frame)
            let (_, response) = try await self.session.data(for: input)
            try Self.check(response)
        }
    }

    @discardableResult
    public func initialize(
        workspace: URL, model: DSHModelConfiguration, tools: [DSHHostTool] = [], acpMCPEndpoints: [URL] = []
    ) async throws -> DSHValue {
        try await call("initialize", params: Self.initializationParameters(
            workspace: workspace, model: model, tools: tools, acpMCPEndpoints: acpMCPEndpoints
        ))
    }

    @discardableResult
    public func initialize(
        workspace: URL, model: DSHModelConfiguration, tools: [DSHHostTool] = [], acpMCPEndpoints: [URL] = [],
        enableTimeline: Bool
    ) async throws -> DSHValue {
        try await call("initialize", params: Self.initializationParameters(
            workspace: workspace, model: model, tools: tools, acpMCPEndpoints: acpMCPEndpoints,
            enableTimeline: enableTimeline
        ))
    }

    static func initializationParameters(
        workspace: URL, model: DSHModelConfiguration, tools: [DSHHostTool], acpMCPEndpoints: [URL],
        enableTimeline: Bool = false
    ) -> [String: DSHValue] {
        var params: [String: DSHValue] = [
            "cwd": .string(workspace.path),
            "provider": .string(model.provider),
            "model": .string(model.model),
            "approvalRequests": .bool(true),
            "capabilities": .object(["userQuestions": .bool(true)])
        ]
        #if os(iOS)
        params["applicationDataDirectory"] = .string(NSHomeDirectory())
        #endif
        if enableTimeline { params["enableTimeline"] = .bool(true) }
        if let endpoint = model.baseURL { params["baseURL"] = .string(endpoint.absoluteString) }
        if let key = model.apiKey { params["apiKey"] = .string(key) }
        if let modalities = model.inputModalities {
            params["inputModalities"] = .array(modalities.map { .string($0.rawValue) })
        }
        if !tools.isEmpty { params["tools"] = .array(tools.map(\.definition)) }
        if !acpMCPEndpoints.isEmpty {
            params["acpMcpEndpoints"] = .array(acpMCPEndpoints.map { .string($0.absoluteString) })
        }
        return params
    }

    func scopedClient(token: String) throws -> DSHClient {
        guard let port = endpoint.port else { throw DSHTransportError.invalidEndpoint }
        return try DSHClient(port: port, token: token)
    }

    public func createSession() async throws -> String {
        let id = UUID().uuidString.lowercased()
        try await call("session/working-directory/get", params: ["sessionId": .string(id)])
        return id
    }

    public func modelInputModalities() async throws -> [DSHModelConfiguration.InputModality] {
        let response = try await call("runtime/model-input")
        return response["inputModalities"]?.array?.compactMap {
            $0.string.flatMap(DSHModelConfiguration.InputModality.init(rawValue:))
        } ?? []
    }

    @discardableResult
    public func resume(sessionID: String) async throws -> DSHValue {
        try await call("session/resume", params: ["sessionId": .string(sessionID)])
    }

    /// Queues a prompt for its own turn. The receipt contains its durable message ID.
    @discardableResult
    public func prompt(_ text: String, sessionID: String) async throws -> DSHValue {
        try await prompt(text, sessionID: sessionID, timeZone: nil)
    }

    /// Supplies an IANA time zone for this turn. A nil value uses the embedded runtime's zone.
    @discardableResult
    public func prompt(_ text: String, sessionID: String, timeZone: TimeZone?) async throws -> DSHValue {
        var params: [String: DSHValue] = [
            "sessionId": .string(sessionID),
            "contentBlocks": .array([.object(["type": .string("text"), "text": .string(text)])])
        ]
        if let timeZone {
            params["timeZone"] = .string(timeZone.secondsFromGMT() == 0 && timeZone.identifier == "GMT" ? "UTC" : timeZone.identifier)
        }
        return try await call("session/prompt", params: params)
    }

    public func cancel(sessionID: String) async throws {
        try await cancel(sessionID: sessionID, keepQueuedInput: false)
    }

    public func cancel(sessionID: String, keepQueuedInput: Bool) async throws {
        try await call("session/cancel", params: [
            "sessionId": .string(sessionID), "keepQueuedInput": .bool(keepQueuedInput)
        ])
    }

    public func exportSession(sessionID: String) async throws -> Data {
        let reply = try await call("session/export", params: ["sessionId": .string(sessionID)])
        guard let archive = reply["archive"] else { throw DSHTransportError.unexpectedResponse }
        return try JSONEncoder().encode(archive)
    }

    public func importSession(from data: Data) async throws -> String {
        let archive = try JSONDecoder().decode(DSHValue.self, from: data)
        let reply = try await call("session/import", params: ["archive": archive])
        guard let id = reply["sessionId"]?.string else { throw DSHTransportError.unexpectedResponse }
        return id
    }

    /// Imports a DeepSeek v3 export ZIP or legacy conversations.json into the initialized workspace.
    public func importDeepSeekHistory(from data: Data) async throws -> DSHDeepSeekHistoryImportResult {
        let reply = try await call("session/import-deepseek", params: ["data": deepSeekHistoryPayload(data)])
        return try JSONDecoder().decode(DSHDeepSeekHistoryImportResult.self, from: JSONEncoder().encode(reply))
    }

    /// Inspects the alternate leaf branches in a user-selected DeepSeek v3 ZIP without importing sessions.
    public func previewDeepSeekHistoryBranches(from data: Data) async throws -> DSHDeepSeekHistoryBranchPreview {
        let reply = try await call("session/preview-deepseek-branches", params: ["data": deepSeekHistoryPayload(data)])
        return try JSONDecoder().decode(DSHDeepSeekHistoryBranchPreview.self, from: JSONEncoder().encode(reply))
    }

    /// Imports only the alternate branches the user selected from the preview of this same ZIP.
    public func importDeepSeekHistoryBranches(
        from data: Data, preview: DSHDeepSeekHistoryBranchPreview, selecting selections: [DSHDeepSeekHistoryBranchSelection]
    ) async throws -> DSHDeepSeekHistoryImportResult {
        let reply = try await call("session/import-deepseek-branches", params: [
            "data": deepSeekHistoryPayload(data), "sourceDigest": .string(preview.sourceDigest),
            "selections": JSONDecoder().decode(DSHValue.self, from: JSONEncoder().encode(selections)),
        ])
        return try JSONDecoder().decode(DSHDeepSeekHistoryImportResult.self, from: JSONEncoder().encode(reply))
    }

    private func deepSeekHistoryPayload(_ data: Data) throws -> DSHValue {
        guard !data.isEmpty else { throw DSHDeepSeekHistoryImportError.emptyExport }
        guard data.count <= 10 * 1024 * 1024 else { throw DSHDeepSeekHistoryImportError.exportTooLarge }
        return .string(data.base64EncodedString())
    }

    public func reply(to requestID: DSHValue, result: DSHValue) async throws {
        try await call("host/reply", params: ["requestId": requestID, "result": result])
    }

    public func approve(requestID: DSHValue, decision: DSHApproval) async throws {
        try await reply(to: requestID, result: .object(["outcome": .string(decision.rawValue)]))
    }

    public func completeTool(requestID: DSHValue, result: DSHHostToolResult) async throws {
        try await reply(to: requestID, result: .object([
            "text": .string(result.text), "isError": .bool(result.isError)
        ]))
    }

    private func request(path: String, timeout: TimeInterval) -> URLRequest {
        let url = path.split(separator: "/").reduce(endpoint) { $0.appendingPathComponent(String($1)) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private static func check(_ response: URLResponse) throws {
        guard let response = response as? HTTPURLResponse else { throw DSHTransportError.unexpectedResponse }
        guard (200...299).contains(response.statusCode) else { throw DSHTransportError.httpStatus(response.statusCode) }
    }
}

private struct RPCReply: Decodable {
    let id: String
    let result: DSHValue?
    let error: DSHRPCError?
}

private final class LoopbackDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
