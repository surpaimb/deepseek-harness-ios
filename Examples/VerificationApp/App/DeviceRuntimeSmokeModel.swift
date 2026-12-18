#if DEBUG && os(iOS)
#if DSH_DISTRIBUTION_SMOKE
import DSHLocalRuntime
#else
import DSHRuntime
#endif
import Foundation
import Network

/// Synthetic OpenAI-compatible endpoint for fixed smoke prompts on device loopback.
final class DeviceRuntimeSmokeModel: @unchecked Sendable {
    enum Turn: String, CaseIterable, Sendable {
        case denied, approved, cancelled, resumed, historyResumed, timeline, sideResumed, interrupted, continued
        case mcpDenied, mcpApproved, mcpRevoked, mcpResumed

        var prompt: String {
            if self == .continued {
                return "Continue the interrupted work. Check the results of any operations that were in progress before repeating them."
            }
            return "DSH device runtime smoke: \(rawValue)"
        }
        var callID: String { "call_device_\(rawValue)" }
        var chunks: [String] { ["Device runtime smoke ", "\(rawValue) verified."] }
        var reply: String { chunks.joined() }

        var callsMCP: Bool { self == .mcpDenied || self == .mcpApproved || self == .mcpRevoked }
    }

    static let toolName = "host_device_smoke_read"
    static let path = "nested/marker.txt"
    static let marker = "DSH device workspace fixture\n"
    static let timelineTitle = "Review the synthetic workspace"
    static let mcpTool = "mcp__fixture__count_text"
    private static let modelName = "dsh-device-loopback-fixture"
    private static let headerLimit = 16 * 1024
    private static let bodyLimit = 1024 * 1024

    private enum Failure: Error {
        case listenerUnavailable, malformedRequest, unexpectedConversation
    }

    private struct RequestHead {
        let bodyStart: Data.Index
        let bodyLength: Int
    }

    private let token = UUID().uuidString
    private let listener: NWListener
    private let tool: String
    // Listener state, connections, and continuations are only accessed on this queue.
    private let queue = DispatchQueue(label: "dev.dshruntime.device-smoke-model")
    private var startup: CheckedContinuation<DSHModelConfiguration, Error>?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var accepted = 0

