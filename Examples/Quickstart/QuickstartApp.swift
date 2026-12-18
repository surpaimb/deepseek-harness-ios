// Add both Swift files to a new iOS app target in place of its generated @main file.
// The loopback model is a simulator fixture. It requires no account or real API key.
import DSHLocalRuntime
import Foundation
import SwiftUI

@main
struct QuickstartApp: App {
    var body: some Scene {
        WindowGroup { FirstTurnView() }
    }
}

@MainActor
private struct FirstTurnView: View {
    @State private var text = ""
    @State private var status = "Starting…"

    var body: some View {
        VStack(spacing: 16) {
            Text(status).font(.headline)
            Text(text)
        }
        .padding()
        .task { await runOnce() }
    }

    #if targetEnvironment(simulator)
    private static let runtime = Result { try AppACP.makeRuntime() }
    private static var started = false
    #endif

    private func runOnce() async {
        #if targetEnvironment(simulator)
        guard !Self.started else { return }
        Self.started = true
        var stage = "Opening the runtime"
        status = stage
        do {
            let runtime = try Self.runtime.get()
            let model = DSHModelConfiguration(
                provider: "anthropic-compatible", model: "fixture",
                baseURL: URL(string: "http://127.0.0.1:41727"),
                apiKey: "dsh-simulator-fixture"
            )
            let app = try await AppACP.open(runtime: runtime, scopeID: "quickstart", model: model)
            do {
                let saved = UserDefaults.standard.string(forKey: "quickstart.session")
                stage = saved == nil ? "Creating a session" : "Resuming the session"
                status = stage
                let id = try await app.start(savedID: saved)
                UserDefaults.standard.set(id, forKey: "quickstart.session")
                status = saved == nil ? "New session" : "Resumed"
                stage = "Contacting the fixture on port 41727"
                let reply = try await app.prompt("Hello", sessionID: id) { frame in
                    if frame["method"]?.string == "session/request_permission" {
                        // This text-only example has no approval UI. Never grant a tool silently.
                        try await app.answerPermission(frame, optionID: nil)
                    } else if frame["method"]?.string == "session/update",
                              frame["params"]?["sessionId"]?.string == id,
                              let update = frame["params"]?["update"],
                              update["sessionUpdate"]?.string == "agent_message_chunk",
                              update["content"]?["type"]?.string == "text",
                              let chunk = update["content"]?["text"]?.string {
                        text += chunk
                    }
                }
                status += " · " + (reply["stopReason"]?.string ?? "Unknown stop reason")
            } catch {
                try? await app.close()
                throw error
            }
            stage = "Closing the scope"
            try await app.close()
        } catch {
            status = "\(stage) failed. Check setup and relaunch."
        }
        #else
        status = "Use an Apple Silicon simulator for this example."
        #endif
    }
}
