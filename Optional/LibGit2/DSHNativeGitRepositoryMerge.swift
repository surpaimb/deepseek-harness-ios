import CryptoKit
import Darwin
import DSHLibGit2
import DSHRuntime
import Foundation

/// Reviews and publishes a two-parent merge from an app-private repository.
public struct DSHNativeGitRepositoryMerge: Sendable {
    public enum Destination: String, Hashable, Sendable {
        case newWorkspace, repositoryBranch
    }

    public struct Request: Equatable, Sendable {
        public let ours: String
        public let theirs: String
        public let authorName: String
        public let authorEmail: String
        public let message: String

        public init(ours: String, theirs: String, authorName: String, authorEmail: String, message: String) throws {
            let address = authorEmail.split(separator: "@", omittingEmptySubsequences: false)
            guard isLowercaseHex(ours, count: 40), isLowercaseHex(theirs, count: 40), ours != theirs,
                  Self.validIdentity(authorName, limit: 120), Self.validIdentity(authorEmail, limit: 200),
                  address.count == 2, address.allSatisfy({ !$0.isEmpty }), !authorEmail.contains(where: \.isWhitespace),
                  !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, message.utf8.count <= 4096,
                  !message.utf8.contains(0) else { throw Failure.invalidRequest }
            self.ours = ours
            self.theirs = theirs
            self.authorName = authorName
            self.authorEmail = authorEmail
            self.message = message
        }

        private static func validIdentity(_ text: String, limit: Int) -> Bool {
            !text.isEmpty && text == text.trimmingCharacters(in: .whitespacesAndNewlines) && text.utf8.count <= limit &&
                !text.contains("<") && !text.contains(">") &&
                !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }
    }

    public struct Preview: Equatable, Sendable {
        public let sourceRepository: String
        public let sourceBranch: String
        public let request: Request
        public let mergeBase: String
        public let resultTree: String
        public let changedPaths: [String]
        public let changedPathCount: Int
        public let destination: Destination
        public let resultWorkspaceID: String
        public let resultBranch: String
    }

    public struct Receipt: Equatable, Sendable {
        public let workspaceID: String
        public let branch: String
        public let commit: String
        public let tree: String
        public let parents: [String]
        public let destination: Destination

        public func openWorkspace() throws -> DSHWorkspace { try DSHWorkspace(id: workspaceID) }
    }

    public enum Failure: Error, Equatable, LocalizedError, Sendable {
        case invalidRequest
        case sourceHeadChanged
        case sourceDirty
        case sourceShallow
        case sourceBusy
        case sourceObjectsChanged
        case requiresLooseObjects
        case requiresDivergentCommits
        case conflict([String])
        case unsupportedTree
        case sizeLimit
        case publication

        public var errorDescription: String? {
            switch self {
            case .invalidRequest: return "Provide two different commit IDs, a merge message and a local author identity."
            case .sourceHeadChanged: return "The selected branch or its current commit changed."
            case .sourceDirty: return "Repository merge requires a clean source worktree and index."
            case .sourceShallow: return "Repository merge requires a complete local history."
            case .sourceBusy: return "Finish the active Git operation before publishing the merge."
            case .sourceObjectsChanged: return "Git objects changed during the merge review. Preview the merge again."
            case .requiresLooseObjects: return "Publishing a merge branch in this repository requires loose Git objects. Use a separate workspace for packed repositories."
            case .requiresDivergentCommits: return "Select divergent commits that share one merge base."
            case .conflict(let paths): return "Merge conflicts: " + paths.joined(separator: ", ")
            case .unsupportedTree: return "This checkout requires ordinary files, directories and valid workspace paths."
            case .sizeLimit: return "This Git repository exceeds the merge snapshot limits."
            case .publication: return "The merge result could not be published at the selected destination."
            }
        }
    }

    public typealias Confirmation = @MainActor @Sendable (Preview) async throws -> Bool

    private static let byteLimit = 16 * 1024 * 1024
    private static let entryLimit = 700
    private let workspace: DSHWorkspace
    private let path: String

    public init(workspace: DSHWorkspace, repositoryPath: String = "") {
        self.workspace = workspace
        path = repositoryPath
    }

