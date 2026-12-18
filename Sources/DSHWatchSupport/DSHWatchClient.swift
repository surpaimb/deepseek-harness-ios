#if os(watchOS)
import Combine
import Foundation
import WatchConnectivity

public enum DSHWatchConnectionStatus: Equatable, Sendable {
    case unsupported
    case inactive
    case phoneAppMissing
    case connected(reachable: Bool)
}

/// The Watch app owns one client for its WCSession. The iPhone authorizes all decisions.
@MainActor
public final class DSHWatchClient: NSObject, ObservableObject, WCSessionDelegate {
    @Published public private(set) var status: DSHWatchConnectionStatus = .inactive
    @Published public private(set) var progress: DSHWatchProgress?
    @Published public private(set) var approvals: [DSHWatchApproval] = []

    private let connection: WCSession?
    private var state = WatchClientState()
    private var expirationTask: Task<Void, Never>?

    public override init() {
        connection = WCSession.isSupported() ? WCSession.default : nil
        super.init()
    }

    public func activate() throws {
        guard let connection else {
            status = .unsupported
            return
        }
        guard connection.delegate == nil || connection.delegate === self else {
            throw DSHWatchClientError.sessionAlreadyManaged
        }
        connection.delegate = self
        connection.activate()
        refreshConnection()
    }

    /// Submits a live decision and returns the iPhone relay's acknowledgement for that approval.
    public func respond(to approvalID: UUID, choice: DSHWatchDecision.Choice) async throws -> DSHWatchDecisionReceipt {
        try Task.checkCancellation()
        refreshConnection()
        guard status == .connected(reachable: true), let connection else { throw DSHWatchClientError.phoneUnreachable }
        let decision = try state.begin(approvalID: approvalID, choice: choice)
        publishState()
        defer {
            state.finish(approvalID)
            publishState()
        }
        let data = try JSONEncoder().encode(decision)
        let response: Data = try await withCheckedThrowingContinuation { continuation in
            connection.sendMessageData(data, replyHandler: { continuation.resume(returning: $0) },
                                       errorHandler: { continuation.resume(throwing: $0) })
        }
        return try state.complete(response, for: decision)
    }

    nonisolated public func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                                    error: Error?) {
        DispatchQueue.main.async { [weak self] in self?.refreshConnection() }
    }

    nonisolated public func sessionReachabilityDidChange(_ session: WCSession) {
        DispatchQueue.main.async { [weak self] in self?.refreshConnection() }
    }

    nonisolated public func sessionCompanionAppInstalledDidChange(_ session: WCSession) {
        DispatchQueue.main.async { [weak self] in self?.refreshConnection() }
    }

    nonisolated public func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        // Read the latest cached context on the actor, including any context that arrived since this callback.
        DispatchQueue.main.async { [weak self] in self?.refreshConnection() }
    }

    private func refreshConnection() {
        if let connection {
            if connection.activationState != .activated { status = .inactive }
            else if !connection.isCompanionAppInstalled {
                status = .phoneAppMissing
                state.clearSnapshot()
            }
            else {
                status = .connected(reachable: connection.isReachable)
                if let snapshot = connection.receivedApplicationContext[DSHWatchSnapshot.contextKey] as? Data {
                    _ = state.receiveSnapshot(snapshot)
                } else {
                    state.clearSnapshot()
                }
            }
        } else {
            status = .unsupported
        }
        publishState()
    }

    private func publishState() {
        expirationTask?.cancel()
        guard case .connected = status else {
            progress = nil
            approvals = []
            return
        }
        progress = state.progress
        approvals = state.pending()
        guard let expiresAt = approvals.map(\.expiresAt).min() else { return }
        let interval = min(120, max(0.01, expiresAt.timeIntervalSinceNow))
        expirationTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000)) }
            catch { return }
            self?.publishState()
        }
    }
}
#endif
