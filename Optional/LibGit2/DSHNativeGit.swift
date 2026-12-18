import Darwin
import DSHLibGit2
import DSHRuntime
import Foundation

public struct DSHNativeGit: Sendable {
    public enum Operation: String, CaseIterable, Sendable {
        case log, mergePreview, diff
    }

    public struct Preview: Sendable {
        public let operation: Operation
        public let repositoryPath: String
        public let ours: String?
        public let theirs: String?
        public let limit: Int
        public let filePath: String?
    }

    enum Failure: Error, LocalizedError {
        case invalidRequest
        case invalidRepository
        case snapshotLimit
        case diffLimit
        case diffFileUnavailable
        case invalidPatchEncoding
        case git(Int32)

        var errorDescription: String? {
            switch self {
            case .invalidRequest: return "Select a Git operation, full commit IDs for a comparison, and one exact relative file for a diff."
            case .invalidRepository: return "Use a workspace Git directory with ordinary local metadata and object files."
            case .snapshotLimit: return "This Git object store exceeds the native snapshot limit."
            case .diffLimit: return "The selected Git diff exceeds the native comparison limits."
            case .diffFileUnavailable: return "Select a regular file tracked in at least one of the two commits."
            case .invalidPatchEncoding: return "The Git patch contains text outside UTF-8."
            case .git(let code): return "Native Git could not complete this operation (libgit2 \(code))."
            }
        }
    }

    public typealias Confirmation = @MainActor @Sendable (Preview) async throws -> Bool
    public static let toolName = "host_native_git"
    private let workspace: DSHWorkspace
    private let repositoryPath: String

    public init(workspace: DSHWorkspace, repositoryPath: String = "") {
        self.workspace = workspace
        self.repositoryPath = repositoryPath
    }

    /// Reads an explicitly approved local repository's history.
    public func log(limit: Int = 10, confirm: @escaping Confirmation) async throws -> String? {
        let input = DSHValue.object(["operation": .string("log"), "limit": .integer(limit)])
        return try await approveAndRun(Self.preview(input, repositoryPath: repositoryPath), confirm: confirm)
    }

    /// Reads the patch for one exact file between two committed snapshots.
    public func diff(from oldCommit: String, to newCommit: String, filePath: String,
                     confirm: @escaping Confirmation) async throws -> String? {
        let input = DSHValue.object(["operation": .string("diff"), "ours": .string(oldCommit),
                                     "theirs": .string(newCommit), "filePath": .string(filePath)])
        return try await approveAndRun(Self.preview(input, repositoryPath: repositoryPath), confirm: confirm)
    }

    public func hostTool(confirm: @escaping Confirmation) -> DSHHostTool {
        DSHHostTool(name: Self.toolName,
                    description: "Read a local Git log, preview a three-way merge, or diff one exact tracked file in the host-selected workspace repository. " +
                                 "For diff use ours as the old commit, theirs as the new commit, and filePath as the repository-relative path. " +
                                 "Comparisons use full commit IDs and leave repository state unchanged.",
                    parameters: [
                        "type": .string("object"), "required": .array([.string("operation")]),
                        "additionalProperties": .bool(false),
                        "properties": .object([
                            "operation": .object(["type": .string("string"),
                                                  "enum": .array(Operation.allCases.map { .string($0.rawValue) })]),
                            "ours": .object(["type": .string("string")]),
                            "theirs": .object(["type": .string("string")]),
                            "filePath": .object(["type": .string("string"), "description": .string("Exact relative file for diff.")]),
                            "limit": .object(["type": .string("integer"), "description": .string("Number of commits, from 1 to 30.")])
                        ])
                    ]) { request in
            do {
                let preview = try Self.preview(request, repositoryPath: repositoryPath)
                guard let output = try await approveAndRun(preview, confirm: confirm) else {
                    return .init(text: "The user declined the native Git request.", isError: true)
                }
                return .init(text: output)
            } catch let error as Failure {
                return .init(text: error.localizedDescription, isError: true)
            } catch is DSHWorkspaceError {
                return .init(text: Failure.invalidRepository.localizedDescription, isError: true)
            }
        }
    }