    /// Builds a private preview and publishes it to the approved destination.
    public func merge(_ request: Request, destination: Destination = .newWorkspace,
                      confirm: @escaping Confirmation) async throws -> Receipt? {
        try Task.checkCancellation()
        let manager = FileManager.default
        let temporary = manager.temporaryDirectory.appendingPathComponent("DSHRepositoryMerge-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: temporary) }
        let result = temporary.appendingPathComponent("repository", isDirectory: true)
        let metadata = result.appendingPathComponent(".git", isDirectory: true)
        var snapshot = GitSnapshot(workspace: workspace, repositoryPath: path, directory: metadata,
                                   byteLimit: 24 * 1024 * 1024, entryLimit: 4000)
        let head = try await snapshot.sourceHead()
        guard let branch = head.reference, head.commit == request.ours else { throw Failure.sourceHeadChanged }
        let sourceIndex = try await readSourceIndex(snapshot.metadataPath)
        let packs = try await snapshot.copy()
        guard snapshot.shallowRoots.isEmpty else { throw Failure.sourceShallow }
        if destination == .repositoryBranch && packs > 0 { throw Failure.requiresLooseObjects }
        let originalObjects = destination == .repositoryBranch ? try Self.looseObjects(in: metadata) : []
        try Data("[core]\n\trepositoryformatversion = 0\n\tbare = false\n".utf8)
            .write(to: metadata.appendingPathComponent("config"))
        let indexCopy = temporary.appendingPathComponent("source-index")
        try sourceIndex.write(to: indexCopy)
        let resultBranch = "git-merge-" + UUID().uuidString.lowercased()
        let workspaceID = destination == .newWorkspace ? resultBranch : workspace.rootURL.lastPathComponent

        let draft = try Self.withRepository(at: result) { repo in
            try Self.prepare(repo, request: request, indexCopy: indexCopy, sourceReference: branch)
        }
        try await verifySource(snapshot, head: head, index: sourceIndex, files: draft.sourceFiles)
        let preview = Preview(sourceRepository: path, sourceBranch: String(branch.dropFirst("refs/heads/".count)),
                              request: request, mergeBase: draft.base, resultTree: draft.tree,
                              changedPaths: Array(draft.changedPaths.prefix(60)), changedPathCount: draft.changedPaths.count,
                              destination: destination, resultWorkspaceID: workspaceID, resultBranch: resultBranch)
        try Task.checkCancellation()
        guard try await confirm(preview) else { return nil }
        try Task.checkCancellation()
        try await verifySource(snapshot, head: head, index: sourceIndex, files: draft.sourceFiles)
        let commit = try Self.withRepository(at: result) { repo in
            try Self.install(repo, tree: draft.tree, request: request, branch: resultBranch)
        }
        switch destination {
        case .newWorkspace:
            try await verifySource(snapshot, head: head, index: sourceIndex, files: draft.sourceFiles)
            try publish(result, as: workspaceID)
        case .repositoryBranch:
            try await publishBranch(resultBranch, commit: commit, snapshot: snapshot, head: head, index: sourceIndex,
                                    files: draft.sourceFiles, originalObjects: originalObjects)
        }
        return Receipt(workspaceID: workspaceID, branch: resultBranch, commit: commit, tree: draft.tree,
                       parents: [request.ours, request.theirs], destination: destination)
    }

    private struct TreeFile: Equatable {
        let hash: String
        let bytes: Int
        let mode: git_filemode_t
    }

    private struct Draft {
        let tree: String
        let base: String
        let sourceFiles: [String: TreeFile]
        let changedPaths: [String]
    }

    private func readSourceIndex(_ metadata: String) async throws -> Data {
        let busy: Set<String> = ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply",
                                "sequencer", "HEAD.lock", "index.lock", "packed-refs.lock"]
        let entries = try await workspace.list(metadata)
        guard !entries.contains(where: { busy.contains($0.name) }) else { throw Failure.sourceDirty }
        do { return try await workspace.read(metadata + "/index", maxBytes: 2 * 1024 * 1024) }
        catch DSHWorkspaceError.fileTooLarge { throw Failure.sizeLimit }
    }

