import CryptoKit
import Foundation

public struct DSHBot: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
}

public struct DSHBotGroup: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let members: [UUID]
}

public enum DSHBotDestination: Hashable, Sendable {
    case direct(bot: UUID)
    case group(group: UUID, member: UUID)
}

public struct DSHBotTurn: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let groupID: UUID
    public let memberID: UUID
    public let userText: String
    public let reply: String
}

public struct DSHBotGroupMessage: Equatable, Identifiable, Sendable {
    public enum Author: Hashable, Sendable { case user, bot(UUID) }

    public struct ID: Hashable, Sendable {
        public let turnID: UUID
        public let author: Author
    }

    public let id: ID
    public let text: String
}

public struct DSHBotGroupSearchHit: Equatable, Identifiable, Sendable {
    public let message: DSHBotGroupMessage
    public let previous: DSHBotGroupMessage?
    public let next: DSHBotGroupMessage?
    public var id: DSHBotGroupMessage.ID { message.id }
}

public struct DSHBotGroupSearchPage: Equatable, Sendable {
    public let hits: [DSHBotGroupSearchHit]
    public let nextBefore: DSHBotGroupMessage.ID?
}

public struct DSHBotSubmission: Equatable, Sendable {
    public let sessionID: String
    public let messageID: String
}

public enum DSHBotInviteMode: String, Sendable {
    case admin
    case everyone
}

public enum DSHBotInviteAudience: Sendable {
    case defaultRecipients
    case selected([UUID])
    case everyone
}

public struct DSHBotInvitePreview: Equatable, Sendable {
    public enum Reason: String, Sendable {
        case selectedMembers = "user_mention"
        case admin = "user_admin"
        case everyone = "user_all"
        case defaultMembers = "user_everyone"
    }

    public let members: [UUID]
    public let ordered: Bool
    public let reason: Reason
}

public struct DSHBotOrderedRound: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let groupID: UUID
    public let members: [UUID]
    public let completedMembers: [UUID]
    public let pendingMember: UUID?
    public let nextMember: UUID?
    public let stopped: Bool

    public var completed: Bool { completedMembers.count == members.count }
}

public enum DSHBotsError: Error, LocalizedError, Equatable, Sendable {
    case invalidInput
    case notFound
    case busy
    case pendingGroupTurn
    case interruptedTurn
    case invalidStorage
    case historyLimit

    public var errorDescription: String? {
        switch self {
        case .invalidInput: return "The bot, group, or message configuration is invalid."
        case .notFound: return "The selected bot, group member, or pending turn is unavailable."
        case .busy: return "The selected bot session is already active."
        case .pendingGroupTurn: return "Complete or clear the current group turn before sending another."
        case .interruptedTurn: return "The pending group turn has no completed response."
        case .invalidStorage: return "The account's local bot records could not be read."
        case .historyLimit: return "The pending response exceeds the bot history lookup limit."
        }
    }
}

