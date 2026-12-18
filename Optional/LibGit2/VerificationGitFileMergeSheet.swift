import DSHRuntime
import SwiftUI

@MainActor
struct VerificationGitFileMergeSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var base = ""
    @State private var current = ""
    @State private var incoming = ""
    @State private var output = ""
    @State private var task: Task<Void, Never>?
    @State private var receipt: DSHNativeGitFileMerge.Receipt?
    @State private var failure: String?
    @State private var review: Review?
    @State private var presentingReview = false

    let workspace: DSHWorkspace

    private struct Review {
        let preview: DSHNativeGitFileMerge.Preview
        let reply: CheckedContinuation<Bool, Never>
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("工作区文本") {
                    pathField("共同基线", value: $base)
                    pathField("当前版本", value: $current)
                    pathField("另一版本", value: $incoming)
                }
                Section("新文件") {
                    pathField("保存路径", value: $output)
                }
                if let receipt {
                    Label(receipt.path, systemImage: "checkmark.circle")
                        .textSelection(.enabled)
                        .accessibilityLabel("已保存到 \(receipt.path)")
                }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                }
            }
            .disabled(task != nil)
            .navigationTitle("文件合并")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
                ToolbarItem(placement: .primaryAction) {
                    if task != nil {
                        Button("取消合并", systemImage: "stop.circle") { task?.cancel() }.labelStyle(.iconOnly)
                    } else {
                        Button("预览合并", systemImage: "arrow.triangle.merge") { start() }
                            .labelStyle(.iconOnly)
                            .disabled([base, current, incoming, output].contains(where: \.isEmpty))
                    }
                }
            }
            .sheet(isPresented: $presentingReview, onDismiss: { resolve(false) }) {
                if let review { reviewSheet(review.preview) }
            }
            .onDisappear {
                task?.cancel()
                resolve(false)
            }
        }
    }

    private func pathField(_ label: String, value: Binding<String>) -> some View {
        TextField(label, text: value)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .accessibilityHint("工作区相对路径")
    }

    private func reviewSheet(_ preview: DSHNativeGitFileMerge.Preview) -> some View {
        NavigationStack {
            Form {
                Section("使用的文件") {
                    LabeledContent("基线", value: preview.request.basePath)
                    LabeledContent("当前版本", value: preview.request.currentPath)
                    LabeledContent("另一版本", value: preview.request.incomingPath)
                }
                Section("新文件") {
                    Text(verbatim: preview.request.destinationPath)
                    LabeledContent("文件大小", value: ByteCountFormatter.string(fromByteCount: Int64(preview.resultBytes),
                                                                                countStyle: .file))
                }
                DisclosureGroup("SHA-256 校验") {
                    ForEach(Array(preview.inputs.enumerated()), id: \.offset) { _, input in
                        VStack(alignment: .leading) {
                            Text(verbatim: input.path)
                            Text(verbatim: input.sha256).font(.footnote.monospaced()).textSelection(.enabled)
                        }
                    }
                    LabeledContent("合并结果") {
                        Text(verbatim: preview.resultSHA256).font(.footnote.monospaced()).textSelection(.enabled)
                    }
                }
                Section(preview.resultPreviewIsPartial ? "结果节选" : "合并结果") {
                    if preview.resultBytes == 0 { Text("空文件").foregroundStyle(.secondary) }
                    else { Text(verbatim: preview.resultPreview).font(.body.monospaced()).textSelection(.enabled) }
                }
            }
            .navigationTitle("确认保存")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", systemImage: "xmark") { resolve(false) }.labelStyle(.iconOnly)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存新文件", systemImage: "square.and.arrow.down") { resolve(true) }
                        .labelStyle(.iconOnly)
                }
            }
        }
    }

    private func start() {
        guard task == nil else { return }
        failure = nil
        receipt = nil
        do {
            let request = try DSHNativeGitFileMerge.Request(basePath: base, currentPath: current, incomingPath: incoming,
                                                            destinationPath: output)
            task = Task {
                defer { task = nil }
                do {
                    receipt = try await DSHNativeGitFileMerge(workspace: workspace).merge(request) { preview in
                        await confirm(preview)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    failure = error.localizedDescription
                }
            }
        } catch {
            failure = error.localizedDescription
        }
    }

    private func confirm(_ preview: DSHNativeGitFileMerge.Preview) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                guard !Task.isCancelled else {
                    reply.resume(returning: false)
                    return
                }
                review = Review(preview: preview, reply: reply)
                presentingReview = true
            }
        } onCancel: {
            Task { @MainActor in resolve(false) }
        }
    }

    private func resolve(_ decision: Bool) {
        let response = review?.reply
        review = nil
        presentingReview = false
        response?.resume(returning: decision)
    }
}
