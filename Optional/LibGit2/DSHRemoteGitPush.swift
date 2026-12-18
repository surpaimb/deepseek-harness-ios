import DSHLibGit2
import DSHRuntime
import Foundation

/// Push one committed tip to one existing HTTPS branch after host review.
public struct DSHRemoteGitPush: Sendable {
    public struct Request: Equatable, Sendable {
        public let repositoryPath: String
        public let destination: DSHRemoteGit.Request
        public let expectedRemoteCommit: String
        public let localCommit: String

        public init(repositoryPath: String, destination: DSHRemoteGit.Request, expectedRemoteCommit: String,
                    localCommit: String) throws {
            guard destination.credential != nil, isLowercaseHex(expectedRemoteCommit, count: 40),
                  isLowercaseHex(localCommit, count: 40), expectedRemoteCommit != localCommit,
                  expectedRemoteCommit.contains(where: { $0 != "0" }), localCommit.contains(where: { $0 != "0" }) else {
                throw Failure.invalidRequest
            }
            self.repositoryPath = repositoryPath
            self.destination = destination
            self.expectedRemoteCommit = expectedRemoteCommit
            self.localCommit = localCommit
        }
    }

    public struct Preview: Equatable, Sendable {
        public let request: Request
        public let localBranch: String
    }

    public struct Receipt: Equatable, Sendable {
        public let repository: URL
        public let branch: String
        public let commit: String
        public let bytesSent: UInt64
    }

    public enum Failure: Error, Equatable, LocalizedError, Sendable {
        case invalidRequest
        case localBranchChanged
        case shallowSource
        case notFastForward
        case remoteBranchChanged
        case remoteRejected
        case transferLimit
        case timeout
        case outcomeUnknown
        case native(Int32)

        public var errorDescription: String? {
            switch self {
            case .invalidRequest: return "Select a credential and two distinct full commit IDs for this push."
            case .localBranchChanged: return "The local branch or its selected commit changed."
            case .shallowSource: return "Fast-forward push requires complete local Git history."
            case .notFastForward: return "The local commit must descend from the selected remote commit."
            case .remoteBranchChanged: return "The remote branch tip differs from the reviewed commit."
            case .remoteRejected: return "The Git server refused the branch update."
            case .transferLimit: return "The Git push exceeds the transfer limit."
            case .timeout: return "The Git server did not respond in time."
            case .outcomeUnknown: return "The server did not confirm the push. Check the remote branch before retrying."
            case .native(let code): return "Native Git could not push the selected branch (libgit2 \(code))."
            }
        }
    }

    public typealias Confirmation = @MainActor @Sendable (Preview) async throws -> Bool
    private let workspace: DSHWorkspace
    private let credentials: DSHRemoteGitCredentialVault

    public init(workspace: DSHWorkspace, credentials: DSHRemoteGitCredentialVault) {
        self.workspace = workspace
        self.credentials = credentials
    }

    public func push(_ request: Request, confirm: @escaping Confirmation) async throws -> Receipt? {
        try Task.checkCancellation()
        guard let selection = request.destination.credential else { throw Failure.invalidRequest }
        try credentials.validate(selection, origin: request.destination.origin)
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("DSHGitPush-\(UUID().uuidString)", isDirectory: true)
        var snapshot = GitSnapshot(workspace: workspace, repositoryPath: request.repositoryPath, directory: temporary,
                                   byteLimit: 24 * 1024 * 1024, entryLimit: 4000)
        let head = try await snapshot.sourceHead()
        guard let ref = head.reference, head.commit == request.localCommit else { throw Failure.localBranchChanged }
        let preview = Preview(request: request, localBranch: String(ref.dropFirst("refs/heads/".count)))
        guard try await confirm(preview) else { return nil }
        try Task.checkCancellation()
        guard try await snapshot.sourceHead() == head else { throw Failure.localBranchChanged }
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temporary) }
        _ = try await snapshot.copy()
        guard snapshot.shallowRoots.isEmpty else { throw Failure.shallowSource }
        guard try await snapshot.sourceHead() == head else { throw Failure.localBranchChanged }
        let material = try credentials.resolve(selection, origin: request.destination.origin)
        try Task.checkCancellation()
        return try await Self.upload(request, material: material, repository: temporary)
    }

    private static func upload(_ request: Request, material: DSHRemoteGitCredentialVault.Material,
                               repository: URL) async throws -> Receipt {
        guard let control = DSHGitTransferControl() else { throw Failure.native(-1) }
        let target = request.destination
        let receipt = await withTaskCancellationHandler {
            var result = dsh_git_push_result()
            let status = dsh_git_push_approved_https(&result, control.value, target.url.absoluteString, target.host,
                                                      target.port, target.url.path, material.username, material.secret,
                                                      target.branch, request.expectedRemoteCommit, request.localCommit,
                                                      repository.path)
            return (status, result)
        } onCancel: {
            dsh_git_transfer_cancel(control.value)
        }
        let (status, result) = receipt
        if status == 0, result.acknowledged != 0 {
            return Receipt(repository: target.url, branch: target.branch, commit: request.localCommit,
                           bytesSent: result.sent_bytes)
        }
        if result.reason == DSH_GIT_STOP_REMOTE_REJECTED { throw Failure.remoteRejected }
        if result.body_started != 0 { throw Failure.outcomeUnknown }
        try Task.checkCancellation()
        if result.reason == DSH_GIT_STOP_REMOTE_CHANGED { throw Failure.remoteBranchChanged }
        if result.reason == DSH_GIT_STOP_LIMIT { throw Failure.transferLimit }
        if result.reason == DSH_GIT_STOP_TIMEOUT || status == GIT_TIMEOUT.rawValue { throw Failure.timeout }
        if status == GIT_EAUTH.rawValue { throw DSHRemoteGit.Failure.credentialRejected }
        if status == GIT_ECERTIFICATE.rawValue { throw DSHRemoteGit.Failure.certificateRejected }
        if status == GIT_ENONFASTFORWARD.rawValue { throw Failure.notFastForward }
        throw Failure.native(status)
    }
}