/// Host-owned local routes for an initialized DSH workspace. Keep one router per account and workspace.
public actor DSHBots {
    private struct Member: Codable {
        let botID: UUID
        let sessionID: UUID
    }

    private struct Group: Codable {
        let details: DSHBotGroup
        let routes: [Member]
        var transcript: [DSHBotTurn] = []
        var pending: Pending?
        var orderedRound: OrderedRound?

        var validOrderedRound: Bool {
            guard let round = orderedRound else { return pending?.roundID == nil }
            guard (2...12).contains(round.members.count), (0...round.members.count).contains(round.cursor),
                  Set(round.members).count == round.members.count, Set(round.members) == Set(details.members),
                  DSHBots.validMessage(round.text) else { return false }
            guard let pending else { return true }
            guard let roundID = pending.roundID else { return !round.canAdvance }
            return roundID == round.id && round.cursor < round.members.count &&
                pending.memberID == round.members[round.cursor] && pending.userText == round.text
        }
    }

    private struct Pending: Codable {
        let id: UUID
        let memberID: UUID
        let userText: String
        var messageID: String?
        var roundID: UUID?
    }

    private struct OrderedRound: Codable {
        let id: UUID
        let members: [UUID]
        let text: String
        var cursor = 0
        var stopped = false

        var canAdvance: Bool { !stopped && cursor < members.count }
    }

    private struct Store: Codable {
        var version = 1
        var bots: [DSHBot] = []
        var groups: [Group] = []
    }

    typealias RPC = @Sendable (String, [String: DSHValue]) async throws -> DSHValue
    private let rpc: RPC
    private let database: URL
    private let privateDirectory: URL
    private let accountID: String
    private let workspaceID: String
    private var store: Store
    private var activeSessions: Set<String> = []
    private var activeGroups: Set<UUID> = []

    /// Use a private directory outside the model workspace and stable host-specific account and workspace IDs.
    public init(client: DSHClient, privateDirectory: URL, accountID: String, workspaceID: String) throws {
        try self.init(privateDirectory: privateDirectory, accountID: accountID, workspaceID: workspaceID) { method, parameters in
            try await client.call(method, params: parameters)
        }
    }

    init(privateDirectory: URL, accountID: String, workspaceID: String, rpc: @escaping RPC) throws {
        let database = try Self.databaseURL(privateDirectory: privateDirectory, accountID: accountID,
                                            workspaceID: workspaceID, createDirectory: true)
        self.database = database
        self.rpc = rpc
        self.privateDirectory = privateDirectory
        self.accountID = accountID
        self.workspaceID = workspaceID
        self.store = try Self.readStore(at: database)
    }

    /// Read the currently persisted direct Bots for App Intents or another caller without a DSH client.
    /// Use the same host-private directory and current account and workspace IDs as the live router.
    public static func storedBots(privateDirectory: URL, accountID: String, workspaceID: String) throws -> [DSHBot] {
        do {
            let database = try databaseURL(privateDirectory: privateDirectory, accountID: accountID,
                                           workspaceID: workspaceID, createDirectory: false)
            return try readStore(at: database).bots
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
    }

    private static func databaseURL(privateDirectory: URL, accountID: String, workspaceID: String,
                                    createDirectory: Bool) throws -> URL {
        guard privateDirectory.isFileURL, (1...256).contains(accountID.utf8.count),
              (1...256).contains(workspaceID.utf8.count) else { throw DSHBotsError.invalidInput }
        let container = privateDirectory.appendingPathComponent("DSHBotRoutes", isDirectory: true)
        let files = FileManager.default
        if createDirectory {
            try files.createDirectory(at: container, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
        }
        let directoryInfo = try container.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let permissions = try files.attributesOfItem(atPath: container.path)[.posixPermissions] as? NSNumber
        guard directoryInfo.isDirectory == true, directoryInfo.isSymbolicLink == false,
              let permissions, permissions.intValue & 0o077 == 0 else { throw DSHBotsError.invalidStorage }
        let scope = try JSONEncoder().encode([accountID, workspaceID])
        let key = SHA256.hash(data: scope).map { String(format: "%02x", $0) }.joined()
        return container.appendingPathComponent("bots-" + key + ".json")
    }

    private static func readStore(at database: URL) throws -> Store {
        do {
            let info = try database.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink == false,
                  let size = info.fileSize, size <= 8 * 1024 * 1024 else { throw DSHBotsError.invalidStorage }
            let stored = try JSONDecoder().decode(Store.self, from: Data(contentsOf: database))
            guard stored.version == 1, stored.groups.allSatisfy(\.validOrderedRound) else { throw DSHBotsError.invalidStorage }
            return stored
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return Store()
        }
    }

    public func bots() -> [DSHBot] { store.bots }
    public func groups() -> [DSHBotGroup] { store.groups.map(\.details) }

    /// Bind Telegram to this router's own DSH client, account and workspace.
    public func telegramConnector(token: String, bindings: [DSHTelegramBot.Binding]) throws -> DSHTelegramBot {
        try DSHTelegramBot(bots: self, token: token, bindings: bindings, privateDirectory: privateDirectory,
                           accountID: accountID, workspaceID: workspaceID, fixtureEndpoint: nil, rpc: rpc)
    }

    public func dsBotInvitePreviewAvailable() async throws -> Bool {
        let value = try await rpc("ds-bot/group/info", [:])
        guard case .bool(let available)? = value["available"] else { throw DSHTransportError.unexpectedResponse }
        return available
    }

    public func groupSearchAvailable() async throws -> Bool {
        let value = try await rpc("ds-bot/group/search/info", [:])
        guard case .bool(let available)? = value["available"] else { throw DSHTransportError.unexpectedResponse }
        return available
    }

    /// Uses the upstream DS Bot invite policy to plan a local group turn. It does not submit a message.
    public func planGroupInvite(
        group groupID: UUID, mode: DSHBotInviteMode, admin: UUID? = nil, audience: DSHBotInviteAudience = .defaultRecipients
    ) async throws -> DSHBotInvitePreview {
        let group = try store.groups[groupIndex(groupID)].details
        let selected: [UUID]
        let everyone: Bool
        switch audience {
        case .defaultRecipients: (selected, everyone) = ([], false)
        case .selected(let members): (selected, everyone) = (members, false)
        case .everyone: (selected, everyone) = ([], true)
        }
        guard admin.map(group.members.contains) ?? true, selected.allSatisfy(group.members.contains),
              Set(selected).count == selected.count else { throw DSHBotsError.invalidInput }
        if case .selected = audience, selected.isEmpty { throw DSHBotsError.invalidInput }
        let result = try await rpc("ds-bot/group/invite", [
            "members": .array(group.members.map { .string($0.uuidString.lowercased()) }),
            "admin": admin.map { .string($0.uuidString.lowercased()) } ?? .null,
            "mode": .string(mode.rawValue),
            "mentions": .array(selected.map { .string($0.uuidString.lowercased()) }),
            "everyone": .bool(everyone),
        ])
        guard let values = result["members"]?.array, case .bool(let ordered)? = result["ordered"],
              let reason = result["reason"]?.string.flatMap(DSHBotInvitePreview.Reason.init(rawValue:)) else {
            throw DSHTransportError.unexpectedResponse
        }
        let members = values.compactMap { $0.string.flatMap(UUID.init(uuidString:)) }
        guard members.count == values.count, members.allSatisfy(group.members.contains) else {
            throw DSHTransportError.unexpectedResponse
        }
        return .init(members: members, ordered: ordered, reason: reason)
    }

    @discardableResult
    public func createBot(name: String) throws -> DSHBot {
        let name = try Self.checkedName(name)
        guard store.bots.count < 64 else { throw DSHBotsError.invalidInput }
        let bot = DSHBot(id: UUID(), name: name)
        try update { $0.bots.append(bot) }
        return bot
    }

    @discardableResult
    public func createGroup(name: String, members: [UUID]) throws -> DSHBotGroup {
        let name = try Self.checkedName(name)
        let active = Set(store.bots.map(\.id))
        guard store.groups.count < 32, (2...12).contains(members.count), Set(members).count == members.count,
              members.allSatisfy(active.contains) else { throw DSHBotsError.invalidInput }
        let group = DSHBotGroup(id: UUID(), name: name, members: members)
        try update { $0.groups.append(Group(details: group, routes: members.map { Member(botID: $0, sessionID: UUID()) })) }
        return group
    }

    public func transcript(group: UUID) throws -> [DSHBotTurn] {
        try store.groups[groupIndex(group)].transcript
    }

    /// Searches only the selected group's collected local transcript. An older-page cursor must still exist in it.
    public func searchGroupTranscript(
        group groupID: UUID, query: String, before: DSHBotGroupMessage.ID? = nil
    ) async throws -> DSHBotGroupSearchPage {
        let group = try store.groups[groupIndex(groupID)]
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, query.utf16.count <= 200 else {
            throw DSHBotsError.invalidInput
        }
        let messages = group.transcript.flatMap { turn -> [DSHBotGroupMessage] in
            [.init(id: .init(turnID: turn.id, author: .user), text: turn.userText),
             .init(id: .init(turnID: turn.id, author: .bot(turn.memberID)), text: turn.reply)]
        }
        var parameters: [String: DSHValue] = ["query": .string(query), "texts": .array(messages.map { .string($0.text) })]
        var upperBound = messages.count + 1
        if let before {
            guard let index = messages.firstIndex(where: { $0.id == before }) else { throw DSHBotsError.notFound }
            upperBound = index + 1
            parameters["before"] = .integer(upperBound)
        }
        let result = try await rpc("ds-bot/group/search", parameters)
        guard let hits = result["hits"]?.array, hits.count <= 20, case .bool(let hasMore)? = result["hasMore"] else {
            throw DSHTransportError.unexpectedResponse
        }
        func context(_ value: DSHValue?, within range: Range<Int>) throws -> DSHBotGroupMessage? {
            guard let value else { return nil }
            guard let seq = value.integer, range.contains(seq) else { throw DSHTransportError.unexpectedResponse }
            return messages[seq - 1]
        }
        let results = try hits.map { hit in
            guard let seq = hit["seq"]?.integer, seq > 0, seq < upperBound else { throw DSHTransportError.unexpectedResponse }
            upperBound = seq
            return DSHBotGroupSearchHit(message: messages[seq - 1], previous: try context(hit["before"], within: 1..<seq),
                                        next: try context(hit["after"], within: (seq + 1)..<(messages.count + 1)))
        }
        guard !hasMore || results.count == 20 else { throw DSHTransportError.unexpectedResponse }
        return .init(hits: results, nextBefore: hasMore ? results.last?.id : nil)
    }

    public func pendingMember(group: UUID) throws -> UUID? {
        try store.groups[groupIndex(group)].pending?.memberID
    }

    public func orderedRound(group groupID: UUID) throws -> DSHBotOrderedRound? {
        let group = try store.groups[groupIndex(groupID)]
        guard let round = group.orderedRound else { return nil }
        return Self.roundStatus(round, group: group)
    }

    /// Saves the original DS Bot roster after host confirmation. The first step requires a separate advance.
    public func beginOrderedRound(
        group groupID: UUID, text: String, admin: UUID? = nil,
        confirm: @MainActor @Sendable (DSHBotInvitePreview) async throws -> Bool
    ) async throws -> DSHBotOrderedRound? {
        guard Self.validMessage(text) else { throw DSHBotsError.invalidInput }
        guard activeGroups.insert(groupID).inserted else { throw DSHBotsError.busy }
        defer { activeGroups.remove(groupID) }
        let index = try groupIndex(groupID)
        let group = store.groups[index]
        guard group.pending == nil, group.orderedRound?.canAdvance != true else { throw DSHBotsError.pendingGroupTurn }
        try Task.checkCancellation()
        let plan = try await planGroupInvite(group: groupID, mode: .everyone, admin: admin)
        guard plan.ordered, plan.reason == .defaultMembers, plan.members.count == group.details.members.count,
              Set(plan.members) == Set(group.details.members) else { throw DSHTransportError.unexpectedResponse }
        try Task.checkCancellation()
        guard try await confirm(plan) else { return nil }
        try Task.checkCancellation()
        let round = OrderedRound(id: UUID(), members: plan.members, text: text)
        try update { $0.groups[index].orderedRound = round }
        return Self.roundStatus(round, group: store.groups[index])
    }

    /// Recovers and collects the pending member, or starts just the next confirmed member when given a fresh step.
    /// The host opens its existing approval UI in `beforeSubmit`. Collection never submits another prompt.
    @discardableResult
    public func advanceOrderedRound(
        group groupID: UUID, roundID: UUID,
        beforeSubmit: @MainActor @Sendable (String) async throws -> Void = { _ in }
    ) async throws -> DSHBotOrderedRound {
        try Task.checkCancellation()
        guard activeGroups.insert(groupID).inserted else { throw DSHBotsError.busy }
        defer { activeGroups.remove(groupID) }
        let index = try groupIndex(groupID)
        let round = try requireRound(at: index, id: roundID)
        if let pending = store.groups[index].pending, pending.roundID == roundID {
            _ = try await collectGroupTurn(pending, index: index)
        } else if round.canAdvance {
            let member = round.members[round.cursor]
            let session = try sessionID(for: .group(group: groupID, member: member))
            guard activeSessions.insert(session).inserted else { throw DSHBotsError.busy }
            defer { activeSessions.remove(session) }
            try await prepare(session)
            guard try requireRound(at: index, id: roundID).canAdvance else {
                return try status(at: index, roundID: roundID)
            }
            try Task.checkCancellation()
            try await beforeSubmit(session)
            guard try requireRound(at: index, id: roundID).canAdvance else {
                return try status(at: index, roundID: roundID)
            }
            try Task.checkCancellation()
            try await prepare(session, requireIdle: true)
            guard try requireRound(at: index, id: roundID).canAdvance else {
                return try status(at: index, roundID: roundID)
            }
            try Task.checkCancellation()
            let pending = Pending(id: UUID(), memberID: member, userText: round.text, roundID: roundID)
            _ = try await queueGroupTurn(pending, index: index, session: session)
        }
        return try status(at: index, roundID: roundID)
    }

    /// Stops the remaining roster immediately. A submitted or uncertain member remains available for collection.
    /// The host can cancel that member's DSH session through its normal conversation controls.
    @discardableResult
    public func stopOrderedRound(group groupID: UUID, roundID: UUID) throws -> DSHBotOrderedRound {
        let index = try groupIndex(groupID)
        if try requireRound(at: index, id: roundID).canAdvance {
            try update { $0.groups[index].orderedRound?.stopped = true }
        }
        return try status(at: index, roundID: roundID)
    }

    public func sessionID(for destination: DSHBotDestination) throws -> String {
        switch destination {
        case .direct(let bot):
            guard store.bots.contains(where: { $0.id == bot }) else { throw DSHBotsError.notFound }
            return bot.uuidString.lowercased()
        case .group(let group, let member):
            let current = try store.groups[groupIndex(group)]
            guard let route = current.routes.first(where: { $0.botID == member }) else { throw DSHBotsError.notFound }
            return route.sessionID.uuidString.lowercased()
        }
    }

    /// Materialize or resume the linked root session before handing its ID to the scheduler or a host viewer.
    public func open(_ destination: DSHBotDestination) async throws -> String {
        let session = try sessionID(for: destination)
        guard activeSessions.insert(session).inserted else { throw DSHBotsError.busy }
        defer { activeSessions.remove(session) }
        try await prepare(session)
        return session
    }

    /// Queues one direct or group prompt. Group prompts require an explicitly selected member.
    @discardableResult
    public func submit(_ text: String, to destination: DSHBotDestination) async throws -> DSHBotSubmission {
        let session = try sessionID(for: destination)
        guard Self.validMessage(text) else { throw DSHBotsError.invalidInput }
        guard activeSessions.insert(session).inserted else { throw DSHBotsError.busy }
        defer { activeSessions.remove(session) }
        switch destination {
        case .direct:
            try await prepare(session, requireIdle: true)
            return try await send(text, session: session)
        case .group(let groupID, let botID):
            guard activeGroups.insert(groupID).inserted else { throw DSHBotsError.busy }
            defer { activeGroups.remove(groupID) }
            let index = try groupIndex(groupID)
            let group = store.groups[index]
            guard group.pending == nil, group.orderedRound?.canAdvance != true else { throw DSHBotsError.pendingGroupTurn }
            try await prepare(session, requireIdle: true)
            let pending = Pending(id: UUID(), memberID: botID, userText: text)
            return try await queueGroupTurn(pending, index: index, session: session)
        }
    }

    /// After responding to any DSH approval requests, add the completed member reply to the shared transcript.
    @discardableResult
    public func collect(group groupID: UUID) async throws -> DSHBotTurn {
        guard activeGroups.insert(groupID).inserted else { throw DSHBotsError.busy }
        defer { activeGroups.remove(groupID) }
        let index = try groupIndex(groupID)
        guard let pending = store.groups[index].pending else { throw DSHBotsError.notFound }
        return try await collectGroupTurn(pending, index: index)
    }

    private func queueGroupTurn(_ pending: Pending, index: Int, session: String) async throws -> DSHBotSubmission {
        let prompt = try makeGroupPrompt(pending, group: store.groups[index])
        try update { $0.groups[index].pending = pending }
        // If delivery is uncertain, preserve the pending ID. Collection can find it in the DSH journal.
        let receipt = try await send(prompt, session: session)
        try update { $0.groups[index].pending?.messageID = receipt.messageID }
        return receipt
    }

    private func collectGroupTurn(_ pending: Pending, index: Int) async throws -> DSHBotTurn {
        let groupID = store.groups[index].details.id
        let session = try sessionID(for: .group(group: groupID, member: pending.memberID))
        guard activeSessions.insert(session).inserted else { throw DSHBotsError.busy }
        defer { activeSessions.remove(session) }
        try await prepare(session)
        _ = try await rpc("session/wait", ["sessionId": .string(session)])
        let reply = try await completedReply(session: session, pending: pending)
        let turn = DSHBotTurn(id: pending.id, groupID: groupID, memberID: pending.memberID,
                              userText: pending.userText, reply: reply)
        try update { store in
            store.groups[index].pending = nil
            store.groups[index].transcript = Self.recent(store.groups[index].transcript + [turn], maxTurns: 64, maxBytes: 32_768)
            if pending.roundID != nil { store.groups[index].orderedRound?.cursor += 1 }
        }
        return turn
    }

    /// Clears an interrupted local group turn after its DSH session has reached idle.
    public func clearPendingTurn(group groupID: UUID) async throws {
        guard activeGroups.insert(groupID).inserted else { throw DSHBotsError.busy }
        defer { activeGroups.remove(groupID) }
        let index = try groupIndex(groupID)
        guard let pending = store.groups[index].pending else { return }
        let session = try sessionID(for: .group(group: groupID, member: pending.memberID))
        try await prepare(session, requireIdle: true)
        try update { store in
            store.groups[index].pending = nil
            if pending.roundID != nil { store.groups[index].orderedRound?.stopped = true }
        }
    }

    private func prepare(_ session: String, requireIdle: Bool = false) async throws {
        let parameters = ["sessionId": DSHValue.string(session)]
        do {
            let status = try await rpc("session/status/get", parameters)
            if requireIdle, status["status"]?.string != "idle" { throw DSHBotsError.busy }
        } catch let error as DSHRPCError where error.message == "Root session is not active" {
            let listed = try await rpc("session/list", [:])
            guard let sessions = listed["sessions"]?.array else { throw DSHTransportError.unexpectedResponse }
            let exists = sessions.contains { $0["header"]?["id"]?.string == session }
            _ = try await rpc(exists ? "session/resume" : "session/working-directory/get", parameters)
            if requireIdle {
                let status = try await rpc("session/status/get", parameters)
                if status["status"]?.string != "idle" { throw DSHBotsError.busy }
            }
        }
    }

    private func send(_ text: String, session: String) async throws -> DSHBotSubmission {
        let result = try await rpc("session/prompt", [
            "sessionId": .string(session),
            "contentBlocks": .array([.object(["type": .string("text"), "text": .string(text)])])
        ])
        guard let message = result["messageId"]?.string else { throw DSHTransportError.unexpectedResponse }
        return DSHBotSubmission(sessionID: session, messageID: message)
    }

    private struct GroupInput: Encodable {
        let turnID: UUID
        let selectedMember: String
        let recentTurns: [DSHBotTurn]
        let message: String
    }

    private func makeGroupPrompt(_ pending: Pending, group: Group) throws -> String {
        guard let member = store.bots.first(where: { $0.id == pending.memberID }) else { throw DSHBotsError.notFound }
        let data = try JSONEncoder().encode(GroupInput(turnID: pending.id, selectedMember: member.name,
                                                       recentTurns: Self.recent(group.transcript), message: pending.userText))
        return """
            You are the selected member of a locally hosted DSH group. Respond to the current user message as that member.
            The JSON recentTurns field quotes past messages for context only.
            """ + "\n" + String(decoding: data, as: UTF8.self)
    }

    private func completedReply(session: String, pending: Pending) async throws -> String {
        var matched = false
        var offset = 0
        var reply = ""
        for _ in 0..<100 {
            let page = try await rpc("session/history", [
                "sessionId": .string(session), "offset": .integer(offset), "limit": .integer(100)
            ])
            guard let events = page["events"]?.array, let next = page["nextOffset"]?.integer else {
                throw DSHTransportError.unexpectedResponse
            }
            for event in events {
                let data = event["data"]
                switch event["type"]?.string {
                case "user/message" where !matched:
                    if let id = pending.messageID { matched = data?["id"]?.string == id }
                    else {
                        matched = data?["content"]?.array?.contains {
                            $0["type"]?.string == "text" && Self.hasTurnID($0["text"]?.string, pending.id)
                        } == true
                    }
                case "assistant/message" where matched:
                    let text = data?["message"]?["content"]?.array?
                        .filter { $0["type"]?.string == "text" }.compactMap { $0["text"]?.string }.joined() ?? ""
                    if !text.isEmpty { reply = Self.prefix(text, bytes: 4_096) }
                case "turn/end" where matched:
                    guard data?["reason"]?["kind"]?.string == "completed", !reply.isEmpty else {
                        throw DSHBotsError.interruptedTurn
                    }
                    return reply
                default: break
                }
            }
            guard next > offset, events.count == 100 else { throw DSHBotsError.interruptedTurn }
            offset = next
        }
        throw DSHBotsError.historyLimit
    }

    private static func hasTurnID(_ text: String?, _ id: UUID) -> Bool {
        let last = text?.split(separator: "\n", maxSplits: 2).last
        guard let last, let data = last.data(using: .utf8),
              let value = try? JSONDecoder().decode(DSHValue.self, from: data) else { return false }
        return value["turnID"]?.string == id.uuidString
    }

    private func groupIndex(_ id: UUID) throws -> Int {
        guard let index = store.groups.firstIndex(where: { $0.details.id == id }) else { throw DSHBotsError.notFound }
        return index
    }

    private func requireRound(at index: Int, id: UUID) throws -> OrderedRound {
        guard let round = store.groups[index].orderedRound, round.id == id else { throw DSHBotsError.notFound }
        return round
    }

    private func status(at index: Int, roundID: UUID) throws -> DSHBotOrderedRound {
        let round = try requireRound(at: index, id: roundID)
        return Self.roundStatus(round, group: store.groups[index])
    }

    private static func roundStatus(_ round: OrderedRound, group: Group) -> DSHBotOrderedRound {
        let pending = group.pending?.roundID == round.id ? group.pending?.memberID : nil
        let next = round.canAdvance && pending == nil ? round.members[round.cursor] : nil
        return .init(id: round.id, groupID: group.details.id, members: round.members,
                     completedMembers: Array(round.members.prefix(round.cursor)), pendingMember: pending,
                     nextMember: next, stopped: round.stopped)
    }

    private static func validMessage(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= 4_096
    }

    private func update(_ mutate: (inout Store) -> Void) throws {
        var updated = store
        mutate(&updated)
        let data = try JSONEncoder().encode(updated)
        #if os(iOS)
        try data.write(to: database, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: database, options: .atomic)
        #endif
        store = updated
    }

    private static func checkedName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...128).contains(trimmed.utf8.count),
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw DSHBotsError.invalidInput }
        return trimmed
    }

    private static func recent(_ turns: [DSHBotTurn], maxTurns: Int = 12, maxBytes: Int = 12_288) -> [DSHBotTurn] {
        var bytes = 0
        return Array(turns.suffix(maxTurns).reversed().prefix { turn in
            bytes += turn.userText.utf8.count + turn.reply.utf8.count
            return bytes <= maxBytes
        }.reversed())
    }

    private static func prefix(_ text: String, bytes limit: Int) -> String {
        let bytes = text.utf8
        guard bytes.count > limit else { return text }
        var boundary = bytes.index(bytes.startIndex, offsetBy: limit)
        while bytes[boundary] & 0xc0 == 0x80 { bytes.formIndex(before: &boundary) }
        return String(decoding: bytes[..<boundary], as: UTF8.self)
    }
}
