import Foundation

public enum DSHMCPToolLoading: String, Sendable {
    case eager
    case onDemand = "on-demand"

    func declaration(_ fields: [String: DSHValue]) -> DSHValue {
        guard self == .onDemand else { return .object(fields) }
        var fields = fields
        fields["_meta"] = .object(["com.deepseek.dsh-ios/toolLoading": .string(rawValue)])
        return .object(fields)
    }
}

public struct DSHBundledMCPProgram: Decodable, Sendable, Identifiable, Equatable {
    public let id: String
    public let title: String
    public let approved: Bool

    /// Builds a standard ACP stdio declaration for the bundled program, with no path, environment or argument overrides.
    public func acpMCPServer(named name: String? = nil) -> DSHValue {
        acpMCPServer(named: name, toolLoading: .eager)
    }

    /// Selects when this session exposes tools from the approved bundled program.
    public func acpMCPServer(named name: String? = nil, toolLoading: DSHMCPToolLoading) -> DSHValue {
        toolLoading.declaration(["name": .string(name ?? id), "command": .string("/dsh-bundled-mcp/\(id)"),
                                 "args": .array([]), "env": .array([])])
    }
}

public enum DSHMCPConfigurationFormat: String, Sendable {
    case codex
    case claudeCode
}

public enum DSHMCPConfigurationError: LocalizedError, Sendable {
    case configurationTooLarge
    case invalidEncoding

    public var errorDescription: String? {
        switch self {
        case .configurationTooLarge: return "Select an MCP configuration of at most 2 MiB."
        case .invalidEncoding: return "The MCP configuration must be UTF-8 text."
        }
    }
}

public struct DSHMCPConfigurationCandidate: Decodable, Sendable, Equatable {
    public enum Status: String, Decodable, Sendable {
        case available, disabled, desktopProcess, externalEnvironment, unsupportedTransport
        case invalidEntry, invalidEndpoint, urlRequiresManualConfiguration
    }

    public let name: String
    public let project: String?
    public let status: Status
    public let endpoint: URL?

    /// Builds a Streamable HTTP ACP declaration. First approve its endpoint through the host allowlist.
    public func acpMCPServer() -> DSHValue? {
        acpMCPServer(toolLoading: .eager)
    }

    /// Selects when this session exposes tools from the approved HTTPS endpoint.
    public func acpMCPServer(toolLoading: DSHMCPToolLoading) -> DSHValue? {
        guard status == .available, let endpoint else { return nil }
        return toolLoading.declaration([
            "type": .string("http"), "name": .string(name), "url": .string(endpoint.absoluteString),
            "headers": .array([]),
        ])
    }
}

public extension DSHClient {
    /// Inspects a user-selected desktop configuration in the local runtime before any endpoint is approved.
    func previewMCPConfiguration(
        from data: Data, format: DSHMCPConfigurationFormat
    ) async throws -> [DSHMCPConfigurationCandidate] {
        guard data.count <= 2 * 1024 * 1024 else { throw DSHMCPConfigurationError.configurationTooLarge }
        guard let contents = String(data: data, encoding: .utf8) else { throw DSHMCPConfigurationError.invalidEncoding }
        let result = try await call("runtime/acp-mcp/import/preview", params: [
            "format": .string(format.rawValue), "text": .string(contents),
        ])
        return try JSONDecoder().decode([DSHMCPConfigurationCandidate].self, from: JSONEncoder().encode(result))
    }

    /// Replaces the host-approved HTTPS MCP endpoints and closes the current ACP connection.
    /// Open ACP again and resume existing sessions with their currently approved servers.
    func updateACPMCPEndpoints(_ endpoints: [URL]) async throws {
        try await call("runtime/acp-mcp/update", params: [
            "endpoints": .array(endpoints.map { .string($0.absoluteString) }),
        ])
    }

    /// Returns reviewed stdio programs physically included in this App and their approval in this runtime scope.
    func bundledACPMCPPrograms() async throws -> [DSHBundledMCPProgram] {
        let result = try await call("runtime/acp-mcp/bundled/info")
        guard let programs = result["programs"], programs.array != nil else { throw DSHTransportError.unexpectedResponse }
        return try JSONDecoder().decode([DSHBundledMCPProgram].self, from: JSONEncoder().encode(programs))
    }

    /// Sets the program IDs explicitly approved by the host and closes the current ACP connection.
    func updateBundledACPMCPPrograms(_ ids: [String]) async throws {
        try await call("runtime/acp-mcp/bundled/update", params: ["ids": .array(ids.map(DSHValue.string))])
    }
}
