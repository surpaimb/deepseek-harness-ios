import Foundation

public enum DSHWatchAvailability: Equatable, Sendable {
    case unsupported
    case inactive
    case unpaired
    case watchAppMissing
    case paired(reachable: Bool)
}

public enum DSHWatchRelayError: Error, Equatable, Sendable {
    case unavailable(DSHWatchAvailability)
    case sessionAlreadyManaged
    case invalidProgress
    case invalidLifetime
    case tooManyApprovals
}

public struct DSHWatchProgress: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable { case running, waitingForApproval, completed, failed }

    public let sessionID: UUID
    public let phase: Phase
    public let percentComplete: UInt8?

    public init(sessionID: UUID, phase: Phase, percentComplete: UInt8? = nil) {
        self.sessionID = sessionID
        self.phase = phase
        self.percentComplete = percentComplete
    }
}

public struct DSHWatchApproval: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let sessionID: UUID
    public let expiresAt: Date
}

public struct DSHWatchDecision: Codable, Equatable, Sendable {
    public enum Choice: String, Codable, Sendable { case allowOnce, deny }

    public let approvalID: UUID
    public let sessionID: UUID
    public let choice: Choice

    public init(approval: DSHWatchApproval, choice: Choice) {
        approvalID = approval.id
        sessionID = approval.sessionID
        self.choice = choice
    }
}

public struct DSHWatchSnapshot: Codable, Equatable, Sendable {
    public static let contextKey = "dsh-watch-snapshot-v1"
    public let progress: DSHWatchProgress?
    public let approvals: [DSHWatchApproval]
}

extension DSHWatchDecision {
    public static let userInfoKey = "dsh-watch-decision-v1"
}

/// Acknowledges the iPhone relay's handling of a decision. Accepted means delivered to
/// the host's approval handler. The host still owns the operation and its result.
public struct DSHWatchDecisionReceipt: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case accepted, noLongerPending, unavailable, invalid }

    public let approvalID: UUID?
    public let sessionID: UUID?
    public let status: Status
}

public enum DSHWatchClientError: Error, Equatable, Sendable {
    case sessionAlreadyManaged
    case phoneUnreachable
    case noLongerPending
    case decisionInFlight
    case invalidReceipt
}

struct WatchClientState {
    private(set) var progress: DSHWatchProgress?
    private var approvals: [DSHWatchApproval] = []
    private var inFlight: Set<UUID> = []
    private var resolved: [UUID] = []

    mutating func receiveSnapshot(_ data: Data, now: Date = Date()) -> Bool {
        guard data.count <= 8192, let snapshot = try? JSONDecoder().decode(DSHWatchSnapshot.self, from: data),
              snapshot.approvals.count <= 16, Set(snapshot.approvals.map(\.id)).count == snapshot.approvals.count,
              snapshot.progress?.percentComplete.map({ $0 <= 100 }) ?? true else { return false }
        progress = snapshot.progress
        approvals = snapshot.approvals.filter { $0.expiresAt > now && !resolved.contains($0.id) }
        return true
    }

    func pending(now: Date = Date()) -> [DSHWatchApproval] {
        approvals.filter { $0.expiresAt > now && !inFlight.contains($0.id) }
    }

    mutating func clearSnapshot() {
        progress = nil
        approvals.removeAll()
    }

    mutating func begin(approvalID: UUID, choice: DSHWatchDecision.Choice, now: Date = Date()) throws -> DSHWatchDecision {
        guard !inFlight.contains(approvalID) else { throw DSHWatchClientError.decisionInFlight }
        guard let approval = pending(now: now).first(where: { $0.id == approvalID }) else {
            throw DSHWatchClientError.noLongerPending
        }
        inFlight.insert(approvalID)
        return DSHWatchDecision(approval: approval, choice: choice)
    }

    mutating func complete(_ data: Data, for decision: DSHWatchDecision) throws -> DSHWatchDecisionReceipt {
        guard data.count <= 512, let receipt = try? JSONDecoder().decode(DSHWatchDecisionReceipt.self, from: data),
              receipt.approvalID == decision.approvalID, receipt.sessionID == decision.sessionID else {
            throw DSHWatchClientError.invalidReceipt
        }
        if receipt.status == .accepted || receipt.status == .noLongerPending {
            approvals.removeAll { $0.id == decision.approvalID }
            resolved.append(decision.approvalID)
            if resolved.count > 64 { resolved.removeFirst() }
        }
        return receipt
    }

    mutating func finish(_ approvalID: UUID) { inFlight.remove(approvalID) }
}

struct WatchApprovalWindow {
    private struct Pending {
        let approval: DSHWatchApproval
        let deadline: TimeInterval
    }

    private var pending: [UUID: Pending] = [:]

    mutating func issue(
        sessionID: UUID, lifetime: TimeInterval, now: Date = Date(), uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) throws -> DSHWatchApproval {
        guard (1...120).contains(lifetime) else { throw DSHWatchRelayError.invalidLifetime }
        _ = active(now: now, uptime: uptime)
        guard pending.count < 16 else { throw DSHWatchRelayError.tooManyApprovals }
        let approval = DSHWatchApproval(id: UUID(), sessionID: sessionID, expiresAt: now.addingTimeInterval(lifetime))
        pending[approval.id] = Pending(approval: approval, deadline: uptime + lifetime)
        return approval
    }

    mutating func consume(
        _ response: DSHWatchDecision, now: Date = Date(), uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> DSHWatchApproval? {
        _ = active(now: now, uptime: uptime)
        guard pending[response.approvalID]?.approval.sessionID == response.sessionID else { return nil }
        return pending.removeValue(forKey: response.approvalID)?.approval
    }

    mutating func active(now: Date = Date(), uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [DSHWatchApproval] {
        pending = pending.filter { $0.value.approval.expiresAt > now && $0.value.deadline > uptime }
        return pending.values.map(\.approval).sorted { $0.expiresAt < $1.expiresAt }
    }

    mutating func revoke(_ id: UUID) { pending.removeValue(forKey: id) }
    mutating func revokeAll() { pending.removeAll() }
}
