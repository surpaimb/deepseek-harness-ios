import Foundation

public struct DSHExecutionCapabilities: Decodable, Sendable {
    public let nodeVersion: String
    public let bundledNodePrograms: [String]?
    public let shellCommands: [String]
    public let terminalCommands: [String]
    public let workspaceTools: [String]
}

public extension DSHClient {
    func executionCapabilities() async throws -> DSHExecutionCapabilities {
        let result = try await call("runtime/execution-capabilities")
        return try JSONDecoder().decode(DSHExecutionCapabilities.self, from: JSONEncoder().encode(result))
    }
}
