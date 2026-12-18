import DSHRuntime
import SwiftUI

@MainActor
struct BrowserSelectionSmoke: View {
    @State private var surface: UIView?
    @State private var status = "Checking browser options"

    var body: some View {
        VStack {
            Text(status)
            if let surface { BrowserSurface(surface: surface).id(ObjectIdentifier(surface)).frame(maxHeight: 480) }
        }
        .task {
            #if DEBUG && targetEnvironment(simulator)
            do {
                try await verify()
                status = "Browser options verified"
            } catch {
                let message = error.localizedDescription
                status = message
                try? Data(message.utf8).write(to: URL.documentsDirectory.appendingPathComponent("browser-select-error.txt"),
                                              options: .atomic)
            }
            #endif
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    private func verify() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let port = environment["DSH_BROWSER_ENGINE_PORT"].flatMap(Int.init),
              let token = environment["DSH_BROWSER_ENGINE_TOKEN"],
              let modelPort = environment["DSH_BROWSER_MODEL_PORT"].flatMap(Int.init),
              let modelURL = URL(string: "http://127.0.0.1:\(modelPort)"),
              let hostWorkspace = environment["DSH_BROWSER_ENGINE_WORKSPACE"] else {
            throw CocoaError(.fileNoSuchFile)
        }
        let workspace = try DSHWorkspace(id: "browser-select-smoke")
        let regression = try await BrowserToolsSmoke.open(port: modelPort, workspace: workspace) { surface = $0 }
        let client = try DSHClient(port: port, token: token)
        try await client.initialize(workspace: URL(fileURLWithPath: hostWorkspace, isDirectory: true), model: .init(
            provider: "anthropic-compatible", model: "browser-select-fixture", baseURL: modelURL, apiKey: "dsh-simulator-fixture"
        ), tools: regression.tools)
        try await regression.verify(using: client, reportDirectory: .documentsDirectory)

        let selection = try await BrowserToolsSmoke.open(port: modelPort, workspace: workspace) { surface = $0 }
        try await selection.verifySelection(using: client, reportDirectory: .documentsDirectory)
        try await selection.verifyScopedScrolling(using: client, reportDirectory: .documentsDirectory)
    }
    #endif
}
