import Darwin
import Foundation

public enum DSHShareInboxError: Error, Equatable, LocalizedError, Sendable {
    case appGroupUnavailable
    case unsupportedAttachment
    case invalidAttachment
    case tooManyAttachments
    case entryTooLarge
    case entryNotFound
    case captureTimedOut

    public var errorDescription: String? {
        switch self {
        case .appGroupUnavailable: return "The host and Share Extension need the same App Group."
        case .unsupportedAttachment: return "This shared item type is unsupported."
        case .invalidAttachment: return "The shared item could not be read."
        case .tooManyAttachments: return "Select between one and eight items."
        case .entryTooLarge: return "The shared content exceeds the inbox size limit."
        case .entryNotFound: return "The inbox entry or attachment is missing."
        case .captureTimedOut: return "The source app did not deliver the shared attachment in time."
        }
    }
}

public enum DSHShareInboxAvailability: Equatable, Sendable {
    case available
    case appGroupUnavailable
}

public struct DSHShareAttachment: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case text, link, file }

    public enum Content: Codable, Equatable, Sendable {
        case text(String)
        case link(URL)
        case file(name: String, typeIdentifier: String, data: Data)
    }

    public struct Summary: Codable, Equatable, Identifiable, Sendable {
        public let id: UUID
        public let name: String
        public let typeIdentifier: String
        public let byteCount: Int
        /// May be absent in summaries encoded by earlier versions.
        public let kind: Kind?
    }

    public let id: UUID
    public let content: Content

    public init(_ content: Content) {
        self.id = UUID()
        self.content = content
    }

    public var summary: Summary {
        switch content {
        case .text(let text):
            return Summary(id: id, name: "Shared Text.txt", typeIdentifier: "public.plain-text", byteCount: text.utf8.count, kind: .text)
        case .link(let url):
            return Summary(id: id, name: "Shared Link.txt", typeIdentifier: "public.url", byteCount: url.absoluteString.utf8.count, kind: .link)
        case .file(let name, let type, let data):
            return Summary(id: id, name: name, typeIdentifier: type, byteCount: data.count, kind: .file)
        }
    }

    var workspaceData: Data {
        switch content {
        case .text(let text): return Data(text.utf8)
        case .link(let url): return Data(url.absoluteString.utf8)
        case .file(_, _, let data): return data
        }
    }

    func validate() throws {
        switch content {
        case .text(let text):
            guard !text.isEmpty else { throw DSHShareInboxError.invalidAttachment }
            guard text.utf8.count <= 256 * 1024 else { throw DSHShareInboxError.entryTooLarge }
        case .link(let url):
            guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
                  url.host != nil, url.user == nil, url.password == nil, url.absoluteString.utf8.count <= 4096 else {
                throw DSHShareInboxError.invalidAttachment
            }
        case .file(let name, let type, let data):
            guard (1...240).contains(name.utf8.count), name != ".", name != "..", !name.contains("/"),
                  !name.contains("\\"), name.rangeOfCharacter(from: .controlCharacters) == nil,
                  (1...255).contains(type.utf8.count), type.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw DSHShareInboxError.invalidAttachment
            }
            guard data.count <= DSHShareInbox.maximumAttachmentBytes else { throw DSHShareInboxError.entryTooLarge }
        }
    }
}

public struct DSHShareInboxEntry: Codable, Equatable, Identifiable, Sendable {
    public struct Summary: Codable, Equatable, Identifiable, Sendable {
        public let id: UUID
        public let capturedAt: Date
        public let attachments: [DSHShareAttachment.Summary]
    }

    public let id: UUID
    public let capturedAt: Date
    public let attachments: [DSHShareAttachment]

    public var summary: Summary { Summary(id: id, capturedAt: capturedAt, attachments: attachments.map(\.summary)) }
}

