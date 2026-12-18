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
    private var candidateManaged: ManagedRegistration?
    private var retiredManaged: ManagedRegistration?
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
        try await replaceManagedTools(tools) { method, parameters in
            try await client.call(method, params: parameters)
        }
    }

    func replaceManagedTools(
        _ tools: [DSHHostTool], call: (String, [String: DSHValue]) async throws -> DSHValue
    ) async throws {
        guard !replacingManaged else { throw ManagedUpdateInProgress() }
        replacingManaged = true
        defer { replacingManaged = false }
        let current = try await call("runtime/managed-host-tools/status", [:])
        guard let expected = current["revision"], expected == .null || expected.string != nil else {
            throw DSHTransportError.unexpectedResponse
        }
        setManaged(expected.string.flatMap { managedRegistration(for: $0) })
        candidateManaged = nil
        let next = ManagedRegistration(revision: UUID().uuidString.lowercased(), tools: tools)
        candidateManaged = next
        do {
            let response = try await call("runtime/managed-host-tools/replace", [
                "expectedRevision": expected, "revision": .string(next.revision), "tools": .array(tools.map(\.definition)),
            ])
            guard response["revision"]?.string == next.revision else { throw DSHTransportError.unexpectedResponse }
            setManaged(next)
            candidateManaged = nil
        } catch let rejection as DSHRPCError {
            candidateManaged = nil
            throw rejection
        }
        // On a transport error, keep both possible revisions until the next status response.
    }

    private func setManaged(_ registration: ManagedRegistration?) {
        guard registration?.revision != managed?.revision else { return }
        // An execution issued just before the switch can arrive after the HTTP acknowledgement.
        retiredManaged = managed
        managed = registration
    }

    private func managedRegistration(for revision: String) -> ManagedRegistration? {
        if managed?.revision == revision { return managed }
        if candidateManaged?.revision == revision { return candidateManaged }
        if retiredManaged?.revision == revision { return retiredManaged }
        return nil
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
        handle(message) { id, result in try await client.completeTool(requestID: .string(id), result: result) }
    }

    @discardableResult
    func handle(
        _ message: DSHMessage, complete: @escaping @MainActor (String, DSHHostToolResult) async throws -> Void
    ) -> Bool {
        if message.method == "tool.cancelled", let id = message.params?["requestId"]?.string {
            settle(id)
            return true
        }
        guard message.method == "tool/execute",
              let id = message.id?.string, let tool = message.params?["toolName"]?.string else {
            return false
        }
        guard !settled.contains(id), tasks[id] == nil else { return true }
        let handler = handler(for: tool, revision: message.params?["revision"])
        let input = message.params?["input"] ?? .null
        tasks[id] = Task { [weak self] in
            guard let self else { return }
            defer { tasks[id] = nil }
            guard !Task.isCancelled else { return }
            let result: DSHHostToolResult
            if let previous = unsent[id] {
                result = previous
            } else if let handler {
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
                try await complete(id, result)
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
        guard let revision = revision.string else { return nil }
        return managedRegistration(for: revision)?.tools.first { $0.name == name }?.handler
    }

    private func settle(_ id: String) {
        tasks.removeValue(forKey: id)?.cancel()
        unsent[id] = nil
        settled.insert(id)
    }
}
