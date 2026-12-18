import DSHWatchSupport
import SwiftUI

@main
struct WatchApp: App {
    @StateObject private var client = DSHWatchClient()

    var body: some Scene {
        WindowGroup {
            SessionView(client: client)
        }
    }
}

private struct SessionView: View {
    @ObservedObject var client: DSHWatchClient
    @State private var selectedApproval: DSHWatchApproval?
    @State private var message: String?
    #if DEBUG && targetEnvironment(simulator) && DSH_WATCH_COMPANION_SMOKE
    @State private var smokeStarted = false
    #endif

    var body: some View {
        List {
            if let progress = client.progress {
                Label(phase(progress.phase), systemImage: "waveform.path")
                if let percent = progress.percentComplete {
                    ProgressView(value: Double(percent), total: 100)
                        .accessibilityLabel("会话进度")
                }
            }
            if client.status != .connected(reachable: true) {
                Label(connectionStatus, systemImage: "iphone.slash")
            }
            if let message {
                Text(message).accessibilityAddTraits(.updatesFrequently)
            }
            ForEach(client.approvals) { approval in
                HStack {
                    Text(approval.sessionID.uuidString.prefix(4))
                        .font(.caption.monospaced())
                        .accessibilityLabel("会话 \(approval.sessionID.uuidString.prefix(4))")
                    Spacer()
                    Button {
                        selectedApproval = approval
                    } label: {
                        Image(systemName: "checkmark.circle")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("允许一次")
                    .accessibilityHint("打开确认对话框")
                    Button {
                        submit(approval, choice: .deny)
                    } label: {
                        Image(systemName: "xmark.circle")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("拒绝")
                }
                .buttonStyle(.borderless)
                .disabled(client.status != .connected(reachable: true))
            }
            if client.progress == nil, client.approvals.isEmpty, client.status == .connected(reachable: true) {
                Text("暂无会话")
            }
        }
        .navigationTitle("DSH")
        .task {
            do { try client.activate() }
            catch { message = "无法启动手表中继" }
            #if DEBUG && targetEnvironment(simulator) && DSH_WATCH_COMPANION_SMOKE
            if let run = WatchSmokeRun(), let choice = run.mode.choice { await exercise(run, choice: choice) }
            #endif
        }
        .confirmationDialog("请先在 iPhone 核对操作", isPresented: Binding(
            get: { selectedApproval != nil },
            set: { if !$0 { selectedApproval = nil } }
        ), titleVisibility: .visible, presenting: selectedApproval) { approval in
            Button("已核对，允许一次") { submit(approval, choice: .allowOnce) }
            Button("取消", role: .cancel) { selectedApproval = nil }
        }
    }

    private var connectionStatus: String {
        switch client.status {
        case .unsupported: "此设备不支持连接"
        case .inactive: "正在连接 iPhone"
        case .phoneAppMissing: "请安装 iPhone 配套 App"
        case .connected: "iPhone 当前不可达"
        }
    }

    private func phase(_ phase: DSHWatchProgress.Phase) -> String {
        switch phase {
        case .running: "运行中"
        case .waitingForApproval: "等待审批"
        case .completed: "已完成"
        case .failed: "已终止"
        }
    }

    private func submit(_ approval: DSHWatchApproval, choice: DSHWatchDecision.Choice) {
        selectedApproval = nil
        Task {
            do {
                let receipt = try await client.respond(to: approval.id, choice: choice)
                switch receipt.status {
                case .accepted: message = "iPhone 已接收决定"
                case .noLongerPending: message = "审批已结束"
                case .unavailable, .invalid: message = "请在 iPhone 查看审批"
                }
            } catch DSHWatchClientError.noLongerPending {
                message = "审批已结束"
            } catch {
                message = "未收到回执，请查看 iPhone"
            }
        }
    }

    #if DEBUG && targetEnvironment(simulator) && DSH_WATCH_COMPANION_SMOKE
    private func exercise(_ run: WatchSmokeRun, choice: DSHWatchDecision.Choice) async {
        guard !smokeStarted else { return }
        smokeStarted = true
        let reachable = await run.wait(timeout: 25) { client.status == .connected(reachable: true) }
        guard reachable else { record(run, ["pairedAndReachable": false]); return }
        let progressReceived = await run.wait(timeout: 25) {
            client.progress == .init(sessionID: run.id, phase: .waitingForApproval, percentComplete: 40)
                && client.approvals.contains { $0.sessionID == run.id }
        }
        guard progressReceived, let approval = client.approvals.first(where: { $0.sessionID == run.id }) else {
            record(run, ["pairedAndReachable": true, "progressReceived": false]); return
        }
        var acceptedReceipt = false
        do {
            let receipt = try await client.respond(to: approval.id, choice: choice)
            acceptedReceipt = receipt.status == .accepted && receipt.approvalID == approval.id && receipt.sessionID == run.id
        } catch {
            message = "未收到回执，请查看 iPhone"
        }
        let terminalProgressReceived = await run.wait(timeout: 15) {
            client.progress == .init(sessionID: run.id, phase: run.mode.finalPhase,
                                     percentComplete: choice == .allowOnce ? 100 : nil)
                && !client.approvals.contains { $0.id == approval.id }
        }
        record(run, [
            "pairedAndReachable": reachable,
            "progressReceived": progressReceived,
            "acceptedReceipt": acceptedReceipt,
            "terminalProgressReceived": terminalProgressReceived,
        ], approval: approval.id)
    }

    private func record(_ run: WatchSmokeRun, _ checks: [String: Bool], approval: UUID? = nil) {
        do { try run.record(checks: checks, approval: approval) }
        catch { message = "无法写入测试报告" }
    }
    #endif
}