    private func approveAndRun(_ preview: Preview, confirm: Confirmation) async throws -> String? {
        try Task.checkCancellation()
        guard try await confirm(preview) else { return nil }
        try Task.checkCancellation()
        return try await run(preview)
    }

    private static func preview(_ input: DSHValue, repositoryPath: String) throws -> Preview {
        guard let object = input.object, let raw = object["operation"]?.string,
              let operation = Operation(rawValue: raw) else { throw Failure.invalidRequest }
        switch operation {
        case .log:
            let limit = object["limit"]?.integer ?? 10
            guard object.keys.allSatisfy({ $0 == "operation" || $0 == "limit" }),
                  object["limit"] == nil || object["limit"]?.integer != nil,
                  (1...30).contains(limit) else { throw Failure.invalidRequest }
            return .init(operation: operation, repositoryPath: repositoryPath, ours: nil, theirs: nil, limit: limit, filePath: nil)
        case .mergePreview, .diff:
            guard let ours = object["ours"]?.string, let theirs = object["theirs"]?.string,
                  isLowercaseHex(ours, count: 40), isLowercaseHex(theirs, count: 40) else {
                throw Failure.invalidRequest
            }
            if operation == .diff {
                guard object.count == 4, let filePath = object["filePath"]?.string, validDiffPath(filePath) else {
                    throw Failure.invalidRequest
                }
                return .init(operation: operation, repositoryPath: repositoryPath, ours: ours, theirs: theirs, limit: 0, filePath: filePath)
            }
            guard object.count == 3 else { throw Failure.invalidRequest }
            return .init(operation: operation, repositoryPath: repositoryPath, ours: ours, theirs: theirs, limit: 0, filePath: nil)
        }
    }

