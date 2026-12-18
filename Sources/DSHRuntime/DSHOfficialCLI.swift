import Foundation

public enum DSHCLIDiagnostic: String, Sendable {
    case version
    case help
    case headlessDefaults
}

public enum DSHHeadlessOutputFormat: String, Codable, Sendable {
    case text
    case json
}

public struct DSHHeadlessResult: Decodable, Sendable {
    public let sessionId: String
    public let format: DSHHeadlessOutputFormat
    public let exitCode: Int
    public let stdout: String
    public let stderr: String
}

public extension DSHClient {
    func officialCLIDiagnosticsAvailable() async throws -> Bool {
        let value = try await call("official-cli/info")
        guard case .bool(let available)? = value["available"] else { throw DSHTransportError.unexpectedResponse }
        return available
    }

    /// Reads a fixed upstream diagnostic in an isolated Worker, with no argument or profile access.
    func readOfficialCLIDiagnostic(_ diagnostic: DSHCLIDiagnostic) async throws -> String {
        let value = try await call("official-cli/run", params: ["mode": .string(diagnostic.rawValue)])
        guard let output = value["output"]?.string else { throw DSHTransportError.unexpectedResponse }
        return output
    }

    func officialHeadlessAvailable() async throws -> Bool {
        let value = try await call("official-cli/headless/info")
        guard case .bool(let available)? = value["available"] else { throw DSHTransportError.unexpectedResponse }
        return available
    }

    /// Creates a one-shot session so the host can show its events and approvals before sending a task.
    func prepareOfficialHeadlessSession() async throws -> String {
        let value = try await call("official-cli/headless/prepare")
        guard let id = value["sessionId"]?.string else { throw DSHTransportError.unexpectedResponse }
        return id
    }

    /// Runs one official headless task. Use the normal event stream for approvals and `cancel(sessionID:)` to stop it.
    func runOfficialHeadless(_ task: String, sessionID: String, format: DSHHeadlessOutputFormat = .text) async throws -> DSHHeadlessResult {
        let value = try await call("official-cli/headless/run", params: [
            "sessionId": .string(sessionID), "task": .string(task), "format": .string(format.rawValue),
        ])
        let result = try JSONDecoder().decode(DSHHeadlessResult.self, from: JSONEncoder().encode(value))
        guard result.sessionId == sessionID, result.format == format else { throw DSHTransportError.unexpectedResponse }
        return result
    }
}
