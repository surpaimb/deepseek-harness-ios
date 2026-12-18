import CryptoKit
import DSHRuntime
import Foundation

/// Stores one HTTPS Git credential per host account and canonical origin.
public struct DSHRemoteGitCredentialVault: Sendable {
    public struct Selection: Equatable, Sendable {
        public let origin: String
        fileprivate let revision: UUID
        fileprivate let account: String
    }

    struct Material: Sendable {
        let username: String
        let secret: String
    }

    private struct Record: Codable {
        let revision: UUID
        let username: String
        let secret: String
    }

    private let vault: DSHCredentials
    private let accountScope: String

    /// The account scope is an opaque, stable identifier selected by the host.
    public init(hostBundleID: String, accountScope: String) throws {
        guard !hostBundleID.isEmpty, hostBundleID.utf8.count <= 255, !accountScope.isEmpty,
              accountScope.utf8.count <= 1024, !accountScope.utf8.contains(0) else {
            throw DSHRemoteGit.Failure.invalidCredential
        }
        vault = DSHCredentials(hostBundleID: hostBundleID + ".native-git")
        self.accountScope = accountScope
    }

    @discardableResult
    public func save(username: String, secret: String, for request: DSHRemoteGit.Request) throws -> Selection {
        guard !username.isEmpty, username.utf8.count <= 255, !username.contains(":"),
              !username.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !secret.isEmpty, secret.utf8.count <= 4096,
              !secret.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw DSHRemoteGit.Failure.invalidCredential
        }
        let record = Record(revision: UUID(), username: username, secret: secret)
        let account = key(for: request.origin)
        let data = try JSONEncoder().encode(record)
        try vault.set(String(decoding: data, as: UTF8.self), account: account)
        return Selection(origin: request.origin, revision: record.revision, account: account)
    }

    public func selection(for request: DSHRemoteGit.Request) throws -> Selection? {
        let account = key(for: request.origin)
        guard let record = try read(account) else { return nil }
        return Selection(origin: request.origin, revision: record.revision, account: account)
    }

    public func remove(for request: DSHRemoteGit.Request) throws {
        try vault.remove(account: key(for: request.origin))
    }

    func validate(_ selection: Selection, origin: String) throws {
        guard selection.origin == origin, selection.account == key(for: origin) else {
            throw DSHRemoteGit.Failure.credentialScopeMismatch
        }
    }

    func resolve(_ selection: Selection, origin: String) throws -> Material {
        try validate(selection, origin: origin)
        guard let record = try read(selection.account), record.revision == selection.revision else {
            throw DSHRemoteGit.Failure.credentialChanged
        }
        return Material(username: record.username, secret: record.secret)
    }

    private func read(_ account: String) throws -> Record? {
        guard let stored = try vault.get(account: account) else { return nil }
        guard let record = try? JSONDecoder().decode(Record.self, from: Data(stored.utf8)) else {
            throw DSHRemoteGit.Failure.invalidCredential
        }
        return record
    }

    private func key(for origin: String) -> String {
        let scope = [vault.service, accountScope, origin].joined(separator: "\0")
        return SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
