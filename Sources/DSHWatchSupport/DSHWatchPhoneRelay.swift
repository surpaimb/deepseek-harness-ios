import Foundation

#if os(iOS)
import WatchConnectivity

/// The iPhone host owns one relay and maps its opaque approval IDs to the current in-app operation.
@MainActor
public final class DSHWatchPhoneRelay: NSObject, WCSessionDelegate {
    private let connection: WCSession?
    private let acceptsBackgroundDecisions: Bool
    private let decide: @MainActor (DSHWatchApproval, DSHWatchDecision.Choice) -> Bool
    private var progress: DSHWatchProgress?
    private var approvals = WatchApprovalWindow()
    private var activationFailure: DSHWatchAvailability?

    public var onAvailabilityChange: (@MainActor (DSHWatchAvailability) -> Void)?

    public convenience init(onDecision: @escaping @MainActor (DSHWatchApproval, DSHWatchDecision.Choice) -> Void) throws {
        try self.init(acceptsBackgroundDecisions: true) { approval, choice in
            onDecision(approval, choice)
            return true
        }
    }

    /// Return true only after the current host request has accepted the decision for submission.
    public init(acceptsBackgroundDecisions: Bool,
                decide: @escaping @MainActor (DSHWatchApproval, DSHWatchDecision.Choice) -> Bool) throws {
        let connection = WCSession.isSupported() ? WCSession.default : nil
        guard connection?.delegate == nil else { throw DSHWatchRelayError.sessionAlreadyManaged }
        self.connection = connection
        self.acceptsBackgroundDecisions = acceptsBackgroundDecisions
        self.decide = decide
        super.init()
        connection?.delegate = self
    }

    public var availability: DSHWatchAvailability {
        guard let connection else { return .unsupported }
        guard connection.activationState == .activated else { return activationFailure ?? .inactive }
        guard connection.isPaired else { return .unpaired }
        guard connection.isWatchAppInstalled else { return .watchAppMissing }
        return .paired(reachable: connection.isReachable)
    }

    public func activate() {
        activationFailure = nil
        connection?.activate()
    }

    /// Sends the latest progress snapshot. Only opaque session IDs and numeric progress appear in the payload.
    public func publish(_ progress: DSHWatchProgress) throws {
        if let percent = progress.percentComplete, percent > 100 { throw DSHWatchRelayError.invalidProgress }
        let session = try pairedSession()
        self.progress = progress
        try sendSnapshot(using: session)
    }

    /// Offer a pending decision after the host has prepared a user-visible approval on the iPhone.
    @discardableResult
    public func offerApproval(for sessionID: UUID, lifetime: TimeInterval = 60) throws -> DSHWatchApproval {
        let session = try pairedSession()
        let approval = try approvals.issue(sessionID: sessionID, lifetime: lifetime)
        do { try sendSnapshot(using: session) }
        catch {
            approvals.revoke(approval.id)
            throw error
        }
        return approval
    }

    public func revokeApproval(_ id: UUID) {
        approvals.revoke(id)
        refreshSnapshot()
    }

    /// Clear local approvals and progress when the host changes account or stops relaying a session.
    public func clear() {
        approvals.revokeAll()
        progress = nil
        refreshSnapshot()
    }

    nonisolated public func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let failure: DSHWatchAvailability? = (error as? WCError)?.code == .deviceNotPaired ? .unpaired : nil
        DispatchQueue.main.async { [weak self] in
            self?.activationFailure = failure
            self?.refreshSnapshot()
            self?.notifyAvailabilityChange()
        }
    }

    nonisolated public func sessionDidBecomeInactive(_ session: WCSession) {
        DispatchQueue.main.async { [weak self] in
            self?.clear()
            self?.notifyAvailabilityChange()
        }
    }

    nonisolated public func sessionDidDeactivate(_ session: WCSession) {
        DispatchQueue.main.async { [weak self] in
            self?.clear()
            self?.notifyAvailabilityChange()
            self?.activate()
        }
    }

    nonisolated public func sessionWatchStateDidChange(_ session: WCSession) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if case .paired = availability { refreshSnapshot() }
            else { clear() }
            notifyAvailabilityChange()
        }
    }

    nonisolated public func sessionReachabilityDidChange(_ session: WCSession) {
        DispatchQueue.main.async { [weak self] in self?.notifyAvailabilityChange() }
    }

    nonisolated public func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
        DispatchQueue.main.async { [weak self] in _ = self?.receive(messageData) }
    }

    nonisolated public func session(_ session: WCSession, didReceiveMessageData messageData: Data,
                                    replyHandler: @escaping (Data) -> Void) {
        // WatchConnectivity permits sending its one-time reply after the delegate callback returns.
        let reply = WatchConnectivityReply(send: replyHandler)
        DispatchQueue.main.async { [weak self] in
            let receipt = self?.receive(messageData) ?? DSHWatchDecisionReceipt(
                approvalID: nil, sessionID: nil, status: .unavailable
            )
            reply.send((try? JSONEncoder().encode(receipt)) ?? Data())
        }
    }

    nonisolated public func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        guard let data = userInfo[DSHWatchDecision.userInfoKey] as? Data else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.acceptsBackgroundDecisions else { return }
            _ = self.receive(data)
        }
    }

    private func receive(_ data: Data) -> DSHWatchDecisionReceipt {
        guard data.count <= 512, let decision = try? JSONDecoder().decode(DSHWatchDecision.self, from: data) else {
            return DSHWatchDecisionReceipt(approvalID: nil, sessionID: nil, status: .invalid)
        }
        func receipt(_ status: DSHWatchDecisionReceipt.Status) -> DSHWatchDecisionReceipt {
            .init(approvalID: decision.approvalID, sessionID: decision.sessionID, status: status)
        }
        guard case .paired = availability else { return receipt(.unavailable) }
        guard let approval = approvals.consume(decision) else {
            refreshSnapshot()
            return receipt(.noLongerPending)
        }
        let accepted = decide(approval, decision.choice)
        refreshSnapshot()
        return receipt(accepted ? .accepted : .noLongerPending)
    }

    private func notifyAvailabilityChange() { onAvailabilityChange?(availability) }

    private func pairedSession() throws -> WCSession {
        let availability = availability
        guard let connection, case .paired = availability else { throw DSHWatchRelayError.unavailable(availability) }
        return connection
    }

    private func refreshSnapshot() {
        if let session = try? pairedSession() { try? sendSnapshot(using: session) }
    }

    private func sendSnapshot(using session: WCSession) throws {
        let snapshot = DSHWatchSnapshot(progress: progress, approvals: approvals.active())
        let data = try JSONEncoder().encode(snapshot)
        try session.updateApplicationContext([DSHWatchSnapshot.contextKey: data])
    }
}

private struct WatchConnectivityReply: @unchecked Sendable {
    let send: (Data) -> Void
}
#endif
