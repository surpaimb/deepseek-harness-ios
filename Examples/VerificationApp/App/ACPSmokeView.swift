import DSHRuntime
import SwiftUI

@MainActor
struct ACPSmokeView: View {
    let client: DSHClient

    @AppStorage("acpVerificationSessionID") private var savedSession = ""
    @State private var sessionID: String?
    @State private var connection: DSHACPConnection?
    @State private var approval: DSHValue?
    @State private var status = ""
    @State private var prompt = ""
    @State private var output = ""
    @State private var busy = false
    @State private var attempt = 0
    @State private var programs: [DSHBundledMCPProgram] = []
    @State private var requestedProgram: DSHBundledMCPProgram?
    @State private var updatingPrograms = false

    var body: some View {
        Form {
            if let sessionID {
                Section("会话") {
                    Text(sessionID).font(.caption).textSelection(.enabled)
                    if !output.isEmpty { Text(output).textSelection(.enabled) }
                    TextField("消息", text: $prompt, axis: .vertical)
                    Button("发送") { submitPrompt(sessionID) }
                        .disabled(busy || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if busy {
                        Button("打断") {
                            send("session/cancel", params: ["sessionId": .string(sessionID)])
                        }
                    }
                }
            }
            if !programs.isEmpty {
                Section("本机 MCP") {
                    ForEach(programs) { program in
                        Button {
                            if program.approved { update(program, approved: false) }
                            else { requestedProgram = program }
                        } label: {
                            Label(program.title, systemImage: program.approved ? "checkmark.circle.fill" : "server.rack")
                        }
                        .accessibilityHint(program.approved ? "撤销并重新连接" : "请求启用随包工具")
                        .accessibilityAddTraits(program.approved ? .isSelected : [])
                        .frame(minHeight: 44)
                        .disabled(updatingPrograms || (busy && !program.approved))
                    }
                }
            }
            if let approval, let id = approval["id"],
               let params = approval["params"], let options = params["options"]?.array {
                Section("ACP 工具审批") {
                    if let title = params["toolCall"]?["title"]?.string { Text(title) }
                    ForEach(options.compactMap(PermissionOption.init)) { option in
                        Button(option.name) {
                            selectPermission(id: id, option: option.id)
                        }
                    }
                }
            }
            if !status.isEmpty { Text(status) }
            if connection == nil {
                Button("连接") { attempt += 1 }
                if !savedSession.isEmpty {
                    Button("创建新会话") {
                        savedSession = ""
                        attempt += 1
                    }
                }
            }
        }
        .navigationTitle("ACP 验证")
        .confirmationDialog("启用随包 MCP？", isPresented: showingProgramApproval, titleVisibility: .visible,
                            presenting: requestedProgram) { program in
            Button("启用") { update(program, approved: true) }
            Button("取消", role: .cancel) {}
        } message: { program in
            Text(program.title)
        }
        .task(id: attempt) { await connect() }
    }

    private var showingProgramApproval: Binding<Bool> {
        Binding(get: { requestedProgram != nil }, set: { if !$0 { requestedProgram = nil } })
    }

    private func update(_ program: DSHBundledMCPProgram, approved: Bool) {
        guard !updatingPrograms else { return }
        var ids = Set(programs.filter(\.approved).map(\.id))
        if approved { ids.insert(program.id) }
        else { ids.remove(program.id) }
        updatingPrograms = true
        Task {
            defer { updatingPrograms = false }
            do {
                try await client.updateBundledACPMCPPrograms(ids.sorted())
                attempt += 1
            } catch { status = error.localizedDescription }
        }
    }

    private func connect() async {
        sessionID = nil
        output = ""
        status = "正在连接官方 ACP 服务"
        do {
            let workspace = try DSHWorkspace(id: "verification")
            let available = (try? await client.bundledACPMCPPrograms()) ?? []
            try Task.checkCancellation()
            programs = available
            let mcpServers = available.filter(\.approved).map { $0.acpMCPServer() }
            let peer = try await client.openACP()
            connection = peer
            defer {
                peer.close()
                if connection === peer {
                    connection = nil
                    approval = nil
                    sessionID = nil
                    busy = false
                }
            }
            try Task.checkCancellation()
            let cwd = workspace.rootURL.path
            try await peer.send(request("initialize", id: "initialize", params: [
                "protocolVersion": .integer(1), "clientCapabilities": .object([:])
            ]))
            for try await frame in peer.frames {
                if Task.isCancelled { return }
                if frame["id"]?.string == "initialize", frame["error"] == nil {
                    let method = savedSession.isEmpty ? "session/new" : "session/resume"
                    var params: [String: DSHValue] = ["cwd": .string(cwd), "mcpServers": .array(mcpServers)]
                    if !savedSession.isEmpty { params["sessionId"] = .string(savedSession) }
                    try await peer.send(request(method, id: "open", params: params))
                } else {
                    consume(frame)
                }
            }
            if !Task.isCancelled { status = "ACP 已断开" }
        } catch {
            if !Task.isCancelled { status = error.localizedDescription }
        }
    }

    private func consume(_ frame: DSHValue) {
        if let message = frame["error"]?["message"]?.string {
            busy = false
            status = message
            if frame["id"]?.string == "open" || frame["id"]?.string == "initialize" {
                connection?.close()
            }
            return
        }
        if frame["id"]?.string == "open" {
            let id = frame["result"]?["sessionId"]?.string ?? savedSession
            if !id.isEmpty { savedSession = id; sessionID = id }
            status = "已连接"
        } else if frame["id"]?.string == "prompt" {
            busy = false
            approval = nil
            status = frame["result"]?["stopReason"]?.string == "cancelled" ? "已打断" : "已完成"
        } else if frame["method"]?.string == "session/request_permission" {
            approval = frame
        } else if frame["method"]?.string == "session/update",
                  let update = frame["params"]?["update"],
                  update["sessionUpdate"]?.string == "agent_message_chunk",
                  let text = update["content"]?["text"]?.string {
            output += text
        }
    }

    private func submitPrompt(_ sessionID: String) {
        let text = prompt
        output += "\n\n我　\(text)\n"
        prompt = ""
        busy = true
        send("session/prompt", id: "prompt", params: [
            "sessionId": .string(sessionID),
            "prompt": .array([.object(["type": .string("text"), "text": .string(text)])])
        ])
    }

    private func selectPermission(id: DSHValue, option: String) {
        approval = nil
        transmit(.object([
            "jsonrpc": .string("2.0"), "id": id,
            "result": .object(["outcome": .object([
                "outcome": .string("selected"), "optionId": .string(option)
            ])])
        ]))
    }

    private func send(_ method: String, id: String? = nil, params: [String: DSHValue]) {
        transmit(request(method, id: id, params: params))
    }

    private func request(_ method: String, id: String?, params: [String: DSHValue]) -> DSHValue {
        var frame: [String: DSHValue] = [
            "jsonrpc": .string("2.0"), "method": .string(method), "params": .object(params)
        ]
        if let id { frame["id"] = .string(id) }
        return .object(frame)
    }

    private func transmit(_ frame: DSHValue) {
        guard let peer = connection else { return }
        Task {
            do { try await peer.send(frame) }
            catch {
                status = error.localizedDescription
                busy = false
            }
        }
    }

    private struct PermissionOption: Identifiable {
        let id: String
        let name: String

        init?(_ value: DSHValue) {
            guard let id = value["optionId"]?.string, let name = value["name"]?.string else { return nil }
            self.id = id
            self.name = name
        }
    }
}
