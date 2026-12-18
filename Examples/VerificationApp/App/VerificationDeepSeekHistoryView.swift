import DSHRuntime
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct VerificationDeepSeekHistoryView: View {
    let client: DSHClient
    let onOpenSession: (String) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var choosing = false
    @State private var archive: Archive?
    @State private var preview: DSHDeepSeekHistoryBranchPreview?
    @State private var selected: [DSHDeepSeekHistoryBranchSelection] = []
    @State private var imported: DSHDeepSeekHistoryImportResult?
    @State private var action: Action?
    @State private var notice: String?

    private nonisolated static let maximumBytes = 10 * 1024 * 1024
    private static let maximumSelections = 32

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                Form {
                    fileSection
                    if let action { ProgressView(action.label).accessibilityIdentifier("deepseek-history-import-progress") }
                    if let notice {
                        Label(notice, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("deepseek-history-import-error")
                            .id(ScrollTarget.notice)
                    }
                    if let imported { importSummary(imported) }
                    if let preview { branchSections(preview) }
                }
                .onChange(of: notice) { _, value in
                    if value != nil { scroll.scrollTo(ScrollTarget.notice, anchor: .top) }
                }
                .onChange(of: imported) { _, value in
                    if value != nil { scroll.scrollTo(ScrollTarget.summary, anchor: .top) }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { branchAction }
            .navigationTitle("导入 DeepSeek 历史")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Label("关闭", systemImage: "xmark")
                            .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                    }
                    .disabled(action != nil)
                    .accessibilityIdentifier("deepseek-history-close")
                }
            }
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.zip, .json], onCompletion: chooseFile)
        }
        .interactiveDismissDisabled(action != nil)
    }

    private var fileSection: some View {
        Section {
            Button("选择导出文件", systemImage: "folder") { choosing = true }
                .disabled(action != nil)
                .accessibilityIdentifier("deepseek-history-choose-file")
            if let archive {
                Label(archive.name, systemImage: "doc")
                    .lineLimit(1)
                    .accessibilityIdentifier("deepseek-history-selected-file")
                Button("导入当前分支", systemImage: "tray.and.arrow.down") { importCurrent(archive) }
                    .disabled(action != nil)
                    .accessibilityIdentifier("deepseek-history-import-current")
                if archive.isZIP && preview == nil {
                    Button("预览其他分支", systemImage: "arrow.triangle.branch") { loadPreview(archive) }
                        .disabled(action != nil)
                        .accessibilityIdentifier("deepseek-history-preview-branches")
                }
            }
        }
    }

    @ViewBuilder
    private func branchSections(_ preview: DSHDeepSeekHistoryBranchPreview) -> some View {
        let conversations = preview.conversations.filter { !$0.branches.isEmpty }
        if conversations.isEmpty {
            Section { Text("此归档没有其他分支") }
        } else {
            ForEach(conversations) { conversation in
                Section {
                    ForEach(conversation.branches) { branch in branchRow(branch, in: conversation) }
                } header: {
                    Text(conversation.title.isEmpty ? "DeepSeek 会话" : conversation.title)
                } footer: {
                    Text("当前分支 #\(conversation.currentMessageID)")
                }
            }
        }
    }

    @ViewBuilder
    private var branchAction: some View {
        if let archive, let preview, preview.conversations.contains(where: { !$0.branches.isEmpty }) {
            Button {
                importBranches(archive, preview: preview)
            } label: {
                Label("导入所选分支（\(selected.count)）", systemImage: "checkmark.circle")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(action != nil || selected.isEmpty)
            .accessibilityLabel("导入所选分支")
            .accessibilityValue("\(selected.count)")
            .accessibilityIdentifier("deepseek-history-import-branches")
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    private func branchRow(
        _ branch: DSHDeepSeekHistoryBranchPreview.Branch, in conversation: DSHDeepSeekHistoryBranchPreview.Conversation
    ) -> some View {
        let choice = DSHDeepSeekHistoryBranchSelection(conversationID: conversation.id, endMessageID: branch.id)
        let checked = selected.contains(choice)
        let title = "分支 #\(branch.id)"
        return Button {
            if let index = selected.firstIndex(of: choice) {
                selected.remove(at: index)
            } else if selected.count < Self.maximumSelections {
                selected.append(choice)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.subheadline)
                    if !branch.excerpt.isEmpty {
                        Text(branch.excerpt).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(action != nil || (!checked && selected.count == Self.maximumSelections))
        .accessibilityLabel(branch.excerpt.isEmpty ? title : "\(title)，\(branch.excerpt)")
        .accessibilityValue(checked ? "已选择" : "未选择")
        .accessibilityAddTraits(checked ? .isSelected : [])
        .accessibilityIdentifier("deepseek-history-branch-\(conversation.id)-\(branch.id)")
    }

    private func importSummary(_ result: DSHDeepSeekHistoryImportResult) -> some View {
        let count = result.sessions.filter { $0.status == .imported }.count
        let images = result.sessions.reduce(0) { $0 + $1.storedImages }
        return Section {
            Label("导入 \(count) · 已存在 \(result.sessions.count - count)", systemImage: "checkmark.circle")
                .accessibilityIdentifier("deepseek-history-import-summary")
                .id(ScrollTarget.summary)
            if images > 0 { Label("图片 \(images)", systemImage: "photo") }
            ForEach(result.sessions, id: \.sessionID) { session in
                let title = session.title.isEmpty ? "DeepSeek 会话" : session.title
                Button {
                    perform(.open) {
                        try await onOpenSession(session.sessionID)
                        dismiss()
                    }
                } label: {
                    Label(title, systemImage: "arrow.up.right.circle")
                        .frame(minHeight: 44)
                }
                .disabled(action != nil)
                .accessibilityLabel("打开 \(title)")
                .accessibilityValue(session.status == .imported ? "已导入" : "已存在")
                .accessibilityIdentifier("deepseek-history-result-\(session.sessionID)")
            }
        }
    }

    private func chooseFile(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            perform(.read) {
                archive = nil
                preview = nil
                selected.removeAll()
                imported = nil
                archive = try await Task.detached(priority: .userInitiated) { try Self.readArchive(url) }.value
            }
        case .failure(let error):
            if (error as? CocoaError)?.code != .userCancelled { notice = error.localizedDescription }
        }
    }

    private func loadPreview(_ archive: Archive) {
        perform(.preview) { preview = try await client.previewDeepSeekHistoryBranches(from: archive.data) }
    }

    private func importCurrent(_ archive: Archive) {
        perform(.write) { imported = try await client.importDeepSeekHistory(from: archive.data) }
    }

    private func importBranches(_ archive: Archive, preview: DSHDeepSeekHistoryBranchPreview) {
        let selections = selected
        guard !selections.isEmpty else { return }
        perform(.write) {
            imported = try await client.importDeepSeekHistoryBranches(from: archive.data, preview: preview, selecting: selections)
        }
    }

    private func perform(_ step: Action, operation: @escaping @MainActor () async throws -> Void) {
        guard action == nil else { return }
        action = step
        notice = nil
        Task { @MainActor in
            defer { action = nil }
            do { try await operation() }
            catch let error as DSHRPCError where error.message == "Branch selection requires a DeepSeek v3 ZIP" {
                notice = "此归档可直接导入，分支预览仅支持 DeepSeek v3 ZIP。"
            }
            catch { notice = error.localizedDescription }
        }
    }

    private nonisolated static func readArchive(_ url: URL) throws -> Archive {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { throw ArchiveError.invalidFile }
        if let size = info.fileSize, size > maximumBytes { throw ArchiveError.tooLarge }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount: min(maximumBytes + 1 - data.count, 64 * 1024)), !chunk.isEmpty {
            data.append(chunk)
            if data.count > maximumBytes { throw ArchiveError.tooLarge }
        }
        guard !data.isEmpty else { throw ArchiveError.invalidFile }
        return Archive(name: url.lastPathComponent, data: data)
    }

    private struct Archive: Sendable {
        let name: String
        let data: Data
        var isZIP: Bool { data.starts(with: [0x50, 0x4b]) }
    }

    private enum ScrollTarget: Hashable { case notice, summary }

    private enum Action {
        case read, preview, write, open

        var label: String {
            switch self {
            case .read: "正在读取"
            case .preview: "正在预览"
            case .write: "正在导入"
            case .open: "正在打开会话"
            }
        }
    }

    private enum ArchiveError: LocalizedError {
        case invalidFile, tooLarge

        var errorDescription: String? {
            switch self {
            case .invalidFile: "请选择非空的 DeepSeek 导出文件。"
            case .tooLarge: "DeepSeek 导出文件超过 10 MiB。"
            }
        }
    }
}
