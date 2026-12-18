import Darwin
import DSHWorkspacePOSIX
import Foundation

public enum DSHWorkspaceError: Error, LocalizedError, Sendable, Equatable {
    case invalidPath
    case invalidFileURL
    case symbolicLink
    case unsupportedFileType
    case fileTooLarge
    case coordinationFailed
    case fileSystem(Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidPath: return "Use a relative workspace path with no empty, dot, or parent components."
        case .invalidFileURL: return "Select a file or folder in Files."
        case .symbolicLink: return "Workspace operations do not follow symbolic links."
        case .unsupportedFileType: return "This operation requires a regular file or directory."
        case .fileTooLarge: return "The file exceeds the requested read limit."
        case .coordinationFailed: return "Files did not provide the requested item."
        case .fileSystem(let code): return String(cString: strerror(code))
        }
    }
}

public struct DSHWorkspaceEntry: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case directory, file, symbolicLink, other
    }

    public let name: String
    public let kind: Kind
    public let size: Int64?
    let modifiedAt: Date
    let fileIdentifier: UInt64

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.name == rhs.name && lhs.kind == rhs.kind && lhs.size == rhs.size
    }
}

/// A host-owned workspace inside this application's Application Support directory.
public actor DSHWorkspace {
    public nonisolated let rootURL: URL
    private let root: Int32

    public init(id: String) throws {
        let name = try Self.component(id)
        let host = try Self.component(Bundle.main.bundleIdentifier ?? "dsh-ios-runtime")
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true).resolvingSymlinksInPath()
        let base = Darwin.open(support.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard base >= 0 else { throw Self.fileSystemError() }
        defer { Darwin.close(base) }
        let folder = try Self.openDirectory(at: base, name: host, create: true)
        defer { Darwin.close(folder) }
        let workspaces = try Self.openDirectory(at: folder, name: "DSHWorkspaces", create: true)
        defer { Darwin.close(workspaces) }
        root = try Self.openDirectory(at: workspaces, name: name, create: true)
        rootURL = support.appendingPathComponent(host, isDirectory: true)
            .appendingPathComponent("DSHWorkspaces", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
    }

    deinit { Darwin.close(root) }

    public func createDirectory(_ path: String) throws {
        let directory = try openDirectory(Self.components(path), create: true)
        Darwin.close(directory)
    }

    public func list(_ path: String = "") throws -> [DSHWorkspaceEntry] {
        let directory = try openDirectory(Self.components(path, allowRoot: true))
        guard let iterator = fdopendir(directory) else {
            let error = Self.fileSystemError()
            Darwin.close(directory)
            throw error
        }
        defer { closedir(iterator) }
        var entries: [DSHWorkspaceEntry] = []
        while true {
            errno = 0
            guard let current = readdir(iterator) else {
                if errno != 0 { throw Self.fileSystemError() }
                break
            }
            let name = withUnsafeBytes(of: &current.pointee.d_name) { bytes in
                String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8)
            }
            guard let name, name != ".", name != "..", !name.hasPrefix(".dsh-write-") else { continue }
            guard let metadata = try Self.metadata(at: directory, name: name) else { continue }
            let kind = Self.kind(of: metadata)
            entries.append(.init(name: name, kind: kind, size: kind == .file ? metadata.st_size : nil,
                                 modifiedAt: Self.modificationDate(metadata), fileIdentifier: metadata.st_ino))
        }
        return entries.sorted { $0.name < $1.name }
    }

    public func read(_ path: String, maxBytes: Int = 8 * 1024 * 1024) throws -> Data {
        guard maxBytes >= 0 else { throw DSHWorkspaceError.fileTooLarge }
        let file = try openFile(path)
        defer { Darwin.close(file) }
        return try Self.readBounded(file, maxBytes: maxBytes)
    }

    /// Snapshot an already selected entry using its open descriptor, with no traversal of symbolic links.
    func read(_ path: String, matching entry: DSHWorkspaceEntry, maxBytes: Int) throws -> Data {
        let file = try openFile(path)
        defer { Darwin.close(file) }
        try Self.checkSelection(entry, descriptor: file)
        let data = try Self.readBounded(file, maxBytes: maxBytes)
        try Self.checkSelection(entry, descriptor: file)
        return data
    }

    public func write(_ data: Data, to path: String, replaceExisting: Bool = false) throws {
        let (directory, name) = try openParent(path)
        defer { Darwin.close(directory) }
        try Self.publish(at: directory, name: name, replaceExisting: replaceExisting) { output in
            try data.withUnsafeBytes { try Self.writeAll($0, to: output) }
        }
    }

    /// Replaces a selected file only while it is still the same workspace snapshot.
    func replaceRegularFile(_ path: String, matching entry: DSHWorkspaceEntry, with data: Data) throws {
        let (directory, name) = try openParent(path)
        defer { Darwin.close(directory) }
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw Self.fileSystemError() }
        try Self.checkSelection(entry, at: directory, name: name)
        try Self.publish(at: directory, name: name, replaceExisting: true) { output in
            try data.withUnsafeBytes { try Self.writeAll($0, to: output) }
        }
    }

    /// Moves a regular file between validated workspace subdirectories without overwriting another item.
    func moveRegularFile(_ path: String, matching entry: DSHWorkspaceEntry, to destination: String) throws {
        let (source, name) = try openParent(path)
        defer { Darwin.close(source) }
        guard flock(source, LOCK_EX | LOCK_NB) == 0 else { throw Self.fileSystemError() }
        try Self.checkSelection(entry, at: source, name: name)
        let (target, newName) = try openParent(destination)
        defer { Darwin.close(target) }
        try Task.checkCancellation()
        guard renameatx_np(source, name, target, newName, UInt32(RENAME_EXCL)) == 0 else {
            throw Self.fileSystemError()
        }
    }

    private static func checkSelection(_ entry: DSHWorkspaceEntry, at directory: Int32, name: String) throws {
        guard let attributes = try metadata(at: directory, name: name) else {
            throw DSHWorkspaceError.fileSystem(ENOENT)
        }
        if kind(of: attributes) == .symbolicLink { throw DSHWorkspaceError.symbolicLink }
        guard kind(of: attributes) == .file else { throw DSHWorkspaceError.unsupportedFileType }
        guard attributes.st_ino == entry.fileIdentifier, attributes.st_size == entry.size,
              modificationDate(attributes) == entry.modifiedAt else { throw DSHWorkspaceError.fileSystem(ESTALE) }
    }

    /// Copies a document-picker URL into a workspace. The default path gives each import its own folder.
    @discardableResult
    public func importFile(from source: URL, to path: String? = nil) throws -> String {
        try importFile(from: source, to: path, maxBytes: .max)
    }

    /// Copies a selected document without publishing any partial result if it exceeds the limit.
    @discardableResult
    public func importFile(from source: URL, to path: String? = nil, maxBytes: Int) throws -> String {
        guard maxBytes >= 0 else { throw DSHWorkspaceError.fileTooLarge }
        guard source.isFileURL else { throw DSHWorkspaceError.invalidFileURL }
        let destination = path ?? "attachments/\(UUID().uuidString)/\(source.lastPathComponent)"
        let (directory, name) = try openParent(destination, create: path == nil)
        defer { Darwin.close(directory) }
        try Self.withSelectedFile(source) { input in
            try Self.publish(at: directory, name: name, replaceExisting: false) { output in
                var remaining = maxBytes
                try Self.readChunks(from: input) { bytes in
                    guard bytes.count <= remaining else { throw DSHWorkspaceError.fileTooLarge }
                    remaining -= bytes.count
                    try Self.writeAll(bytes, to: output)
                }
            }
        }
        return destination
    }

    /// Reads a regular file explicitly selected by the host, up to its requested size limit.
    public func readSelectedFile(_ source: URL, maxBytes: Int) throws -> Data {
        try Self.withSelectedFile(source) { try Self.readBounded($0, maxBytes: maxBytes) }
    }

    private static func withSelectedFile<T>(_ source: URL, consume: (Int32) throws -> T) throws -> T {
        guard source.isFileURL else { throw DSHWorkspaceError.invalidFileURL }
        let granted = source.startAccessingSecurityScopedResource()
        defer { if granted { source.stopAccessingSecurityScopedResource() } }

        var coordinationError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { url in
            result = Result {
                let input = try Self.regularFile(Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW))
                defer { Darwin.close(input) }
                return try consume(input)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw DSHWorkspaceError.coordinationFailed }
        return try result.get()
    }

    /// Copies a workspace file into a folder explicitly selected in the host UI.
    public func exportFile(_ path: String, to folder: URL, named name: String? = nil,
                           replaceExisting: Bool = false) throws -> URL {
        try exportFile(path, matching: nil, to: folder, named: name, replaceExisting: replaceExisting)
    }

    /// Export the selected workspace version and discard output if it changed during transfer.
    func exportFile(_ path: String, matching entry: DSHWorkspaceEntry?, to folder: URL,
                    named name: String? = nil, replaceExisting: Bool = false) throws -> URL {
        guard folder.isFileURL else { throw DSHWorkspaceError.invalidFileURL }
        let components = try Self.components(path)
        let filename = try Self.component(name ?? components[components.count - 1])
        let input = try openFile(path)
        defer { Darwin.close(input) }
        if let entry { try Self.checkSelection(entry, descriptor: input) }
        let granted = folder.startAccessingSecurityScopedResource()
        defer { if granted { folder.stopAccessingSecurityScopedResource() } }

        let destination = folder.appendingPathComponent(filename, isDirectory: false)
        var coordinationError: NSError?
        var result: Result<URL, Error>?
        NSFileCoordinator().coordinate(writingItemAt: destination, options: .forReplacing,
                                        error: &coordinationError) { url in
            result = Result {
                let name = try Self.component(url.lastPathComponent)
                let directory = Darwin.open(url.deletingLastPathComponent().path,
                                            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                guard directory >= 0 else { throw Self.fileSystemError() }
                defer { Darwin.close(directory) }
                try Self.publish(at: directory, name: name, replaceExisting: replaceExisting) { output in
                    try Self.readChunks(from: input) { try Self.writeAll($0, to: output) }
                    if let entry { try Self.checkSelection(entry, descriptor: input) }
                }
                return url
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw DSHWorkspaceError.coordinationFailed }
        return try result.get()
    }

    private static func checkSelection(_ entry: DSHWorkspaceEntry, descriptor: Int32) throws {
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0 else { throw Self.fileSystemError() }
        guard attributes.st_nlink == 1, attributes.st_ino == entry.fileIdentifier, attributes.st_size == entry.size,
              modificationDate(attributes) == entry.modifiedAt else { throw DSHWorkspaceError.fileSystem(ESTALE) }
    }

    private func openParent(_ path: String, create: Bool = false) throws -> (Int32, String) {
        var components = try Self.components(path)
        let name = components.removeLast()
        return (try openDirectory(components, create: create), name)
    }

    private func openFile(_ path: String) throws -> Int32 {
        let (directory, name) = try openParent(path)
        defer { Darwin.close(directory) }
        return try Self.regularFile(dsh_workspace_openat(directory, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0))
    }

    private func openDirectory(_ path: [String], create: Bool = false) throws -> Int32 {
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        var directory = dsh_workspace_openat(root, ".", flags, 0)
        guard directory >= 0 else { throw Self.fileSystemError() }
        do {
            for name in path {
                let next = try Self.openDirectory(at: directory, name: name, create: create)
                Darwin.close(directory)
                directory = next
            }
            return directory
        } catch {
            Darwin.close(directory)
            throw error
        }
    }

    private static func openDirectory(at parent: Int32, name: String, create: Bool) throws -> Int32 {
        if create, mkdirat(parent, name, 0o700) == -1, errno != EEXIST { throw fileSystemError() }
        if let attributes = try metadata(at: parent, name: name), kind(of: attributes) == .symbolicLink {
            throw DSHWorkspaceError.symbolicLink
        }
        let descriptor = dsh_workspace_openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW, 0)
        guard descriptor >= 0 else { throw fileSystemError() }
        return descriptor
    }

    private static func components(_ path: String, allowRoot: Bool = false) throws -> [String] {
        if allowRoot && path.isEmpty { return [] }
        guard !path.isEmpty else { throw DSHWorkspaceError.invalidPath }
        return try path.split(separator: "/", omittingEmptySubsequences: false).map { try component(String($0)) }
    }

    private static func component(_ name: String) throws -> String {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\"),
              !name.utf8.contains(0), !name.hasPrefix(".dsh-write-") else { throw DSHWorkspaceError.invalidPath }
        return name
    }

    private static func metadata(at parent: Int32, name: String) throws -> stat? {
        var attributes = stat()
        if fstatat(parent, name, &attributes, AT_SYMLINK_NOFOLLOW) == 0 { return attributes }
        if errno == ENOENT { return nil }
        throw fileSystemError()
    }

    private static func kind(of attributes: stat) -> DSHWorkspaceEntry.Kind {
        switch attributes.st_mode & mode_t(S_IFMT) {
        case mode_t(S_IFDIR): return .directory
        case mode_t(S_IFREG): return .file
        case mode_t(S_IFLNK): return .symbolicLink
        default: return .other
        }
    }

    private static func modificationDate(_ attributes: stat) -> Date {
        Date(timeIntervalSince1970: Double(attributes.st_mtimespec.tv_sec) +
             Double(attributes.st_mtimespec.tv_nsec) / 1_000_000_000)
    }

    private static func fileSystemError() -> DSHWorkspaceError {
        let code = errno
        return code == ELOOP ? .symbolicLink : .fileSystem(code)
    }

    /// Takes ownership of the descriptor and closes it if validation fails.
    private static func regularFile(_ descriptor: Int32) throws -> Int32 {
        guard descriptor >= 0 else { throw fileSystemError() }
        var attributes = stat()
        if fstat(descriptor, &attributes) != 0 {
            let error = fileSystemError()
            Darwin.close(descriptor)
            throw error
        }
        guard kind(of: attributes) == .file else {
            Darwin.close(descriptor)
            throw DSHWorkspaceError.unsupportedFileType
        }
        return descriptor
    }

    private static func publish(at parent: Int32, name: String, replaceExisting: Bool,
                                write: (Int32) throws -> Void) throws {
        if let existing = try metadata(at: parent, name: name) {
            if kind(of: existing) == .symbolicLink { throw DSHWorkspaceError.symbolicLink }
            if kind(of: existing) != .file { throw DSHWorkspaceError.unsupportedFileType }
            if !replaceExisting { throw DSHWorkspaceError.fileSystem(EEXIST) }
        }
        let temporary = ".dsh-write-\(UUID().uuidString)"
        let flags = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW
        let descriptor = dsh_workspace_openat(parent, temporary, flags, 0o600)
        guard descriptor >= 0 else { throw fileSystemError() }
        defer {
            Darwin.close(descriptor)
            unlinkat(parent, temporary, 0)
        }
        try write(descriptor)
        try Task.checkCancellation()
        guard fsync(descriptor) == 0 else { throw fileSystemError() }
        let rename = replaceExisting
            ? renameat(parent, temporary, parent, name)
            : renameatx_np(parent, temporary, parent, name, UInt32(RENAME_EXCL))
        guard rename == 0 else { throw fileSystemError() }
    }

    private static func readChunks(from descriptor: Int32, consume: (UnsafeRawBufferPointer) throws -> Void) throws {
        var storage = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            try Task.checkCancellation()
            let count = try storage.withUnsafeMutableBytes { buffer in
                let count = Darwin.read(descriptor, buffer.baseAddress, buffer.count)
                if count > 0 {
                    try consume(UnsafeRawBufferPointer(start: buffer.baseAddress, count: count))
                } else if count != 0, errno != EINTR {
                    throw fileSystemError()
                }
                return count
            }
            if count == 0 { return }
        }
    }

    private static func readBounded(_ descriptor: Int32, maxBytes: Int) throws -> Data {
        guard maxBytes >= 0 else { throw DSHWorkspaceError.fileTooLarge }
        var result = Data()
        try readChunks(from: descriptor) { bytes in
            guard bytes.count <= maxBytes - result.count else { throw DSHWorkspaceError.fileTooLarge }
            result.append(contentsOf: bytes)
        }
        return result
    }

    private static func writeAll(_ bytes: UnsafeRawBufferPointer, to descriptor: Int32) throws {
        guard let address = bytes.baseAddress else { return }
        var offset = 0
        while offset < bytes.count {
            try Task.checkCancellation()
            let count = Darwin.write(descriptor, address.advanced(by: offset), bytes.count - offset)
            if count > 0 {
                offset += count
            } else if count == 0 {
                throw DSHWorkspaceError.fileSystem(EIO)
            } else if errno != EINTR {
                throw fileSystemError()
            }
        }
    }
}
