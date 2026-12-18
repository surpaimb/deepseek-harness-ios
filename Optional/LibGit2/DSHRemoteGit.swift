import Darwin
import DSHLibGit2
import DSHRuntime
import Foundation

public struct DSHRemoteGit: Sendable {
    public struct Request: Equatable, Sendable {
        public let url: URL
        public let origin: String
        public let branch: String
        public let checkout: Bool
        public let credential: DSHRemoteGitCredentialVault.Selection?
        let host: String
        let port: Int32

        /// When checkout is enabled, regular files from the selected commit are included in the new snapshot.
        public init(repository: String, branch: String, checkout: Bool = false,
                    credential: DSHRemoteGitCredentialVault.Selection? = nil) throws {
            guard repository.utf8.count <= 2048, let input = URLComponents(string: repository),
                  input.scheme?.lowercased() == "https", input.user == nil, input.password == nil,
                  input.query == nil, input.fragment == nil, let host = input.host?.lowercased(),
                  Self.validHost(host), (1...65535).contains(input.port ?? 443),
                  Self.validPath(input.percentEncodedPath), Self.validBranch(branch) else {
                throw Failure.invalidRequest
            }
            var canonical = input
            canonical.scheme = "https"
            canonical.host = host
            let effectivePort = input.port ?? 443
            canonical.port = effectivePort == 443 ? nil : effectivePort
            guard let url = canonical.url else { throw Failure.invalidRequest }
            let origin = "https://" + host + (canonical.port.map { ":\($0)" } ?? "")
            guard credential == nil || credential?.origin == origin else { throw Failure.credentialScopeMismatch }
            self.url = url
            self.host = host
            port = Int32(effectivePort)
            self.origin = origin
            self.branch = branch
            self.checkout = checkout
            self.credential = credential
        }

        private static func alphanumeric(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        }

        private static func validHost(_ host: String) -> Bool {
            guard host.utf8.count <= 253 else { return false }
            return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
                let bytes = label.utf8
                guard bytes.count <= 63, let first = bytes.first, let last = bytes.last else { return false }
                return alphanumeric(first) && alphanumeric(last) && bytes.allSatisfy { alphanumeric($0) || $0 == 45 }
            }
        }

        private static func validPath(_ path: String) -> Bool {
            guard path.hasPrefix("/"), path.count > 1 else { return false }
            let components = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            return components.allSatisfy { component in
                !component.isEmpty && component != "." && component != ".." &&
                component.utf8.allSatisfy { alphanumeric($0) || [45, 46, 95, 126].contains($0) }
            }
        }

        private static func validBranch(_ branch: String) -> Bool {
            guard (1...120).contains(branch.utf8.count), !branch.contains("..") else { return false }
            return branch.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { component in
                !component.isEmpty && !component.hasPrefix(".") && !component.hasSuffix(".") &&
                !component.lowercased().hasSuffix(".lock") &&
                component.utf8.allSatisfy { alphanumeric($0) || [45, 46, 95].contains($0) }
            }
        }
    }

    public struct Receipt: Equatable, Sendable {
        public let repositoryPath: String
        public let commitID: String
        public let receivedBytes: UInt64
        public let checkout: Bool
    }

    public enum Failure: Error, Equatable, LocalizedError, Sendable {
        case invalidRequest
        case credentialsRequired
        case invalidCredential
        case credentialScopeMismatch
        case credentialChanged
        case credentialRejected
        case certificateRejected
        case transferLimit
        case unsupportedCheckout
        case timeout
        case snapshotPublication
        case git(Int32)

        public var errorDescription: String? {
            switch self {
            case .invalidRequest: return "Enter an HTTPS repository URL and a branch name."
            case .credentialsRequired: return "This repository requires credentials."
            case .invalidCredential: return "Enter a valid Git username and access token."
            case .credentialScopeMismatch: return "Select Git credentials for this account and HTTPS origin."
            case .credentialChanged: return "The Git credential changed during review. Review the request again."
            case .credentialRejected: return "The Git server rejected the selected credential."
            case .certificateRejected: return "The repository certificate could not be verified."
            case .transferLimit: return "The Git transfer or checkout exceeds this import's limits."
            case .unsupportedCheckout: return "This checkout contains a symbolic link, submodule or unsupported file type."
            case .timeout: return "The Git transfer timed out."
            case .snapshotPublication: return "The Git snapshot could not be saved in this workspace."
            case .git(let status): return "The repository or branch could not be fetched (libgit2 \(status))."
            }
        }
    }

    public typealias Confirmation = @MainActor @Sendable (Request) async throws -> Bool
    private static let worker = RemoteGitWorker()
    private let workspace: DSHWorkspace
    private let credentials: DSHRemoteGitCredentialVault?

    public init(workspace: DSHWorkspace, credentials: DSHRemoteGitCredentialVault? = nil) {
        self.workspace = workspace
        self.credentials = credentials
    }

    /// Download one shallow branch into a new workspace repository after host confirmation.
    public func fetch(_ request: Request, confirm: @escaping Confirmation) async throws -> Receipt? {
        try Task.checkCancellation()
        if let selection = request.credential {
            guard let credentials else { throw Failure.credentialScopeMismatch }
            try credentials.validate(selection, origin: request.origin)
        }
        guard try await confirm(request) else { return nil }
        try Task.checkCancellation()
        return try await Self.worker.fetch(request, workspace: workspace.rootURL, credentials: credentials)
    }
}

