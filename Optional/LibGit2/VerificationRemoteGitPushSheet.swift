import DSHRuntime
import SwiftUI

@MainActor
struct VerificationRemoteGitPushSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var source = ""
    @State private var repository: String
    @State private var branch: String
    @State private var expected = ""
    @State private var local = ""
    @State private var approval: Approval?
    @State private var showingReview = false
    @State private var receipt: DSHRemoteGitPush.Receipt?
    @State private var task: Task<Void, Never>?
    @State private var failure: String?

    let workspace: DSHWorkspace
    let vault: DSHRemoteGitCredentialVault

    private struct Approval {
        let preview: DSHRemoteGitPush.Preview
        let reply: CheckedContinuation<Bool, Never>
    }

    init(workspace: DSHWorkspace, vault: DSHRemoteGitCredentialVault, repository: String, branch: String) {
        self.workspace = workspace
        self.vault = vault
        _repository = State(initialValue: repository)
        _branch = State(initialValue: branch)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("本机 Git") {
                    field("仓库路径（留空选根目录）", text: $source)
                    field("推送提交 SHA-1", text: $local)
                }
                .disabled(task != nil)
                Section("远端目标") {
                    field("HTTPS 仓库", text: $repository).keyboardType(.URL)
                    field("已有分支", text: $branch)
                    field("远端当前提交 SHA-1", text: $expected)
                }
                .disabled(task != nil)
                if let receipt {
                    Section("推送成功") {
                        LabeledContent("分支", value: receipt.branch)
                        Text(verbatim: receipt.commit).font(.footnote.monospaced()).textSelection(.enabled)
                    }
                }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                }
            }
            .navigationTitle("推送分支")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    icon("关闭", symbol: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    if task != nil {
                        icon("取消推送", symbol: "stop.circle") { task?.cancel() }
                    } else {
                        icon("审阅推送", symbol: "arrow.up.to.line") { start() }
                            .disabled([repository, branch, expected, local].contains(where: \.isEmpty))
                    }
                }
            }
            .sheet(isPresented: $showingReview, onDismiss: { resolve(false) }) {
                if let approval { review(approval.preview) }
            }
            .onDisappear {
                task?.cancel()
                resolve(false)
            }
        }
    }

    private func field(_ label: String, text: Binding<String>) -> some View {
        TextField(label, text: text).textInputAutocapitalization(.never).autocorrectionDisabled()
    }

    private func icon(_ label: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: symbol).labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
        }
    }

    private func review(_ preview: DSHRemoteGitPush.Preview) -> some View {
        let request = preview.request
        return NavigationStack {
            Form {
                Section("来源") {
                    LabeledContent("仓库路径", value: request.repositoryPath.isEmpty ? "/" : request.repositoryPath)
                    LabeledContent("本机分支", value: preview.localBranch)
                    LabeledContent("推送提交") {
                        Text(verbatim: request.localCommit).font(.footnote.monospaced()).textSelection(.enabled)
                    }
                }
                Section("目标") {
                    Text(verbatim: request.destination.url.absoluteString).textSelection(.enabled)
                    LabeledContent("远端分支", value: request.destination.branch)
                    LabeledContent("远端当前提交") {
                        Text(verbatim: request.expectedRemoteCommit).font(.footnote.monospaced()).textSelection(.enabled)
                    }
                    Label("使用此来源的已选凭据", systemImage: "key")
                }
            }
            .navigationTitle("确认快进推送")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    icon("取消", symbol: "xmark") { resolve(false) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    icon("确认推送", symbol: "arrow.up.to.line") { resolve(true) }
                }
            }
        }
    }

    private func start() {
        guard task == nil else { return }
        failure = nil
        receipt = nil
        do {
            let target = try DSHRemoteGit.Request(repository: repository.trimmingCharacters(in: .whitespacesAndNewlines),
                                                 branch: branch.trimmingCharacters(in: .whitespacesAndNewlines))
            guard let selection = try vault.selection(for: target) else {
                failure = "先在远程 Git 中为该来源保存凭据。"
                return
            }
            let selected = try DSHRemoteGit.Request(repository: target.url.absoluteString, branch: target.branch, credential: selection)
            let request = try DSHRemoteGitPush.Request(repositoryPath: source, destination: selected,
                expectedRemoteCommit: expected.trimmingCharacters(in: .whitespacesAndNewlines),
                localCommit: local.trimmingCharacters(in: .whitespacesAndNewlines))
            task = Task {
                defer { task = nil }
                do {
                    receipt = try await DSHRemoteGitPush(workspace: workspace, credentials: vault).push(request) { preview in
                        await confirm(preview)
                    }
                } catch is CancellationError {
                    return
                } catch DSHRemoteGitPush.Failure.outcomeUnknown {
                    failure = "推送结果待核对。请先读取远端分支。"
                } catch {
                    failure = error.localizedDescription
                }
            }
        } catch {
            failure = error.localizedDescription
        }
    }

    private func confirm(_ preview: DSHRemoteGitPush.Preview) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                guard !Task.isCancelled else {
                    reply.resume(returning: false)
                    return
                }
                approval = Approval(preview: preview, reply: reply)
                showingReview = true
            }
        } onCancel: {
            Task { @MainActor in resolve(false) }
        }
    }

    private func resolve(_ decision: Bool) {
        let reply = approval?.reply
        approval = nil
        showingReview = false
        reply?.resume(returning: decision)
    }
}
