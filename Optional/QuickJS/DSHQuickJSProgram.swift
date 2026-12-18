import DSHRuntime
import Foundation
#if canImport(DSHQuickJSNative)
import DSHQuickJSNative
#endif

public struct DSHQuickJSProgram: Sendable {
    public struct Result: Codable, Sendable {
        public enum Status: String, Codable, Sendable {
            case completed, timedOut, cancelled, invalidInput, busy, unavailable, failed
        }
        public let status: Status
        public let stdout: String
        public let stdoutTruncated: Bool
    }

    public enum SelectionError: Error { case invalidUTF8 }

    private let source: String

    public init(source: String) {
        self.source = source
    }

    /// Reads a host-selected path once, using the workspace's existing file boundary.
    public init(selectedPath: String, from workspace: DSHWorkspace) async throws {
        let data = try await workspace.read(selectedPath, maxBytes: 64 * 1024)
        guard let source = String(data: data, encoding: .utf8) else { throw SelectionError.invalidUTF8 }
        self.init(source: source)
    }

    public func run(input: String, timeout: TimeInterval = 2) async throws -> Result {
        let cancellation = Cancellation()
        let source = self.source
        let reply = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: DSHRunQuickJS(source, input, timeout, cancellation.native))
                }
            }
        } onCancel: {
            cancellation.native.cancel()
        }
        try Task.checkCancellation()
        return try JSONDecoder().decode(Result.self, from: reply)
    }

    /// Binds the selected script and timeout. DSH supplies only text input after host approval.
    public func tool(name: String, description: String, timeout: TimeInterval = 2) -> DSHHostTool {
        DSHHostTool(name: name, description: description, parameters: Self.parameters) { input in
            try await toolResult(input, timeout: timeout)
        }
    }

    static let parameters: [String: DSHValue] = [
        "type": .string("object"),
        "properties": .object(["stdin": .object(["type": .string("string")])]),
        "required": .array([.string("stdin")]),
        "additionalProperties": .bool(false),
    ]

    func toolResult(_ input: DSHValue, timeout: TimeInterval = 2) async throws -> DSHHostToolResult {
        guard input.object?.count == 1, let stdin = input["stdin"]?.string else {
            return DSHHostToolResult(text: "Provide a string in stdin.", isError: true)
        }
        let result = try await run(input: stdin, timeout: timeout)
        let json = try JSONEncoder().encode(result)
        return DSHHostToolResult(text: String(decoding: json, as: UTF8.self), isError: result.status != .completed)
    }

    // DSHQuickJSRunControl exposes only its atomic cancellation flag across threads.
    private final class Cancellation: @unchecked Sendable {
        let native = DSHQuickJSRunControl()
    }
}