    private static func validDiffPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return path.utf8.count <= 512 && (1...20).contains(parts.count) && !path.contains("\\") &&
            !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) &&
            parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git" && !$0.hasPrefix(".dsh-write-") }
    }

    private func run(_ preview: Preview) async throws -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DSHNativeGit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        var snapshot = GitSnapshot(workspace: workspace, repositoryPath: repositoryPath, directory: directory)
        let packfiles = try await snapshot.copy()
        try Task.checkCancellation()
        return try Self.withRepository(at: directory) { repository in
            var result: [String: Any] = ["version": Self.nativeVersion, "packfiles": packfiles]
            switch preview.operation {
            case .log:
                result["commits"] = try Self.log(repository, limit: preview.limit, shallowRoots: snapshot.shallowRoots)
            case .mergePreview:
                guard let ours = preview.ours, let theirs = preview.theirs else { throw Failure.invalidRequest }
                result["merge"] = try Self.merge(repository, ours: ours, theirs: theirs)
            case .diff:
                guard let ours = preview.ours, let theirs = preview.theirs, let file = preview.filePath else { throw Failure.invalidRequest }
                result["diff"] = try Self.diff(repository, oldCommit: ours, newCommit: theirs, path: file)
            }
            try Task.checkCancellation()
            let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
            return String(decoding: data, as: UTF8.self)
        }
    }

    private static var nativeVersion: String {
        var major: Int32 = 0, minor: Int32 = 0, revision: Int32 = 0
        git_libgit2_version(&major, &minor, &revision)
        return "\(major).\(minor).\(revision)"
    }

    private static func withRepository<T>(at directory: URL, _ work: (OpaquePointer) throws -> T) throws -> T {
        try check(git_libgit2_init())
        defer { _ = git_libgit2_shutdown() }
        guard git_libgit2_features() & Int32(GIT_FEATURE_SSH.rawValue) == 0 else { throw Failure.invalidRepository }
        var repository: OpaquePointer?
        try check(git_repository_open_bare(&repository, directory.path))
        guard let repository else { throw Failure.invalidRepository }
        defer { git_repository_free(repository) }
        var isolatedConfig: OpaquePointer?
        try check(git_config_new(&isolatedConfig))
        defer { git_config_free(isolatedConfig) }
        try check(git_repository_set_config(repository, isolatedConfig))
        return try work(repository)
    }

    private static func log(_ repository: OpaquePointer, limit: Int, shallowRoots: Set<String>) throws -> [[String: Any]] {
        // A depth-one import intentionally omits the parents that the revision walker reads.
        if !shallowRoots.isEmpty {
            var headRef: OpaquePointer?
            let status = git_repository_head(&headRef, repository)
            if status == GIT_EUNBORNBRANCH.rawValue || status == GIT_ENOTFOUND.rawValue { return [] }
            try check(status)
            defer { git_reference_free(headRef) }
            if let head = git_reference_target(headRef), shallowRoots.contains(oidString(head)) {
                return [try commitDetails(repository, oid: head)]
            }
        }
        var walker: OpaquePointer?
        try check(git_revwalk_new(&walker, repository))
        defer { git_revwalk_free(walker) }
        try check(git_revwalk_sorting(walker, UInt32(GIT_SORT_TIME.rawValue)))
        let head = git_revwalk_push_head(walker)
        if head == GIT_EUNBORNBRANCH.rawValue || head == GIT_ENOTFOUND.rawValue { return [] }
        try check(head)
        var commits: [[String: Any]] = []
        for _ in 0..<limit {
            try Task.checkCancellation()
            var oid = git_oid()
            let next = git_revwalk_next(&oid, walker)
            if next == GIT_ITEROVER.rawValue { break }
            try check(next)
            commits.append(try commitDetails(repository, oid: &oid))
        }
        return commits
    }

    private static func commitDetails(_ repository: OpaquePointer, oid: UnsafePointer<git_oid>) throws -> [String: Any] {
        var commit: OpaquePointer?
        try check(git_commit_lookup(&commit, repository, oid))
        defer { git_commit_free(commit) }
        return [
            "id": oidString(oid),
            "summary": string(git_commit_summary(commit), limit: 256),
            "author": string(git_commit_author(commit)?.pointee.name, limit: 128),
            "timestamp": git_commit_time(commit),
            "parents": git_commit_parentcount(commit)
        ]
    }

    private static func merge(_ repository: OpaquePointer, ours: String, theirs: String) throws -> [String: Any] {
        let ourCommit = try lookup(ours, in: repository)
        defer { git_commit_free(ourCommit) }
        let theirCommit = try lookup(theirs, in: repository)
        defer { git_commit_free(theirCommit) }
        var options = git_merge_options()
        try check(git_merge_options_init(&options, UInt32(GIT_MERGE_OPTIONS_VERSION)))
        var index: OpaquePointer?
        try check(git_merge_commits(&index, repository, ourCommit, theirCommit, &options))
        defer { git_index_free(index) }
        if git_index_has_conflicts(index) != 0 {
            return ["clean": false, "conflicts": try conflictPaths(index)]
        }
        var tree = git_oid()
        try check(git_index_write_tree_to(&tree, index, repository))
        return ["clean": true, "tree": oidString(&tree), "entries": git_index_entrycount(index)]
    }

    static func conflictPaths(_ index: OpaquePointer?) throws -> [String] {
        var iterator: OpaquePointer?
        try check(git_index_conflict_iterator_new(&iterator, index))
        defer { git_index_conflict_iterator_free(iterator) }
        var conflicts: [String] = []
        for _ in 0..<30 {
            try Task.checkCancellation()
            var ancestor: UnsafePointer<git_index_entry>?
            var ours: UnsafePointer<git_index_entry>?
            var theirs: UnsafePointer<git_index_entry>?
            let next = git_index_conflict_next(&ancestor, &ours, &theirs, iterator)
            if next == GIT_ITEROVER.rawValue { break }
            try check(next)
            conflicts.append(string((ours ?? theirs ?? ancestor)?.pointee.path, limit: 512))
        }
        return conflicts
    }

    static func lookup(_ id: String, in repository: OpaquePointer) throws -> OpaquePointer {
        var oid = git_oid()
        var commit: OpaquePointer?
        try check(git_oid_fromstr(&oid, id))
        try check(git_commit_lookup(&commit, repository, &oid))
        guard let commit else { throw Failure.invalidRepository }
        return commit
    }

    static func check(_ status: Int32) throws {
        if status < 0 { throw Failure.git(status) }
    }

    static func oidString(_ id: UnsafePointer<git_oid>) -> String {
        string(git_oid_tostr_s(id), limit: 40)
    }

    private static func string(_ value: UnsafePointer<CChar>?, limit: Int) -> String {
        guard let value else { return "" }
        let bytes = UnsafeRawPointer(value).assumingMemoryBound(to: UInt8.self)
        return String(decoding: UnsafeBufferPointer(start: bytes, count: strnlen(value, limit)), as: UTF8.self)
    }
}

