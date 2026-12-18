#if DSH_SHARE_INBOX
import Darwin
import DSHRuntime
import SwiftUI

@MainActor
struct VerificationShareInboxView: View {
    static let appGroup = "group.dev.dshruntime.verification.share-inbox"
    let workspace: DSHWorkspace
    let router: DSHBots?
    let addToConversation: (String) -> Void
    let sendToBot: (String, DSHBotDestination) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var inbox: DSHShareInbox?
    @State private var entries: [DSHShareInboxEntry.Summary] = []
    @State private var removal: UUID?
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            List {
                if let inbox {
                    ForEach(entries) { entry in
                        NavigationLink {
                            VerificationShareEntryView(id: entry.id, inbox: inbox, workspace: workspace, router: router,
                                                       addToConversation: addToConversation, sendToBot: sendToBot)
                        } label: {
                            VStack(alignment: .leading) {
                                Label(entry.attachments.first?.name ?? "分享内容", systemImage: "tray")
                                Text(entry.capturedAt, format: .dateTime.month().day().hour().minute())
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("share-inbox-entry")
                        .swipeActions(allowsFullSwipe: false) {
                            Button("移除", systemImage: "trash", role: .destructive) { removal = entry.id }
                        }
                    }
                }
                if let failure { Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.secondary) }
                else if entries.isEmpty { Text("从系统分享菜单存入文字、链接或文件。").foregroundStyle(.secondary) }
            }
            .navigationTitle("分享收件箱")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新收件箱", systemImage: "arrow.clockwise") { Task { await reload() } }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("verification-share-refresh")
                }
            }
            .task { await reload() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await reload() } }
            }
            .confirmationDialog("移除这条分享？", isPresented: Binding(
                get: { removal != nil }, set: { if !$0 { removal = nil } }
            ), titleVisibility: .visible, presenting: removal) { id in
                Button("移除", role: .destructive) {
                    Task {
                        do { try await inbox?.remove(id); await reload() }
                        catch { failure = error.localizedDescription }
                    }
                }
            }
        }
    }

    private func reload() async {
        do {
            let inbox = try self.inbox ?? DSHShareInbox(appGroup: Self.appGroup)
            self.inbox = inbox
            entries = try await inbox.list()
            failure = nil
        } catch { failure = error.localizedDescription }
    }
}

@MainActor
private struct VerificationShareEntryView: View {
    let id: UUID
    let inbox: DSHShareInbox
    let workspace: DSHWorkspace
    let router: DSHBots?
    let addToConversation: (String) -> Void
    let sendToBot: (String, DSHBotDestination) async throws -> Void

    @State private var entry: DSHShareInboxEntry?
    @State private var selected: [UUID] = []
    @State private var copied: [UUID: String] = [:]
    @State private var draft = ""
    @State private var composing = false
    @State private var work: Task<Void, Never>?
    @State private var failure: String?