private actor RemoteGitWorker {
    func fetch(_ request: DSHRemoteGit.Request, workspace: URL,
               credentials: DSHRemoteGitCredentialVault?) async throws -> DSHRemoteGit.Receipt {
        try Task.checkCancellation()
        let material: DSHRemoteGitCredentialVault.Material?
        if let selection = request.credential, let credentials {
            material = try credentials.resolve(selection, origin: request.origin)
        } else {
            material = nil
        }
        let manager = FileManager.default
        let scratch = manager.temporaryDirectory.appendingPathComponent("DSHRemoteGit-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: scratch) }
        let snapshot = scratch.appendingPathComponent("snapshot", isDirectory: true)
        try manager.createDirectory(at: snapshot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])

        guard let control = DSHGitTransferControl() else { throw DSHRemoteGit.Failure.snapshotPublication }
        let result = await withTaskCancellationHandler {
            var result = dsh_git_fetch_result()
            let repositoryPath = snapshot.appendingPathComponent(".git").path
            let status = dsh_git_fetch_approved_https(&result, control.value, request.url.absoluteString,
                                                       request.host, request.port, request.url.path,
                                                       material?.username, material?.secret, request.branch,
                                                       request.checkout ? 1 : 0, repositoryPath)
            let commit = withUnsafeBytes(of: result.commit) { raw in
                String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            return (status: status, reason: result.reason, commit: commit, bytes: result.received_bytes)
        } onCancel: {
            dsh_git_transfer_cancel(control.value)
        }
        try Task.checkCancellation()
        if result.reason == DSH_GIT_STOP_LIMIT { throw DSHRemoteGit.Failure.transferLimit }
        if result.reason == DSH_GIT_STOP_UNSUPPORTED_TREE { throw DSHRemoteGit.Failure.unsupportedCheckout }
        if result.reason == DSH_GIT_STOP_TIMEOUT || result.status == GIT_TIMEOUT.rawValue { throw DSHRemoteGit.Failure.timeout }
        if result.status == GIT_EAUTH.rawValue {
            throw request.credential == nil ? DSHRemoteGit.Failure.credentialsRequired : .credentialRejected
        }
        if result.status == GIT_ECERTIFICATE.rawValue { throw DSHRemoteGit.Failure.certificateRejected }
        guard result.status == 0, isLowercaseHex(result.commit, count: 40) else {
            throw DSHRemoteGit.Failure.git(result.status)
        }
        try validateSnapshot(snapshot)
        try Task.checkCancellation()
        let id = UUID().uuidString.lowercased()
        try publish(snapshot: snapshot, in: workspace, id: id)
        return .init(repositoryPath: "git-imports/" + id, commitID: result.commit, receivedBytes: result.bytes,
                     checkout: request.checkout)
    }

    private func validateSnapshot(_ snapshot: URL) throws {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        var enumerationError: Error?
        guard let files = FileManager.default.enumerator(at: snapshot, includingPropertiesForKeys: Array(keys),
                                                        errorHandler: { _, error in
                                                            enumerationError = error
                                                            return false
                                                        }) else { throw DSHRemoteGit.Failure.snapshotPublication }
        var bytes = 0
        var items = 0
        for case let file as URL in files {
            try Task.checkCancellation()
            let values = try file.resourceValues(forKeys: keys)
            guard values.isSymbolicLink == false, values.isDirectory == true || values.isRegularFile == true else {
                throw DSHRemoteGit.Failure.snapshotPublication
            }
            if values.isRegularFile == true {
                guard let size = values.fileSize, size >= 0, size <= 32 * 1024 * 1024 - bytes else {
                    throw DSHRemoteGit.Failure.transferLimit
                }
                bytes += size
            }
            items += 1
            guard items <= 1000 else { throw DSHRemoteGit.Failure.transferLimit }
        }
        if let enumerationError { throw enumerationError }
    }

    private func publish(snapshot: URL, in workspace: URL, id: String) throws {
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        let workspaceFD = Darwin.open(workspace.path, flags)
        guard workspaceFD >= 0 else { throw DSHRemoteGit.Failure.snapshotPublication }
        defer { Darwin.close(workspaceFD) }
        let folder = "git-imports"
        guard mkdirat(workspaceFD, folder, 0o700) == 0 || errno == EEXIST else {
            throw DSHRemoteGit.Failure.snapshotPublication
        }
        let destination = Darwin.openat(workspaceFD, folder, flags)
        guard destination >= 0 else { throw DSHRemoteGit.Failure.snapshotPublication }
        defer { Darwin.close(destination) }
        let source = Darwin.open(snapshot.deletingLastPathComponent().path, flags)
        guard source >= 0 else { throw DSHRemoteGit.Failure.snapshotPublication }
        defer { Darwin.close(source) }
        try Task.checkCancellation()
        guard renameatx_np(source, snapshot.lastPathComponent, destination, id, UInt32(RENAME_EXCL)) == 0 else {
            throw DSHRemoteGit.Failure.snapshotPublication
        }
    }
}

final class DSHGitTransferControl: @unchecked Sendable {
    let value: OpaquePointer

    init?() {
        guard let value = dsh_git_transfer_create() else { return nil }
        self.value = value
    }

    deinit { dsh_git_transfer_free(value) }
}
