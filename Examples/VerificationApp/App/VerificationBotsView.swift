import DSHRuntime
import SwiftUI

@MainActor
struct VerificationBotsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var bots: [DSHBot] = []
    @State private var groups: [DSHBotGroup] = []
    @State private var name = ""
    @State private var groupName = ""
    @State private var members: Set<UUID> = []
    @State private var selectingMembers = false
    @State private var error: String?
    let router: DSHBots
    let onOpenSession: (String) -> Void
    let onFocusSession: (String) async throws -> Void
    let onRunRound: (DSHBotOrderedRound) -> Bool

    var body: some View {
        NavigationStack {
            List {
                Section("Bot") {
                    HStack {
                        TextField("Bot 名称", text: $name)
                        Button { Task { await createBot() } } label: {
                            Label("创建 Bot", systemImage: "plus.circle").labelStyle(.iconOnly)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .buttonStyle(.borderless)
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    ForEach(bots) { bot in
                        Button {
                            Task { await openDirect(bot.id) }
                        } label: {
                            Label(bot.name, systemImage: "person.crop.circle")
                        }
                    }
                }
                Section("本机群组") {
                    Button("新建群组", systemImage: "person.2.badge.plus") { selectingMembers = true }
                        .disabled(bots.count < 2)
                    ForEach(groups) { group in
                        NavigationLink {
                            VerificationBotGroupView(router: router, group: group, bots: bots,
                                                     onOpen: open, onShowSession: showSession,
                                                     onFocusSession: onFocusSession, onSubmitted: { dismiss() },
                                                     onRunRound: onRunRound)
                        } label: {
                            Label(group.name, systemImage: "person.2")
                        }
                    }
                }
                Section("外部渠道") {
                    NavigationLink {
                        VerificationTelegramBotView(router: router, bots: bots, onFocusSession: onFocusSession,
                                                    onShowSession: showSession)
                    } label: {
                        Label("Telegram", systemImage: "paperplane")
                    }
                    .disabled(bots.isEmpty)
                }
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            }
            .navigationTitle("本机 Bot")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
            }
            .sheet(isPresented: $selectingMembers) { groupForm }
            .task { await refresh() }
        }
    }

    private var groupForm: some View {
        NavigationStack {
            Form {
                TextField("群组名称", text: $groupName)
                Section("成员") {
                    ForEach(bots) { bot in
                        Button {
                            if !members.insert(bot.id).inserted { members.remove(bot.id) }
                        } label: {
                            Label(bot.name, systemImage: members.contains(bot.id) ? "checkmark.circle.fill" : "circle")
                        }
                        .accessibilityAddTraits(members.contains(bot.id) ? .isSelected : [])
                        .disabled(members.count >= 12 && !members.contains(bot.id))
                    }
                }
            }
            .navigationTitle("新建群组")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", role: .cancel) { selectingMembers = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("创建") { Task { await createGroup() } }
                        .disabled(groupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || members.count < 2)
                }
            }
        }
    }

    private func refresh() async {
        bots = await router.bots()
        groups = await router.groups()
    }

    private func createBot() async {
        do {
            _ = try await router.createBot(name: name)
            name = ""
            await refresh()
            VerificationShortcuts.refreshLocalBots()
        } catch { self.error = error.localizedDescription }
    }

    private func createGroup() async {
        do {
            _ = try await router.createGroup(name: groupName, members: bots.map(\.id).filter(members.contains))
            selectingMembers = false
            groupName = ""
            members.removeAll()
            await refresh()
        } catch {
            selectingMembers = false
            self.error = error.localizedDescription
        }
    }

    private func openDirect(_ botID: UUID) async {
        do {
            try await open(.direct(bot: botID))
        } catch { self.error = error.localizedDescription }
    }

    private func open(_ destination: DSHBotDestination) async throws {
        let id = try await router.open(destination)
        showSession(id)
    }

    private func showSession(_ id: String) {
        dismiss()
        onOpenSession(id)
    }
}

@MainActor
private struct VerificationBotGroupView: View {
    private enum Operation { case opening, sending, collecting, discarding, round }

    @State private var loaded = false
    @State private var turns: [DSHBotTurn] = []
    @State private var pendingMember: UUID?
    @State private var recipient: UUID?
    @State private var draft = ""
    @State private var operation: Operation?
    @State private var confirmingDiscard = false
    @State private var previewEnabled = false
    @State private var searchEnabled = false
    @State private var previewRecipient: UUID?
    @State private var preview: DSHBotInvitePreview?
    @State private var orderedRound: DSHBotOrderedRound?
    @State private var confirmingRound = false
    @State private var error: String?
    let router: DSHBots
    let group: DSHBotGroup
    let bots: [DSHBot]
    let onOpen: (DSHBotDestination) async throws -> Void
    let onShowSession: (String) -> Void
    let onFocusSession: (String) async throws -> Void
    let onSubmitted: () -> Void
    let onRunRound: (DSHBotOrderedRound) -> Bool

