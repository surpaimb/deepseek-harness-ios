import Foundation

public struct DSHPendingInput: Decodable, Sendable {
    public struct Item: Decodable, Sendable, Identifiable {
        public let id: String
        public let text: String
        public let imageCount: Int
        public let editable: Bool
    }

    public let nextStep: [Item]
    public let nextTurn: [Item]
}

public enum DSHQueuedInputAction: Sendable {
    case edit(String)
    case remove
    case steer
}

public extension DSHClient {
    /// Returns messages that the local DSH agent has yet to claim.
    func pendingInput(sessionID: String) async throws -> DSHPendingInput {
        let response = try await call("session/input/list", params: ["sessionId": .string(sessionID)])
        return try JSONDecoder().decode(DSHPendingInput.self, from: JSONEncoder().encode(response))
    }

    /// Submits text to the next DSH step boundary.
    @discardableResult
    func steer(_ text: String, sessionID: String) async throws -> String {
        let response = try await call("session/input/steer", params: [
            "sessionId": .string(sessionID), "text": .string(text)
        ])
        guard let id = response["messageId"]?.string else { throw DSHTransportError.unexpectedResponse }
        return id
    }

    /// Updates a message while it is still queued for a later turn.
    func updateQueuedInput(_ messageID: String, action: DSHQueuedInputAction, sessionID: String) async throws {
        var params: [String: DSHValue] = ["sessionId": .string(sessionID), "messageId": .string(messageID)]
        switch action {
        case .edit(let text):
            params["action"] = .string("edit")
            params["text"] = .string(text)
        case .remove:
            params["action"] = .string("remove")
        case .steer:
            params["action"] = .string("steer")
        }
        try await call("session/input/update", params: params)
    }
}