private extension DSHNativeGit {
    struct DiffFile {
        let oid: git_oid
        let mode: git_filemode_t
    }

    final class PatchBuffer {
        static let limit = 64 * 1024
        var bytes = Data()

        func append(_ line: git_diff_line) -> Int32 {
            if Task.isCancelled { return GIT_EUSER.rawValue }
            let origin = UInt8(bitPattern: line.origin)
            let needsPrefix = origin == 32 || origin == 43 || origin == 45 // Context, addition, deletion.
            guard line.content_len <= Self.limit - bytes.count - (needsPrefix ? 1 : 0) else {
                return GIT_EUSER.rawValue
            }
            if needsPrefix { bytes.append(origin) }
            if let content = line.content {
                let raw = UnsafeRawPointer(content).assumingMemoryBound(to: UInt8.self)
                bytes.append(raw, count: line.content_len)
            }
            return 0
        }
    }

    static func diff(_ repo: OpaquePointer, oldCommit: String, newCommit: String, path: String) throws -> [String: Any] {
        var odb: OpaquePointer?
        try check(git_repository_odb(&odb, repo))
        defer { git_odb_free(odb) }
        let parts = path.split(separator: "/").map(String.init)
        var metadataBudget = 8 * 1024 * 1024
        let oldFile = try diffFile(in: repo, odb: odb, commit: oldCommit, parts: parts, metadataBudget: &metadataBudget)
        let newFile = try diffFile(in: repo, odb: odb, commit: newCommit, parts: parts, metadataBudget: &metadataBudget)
        guard oldFile != nil || newFile != nil else { throw Failure.diffFileUnavailable }
        // Compare only the approved path. This also preserves the actual Git file mode in patch headers.
        let oldTree = try diffTree(in: repo, file: oldFile, parts: parts)
        defer { git_tree_free(oldTree) }
        let newTree = try diffTree(in: repo, file: newFile, parts: parts)
        defer { git_tree_free(newTree) }
        var diff: OpaquePointer?
        var options = git_diff_options()
        try check(git_diff_options_init(&options, UInt32(GIT_DIFF_OPTIONS_VERSION)))
        options.context_lines = 3
        options.id_abbrev = 7
        try check(git_diff_tree_to_tree(&diff, repo, oldTree, newTree, &options))
        defer { git_diff_free(diff) }
        guard git_diff_num_deltas(diff) <= 1 else { throw Failure.invalidRepository }

        let patch = PatchBuffer()
        let printed = git_diff_print(diff, GIT_DIFF_FORMAT_PATCH, { _, _, line, payload in
            guard let line, let payload else { return GIT_EUSER.rawValue }
            return Unmanaged<PatchBuffer>.fromOpaque(payload).takeUnretainedValue().append(line.pointee)
        }, Unmanaged.passUnretained(patch).toOpaque())
        try Task.checkCancellation()
        if printed == GIT_EUSER.rawValue { throw Failure.diffLimit }
        try check(printed)
        guard let text = String(data: patch.bytes, encoding: .utf8) else { throw Failure.invalidPatchEncoding }

        let delta = git_diff_get_delta(diff, 0)
        var result: [String: Any] = ["from": oldCommit, "to": newCommit, "filePath": path, "patch": text,
            "changed": delta != nil, "binary": (delta?.pointee.flags ?? 0) & UInt32(GIT_DIFF_FLAG_BINARY.rawValue) != 0]
        if let oldFile { result["oldMode"] = String(oldFile.mode.rawValue, radix: 8) }
        if let newFile { result["newMode"] = String(newFile.mode.rawValue, radix: 8) }
        return result
    }

