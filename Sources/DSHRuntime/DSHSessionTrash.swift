import Foundation

public struct DSHTrashedSession: Decodable, Sendable, Equatable, Identifiable {
    public let sessionId: String
    public let createdAt: Int64
    public let eventCount: Int

    public var id: String { sessionId }
    public var creationDate: Date { Date(timeIntervalSince1970: Double(createdAt) / 1000) }
}

public struct DSHSessionTrashCandidate: Decodable, Sendable, Equatable, Identifiable {
    public let sessionId: String
    public let createdAt: Int64
    public let eventCount: Int

    public var id: String { sessionId }
    public var creationDate: Date { Date(timeIntervalSince1970: Double(createdAt) / 1000) }
}

public struct DSHSessionPurgeResult: Sendable, Equatable {
    public let changed: Bool
    public let attachmentCleanupPending: Bool
}

public extension DSHClient {
    /// Lists closed local root sessions in the current account and workspace.
    func sessionTrashCandidates() async throws -> [DSHSessionTrashCandidate] {
        try await decodeTrashSessions("session/trash/candidates")
    }

    /// Returns the recoverable root sessions for the current account and workspace.
    func trashedSessions() async throws -> [DSHTrashedSession] {
        try await decodeTrashSessions("session/trash/list")
    }

    /// Call after the user confirms sending a detached session to the trash.
    /// Returns false if the session was already in the trash.
    @discardableResult
    func moveSessionToTrash(sessionID: String) async throws -> Bool {
        try await updateSessionTrash("move", sessionID: sessionID)
    }

    /// Restores the original session ID and journal for ordinary resume.
    /// Returns false if the session was already restored.
    @discardableResult
    func restoreTrashedSession(sessionID: String) async throws -> Bool {
        try await updateSessionTrash("restore", sessionID: sessionID)
    }

    /// Permanently removes an eligible trashed session after the host presents its identity for confirmation.
    /// Returns false if the confirmation is declined or the session was already removed.
    @discardableResult
    func permanentlyDeleteTrashedSession(
        _ item: DSHTrashedSession,
        confirm: @MainActor (DSHTrashedSession) async throws -> Bool
    ) async throws -> Bool {
        try await purgeTrashedSession(item, confirm: confirm).changed
    }

    /// Permanently removes a trashed journal and reports whether private image copies are pending cleanup.
    func purgeTrashedSession(
        _ item: DSHTrashedSession,
        confirm: @MainActor (DSHTrashedSession) async throws -> Bool
    ) async throws -> DSHSessionPurgeResult {
        try Task.checkCancellation()
        guard try await confirm(item) else { return .init(changed: false, attachmentCleanupPending: false) }
        try Task.checkCancellation()
        let result = try await call("session/trash/purge", params: [
            "sessionId": .string(item.id), "confirmSessionId": .string(item.id),
            "expectedEventCount": .integer(item.eventCount)
        ])
        guard case .bool(let pending) = result["attachmentCleanupPending"] ?? .bool(false) else {
            throw DSHTransportError.unexpectedResponse
        }
        return try .init(changed: trashChanged(result), attachmentCleanupPending: pending)
    }

    private func updateSessionTrash(_ action: String, sessionID: String) async throws -> Bool {
        let result = try await call("session/trash/\(action)", params: ["sessionId": .string(sessionID)])
        return try trashChanged(result)
    }

    private func decodeTrashSessions<Session: Decodable>(_ method: String) async throws -> [Session] {
        let result = try await call(method)
        guard let sessions = result["sessions"], sessions.array != nil else {
            throw DSHTransportError.unexpectedResponse
        }
        return try JSONDecoder().decode([Session].self, from: JSONEncoder().encode(sessions))
    }

    private func trashChanged(_ result: DSHValue) throws -> Bool {
        guard case .bool(let changed)? = result["changed"] else {
            throw DSHTransportError.unexpectedResponse
        }
        return changed
    }
}