    var body: some View {
        List {
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            if let round = orderedRound, !round.completed && !round.stopped {
                roundSection(round)
            }
            if let pendingMember {
                pendingSection(pendingMember)
            } else if loaded && !roundIsOpen {
                composerSection
            }
            transcriptSection
            membersSection
            if previewEnabled {
                previewSection
            }
        }
        .navigationTitle(group.name)
        .toolbar {
            if searchEnabled {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        VerificationBotSearchView(router: router, groupID: group.id, memberName: name)
                    } label: {
                        Label("搜索群聊记录", systemImage: "magnifyingglass").labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityIdentifier("verification-search-bot-group")
                }
            }
        }
        .task {
            await reload()
            previewEnabled = (try? await router.dsBotInvitePreviewAvailable()) ?? false
            searchEnabled = (try? await router.groupSearchAvailable()) ?? false
        }
        .confirmationDialog("清除待收录记录？", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("清除", role: .destructive) { Task { await discardPending() } }
        }
        .confirmationDialog("按顺序发送？", isPresented: $confirmingRound, titleVisibility: .visible, presenting: preview) { invitation in
            Button("发送") { Task { await beginRound(invitation) } }
        } message: { invitation in
            Text(invitation.members.map(name).joined(separator: " → "))
        }
    }

    private var transcriptSection: some View {
        Section("群聊记录") {
            if !loaded && error == nil {
                ProgressView()
            } else if loaded && turns.isEmpty {
                Text("暂无群聊记录").foregroundStyle(.secondary)
            }
            ForEach(turns) { turn in
                VStack(alignment: .leading, spacing: 8) {
                    Label("我", systemImage: "person.crop.circle")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(turn.userText)
                    Label(name(turn.memberID), systemImage: "bubble.left")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(turn.reply)
                }
                .textSelection(.enabled)
                .accessibilityElement(children: .combine)
            }
        }
    }

    private var composerSection: some View {
        Section("发送群聊") {
            Picker("发送给", selection: $recipient) {
                Text("选择成员").tag(UUID?.none)
                memberOptions
            }
            .disabled(operation != nil)

            HStack(alignment: .bottom) {
                TextField("群组消息", text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .disabled(operation != nil)
                if operation == .sending {
                    ProgressView().accessibilityLabel("正在发送")
                        .frame(minWidth: 44, minHeight: 44)
                } else {
                    Button { Task { await submit() } } label: {
                        Label("发送", systemImage: "arrow.up.circle.fill")
                            .labelStyle(.iconOnly)
                            .imageScale(.large)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityHint(recipient.map { "发送给\(name($0))" } ?? "请先选择一个成员")
                    .disabled(!canSend)
                }
            }
            if draft.utf8.count > 4_096 {
                Text("消息超过 4 KB").font(.caption).foregroundStyle(.red)
            }
        }
    }

    private func pendingSection(_ member: UUID) -> some View {
        Section("待收录回复") {
            LabeledContent("成员", value: name(member))
            Button("查看成员会话", systemImage: "bubble.left.and.bubble.right") {
                Task { await showPending(member) }
            }
            .disabled(operation != nil && operation != .collecting)
            Button("收录回复", systemImage: "tray.and.arrow.down") {
                Task { await collect() }
            }
            .disabled(operation != nil)
            if operation == .collecting {
                ProgressView("等待回复")
            }
            Button("清除待收录记录", systemImage: "trash", role: .destructive) {
                confirmingDiscard = true
            }
            .disabled(operation != nil)
        }
    }

    private func roundSection(_ round: DSHBotOrderedRound) -> some View {
        Section("顺序群聊") {
            LabeledContent("已回复", value: "\(round.completedMembers.count) / \(round.members.count)")
            if let member = round.pendingMember ?? round.nextMember {
                LabeledContent(round.pendingMember == nil ? "下一位" : "当前成员", value: name(member))
            }
            Button("继续群聊", systemImage: "play.circle") { runRound(round) }
                .disabled(operation != nil)
            Button("停止后续发送", systemImage: "stop.circle", role: .destructive) {
                Task { await stopRound(round) }
            }
            .disabled(operation != nil)
        }
    }

    private var membersSection: some View {
        Section("成员会话") {
            ForEach(group.members, id: \.self) { member in
                Button {
                    Task { await openMember(member) }
                } label: {
                    Label(name(member), systemImage: "bubble.left")
                }
                .disabled(operation != nil)
            }
        }
    }

    private var previewSection: some View {
        Section("邀请顺序预览") {
            Picker("收件人", selection: $previewRecipient) {
                Text("全体").tag(UUID?.none)
                memberOptions
            }
            .onChange(of: previewRecipient) { _, _ in preview = nil }
            Button("预览", systemImage: "person.2.wave.2") { Task { await previewInvite() } }
            if let preview {
                Text(preview.members.map(name).joined(separator: " → "))
                    .textSelection(.enabled)
                if previewRecipient == nil && preview.ordered && preview.members.count > 1 {
                    Button("按顺序发送", systemImage: "arrow.up.circle") { confirmingRound = true }
                        .disabled(!canSendRound)
                }
            }
        }
    }

    private var memberOptions: some View {
        ForEach(group.members, id: \.self) { member in Text(name(member)).tag(Optional(member)) }
    }

    private var canSend: Bool {
        canSendRound && recipient != nil
    }

    private var canSendRound: Bool {
        loaded && !roundIsOpen && pendingMember == nil && operation == nil && draft.utf8.count <= 4_096 &&
            !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var roundIsOpen: Bool { orderedRound.map { !$0.completed && !$0.stopped } ?? false }

    private func name(_ id: UUID) -> String { bots.first { $0.id == id }?.name ?? "成员" }

    private func reload() async {
        do {
            turns = try await router.transcript(group: group.id)
            pendingMember = try await router.pendingMember(group: group.id)
            orderedRound = try await router.orderedRound(group: group.id)
            loaded = true
        } catch { self.error = error.localizedDescription }
    }

    private func submit() async {
        guard canSend, let recipient else { return }
        let destination = DSHBotDestination.group(group: group.id, member: recipient)
        operation = .sending
        defer { operation = nil }
        error = nil
        do {
            let sessionID = try await router.open(destination)
            try await onFocusSession(sessionID)
            try await router.submit(draft, to: destination)
            onSubmitted()
        } catch {
            self.error = error.localizedDescription
            await reload()
        }
    }

    private func openMember(_ member: UUID) async {
        guard operation == nil else { return }
        operation = .opening
        defer { operation = nil }
        error = nil
        do { try await onOpen(.group(group: group.id, member: member)) }
        catch { self.error = error.localizedDescription }
    }

    private func showPending(_ member: UUID) async {
        guard operation == nil || operation == .collecting else { return }
        do {
            let id = try await router.sessionID(for: .group(group: group.id, member: member))
            onShowSession(id)
        } catch { self.error = error.localizedDescription }
    }

    private func collect() async {
        guard operation == nil, pendingMember != nil else { return }
        operation = .collecting
        defer { operation = nil }
        error = nil
        do {
            try await router.collect(group: group.id)
            draft = ""
            recipient = nil
        } catch DSHBotsError.interruptedTurn {
            error = "这轮没有完成的回复。可查看成员会话或清除记录。"
        } catch { self.error = error.localizedDescription }
        await reload()
    }

    private func discardPending() async {
        guard operation == nil, pendingMember != nil else { return }
        operation = .discarding
        defer { operation = nil }
        error = nil
        do { try await router.clearPendingTurn(group: group.id) }
        catch DSHBotsError.busy { error = "成员仍在运行。请先在成员会话中等待或停止。" }
        catch { self.error = error.localizedDescription }
        await reload()
    }

    private func beginRound(_ invitation: DSHBotInvitePreview) async {
        guard canSendRound else { return }
        operation = .round
        defer { operation = nil }
        error = nil
        do {
            let round = try await router.beginOrderedRound(group: group.id, text: draft) {
                $0.ordered && $0.members == invitation.members
            }
            if let round {
                draft = ""
                orderedRound = round
                runRound(round)
            } else {
                error = "邀请顺序已变化，请重新预览。"
                preview = nil
            }
        } catch { self.error = error.localizedDescription }
    }

    private func runRound(_ round: DSHBotOrderedRound) {
        if onRunRound(round) { onSubmitted() }
        else { error = "等当前会话空闲并连接后再继续群聊。" }
    }

    private func stopRound(_ round: DSHBotOrderedRound) async {
        operation = .round
        defer { operation = nil }
        error = nil
        do { orderedRound = try await router.stopOrderedRound(group: group.id, roundID: round.id) }
        catch { self.error = error.localizedDescription }
        await reload()
    }

    private func previewInvite() async {
        let requested = previewRecipient
        do {
            let audience: DSHBotInviteAudience = requested.map { .selected([$0]) } ?? .defaultRecipients
            let result = try await router.planGroupInvite(group: group.id, mode: .everyone, audience: audience)
            if previewRecipient == requested { preview = result }
        } catch { self.error = error.localizedDescription }
    }
}
