import DSHRuntime
import SwiftUI

@MainActor
struct VerificationSessionTrashView: View {
    private static let reviewedPluginID = "@xrn1997/dsh-session-delete"
    let client: DSHClient
    let openSessionID: String?
    var onResume: ((String) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var candidates: [DSHSessionTrashCandidate] = []
    @State private var trash: [DSHTrashedSession] = []
    @State private var requestedMove: DSHSessionTrashCandidate?
    @State private var requestedDeletion: DSHTrashedSession?
    @State private var isWorking = false
    @State private var loaded = false
    @State private var status: String?
    @State private var canInspectWithPlugin = false
    @State private var pluginResult: DSHReviewedPluginInspection?

    var body: some View {
        NavigationStack {
            List {
                if let status {
                    Section { Text(status).font(.footnote).foregroundStyle(.secondary) }
                }
                if isWorking && !loaded {
                    ProgressView("正在读取会话")
                }
                Section("可移入的会话") {
                    if candidates.isEmpty && loaded { Text("暂无已关闭的会话").foregroundStyle(.secondary) }
                    ForEach(candidates) { item in
                        sessionRow(id: item.id, date: item.creationDate, eventCount: item.eventCount,
                                   icon: "trash", actionName: "移入回收站", resumable: true) {
                            requestedMove = item
                        }
                    }
                }
                Section(pluginResult == nil ? "已移入回收站" : "回收站 · 插件") {
                    let visible = pluginResult?.sessions ?? trash
                    if visible.isEmpty && loaded { Text("回收站为空").foregroundStyle(.secondary) }
                    ForEach(visible) { item in
                        sessionRow(id: item.id, date: item.creationDate, eventCount: item.eventCount,
                                   icon: "arrow.uturn.backward", actionName: "恢复会话", trashed: item) {
                            perform {
                                try await client.restoreTrashedSession(sessionID: item.id)
                                return nil
                            }
                        }
                    }
                }
            }
            .navigationTitle("会话回收站")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark").frame(minWidth: 44, minHeight: 44) }
                        .accessibilityLabel("关闭会话回收站")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await reload() } } label: {
                        Image(systemName: "arrow.clockwise").frame(minWidth: 44, minHeight: 44)
                    }
                    .disabled(isWorking)
                    .accessibilityLabel("刷新会话列表")
                }
                if canInspectWithPlugin {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            if pluginResult != nil {
                                pluginResult = nil
                                status = nil
                            } else {
                                Task { await inspectWithPlugin() }
                            }
                        } label: {
                            Image(systemName: pluginResult == nil ? "puzzlepiece.extension" : "puzzlepiece.extension.fill")
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .disabled(isWorking)
                        .accessibilityLabel(pluginResult == nil ? "通过捆绑插件读取回收站" : "返回回收站列表")
                        .accessibilityHint("仅向插件提供当前工作区的会话索引")
                        .accessibilityAddTraits(pluginResult == nil ? [] : .isSelected)
                    }
                }
            }
        }
        .task { await reload() }
        .refreshable { await reload() }
        .confirmationDialog("移入回收站？", isPresented: confirmingMove, titleVisibility: .visible,
                            presenting: requestedMove) { item in
            Button("移入回收站", role: .destructive) {
                perform {
                    try await client.moveSessionToTrash(sessionID: item.id)
                    return nil
                }
            }
        } message: { item in
            Text("会话 \(item.id) 可以从回收站恢复。")
        }
        .alert("永久删除会话？", isPresented: confirmingDeletion, presenting: requestedDeletion) { item in
            Button("取消", role: .cancel) {}
            Button("永久删除", role: .destructive) {
                perform {
                    let result = try await client.purgeTrashedSession(item) { $0.id == item.id }
                    return result.attachmentCleanupPending ? "重开工作区后重试清理图片。" : nil
                }
            }
        } message: { item in
            Text("会话 \(item.id) 的 \(item.eventCount) 条记录和会话专用图片副本将被永久删除，且无法恢复。")
        }
    }

    private var confirmingMove: Binding<Bool> {
        Binding(get: { requestedMove != nil }, set: { if !$0 { requestedMove = nil } })
    }

    private var confirmingDeletion: Binding<Bool> {
        Binding(get: { requestedDeletion != nil }, set: { if !$0 { requestedDeletion = nil } })
    }

    private func sessionRow(id: String, date: Date, eventCount: Int, icon: String,
                            actionName: String, resumable: Bool = false, trashed: DSHTrashedSession? = nil,
                            action: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(date.formatted(date: .abbreviated, time: .shortened))
                Text("\(eventCount) 条记录 · \(id)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            if resumable, let onResume {
                Button {
                    onResume(id)
                    dismiss()
                } label: {
                    Image(systemName: "play.circle").frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
                .disabled(isWorking)
                .accessibilityLabel("打开会话 \(id)")
            }
            Button(action: action) {
                Image(systemName: icon).frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .disabled(isWorking)
            .accessibilityLabel("\(actionName) \(id)")
            if let trashed {
                Menu {
                    Button(role: .destructive) { requestedDeletion = trashed } label: {
                        Label("永久删除", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44)
                }
                .disabled(isWorking)
                .accessibilityLabel("会话操作 \(id)")
            }
        }
    }

    private func perform(_ operation: @escaping () async throws -> String?) {
        guard !isWorking else { return }
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                let message = try await operation()
                try await load()
                status = message
            } catch {
                status = error.localizedDescription
                try? await load()
            }
        }
    }

    private func reload() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            try await load()
            status = nil
        } catch { status = error.localizedDescription }
    }

    private func load() async throws {
        async let active = client.sessionTrashCandidates()
        async let archived = client.trashedSessions()
        let (candidateItems, trashedItems) = try await (active, archived)
        candidates = candidateItems.filter { $0.id != openSessionID }
        trash = trashedItems
        pluginResult = nil
        canInspectWithPlugin = (try? await client.bundledPlugins())?.plugins.contains {
            $0.id == Self.reviewedPluginID && $0.inspection == "session-trash-list" && $0.enabled
        } ?? false
        loaded = true
    }

    private func inspectWithPlugin() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            let result = try await client.inspectBundledPlugin(Self.reviewedPluginID)
            pluginResult = result
            status = result.truncated ? "插件仅显示前 \(result.sessions.count) 条记录。" : nil
        } catch { status = error.localizedDescription }
    }
}
