import DSHRuntime
import SwiftUI

@MainActor
struct VerificationImageInspirationView: View {
    let client: DSHClient
    let actionTitle: String
    let onPick: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var keyword = ""
    @State private var phase: Phase = .loading
    @State private var picked = false

    private enum Phase {
        case loading
        case unavailable
        case disabled
        case results(DSHImageStudioInspirationSearch)
        case failure(String)
    }

    var body: some View {
        NavigationStack {
            List { content }
                .navigationTitle("图片灵感")
                .navigationBarTitleDisplayMode(.inline)
                .searchable(text: $keyword, placement: .navigationBarDrawer(displayMode: .always), prompt: "标题、分类或关键词")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { dismiss() } label: {
                            Label("关闭图片灵感", systemImage: "xmark")
                                .labelStyle(.iconOnly)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                    }
                }
                .task(id: keyword) { await search(for: keyword) }
                .refreshable { await search(for: keyword) }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            ProgressView("正在搜索")
        case .unavailable:
            ContentUnavailableView("图片灵感不可用", systemImage: "sparkles",
                                   description: Text("当前构建未随包提供灵感库。"))
        case .disabled:
            ContentUnavailableView("图片灵感未启用", systemImage: "puzzlepiece.extension",
                                   description: Text("在「随包插件」中安装并启用 dsh-image-gen。"))
        case .failure(let message):
            ContentUnavailableView("搜索失败", systemImage: "exclamationmark.circle", description: Text(message))
        case .results(let result):
            if result.hits.isEmpty {
                ContentUnavailableView.search(text: keyword)
            } else {
                Section {
                    ForEach(result.hits) { hit in
                        NavigationLink {
                            detail(hit, source: result.source)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(hit.title)
                                Text(hit.category).font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(minHeight: 44, alignment: .leading)
                        }
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if result.total > result.hits.count {
                            Text("显示前 \(result.hits.count) 条，共 \(result.total) 条")
                        }
                        credit(result.source)
                    }
                }
            }
        }
    }

    private func detail(_ hit: DSHImageStudioInspirationSearch.Hit,
                        source: DSHImageStudioInspirationSearch.Source) -> some View {
        List {
            Section {
                Text(hit.prompt).textSelection(.enabled)
            } footer: {
                credit(source)
            }
            Button(actionTitle, systemImage: "plus.circle") {
                guard !picked else { return }
                picked = true
                onPick(hit.prompt)
            }
            .frame(minHeight: 44)
            .disabled(picked)
            .accessibilityHint("保留草稿中的已有文字")
        }
        .navigationTitle(hit.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func credit(_ source: DSHImageStudioInspirationSearch.Source) -> some View {
        Link(destination: source.repository) {
            Label("Handraw Style · \(source.author) · \(source.license)", systemImage: "arrow.up.right.square")
                .frame(minHeight: 44, alignment: .leading)
        }
    }

    private func search(for term: String) async {
        phase = .loading
        do {
            if !term.isEmpty { try await Task.sleep(for: .milliseconds(250)) }
            let catalog = try await client.bundledPlugins()
            guard !Task.isCancelled, keyword == term else { return }
            if let error = catalog.error {
                phase = .failure(error)
                return
            }
            guard let plugin = catalog.plugins.first(where: { $0.id == "dsh-image-gen" }),
                  plugin.inspirationAvailable == true else {
                phase = .unavailable
                return
            }
            guard plugin.enabled else {
                phase = .disabled
                return
            }
            let result = try await client.searchBundledImageInspiration(query: term, limit: 20)
            guard !Task.isCancelled, keyword == term else { return }
            phase = .results(result)
        } catch {
            guard !Task.isCancelled, keyword == term else { return }
            phase = .failure(error.localizedDescription)
        }
    }
}
