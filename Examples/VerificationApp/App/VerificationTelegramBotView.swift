import DSHRuntime
import SwiftUI

@MainActor
struct VerificationTelegramBotView: View {
    let router: DSHBots
    let bots: [DSHBot]
    let onFocusSession: (String) async throws -> Void
    let onShowSession: (String) -> Void

    @State private var token = ""
    @State private var chat = ""
    @State private var topic = ""
    @State private var senders = ""
    @State private var localBot: UUID?
    @State private var connector: DSHTelegramBot?
    @State private var inbox: [DSHTelegramBot.InboxItem] = []
    @State private var task: Task<Void, Never>?
    @State private var pending: Approval?
    @State private var showingReview = false
    @State private var removal: DSHTelegramBot.Incoming?
    @State private var error: String?

    private struct Approval {
        let item: DSHTelegramBot.Incoming
        let text: String
        let outgoing: Bool
        let reply: CheckedContinuation<Bool, Never>
    }

    var body: some View {
        Form {
            if connector == nil { configuration }
            else {
                Section("收件箱") {
                    if inbox.isEmpty { Label("暂无消息", systemImage: "tray").foregroundStyle(.secondary) }
                    ForEach(inbox, id: \.message.id) { row($0) }
                }
                Button("断开本次连接", systemImage: "power") {
                    connector = nil
                    inbox = []
                    error = nil
                }
                .disabled(task != nil)
            }
            if let error { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red) }
        }
        .navigationTitle("Telegram")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if task != nil {
                    Button("停止当前操作", systemImage: "stop.circle") { task?.cancel() }
                        .labelStyle(.iconOnly)
                } else if let connector {
                    Button("收取 Telegram 消息", systemImage: "arrow.down.circle") {
                        run { inbox = try await connector.poll(waitSeconds: 5) }
                    }
                    .labelStyle(.iconOnly)
                } else {
                    Button("连接 Telegram Bot", systemImage: "link.circle") { connect() }
                        .labelStyle(.iconOnly)
                        .disabled(token.isEmpty || chat.isEmpty || senders.isEmpty || localBot == nil)
                }
            }
        }
        .sheet(isPresented: $showingReview, onDismiss: { resolveReview(false) }) {
            if let pending { reviewSheet(pending) }
        }
        .confirmationDialog("清除本地记录？", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                            titleVisibility: .visible, presenting: removal) { item in
            Button("清除", role: .destructive) {
                if let connector { run { try await connector.discard(updateID: item.id) } }
            }
        }
        .onDisappear {
            task?.cancel()
            resolveReview(false)
            token = ""
        }
    }

    private var configuration: some View {
        Section("会话绑定") {
            SecureField("Bot 令牌", text: $token).textInputAutocapitalization(.never).autocorrectionDisabled()
            TextField("会话 ID", text: $chat).keyboardType(.numbersAndPunctuation).autocorrectionDisabled()
            TextField("主题 ID（可选）", text: $topic).keyboardType(.numbersAndPunctuation).autocorrectionDisabled()
            TextField("允许的发件人 ID（逗号分隔）", text: $senders)
                .keyboardType(.numbersAndPunctuation).autocorrectionDisabled()
            Picker("专用本机 Bot", selection: $localBot) {
                Text("选择 Bot").tag(nil as UUID?)
                ForEach(bots) { bot in Text(bot.name).tag(Optional(bot.id)) }
            }
        }
        .disabled(task != nil)
    }

    private func row(_ item: DSHTelegramBot.InboxItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: item.message.text).lineLimit(3)
            Text("会话 \(item.message.chatID) · 发件人 \(item.message.senderID)")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                switch item.status {
                case .awaitingReview:
                    icon("审核收录", symbol: "tray.and.arrow.down") { importMessage(item.message) }
                case .readyForReply:
                    icon("审核回复", symbol: "paperplane") { sendReply(item.message) }
                    icon("查看本机会话", symbol: "bubble.left.and.bubble.right") {
                        run {
                            let id = try await router.sessionID(for: .direct(bot: item.message.localBotID))
                            onShowSession(id)
                        }
                    }
                case .submissionUncertain:
                    Label("收录待核对", systemImage: "exclamationmark.circle").font(.caption)
                case .deliveryUncertain:
                    Label("投递待核对", systemImage: "exclamationmark.circle").font(.caption)
                }
                icon("清除本地记录", symbol: "trash") { removal = item.message }
            }
            .disabled(task != nil)
        }
    }

    private func icon(_ label: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: symbol).labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.borderless)
    }

    private func connect() {
        run {
            let topicValue = topic.trimmingCharacters(in: .whitespacesAndNewlines)
            let senderParts = senders.split(separator: ",", omittingEmptySubsequences: false)
            let senderIDs = senderParts.compactMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            guard let chatID = Int64(chat.trimmingCharacters(in: .whitespacesAndNewlines)), let localBot,
                  (topicValue.isEmpty || Int64(topicValue) != nil), senderIDs.count == senderParts.count else {
                throw DSHTelegramBot.Failure.invalidConfiguration
            }
            let binding = try DSHTelegramBot.Binding(chatID: chatID, threadID: Int64(topicValue),
                                                     allowedSenderIDs: Set(senderIDs), localBotID: localBot)
            let connected = try await router.telegramConnector(token: token.trimmingCharacters(in: .whitespacesAndNewlines),
                                                              bindings: [binding])
            token = ""
            connector = connected
            inbox = await connected.inbox()
        }
    }

    private func importMessage(_ item: DSHTelegramBot.Incoming) {
        guard let connector else { return }
        run {
            _ = try await connector.submit(updateID: item.id) { received in
                guard await confirm(received, text: received.text, outgoing: false) else { return false }
                let id = try await router.open(.direct(bot: received.localBotID))
                try await onFocusSession(id)
                return true
            }
        }
    }

    private func sendReply(_ item: DSHTelegramBot.Incoming) {
        guard let connector else { return }
        run {
            _ = try await connector.sendReply(updateID: item.id) { reply in
                await confirm(reply.incoming, text: reply.text, outgoing: true)
            }
        }
    }

    private func reviewSheet(_ approval: Approval) -> some View {
        NavigationStack {
            Form {
                Section("Telegram 会话") {
                    LabeledContent("会话 ID", value: String(approval.item.chatID))
                    if let thread = approval.item.threadID { LabeledContent("主题 ID", value: String(thread)) }
                    LabeledContent("发件人 ID", value: String(approval.item.senderID))
                    LabeledContent("原消息 ID", value: String(approval.item.messageID))
                }
                Section(approval.outgoing ? "发送正文" : "收录正文") {
                    Text(verbatim: approval.text).textSelection(.enabled)
                }
            }
            .navigationTitle(approval.outgoing ? "发送到 Telegram" : "收录到本机 Bot")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    icon("取消", symbol: "xmark") { resolveReview(false) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    icon(approval.outgoing ? "确认发送" : "确认收录", symbol: approval.outgoing ? "paperplane" : "checkmark") {
                        resolveReview(true)
                    }
                }
            }
        }
    }

    private func confirm(_ item: DSHTelegramBot.Incoming, text: String, outgoing: Bool) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                guard !Task.isCancelled else {
                    reply.resume(returning: false)
                    return
                }
                pending = Approval(item: item, text: text, outgoing: outgoing, reply: reply)
                showingReview = true
            }
        } onCancel: {
            Task { @MainActor in resolveReview(false) }
        }
    }

    private func resolveReview(_ decision: Bool) {
        let reply = pending?.reply
        pending = nil
        showingReview = false
        reply?.resume(returning: decision)
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard task == nil else { return }
        error = nil
        task = Task {
            defer { task = nil }
            do { try await action() }
            catch is CancellationError { }
            catch { self.error = error.localizedDescription }
            if let connector { inbox = await connector.inbox() }
        }
    }
}
