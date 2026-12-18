import CryptoKit
import Darwin
import DSHLibGit2
import DSHRuntime
import Foundation

/// A three-way merge of workspace text files that publishes a new regular file.
public struct DSHNativeGitFileMerge: Sendable {
    public struct Request: Equatable, Sendable {
        public let basePath: String
        public let currentPath: String
        public let incomingPath: String
        public let destinationPath: String

        public init(basePath: String, currentPath: String, incomingPath: String, destinationPath: String) throws {
            guard [basePath, currentPath, incomingPath, destinationPath].allSatisfy(Self.validPath),
                  ![basePath, currentPath, incomingPath].contains(destinationPath) else {
                throw Failure.invalidPath
            }
            self.basePath = basePath
            self.currentPath = currentPath
            self.incomingPath = incomingPath
            self.destinationPath = destinationPath
        }

        fileprivate var sources: [String] { [basePath, currentPath, incomingPath] }

        private static func validPath(_ path: String) -> Bool {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard !path.isEmpty, path.utf8.count <= 512, parts.count <= 20,
                  !path.contains("\\"), path.unicodeScalars.allSatisfy({
                      !CharacterSet.controlCharacters.contains($0)
                  }) else { return false }
            return parts.allSatisfy { part in
                !part.isEmpty && part.utf8.count <= 255 && part != "." && part != ".." &&
                    part.lowercased() != ".git" && !part.hasPrefix(".dsh-write-")
            }
        }
    }

    public struct Input: Equatable, Sendable {
        public let path: String
        public let sha256: String
        public let bytes: Int
    }

    public struct Preview: Equatable, Sendable {
        public let request: Request
        public let inputs: [Input]
        public let resultPreview: String
        public let resultPreviewIsPartial: Bool
        public let resultSHA256: String
        public let resultBytes: Int
    }

    public struct Receipt: Equatable, Sendable {
        public let path: String
        public let sha256: String
        public let bytes: Int
    }

    public enum Failure: Error, Equatable, LocalizedError, Sendable {
        case invalidPath
        case inputTooLarge
        case unsupportedInput
        case conflict
        case inputsChanged
        case destinationExists
        case native(Int32)

        public var errorDescription: String? {
            switch self {
            case .invalidPath: return "Use regular workspace files and a different, new output path."
            case .inputTooLarge: return "This file merge exceeds its size or line limit."
            case .unsupportedInput: return "File merge requires UTF-8 text without NUL bytes."
            case .conflict: return "The file versions conflict. No file was saved."
            case .inputsChanged: return "A source file changed during review. Review the updated merge to continue."
            case .destinationExists: return "A file already uses the output path. Choose a new path."
            case .native(let status): return "Native Git could not merge the files (libgit2 \(status))."
            }
        }
    }

    public typealias Confirmation = @MainActor @Sendable (Preview) async throws -> Bool
    public static let toolName = "host_native_git_file_merge"
    private static let inputLimit = 512 * 1024
    private static let outputLimit = 3 * inputLimit
    private static let newlineLimit = 12_000
    private static let previewLimit = 4096
    private let workspace: DSHWorkspace

    public init(workspace: DSHWorkspace) { self.workspace = workspace }

    /// Computes the merge and obtains confirmation before exclusively creating the destination.
    public func merge(_ request: Request, confirm: @escaping Confirmation) async throws -> Receipt? {
        let sources: [Data]
        do {
            sources = try await readInputs(request)
        } catch DSHWorkspaceError.fileTooLarge {
            throw Failure.inputTooLarge
        }
        try Task.checkCancellation()
        let result = try Self.combine(sources[0], sources[1], sources[2])
        let checksums = zip(request.sources, sources).map { path, data in
            Input(path: path, sha256: Self.hash(data), bytes: data.count)
        }
        let preview = Preview(request: request, inputs: checksums,
                              resultPreview: String(decoding: result.prefix(Self.previewLimit), as: UTF8.self),
                              resultPreviewIsPartial: result.count > Self.previewLimit,
                              resultSHA256: Self.hash(result), resultBytes: result.count)
        try Task.checkCancellation()
        guard try await confirm(preview) else { return nil }
        try Task.checkCancellation()
        do {
            guard try await readInputs(request) == sources else { throw Failure.inputsChanged }
        } catch is DSHWorkspaceError {
            throw Failure.inputsChanged
        }
        do {
            try await workspace.write(result, to: request.destinationPath, replaceExisting: false)
        } catch DSHWorkspaceError.fileSystem(EEXIST) {
            throw Failure.destinationExists
        }
        return Receipt(path: request.destinationPath, sha256: preview.resultSHA256, bytes: preview.resultBytes)
    }

