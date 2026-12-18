import DSHRuntime
import SwiftUI

@MainActor
struct VerificationRemoteGitSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var repository = ""
    @State private var branch = "main"
    @State private var checkout = false
    @State private var useCredential = false
    @State private var credentialEditor: CredentialTarget?
    @State private var showingPush = false
    @State private var pending: DSHRemoteGit.Request?
    @State private var task: Task<Void, Never>?
    @State private var receipt: DSHRemoteGit.Receipt?
    @State private var history: History?
    @State private var error: String?

    let workspace: DSHWorkspace
    var onFetched: @MainActor (DSHRemoteGit.Receipt) -> Void = { _ in }

    private struct CredentialTarget: Identifiable {
        let request: DSHRemoteGit.Request
        let vault: DSHRemoteGitCredentialVault
        var id: String { request.origin }
    }

    private struct History: Decodable, Identifiable {
        let commits: [Commit]
        let id = UUID()
        private enum CodingKeys: String, CodingKey { case commits }

        struct Commit: Decodable, Identifiable {
            let id: String
            let summary: String
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("远程 Git") {
                    TextField("HTTPS 仓库", text: $repository)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("分支", text: $branch)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Toggle(isOn: $checkout) { Label("检出文件", systemImage: "folder.badge.plus") }
                    Toggle(isOn: $useCredential) { Label("使用凭据", systemImage: "key") }
                    if useCredential {
                        Button("管理此来源", systemImage: "key.shield") { manageCredentials() }
                            .disabled(repository.isEmpty)
                    }
                }
                .disabled(task != nil)
                if task != nil { ProgressView("正在读取") }
                if let receipt {
                    Section("已保存到工作区") {
                        Text(receipt.repositoryPath).textSelection(.enabled)
                        LabeledContent("提交") {
                            Text(receipt.commitID).fontDesign(.monospaced).textSelection(.enabled)
                        }
                        Button("查看提交历史", systemImage: "clock.arrow.circlepath") { openHistory(receipt) }
                            .disabled(task != nil)
                    }
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                }
            }
            .navigationTitle("远程 Git")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
                ToolbarItem(placement: .secondaryAction) {
                    Button("推送分支", systemImage: "arrow.up.to.line") { showingPush = true }
                        .disabled(task != nil)
                }
                ToolbarItem(placement: .primaryAction) {
                    if task != nil {
                        Button("取消读取", systemImage: "stop.circle") { task?.cancel() }.labelStyle(.iconOnly)
                    } else {
                        Button("读取分支", systemImage: "arrow.down.to.line") { review() }
                            .labelStyle(.iconOnly)
                            .disabled(repository.isEmpty || branch.isEmpty)
                    }
                }
            }
            .confirmationDialog("读取 Git 分支？",
                                isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                                titleVisibility: .visible, presenting: pending) { request in
                Button("读取") { fetch(request) }
            } message: { request in
                let action = request.checkout ? "下载快照并检出普通文件" : "下载分支快照"
                let credential = request.credential == nil ? "" : "\n使用此来源的已选凭据。"
                Text(verbatim: "\(request.url.absoluteString)\n分支 \(request.branch)\n\(action)，下载最多 24 MiB。\(credential)")
            }
            .sheet(item: $credentialEditor) { target in
                VerificationRemoteGitCredentialEditor(request: target.request, vault: target.vault)
            }
            .sheet(isPresented: $showingPush) {
                if let credentials = try? vault() {
                    VerificationRemoteGitPushSheet(workspace: workspace, vault: credentials, repository: repository, branch: branch)
                }
            }
            .sheet(item: $history) { item in
                NavigationStack {
                    List(item.commits) { commit in
                        VStack(alignment: .leading) {
                            Text(commit.summary)
                            Text(commit.id).font(.footnote.monospaced()).foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .navigationTitle("提交历史")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭", systemImage: "xmark") { history = nil }.labelStyle(.iconOnly)
                        }
                    }
                }
            }
            .onDisappear { task?.cancel() }
        }
    }

    private func review() {
        error = nil
        do {
            let request = try makeRequest()
            if useCredential {
                guard let selection = try vault().selection(for: request) else { throw DSHRemoteGit.Failure.credentialsRequired }
                pending = try DSHRemoteGit.Request(repository: request.url.absoluteString, branch: request.branch,
                                                   checkout: request.checkout, credential: selection)
            } else {
                pending = request
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func manageCredentials() {
        error = nil
        do {
            credentialEditor = try CredentialTarget(request: makeRequest(), vault: vault())
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func makeRequest() throws -> DSHRemoteGit.Request {
        try DSHRemoteGit.Request(repository: repository.trimmingCharacters(in: .whitespacesAndNewlines),
                                 branch: branch.trimmingCharacters(in: .whitespacesAndNewlines), checkout: checkout)
    }

    private func vault() throws -> DSHRemoteGitCredentialVault {
        try DSHRemoteGitCredentialVault(hostBundleID: Bundle.main.bundleIdentifier ?? "dsh-ios-runtime",
                                        accountScope: workspace.rootURL.lastPathComponent)
    }

    private func fetch(_ request: DSHRemoteGit.Request) {
        guard task == nil else { return }
        error = nil
        task = Task {
            defer { task = nil }
            do {
                let downloader = DSHRemoteGit(workspace: workspace, credentials: request.credential == nil ? nil : try vault())
                guard let result = try await downloader.fetch(request, confirm: { $0 == request }) else { return }
                receipt = result
                onFetched(result)
            } catch is CancellationError {
                error = "已取消读取。"
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func openHistory(_ receipt: DSHRemoteGit.Receipt) {
        guard task == nil else { return }
        error = nil
        task = Task {
            defer { task = nil }
            do {
                let local = DSHNativeGit(workspace: workspace, repositoryPath: receipt.repositoryPath)
                guard let result = try await local.log(limit: 10, confirm: { $0.repositoryPath == receipt.repositoryPath }) else { return }
                history = try JSONDecoder().decode(History.self, from: Data(result.utf8))
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

@MainActor
private struct VerificationRemoteGitCredentialEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var username = ""
    @State private var secret = ""
    @State private var saved = false
    @State private var removing = false
    @State private var error: String?

    let request: DSHRemoteGit.Request
    let vault: DSHRemoteGitCredentialVault

    var body: some View {
        NavigationStack {
            Form {
                Section("来源") {
                    Text(verbatim: request.origin).textSelection(.enabled)
                    if saved { Label("已保存凭据", systemImage: "key.fill") }
                }
                Section("访问凭据") {
                    TextField("用户名", text: $username)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("访问令牌", text: $secret)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                if saved {
                    Button("移除已保存凭据", systemImage: "trash", role: .destructive) { removing = true }
                }
                if let error { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red) }
            }
            .navigationTitle("Git 凭据")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存凭据", systemImage: "checkmark") { save() }.labelStyle(.iconOnly)
                        .disabled(username.isEmpty || secret.isEmpty)
                }
            }
            .confirmationDialog("移除此来源的凭据？", isPresented: $removing, titleVisibility: .visible) {
                Button("移除", role: .destructive) { remove() }
            }
            .task {
                do { saved = try vault.selection(for: request) != nil }
                catch { self.error = error.localizedDescription }
            }
            .onDisappear { secret = "" }
        }
    }

    private func save() {
        do {
            try vault.save(username: username, secret: secret, for: request)
            secret = ""
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func remove() {
        do {
            try vault.remove(for: request)
            saved = false
            secret = ""
        } catch {
            self.error = error.localizedDescription
        }
    }
}
