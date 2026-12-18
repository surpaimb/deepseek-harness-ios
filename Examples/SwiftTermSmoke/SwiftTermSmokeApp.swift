import DSHRuntime
import DSHSwiftTermTerminal
import SwiftUI

@main
@MainActor
struct SwiftTermSmokeApp: App {
    @State private var runtime: DSHEmbeddedRuntime?
    @State private var controller: DSHWorkspaceTerminalController?
    @State private var status = "Starting DSH"
    @State private var started = false

    var body: some Scene {
        WindowGroup {
            VStack(alignment: .leading, spacing: 0) {
                Text(status).font(.footnote).padding([.top, .horizontal])
                if let controller {
                    DSHWorkspaceTerminalView(controller: controller, workspaceFiles: ["welcome.txt"])
                }
            }
            .task { await start() }
        }
    }

    private struct Report: Encodable {
        let passed: Bool
        let checks: [String: Bool]
        var error: String? = nil
    }

    private func start() async {
        guard !started else { return }
        started = true
        let id = ProcessInfo.processInfo.environment["DSH_SWIFTTERM_SMOKE_RUN"].flatMap(UUID.init(uuidString:))
        let report: Report
        do {
            let suffix = id?.uuidString.lowercased() ?? "demo"
            let workspace = try DSHWorkspace(id: "swiftterm-\(suffix)")
            try await workspace.write(Data("Workspace terminal fixture\n".utf8), to: "welcome.txt", replaceExisting: true)
            try await workspace.write(Data("Unselected fixture".utf8), to: "hidden.txt", replaceExisting: true)
            let runtime = DSHEmbeddedRuntime(
                engineScript: Bundle.main.bundleURL.appendingPathComponent("Engine/main.mjs"),
                dataDirectory: URL.temporaryDirectory.appendingPathComponent("SwiftTerm-\(suffix)"),
                nodeEntry: { argc, argv in node_start(argc, argv) }
            )
            self.runtime = runtime
            let client = try await runtime.activateScope(.init(
                id: "swiftterm-\(suffix)", workspace: workspace.rootURL,
                model: .init(provider: "openai-compatible", model: "terminal-fixture",
                             baseURL: URL(string: "http://127.0.0.1:9/v1"), apiKey: "local-terminal-fixture")
            ))
            let terminal = DSHWorkspaceTerminalController(client: client)
            try await terminal.loadCommands()
            controller = terminal
            guard id != nil else {
                status = "Workspace terminal"
                return
            }
            // Give the hosted TerminalView its actual iPad bounds before reading its buffer.
            try await Task.sleep(for: .milliseconds(150))
            let checks = try await verify(terminal)
            report = Report(passed: checks.values.allSatisfy { $0 }, checks: checks)
        } catch {
            report = Report(passed: false, checks: [:], error: error.localizedDescription)
        }
        status = report.passed ? "Terminal checks passed" : report.error ?? "Terminal checks failed"
        guard let id else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            try encoder.encode(report).write(to: URL.documentsDirectory.appendingPathComponent("swiftterm-\(id).json"),
                                             options: .atomic)
        } catch {
            status = error.localizedDescription
        }
    }

    private func verify(_ terminal: DSHWorkspaceTerminalController) async throws -> [String: Bool] {
        let literal = "本机终端 $(literal) | ;"
        let echoed = try await terminal.run(.init(command: "printf", arguments: ["%s\\n", literal]))
        let consoleHasLiteral = terminal.visibleText.contains("[stdout]") && terminal.visibleText.contains(literal)
        let selected = try await terminal.run(.init(command: "cat", arguments: ["welcome.txt"], workspaceFiles: ["welcome.txt"]))
        let unselected = try await terminal.run(.init(command: "cat", arguments: ["hidden.txt"], workspaceFiles: ["welcome.txt"]))
        let typed = try await terminal.run(.init(command: "cat", stdin: "Submitted stdin\n"))
        let control = "text\u{1b}[2J visible"
        let escaped = try await terminal.run(.init(command: "cat", stdin: control))
        let printableControl = terminal.visibleText.contains("text\\u{1B}[2J visible")
        let invalid = try await terminal.run(.init(command: "node", arguments: ["yaml-to-json"], stdin: "key: [missing"))
        let renderedError = terminal.visibleText.contains("[stderr]") && terminal.visibleText.contains("[Exit 1]")

        var unavailable = false
        do {
            _ = try await terminal.run(.init(command: "curl", arguments: ["http://127.0.0.1:9"]))
        } catch DSHWorkspaceTerminalError.commandUnavailable {
            unavailable = true
        }

        let sleeping = Task { try await terminal.run(.init(command: "sleep", arguments: ["3"])) }
        try await Task.sleep(for: .milliseconds(200))
        var busy = false
        do {
            _ = try await terminal.run(.init(command: "echo", arguments: ["must not run"]))
        } catch DSHWorkspaceTerminalError.busy {
            busy = true
        }
        let stopped = try await terminal.cancel()
        let cancelled = try await sleeping.value
        let renderedStop = terminal.visibleText.contains("[Stopped]")
        let timedOut = try await terminal.run(.init(command: "sleep", arguments: ["2"], timeoutMilliseconds: 100))
        let followUp = try await terminal.run(.init(command: "git", arguments: ["--version"]))
        return [
            "runtimeAllowlist": terminal.commands.contains("git") && unavailable,
            "literalArgumentsAndRenderedUTF8": echoed.stdout == literal + "\n" && consoleHasLiteral,
            "selectedWorkspaceFile": selected.stdout == "Workspace terminal fixture\n" &&
                unselected.exitCode != 0 && !unselected.stdout.contains("Unselected fixture"),
            "explicitStandardInput": typed.stdout == "Submitted stdin\n",
            "controlBytesAreText": escaped.stdout == control && printableControl,
            "stderrAndExitRendered": invalid.exitCode == 1 && !invalid.stderr.isEmpty && renderedError,
            "realCancel": busy && stopped && cancelled.cancelled && !cancelled.timedOut && renderedStop,
            "deadline": timedOut.timedOut && !timedOut.cancelled,
            "sameTerminalAfterStop": followUp.exitCode == 0 && followUp.stdout.contains("isomorphic-git") &&
                terminal.visibleText.contains("isomorphic-git"),
        ]
    }
}
