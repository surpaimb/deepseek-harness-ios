#if DEBUG && targetEnvironment(simulator)
import DSHLibGit2
import DSHRuntime
import SwiftUI

@MainActor
struct RemoteGitSmokeView: View {
    @MainActor
    private final class ReviewRecord { var exact = false }

    @State private var status = "Testing approved HTTPS Git"
    private let run: UUID
    private let port: Int
    private let invalidCertificatePort: Int
    private let otherOriginPort: Int
    private let oldCommit: String
    private let newCommit: String

    init?(arguments: [String]) {
        guard let marker = arguments.firstIndex(of: "--dsh-remote-git-smoke"),
              arguments.count == marker + 7, let run = UUID(uuidString: arguments[marker + 1]),
              let port = Int(arguments[marker + 2]), (1024...65535).contains(port),
              let invalidPort = Int(arguments[marker + 3]), (1024...65535).contains(invalidPort),
              isLowercaseHex(arguments[marker + 4], count: 40),
              isLowercaseHex(arguments[marker + 5], count: 40),
              let otherPort = Int(arguments[marker + 6]), (1024...65535).contains(otherPort) else { return nil }
        self.run = run
        self.port = port
        invalidCertificatePort = invalidPort
        otherOriginPort = otherPort
        oldCommit = arguments[marker + 4]
        newCommit = arguments[marker + 5]
    }

    var body: some View {
        Text(status).padding().task { status = await runSmoke() }
    }

