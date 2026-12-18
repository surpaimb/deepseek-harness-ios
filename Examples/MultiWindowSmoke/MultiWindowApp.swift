import DSHRuntime
import SwiftUI

@main
struct MultiWindowApp: App {
    @StateObject private var host = WindowRuntime()

    var body: some Scene {
        WindowGroup("DSH conversations", id: "conversation", for: UUID.self) { $route in
            ConversationWindow(route: route, host: host).id(route)
        } defaultValue: {
            host.fixture?.first ?? UUID()
        }
    }
}

@MainActor
final class WindowRuntime: ObservableObject {
    let fixture = WindowFixture(environment: ProcessInfo.processInfo.environment)

    private final class Binding {
        weak var conversation: WindowConversation?

        init(_ conversation: WindowConversation) {
            self.conversation = conversation
        }
    }

    private var startup: Task<DSHClient, Error>?
    private var runtime: DSHEmbeddedRuntime?
    private var listener: Task<Void, Never>?
    private var bindings: [String: Binding] = [:]
    private var openedSecondWindow = false
    private var starts = 0
    private var finished: [String: WindowFixture.Outcome] = [:]
    private let dispatcher = DSHHostToolDispatcher(tools: [
        .init(name: "host_scene_echo", description: "Echo the approved marker.",
              parameters: ["type": .string("object"),
                           "properties": .object(["marker": .object(["type": .string("string")])]),
                           "required": .array([.string("marker")])]) { input in
            .init(text: "echo:\(input["marker"]?.string ?? "")")
        },
    ])

    func attach(_ conversation: WindowConversation) async throws -> DSHClient {
        let session = conversation.sessionID
        bindings = bindings.filter { $0.value.conversation != nil }
        bindings[session] = Binding(conversation)
        if startup == nil {
            startup = Task { try await boot() }
        }
        guard let startup else { throw WindowError.runtimeUnavailable }
        let client = try await startup.value
        try await client.call("session/working-directory/get", params: ["sessionId": .string(session)])
        return client
    }

    func secondWindow(after route: UUID, supportsMultipleWindows: Bool) -> UUID? {
        guard let fixture, fixture.first == route, !openedSecondWindow else { return nil }
        guard supportsMultipleWindows else {
            fail(WindowError.multiwindowUnavailable)
            return nil
        }
        openedSecondWindow = true
        return fixture.second
    }

    func complete(_ outcome: WindowFixture.Outcome, label: String) {
        finished[label] = outcome
        guard let fixture, let first = finished["A"], let second = finished["B"] else { return }
        do {
            guard starts == 1, first.scene != second.scene, first.session != second.session,
                  first.approvals == 1, second.approvals == 1,
                  first.executions == 1, second.executions == 0,
                  first.reply == "scene A approved", second.reply == "scene B declined",
                  first.historyRestored, second.historyRestored else {
                throw WindowError.unexpectedOutcomes
            }
            try fixture.publish(.init(passed: true, runtimeStarts: starts, windows: finished))
        } catch {
            fail(error)
        }
    }

    func fail(_ error: Error) {
        guard let fixture else { return }
        try? fixture.publish(.init(passed: false, runtimeStarts: starts, windows: finished,
                                   error: String(describing: error)))
    }

    private func boot() async throws -> DSHClient {
        let port = fixture?.port ?? 8126
        let workspaceID = fixture.map { "multiwindow-\($0.runID.uuidString.lowercased())" } ?? "multiwindow"
        let workspace = try DSHWorkspace(id: workspaceID)
        let directory = URL.applicationSupportDirectory.appendingPathComponent(workspaceID, isDirectory: true)
        let runtime = DSHEmbeddedRuntime(
            engineScript: Bundle.main.bundleURL.appendingPathComponent("Engine/main.mjs"),
            dataDirectory: directory,
            nodeEntry: { argc, argv in node_start(argc, argv) }
        )
        self.runtime = runtime
        starts += 1
        let client = try await runtime.activateScope(.init(id: workspaceID, workspace: workspace.rootURL, model: .init(
            provider: "openai-compatible", model: "multiwindow-fixture",
            baseURL: URL(string: "http://127.0.0.1:\(port)/v1"), apiKey: "local-window-fixture"
        ), tools: dispatcher.tools))
        let events = try await client.events()
        listener = Task { [weak self] in
            do {
                for try await event in events {
                    guard let self, let session = event.sessionID else { continue }
                    dispatcher.handle(event, client: client)
                    bindings[session]?.conversation?.receive(event)
                }
                if !Task.isCancelled { throw WindowError.eventStreamEnded }
            } catch {
                guard !Task.isCancelled, let self else { return }
                fail(error)
                for binding in bindings.values {
                    binding.conversation?.show(error)
                }
            }
        }
        return client
    }
}

enum WindowError: Error {
    case multiwindowUnavailable, runtimeUnavailable, eventStreamEnded, duplicateApproval, unexpectedOutcomes
}

struct WindowFixture {
    let runID: UUID
    let port: Int
    let first = UUID()
    let second = UUID()

    struct Outcome: Encodable {
        let scene: String
        let session: String
        let reply: String
        let approvals: Int
        let executions: Int
        let historyRestored: Bool
    }

    struct Report: Encodable {
        let passed: Bool
        let runtimeStarts: Int
        let windows: [String: Outcome]
        var error: String? = nil
    }

    init?(environment: [String: String]) {
        guard let rawID = environment["DSH_WINDOWS_RUN_ID"], let id = UUID(uuidString: rawID),
              let rawPort = environment["DSH_WINDOWS_MODEL_PORT"], let port = Int(rawPort),
              (1...65535).contains(port) else { return nil }
        runID = id
        self.port = port
    }

    func label(for route: UUID) -> String? {
        if route == first { return "A" }
        if route == second { return "B" }
        return nil
    }

    func publish(_ report: Report) throws {
        let file = URL.documentsDirectory.appendingPathComponent("windows-\(runID).json")
        try JSONEncoder().encode(report).write(to: file, options: .atomic)
    }
}