    private func verifySource(_ snapshot: GitSnapshot, head: GitSnapshot.Head, index: Data,
                              files: [String: TreeFile]) async throws {
        guard try await snapshot.sourceHead() == head else { throw Failure.sourceHeadChanged }
        guard try await readSourceIndex(snapshot.metadataPath) == index else { throw Failure.sourceDirty }
        var directories: Set<String> = [""]
        for name in files.keys {
            let parts = name.split(separator: "/")
            for n in 1..<parts.count { directories.insert(parts.prefix(n).joined(separator: "/")) }
        }
        var pending = [""]
        var checked = 0
        while let directory = pending.popLast() {
            try Task.checkCancellation()
            let location = relativeToWorkspace(directory)
            let descriptor = try openWorkspaceDirectory(location)
            defer { Darwin.close(descriptor) }
            for entry in try await workspace.list(location) {
                if directory.isEmpty && entry.name == ".git" { continue }
                let relative = directory.isEmpty ? entry.name : directory + "/" + entry.name
                if entry.kind == .directory && directories.contains(relative) {
                    pending.append(relative)
                    continue
                }
                guard let file = files[relative], entry.kind == .file, entry.size == Int64(file.bytes) else {
                    throw Failure.sourceDirty
                }
                var attributes = stat()
                guard fstatat(descriptor, entry.name, &attributes, AT_SYMLINK_NOFOLLOW) == 0,
                      attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                      (attributes.st_mode & mode_t(S_IXUSR) != 0) == (file.mode == GIT_FILEMODE_BLOB_EXECUTABLE) else {
                    throw Failure.sourceDirty
                }
                let bytes = try await workspace.read(relativeToWorkspace(relative), maxBytes: file.bytes)
                var hash = Insecure.SHA1()
                hash.update(data: Data("blob \(bytes.count)\0".utf8))
                hash.update(data: bytes)
                let oid = hash.finalize().map { String(format: "%02x", $0) }.joined()
                guard oid == file.hash else { throw Failure.sourceDirty }
                checked += 1
            }
        }
        guard checked == files.count, try await readSourceIndex(snapshot.metadataPath) == index else { throw Failure.sourceDirty }
        guard try await snapshot.sourceHead() == head else { throw Failure.sourceHeadChanged }
    }

    private func relativeToWorkspace(_ name: String) -> String {
        if name.isEmpty { return path }
        return path.isEmpty ? name : path + "/" + name
    }

    private func openWorkspaceDirectory(_ name: String) throws -> Int32 {
        let options = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        var descriptor = Darwin.open(workspace.rootURL.path, options)
        guard descriptor >= 0 else { throw Failure.sourceDirty }
        for part in name.split(separator: "/") {
            let next = Darwin.openat(descriptor, String(part), options)
            Darwin.close(descriptor)
            guard next >= 0 else { throw Failure.sourceDirty }
            descriptor = next
        }
        return descriptor
    }

    private static func withRepository<Result>(at directory: URL, _ run: (OpaquePointer) throws -> Result) throws -> Result {
        try DSHNativeGit.check(git_libgit2_init())
        defer { git_libgit2_shutdown() }
        var repo: OpaquePointer?
        try DSHNativeGit.check(git_repository_open_ext(&repo, directory.path, UInt32(GIT_REPOSITORY_OPEN_NO_SEARCH.rawValue), nil))
        guard let repo else { throw Failure.publication }
        defer { git_repository_free(repo) }
        var config: OpaquePointer?
        try DSHNativeGit.check(git_config_new(&config))
        defer { git_config_free(config) }
        try DSHNativeGit.check(git_repository_set_config(repo, config))
        return try run(repo)
    }

