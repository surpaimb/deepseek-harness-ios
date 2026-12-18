import Foundation

public struct DSHBundledMCPProgram: Decodable, Sendable, Identifiable, Equatable {
    public let id: String
    public let title: String
    public let approved: Bool

    /// Builds a standard ACP stdio declaration for the bundled program, with no path, environment or argument overrides.
    public func acpMCPServer(named name: String? = nil) -> DSHValue {
        .object(["name": .string(name ?? id), "command": .string("/dsh-bundled-mcp/\(id)"),
                 "args": .array([]), "env": .array([])])
    }
}

public extension DSHClient {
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
