import DSHRuntime
import SwiftUI

@MainActor
struct VerificationGitRepositoryMergeSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var repository = ""
    @State private var ours = ""
    @State private var theirs = ""
    @State private var author = ""
    @State private var email = ""
    @State private var message = "Merge commits"
    @State private var destination: DSHNativeGitRepositoryMerge.Destination = .newWorkspace
    @State private var task: Task<Void, Never>?
    @State private var approval: Approval?
    @State private var showingApproval = false
    @State private var receipt: DSHNativeGitRepositoryMerge.Receipt?
    @State private var contents: ResultContents?
    @State private var error: String?

    let workspace: DSHWorkspace

    private struct Approval {
        let preview: DSHNativeGitRepositoryMerge.Preview
        let reply: CheckedContinuation<Bool, Never>
    }

    private struct ResultContents: Identifiable {
        let id = UUID()
        let commits: [Commit]
        let files: [String]

        struct Commit: Decodable, Identifiable {
            let id: String
            let summary: String
            let parents: Int
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("源仓库") {
                    field("路径（留空选工作区根目录）", text: $repository)
                    field("当前提交 SHA-1", text: $ours)
                    field("另一提交 SHA-1", text: $theirs)
                }
                .disabled(task != nil)
                Section("合并提交") {
                    TextField("提交者", text: $author)
                    field("电子邮件", text: $email).keyboardType(.emailAddress)
                    TextField("提交说明", text: $message)
                }
                .disabled(task != nil)
                Picker("合并结果", selection: $destination) {
                    Text("独立工作区").tag(DSHNativeGitRepositoryMerge.Destination.newWorkspace)
                    Text("当前仓库的新分支").tag(DSHNativeGitRepositoryMerge.Destination.repositoryBranch)
                }
                .disabled(task != nil)
                if let receipt {
                    Section("合并结果") {
                        if receipt.destination == .repositoryBranch {
                            LabeledContent("新分支") { Text(verbatim: receipt.branch).textSelection(.enabled) }
                        } else {
                            Text(verbatim: receipt.workspaceID).textSelection(.enabled)
                        }
                        LabeledContent("提交") { gitID(receipt.commit) }
                        if receipt.destination == .newWorkspace {
                            Button("查看合并结果", systemImage: "folder") { inspect(receipt) }.disabled(task != nil)
                        }
                    }
                }
                if let error { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red) }
            }
            .navigationTitle("仓库合并")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
                ToolbarItem(placement: .primaryAction) {
                    if task != nil {
                        Button("取消", systemImage: "stop.circle") { task?.cancel() }.labelStyle(.iconOnly)
                    } else {
                        Button("预览仓库合并", systemImage: "arrow.triangle.merge") { start() }
                            .labelStyle(.iconOnly)
                            .disabled([ours, theirs, author, email, message].contains(where: \.isEmpty))
                    }
                }
            }
            .sheet(isPresented: $showingApproval, onDismiss: { resolve(false) }) {
                if let approval { review(approval.preview) }
            }
            .sheet(item: $contents) { result in
                NavigationStack {
                    List {
                        Section("提交") {
                            ForEach(result.commits) { commit in
                                VStack(alignment: .leading) {
                                    Text(verbatim: commit.summary)
                                    gitID(commit.id)
                                    Text("\(commit.parents) 个父提交").font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        }
                        Section("工作树") {
                            ForEach(result.files, id: \.self) { name in Label(name, systemImage: "doc") }
                        }
                    }
                    .navigationTitle("合并结果")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭", systemImage: "xmark") { contents = nil }.labelStyle(.iconOnly)
                        }
                    }
                }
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

    private func gitID(_ id: String) -> some View {
        Text(verbatim: id).font(.footnote.monospaced()).textSelection(.enabled)
    }

    private func review(_ preview: DSHNativeGitRepositoryMerge.Preview) -> some View {
        NavigationStack {
            Form {
                Section("源仓库") {
                    LabeledContent("路径", value: preview.sourceRepository.isEmpty ? "/" : preview.sourceRepository)
                    LabeledContent("分支", value: preview.sourceBranch)
                    LabeledContent("当前提交") { gitID(preview.request.ours) }
                    LabeledContent("另一提交") { gitID(preview.request.theirs) }
                    LabeledContent("共同祖先") { gitID(preview.mergeBase) }
                }
                Section("发布位置") {
                    if preview.destination == .repositoryBranch {
                        LabeledContent("新分支") { Text(verbatim: preview.resultBranch).textSelection(.enabled) }
                        Text("随后可将当前分支快进到这个合并提交。")
                    } else {
                        Text(verbatim: preview.resultWorkspaceID).textSelection(.enabled)
                    }
                    LabeledContent("结果树") { gitID(preview.resultTree) }
                    LabeledContent("提交者", value: preview.request.authorName)
                    LabeledContent("邮箱", value: preview.request.authorEmail)
                    Text(verbatim: preview.request.message)
                }
                Section("变更路径 · \(preview.changedPathCount)") {
                    ForEach(preview.changedPaths, id: \.self) { path in Text(verbatim: path) }
                }
            }
            .navigationTitle("确认合并提交")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", systemImage: "xmark") { resolve(false) }.labelStyle(.iconOnly)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(preview.destination == .repositoryBranch ? "创建合并分支" : "创建合并工作区",
                           systemImage: "checkmark") { resolve(true) }.labelStyle(.iconOnly)
                }
            }
        }
    }

    private func start() {
        guard task == nil else { return }
        error = nil
        receipt = nil
        do {
            let request = try DSHNativeGitRepositoryMerge.Request(ours: ours, theirs: theirs, authorName: author,
                                                                  authorEmail: email, message: message)
            let merger = DSHNativeGitRepositoryMerge(workspace: workspace, repositoryPath: repository)
            let selected = destination
            task = Task {
                defer { task = nil }
                do { receipt = try await merger.merge(request, destination: selected) { await confirm($0) } }
                catch is CancellationError { return }
                catch { self.error = error.localizedDescription }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func confirm(_ preview: DSHNativeGitRepositoryMerge.Preview) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                guard !Task.isCancelled else {
                    reply.resume(returning: false)
                    return
                }
                approval = Approval(preview: preview, reply: reply)
                showingApproval = true
            }
        } onCancel: {
            Task { @MainActor in resolve(false) }
        }
    }

    private func resolve(_ decision: Bool) {
        let reply = approval?.reply
        approval = nil
        showingApproval = false
        reply?.resume(returning: decision)
    }

    private func inspect(_ receipt: DSHNativeGitRepositoryMerge.Receipt) {
        guard task == nil else { return }
        error = nil
        task = Task {
            defer { task = nil }
            do {
                let result = try receipt.openWorkspace()
                let git = DSHNativeGit(workspace: result)
                guard let history = try await git.log(limit: 6, confirm: { $0.repositoryPath.isEmpty }) else { return }
                struct History: Decodable { let commits: [ResultContents.Commit] }
                let log = try JSONDecoder().decode(History.self, from: Data(history.utf8))
                let files = try await result.list().map(\.name).filter { $0 != ".git" }
                contents = ResultContents(commits: log.commits, files: files)
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
