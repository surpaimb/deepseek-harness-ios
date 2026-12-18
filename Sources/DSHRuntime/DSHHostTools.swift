import Foundation

public struct DSHHostToolResult: Sendable {
    public let text: String
    public let isError: Bool

    public init(text: String, isError: Bool = false) {
        self.text = text
        self.isError = isError
    }
}

public struct DSHHostTool: Sendable {
    public typealias Handler = @MainActor @Sendable (DSHValue) async throws -> DSHHostToolResult

    public let name: String
    public let description: String
    public let parameters: [String: DSHValue]
    fileprivate let handler: Handler

    public init(
        name: String, description: String, parameters: [String: DSHValue], handler: @escaping Handler
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.handler = handler
    }

    var definition: DSHValue {
        .object(["name": .string(name), "description": .string(description), "parameters": .object(parameters)])
    }
}

/// Retain one dispatcher with its initialized client and feed it the authenticated event stream.
@MainActor
public final class DSHHostToolDispatcher {
    public let tools: [DSHHostTool]
    private var managed: ManagedRegistration?
    private var replacingManaged = false
    private var tasks: [String: Task<Void, Never>] = [:]
    private var unsent: [String: DSHHostToolResult] = [:]
    private var settled: Set<String> = []

    public init(tools: [DSHHostTool]) {
        self.tools = tools
    }

    /// Replaces the host-managed tools on this initialized client without changing the original tools or sessions.
    /// Feed events for this client only to this dispatcher, including during the replacement.
    public func replaceManagedTools(_ tools: [DSHHostTool], client: DSHClient) async throws {
        guard !replacingManaged else { throw ManagedUpdateInProgress() }
        replacingManaged = true
        defer { replacingManaged = false }
        let current = try await client.call("runtime/managed-host-tools/status")
        guard let expected = current["revision"], expected == .null || expected.string != nil else {
            throw DSHTransportError.unexpectedResponse
        }
        let previous = managed
        let next = ManagedRegistration(revision: UUID().uuidString.lowercased(), tools: tools)
        managed = next
        do {
            let response = try await client.call("runtime/managed-host-tools/replace", params: [
                "expectedRevision": expected, "revision": .string(next.revision), "tools": .array(tools.map(\.definition)),
            ])
            guard response["revision"]?.string == next.revision else { throw DSHTransportError.unexpectedResponse }
        } catch let rejection as DSHRPCError {
            managed = previous
            throw rejection
        }
        // A transport failure may have lost the acknowledgement. Only the candidate revision can run until retried.
    }

    private struct ManagedRegistration {
        let revision: String
        let tools: [DSHHostTool]
    }

    private struct ManagedUpdateInProgress: LocalizedError {
        var errorDescription: String? { "A managed tool update is already in progress." }
    }

    @discardableResult
    public func handle(_ message: DSHMessage, client: DSHClient) -> Bool {
        if message.method == "tool.cancelled", let id = message.params?["requestId"]?.string {
            settle(id)
            return true
        }
        guard message.method == "tool/execute",
              let id = message.id?.string, let tool = message.params?["toolName"]?.string else {
            return false
        }
        guard !settled.contains(id), tasks[id] == nil else { return true }
        let revision = message.params?["revision"]
        let input = message.params?["input"] ?? .null
        tasks[id] = Task { [weak self] in
            guard let self else { return }
            defer { tasks[id] = nil }
            guard !Task.isCancelled else { return }
            let result: DSHHostToolResult
            if let previous = unsent[id] {
                result = previous
            } else if let handler = handler(for: tool, revision: revision) {
                do { result = try await handler(input) }
                catch {
                    if Task.isCancelled { return }
                    result = .init(text: "The host could not complete the tool request.", isError: true)
                }
            } else {
                result = .init(text: "The host has no registration for this tool.", isError: true)
            }
            guard !Task.isCancelled else { return }
            unsent[id] = result
            do {
                try await client.completeTool(requestID: .string(id), result: result)
                unsent[id] = nil
                settled.insert(id)
            } catch is DSHRPCError {
                unsent[id] = nil
                settled.insert(id)
            } catch {
                // An authenticated stream reconnection replays the pending request.
            }
        }
        return true
    }

    private func handler(for name: String, revision: DSHValue?) -> DSHHostTool.Handler? {
        guard let revision else { return tools.first { $0.name == name }?.handler }
        guard let managed, revision.string == managed.revision else { return nil }
        return managed.tools.first { $0.name == name }?.handler
    }

    private func settle(_ id: String) {
        tasks.removeValue(forKey: id)?.cancel()
        unsent[id] = nil
        settled.insert(id)
    }
}