/// A shared inbox owned by the containing app and its Share Extension. Entries stay inert until selected by the host.
public actor DSHShareInbox {
    public static let maximumAttachments = 8
    public static let maximumAttachmentBytes = 8 * 1024 * 1024
    public static let maximumEntryBytes = 16 * 1024 * 1024
    private static let maximumArchiveBytes = 24 * 1024 * 1024
    private let directory: URL

    public static func availability(appGroup: String) -> DSHShareInboxAvailability {
        container(for: appGroup) == nil ? .appGroupUnavailable : .available
    }

    public init(appGroup: String) throws {
        guard let container = Self.container(for: appGroup) else { throw DSHShareInboxError.appGroupUnavailable }
        directory = container.appendingPathComponent("DSHShareInbox", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    /// Publish all attachments atomically after the user confirms the share.
    @discardableResult
    public func append(_ attachments: [DSHShareAttachment]) throws -> DSHShareInboxEntry.Summary {
        try Self.validate(attachments)
        try Task.checkCancellation()
        let entry = DSHShareInboxEntry(id: UUID(), capturedAt: Date(), attachments: attachments)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = try encoder.encode(entry)
        guard data.count <= Self.maximumArchiveBytes else { throw DSHShareInboxError.entryTooLarge }
        try Task.checkCancellation()
        #if os(iOS)
        try data.write(to: file(for: entry.id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: file(for: entry.id), options: .atomic)
        #endif
        return entry.summary
    }

    /// List recent entry metadata without retaining the files' contents.
    public func list(limit: Int = 50) throws -> [DSHShareInboxEntry.Summary] {
        guard (1...100).contains(limit) else { throw DSHShareInboxError.invalidAttachment }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey],
                                                               options: .skipsHiddenFiles)
        let sorted = try files.compactMap { file -> (UUID, Date)? in
            guard file.pathExtension == "dshshare", let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { return nil }
            do {
                return (id, try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast)
            } catch CocoaError.fileNoSuchFile {
                return nil
            }
        }.sorted { $0.1 > $1.1 }
        var result: [DSHShareInboxEntry.Summary] = []
        for (id, _) in sorted {
            do { result.append(try open(id).summary) }
            catch DSHShareInboxError.entryNotFound { continue }
            if result.count == limit { break }
        }
        return result
    }

    public func open(_ id: UUID) throws -> DSHShareInboxEntry {
        let file = file(for: id)
        guard FileManager.default.fileExists(atPath: file.path) else { throw DSHShareInboxError.entryNotFound }
        let data: Data
        do { data = try Self.readRegularFile(at: file, maxBytes: Self.maximumArchiveBytes) }
        catch CocoaError.fileNoSuchFile { throw DSHShareInboxError.entryNotFound }
        let entry = try JSONDecoder().decode(DSHShareInboxEntry.self, from: data)
        guard entry.id == id else { throw DSHShareInboxError.invalidAttachment }
        try Self.validate(entry.attachments)
        return entry
    }

    /// Reads the explicitly selected text and link attachments in selection order for a host's editable prompt.
    public func promptDraft(from entryID: UUID, selecting attachmentIDs: [UUID]) throws -> String {
        guard (1...Self.maximumAttachments).contains(attachmentIDs.count) else { throw DSHShareInboxError.tooManyAttachments }
        guard Set(attachmentIDs).count == attachmentIDs.count else { throw DSHShareInboxError.invalidAttachment }
        let entry = try open(entryID)
        let fields = try attachmentIDs.map { id in
            guard let attachment = entry.attachments.first(where: { $0.id == id }) else {
                throw DSHShareInboxError.entryNotFound
            }
            switch attachment.content {
            case .text(let text): return text
            case .link(let url): return url.absoluteString
            case .file: throw DSHShareInboxError.unsupportedAttachment
            }
        }
        return fields.joined(separator: "\n\n")
    }

    /// Copy only the selected attachment to the host-selected workspace path. An existing file is preserved.
    public func copyAttachment(_ attachmentID: UUID, from entryID: UUID, to workspace: DSHWorkspace, path: String) async throws {
        let entry = try open(entryID)
        guard let attachment = entry.attachments.first(where: { $0.id == attachmentID }) else { throw DSHShareInboxError.entryNotFound }
        try Task.checkCancellation()
        try await workspace.write(attachment.workspaceData, to: path)
    }

    public func remove(_ id: UUID) throws {
        do { try FileManager.default.removeItem(at: file(for: id)) }
        catch CocoaError.fileNoSuchFile { throw DSHShareInboxError.entryNotFound }
    }

    private static func container(for group: String) -> URL? {
        guard group.hasPrefix("group."), (7...255).contains(group.utf8.count),
              group.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46].contains($0) }) else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    }

    private func file(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension("dshshare")
    }

    private static func validate(_ attachments: [DSHShareAttachment]) throws {
        guard (1...maximumAttachments).contains(attachments.count) else { throw DSHShareInboxError.tooManyAttachments }
        guard Set(attachments.map(\.id)).count == attachments.count else { throw DSHShareInboxError.invalidAttachment }
        var remaining = maximumEntryBytes
        for attachment in attachments {
            try attachment.validate()
            let size = attachment.summary.byteCount
            guard size <= remaining else { throw DSHShareInboxError.entryTooLarge }
            remaining -= size
        }
    }

    static func readRegularFile(at url: URL, maxBytes: Int) throws -> Data {
        guard url.isFileURL else { throw DSHShareInboxError.invalidAttachment }
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            if errno == ENOENT { throw CocoaError(.fileNoSuchFile) }
            throw DSHShareInboxError.invalidAttachment
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0, attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw DSHShareInboxError.invalidAttachment
        }
        guard attributes.st_size <= maxBytes else { throw DSHShareInboxError.entryTooLarge }
        var data = Data()
        while let bytes = try file.read(upToCount: min(64 * 1024, maxBytes - data.count + 1)), !bytes.isEmpty {
            guard bytes.count <= maxBytes - data.count else { throw DSHShareInboxError.entryTooLarge }
            data.append(bytes)
        }
        return data
    }
}
