import DSHRuntime
import SwiftUI
import UIKit

struct ConversationWindow: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @StateObject private var conversation: WindowConversation
    @State private var draft = ""
    @State private var sceneID: String?
    private let host: WindowRuntime

    init(route: UUID, host: WindowRuntime) {
        self.host = host
        _conversation = StateObject(wrappedValue: WindowConversation(route: route, host: host))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(conversation.transcript + conversation.reply)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .safeAreaInset(edge: .bottom) {
                HStack {
                    TextField("Message", text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(send)
                    Button(action: send) {
                        Image(systemName: "arrow.up.circle.fill").frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("Send message")
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !conversation.canSend)
                }
                .padding(.horizontal)
                .background(.bar)
            }
            .safeAreaInset(edge: .top) {
                if let approval = conversation.approval, conversation.label == nil {
                    VStack(alignment: .leading) {
                        Text(approval.name)
                        if let reason = approval.reason { Text(reason).font(.footnote) }
                        HStack {
                            Button("Allow once") { Task { await conversation.resolve(.allowOnce) } }
                            Button("Decline", role: .cancel) { Task { await conversation.resolve(.reject) } }
                        }
                        .buttonStyle(.bordered)
                        .disabled(conversation.approvalInFlight)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.bar)
                }
            }
            .navigationTitle("Conversation \(conversation.label ?? String(conversation.sessionID.prefix(8)))")
            .toolbar {
                if supportsMultipleWindows {
                    Button {
                        openWindow(id: "conversation", value: UUID())
                    } label: {
                        Image(systemName: "rectangle.on.rectangle.badge.plus")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("New conversation window")
                }
            }
            .overlay(alignment: .top) {
                if let error = conversation.error {
                    Text(error).padding().background(.regularMaterial, in: Capsule())
                }
            }
        }
        .background {
            WindowSceneProbe { sceneID = $0 }.allowsHitTesting(false).accessibilityHidden(true)
        }
        .task(id: sceneID) {
            guard let sceneID else { return }
            if let second = host.secondWindow(after: conversation.route, supportsMultipleWindows: supportsMultipleWindows) {
                openWindow(id: "conversation", value: second)
            }
            await conversation.open(scene: sceneID)
        }
    }

    private func send() {
        let message = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, conversation.canSend else { return }
        draft = ""
        Task { await conversation.send(message) }
    }
}

@MainActor
final class WindowConversation: ObservableObject {
    struct Approval {
        let id: DSHValue
        let name: String
        let reason: String?
    }

    let route: UUID
    let sessionID: String
    let label: String?
    private let host: WindowRuntime
    private var client: DSHClient?
    private var scene: String?
    private var approvals = 0
    private var executions = 0

    @Published private(set) var reply = ""
    @Published private(set) var transcript = ""
    @Published private var running = false
    @Published private var ready = false
    @Published private var pendingApprovals: [Approval] = []
    @Published private(set) var approvalInFlight = false
    @Published private(set) var error: String?

    var approval: Approval? { pendingApprovals.first }
    var canSend: Bool { ready && !running }

    init(route: UUID, host: WindowRuntime) {
        self.route = route
        sessionID = route.uuidString.lowercased()
        label = host.fixture?.label(for: route)
        self.host = host
    }

    func open(scene: String) async {
        guard self.scene == nil else { return }
        self.scene = scene
        do {
            client = try await host.attach(self)
            try await restoreHistory()
            ready = true
            if let label { await send("window fixture \(label)") }
        } catch {
            self.scene = nil
            show(error)
        }
    }

    func send(_ message: String) async {
        guard let client, canSend else { return }
        running = true
        reply = ""
        do {
            try await client.prompt(message, sessionID: sessionID)
        } catch {
            running = false
            show(error)
        }
    }

    func resolve(_ decision: DSHApproval) async {
        guard let client, let approval, !approvalInFlight else { return }
        approvalInFlight = true
        defer { approvalInFlight = false }
        do {
            try await client.approve(requestID: approval.id, decision: decision)
            pendingApprovals.removeAll { $0.id == approval.id }
        } catch {
            show(error)
        }
    }

    func receive(_ event: DSHMessage) {
        switch event.method {
        case "approval/request":
            guard let id = event.id, !pendingApprovals.contains(where: { $0.id == id }) else { return }
            let name = event.params?["toolName"]?.string ?? "Host tool"
            approvals += 1
            if label != nil, approvals > 1 || name != "host_scene_echo" {
                show(WindowError.duplicateApproval)
                return
            }
            pendingApprovals.append(.init(id: id, name: name, reason: event.params?["reason"]?.string))
            if let label { Task { await resolve(label == "A" ? .allowOnce : .reject) } }
        case "tool/execute":
            executions += 1
        case "session.assistant-stream":
            if let text = event.params?["frame"]?["chunk"]?["text"]?.string { reply += text }
        case "session.event":
            guard event.params?["event"]?["type"]?.string == "turn/end" else { return }
            pendingApprovals.removeAll()
            Task { await finishTurn() }
        default:
            break
        }
    }

    func show(_ error: Error) {
        self.error = error.localizedDescription
        host.fail(error)
    }

    private func finishTurn() async {
        let streamedReply = reply
        defer { running = false }
        do {
            try await restoreHistory()
            reply = ""
            if let label, let scene {
                let restored = transcript.contains("window fixture \(label)") && transcript.contains(streamedReply)
                host.complete(.init(scene: scene, session: sessionID, reply: streamedReply,
                                    approvals: approvals, executions: executions, historyRestored: restored),
                              label: label)
            }
        } catch {
            show(error)
        }
    }

    private func restoreHistory() async throws {
        guard let client else { throw WindowError.runtimeUnavailable }
        var offset = 0
        var paragraphs: [String] = []
        repeat {
            let page = try await client.call("session/history", params: [
                "sessionId": .string(sessionID), "offset": .integer(offset), "limit": .integer(100),
            ])
            guard let events = page["events"]?.array, let next = page["nextOffset"]?.integer else {
                throw DSHTransportError.unexpectedResponse
            }
            paragraphs += events.compactMap(Self.message)
            if events.count < 100 || next <= offset { break }
            offset = next
        } while true
        transcript = paragraphs.isEmpty ? "" : paragraphs.joined(separator: "\n\n") + "\n\n"
    }

    nonisolated private static func message(_ event: DSHValue) -> String? {
        let parts: [DSHValue]?
        switch event["type"]?.string {
        case "user/message":
            parts = event["data"]?["content"]?.array
        case "assistant/message":
            parts = event["data"]?["message"]?["content"]?.array
        default:
            return nil
        }
        guard let text = parts?.compactMap({ $0["text"]?.string }).joined(), !text.isEmpty else { return nil }
        return text
    }
}

private struct WindowSceneProbe: UIViewRepresentable {
    let didAttach: (String) -> Void

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.didAttach = didAttach
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.didAttach = didAttach
    }

    final class Probe: UIView {
        var didAttach: ((String) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let id = window?.windowScene?.session.persistentIdentifier else { return }
            Task { @MainActor [weak self] in self?.didAttach?(id) }
        }
    }
}
