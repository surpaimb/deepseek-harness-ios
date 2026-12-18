import DSHRuntime
import SwiftUI

@main
struct QuickJSSmokeApp: App {
    @State private var summary = "Running JavaScript fixture"

    var body: some Scene {
        WindowGroup {
            Text(summary)
                .padding()
                .task { await verify() }
        }
    }

    private struct VerificationFailure: Error {
        let check: String
        init(_ check: String) { self.check = check }
    }

    @MainActor
    private func verify() async {
        let environment = ProcessInfo.processInfo.environment
        let runID = environment["DSH_QUICKJS_SMOKE_RUN"].flatMap(UUID.init(uuidString:)) ?? UUID()
        do {
            try await verifyBounds()
            var report: [String: Any] = ["passed": true, "timeout": true, "memory": true, "cancellation": true,
                                         "hostBindingsRestricted": true, "boundedUnicode": true]
            if let port = environment["DSH_QUICKJS_MODEL_PORT"].flatMap(Int.init), (1...65535).contains(port) {
                try await verifyApproval(runID: runID, port: port)
                report["approvedTool"] = true
                report["workspaceSourceSelected"] = true
                report["localPluginLifecycle"] = true
                try publish(report, id: runID)
            }
            summary = "JavaScript verified"
        } catch {
            try? publish(["error": String(describing: error)], id: runID)
            summary = "JavaScript verification failed"
        }
    }

    private func verifyBounds() async throws {
        let bindings = DSHQuickJSProgram(source: """
            print([typeof process, typeof require, typeof fetch, typeof XMLHttpRequest, typeof os].join(","));
            import("std").then(() => print("loaded"), () => print("blocked"));
            try { Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0); } catch { print("wait blocked"); }
            """)
        let probe = try await bindings.run(input: "")
        guard probe.status == .completed,
              probe.stdout == "undefined,undefined,undefined,undefined,undefined\nwait blocked\nblocked\n" else {
            throw VerificationFailure("Host API or module became accessible")
        }
        let output = try await DSHQuickJSProgram(source: "print('验'.repeat(10_000))").run(input: "")
        guard output.status == .completed, output.stdoutTruncated, output.stdout.utf8.count == 8190 else {
            throw VerificationFailure("Expected complete Unicode scalars in bounded stdout")
        }
        let oversized = try await DSHQuickJSProgram(source: "new Uint8Array(32 * 1024 * 1024)").run(input: "")
        guard oversized.status == .failed else { throw VerificationFailure("Memory limit did not reject allocation") }
        let loop = DSHQuickJSProgram(source: "while (true) {}")
        let deadline = try await loop.run(input: "", timeout: 0.15)
        guard deadline.status == .timedOut else { throw VerificationFailure("Interrupt deadline did not stop JavaScript") }
        let invocation = Task { try await loop.run(input: "", timeout: 5) }
        try await Task.sleep(for: .milliseconds(150))
        invocation.cancel()
        do {
            _ = try await invocation.value
            throw VerificationFailure("JavaScript returned after cancellation")
        } catch is CancellationError {}
        let fresh = try await DSHQuickJSProgram(source: "print(input)").run(input: "恢复")
        guard fresh.status == .completed, fresh.stdout == "恢复\n" else {
            throw VerificationFailure("A cancelled execution prevented subsequent runs")
        }
    }

    private func publish(_ report: [String: Any], id: UUID) throws {
        let file = URL.documentsDirectory.appendingPathComponent("quickjs-\(id.uuidString).json")
        try JSONSerialization.data(withJSONObject: report, options: .sortedKeys).write(to: file, options: .atomic)
    }

