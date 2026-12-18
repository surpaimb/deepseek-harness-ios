import DSHRuntime
import SwiftUI

@MainActor
struct VerificationBotSearchView: View {
    private struct Request: Equatable {
        let id = UUID()
        let query: String
        let before: DSHBotGroupMessage.ID?
    }

    let router: DSHBots
    let groupID: UUID
    let memberName: (UUID) -> String

    @State private var query = ""
    @State private var request: Request?
    @State private var hits: [DSHBotGroupSearchHit] = []
    @State private var nextBefore: DSHBotGroupMessage.ID?
    @State private var pending = false
    @State private var searchedQuery: String?
    @State private var error: String?

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.secondary) }
            if searchedQuery != nil, hits.isEmpty, !pending, error == nil {
                ContentUnavailableView.search(text: query)
            }
            ForEach(hits) { hit in
                NavigationLink {
                    List {
                        if let previous = hit.previous { message(previous) }
                        Section("匹配消息") { message(hit.message) }
                        if let next = hit.next { message(next) }
                    }
                    .navigationTitle("消息上下文")
                } label: {
                    message(hit.message, snippet: true)
                }
            }
            if pending { ProgressView().accessibilityLabel("正在搜索") }
            if let nextBefore, let searchedQuery, !pending {
                Button("较早结果", systemImage: "arrow.down") {
                    request = Request(query: searchedQuery, before: nextBefore)
                }
            }
        }
        .navigationTitle("群聊搜索")
        .searchable(text: $query, prompt: "搜索本机群聊记录")
        .onSubmit(of: .search) {
            let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.utf16.count <= 200 else {
                if !text.isEmpty { error = "请输入 200 字符以内的搜索词" }
                return
            }
            request = Request(query: text, before: nil)
        }
        .onChange(of: query) { _, _ in
            request = nil
            hits = []
            nextBefore = nil
            pending = false
            searchedQuery = nil
            error = nil
        }
        .task(id: request) {
            guard let request else { return }
            await search(request)
        }
    }

    private func message(_ message: DSHBotGroupMessage, snippet: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            switch message.id.author {
            case .user: Label("我", systemImage: "person.crop.circle")
            case .bot(let id): Label(memberName(id), systemImage: "bubble.left")
            }
            if snippet { Text(message.text).lineLimit(3) }
            else { Text(message.text).textSelection(.enabled) }
        }
    }

    private func search(_ request: Request) async {
        pending = true
        error = nil
        do {
            let page = try await router.searchGroupTranscript(group: groupID, query: request.query, before: request.before)
            guard self.request == request, !Task.isCancelled else { return }
            if request.before == nil { hits = page.hits }
            else { hits.append(contentsOf: page.hits) }
            nextBefore = page.nextBefore
            searchedQuery = request.query
        } catch {
            guard self.request == request, !Task.isCancelled else { return }
            self.error = "无法搜索当前记录，请重试。"
            nextBefore = nil
        }
        pending = false
        self.request = nil
    }
}
