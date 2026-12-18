import DSHRuntime
import SwiftUI

@main
struct CPythonSmokeApp: App {
    @State private var summary = "Running CPython"

    var body: some Scene {
        WindowGroup {
            Text(summary)
                .padding()
                .task { await verify() }
        }
    }

    @MainActor
    private func verify() async {
        let runner = DSHBundledPython(module: "dsh_cpython_fixture")
        do {
            var report = try await runFixture(runner)
            if let test = environmentTest() {
                let packages = try await verifyOfflinePackages(runID: test.id)
                try await verifyApprovedTool(runner, packages: packages, port: test.port, runID: test.id)
                report["approvedTool"] = true
                report["devicePip"] = true
                report["devicePipIsolation"] = true
                report["approvedInstalledPackageTool"] = true
                try await packages.remove()
                try publish(report, id: test.id)
            }
            summary = "CPython verified"
        } catch {
            if let test = environmentTest() { try? publish(["error": String(describing: error)], id: test.id) }
            summary = "CPython verification failed"
        }
    }

    private func verifyOfflinePackages(runID: UUID) async throws -> DSHOfflinePythonPackages {
        let account = runID.uuidString
        let packages = try DSHOfflinePythonPackages(accountID: account, workspaceID: "artifact")
        let other = try DSHOfflinePythonPackages(accountID: account, workspaceID: "other")
        let before = try await packages.catalog()
        let generic = try await DSHBundledPython(module: "dsh_pip_offline").run(input: "", arguments: ["install", "arbitrary"])
        guard before.available, before.pipVersion == "26.2.2", before.name == "idna", before.version == "3.11",
              before.license == "BSD-3-Clause", !before.installed, generic.status == .moduleUnavailable else {
            throw VerificationFailure("Offline pip bundle, isolated scope, or guard failed")
        }
        let installed = try await packages.install()
        let reopened = try DSHOfflinePythonPackages(accountID: account, workspaceID: "artifact")
        let persisted = try await reopened.catalog()
        let isolated = try await other.catalog()
        let ascii = try await reopened.encodeDomain("例子.测试")
        guard installed.installed, persisted.installed, !isolated.installed, ascii == "xn--fsqu00a.xn--0zwm56d" else {
            throw VerificationFailure("The installed wheel did not persist, import or respect its private scope")
        }
        let removed = try await packages.remove()
        do {
            _ = try await packages.encodeDomain("例子.测试")
            throw VerificationFailure("Removal left the prior wheel import available")
        } catch DSHOfflinePythonPackages.Failure.invalidDomain {}
        let reinstalled = try await packages.install()
        guard !removed.installed, reinstalled.installed else { throw VerificationFailure("Offline pip remove or reinstall failed") }
        return reopened
    }

    private struct VerificationFailure: Error {
        let check: String
        init(_ check: String) { self.check = check }
    }