    public func hostTool(confirm: @escaping Confirmation) -> DSHHostTool {
        let keys = ["basePath", "currentPath", "incomingPath", "destinationPath"]
        return DSHHostTool(name: Self.toolName,
                           description: "Three-way merge three UTF-8 workspace files and save a new file after host review. " +
                               "Choose an unused output path.",
                           parameters: ["type": .string("object"), "required": .array(keys.map(DSHValue.string)),
                                        "additionalProperties": .bool(false),
                                        "properties": .object(Dictionary(uniqueKeysWithValues: keys.map {
                                            ($0, .object(["type": .string("string")]))
                                        }))]) { input in
            do {
                guard let values = input.object, values.count == keys.count,
                      let base = values["basePath"]?.string, let current = values["currentPath"]?.string,
                      let incoming = values["incomingPath"]?.string, let output = values["destinationPath"]?.string else {
                    throw Failure.invalidPath
                }
                let request = try Request(basePath: base, currentPath: current, incomingPath: incoming, destinationPath: output)
                guard let saved = try await merge(request, confirm: confirm) else {
                    return .init(text: "The user declined saving the merged file.", isError: true)
                }
                let result = try JSONSerialization.data(withJSONObject: ["path": saved.path, "sha256": saved.sha256,
                                                                            "bytes": saved.bytes], options: [.sortedKeys])
                return .init(text: String(decoding: result, as: UTF8.self))
            } catch let error as Failure {
                return .init(text: error.localizedDescription, isError: true)
            } catch let error as DSHWorkspaceError {
                return .init(text: error.localizedDescription, isError: true)
            }
        }
    }

    private func readInputs(_ request: Request) async throws -> [Data] {
        var sources = [Data]()
        for path in request.sources {
            let bytes = try await workspace.read(path, maxBytes: Self.inputLimit)
            sources.append(bytes)
        }
        return sources
    }

    private static func combine(_ base: Data, _ current: Data, _ incoming: Data) throws -> Data {
        for file in [base, current, incoming] {
            guard !file.contains(0), String(data: file, encoding: .utf8) != nil else { throw Failure.unsupportedInput }
            guard file.lazy.filter({ $0 == 0x0A }).count < newlineLimit else { throw Failure.inputTooLarge }
        }
        let initialized = git_libgit2_init()
        guard initialized >= 0 else { throw Failure.native(initialized) }
        defer { git_libgit2_shutdown() }
        var result = git_merge_file_result()
        defer { git_merge_file_result_free(&result) }
        let status = base.withUnsafeBytes { baseBytes in
            current.withUnsafeBytes { currentBytes in
                incoming.withUnsafeBytes { incomingBytes in
                    var baseInput = nativeInput(baseBytes)
                    var currentInput = nativeInput(currentBytes)
                    var incomingInput = nativeInput(incomingBytes)
                    return git_merge_file(&result, &baseInput, &currentInput, &incomingInput, nil)
                }
            }
        }
        guard status == 0 else { throw Failure.native(status) }
        guard result.automergeable != 0 else { throw Failure.conflict }
        guard result.len <= outputLimit else { throw Failure.inputTooLarge }
        if result.len == 0 { return Data() }
        guard let bytes = result.ptr else { throw Failure.native(-1) }
        return Data(bytes: bytes, count: result.len)
    }

    private static func nativeInput(_ bytes: UnsafeRawBufferPointer) -> git_merge_file_input {
        git_merge_file_input(version: UInt32(GIT_MERGE_FILE_INPUT_VERSION),
                             ptr: bytes.baseAddress?.assumingMemoryBound(to: CChar.self), size: bytes.count,
                             path: nil, mode: 0)
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
