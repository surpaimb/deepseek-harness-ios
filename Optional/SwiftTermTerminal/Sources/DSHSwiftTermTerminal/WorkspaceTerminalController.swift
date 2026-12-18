import DSHRuntime
import Foundation

#if os(iOS)
import SwiftTerm
import SwiftUI
import UIKit

public struct DSHWorkspaceTerminalInput: Sendable {
    public let command: String
    public let arguments: [String]
    public let stdin: String
    public let workspaceFiles: [String]
    public let timeoutMilliseconds: Int

    public init(command: String, arguments: [String] = [], stdin: String = "",
                workspaceFiles: [String] = [], timeoutMilliseconds: Int = 5_000) {
        self.command = command
        self.arguments = arguments
        self.stdin = stdin
        self.workspaceFiles = workspaceFiles
        self.timeoutMilliseconds = timeoutMilliseconds
    }
}

public struct DSHWorkspaceTerminalResult: Equatable, Sendable {
    public let stdout: String
    public let stderr: String
    public let exitCode: Int
    public let timedOut: Bool
    public let cancelled: Bool
    public let truncated: Bool

    fileprivate init(_ response: DSHValue) throws {
        guard let stdout = response["stdout"]?.string, let stderr = response["stderr"]?.string,
              let exitCode = response["exitCode"]?.integer,
              case .bool(let timedOut) = response["timedOut"], case .bool(let cancelled) = response["cancelled"] else {
            throw DSHTransportError.unexpectedResponse
        }
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
        self.timedOut = timedOut
        self.cancelled = cancelled
        self.truncated = response["truncated"] == .bool(true)
    }
}

public enum DSHWorkspaceTerminalError: LocalizedError, Sendable {
    case busy
    case commandUnavailable

    public var errorDescription: String? {
        switch self {
        case .busy: return "Wait for the current command to finish or stop it."
        case .commandUnavailable: return "This command is unavailable in the workspace terminal."
        }
    }
}

/// Retain one controller per terminal pane and current DSH account scope.
@MainActor
public final class DSHWorkspaceTerminalController: ObservableObject {
    @Published public private(set) var commands: [String] = []
    @Published public private(set) var status: String?
    @Published private var activeRun: String?
    private let client: DSHClient
    private let renderer: TranscriptRenderer

    public var isRunning: Bool { activeRun != nil }

    public init(client: DSHClient) {
        self.client = client
        let baseFont = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        renderer = TranscriptRenderer(frame: CGRect(x: 0, y: 0, width: 640, height: 360),
                                      font: UIFontMetrics(forTextStyle: .body).scaledFont(for: baseFont))
        renderer.nativeForegroundColor = .label
        renderer.nativeBackgroundColor = .secondarySystemBackground
        renderer.allowMouseReporting = false
        renderer.isAccessibilityElement = true
        renderer.accessibilityLabel = "Terminal output"
        renderer.accessibilityIdentifier = "dsh.workspaceTerminal.output"
    }

    public func loadCommands() async throws {
        commands = try await client.executionCapabilities().terminalCommands
    }

    /// Submit one allowlisted command with literal arguments and optional stdin.
    @discardableResult
    public func run(_ input: DSHWorkspaceTerminalInput) async throws -> DSHWorkspaceTerminalResult {
        guard activeRun == nil else { throw DSHWorkspaceTerminalError.busy }
        guard commands.contains(input.command) else { throw DSHWorkspaceTerminalError.commandUnavailable }
        let id = UUID().uuidString.lowercased()
        activeRun = id
        status = "Running"
        defer { activeRun = nil }
        append("$ " + ([input.command] + input.arguments.map { String(reflecting: $0) }).joined(separator: " "))

        do {
            let reply = try await client.call("terminal/run", params: [
                "runId": .string(id),
                "command": .string(input.command),
                "args": .array(input.arguments.map(DSHValue.string)),
                "stdin": .string(input.stdin),
                "workspaceFiles": .array(input.workspaceFiles.map(DSHValue.string)),
                "timeoutMs": .integer(input.timeoutMilliseconds),
            ])
            let result = try DSHWorkspaceTerminalResult(reply)
            if !result.stdout.isEmpty { append("[stdout]\n" + result.stdout) }
            if !result.stderr.isEmpty { append("[stderr]\n" + result.stderr) }
            if result.truncated { append("[DSH output clipped]") }
            let completion = result.cancelled ? "Stopped" : result.timedOut ? "Timed out" : "Exit \(result.exitCode)"
            status = completion
            append("[\(completion)]")
            return result
        } catch {
            status = "Command failed"
            append("[error] " + error.localizedDescription)
            throw error
        }
    }

    @discardableResult
    public func cancel() async throws -> Bool {
        guard let activeRun else { return false }
        let result = try await client.call("terminal/cancel", params: ["runId": .string(activeRun)])
        guard case .bool(let cancelled) = result["cancelled"] else { throw DSHTransportError.unexpectedResponse }
        return cancelled
    }

    /// The visible text from SwiftTerm's actual terminal buffer.
    public var visibleText: String {
        let terminal = renderer.getTerminal()
        return (0..<terminal.rows).compactMap {
            terminal.getLine(row: $0)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true)
        }.joined(separator: "\n")
    }

    fileprivate var transcriptView: UIView { renderer }

    private func append(_ text: String) {
        let plain = Self.displayText(text)
        renderer.feed(text: plain.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n")
        renderer.accessibilityValue = String(visibleText.suffix(4_096))
    }

    private static func displayText(_ text: String) -> String {
        let limit = 16_384
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let scalars = normalized.unicodeScalars.prefix(limit + 1)
        var plain = ""
        for scalar in scalars.prefix(limit) {
            switch scalar.value {
            case 9, 10:
                plain.unicodeScalars.append(scalar)
            case 0...31, 127...159, 0x061c, 0x200e...0x200f, 0x202a...0x202e, 0x2066...0x2069:
                plain += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            default:
                plain.unicodeScalars.append(scalar)
            }
        }
        if scalars.count > limit { plain += "\n[Display clipped]" }
        return plain
    }
}

private final class TranscriptRenderer: TerminalView {
    // Keyboard entry stays in the explicit SwiftUI form. No renderer delegate
    // forwards keystrokes, terminal replies, links or clipboard requests.
    override var canBecomeFirstResponder: Bool { false }
}

struct TerminalTranscript: UIViewRepresentable {
    let controller: DSHWorkspaceTerminalController

    func makeUIView(context: Context) -> UIView { controller.transcriptView }
    func updateUIView(_ uiView: UIView, context: Context) {}
}
#endif
