import CryptoKit
import Darwin
import Foundation

public enum DSHVoiceNoteError: LocalizedError, Sendable, Equatable {
    case invalidDestination, invalidMetadata, unsupportedWAV, recordingTooLong, invalidStorage, corruptedNote
    case fileSystem(Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidDestination: "Select a conversation in the current account and workspace."
        case .invalidMetadata: "Use a valid message reference and a transcript of at most 4 KiB."
        case .unsupportedWAV: "Select a mono 16-bit PCM WAV at 16, 24, 32, or 48 kHz."
        case .recordingTooLong: "Select audio no longer than 30 seconds."
        case .invalidStorage: "The private voice-note directory is unavailable."
        case .corruptedNote: "The saved voice note is incomplete or invalid."
        case .fileSystem(let code): String(cString: strerror(code))
        }
    }
}

/// Local audio beside a conversation. The store and its recordings are outside the agent's workspace.
public actor DSHVoiceNoteStore {
    public enum Destination: Hashable, Sendable {
        case session(String)
        case bot(UUID)
    }

    public enum Role: String, Codable, Sendable { case user, assistant }

    public struct Note: Codable, Equatable, Identifiable, Sendable {
        public let id: UUID
        public let role: Role
        public let createdAt: Date
        public let transcript: String?
        public let messageID: String?
        public let sampleRate: Int
        public let sampleCount: Int

        public var duration: TimeInterval { Double(sampleCount) / Double(sampleRate) }
    }

    public struct Clip: Sendable {
        public let note: Note
        public let wav: Data
    }

    /// A bounded microphone clip awaiting an explicit save action. The draft exists only in memory.
    public struct Draft: Sendable {
        fileprivate let audio: WAV
        public var sampleRate: Int { audio.sampleRate }
        public var sampleCount: Int { audio.samples.count / 2 }
        public var duration: TimeInterval { Double(sampleCount) / Double(sampleRate) }
        var wav: Data { audio.canonicalWAV }
    }

    public static let maximumDuration: TimeInterval = 30
    public static let maximumInputBytes = 3 * 1024 * 1024
    private static let maximumMetadataBytes = 32 * 1024
    private static let magic = Data("DSHVN1\0\0".utf8)
    private static let sampleRates = [16_000, 24_000, 32_000, 48_000]

    private let directory: URL
    private let workspace: DSHWorkspace

    /// The host must use its own stable account identifier and enforce conversation membership.
    public init(workspace: DSHWorkspace, accountID: String) throws {
        let host = workspace.rootURL.deletingLastPathComponent().deletingLastPathComponent()
        try self.init(workspace: workspace, accountID: accountID, privateDirectory: host)
    }

    init(workspace: DSHWorkspace, accountID: String, privateDirectory: URL) throws {
        guard Self.validIdentifier(accountID) else { throw DSHVoiceNoteError.invalidDestination }
        self.workspace = workspace
        let container = privateDirectory.appendingPathComponent("DSHVoiceNotes", isDirectory: true)
        try Self.ensurePrivateDirectory(container)
        let scope = try Self.storageKey([accountID, workspace.rootURL.lastPathComponent])
        let directory = container.appendingPathComponent(scope, isDirectory: true)
        try Self.ensurePrivateDirectory(directory)
        self.directory = directory
    }

    /// Call after the user chooses to keep the recording. This operation does not submit a DSH message.
    @discardableResult
    public func save(_ wav: Data, in destination: Destination, role: Role,
                     transcript: String? = nil, messageID: String? = nil) throws -> Note {
        try Task.checkCancellation()
        guard Self.validMetadata(transcript: transcript, messageID: messageID) else { throw DSHVoiceNoteError.invalidMetadata }
        return try save(audio: WAV(wav), in: destination, role: role, transcript: transcript, messageID: messageID)
    }

    /// Publishes a recorded draft only after the user chooses to keep it in this conversation.
    @discardableResult
    public func save(_ draft: Draft, in destination: Destination, role: Role = .user) throws -> Note {
        try save(audio: draft.audio, in: destination, role: role, transcript: nil, messageID: nil)
    }

    static func recordingDraft(pcm: Data, sampleRate: Int) throws -> Draft {
        try Draft(audio: WAV(samples: pcm, sampleRate: sampleRate))
    }

    private func save(audio: WAV, in destination: Destination, role: Role,
                      transcript: String?, messageID: String?) throws -> Note {
        try Task.checkCancellation()
        let folder = try folder(for: destination)
        try Self.ensurePrivateDirectory(folder)
        let note = Note(id: UUID(), role: role, createdAt: Date(), transcript: transcript, messageID: messageID,
                        sampleRate: audio.sampleRate, sampleCount: audio.samples.count / 2)
        let metadata = try JSONEncoder().encode(note)
        guard metadata.count <= Self.maximumMetadataBytes else { throw DSHVoiceNoteError.invalidMetadata }
        var record = Self.magic
        record.appendLittleEndian(UInt32(metadata.count))
        record.append(metadata)
        record.append(audio.canonicalWAV)
        try Self.publish(record, to: Self.file(note.id, in: folder))
        return note
    }

    /// Imports one file explicitly selected in Files, validating it before publishing any note.
    @discardableResult
    public func importWAV(from source: URL, in destination: Destination, role: Role,
                          transcript: String? = nil, messageID: String? = nil) async throws -> Note {
        let wav = try await workspace.readSelectedFile(source, maxBytes: Self.maximumInputBytes)
        return try save(wav, in: destination, role: role, transcript: transcript, messageID: messageID)
    }

    /// Reads only the metadata of the most recent notes for the selected conversation.
    public func list(in destination: Destination, limit: Int = 50) throws -> [Note] {
        guard (1...100).contains(limit) else { throw DSHVoiceNoteError.invalidMetadata }
        let folder = try folder(for: destination)
        guard try Self.existsAsPrivateDirectory(folder) else { return [] }
        let entries = try FileManager.default.contentsOfDirectory(at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles)
        let ordered = entries.compactMap { file -> (UUID, URL, Date)? in
            guard file.pathExtension == "note", let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { return nil }
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return (id, file, date)
        }.sorted { $0.2 == $1.2 ? $0.1.lastPathComponent > $1.1.lastPathComponent : $0.2 > $1.2 }

        var notes: [Note] = []
        for entry in ordered {
            try Task.checkCancellation()
            do {
                if let note = try Self.readRecord(entry.1, id: entry.0, audio: false)?.note { notes.append(note) }
            } catch DSHVoiceNoteError.corruptedNote {
                continue
            }
            if notes.count == limit { break }
        }
        return notes
    }

    /// Opens one note in the given conversation. Missing, deleted, or differently scoped IDs return nil.
    public func open(_ id: UUID, in destination: Destination) throws -> Clip? {
        let folder = try folder(for: destination)
        guard try Self.existsAsPrivateDirectory(folder),
              let record = try Self.readRecord(Self.file(id, in: folder), id: id, audio: true),
              let wav = record.wav else { return nil }
        return Clip(note: record.note, wav: wav)
    }

    /// Call after the user confirms deleting this specific note. No other conversation data is removed.
    @discardableResult
    public func remove(_ id: UUID, in destination: Destination) throws -> Bool {
        try Task.checkCancellation()
        let folder = try folder(for: destination)
        guard try Self.existsAsPrivateDirectory(folder) else { return false }
        if unlink(Self.file(id, in: folder).path) == 0 { return true }
        if errno == ENOENT { return false }
        throw DSHVoiceNoteError.fileSystem(errno)
    }

    private func folder(for destination: Destination) throws -> URL {
        let parts: [String]
        switch destination {
        case .session(let value):
            guard Self.validIdentifier(value) else { throw DSHVoiceNoteError.invalidDestination }
            parts = ["session", value]
        case .bot(let id): parts = ["bot", id.uuidString.lowercased()]
        }
        guard try Self.existsAsPrivateDirectory(directory) else { throw DSHVoiceNoteError.invalidStorage }
        return directory.appendingPathComponent(try Self.storageKey(parts), isDirectory: true)
    }

    private static func storageKey(_ parts: [String]) throws -> String {
        SHA256.hash(data: try JSONEncoder().encode(parts)).map { String(format: "%02x", $0) }.joined()
    }

    private static func validIdentifier(_ value: String) -> Bool {
        (1...256).contains(value.utf8.count) && !value.utf8.contains(0)
    }

    private static func validMetadata(transcript: String?, messageID: String?) -> Bool {
        (transcript.map { $0.utf8.count <= 4096 && !$0.utf8.contains(0) } ?? true) &&
        (messageID.map(validIdentifier) ?? true)
    }

    private static func file(_ id: UUID, in folder: URL) -> URL {
        folder.appendingPathComponent(id.uuidString.lowercased() + ".note")
    }

    private static func ensurePrivateDirectory(_ url: URL) throws {
        if mkdir(url.path, 0o700) == -1, errno != EEXIST { throw DSHVoiceNoteError.fileSystem(errno) }
        guard try existsAsPrivateDirectory(url) else { throw DSHVoiceNoteError.invalidStorage }
    }

    private static func existsAsPrivateDirectory(_ url: URL) throws -> Bool {
        var attributes = stat()
        if lstat(url.path, &attributes) != 0 {
            if errno == ENOENT { return false }
            throw DSHVoiceNoteError.fileSystem(errno)
        }
        guard attributes.st_mode & S_IFMT == S_IFDIR, attributes.st_mode & 0o077 == 0 else {
            throw DSHVoiceNoteError.invalidStorage
        }
        return true
    }

    private static func publish(_ record: Data, to destination: URL) throws {
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".incoming-" + UUID().uuidString)
        defer { _ = unlink(temporary.path) }
        #if os(iOS)
        try record.write(to: temporary, options: [.withoutOverwriting, .completeFileProtection])
        #else
        try record.write(to: temporary, options: .withoutOverwriting)
        #endif
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw DSHVoiceNoteError.fileSystem(errno) }
        defer { Darwin.close(fd) }
        guard fchmod(fd, 0o600) == 0, fsync(fd) == 0 else { throw DSHVoiceNoteError.fileSystem(errno) }
        try Task.checkCancellation()
        guard renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw DSHVoiceNoteError.fileSystem(errno)
        }
    }

    private static func readRecord(_ url: URL, id: UUID, audio: Bool) throws -> (note: Note, wav: Data?)? {
        try Task.checkCancellation()
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 {
            if errno == ENOENT { return nil }
            if errno == ELOOP { throw DSHVoiceNoteError.corruptedNote }
            throw DSHVoiceNoteError.fileSystem(errno)
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var attributes = stat()
        guard fstat(fd, &attributes) == 0 else { throw DSHVoiceNoteError.fileSystem(errno) }
        let prefixLength = magic.count + 4
        guard attributes.st_mode & S_IFMT == S_IFREG, attributes.st_nlink == 1, attributes.st_mode & 0o077 == 0,
              attributes.st_size >= prefixLength + 46,
              attributes.st_size <= prefixLength + maximumMetadataBytes + maximumInputBytes,
              let prefix = try file.read(upToCount: prefixLength), prefix.count == prefixLength,
              prefix.starts(with: magic) else { throw DSHVoiceNoteError.corruptedNote }
        let metadataLength = prefix.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: magic.count, as: UInt32.self).littleEndian) }
        guard (1...maximumMetadataBytes).contains(metadataLength),
              let json = try file.read(upToCount: metadataLength), json.count == metadataLength,
              let note = try? JSONDecoder().decode(Note.self, from: json), note.id == id,
              validMetadata(transcript: note.transcript, messageID: note.messageID), sampleRates.contains(note.sampleRate),
              (1...note.sampleRate * Int(maximumDuration)).contains(note.sampleCount) else { throw DSHVoiceNoteError.corruptedNote }
        let size = 44 + note.sampleCount * 2
        guard attributes.st_size == prefixLength + metadataLength + size else { throw DSHVoiceNoteError.corruptedNote }
        guard audio else { return (note, nil) }
        guard let wav = try file.read(upToCount: size), wav.count == size,
              let parsed = try? WAV(wav), parsed.sampleRate == note.sampleRate,
              parsed.samples.count / 2 == note.sampleCount, parsed.canonicalWAV == wav else { throw DSHVoiceNoteError.corruptedNote }
        try Task.checkCancellation()
        return (note, wav)
    }

    fileprivate struct WAV {
        let sampleRate: Int
        let samples: Data

        init(samples: Data, sampleRate: Int) throws {
            guard sampleRates.contains(sampleRate), !samples.isEmpty, samples.count.isMultiple(of: 2) else {
                throw DSHVoiceNoteError.unsupportedWAV
            }
            guard samples.count / 2 <= sampleRate * Int(maximumDuration) else { throw DSHVoiceNoteError.recordingTooLong }
            self.sampleRate = sampleRate
            self.samples = samples
        }

        init(_ wav: Data) throws {
            guard wav.count <= maximumInputBytes else { throw DSHVoiceNoteError.recordingTooLong }
            (sampleRate, samples) = try wav.withUnsafeBytes { bytes in
                func tag(_ offset: Int) -> String { String(decoding: bytes[offset..<(offset + 4)], as: UTF8.self) }
                func word(_ offset: Int) -> UInt16 { bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self).littleEndian }
                func size(_ offset: Int) -> Int { Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian) }

                guard bytes.count >= 44, tag(0) == "RIFF", size(4) == bytes.count - 8, tag(8) == "WAVE" else {
                    throw DSHVoiceNoteError.unsupportedWAV
                }
                var rate: Int?
                var audio: Range<Int>?
                var offset = 12
                var chunks = 0
                while offset <= bytes.count - 8 {
                    chunks += 1
                    let length = size(offset + 4)
                    let start = offset + 8
                    guard chunks <= 128, length <= bytes.count - start else { throw DSHVoiceNoteError.unsupportedWAV }
                    switch tag(offset) {
                    case "fmt ":
                        guard rate == nil, length >= 16, word(start) == 1, word(start + 2) == 1,
                              word(start + 12) == 2, word(start + 14) == 16 else { throw DSHVoiceNoteError.unsupportedWAV }
                        let value = size(start + 4)
                        guard sampleRates.contains(value), size(start + 8) == value * 2 else { throw DSHVoiceNoteError.unsupportedWAV }
                        rate = value
                    case "data":
                        guard audio == nil, length > 0, length.isMultiple(of: 2) else { throw DSHVoiceNoteError.unsupportedWAV }
                        audio = start..<(start + length)
                    default: break
                    }
                    offset = start + length + (length & 1)
                }
                guard offset == bytes.count, let rate, let audio else { throw DSHVoiceNoteError.unsupportedWAV }
                guard audio.count / 2 <= rate * Int(maximumDuration) else { throw DSHVoiceNoteError.recordingTooLong }
                return (rate, Data(bytes[audio]))
            }
        }

        var canonicalWAV: Data {
            var output = Data("RIFF".utf8)
            output.appendLittleEndian(UInt32(samples.count + 36))
            output.append(contentsOf: "WAVEfmt ".utf8)
            output.appendLittleEndian(UInt32(16))
            output.appendLittleEndian(UInt16(1))
            output.appendLittleEndian(UInt16(1))
            output.appendLittleEndian(UInt32(sampleRate))
            output.appendLittleEndian(UInt32(sampleRate * 2))
            output.appendLittleEndian(UInt16(2))
            output.appendLittleEndian(UInt16(16))
            output.append(contentsOf: "data".utf8)
            output.appendLittleEndian(UInt32(samples.count))
            output.append(samples)
            return output
        }
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var bytes = value.littleEndian
        Swift.withUnsafeBytes(of: &bytes) { append(contentsOf: $0) }
    }
}