    private static func prepare(_ repo: OpaquePointer, request: Request, indexCopy: URL, sourceReference: String) throws -> Draft {
        let ours = try DSHNativeGit.lookup(request.ours, in: repo)
        defer { git_commit_free(ours) }
        let theirs = try DSHNativeGit.lookup(request.theirs, in: repo)
        defer { git_commit_free(theirs) }
        var checkedHead = git_oid()
        try DSHNativeGit.check(git_reference_name_to_id(&checkedHead, repo, sourceReference))
        guard DSHNativeGit.oidString(&checkedHead) == request.ours,
              let ourID = git_commit_id(ours), let theirID = git_commit_id(theirs) else { throw Failure.sourceHeadChanged }
        var bases = git_oidarray()
        defer { git_oidarray_dispose(&bases) }
        guard git_merge_bases(&bases, repo, ourID, theirID) == 0, bases.count == 1, let base = bases.ids,
              git_oid_equal(base, ourID) == 0, git_oid_equal(base, theirID) == 0 else { throw Failure.requiresDivergentCommits }

        var sourceTree: OpaquePointer?
        try DSHNativeGit.check(git_commit_tree(&sourceTree, ours))
        defer { git_tree_free(sourceTree) }
        var index: OpaquePointer?
        try DSHNativeGit.check(git_index_open(&index, indexCopy.path))
        defer { git_index_free(index) }
        var indexTree = git_oid()
        guard git_index_has_conflicts(index) == 0, let headTree = git_tree_id(sourceTree),
              git_index_write_tree_to(&indexTree, index, repo) == 0,
              git_oid_equal(&indexTree, headTree) != 0 else { throw Failure.sourceDirty }
        let old = try treeFiles(sourceTree, in: repo)
        var otherTree: OpaquePointer?
        try DSHNativeGit.check(git_commit_tree(&otherTree, theirs))
        defer { git_tree_free(otherTree) }
        _ = try treeFiles(otherTree, in: repo)
        var ancestor: OpaquePointer?
        try DSHNativeGit.check(git_commit_lookup(&ancestor, repo, base))
        defer { git_commit_free(ancestor) }
        var ancestorTree: OpaquePointer?
        try DSHNativeGit.check(git_commit_tree(&ancestorTree, ancestor))
        defer { git_tree_free(ancestorTree) }
        _ = try treeFiles(ancestorTree, in: repo)

        var merged: OpaquePointer?
        try DSHNativeGit.check(git_merge_commits(&merged, repo, ours, theirs, nil))
        defer { git_index_free(merged) }
        if git_index_has_conflicts(merged) != 0 { throw Failure.conflict(try DSHNativeGit.conflictPaths(merged)) }
        var resultID = git_oid()
        try DSHNativeGit.check(git_index_write_tree_to(&resultID, merged, repo))
        var resultTree: OpaquePointer?
        try DSHNativeGit.check(git_tree_lookup(&resultTree, repo, &resultID))
        defer { git_tree_free(resultTree) }
        let updated = try treeFiles(resultTree, in: repo)
        let changes = Set(old.keys).union(updated.keys).filter { old[$0] != updated[$0] }.sorted()
        return Draft(tree: DSHNativeGit.oidString(&resultID), base: DSHNativeGit.oidString(base),
                     sourceFiles: old, changedPaths: changes)
    }

    private static func treeFiles(_ tree: OpaquePointer?, in repo: OpaquePointer) throws -> [String: TreeFile] {
        var odb: OpaquePointer?
        try DSHNativeGit.check(git_repository_odb(&odb, repo))
        defer { git_odb_free(odb) }
        var files: [String: TreeFile] = [:]
        var bytes = 0
        var entries = 0
        func walk(_ tree: OpaquePointer?, prefix: String, depth: Int) throws {
            guard depth <= 20 else { throw Failure.sizeLimit }
            for index in 0..<git_tree_entrycount(tree) {
                try Task.checkCancellation()
                entries += 1
                guard entries <= entryLimit else { throw Failure.sizeLimit }
                guard let entry = git_tree_entry_byindex(tree, index), let name = git_tree_entry_name(entry),
                      let component = String(validatingCString: name), !component.isEmpty,
                      component != ".", component != "..", component.lowercased() != ".git",
                      !component.hasPrefix(".dsh-write-"), !component.contains("\\"),
                      !component.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                      let oid = git_tree_entry_id(entry) else { throw Failure.unsupportedTree }
                let path = prefix + component
                guard path.utf8.count <= 512 else { throw Failure.sizeLimit }
                let mode = git_tree_entry_filemode_raw(entry)
                if mode == GIT_FILEMODE_TREE {
                    var subtree: OpaquePointer?
                    try DSHNativeGit.check(git_tree_lookup(&subtree, repo, oid))
                    defer { git_tree_free(subtree) }
                    try walk(subtree, prefix: path + "/", depth: depth + 1)
                    continue
                }
                guard mode == GIT_FILEMODE_BLOB || mode == GIT_FILEMODE_BLOB_EXECUTABLE else { throw Failure.unsupportedTree }
                var size = 0
                var type = GIT_OBJECT_INVALID
                try DSHNativeGit.check(git_odb_read_header(&size, &type, odb, oid))
                guard type == GIT_OBJECT_BLOB, files[path] == nil else { throw Failure.unsupportedTree }
                guard size <= byteLimit - bytes else { throw Failure.sizeLimit }
                bytes += size
                files[path] = TreeFile(hash: DSHNativeGit.oidString(oid), bytes: size, mode: mode)
            }
        }
        try walk(tree, prefix: "", depth: 0)
        return files
    }

