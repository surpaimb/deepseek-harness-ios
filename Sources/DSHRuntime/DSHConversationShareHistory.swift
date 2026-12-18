#if os(iOS) || os(macOS)
import Foundation

public struct DSHConversationShareHistory: Sendable {
    public let turns: [DSHConversationShareTurn]
    public let omittedTurnCount: Int
}

extension DSHClient {
    /// Read settled turns in this client's bound workspace without loading any attachment bytes.
    public func conversationShareHistory(sessionID: String) async throws -> DSHConversationShareHistory {
        try await DSHConversationShareHistory.read { offset, limit in
            try await self.call("session/history", params: [
                "sessionId": .string(sessionID), "offset": .integer(offset), "limit": .integer(limit)
            ])
        }
    }
}

extension DSHConversationShareHistory {
    private static let pageSize = 100
    private static let maximumPages = 100
    private static let maximumPreviewTurns = 32
    private static let maximumTurnBytes = 128 * 1024
    private static let maximumTurnMessages = 36

    private struct Turn {
        let number: Int
        let id: String
        var messages: [DSHConversationShareMessage] = []
        var bytes = 0
        var oversized = false

        mutating func append(_ role: DSHConversationShareMessage.Role, from content: DSHValue?) {
            guard !oversized, let blocks = content?.array else { return }
            var text = ""
            var addedBytes = 0
            for block in blocks where block["type"]?.string == "text" {
                guard let part = block["text"]?.string else { continue }
                addedBytes += part.utf8.count
                guard addedBytes <= DSHConversationShareHistory.maximumTurnBytes - bytes else {
                    oversized = true
                    messages.removeAll()
                    return
                }
                text.append(part)
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            guard messages.count < DSHConversationShareHistory.maximumTurnMessages else {
                oversized = true
                messages.removeAll()
                return
            }
            bytes += addedBytes
            messages.append(.init(role: role, text: text))
        }
    }

    static func read(page: (Int, Int) async throws -> DSHValue) async throws -> Self {
        var offset = 0
        var pending: Turn?
        var retained: [DSHConversationShareTurn] = []
        var omitted = 0
        for _ in 0..<maximumPages {
            try Task.checkCancellation()
            let result = try await page(offset, pageSize)
            guard let events = result["events"]?.array, events.count <= pageSize,
                  result["nextOffset"]?.integer == offset + events.count else {
                throw DSHTransportError.unexpectedResponse
            }
            for event in events {
                let data = event["data"]
                switch event["type"]?.string {
                case "turn/start":
                    guard let number = data?["turn"]?.integer, let seq = event["seq"]?.integer else {
                        pending = nil
                        continue
                    }
                    pending = Turn(number: number, id: String(seq))
                case "user/message" where data?["source"]?["kind"]?.string == "user":
                    pending?.append(.user, from: data?["content"])
                case "assistant/message" where pending?.number == data?["turn"]?.integer:
                    pending?.append(.assistant, from: data?["message"]?["content"])
                case "turn/end":
                    if let complete = pending, complete.number == data?["turn"]?.integer {
                        if complete.oversized {
                            omitted += 1
                        } else if !complete.messages.isEmpty {
                            retained.append(.init(id: complete.id, messages: complete.messages))
                            if retained.count > maximumPreviewTurns {
                                retained.removeFirst()
                                omitted += 1
                            }
                        }
                    }
                    pending = nil
                default: break
                }
            }
            if events.count < pageSize {
                return Self(turns: retained, omittedTurnCount: omitted)
            }
            offset += events.count
        }
        throw DSHConversationShareHistoryError.historyTooLong
    }
}

public enum DSHConversationShareHistoryError: LocalizedError {
    case historyTooLong

    public var errorDescription: String? {
        "This conversation is too long to select turns for a single image."
    }
}
#endif
