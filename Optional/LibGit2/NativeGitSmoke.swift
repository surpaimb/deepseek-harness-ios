#if DEBUG && targetEnvironment(simulator)
import DSHLibGit2
import DSHRuntime
import Foundation
import SwiftUI

@MainActor
struct NativeGitSmokeView: View {
    private let run: UUID
    private let modelPort: Int
    @State private var status = "Testing native Git"

    init?(arguments: [String]) {
        guard let index = arguments.firstIndex(of: "--dsh-native-git-smoke"),
              arguments.count == index + 3, let run = UUID(uuidString: arguments[index + 1]),
              let port = Int(arguments[index + 2]), (1024...65535).contains(port) else { return nil }
        self.run = run
        modelPort = port
    }

    var body: some View {
        Text(status).padding().task { status = await exercise() }
    }

    private struct Report: Encodable {
        let passed: Bool
        let checks: [String: Bool]
        let error: String?
    }

    private func exercise() async -> String {
        let folder = URL.documentsDirectory.appendingPathComponent("DSHNativeGitSmoke", isDirectory: true)
            .appendingPathComponent(run.uuidString, isDirectory: true)
        var checks: [String: Bool] = [:]
        var failure: String?
        do {
            let workspace = try DSHWorkspace(id: "native-git-ios-\(run.uuidString)")
            defer { try? FileManager.default.removeItem(at: workspace.rootURL) }
            try FileManager.default.copyItem(at: folder.appendingPathComponent("fixture/.git"),
                                             to: workspace.rootURL.appendingPathComponent(".git"))
            let before = try await workspace.read(".git/HEAD")
            let objectsBefore = try await workspace.list(".git/objects")
            let runtime = DSHEmbeddedRuntime(
                engineScript: Bundle.main.bundleURL.appendingPathComponent("Engine/main.mjs"),
                dataDirectory: folder.appendingPathComponent("Runtime", isDirectory: true),
                nodeEntry: { argc, argv in node_start(argc, argv) }
            )
            let approvals = NativeGitSmokeApprovals()
            let tool = DSHNativeGit(workspace: workspace).hostTool { preview in
                approvals.native.append(preview.operation)
                if preview.operation == .diff { approvals.diffPreviews.append(preview) }
                return approvals.allowNative
            }
            let fileMerge = DSHNativeGitFileMerge(workspace: workspace)
            let fileTool = fileMerge.hostTool { preview in
                approvals.filePreviews.append(preview)
                return approvals.allowFile
            }
            let dispatcher = DSHHostToolDispatcher(tools: [tool, fileTool])
            let model = DSHModelConfiguration(
                provider: "anthropic-compatible", model: "native-git-fixture",
                baseURL: URL(string: "http://127.0.0.1:\(modelPort)"), apiKey: "native-git-fixture-only"
            )
            let client = try await runtime.activateScope(.init(id: "native-git", workspace: workspace.rootURL, model: model,
                                                               tools: [tool, fileTool]))
            let info = try await client.call("runtime/info")
            checks["embeddedNode"] = info["mobileVersion"]?.string != nil

            let events = try await client.events()
            let reader = Task {
                do {
                    for try await item in events where !dispatcher.handle(item, client: client) {
                        guard item.method == "approval/request", let id = item.id,
                              let toolName = item.params?["toolName"]?.string else { continue }
                        if toolName == DSHNativeGit.toolName { approvals.ordinary += 1 }
                        else if toolName == DSHNativeGitFileMerge.toolName { approvals.fileApprovals += 1 }
                        else { continue }
                        try await client.approve(requestID: id, decision: approvals.allowOrdinary ? .allowOnce : .reject)
                    }
                } catch {
                    if !Task.isCancelled { approvals.streamError = true }
                }
            }
            defer { reader.cancel() }
            try await turn("native-git-dsh-denied", client)
            checks["ordinaryApproval"] = approvals.ordinary == 1 && approvals.native.isEmpty
            approvals.allowOrdinary = true
            try await turn("native-git-native-denied", client)
            checks["nativeApproval"] = approvals.native == [.log]
            approvals.allowNative = true
            for command in ["native-git-packed-log", "native-git-clean-merge", "native-git-conflict-merge"] {
                try await turn(command, client)
            }
            checks["threeWayOperations"] = approvals.native == [.log, .log, .mergePreview, .mergePreview]
            checks["allApprovalsCompleted"] = approvals.ordinary == 5 && !approvals.streamError
            try await checkDiff(client, approvals: approvals, checks: &checks)
            try await checkFileMerge(fileMerge, workspace: workspace, client: client, approvals: approvals, checks: &checks)
            try await checkRepositoryMerge(folder: folder, checks: &checks)
            let after = try await workspace.read(".git/HEAD")
            let objectsAfter = try await workspace.list(".git/objects")
            checks["originalRepositoryUntouched"] = before == after && objectsBefore == objectsAfter
            reader.cancel()
            try await runtime.closeScope()
            try await checkBranchPublication(folder: folder, runtime: runtime, model: model, checks: &checks)
        } catch {
            failure = error.localizedDescription
        }
        let passed = failure == nil && !checks.isEmpty && checks.values.allSatisfy { $0 }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(Report(passed: passed, checks: checks, error: failure))
                .write(to: folder.appendingPathComponent("report.json"), options: .atomic)
        } catch {
            return "Could not write native Git result"
        }
        return passed ? "Native Git passed" : "Native Git failed"
    }

    private func turn(_ prompt: String, _ client: DSHClient) async throws {
        let id = try await client.createSession()
        try await client.prompt(prompt, sessionID: id)
        try await client.call("session/wait", params: ["sessionId": .string(id)])
    }

    private func checkDiff(_ client: DSHClient, approvals: NativeGitSmokeApprovals, checks: inout [String: Bool]) async throws {
        let ordinaryBefore = approvals.ordinary
        approvals.allowOrdinary = false
        try await turn("native-git-diff-dsh-denied", client)
        checks["diffOrdinaryDenial"] = approvals.ordinary == ordinaryBefore + 1 && approvals.diffPreviews.isEmpty
        approvals.allowOrdinary = true
        approvals.allowNative = false
        try await turn("native-git-diff-native-denied", client)
        checks["diffNativeReviewScope"] = approvals.diffPreviews.count == 1 &&
            approvals.diffPreviews.first?.filePath == "docs/selected.txt"
        approvals.allowNative = true
        let valid = ["selected", "mode", "binary", "added", "deleted", "unchanged", "blob-limit", "output-limit", "symlink"]
        for mode in valid { try await turn("native-git-diff-" + mode, client) }
        let previews = approvals.diffPreviews
        try await turn("native-git-diff-traversal", client)
        checks["diffTraversalRejectedBeforeNativeReview"] = approvals.diffPreviews.count == previews.count
        checks["diffApprovesExactCommits"] = previews.count == valid.count + 1 &&
            previews.allSatisfy { $0.ours?.count == 40 && $0.theirs?.count == 40 && $0.repositoryPath.isEmpty } &&
            approvals.ordinary == ordinaryBefore + valid.count + 3 && !approvals.streamError
    }

    private func checkFileMerge(_ merge: DSHNativeGitFileMerge, workspace: DSHWorkspace, client: DSHClient,
                                approvals: NativeGitSmokeApprovals, checks: inout [String: Bool]) async throws {
        let base = Data("intro\nbase-one\ncontext-a\ncontext-b\nbase-two\nend\n".utf8)
        let current = Data("intro\ncurrent-one\ncontext-a\ncontext-b\nbase-two\nend\n".utf8)
        let incoming = Data("intro\nbase-one\ncontext-a\ncontext-b\nincoming-two\nend\n".utf8)
        let expected = Data("intro\ncurrent-one\ncontext-a\ncontext-b\nincoming-two\nend\n".utf8)
        let conflicting = Data("intro\nconflicting-one\ncontext-a\ncontext-b\nbase-two\nend\n".utf8)
        try await workspace.createDirectory("file-merge")
        try await workspace.write(base, to: "file-merge/base.txt")
        try await workspace.write(current, to: "file-merge/current.txt")
        try await workspace.write(incoming, to: "file-merge/incoming.txt")
        try await workspace.write(conflicting, to: "file-merge/conflict.txt")

        approvals.allowOrdinary = false
        try await turn("native-git-file-dsh-denied", client)
        checks["fileMergeOrdinaryApproval"] = approvals.fileApprovals == 1 && approvals.filePreviews.isEmpty
        approvals.allowOrdinary = true
        try await turn("native-git-file-native-denied", client)
        checks["fileMergeNativeApproval"] = approvals.filePreviews.count == 1 && !approvals.allowFile
        approvals.allowFile = true
        try await turn("native-git-file-save", client)
        let saved = try await workspace.read("file-merge/saved.txt")
        let preview = approvals.filePreviews.last
        checks["fileMergePublishesExactNativeOutput"] = saved == expected && approvals.fileApprovals == 3 &&
            approvals.filePreviews.count == 2 && preview?.inputs.map(\.path) == ["file-merge/base.txt", "file-merge/current.txt",
                                                                                 "file-merge/incoming.txt"] &&
            preview?.inputs.allSatisfy { isLowercaseHex($0.sha256, count: 64) } == true &&
            preview?.resultPreview == String(decoding: expected, as: UTF8.self) && preview?.resultBytes == expected.count

        let declined = try fileRequest("declined-direct.txt")
        let declinedResult = try await merge.merge(declined) { _ in false }
        checks["fileMergeDeclinePublishesNothing"] = declinedResult == nil
        let conflict = try fileRequest("conflicted-output.txt", incoming: "conflict.txt")
        checks["fileMergeConflictPublishesNothing"] = await fileMergeFails(merge, conflict, expected: .conflict) { _ in false }

        let previous = Data("already here\n".utf8)
        let existing = try fileRequest("existing.txt")
        try await workspace.write(previous, to: existing.destinationPath)
        let existingRejected = await fileMergeFails(merge, existing, expected: .destinationExists) { _ in true }
        let existingContent = try await workspace.read(existing.destinationPath)
        checks["fileMergePreservesExistingOutput"] = existingRejected && existingContent == previous

        let occupiedDuringReview = try fileRequest("written-during-review.txt")
        let occupiedRejected = await fileMergeFails(merge, occupiedDuringReview, expected: .destinationExists) { approved in
            try await workspace.write(previous, to: approved.request.destinationPath)
            return true
        }
        let occupiedContent = try await workspace.read(occupiedDuringReview.destinationPath)
        checks["fileMergePreservesConcurrentOutput"] = occupiedRejected && occupiedContent == previous

        let changing = try fileRequest("inputs-changed-output.txt")
        let changedRejected = await fileMergeFails(merge, changing, expected: .inputsChanged) { approved in
            try await workspace.write(previous, to: approved.request.incomingPath, replaceExisting: true)
            return true
        }
        let finalFiles = try await workspace.list("file-merge").map(\.name)
        checks["fileMergeRejectsConcurrentSourceChange"] = changedRejected
        checks["fileMergeProducesOnlyApprovedFile"] = finalFiles == ["base.txt", "conflict.txt", "current.txt", "existing.txt",
                                                                    "incoming.txt", "saved.txt", "written-during-review.txt"]
        let unchangedBase = try await workspace.read("file-merge/base.txt")
        let unchangedCurrent = try await workspace.read("file-merge/current.txt")
        let changedIncoming = try await workspace.read("file-merge/incoming.txt")
        checks["fileMergePreservesSourceFiles"] = unchangedBase == base && unchangedCurrent == current && changedIncoming == previous

        try await workspace.write(Data(repeating: 0x61, count: 512 * 1024 + 1), to: "file-merge/large.txt")
        let tooLarge = try fileRequest("too-large-output.txt", incoming: "large.txt")
        checks["fileMergeRejectsOversizeInput"] = await fileMergeFails(merge, tooLarge, expected: .inputTooLarge) { _ in true }
        try await workspace.write(Data([0x61, 0]), to: "file-merge/nontext.txt")
        let nontext = try fileRequest("nontext-output.txt", incoming: "nontext.txt")
        checks["fileMergeRejectsBinaryInput"] = await fileMergeFails(merge, nontext, expected: .unsupportedInput) { _ in true }

        let hidden = try DSHNativeGitFileMerge.Request(basePath: "file-merge/base.txt", currentPath: "file-merge/current.txt",
                                                       incomingPath: "file-merge/base.txt", destinationPath: "file-merge/.preview.txt")
        let hiddenResult = try await merge.merge(hidden) { $0.request == hidden }
        let hiddenOutput = try await workspace.read(hidden.destinationPath)
        checks["fileMergeSupportsOrdinaryHiddenFileNames"] = hiddenResult?.path == hidden.destinationPath && hiddenOutput == current
    }

    private func fileRequest(_ output: String, incoming: String = "incoming.txt") throws -> DSHNativeGitFileMerge.Request {
        try .init(basePath: "file-merge/base.txt", currentPath: "file-merge/current.txt", incomingPath: "file-merge/" + incoming,
                  destinationPath: "file-merge/" + output)
    }

    private func fileMergeFails(_ merge: DSHNativeGitFileMerge, _ request: DSHNativeGitFileMerge.Request,
                                expected: DSHNativeGitFileMerge.Failure,
                                confirm: @escaping DSHNativeGitFileMerge.Confirmation) async -> Bool {
        do {
            _ = try await merge.merge(request, confirm: confirm)
            return false
        } catch let error as DSHNativeGitFileMerge.Failure {
            return error == expected
        } catch {
            return false
        }
    }

    private struct CommitFixture: Decodable {
        let base: String
        let ours: String
        let clean: String
        let conflict: String
        let expectedTree: String

        func request(_ theirs: String) throws -> DSHNativeGitRepositoryMerge.Request {
            try .init(ours: ours, theirs: theirs, authorName: "Git Merge Fixture", authorEmail: "merge@example.invalid",
                      message: "Merge approved fixture branches")
        }
    }

    private func checkRepositoryMerge(folder: URL, checks: inout [String: Bool]) async throws {
        let commits = try JSONDecoder().decode(CommitFixture.self, from: Data(contentsOf: folder.appendingPathComponent("commit-fixture.json")))
        let work = try DSHWorkspace(id: "repository-merge-fixture-\(run.uuidString)")
        let project = work.rootURL.appendingPathComponent("project", isDirectory: true)
        let parent = work.rootURL.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: work.rootURL) }
        try FileManager.default.copyItem(at: folder.appendingPathComponent("fixture"), to: project)
        let merger = DSHNativeGitRepositoryMerge(workspace: work, repositoryPath: "project")
        let request = try commits.request(commits.clean)
        let report = NativeGitSmokeApprovals()
        let head = try await work.read("project/.git/HEAD")
        let index = try await work.read("project/.git/index")
        let branchPath = "project/.git/refs/heads/main"
        let original = try await work.read("project/ours.txt")
        let sentinel = Data("unsaved local edit\n".utf8)

        let denied = try await merger.merge(request) { preview in
            report.repositoryPreview = preview
            return false
        }
        let preview = report.repositoryPreview
        checks["repositoryMergePreviewsExactTreeAndParents"] = preview?.request == request && preview?.sourceBranch == "main" &&
            preview?.sourceRepository == "project" && preview?.mergeBase == commits.base &&
            preview?.resultTree == commits.expectedTree && preview?.changedPaths == ["theirs.txt"]
        checks["repositoryMergeDenialPublishesNothing"] = denied == nil &&
            preview.map { !FileManager.default.fileExists(atPath: parent.appendingPathComponent($0.resultWorkspaceID).path) } == true

        let conflict = try commits.request(commits.conflict)
        checks["repositoryMergeConflictRejected"] = await repositoryMergeFails(merger, conflict, expected: .conflict(["conflict.txt"])) { _ in false }
        checks["localBranchModeRefusesPackedRepositories"] = await repositoryMergeFails(
            merger, request, destination: .repositoryBranch, expected: .requiresLooseObjects
        ) { _ in true }
        try await work.write(sentinel, to: "project/untracked.txt")
        let dirty = await repositoryMergeFails(merger, request, expected: .sourceDirty) { _ in false }
        let dirtyFile = try await work.read("project/untracked.txt")
        checks["repositoryMergeProtectsUntrackedFile"] = dirty && dirtyFile == sentinel
        try FileManager.default.removeItem(at: project.appendingPathComponent("untracked.txt"))
        let staged = try Data(contentsOf: folder.appendingPathComponent("staged.index"))
        try await work.write(staged, to: "project/.git/index", replaceExisting: true)
        let stagedRejected = await repositoryMergeFails(merger, request, expected: .sourceDirty) { _ in false }
        let stagedAfter = try await work.read("project/.git/index")
        checks["repositoryMergeProtectsStagedChanges"] = stagedRejected && staged == stagedAfter
        try await work.write(index, to: "project/.git/index", replaceExisting: true)

        let executable = project.appendingPathComponent("fixture.sh").path
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: executable)
        checks["repositoryMergeProtectsUnstagedModeChange"] = await repositoryMergeFails(merger, request, expected: .sourceDirty) { _ in false }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable)

        let edited = await repositoryMergeFails(merger, request, expected: .sourceDirty) { preview in
            report.repositoryPreview = preview
            try await work.write(sentinel, to: "project/ours.txt", replaceExisting: true)
            return true
        }
        let changedFile = try await work.read("project/ours.txt")
        checks["repositoryMergeProtectsConcurrentWorktreeEdit"] = edited && changedFile == sentinel &&
            report.repositoryPreview.map { !FileManager.default.fileExists(atPath: parent.appendingPathComponent($0.resultWorkspaceID).path) } == true
        try await work.write(original, to: "project/ours.txt", replaceExisting: true)

        try await work.createDirectory("project/.git/refs/heads")
        let moved = await repositoryMergeFails(merger, request, expected: .sourceHeadChanged) { _ in
            try await work.write(Data((commits.clean + "\n").utf8), to: branchPath)
            return true
        }
        let movedHead = try await work.read(branchPath)
        checks["repositoryMergeRejectsConcurrentBranchTip"] = moved && movedHead == Data((commits.clean + "\n").utf8)
        try FileManager.default.removeItem(at: work.rootURL.appendingPathComponent(branchPath))

        let collided = await repositoryMergeFails(merger, request, expected: .publication) { preview in
            report.repositoryPreview = preview
            let occupied = try DSHWorkspace(id: preview.resultWorkspaceID)
            try await occupied.write(sentinel, to: "already-here.txt")
            return true
        }
        if let occupiedID = report.repositoryPreview?.resultWorkspaceID {
            let occupied = try DSHWorkspace(id: occupiedID)
            defer { try? FileManager.default.removeItem(at: occupied.rootURL) }
            let contents = try await occupied.read("already-here.txt")
            checks["repositoryMergePublicationDoesNotReplaceAnExistingWorkspace"] = collided && contents == sentinel
        }

        guard let saved = try await merger.merge(request, confirm: { $0.request == request && $0.resultTree == commits.expectedTree }) else {
            throw DSHNativeGitRepositoryMerge.Failure.publication
        }
        let result = try saved.openWorkspace()
        defer { try? FileManager.default.removeItem(at: result.rootURL) }
        checks["repositoryMergePublishesStandardTwoParentCommit"] = verifyResultCommit(saved, root: result.rootURL, fixture: commits)
        let oursFile = try await result.read("ours.txt")
        let theirsFile = try await result.read("theirs.txt")
        checks["repositoryMergeChecksOutBothSides"] = oursFile == original && theirsFile == Data("from theirs\n".utf8)
        let headAfter = try await work.read("project/.git/HEAD")
        let indexAfter = try await work.read("project/.git/index")
        let originalAfter = try await work.read("project/ours.txt")
        checks["repositoryMergePreservesSourceHeadIndexAndFiles"] = headAfter == head && indexAfter == index && originalAfter == original
        try FileManager.default.copyItem(at: result.rootURL, to: folder.appendingPathComponent("repository-result"))
    }

    private func repositoryMergeFails(_ merger: DSHNativeGitRepositoryMerge, _ request: DSHNativeGitRepositoryMerge.Request,
                                      destination: DSHNativeGitRepositoryMerge.Destination = .newWorkspace,
                                      expected: DSHNativeGitRepositoryMerge.Failure,
                                      confirm: @escaping DSHNativeGitRepositoryMerge.Confirmation) async -> Bool {
        do {
            _ = try await merger.merge(request, destination: destination, confirm: confirm)
            return false
        } catch let error as DSHNativeGitRepositoryMerge.Failure {
            return error == expected
        } catch {
            return false
        }
    }

    private func checkBranchPublication(folder: URL, runtime: DSHEmbeddedRuntime, model: DSHModelConfiguration,
                                        checks: inout [String: Bool]) async throws {
        let commits = try JSONDecoder().decode(CommitFixture.self, from: Data(contentsOf: folder.appendingPathComponent("commit-fixture.json")))
        let work = try DSHWorkspace(id: "repository-branch-fixture-\(run.uuidString)")
        defer { try? FileManager.default.removeItem(at: work.rootURL) }
        let source = folder.appendingPathComponent("loose-fixture")
        for item in try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
            try FileManager.default.copyItem(at: item, to: work.rootURL.appendingPathComponent(item.lastPathComponent))
        }
        let merger = DSHNativeGitRepositoryMerge(workspace: work)
        let request = try commits.request(commits.clean)
        let destination = DSHNativeGitRepositoryMerge.Destination.repositoryBranch
        let client = try await runtime.activateScope(.init(id: "native-git-branch", workspace: work.rootURL, model: model))
        func terminal(_ arguments: [String]) async throws -> DSHValue {
            try await client.call("terminal/run", params: [
                "runId": .string(UUID().uuidString.lowercased()), "command": .string("git"),
                "args": .array(arguments.map(DSHValue.string)), "timeoutMs": .integer(5_000),
            ])
        }
        let baseline = try await work.list(".git/refs/heads")
        let head = try await work.read(".git/HEAD")
        let index = try await work.read(".git/index")
        let original = try await work.read("ours.txt")
        let denied = try await merger.merge(request, destination: destination) { _ in false }
        let conflicted = await repositoryMergeFails(merger, try commits.request(commits.conflict), destination: destination,
                                                    expected: .conflict(["conflict.txt"])) { _ in true }
        let refsBefore = try await work.list(".git/refs/heads")
        checks["localBranchDenialAndConflictPublishNothing"] = denied == nil && conflicted && baseline == refsBefore

        let marker = ".git/dsh-git-lease-\(getpid())-a0000000-b000-4000-8000-000000000000"
        try await work.createDirectory(marker)
        let blocked = try await terminal(["branch", "blocked-by-native"])
        let busy = await repositoryMergeFails(merger, request, destination: destination, expected: .sourceBusy) { _ in true }
        try FileManager.default.removeItem(at: work.rootURL.appendingPathComponent(marker))
        let expired = ".git/dsh-git-lease-2147483647-a0000000-b000-4000-8000-000000000001"
        try await work.createDirectory(expired)
        let readable = try await terminal(["branch", "--list"])
        checks["nativeAndNodeRespectLiveReservationAndIgnoreExitedProcess"] = busy && blocked["exitCode"]?.integer == 1 &&
            blocked["stderr"]?.string?.contains("active Git operation") == true && readable["exitCode"]?.integer == 0

        let report = NativeGitSmokeApprovals()
        let occupied = await repositoryMergeFails(merger, request, destination: destination, expected: .publication) { preview in
            report.repositoryPreview = preview
            try await work.write(Data((commits.ours + "\n").utf8), to: ".git/refs/heads/" + preview.resultBranch)
            return true
        }
        if let preview = report.repositoryPreview {
            let ref = ".git/refs/heads/" + preview.resultBranch
            let stored = try await work.read(ref)
            checks["localBranchNeverOverwritesAnExistingRef"] = occupied && stored == Data((commits.ours + "\n").utf8)
            try FileManager.default.removeItem(at: work.rootURL.appendingPathComponent(ref))
        } else {
            checks["localBranchNeverOverwritesAnExistingRef"] = false
        }

        let object = ".git/objects/" + commits.clean.prefix(2) + "/" + commits.clean.dropFirst(2)
        let originalObject = try await work.read(object)
        let changed = await repositoryMergeFails(merger, request, destination: destination, expected: .sourceObjectsChanged) { _ in
            try await work.write(Data("changed synthetic object".utf8), to: object, replaceExisting: true)
            return true
        }
        try await work.write(originalObject, to: object, replaceExisting: true)
        let afterObjectChange = try await work.list(".git/refs/heads")
        checks["localBranchRejectsObjectChangesAfterApproval"] = changed && afterObjectChange == baseline

        guard let receipt = try await merger.merge(request, destination: destination, confirm: {
            $0.destination == .repositoryBranch && $0.sourceBranch == "main" &&
                $0.request == request && $0.resultTree == commits.expectedTree
        }) else { throw DSHNativeGitRepositoryMerge.Failure.publication }
        let actualHead = try await work.read(".git/HEAD")
        let actualIndex = try await work.read(".git/index")
        let actualFile = try await work.read("ours.txt")
        let actualRef = try await work.read(".git/refs/heads/" + receipt.branch)
        checks["localBranchPreservesHead"] = actualHead == head
        checks["localBranchPreservesIndex"] = actualIndex == index
        checks["localBranchPreservesWorkingFiles"] = actualFile == original &&
            !FileManager.default.fileExists(atPath: work.rootURL.appendingPathComponent("theirs.txt").path)
        checks["localBranchPublishesApprovedRef"] = actualRef == Data((receipt.commit + "\n").utf8)
        try FileManager.default.copyItem(at: work.rootURL, to: folder.appendingPathComponent("branch-publication"))
        let applied = try await terminal(["merge", "--ff-only", receipt.branch])
        let advanced = try await work.read(".git/refs/heads/main")
        let appliedFile = try await work.read("theirs.txt")
        checks["mobileShellFastForwardsOntoPublishedMerge"] = applied["exitCode"]?.integer == 0 &&
            applied["stdout"]?.string?.hasPrefix("Fast-forward ") == true && advanced == actualRef && appliedFile == Data("from theirs\n".utf8)
        try FileManager.default.copyItem(at: work.rootURL, to: folder.appendingPathComponent("branch-applied"))
        try await runtime.closeScope()
    }

    private func verifyResultCommit(_ receipt: DSHNativeGitRepositoryMerge.Receipt, root: URL, fixture: CommitFixture) -> Bool {
        guard git_libgit2_init() >= 0 else { return false }
        defer { git_libgit2_shutdown() }
        var repo: OpaquePointer?
        guard git_repository_open(&repo, root.path) == 0, git_repository_is_bare(repo) == 0 else { return false }
        defer { git_repository_free(repo) }
        var head: OpaquePointer?
        guard git_repository_head(&head, repo) == 0, let headID = git_reference_target(head),
              let shorthand = git_reference_shorthand(head), String(cString: shorthand) == receipt.branch else { return false }
        defer { git_reference_free(head) }
        var commit: OpaquePointer?
        guard git_commit_lookup(&commit, repo, headID) == 0 else { return false }
        defer { git_commit_free(commit) }
        guard git_commit_parentcount(commit) == 2, let first = git_commit_parent_id(commit, 0),
              let second = git_commit_parent_id(commit, 1), let tree = git_commit_tree_id(commit),
              let author = git_commit_author(commit), let name = author.pointee.name else { return false }
        var list: OpaquePointer?
        guard git_status_list_new(&list, repo, nil) == 0 else { return false }
        defer { git_status_list_free(list) }
        return git_status_list_entrycount(list) == 0 && DSHNativeGit.oidString(headID) == receipt.commit &&
            DSHNativeGit.oidString(first) == fixture.ours && DSHNativeGit.oidString(second) == fixture.clean &&
            DSHNativeGit.oidString(tree) == fixture.expectedTree && String(cString: name) == "Git Merge Fixture"
    }
}

@MainActor
private final class NativeGitSmokeApprovals {
    var ordinary = 0
    var native: [DSHNativeGit.Operation] = []
    var diffPreviews: [DSHNativeGit.Preview] = []
    var fileApprovals = 0
    var filePreviews: [DSHNativeGitFileMerge.Preview] = []
    var repositoryPreview: DSHNativeGitRepositoryMerge.Preview?
    var allowOrdinary = false
    var allowNative = false
    var allowFile = false
    var streamError = false
}
#endif