    var body: some View {
        List {
            if let entry {
                ForEach(entry.attachments, id: \.id) { attachment in
                    switch attachment.content {
                    case .text(let text): selectionRow(attachment, preview: text)
                    case .link(let link): selectionRow(attachment, preview: link.absoluteString)
                    case .file: fileRow(attachment)
                    }
                }
                Button("整理草稿", systemImage: "square.and.pencil") { prepareDraft() }
                    .disabled(selected.isEmpty || work != nil)
                    .accessibilityIdentifier("verification-share-prepare")
            }
            if let failure { Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.secondary) }
        }
        .navigationTitle("分享内容")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            do { entry = try await inbox.open(id) }
            catch { failure = error.localizedDescription }
        }
        .navigationDestination(isPresented: $composing) {
            VerificationShareDraftEditor(text: draft, router: router, addToConversation: addToConversation, sendToBot: sendToBot)
        }
        .onDisappear { work?.cancel() }
    }

    private func selectionRow(_ attachment: DSHShareAttachment, preview: String) -> some View {
        let checked = selected.contains(attachment.id)
        return Button { toggle(attachment.id) } label: {
            Label {
                Text(preview).lineLimit(4)
            } icon: {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
            }
        }
        .accessibilityAddTraits(checked ? .isSelected : [])
        .accessibilityIdentifier("verification-share-select-\(attachment.summary.kind?.rawValue ?? "item")")
        .disabled(work != nil)
    }

    private func fileRow(_ attachment: DSHShareAttachment) -> some View {
        let summary = attachment.summary
        return HStack {
            if let path = copied[attachment.id] {
                selectionRow(attachment, preview: path)
            } else {
                VStack(alignment: .leading) {
                    Text(summary.name)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(summary.byteCount), countStyle: .file))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { copy(attachment) } label: {
                    Image(systemName: "tray.and.arrow.down").frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("复制 \(summary.name) 到工作区")
                .accessibilityIdentifier("verification-share-copy-file")
                .disabled(work != nil)
            }
        }
    }

    private func copy(_ attachment: DSHShareAttachment) {
        guard case .file(let name, _, let data) = attachment.content else { return }
        run {
            let folder = "shared/\(id.uuidString.lowercased())/\(attachment.id.uuidString.lowercased())"
            let path = folder + "/" + name
            try await workspace.createDirectory(folder)
            do { try await inbox.copyAttachment(attachment.id, from: id, to: workspace, path: path) }
            catch DSHWorkspaceError.fileSystem(EEXIST) {
                guard try await workspace.read(path, maxBytes: data.count) == data else { throw DSHWorkspaceError.fileSystem(EEXIST) }
            }
            try Task.checkCancellation()
            copied[attachment.id] = path
            if !selected.contains(attachment.id) { selected.append(attachment.id) }
        }
    }

    private func toggle(_ id: UUID) {
        if let position = selected.firstIndex(of: id) { selected.remove(at: position) }
        else { selected.append(id) }
    }

    private func prepareDraft() {
        run {
            let textIDs = selected.filter { copied[$0] == nil }
            let text = textIDs.isEmpty ? "" : try await inbox.promptDraft(from: id, selecting: textIDs)
            let files = selected.compactMap { copied[$0] }
            let fileText = files.isEmpty ? "" : "工作区附件\n" + files.map { "- \($0)" }.joined(separator: "\n")
            try Task.checkCancellation()
            draft = [text, fileText].filter { !$0.isEmpty }.joined(separator: "\n\n")
            composing = true
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        failure = nil
        work = Task {
            defer { work = nil }
            do { try await operation() }
            catch is CancellationError {}
            catch { failure = error.localizedDescription }
        }
    }
}

@MainActor
private struct VerificationShareDraftEditor: View {
    @State var text: String
    let router: DSHBots?
    let addToConversation: (String) -> Void
    let sendToBot: (String, DSHBotDestination) async throws -> Void

    @State private var destinations: [Recipient] = []
    @State private var selected: DSHBotDestination?
    @State private var sending = false
    @State private var failure: String?

    private struct Recipient: Identifiable {
        let id: DSHBotDestination
        let title: String
    }

    var body: some View {
        Form {
            TextEditor(text: $text)
                .frame(minHeight: 158)
                .accessibilityLabel("分享草稿")
                .accessibilityIdentifier("verification-share-draft")
                .disabled(sending)
            if !destinations.isEmpty {
                Picker("投递目标", selection: $selected) {
                    Text("当前会话草稿").tag(nil as DSHBotDestination?)
                    ForEach(destinations) { recipient in Text(recipient.title).tag(Optional(recipient.id)) }
                }
                .disabled(sending)
                .accessibilityIdentifier("verification-share-destination")
            }
            Button(selected == nil ? "添加到会话草稿" : "发送到选定会话", systemImage: selected == nil ? "text.append" : "arrow.up.circle.fill") {
                deliver()
            }
            .disabled(sending || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("verification-share-deliver")
            if let failure { Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.secondary) }
        }
        .navigationTitle("分享草稿")
        .navigationBarBackButtonHidden(sending)
        .interactiveDismissDisabled(sending)
        .task {
            guard let router else { return }
            let bots = await router.bots()
            let groups = await router.groups()
            let names = Dictionary(uniqueKeysWithValues: bots.map { ($0.id, $0.name) })
            destinations = bots.map { Recipient(id: .direct(bot: $0.id), title: "Bot · \($0.name)") }
            destinations += groups.flatMap { group in
                group.members.compactMap { member in
                    names[member].map { Recipient(id: .group(group: group.id, member: member), title: "\(group.name) · \($0)") }
                }
            }
        }
    }

    private func deliver() {
        let draft = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sending, !draft.isEmpty else { return }
        guard let selected else { addToConversation(draft); return }
        sending = true
        failure = nil
        Task {
            defer { sending = false }
            do { try await sendToBot(draft, selected) }
            catch { failure = error.localizedDescription }
        }
    }
}
#endif
