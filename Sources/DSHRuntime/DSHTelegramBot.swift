import CryptoKit
import Darwin
import Foundation

/// Host-reviewed Telegram messages for dedicated local DSH Bot routes.
public actor DSHTelegramBot {
    public struct Binding: Equatable, Sendable {
        public let chatID: Int64
        public let threadID: Int64?
        public let allowedSenderIDs: Set<Int64>
        public let localBotID: UUID

        public init(chatID: Int64, threadID: Int64? = nil, allowedSenderIDs: Set<Int64>, localBotID: UUID) throws {
            guard DSHTelegramBot.validChatID(chatID), threadID.map({ $0 > 0 }) ?? true,
                  (1...32).contains(allowedSenderIDs.count),
                  allowedSenderIDs.allSatisfy({ $0 > 0 && DSHTelegramBot.validChatID($0) }) else {
                throw Failure.invalidConfiguration
            }
            self.chatID = chatID
            self.threadID = threadID
            self.allowedSenderIDs = allowedSenderIDs
            self.localBotID = localBotID
        }
    }

    public struct Incoming: Codable, Equatable, Identifiable, Sendable {
        public let id: Int64
        public let chatID: Int64
        public let threadID: Int64?
        public let senderID: Int64
        public let messageID: Int64
        public let text: String
        public let localBotID: UUID
    }

    public struct InboxItem: Equatable, Sendable {
        public enum Status: String, Codable, Sendable {
            case awaitingReview, submissionUncertain, readyForReply, deliveryUncertain
        }
        public let message: Incoming
        public let status: Status
    }

    public struct Reply: Equatable, Sendable {
        public let incoming: Incoming
        public let text: String
    }

    public enum Failure: Error, Equatable, LocalizedError, Sendable {
        case invalidConfiguration
        case invalidStore
        case busy
        case missingMessage
        case replyUnavailable
        case responseLimit
        case invalidResponse
        case rejected(Int)
        case network

        public var errorDescription: String? {
            switch self {
            case .invalidConfiguration: return "Check the Telegram bot token and the selected chats, senders and local routes."
            case .invalidStore: return "The private Telegram inbox could not be opened."
            case .busy: return "This Telegram bot is already active in this host."
            case .missingMessage: return "The Telegram update is unavailable for this operation."
            case .replyUnavailable: return "A completed text reply within the Telegram size limit is required."
            case .responseLimit: return "The Telegram response exceeds the receive limit."
            case .invalidResponse: return "Telegram returned an unexpected response."
            case .rejected(let status): return "Telegram rejected the request (\(status))."
            case .network: return "The Telegram request could not be completed."
            }
        }
    }

    private struct Entry: Codable {
        let message: Incoming
        var status: InboxItem.Status = .awaitingReview
        var sessionID: String?
        var messageID: String?
    }

    private struct Store: Codable {
        var nextOffset: Int64?
        var lastUpdateAt: Date?
        var entries: [Entry] = []
    }

    private struct Conversation: Hashable {
        let chat: Int64
        let thread: Int64?
    }

    private static let maximumPending = 32
    private let rpc: DSHBots.RPC
    private let bots: DSHBots
    private let transport: DSHTelegramHTTP
    private let bindings: [Conversation: Binding]
    private let database: URL
    private let lease: PollLease
    private var store: Store
    private var working = false

    public init(client: DSHClient, bots: DSHBots, token: String, bindings: [Binding], privateDirectory: URL,
                accountID: String, workspaceID: String) throws {
        try self.init(client: client, bots: bots, token: token, bindings: bindings, privateDirectory: privateDirectory,
                      accountID: accountID, workspaceID: workspaceID, fixtureEndpoint: nil)
    }

    init(client: DSHClient, bots: DSHBots, token: String, bindings: [Binding], privateDirectory: URL,
         accountID: String, workspaceID: String, fixtureEndpoint: URL?) throws {
        try self.init(bots: bots, token: token, bindings: bindings, privateDirectory: privateDirectory,
                      accountID: accountID, workspaceID: workspaceID, fixtureEndpoint: fixtureEndpoint) { method, parameters in
            try await client.call(method, params: parameters)
        }
    }

    init(bots: DSHBots, token: String, bindings: [Binding], privateDirectory: URL, accountID: String, workspaceID: String,
         fixtureEndpoint: URL?, rpc: @escaping DSHBots.RPC) throws {
        guard privateDirectory.isFileURL, (1...256).contains(accountID.utf8.count),
              (1...256).contains(workspaceID.utf8.count), (1...32).contains(bindings.count),
              Set(bindings.map(\.localBotID)).count == bindings.count else { throw Failure.invalidConfiguration }
        var mapped: [Conversation: Binding] = [:]
        for binding in bindings {
            let key = Conversation(chat: binding.chatID, thread: binding.threadID)
            guard mapped.updateValue(binding, forKey: key) == nil else { throw Failure.invalidConfiguration }
        }

        let transport = try DSHTelegramHTTP(token: token, fixtureEndpoint: fixtureEndpoint)
        let directory = privateDirectory.appendingPathComponent("DSHTelegramInbox", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let info = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard info.isDirectory == true, info.isSymbolicLink == false,
              let mode = attributes[.posixPermissions] as? NSNumber, mode.intValue & 0o077 == 0 else { throw Failure.invalidStore }
        let scope = try JSONEncoder().encode([accountID, workspaceID, String(transport.botID)])
        let key = SHA256.hash(data: scope).map { String(format: "%02x", $0) }.joined()
        database = directory.appendingPathComponent(key + ".json")
        lease = try PollLease(directory.appendingPathComponent("bot-\(transport.botID).lock"))
        self.rpc = rpc
        self.bots = bots
        self.transport = transport
        self.bindings = mapped
        do {
            let info = try database.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink == false,
                  let size = info.fileSize, size <= 512 * 1024 else { throw Failure.invalidStore }
            let saved = try JSONDecoder().decode(Store.self, from: Data(contentsOf: database))
            guard saved.entries.count <= Self.maximumPending else { throw Failure.invalidStore }
            store = saved
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            store = Store()
        }
    }

    public func inbox() -> [InboxItem] {
        store.entries.filter { isAllowed($0.message) }.map { InboxItem(message: $0.message, status: $0.status) }
    }

    /// Run one bounded foreground poll. Save the scoped inbox before advancing the Telegram offset.
    public func poll(waitSeconds: Int = 10) async throws -> [InboxItem] {
        guard (0...25).contains(waitSeconds) else { throw Failure.invalidConfiguration }
        try begin()
        defer { working = false }
        var updated = store
        updated.entries.removeAll { !isAllowed($0.message) }
        if updated.entries.count >= Self.maximumPending { return inbox() }
        if let last = updated.lastUpdateAt, Date().timeIntervalSince(last) >= 6 * 24 * 60 * 60 {
            updated.nextOffset = nil
        }
        let updates = try await transport.poll(offset: updated.nextOffset, timeout: waitSeconds)
        guard updates.count <= 16 else { throw Failure.invalidResponse }
        try Task.checkCancellation()
        for update in updates.sorted(by: { $0.update_id < $1.update_id }) {
            guard update.update_id >= (updated.nextOffset ?? 0), update.update_id < Int64.max else { continue }
            if let message = allowedMessage(update), !updated.entries.contains(where: { $0.message.id == message.id }) {
                guard updated.entries.count < Self.maximumPending else { break }
                updated.entries.append(Entry(message: message))
            }
            updated.nextOffset = update.update_id + 1
            updated.lastUpdateAt = Date()
        }
        try save(updated)
        return inbox()
    }

    /// Import a selected Telegram message into the bound local DSH session after host review.
    public func submit(
        updateID: Int64, confirm: @MainActor @Sendable (Incoming) async throws -> Bool
    ) async throws -> DSHBotSubmission? {
        try begin()
        defer { working = false }
        let index = try entry(updateID, status: .awaitingReview)
        let message = store.entries[index].message
        guard try await confirm(message) else { return nil }
        try Task.checkCancellation()
        let destination = DSHBotDestination.direct(bot: message.localBotID)
        _ = try await bots.sessionID(for: destination)
        try update { $0.entries[index].status = .submissionUncertain }
        let submission = try await bots.submit(message.text, to: destination)
        try update {
            $0.entries[index].sessionID = submission.sessionID
            $0.entries[index].messageID = submission.messageID
            $0.entries[index].status = .readyForReply
        }
        return submission
    }

    /// Read the exact completed DSH reply and ask for external-send approval.
    public func sendReply(
        updateID: Int64, confirm: @MainActor @Sendable (Reply) async throws -> Bool
    ) async throws -> Int64? {
        try begin()
        defer { working = false }
        let index = try entry(updateID, status: .readyForReply)
        let item = store.entries[index]
        let text = try await exactReply(item)
        guard try await confirm(Reply(incoming: item.message, text: text)) else { return nil }
        try Task.checkCancellation()
        try update { $0.entries[index].status = .deliveryUncertain }
        let delivered = try await transport.send(text, to: item.message)
        try update { $0.entries.remove(at: index) }
        return delivered
    }

    /// Remove a local item after the user dismisses it or resolves an uncertain delivery.
    public func discard(updateID: Int64) throws {
        try begin()
        defer { working = false }
        guard let index = store.entries.firstIndex(where: { $0.message.id == updateID }) else { throw Failure.missingMessage }
        try update { $0.entries.remove(at: index) }
    }

    static func validChatID(_ id: Int64) -> Bool { id != 0 && (-(1 << 52)..<(1 << 52)).contains(id) }

    private func allowedMessage(_ update: DSHTelegramHTTP.Update) -> Incoming? {
        guard let item = update.message, let sender = item.from, !sender.is_bot, item.message_id > 0,
              ["private", "group", "supergroup"].contains(item.chat.type), let text = item.text,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 4096,
              let binding = bindings[Conversation(chat: item.chat.id, thread: item.message_thread_id)],
              binding.allowedSenderIDs.contains(sender.id) else { return nil }
        return Incoming(id: update.update_id, chatID: item.chat.id, threadID: item.message_thread_id, senderID: sender.id,
                        messageID: item.message_id, text: text, localBotID: binding.localBotID)
    }

    private func isAllowed(_ message: Incoming) -> Bool {
        guard let binding = bindings[Conversation(chat: message.chatID, thread: message.threadID)] else { return false }
        return binding.localBotID == message.localBotID && binding.allowedSenderIDs.contains(message.senderID)
    }

    private func entry(_ id: Int64, status: InboxItem.Status) throws -> Int {
        guard let index = store.entries.firstIndex(where: { $0.message.id == id && $0.status == status }),
              isAllowed(store.entries[index].message) else { throw Failure.missingMessage }
        return index
    }

    private func begin() throws {
        guard !working else { throw Failure.busy }
        working = true
    }

    private func update(_ mutate: (inout Store) -> Void) throws {
        var changed = store
        mutate(&changed)
        try save(changed)
    }

    private func save(_ changed: Store) throws {
        let data = try JSONEncoder().encode(changed)
        #if os(iOS)
        try data.write(to: database, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: database, options: .atomic)
        #endif
        store = changed
    }

    private func exactReply(_ item: Entry) async throws -> String {
        guard let session = item.sessionID, let messageID = item.messageID,
              session == (try await bots.sessionID(for: .direct(bot: item.message.localBotID))) else {
            throw Failure.replyUnavailable
        }
        _ = try await bots.open(.direct(bot: item.message.localBotID))
        _ = try await rpc("session/wait", ["sessionId": .string(session)])
        var offset = 0
        var started = false
        var reply = ""
        for _ in 0..<50 {
            let page = try await rpc("session/history", ["sessionId": .string(session),
                                     "offset": .integer(offset), "limit": .integer(100)])
            guard let events = page["events"]?.array, let next = page["nextOffset"]?.integer else { break }
            for event in events {
                let data = event["data"]
                switch event["type"]?.string {
                case "turn/start" where started:
                    throw Failure.replyUnavailable
                case "user/message" where data?["source"]?["kind"]?.string == "user":
                    if started { throw Failure.replyUnavailable }
                    started = data?["id"]?.string == messageID
                case "assistant/message" where started:
                    if let text = data?["message"]?["content"]?.array?.filter({ $0["type"]?.string == "text" })
                        .compactMap({ $0["text"]?.string }).joined(), !text.isEmpty {
                        reply = text
                    }
                case "turn/end" where started:
                    guard data?["reason"]?["kind"]?.string == "completed", !reply.isEmpty,
                          reply.utf8.count <= 4096 else { throw Failure.replyUnavailable }
                    return reply
                default: break
                }
            }
            guard next > offset, events.count == 100 else { break }
            offset = next
        }
        throw Failure.replyUnavailable
    }

    private final class PollLease: Sendable {
        let descriptor: Int32

        init(_ path: URL) throws {
            let descriptor = Darwin.open(path.path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw Failure.invalidStore }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                Darwin.close(descriptor)
                throw Failure.busy
            }
            self.descriptor = descriptor
        }

        deinit { Darwin.close(descriptor) }
    }
}