    init(tool: String = DeviceRuntimeSmokeModel.toolName) throws {
        self.tool = tool
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> DSHModelConfiguration {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                self.startup = continuation
                self.listener.stateUpdateHandler = { [weak self] state in self?.listenerState(state) }
                self.listener.newConnectionHandler = { [weak self] connection in
                    guard let self else { connection.cancel(); return }
                    self.accept(connection)
                }
                self.listener.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                    guard let self, self.startup != nil else { return }
                    self.listener.cancel()
                    self.failStartup()
                }
            }
        }
    }

    func close() {
        queue.async {
            self.listener.cancel()
            self.failStartup()
            for connection in self.connections.values { connection.cancel() }
            self.connections.removeAll()
        }
    }

    private func listenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            guard let port = listener.port, let endpoint = URL(string: "http://127.0.0.1:\(port.rawValue)/v1") else {
                failStartup()
                return
            }
            startup?.resume(returning: .init(provider: "openai-compatible", model: Self.modelName, baseURL: endpoint, apiKey: token))
            startup = nil
        case .failed, .cancelled: failStartup()
        default: break
        }
    }

    private func failStartup() {
        startup?.resume(throwing: Failure.listenerUnavailable)
        startup = nil
    }

    private func accept(_ connection: NWConnection) {
        guard accepted < 8 else { connection.cancel(); return }
        accepted += 1
        connections[ObjectIdentifier(connection)] = connection
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 8) { [weak self, weak connection] in
            guard let self, let connection, self.connections[ObjectIdentifier(connection)] != nil else { return }
            self.finish(connection)
        }
        receive(connection, buffer: Data(), head: nil)
    }

    private func receive(_ connection: NWConnection, buffer: Data, head: RequestHead?) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] chunk, _, ended, error in
            guard let self, self.connections[ObjectIdentifier(connection)] != nil else { return }
            if error != nil { self.finish(connection); return }
            var data = buffer
            if let chunk { data.append(chunk) }
            do {
                let head = try head ?? self.parseHead(data)
                if let head, data.count >= head.bodyStart + head.bodyLength {
                    guard data.count == head.bodyStart + head.bodyLength else { throw Failure.malformedRequest }
                    let body = data.subdata(in: head.bodyStart..<data.endIndex)
                    self.send(try Self.frames(body, tool: self.tool), to: connection)
                } else if ended {
                    throw Failure.malformedRequest
                } else {
                    self.receive(connection, buffer: data, head: head)
                }
            } catch {
                connection.send(content: Data("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                                contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    self.finishAfterDelivery(connection)
                })
            }
        }
    }

    private func parseHead(_ data: Data) throws -> RequestHead? {
        guard let separator = data.range(of: Data("\r\n\r\n".utf8)) else {
            if data.count > Self.headerLimit { throw Failure.malformedRequest }
            return nil
        }
        guard separator.lowerBound <= Self.headerLimit,
              let text = String(data: data.prefix(separator.lowerBound), encoding: .ascii) else { throw Failure.malformedRequest }
        let lines = text.components(separatedBy: "\r\n")
        guard lines.first == "POST /v1/chat/completions HTTP/1.1" else { throw Failure.malformedRequest }
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2,
                  fields.updateValue(parts[1].trimmingCharacters(in: .whitespaces), forKey: parts[0].lowercased()) == nil else {
                throw Failure.malformedRequest
            }
        }
        guard fields["authorization"] == "Bearer \(token)", fields["transfer-encoding"] == nil,
              let length = fields["content-length"].flatMap(Int.init), (1...Self.bodyLimit).contains(length) else {
            throw Failure.malformedRequest
        }
        return RequestHead(bodyStart: separator.upperBound, bodyLength: length)
    }

    private static func text(from content: DSHValue?) -> String {
        content?.string ?? content?.array?.compactMap { $0["text"]?.string }.joined() ?? ""
    }

    static func hasMCPWorkerResult(_ text: String) -> Bool {
        guard let output = try? JSONDecoder().decode(DSHValue.self, from: Data(text.utf8)) else { return false }
        return output["lines"]?.integer == 2 && output["words"]?.integer == 3 &&
            output["codePoints"]?.integer == 11 && output["bytes"]?.integer == 15
    }

    private static func frames(_ body: Data, tool: String) throws -> [Data] {
        let request = try JSONDecoder().decode(DSHValue.self, from: body)
        guard request["model"]?.string == modelName, request["stream"] == .bool(true),
              let messages = request["messages"]?.array,
              let index = messages.lastIndex(where: { message in
                  message["role"]?.string == "user" && Turn.allCases.contains { text(from: message["content"]) == $0.prompt }
              }), let turn = Turn.allCases.first(where: { text(from: messages[index]["content"]) == $0.prompt }) else {
            throw Failure.unexpectedConversation
        }
        let toolResult = messages.dropFirst(index + 1).last(where: { $0["role"]?.string == "tool" })
        if turn == .historyResumed {
            let history = messages[..<index].compactMap { text(from: $0["content"]) }.joined(separator: "\n")
            guard toolResult == nil, history.contains("Which synthetic city did we save?"),
                  history.contains("The selected city is Amber Bay."),
                  !history.contains("The alternate city is Cedar Hill.") else {
                throw Failure.unexpectedConversation
            }
        } else if turn == .resumed {
            let priorReplies = messages[..<index].filter { $0["role"]?.string == "assistant" }.map { text(from: $0["content"]) }
            guard toolResult == nil, priorReplies.contains(Turn.denied.reply), priorReplies.contains(Turn.approved.reply) else {
                throw Failure.unexpectedConversation
            }
        } else if turn == .sideResumed {
            let previous = messages[..<index].compactMap { text(from: $0["content"]) }
            guard toolResult == nil, previous.contains(Turn.timeline.prompt), previous.contains(Turn.timeline.reply) else {
                throw Failure.unexpectedConversation
            }
        } else if turn == .continued {
            let previous = messages[..<index].compactMap { text(from: $0["content"]) }
            guard toolResult == nil, previous.contains(Turn.interrupted.prompt),
                  !previous.contains(where: { $0.contains(marker) }) else { throw Failure.unexpectedConversation }
        } else if turn == .mcpResumed {
            let previous = messages[..<index].map { text(from: $0["content"]) }
            guard toolResult == nil, previous.contains(Turn.mcpApproved.reply),
                  request["tools"]?.array?.contains(where: { $0["function"]?["name"]?.string == mcpTool }) != true else {
                throw Failure.unexpectedConversation
            }
        } else if let toolResult {
            let result = text(from: toolResult["content"])
            guard toolResult["tool_call_id"]?.string == turn.callID else { throw Failure.unexpectedConversation }
            if turn == .approved {
                guard result.contains(marker) else { throw Failure.unexpectedConversation }
            } else if turn == .timeline {
                guard !result.isEmpty else { throw Failure.unexpectedConversation }
            } else if turn == .mcpApproved {
                guard hasMCPWorkerResult(result) else { throw Failure.unexpectedConversation }
            } else if turn == .mcpDenied {
                guard !hasMCPWorkerResult(result), ["reject", "deni"].contains(where: result.lowercased().contains) else {
                    throw Failure.unexpectedConversation
                }
            } else if turn == .mcpRevoked {
                throw Failure.unexpectedConversation
            } else {
                guard !result.contains(marker),
                      tool != toolName || ["reject", "deni"].contains(where: result.lowercased().contains) else {
                    throw Failure.unexpectedConversation
                }
            }
        } else {
            let name = turn == .timeline ? "timeline_tree" : turn.callsMCP ? mcpTool : tool
            guard request["tools"]?.array?.contains(where: { $0["function"]?["name"]?.string == name }) == true else {
                throw Failure.unexpectedConversation
            }
            let input: [String: String]
            if turn == .timeline {
                input = ["action": "start", "title": timelineTitle]
            } else if turn.callsMCP {
                input = ["text": "hello 世界\nhi"]
            } else {
                input = ["path": path]
            }
            let arguments = String(decoding: try JSONEncoder().encode(input), as: UTF8.self)
            let call: [String: DSHValue] = ["index": .integer(0), "id": .string(turn.callID), "type": .string("function"),
                                            "function": .object(["name": .string(name), "arguments": .string(arguments)])]
            return [try frame(["role": .string("assistant"), "tool_calls": .array([.object(call)])]),
                    try frame([:], finish: "tool_calls"), endFrame]
        }
        return [try frame(["role": .string("assistant"), "content": .string(turn.chunks[0])]),
                try frame(["content": .string(turn.chunks[1])]), try frame([:], finish: "stop"), endFrame]
    }

    private static let endFrame = Data("data: [DONE]\n\n".utf8)

    private static func frame(_ delta: [String: DSHValue], finish: String? = nil) throws -> Data {
        let packet: [String: DSHValue] = ["id": .string("chatcmpl-device-runtime"), "object": .string("chat.completion.chunk"),
                                          "created": .integer(1), "model": .string(modelName),
                                          "choices": .array([.object(["index": .integer(0), "delta": .object(delta),
                                                                       "finish_reason": finish.map(DSHValue.string) ?? .null])])]
        var data = Data("data: ".utf8)
        data.append(try JSONEncoder().encode(packet))
        data.append(contentsOf: [10, 10])
        return data
    }

    private func send(_ frames: [Data], to connection: NWConnection) {
        let length = frames.reduce(0) { $0 + $1.count }
        let headers = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(length)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(headers.utf8), completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error == nil { self.sendFrame(0, frames: frames, to: connection) }
            else { self.finish(connection) }
        })
    }

    private func sendFrame(_ index: Int, frames: [Data], to connection: NWConnection) {
        guard connections[ObjectIdentifier(connection)] != nil else { return }
        let last = index == frames.count - 1
        connection.send(content: frames[index], contentContext: last ? .finalMessage : .defaultMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil { self.finish(connection) }
            else if last { self.finishAfterDelivery(connection) }
            else {
                self.queue.asyncAfter(deadline: .now() + .milliseconds(55)) { [weak self] in
                    self?.sendFrame(index + 1, frames: frames, to: connection)
                }
            }
        })
    }

    private func finishAfterDelivery(_ connection: NWConnection) {
        // A final message closes gracefully; do not cancel its TCP output before the peer receives the bytes.
        queue.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in self?.finish(connection) }
    }

    private func finish(_ connection: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        connection.cancel()
    }
}
#endif