    private static func install(_ repo: OpaquePointer, tree: String, request: Request, branch: String) throws -> String {
        var oid = git_oid()
        try DSHNativeGit.check(git_oid_fromstr(&oid, tree))
        var resultTree: OpaquePointer?
        try DSHNativeGit.check(git_tree_lookup(&resultTree, repo, &oid))
        defer { git_tree_free(resultTree) }
        let ours = try DSHNativeGit.lookup(request.ours, in: repo)
        defer { git_commit_free(ours) }
        let theirs = try DSHNativeGit.lookup(request.theirs, in: repo)
        defer { git_commit_free(theirs) }
        var author: UnsafeMutablePointer<git_signature>?
        try DSHNativeGit.check(git_signature_now(&author, request.authorName, request.authorEmail))
        defer { git_signature_free(author) }
        var mergedCommit = git_oid()
        var parents: [OpaquePointer?] = [ours, theirs]
        let ref = "refs/heads/" + branch
        try DSHNativeGit.check(git_commit_create(&mergedCommit, repo, ref, author, author, nil, request.message,
                                                  resultTree, parents.count, &parents))
        try DSHNativeGit.check(git_repository_set_head(repo, ref))
        var options = git_checkout_options()
        try DSHNativeGit.check(git_checkout_options_init(&options, UInt32(GIT_CHECKOUT_OPTIONS_VERSION)))
        options.checkout_strategy = UInt32(GIT_CHECKOUT_SAFE.rawValue | GIT_CHECKOUT_RECREATE_MISSING.rawValue)
        options.disable_filters = 1
        options.dir_mode = 0o700
        options.file_open_flags = O_CREAT | O_WRONLY | O_EXCL | O_NOFOLLOW
        try DSHNativeGit.check(git_checkout_tree(repo, resultTree, &options))
        try Task.checkCancellation()
        return DSHNativeGit.oidString(&mergedCommit)
    }

    private static func looseObjects(in metadata: URL) throws -> Set<String> {
        let objects = metadata.appendingPathComponent("objects", isDirectory: true)
        let manager = FileManager.default
        var names = Set<String>()
        for directory in try manager.contentsOfDirectory(atPath: objects.path) where isLowercaseHex(directory, count: 2) {
            let location = objects.appendingPathComponent(directory, isDirectory: true)
            for item in try manager.contentsOfDirectory(atPath: location.path) where isLowercaseHex(item, count: 38) {
                names.insert("objects/\(directory)/\(item)")
            }
        }
        return names
    }

    private func publishBranch(_ name: String, commit: String, snapshot: GitSnapshot, head: GitSnapshot.Head,
                               index: Data, files: [String: TreeFile], originalObjects: Set<String>) async throws {
        let directory = try openWorkspaceDirectory(snapshot.metadataPath)
        defer { Darwin.close(directory) }
        let marker = try Self.reserveRepository(directory)
        defer { _ = unlinkat(directory, marker, AT_REMOVEDIR) }
        try await checkBranchVacancy(name, metadata: snapshot.metadataPath)
        try await verifySource(snapshot, head: head, index: index, files: files)

        for path in originalObjects.sorted() {
            try Task.checkCancellation()
            let staged = try Data(contentsOf: snapshot.directory.appendingPathComponent(path), options: .mappedIfSafe)
            do {
                guard try await workspace.read(snapshot.metadataPath + "/" + path, maxBytes: staged.count) == staged else {
                    throw Failure.sourceObjectsChanged
                }
            } catch DSHWorkspaceError.fileSystem(ENOENT), DSHWorkspaceError.fileTooLarge {
                throw Failure.sourceObjectsChanged
            }
        }

        let generated = try Self.looseObjects(in: snapshot.directory).subtracting(originalObjects)
        let split = commit.index(commit.startIndex, offsetBy: 2)
        guard generated.contains("objects/\(commit[..<split])/\(commit[split...])"), generated.count <= 4000 else {
            throw Failure.publication
        }
        var remaining = 24 * 1024 * 1024
        for path in generated.sorted() {
            try Task.checkCancellation()
            let source = snapshot.directory.appendingPathComponent(path)
            guard let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0, size <= remaining else { throw Failure.sizeLimit }
            remaining -= size
            let bytes = try Data(contentsOf: source, options: .mappedIfSafe)
            let relative = snapshot.metadataPath + "/" + path
            let objectDirectory = path.split(separator: "/").dropLast().joined(separator: "/")
            try await workspace.createDirectory(snapshot.metadataPath + "/" + objectDirectory)
            do { try await workspace.write(bytes, to: relative) }
            catch DSHWorkspaceError.fileSystem(EEXIST) {
                guard try await workspace.read(relative, maxBytes: bytes.count) == bytes else { throw Failure.sourceObjectsChanged }
            }
        }

        try await verifySource(snapshot, head: head, index: index, files: files)
        try await checkBranchVacancy(name, metadata: snapshot.metadataPath)
        try await workspace.createDirectory(snapshot.metadataPath + "/refs/heads")
        let current = try openWorkspaceDirectory(snapshot.metadataPath)
        defer { Darwin.close(current) }
        var before = stat(), after = stat()
        guard fstat(directory, &before) == 0, fstat(current, &after) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino else { throw Failure.sourceObjectsChanged }
        try Task.checkCancellation()
        // This exclusive ref write is the publication point. Earlier writes are only immutable Git objects.
        do { try await workspace.write(Data((commit + "\n").utf8), to: snapshot.metadataPath + "/refs/heads/" + name) }
        catch DSHWorkspaceError.fileSystem(EEXIST) { throw Failure.publication }
    }

