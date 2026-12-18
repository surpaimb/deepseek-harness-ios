#if DSH_NATIVE_GIT
import DSHRuntime
import SwiftUI

@MainActor
final class VerificationNativeGitApproval: ObservableObject {
    struct Request: Identifiable {
        let id: UUID
        let preview: Preview
    }

    enum Preview {
        case inspection(DSHNativeGit.Preview)
        case fileMerge(DSHNativeGitFileMerge.Preview)
    }

    @Published private(set) var request: Request?
    private var reply: CheckedContinuation<Bool, Never>?

    func tools(workspace: DSHWorkspace) -> [DSHHostTool] {
        let inspection = DSHNativeGit(workspace: workspace).hostTool { [weak self] preview in
            guard let self else { return false }
            return try await self.requestConfirmation(.inspection(preview))
        }
        let merge = DSHNativeGitFileMerge(workspace: workspace).hostTool { [weak self] preview in
            guard let self else { return false }
            return try await self.requestConfirmation(.fileMerge(preview))
        }
        return [inspection, merge]
    }

    func answer(id: UUID, accepted: Bool) {
        guard request?.id == id else { return }
        let response = reply
        request = nil
        reply = nil
        response?.resume(returning: accepted)
    }

    private func requestConfirmation(_ preview: Preview) async throws -> Bool {
        try Task.checkCancellation()
        guard request == nil else { return false }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                reply = continuation
                request = .init(id: id, preview: preview)
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.answer(id: id, accepted: false) }
        }
    }
}

@MainActor
struct VerificationNativeGitReview: View {
    @ObservedObject var approval: VerificationNativeGitApproval

    var body: some View {
        if let request = approval.request {
            Section("原生 Git 审批") {
                switch request.preview {
                case .inspection(let preview):
                    switch preview.operation {
                    case .log:
                        Label("读取最近 \(preview.limit) 条提交", systemImage: "clock.arrow.circlepath")
                    case .mergePreview:
                        Label("预览三方合并", systemImage: "arrow.triangle.merge")
                        if let ours = preview.ours { LabeledContent("当前提交", value: ours) }
                        if let theirs = preview.theirs { LabeledContent("合并来源", value: theirs) }
                    case .diff:
                        Label("比较提交中的文件", systemImage: "plus.forwardslash.minus")
                        LabeledContent("仓库", value: preview.repositoryPath.isEmpty ? "当前工作区" : preview.repositoryPath)
                        if let file = preview.filePath { LabeledContent("文件", value: file) }
                        if let ours = preview.ours { LabeledContent("旧提交", value: ours) }
                        if let theirs = preview.theirs { LabeledContent("新提交", value: theirs) }
                    }
                case .fileMerge(let preview):
                    Label("合并并另存", systemImage: "arrow.triangle.merge")
                    LabeledContent("基线", value: preview.request.basePath)
                    LabeledContent("当前", value: preview.request.currentPath)
                    LabeledContent("另一版本", value: preview.request.incomingPath)
                    LabeledContent("新文件", value: preview.request.destinationPath)
                    DisclosureGroup(preview.resultPreviewIsPartial ? "结果节选" : "结果预览") {
                        Text(preview.resultPreview).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                    }
                }
                Button("允许", systemImage: "checkmark.circle") { approval.answer(id: request.id, accepted: true) }
                Button("拒绝", systemImage: "xmark.circle", role: .destructive) { approval.answer(id: request.id, accepted: false) }
            }
        }
    }
}
#endif
