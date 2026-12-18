import Foundation

public struct DSHFeatureSupport: Decodable, Sendable {
    public struct Entry: Decodable, Sendable {
        public enum State: String, Decodable, Sendable {
            case available, requiresConfiguration, requiresService, unavailable
        }

        public let state: State
        public let reason: String?
    }

    public let dshVersion: String
    public let features: [String: Entry]
}

public struct DSHSessionReadingState: Decodable, Equatable, Sendable {
    public let sessionId: String
    public let completedTurn: Int
    public let readTurn: Int
    public let manualUnread: Bool
    public let failed: Bool

    public var isUnread: Bool { manualUnread || completedTurn > readTurn }

    public enum Action: Sendable {
        case unread
        case read(throughTurn: Int)
        case acknowledge(throughTurn: Int)
    }

    public init?(event: DSHMessage) throws {
        guard event.method == "session.reading-changed", let params = event.params else { return nil }
        self = try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(params))
    }
}

public struct DSHSideConversation: Decodable, Equatable, Sendable {
    public let sessionId: String
    public let parentSessionId: String
    public let inheritedEventCount: Int
    public let title: String
}

public struct DSHSessionRecoveryState: Decodable, Equatable, Sendable {
    public let available: Bool
    public let turn: Int?
    public let reason: String?
}

public struct DSHTimelineSnapshot: Decodable, Equatable, Sendable {
    public let asOfSeq: Int
    public let projection: DSHValue
    public let stopped: Bool
}

public extension DSHClient {
    func sessionRecoveryState(sessionID: String) async throws -> DSHSessionRecoveryState {
        let reply = try await call("session/recovery/get", params: ["sessionId": .string(sessionID)])
        return try JSONDecoder().decode(DSHSessionRecoveryState.self, from: JSONEncoder().encode(reply))
    }

    /// Queues a fresh request to continue the confirmed interrupted turn. Receive updates through `events()`.
    @discardableResult
    func continueInterruptedSession(sessionID: String, confirmedTurn: Int) async throws -> DSHValue {
        try await call("session/recovery/continue", params: ["sessionId": .string(sessionID), "turn": .integer(confirmedTurn)])
    }

    /// Reads the upstream Timeline task tree and discussion projection, with its event sequence watermark.
    func timeline(sessionID: String) async throws -> DSHTimelineSnapshot {
        let reply = try await call("session/timeline", params: ["sessionId": .string(sessionID)])
        return try JSONDecoder().decode(DSHTimelineSnapshot.self, from: JSONEncoder().encode(reply))
    }

    /// Reports the embedded DSH version and capability prerequisites. Available before initialization.
    func featureSupport() async throws -> DSHFeatureSupport {
        let reply = try await call("runtime/feature-support")
        return try JSONDecoder().decode(DSHFeatureSupport.self, from: JSONEncoder().encode(reply))
    }

    func sessionReadingState(sessionID: String) async throws -> DSHSessionReadingState {
        let reply = try await call("session/reading/get", params: ["sessionId": .string(sessionID)])
        return try JSONDecoder().decode(DSHSessionReadingState.self, from: JSONEncoder().encode(reply))
    }

    /// Acknowledge only the last completed turn displayed to the user.
    func markSessionReading(sessionID: String, action: DSHSessionReadingState.Action) async throws {
        var params: [String: DSHValue] = ["sessionId": .string(sessionID)]
        switch action {
        case .unread:
            params["action"] = .string("unread")
        case .read(let turn):
            params["action"] = .string("read")
            params["throughTurn"] = .integer(turn)
        case .acknowledge(let turn):
            params["action"] = .string("acknowledge")
            params["throughTurn"] = .integer(turn)
        }
        try await call("session/reading/mark", params: params)
    }

    /// Branches through the inclusive sequence of a displayed history event. Open the returned ID through ACP.
    func createSideConversation(sessionID: String, throughSequence: Int, title: String) async throws -> DSHSideConversation {
        let reply = try await call("session/side/create", params: [
            "sessionId": .string(sessionID), "throughSeq": .integer(throughSequence), "title": .string(title)
        ])
        return try JSONDecoder().decode(DSHSideConversation.self, from: JSONEncoder().encode(reply))
    }

    func renameSideConversation(sessionID: String, title: String) async throws {
        try await call("session/side/rename", params: ["sessionId": .string(sessionID), "title": .string(title)])
    }
}