    private func verifyApproval(runID: UUID, port: Int) async throws {
        let temporary = URL.temporaryDirectory.appendingPathComponent("QuickJS-\(runID)", isDirectory: true)
        let workspace = try DSHWorkspace(id: "quickjs-\(runID)")
        defer {
            try? FileManager.default.removeItem(at: temporary)
            try? FileManager.default.removeItem(at: workspace.rootURL)
        }
        let directory = temporary.appendingPathComponent("Account", isDirectory: true)
        let store = try DSHQuickJSPluginStore(privateAccountDirectory: directory, workspace: workspace)
        let package = try DSHQuickJSPluginPackage(id: "reverse", version: "1.0.0", description: "Reverse a string.",
                                                  source: "print(Array.from(input).reverse().join(''));")
        do {
            _ = try DSHQuickJSPluginStore(privateAccountDirectory: workspace.rootURL, workspace: workspace)
            throw VerificationFailure("Workspace was accepted for private plug-in state")
        } catch DSHQuickJSPluginError.invalidStorage {}
        var excessFields = try JSONSerialization.jsonObject(with: package.archive()) as? [String: Any] ?? [:]
        excessFields["permissions"] = ["network"]
        do {
            _ = try DSHQuickJSPluginPackage(archive: JSONSerialization.data(withJSONObject: excessFields))
            throw VerificationFailure("Unknown plug-in permissions were accepted")
        } catch DSHQuickJSPluginError.invalidPackage {}
        try await workspace.write(package.archive(), to: "reverse.dshjs.json")
        let reviewed = try await store.preview(selectedPath: "reverse.dshjs.json")
        try await workspace.write(Data("{}".utf8), to: "reverse.dshjs.json", replaceExisting: true)
        let installed = try await store.install(reviewed)
        let reopened = try DSHQuickJSPluginStore(privateAccountDirectory: directory, workspace: workspace)
        guard try await reopened.tools().isEmpty, installed.sha256 == reviewed.sha256,
              try await reopened.package(for: installed) == package, reviewed.package == package else {
            throw VerificationFailure("The reviewed source or disabled state did not persist")
        }
        let original = try await reopened.setEnabled(true, for: installed)

        let runtime = DSHEmbeddedRuntime(
            engineScript: Bundle.main.bundleURL.appendingPathComponent("Engine/main.mjs"),
            dataDirectory: temporary.appendingPathComponent("Runtime", isDirectory: true),
            nodeEntry: { argc, argv in node_start(argc, argv) }
        )
        let model = DSHModelConfiguration(
            provider: "openai-compatible", model: "quickjs-fixture",
            baseURL: URL(string: "http://127.0.0.1:\(port)/v1"), apiKey: "local-quickjs-fixture"
        )
        let dispatcher = try await DSHHostToolDispatcher(tools: reopened.tools())
        let client = try await runtime.activateScope(.init(id: "quickjs-smoke", workspace: workspace.rootURL,
                                                          model: model, tools: dispatcher.tools))
        try await verifyDecision(client, dispatcher: dispatcher, outcome: .rejected)
        try await verifyDecision(client, dispatcher: dispatcher, outcome: .approved)
        try await store.setEnabled(false, for: original)
        try await verifyDecision(client, dispatcher: dispatcher, outcome: .revoked)

        let updated = try DSHQuickJSPluginPackage(id: package.id, version: "1.1.0", description: package.description,
                                                  source: "print(input.toUpperCase());")
        let upgradeReview = try await store.preview(updated)
        let upgraded = try await reopened.install(upgradeReview)
        guard !upgraded.enabled, upgraded.sha256 != original.sha256, try await store.tools().isEmpty else {
            throw VerificationFailure("An upgrade did not replace the reviewed disabled version")
        }
        do {
            _ = try await store.install(upgradeReview)
            throw VerificationFailure("An old review was accepted twice")
        } catch DSHQuickJSPluginError.staleReview {}
        let newEntry = try await store.setEnabled(true, for: upgraded)
        try await verifyDecision(client, dispatcher: dispatcher, outcome: .revoked)
        try await runtime.closeScope()

        let updatedDispatcher = try await DSHHostToolDispatcher(tools: store.tools())
        let nextClient = try await runtime.activateScope(.init(id: "quickjs-smoke", workspace: workspace.rootURL,
                                                              model: model, tools: updatedDispatcher.tools))
        try await verifyDecision(nextClient, dispatcher: updatedDispatcher, outcome: .upgraded)
        try await reopened.remove(newEntry)
        guard try await store.entries().isEmpty else { throw VerificationFailure("Removed plug-in remained installed") }
        try await verifyDecision(nextClient, dispatcher: updatedDispatcher, outcome: .revoked)
        try await runtime.closeScope()
    }

    private enum Outcome: String {
        case rejected = "denial preserved"
        case approved = "approved script result"
        case revoked = "revocation preserved"
        case upgraded = "upgraded script result"
    }

    private func verifyDecision(
        _ client: DSHClient, dispatcher: DSHHostToolDispatcher, outcome: Outcome
    ) async throws {
        let session = try await client.createSession()
        let events = try await client.events()
        let approved = outcome != .rejected
        try await client.prompt(outcome.rawValue, sessionID: session)
        var approval = false
        var executed = false
        var finalText = ""
        for try await event in events where event.sessionID == session {
            if event.method == "approval/request", let id = event.id {
                guard !approval else { throw VerificationFailure("Duplicate approval request") }
                approval = true
                try await client.approve(requestID: id, decision: approved ? .allowOnce : .reject)
            } else if event.method == "tool/execute" {
                guard approval, approved else { throw VerificationFailure("Script called without approval") }
                executed = dispatcher.handle(event, client: client)
            } else if event.method == "session.assistant-stream",
                      let text = event.params?["frame"]?["chunk"]?["text"]?.string {
                finalText += text
            } else if event.method == "session.event", event.params?["event"]?["type"]?.string == "turn/end" {
                guard approval, executed == approved, finalText.contains(outcome.rawValue) else {
                    throw VerificationFailure("The model did not receive the expected JavaScript outcome")
                }
                return
            }
        }
        throw VerificationFailure("No completed JavaScript tool turn")
    }
}