    static func diffFile(in repo: OpaquePointer, odb: OpaquePointer?, commit id: String, parts: [String],
                         metadataBudget: inout Int) throws -> DiffFile? {
        var commitID = git_oid()
        try check(git_oid_fromstr(&commitID, id))
        metadataBudget -= try objectSize(&commitID, odb: odb, type: GIT_OBJECT_COMMIT, limit: min(64 * 1024, metadataBudget))
        let commit = try lookup(id, in: repo)
        defer { git_commit_free(commit) }
        guard let committedTree = git_commit_tree_id(commit) else { throw Failure.invalidRepository }
        var treeID = committedTree.pointee
        for (index, component) in parts.enumerated() {
            try Task.checkCancellation()
            metadataBudget -= try objectSize(&treeID, odb: odb, type: GIT_OBJECT_TREE, limit: min(1024 * 1024, metadataBudget))
            var tree: OpaquePointer?
            try check(git_tree_lookup(&tree, repo, &treeID))
            defer { git_tree_free(tree) }
            guard let entry = git_tree_entry_byname(tree, component) else { return nil }
            guard let identifier = git_tree_entry_id(entry) else { throw Failure.invalidRepository }
            let mode = git_tree_entry_filemode_raw(entry)
            if index == parts.count - 1 {
                guard mode == GIT_FILEMODE_BLOB || mode == GIT_FILEMODE_BLOB_EXECUTABLE else { throw Failure.diffFileUnavailable }
                _ = try objectSize(identifier, odb: odb, type: GIT_OBJECT_BLOB, limit: 512 * 1024)
                var blob: OpaquePointer?
                try check(git_blob_lookup(&blob, repo, identifier))
                defer { git_blob_free(blob) }
                if git_blob_is_binary(blob) == 0, let content = git_blob_rawcontent(blob) {
                    let bytes = UnsafeRawBufferPointer(start: content, count: Int(git_blob_rawsize(blob)))
                    var breaks = 0
                    for byte in bytes where byte == 10 {
                        breaks += 1
                        if breaks > 12_000 { throw Failure.diffLimit }
                    }
                }
                return DiffFile(oid: identifier.pointee, mode: mode)
            }
            guard mode == GIT_FILEMODE_TREE else { throw Failure.diffFileUnavailable }
            treeID = identifier.pointee
        }
        return nil
    }

    static func objectSize(_ oid: UnsafePointer<git_oid>, odb: OpaquePointer?, type: git_object_t, limit: Int) throws -> Int {
        var size = 0
        var stored = GIT_OBJECT_INVALID
        try check(git_odb_read_header(&size, &stored, odb, oid))
        guard stored == type else { throw Failure.invalidRepository }
        guard size <= limit else { throw Failure.diffLimit }
        return size
    }

    static func diffTree(in repo: OpaquePointer, file: DiffFile?, parts: [String]) throws -> OpaquePointer? {
        func makeTree(containing child: DiffFile?, named name: String?) throws -> git_oid {
            var builder: OpaquePointer?
            try check(git_treebuilder_new(&builder, repo, nil))
            defer { git_treebuilder_free(builder) }
            if let child, let name {
                var oid = child.oid
                try check(git_treebuilder_insert(nil, builder, name, &oid, child.mode))
            }
            var tree = git_oid()
            try check(git_treebuilder_write(&tree, builder))
            return tree
        }
        var id = git_oid()
        if let file {
            var current = file
            for part in parts.reversed() {
                id = try makeTree(containing: current, named: part)
                current = DiffFile(oid: id, mode: GIT_FILEMODE_TREE)
            }
        } else {
            id = try makeTree(containing: nil, named: nil)
        }
        var tree: OpaquePointer?
        try check(git_tree_lookup(&tree, repo, &id))
        return tree
    }
}