    private func runFixture(_ runner: DSHBundledPython) async throws -> [String: Any] {
        let result = try await runner.run(input: "本机本机验证")
        guard result.status == .exited, result.exitCode == 0, result.stderr == "python fixture stderr\n",
              var report = try JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any] else {
            throw VerificationFailure("Expected a JSON stdout result and separate stderr")
        }
        let limit = try await runner.run(input: "", arguments: ["bounded-output"])
        guard limit.status == .exited, limit.exitCode == 7, limit.stdoutTruncated, limit.stderrTruncated,
              limit.stdout.utf8.count <= 8192, limit.stderr.utf8.count <= 8192 else {
            throw VerificationFailure("Expected bounded independent UTF-8 streams and exit status")
        }
        let deadline = try await runner.run(input: "", arguments: ["deadline"], timeout: 0.15)
        guard deadline.status == .timedOut else { throw VerificationFailure("Python deadline did not interrupt execution") }
        let invocation = Task { try await runner.run(input: "", arguments: ["deadline"]) }
        try await Task.sleep(for: .milliseconds(150))
        invocation.cancel()
        do {
            _ = try await invocation.value
            throw VerificationFailure("Python cancellation returned a result")
        } catch is CancellationError {}
        let recovery = try await runner.run(input: "后续")
        guard recovery.status == .exited else { throw VerificationFailure("Python did not recover after cancellation") }
        report["boundedStreams"] = true
        report["deadline"] = true
        report["cancellation"] = true
        report["recovered"] = true
        return report
    }

    private func environmentTest() -> (id: UUID, port: Int)? {
        let env = ProcessInfo.processInfo.environment
        guard let run = env["DSH_PYTHON_SMOKE_RUN"].flatMap(UUID.init(uuidString:)),
              let port = env["DSH_PYTHON_MODEL_PORT"].flatMap(Int.init), (1...65535).contains(port) else { return nil }
        return (run, port)
    }

    private func publish(_ report: [String: Any], id: UUID) throws {
        let file = URL.documentsDirectory.appendingPathComponent("python-\(id.uuidString).json")
        let data = try JSONSerialization.data(withJSONObject: report, options: .sortedKeys)
        try data.write(to: file, options: .atomic)
    }

    @MainActor
    private func verifyApprovedTool(_ runner: DSHBundledPython, packages: DSHOfflinePythonPackages, port: Int, runID: UUID) async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(runID.uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("Workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let runtime = DSHEmbeddedRuntime(
            engineScript: Bundle.main.bundleURL.appendingPathComponent("Engine/main.mjs"),
            dataDirectory: root.appendingPathComponent("Runtime", isDirectory: true),
            nodeEntry: { argc, argv in node_start(argc, argv) }
        )
        let tool = runner.tool(name: "host_python_counter", description: "Count characters in UTF-8 input.")
        let dispatcher = DSHHostToolDispatcher(tools: [tool, packages.idnaTool()])
        let client = try await runtime.activateScope(.init(id: "python-smoke", workspace: workspace, model: .init(
            provider: "openai-compatible", model: "python-fixture",
            baseURL: URL(string: "http://127.0.0.1:\(port)/v1"), apiKey: "local-python-fixture"
        ), tools: dispatcher.tools))
        try await verifyDecision(client, dispatcher: dispatcher, decision: .reject)
        try await verifyDecision(client, dispatcher: dispatcher, decision: .allowOnce)
        try await verifyDecision(client, dispatcher: dispatcher, decision: .reject, installedPackage: true)
        try await verifyDecision(client, dispatcher: dispatcher, decision: .allowOnce, installedPackage: true)
        try await runtime.closeScope()
    }

    @MainActor
    private func verifyDecision(
        _ client: DSHClient, dispatcher: DSHHostToolDispatcher, decision: DSHApproval, installedPackage: Bool = false
    ) async throws {
        let session = try await client.createSession()
        let events = try await client.events()
        let operation = installedPackage ? "installed idna" : "python fixture"
        try await client.prompt("\(decision == .allowOnce ? "approve" : "reject") \(operation)", sessionID: session)
        var approval = false
        var execution = false
        var finalText = ""
        for try await event in events where event.sessionID == session {
            if event.method == "approval/request", let id = event.id {
                guard !approval else { throw VerificationFailure("Duplicate approval request") }
                approval = true
                try await client.approve(requestID: id, decision: decision)
            } else if event.method == "tool/execute" {
                guard approval, decision == .allowOnce else { throw VerificationFailure("Python called without approval") }
                execution = dispatcher.handle(event, client: client)
            } else if event.method == "session.assistant-stream",
                      let text = event.params?["frame"]?["chunk"]?["text"]?.string {
                finalText += text
            } else if event.method == "session.event", event.params?["event"]?["type"]?.string == "turn/end" {
                let success = installedPackage ? "approved IDNA result received" : "approved CPython result received"
                let expected = decision == .allowOnce ? success : "denial preserved"
                guard approval, execution == (decision == .allowOnce), finalText.contains(expected) else {
                    throw VerificationFailure("The model did not receive the expected Python tool outcome")
                }
                return
            }
        }
        throw VerificationFailure("No completed DSH tool turn")
    }
}
