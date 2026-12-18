import UIKit

@main
@MainActor
final class DigidemNodeSmokeApp: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        let screen = UIViewController()
        screen.view.backgroundColor = .systemBackground
        window.rootViewController = screen
        window.makeKeyAndVisible()
        self.window = window
        Task { await verify() }
        return true
    }

    private struct ProbeFailure: Error {}

    private func verify() async {
        let environment = ProcessInfo.processInfo.environment
        let documents = URL.documentsDirectory
        let optedIn = environment["DSH_DIGIDEM_PROBE_MODE"] == "opt-in"
        let report = documents.appendingPathComponent(optedIn ? "opt-in.json" : "default.json")
        var results: [String: DSHValue] = ["passed": .bool(false)]
        var step = "engine-path"
        do {
            guard let engine = environment["DSH_DIGIDEM_PROBE_ENGINE"], engine.hasPrefix("/") else { throw ProbeFailure() }
            let root = documents.appendingPathComponent("probe-\(UUID().uuidString)", isDirectory: true)
            let state = root.appendingPathComponent("runtime", isDirectory: true)
            let runtime = DSHEmbeddedRuntime(engineScript: URL(fileURLWithPath: engine), dataDirectory: state,
                nodeProfile: optedIn ? .digidem24_20_0 : .projectDefault, nodeEntry: { argc, argv in node_start(argc, argv) })
            if optedIn {
                step = "activate-explicit-profile"
                let workspace = root.appendingPathComponent("workspace", isDirectory: true)
                try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
                let model = DSHModelConfiguration(provider: "openai-compatible", model: "offline-compatibility-probe",
                                                   baseURL: URL(string: "http://127.0.0.1:1/v1"), apiKey: "synthetic-unused")
                let scope = DSHRuntimeScope(id: "digidem-profile-probe", workspace: workspace, model: model)
                let client = try await runtime.activateScope(scope)
                let info = try await client.call("runtime/info")
                guard info["nodeVersion"]?.string == "24.20.0", info["mobileVersion"]?.string == "24.20.0-0",
                      info["platform"]?.string == "ios" else { throw ProbeFailure() }
                step = "persist-and-reopen-session"
                let session = try await client.createSession()
                try await runtime.closeScope()
                let reopened = try await runtime.activateScope(scope)
                try await reopened.resume(sessionID: session)
                let history = try await reopened.call("session/history", params: ["sessionId": .string(session)])
                guard history["events"]?.array != nil else { throw ProbeFailure() }
                try await runtime.closeScope()
                results["runtime"] = info
                results["scopedSessionReopened"] = .bool(true)
            } else {
                step = "default-runtime-rejection"
                do {
                    _ = try await runtime.start()
                    throw ProbeFailure()
                } catch DSHLaunchError.engineExited(let status) where status != 0 {
                    results["defaultRejectedDigidem"] = .bool(true)
                }
            }
            results["passed"] = .bool(true)
        } catch {
            results["failedStep"] = .string(step)
        }
        try? JSONEncoder().encode(DSHValue.object(results)).write(to: report, options: .atomic)
    }
}
