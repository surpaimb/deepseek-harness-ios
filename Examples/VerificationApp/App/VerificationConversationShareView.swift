import CoreTransferable
import DSHRuntime
import SwiftUI
import UniformTypeIdentifiers

struct VerificationConversationShareView: View {
    let client: DSHClient
    let sessionID: String

    @Environment(\.dismiss) private var dismiss
    @State private var history: DSHConversationShareHistory?
    @State private var snippets: [String: String] = [:]
    @State private var selected: Set<String> = []
    @State private var preparing = false
    @State private var output: Output?
    @State private var failure: String?

    private struct Attachment: Transferable {
        let data: Data

        static var transferRepresentation: some TransferRepresentation {
            DataRepresentation(exportedContentType: .png) { $0.data }
                .suggestedFileName("DSH-Conversation")
        }
    }

    private struct Output {
        let item: Attachment
        let image: UIImage
        let redactionCount: Int
    }

    var body: some View {
        NavigationStack {
            Group {
                if let output {
                    preview(output)
                } else if let history {
                    selection(history)
                } else if let failure {
                    ContentUnavailableView(failure, systemImage: "exclamationmark.circle")
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(output == nil ? "分享会话" : "确认分享")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if output == nil {
                        Button { dismiss() } label: { Image(systemName: "xmark") }
                            .accessibilityLabel("关闭会话分享")
                            .disabled(preparing)
                    } else {
                        Button { output = nil } label: { Image(systemName: "chevron.backward") }
                            .accessibilityLabel("返回选择轮次")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if let output {
                        ShareLink(item: output.item, preview: SharePreview("会话长图", image: Image(uiImage: output.image))) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("分享会话图片")
                    } else if preparing {
                        ProgressView()
                    } else if let history, !history.turns.isEmpty {
                        Button { Task { await render(history.turns) } } label: { Image(systemName: "checkmark") }
                            .accessibilityLabel("预览分享图片")
                            .disabled(selected.isEmpty)
                    }
                }
            }
            .task(id: sessionID, load)
        }
        .interactiveDismissDisabled(preparing)
    }

    private func selection(_ history: DSHConversationShareHistory) -> some View {
        List {
            if history.turns.isEmpty {
                ContentUnavailableView("暂无可分享轮次", systemImage: "text.bubble")
            } else {
                Section {
                    ForEach(history.turns) { turn in
                        let included = selected.contains(turn.id)
                        Button {
                            if selected.remove(turn.id) == nil { selected.insert(turn.id) }
                            failure = nil
                        } label: {
                            Label(snippets[turn.id] ?? "会话轮次", systemImage: included ? "checkmark.circle.fill" : "circle")
                                .lineLimit(3)
                                .frame(minHeight: 44, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(included ? .isSelected : [])
                        .accessibilityIdentifier("conversation-share-turn-\(turn.id)")
                        .disabled(preparing || (!included && selected.count >= DSHConversationShareImage.maximumSelectedTurns))
                    }
                } header: {
                    Text("选择轮次（\(selected.count) / \(DSHConversationShareImage.maximumSelectedTurns)）")
                }
            }
            if history.omittedTurnCount > 0 {
                Text("有 \(history.omittedTurnCount) 个轮次超出单次分享范围。").foregroundStyle(.secondary)
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            }
        }
    }

    private func preview(_ output: Output) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(output.redactionCount == 0 ? "分享前请检查图片中的敏感内容。" :
                    "已遮盖 \(output.redactionCount) 处常见凭据。分享前请检查图片。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Image(uiImage: output.image)
                    .resizable()
                    .scaledToFit()
                    .accessibilityLabel("选中轮次的会话图片")
                    .accessibilityIdentifier("conversation-share-preview")
            }
            .padding()
        }
    }

    private func load() async {
        do {
            let loaded = try await client.conversationShareHistory(sessionID: sessionID)
            let summaries = try await Task.detached(priority: .userInitiated) {
                try Dictionary(uniqueKeysWithValues: loaded.turns.map { turn in
                    let text = turn.messages.first?.text ?? ""
                    let filtered = try DSHConversationShareImage.redactedDisplayText(text)
                    return (turn.id, String(filtered.prefix(220)))
                })
            }.value
            try Task.checkCancellation()
            snippets = summaries
            history = loaded
        } catch is CancellationError {
        } catch { failure = error.localizedDescription }
    }

    private func render(_ turns: [DSHConversationShareTurn]) async {
        guard !preparing, !selected.isEmpty else { return }
        preparing = true
        defer { preparing = false }
        failure = nil
        let ids = selected
        do {
            let (preview, data) = try await Task.detached(priority: .userInitiated) {
                let preview = try DSHConversationShareImage.prepare(turns: turns, selectedTurnIDs: ids)
                return (preview, try preview.png())
            }.value
            try Task.checkCancellation()
            guard let image = UIImage(data: data) else { throw DSHTransportError.unexpectedResponse }
            output = Output(item: .init(data: data), image: image, redactionCount: preview.redactionCount)
        } catch is CancellationError {
        } catch { failure = error.localizedDescription }
    }
}
