import CryptoKit
import DSHRuntime
import SwiftUI

@main
struct IOSQuickJSNPMSmoke: App {
    @State private var status = "Checking QuickJS npm plug-in"

    var body: some Scene {
        WindowGroup {
            Text(status).padding().task {
                do {
                    try await verify()
                    status = "QuickJS npm plug-in verified"
                } catch {
                    try? publish(["error": error.localizedDescription])
                    status = "QuickJS npm plug-in verification failed"
                }
            }
        }
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private enum Fixture: String {
        case diff, semver

        var packageID: String { self == .diff ? "npm_text_diff" : "npm_semver" }
        var version: String { self == .diff ? "9.0.0" : "7.8.6" }
        var toolName: String { "host_javascript_plugin_\(packageID)" }
        var scenarios: [String] {
            switch self {
            case .diff: ["denied", "lines", "unified", "apply", "conflict"]
            case .semver: ["denied", "range", "highest", "prerelease"]
            }
        }

        var resultChecks: [String: Bool] {
            switch self {
            case .diff: ["unicodeLineDiff": true, "unifiedPatch": true, "inMemoryApply": true, "patchConflict": true]
            case .semver: ["semanticVersionRange": true, "maxSatisfying": true, "explicitPrerelease": true]
            }
        }
    }

    @MainActor
    private func verify() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let selection = environment["DSH_QUICKJS_NPM_RELEASE"], let fixture = Fixture(rawValue: selection),
              let packageURL = Bundle.main.url(forResource: "npm-plugin", withExtension: "json"),
              let portText = environment["DSH_QUICKJS_NPM_MODEL_PORT"],
              let port = Int(portText), (1...65535).contains(port) else { throw Failure("Fixture inputs are missing") }
        let workspace = try DSHWorkspace(id: "quickjs-npm")
        let account = URL.applicationSupportDirectory.appendingPathComponent("quickjs-npm-account", isDirectory: true)
        let store = try DSHQuickJSPluginStore(privateAccountDirectory: account, workspace: workspace)
        let archive = try Data(contentsOf: packageURL)
        try await workspace.write(archive, to: "npm-plugin.json")
        let review = try await store.preview(selectedPath: "npm-plugin.json")
        guard review.package.id == fixture.packageID, review.package.version == fixture.version else {
            throw Failure("An unexpected npm archive was selected")
        }
        let installed = try await store.install(review)
        guard !installed.enabled, try await store.tools().isEmpty else {
            throw Failure("The imported npm package did not start disabled")
        }
        try await store.setEnabled(true, for: installed)
        let dispatcher = try await DSHHostToolDispatcher(tools: store.tools())
        guard dispatcher.tools.map(\.name) == [fixture.toolName] else {
            throw Failure("The enabled npm tool is absent")
        }

        let model = DSHModelConfiguration(provider: "openai-compatible", model: "quickjs-npm-fixture",
                                          baseURL: URL(string: "http://127.0.0.1:\(port)/v1"), apiKey: "local-npm-fixture")
        #if DSH_NPM_HOST_ENGINE
        guard let rawPort = environment["DSH_QUICKJS_NPM_ENGINE_PORT"], let enginePort = Int(rawPort),
              let token = environment["DSH_QUICKJS_NPM_ENGINE_TOKEN"],
              let hostWorkspace = environment["DSH_QUICKJS_NPM_ENGINE_WORKSPACE"] else { throw Failure("Mac engine fixture inputs are missing") }
        let client = try DSHClient(port: enginePort, token: token)
        try await client.initialize(workspace: URL(fileURLWithPath: hostWorkspace, isDirectory: true), model: model, tools: dispatcher.tools)
        let enginePlacement = "macOS-loopback"
        #else
        let runtime = DSHEmbeddedRuntime(
            engineScript: Bundle.main.bundleURL.appendingPathComponent("Engine/main.mjs"),
            dataDirectory: URL.applicationSupportDirectory.appendingPathComponent("quickjs-npm-runtime", isDirectory: true),
            nodeEntry: { argc, argv in node_start(argc, argv) }
        )
        let client = try await runtime.activateScope(.init(id: "quickjs-npm", workspace: workspace.rootURL,
                                                          model: model, tools: dispatcher.tools))
        let enginePlacement = "embedded"
        #endif
        for scenario in fixture.scenarios {
            try await verifyTurn(scenario, toolName: fixture.toolName, client: client, dispatcher: dispatcher)
        }
        #if !DSH_NPM_HOST_ENGINE
        try await runtime.closeScope()
        #endif
        let digest = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        var report: [String: Any] = ["passed": true, "id": installed.id, "version": installed.version, "archiveSHA256": digest,
                                    "enginePlacement": enginePlacement, "quickJSPlacement": "iPadOS-or-iOS-simulator",
                                    "installedDisabled": true, "registeredAndApprovedThroughDSH": true,
                                    "denialPreserved": true, "scenarios": fixture.scenarios]
        for (name, result) in fixture.resultChecks { report[name] = result }
        try publish(report)
    }

    @MainActor
    private func verifyTurn(_ scenario: String, toolName: String, client: DSHClient, dispatcher: DSHHostToolDispatcher) async throws {
        let session = try await client.createSession()
        let events = try await client.events()
        let allowed = scenario != "denied"
        try await client.prompt("quickjs npm fixture \(scenario)", sessionID: session)
        var approval = false
        var executed = false
        var response = ""
        for try await event in events where event.sessionID == session {
            switch event.method {
            case "approval/request":
                guard let id = event.id, !approval,
                      event.params?["toolName"]?.string == toolName else {
                    throw Failure("Unexpected approval in \(scenario)")
                }
                approval = true
                try await client.approve(requestID: id, decision: allowed ? .allowOnce : .reject)
            case "tool/execute":
                guard approval, allowed, !executed else { throw Failure("Unexpected dispatch in \(scenario)") }
                executed = dispatcher.handle(event, client: client)
            case "session.assistant-stream":
                response += event.params?["frame"]?["chunk"]?["text"]?.string ?? ""
            case "session.event" where event.params?["event"]?["type"]?.string == "turn/end":
                guard approval, executed == allowed, response.contains("verified \(scenario)") else {
                    throw Failure("Invalid DSH result for \(scenario)")
                }
                return
            default: break
            }
        }
        throw Failure("No completed DSH turn for \(scenario)")
    }

    private func publish(_ status: [String: Any]) throws {
        let file = URL.documentsDirectory.appendingPathComponent("npm-report.json")
        try JSONSerialization.data(withJSONObject: status, options: .sortedKeys).write(to: file, options: .atomic)
    }
}