    private func runSmoke() async -> String {
        var checks: [String: Bool] = [:]
        var failure: String?
        do {
            try await exercise(checks: &checks)
        } catch {
            failure = error.localizedDescription
        }
        let passed = failure == nil && !checks.isEmpty && checks.values.allSatisfy { $0 }
        var result: [String: Any] = ["checks": checks, "passed": passed]
        if let failure { result["error"] = failure }
        let output = URL.documentsDirectory.appendingPathComponent("DSHRemoteGit-\(run.uuidString).json")
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: output, options: .atomic)
        }
        return passed ? "HTTPS Git passed" : "HTTPS Git failed"
    }

    private func exercise(checks: inout [String: Bool]) async throws {
        let workspace = try DSHWorkspace(id: "remote-git-fixture-\(run.uuidString)")
        defer { try? FileManager.default.removeItem(at: workspace.rootURL) }
        let downloader = DSHRemoteGit(workspace: workspace)
        let origin = "https://127.0.0.1:\(port)"
        let request = try DSHRemoteGit.Request(repository: origin + "/fixture.git", branch: "main")
        let checkout = try DSHRemoteGit.Request(repository: origin + "/fixture.git", branch: "main", checkout: true)
        let review = ReviewRecord()
        let declined = try await downloader.fetch(checkout) { approval in
            review.exact = approval.origin == origin && approval.url == request.url && approval.branch == "main" && approval.checkout
            return false
        }
        checks["reviewShowsExactOrigin"] = review.exact
        let before = try await workspace.list()
        checks["declinedDoesNotPublish"] = declined == nil && !before.contains { $0.name == "git-imports" }

        guard let initial = try await downloader.fetch(request, confirm: { $0 == request }) else {
            throw DSHRemoteGit.Failure.invalidRequest
        }
        checks["initialHttpsSnapshot"] = initial.commitID == oldCommit && initial.receivedBytes > 0
        let metadataEntries = try await workspace.list(initial.repositoryPath)
        checks["defaultRemainsMetadataOnly"] = !initial.checkout && metadataEntries.map(\.name) == [".git"]
        let firstHistory = try await repositoryHistory(workspace, initial)
        checks["shallowPackReadableThroughLocalGit"] = firstHistory == [oldCommit]

        guard let refreshed = try await downloader.fetch(checkout, confirm: { $0 == checkout }) else {
            throw DSHRemoteGit.Failure.invalidRequest
        }
        let root = refreshed.repositoryPath
        let files = try await [workspace.read(root + "/fixture.txt"), workspace.read(root + "/notes/说明.txt")]
        checks["checkoutFilesUseExactBlobBytes"] = refreshed.checkout && files == [Data("second remote tip\n".utf8),
                                                                                   Data("checked out from Git\n".utf8)]
        let directory = workspace.rootURL.appendingPathComponent(root, isDirectory: true)
        checks["checkoutHasStandardCleanWorktreeAndIndex"] = hasCleanIndex(at: directory)
        let oldHistory = try await repositoryHistory(workspace, initial)
        let updatedHistory = try await repositoryHistory(workspace, refreshed)
        checks["newFetchPreservesPreviousSnapshot"] = oldHistory == [oldCommit] && updatedHistory == [newCommit] &&
            refreshed.commitID == newCommit && initial.repositoryPath != refreshed.repositoryPath

        let redirect = try DSHRemoteGit.Request(repository: origin + "/redirect.git", branch: "main")
        checks["redirectRejected"] = await rejected(downloader, redirect)
        let wrongHost = try DSHRemoteGit.Request(repository: "https://127.0.0.1:\(invalidCertificatePort)/fixture.git", branch: "main")
        checks["certificateRejected"] = await rejected(downloader, wrongHost, certificate: true)
        let linked = try DSHRemoteGit.Request(repository: origin + "/fixture.git", branch: "checkout-link", checkout: true)
        checks["symbolicLinkCheckoutRejected"] = await checkoutRejected(downloader, linked, expected: .unsupportedCheckout)
        let tooLarge = try DSHRemoteGit.Request(repository: origin + "/fixture.git", branch: "checkout-oversize", checkout: true)
        checks["oversizeCheckoutRejected"] = await checkoutRejected(downloader, tooLarge, expected: .transferLimit)
        checks["failedRequestsDoNotPublish"] = try await workspace.list("git-imports").count == 2
        try await exercisePrivateGit(workspace: workspace, origin: origin, checks: &checks)
        try await exercisePush(workspace: workspace, origin: origin, checks: &checks)
    }

    private struct PushFixture: Decodable {
        let before: String
        let tip: String
        let next: String
    }

    private func exercisePush(workspace: DSHWorkspace, origin: String, checks: inout [String: Bool]) async throws {
        let source = URL.documentsDirectory.appendingPathComponent("DSHGitPush-" + run.uuidString, isDirectory: true)
        let commits = try JSONDecoder().decode(PushFixture.self, from: Data(contentsOf: source.appendingPathComponent("commits.json")))
        try FileManager.default.copyItem(at: source.appendingPathComponent("source", isDirectory: true),
                                         to: workspace.rootURL.appendingPathComponent("push-source", isDirectory: true))
        let localRef = "push-source/.git/refs/heads/main"
        let initialRef = try await workspace.read(localRef)
        let initialIndex = try await workspace.read("push-source/.git/index")
        let initialFile = try await workspace.read("push-source/push-fixture.txt")
        let unselected = try DSHRemoteGit.Request(repository: origin + "/push.git", branch: "main")
        let vault = try DSHRemoteGitCredentialVault(hostBundleID: Bundle.main.bundleIdentifier ?? "dev.dshruntime.git-fixture",
                                                     accountScope: "push-fixture-" + run.uuidString)
        defer { try? vault.remove(for: unselected) }
        let adapter = DSHRemoteGitPush(workspace: workspace, credentials: vault)
        let fakeSecret = "fixture-" + run.uuidString.lowercased()
        let firstSelection = try vault.save(username: "fixture-git", secret: fakeSecret, for: unselected)
        let selected = try pushRequest(origin, "push", credential: firstSelection, before: commits.before, new: commits.tip)
        let declined = try await adapter.push(selected) { _ in false }
        checks["pushRequiresReview"] = declined == nil
        let changed = await pushRejected(adapter, selected) { _ in
            try await workspace.write(Data((commits.next + "\n").utf8), to: localRef, replaceExisting: true)
            return true
        } matches: { $0 == .localBranchChanged }
        let changedRef = try await workspace.read(localRef)
        checks["pushRejectsLocalRefChangeDuringReview"] = changed && changedRef == Data((commits.next + "\n").utf8)
        try await workspace.write(initialRef, to: localRef, replaceExisting: true)

        do {
            _ = try await adapter.push(selected) { _ in
                try vault.save(username: "fixture-git", secret: "replacement-" + run.uuidString.lowercased(), for: unselected)
                return true
            }
            checks["pushRejectsCredentialChangeDuringReview"] = false
        } catch DSHRemoteGit.Failure.credentialChanged {
            checks["pushRejectsCredentialChangeDuringReview"] = true
        }
        let selection = try vault.save(username: "fixture-git", secret: fakeSecret, for: unselected)
        let backwards = try pushRequest(origin, "push", credential: selection, before: commits.next, new: commits.tip)
        checks["pushRejectsNonFastForwardBeforeNetwork"] = await pushRejected(adapter, backwards, matches: { $0 == .notFastForward })
        let first = try pushRequest(origin, "push", credential: selection, before: commits.before, new: commits.tip)
        let review = ReviewRecord()
        let saved = try await adapter.push(first) { preview in
            review.exact = preview.localBranch == "main" && preview.request == first
            return review.exact
        }
        checks["pushPublishesOnlyReviewedCommit"] = review.exact && saved?.branch == "main" && saved?.commit == commits.tip &&
            saved?.repository.absoluteString == origin + "/push.git" && (saved?.bytesSent ?? 0) > 0
        checks["pushRejectsOldRemoteTip"] = await pushRejected(adapter, first, matches: { $0 == .remoteBranchChanged })
        let absent = try pushRequest(origin, "push", branch: "missing", credential: selection, before: commits.before, new: commits.tip)
        checks["pushRejectsBranchCreation"] = await pushRejected(adapter, absent, matches: { $0 == .remoteBranchChanged })

        try await workspace.write(Data((commits.next + "\n").utf8), to: localRef, replaceExisting: true)
        let redirect = try pushRequest(origin, "push-redirect", credential: selection, before: commits.tip, new: commits.next)
        checks["pushRejectsAuthenticatedRedirect"] = await pushRejected(adapter, redirect) {
            if case .native = $0 { return true }
            return false
        }
        let race = try pushRequest(origin, "push-race", credential: selection, before: commits.tip, new: commits.next)
        checks["pushServerProtectsRefAfterAdvertisement"] = await pushRejected(adapter, race, matches: { $0 == .remoteRejected })
        let uncertain = try pushRequest(origin, "push-uncertain", credential: selection, before: commits.before, new: commits.next)
        checks["pushLostAcknowledgementIsUncertain"] = await pushRejected(adapter, uncertain, matches: { $0 == .outcomeUnknown })
        let ref = try await workspace.read(localRef)
        let index = try await workspace.read("push-source/.git/index")
        let file = try await workspace.read("push-source/push-fixture.txt")
        checks["pushPreservesLocalIndexAndWorktree"] = index == initialIndex && file == initialFile &&
            ref == Data((commits.next + "\n").utf8)
    }

    private func pushRequest(_ origin: String, _ route: String, branch: String = "main",
                             credential: DSHRemoteGitCredentialVault.Selection, before: String, new: String) throws -> DSHRemoteGitPush.Request {
        let target = try DSHRemoteGit.Request(repository: origin + "/" + route + ".git", branch: branch, credential: credential)
        return try DSHRemoteGitPush.Request(repositoryPath: "push-source", destination: target, expectedRemoteCommit: before, localCommit: new)
    }

    private func pushRejected(_ push: DSHRemoteGitPush, _ request: DSHRemoteGitPush.Request,
                              confirm: @escaping DSHRemoteGitPush.Confirmation = { _ in true },
                              matches: (DSHRemoteGitPush.Failure) -> Bool) async -> Bool {
        do {
            _ = try await push.push(request, confirm: confirm)
            return false
        } catch let failure as DSHRemoteGitPush.Failure {
            return matches(failure)
        } catch {
            return false
        }
    }

    private func exercisePrivateGit(workspace: DSHWorkspace, origin: String, checks: inout [String: Bool]) async throws {
        let hostID = Bundle.main.bundleIdentifier ?? "dev.dshruntime.git-fixture"
        let scope = "remote-git-auth-fixture-" + run.uuidString
        let vault = try DSHRemoteGitCredentialVault(hostBundleID: hostID, accountScope: scope)
        let downloader = DSHRemoteGit(workspace: workspace, credentials: vault)
        let repository = origin + "/private.git"
        let request = try DSHRemoteGit.Request(repository: repository, branch: "main", checkout: true)
        let fakeUser = "fixture-git"
        let fakeSecret = "fixture-" + run.uuidString.lowercased()
        defer { try? vault.remove(for: request) }

        let canonical = try DSHRemoteGit.Request(repository: "HTTPS://GIT.EXAMPLE.INVALID:443/project.git", branch: "main")
        checks["defaultHTTPSPortCanonicalized"] = canonical.origin == "https://git.example.invalid" &&
            canonical.url.absoluteString == "https://git.example.invalid/project.git"
        checks["privateEndpointChallengesAnonymous"] = await checkoutRejected(downloader, request, expected: .credentialsRequired)
        let selection = try vault.save(username: fakeUser, secret: fakeSecret, for: request)
        let reopened = try DSHRemoteGitCredentialVault(hostBundleID: hostID, accountScope: scope)
        let readBack = try reopened.selection(for: request)
        checks["scopedCredentialStoredInKeychain"] = readBack == selection
        let selected = try DSHRemoteGit.Request(repository: repository, branch: "main", checkout: true, credential: selection)
        let declined = try await downloader.fetch(selected) { _ in false }
        checks["privateReadRequiresApproval"] = declined == nil

        do {
            _ = try DSHRemoteGit.Request(repository: "https://127.0.0.1:\(otherOriginPort)/private.git", branch: "main",
                                         credential: selection)
            checks["keychainSelectionCannotChangeOrigin"] = false
        } catch DSHRemoteGit.Failure.credentialScopeMismatch {
            checks["keychainSelectionCannotChangeOrigin"] = true
        }
        let otherVault = try DSHRemoteGitCredentialVault(hostBundleID: hostID, accountScope: scope + "-different-account")
        let otherDownloader = DSHRemoteGit(workspace: workspace, credentials: otherVault)
        let otherRecord = try otherVault.selection(for: request)
        let otherRejected = await checkoutRejected(otherDownloader, selected, expected: .credentialScopeMismatch)
        checks["keychainSelectionCannotChangeAccount"] = otherRecord == nil && otherRejected

        let review = ReviewRecord()
        let saved = try await downloader.fetch(selected) { approved in
            review.exact = approved.credential == selection && approved.origin == origin && approved.url == request.url &&
                approved.branch == "main" && approved.checkout
            return review.exact
        }
        guard let saved else { throw DSHRemoteGit.Failure.invalidRequest }
        let config = String(decoding: try await workspace.read(saved.repositoryPath + "/.git/config"), as: UTF8.self)
        let content = try await workspace.read(saved.repositoryPath + "/fixture.txt")
        checks["privateCheckoutUsesReviewedCredential"] = review.exact && saved.commitID == newCommit &&
            content == Data("second remote tip\n".utf8)
        checks["snapshotMetadataExcludesCredential"] = !config.contains(fakeSecret) && !config.contains(fakeUser)

        let changed = await checkoutRejected(downloader, selected, expected: .credentialChanged) { _ in
            try vault.save(username: fakeUser, secret: "rejected-" + run.uuidString.lowercased(), for: request)
            return true
        }
        checks["credentialSubstitutionDuringReviewRejected"] = changed
        guard let invalid = try vault.selection(for: request) else { throw DSHRemoteGit.Failure.invalidCredential }
        let invalidRequest = try DSHRemoteGit.Request(repository: repository, branch: "main", credential: invalid)
        checks["wrongCredentialFailsClosed"] = await checkoutRejected(downloader, invalidRequest, expected: .credentialRejected)

        let replacement = try vault.save(username: fakeUser, secret: fakeSecret, for: request)
        let redirect = try DSHRemoteGit.Request(repository: origin + "/private-redirect.git", branch: "main", credential: replacement)
        checks["authenticatedRedirectRejected"] = await rejected(downloader, redirect)
        try vault.remove(for: request)
        let removed = try vault.selection(for: request)
        let removedRequest = try DSHRemoteGit.Request(repository: repository, branch: "main", credential: replacement)
        let revoked = await checkoutRejected(downloader, removedRequest, expected: .credentialChanged)
        checks["removedCredentialIsUnusable"] = removed == nil && revoked
        checks["onlyApprovedPrivateCheckoutPublishes"] = try await workspace.list("git-imports").count == 3
    }

    private func hasCleanIndex(at path: URL) -> Bool {
        guard git_libgit2_init() >= 0 else { return false }
        defer { git_libgit2_shutdown() }
        var repository: OpaquePointer?
        guard git_repository_open(&repository, path.path) == 0 else { return false }
        defer { git_repository_free(repository) }
        var index: OpaquePointer?
        guard git_repository_index(&index, repository) == 0 else { return false }
        defer { git_index_free(index) }
        var status: OpaquePointer?
        guard git_status_list_new(&status, repository, nil) == 0 else { return false }
        defer { git_status_list_free(status) }
        return git_repository_is_bare(repository) == 0 && git_status_list_entrycount(status) == 0 &&
            git_index_entrycount(index) == 3 && git_index_get_bypath(index, "notes/说明.txt", 0) != nil
    }

    private func checkoutRejected(_ downloader: DSHRemoteGit, _ request: DSHRemoteGit.Request,
                                  expected: DSHRemoteGit.Failure,
                                  confirm: @escaping DSHRemoteGit.Confirmation = { _ in true }) async -> Bool {
        do {
            _ = try await downloader.fetch(request, confirm: confirm)
            return false
        } catch let error as DSHRemoteGit.Failure {
            return error == expected
        } catch {
            return false
        }
    }

    private func repositoryHistory(_ workspace: DSHWorkspace, _ receipt: DSHRemoteGit.Receipt) async throws -> [String] {
        let local = DSHNativeGit(workspace: workspace, repositoryPath: receipt.repositoryPath)
        guard let result = try await local.log(confirm: { $0.repositoryPath == receipt.repositoryPath }),
              let report = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any],
              (report["packfiles"] as? Int ?? 0) > 0,
              let commits = report["commits"] as? [[String: Any]] else {
            throw DSHRemoteGit.Failure.snapshotPublication
        }
        return commits.compactMap { $0["id"] as? String }
    }

    private func rejected(_ downloader: DSHRemoteGit, _ request: DSHRemoteGit.Request, certificate: Bool = false) async -> Bool {
        do {
            _ = try await downloader.fetch(request) { $0 == request }
            return false
        } catch DSHRemoteGit.Failure.certificateRejected {
            return certificate
        } catch DSHRemoteGit.Failure.git {
            return !certificate
        } catch {
            return false
        }
    }
}
#endif