    private func checkBranchVacancy(_ name: String, metadata: String) async throws {
        let names: [DSHWorkspaceEntry]
        do { names = try await workspace.list(metadata + "/refs/heads") }
        catch DSHWorkspaceError.fileSystem(ENOENT) { names = [] }
        guard !names.contains(where: { $0.name.lowercased() == name }) else { throw Failure.publication }
        let packed: Data
        do { packed = try await workspace.read(metadata + "/packed-refs", maxBytes: 1024 * 1024) }
        catch DSHWorkspaceError.fileSystem(ENOENT) { return }
        let destination = "refs/heads/" + name
        for line in String(decoding: packed, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", maxSplits: 1)
            if fields.count == 2, isLowercaseHex(String(fields[0]), count: 40) {
                let reference = fields[1].lowercased()
                if reference == destination || reference.hasPrefix(destination + "/") { throw Failure.publication }
            }
        }
    }

    private static func reserveRepository(_ directory: Int32) throws -> String {
        let prefix = "dsh-git-lease-"
        let name = prefix + "\(getpid())-" + UUID().uuidString.lowercased()
        guard mkdirat(directory, name, 0o700) == 0 else { throw Failure.sourceBusy }
        var reserved = false
        defer { if !reserved { _ = unlinkat(directory, name, AT_REMOVEDIR) } }
        let scan = try Self.openDirectoryIterator(directory)
        defer { closedir(scan) }
        while true {
            errno = 0
            guard let item = readdir(scan) else {
                if errno != 0 { throw Failure.sourceBusy }
                break
            }
            let entry = withUnsafeBytes(of: &item.pointee.d_name) { bytes in
                String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8)
            }
            guard let other = entry, other != name, other.hasPrefix(prefix) else { continue }
            let parts = other.dropFirst(prefix.count).split(separator: "-", maxSplits: 1)
            guard parts.count == 2, let pid = Int32(parts[0]), pid > 0, String(pid) == parts[0],
                  let owner = UUID(uuidString: String(parts[1])), owner.uuidString.lowercased() == parts[1],
                  kill(pid, 0) < 0, errno == ESRCH else { throw Failure.sourceBusy }
        }
        reserved = true
        return name
    }

    private static func openDirectoryIterator(_ descriptor: Int32) throws -> UnsafeMutablePointer<DIR> {
        let duplicate = dup(descriptor)
        guard duplicate >= 0 else { throw Failure.sourceBusy }
        guard let iterator = fdopendir(duplicate) else {
            Darwin.close(duplicate)
            throw Failure.sourceBusy
        }
        return iterator
    }

    private func publish(_ location: URL, as id: String) throws {
        let options = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        let destination = Darwin.open(workspace.rootURL.deletingLastPathComponent().path, options)
        guard destination >= 0 else { throw Failure.publication }
        defer { Darwin.close(destination) }
        let source = Darwin.open(location.deletingLastPathComponent().path, options)
        guard source >= 0 else { throw Failure.publication }
        defer { Darwin.close(source) }
        try Task.checkCancellation()
        guard renameatx_np(source, location.lastPathComponent, destination, id, UInt32(RENAME_EXCL)) == 0 else {
            throw Failure.publication
        }
    }
}
