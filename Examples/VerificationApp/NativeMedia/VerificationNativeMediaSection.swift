import DSHRuntime
import SwiftUI
import UniformTypeIdentifiers
import UIKit

@MainActor
struct VerificationNativeMediaSection: View {
    let workspace: DSHWorkspace
    let tools: VerificationNativeMediaTools
    @Environment(\.dismiss) private var dismiss
    @State private var files: [VerificationNativeMediaTools.Selection] = []
    @State private var picker = false
    @State private var importing = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if files.isEmpty {
                        ContentUnavailableView("未选择文件", systemImage: "doc.badge.plus")
                    }
                    ForEach(files) { file in fileRow(file) }
                    if importing { ProgressView("正在导入") }
                    if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                } footer: {
                    Text("选定文件后，将路径发给助手。每次工具调用仍需审批。导入的副本保存在工作区，授权在退出 App 后失效。")
                }
                if let packages = tools.pythonPackages(workspace: workspace) {
                    VerificationPythonPackagesSection(packages: packages, workspace: workspace)
                }
            }
            .navigationTitle("本机工具文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark").frame(minWidth: 44, minHeight: 44) }
                        .accessibilityLabel("关闭本机工具文件")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { picker = true } label: { Image(systemName: "plus").frame(minWidth: 44, minHeight: 44) }
                        .accessibilityLabel("从文件授权文本、音频或视频")
                        .disabled(importing)
                }
            }
        }
        .task { await refresh() }
        .fileImporter(isPresented: $picker, allowedContentTypes: [.plainText, .json, .commaSeparatedText, .audio, .movie],
                      onCompletion: didSelectDocument)
    }

    private func fileRow(_ file: VerificationNativeMediaTools.Selection) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Label(URL(fileURLWithPath: file.path).lastPathComponent,
                      systemImage: file.kind == .text ? "doc.text" : "waveform")
                Text(file.path)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            Menu {
                Button("复制路径", systemImage: "doc.on.doc") { UIPasteboard.general.string = file.path }
                Button("撤销授权", systemImage: "hand.raised", role: .destructive) {
                    Task { await tools.revoke(file.path, workspace: workspace); await refresh() }
                }
            } label: {
                Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("文件操作")
        }
    }

    private func refresh() async { files = await tools.selections(workspace: workspace) }

    private func didSelectDocument(_ result: Result<URL, Error>) {
        message = nil
        guard !importing else { return }
        importing = true
        Task {
            defer { importing = false }
            do {
                _ = try await tools.importFile(from: result.get(), workspace: workspace)
                await refresh()
            } catch { message = error.localizedDescription }
        }
    }
}
