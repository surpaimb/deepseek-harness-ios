import CryptoKit
import DSHRuntime
import Foundation
import UniformTypeIdentifiers

/// Holds grants for explicitly imported, unchanged files in each workspace for this app launch.
actor VerificationNativeMediaTools {
    struct Selection: Identifiable, Sendable {
        enum Kind: Sendable { case text, media }

        var id: String { path }
        let path: String
        let kind: Kind
        let digest: SHA256.Digest
    }

    enum SelectionError: LocalizedError {
        case unsupportedFile, tooManyFiles, changedFile, importInProgress

        var errorDescription: String? {
            switch self {
            case .unsupportedFile: return "请选择文本、JSON、音频或视频文件。"
            case .tooManyFiles: return "请先移除已有文件授权。"
            case .changedFile: return "文件已更改或授权已撤销。请重新选择。"
            case .importInProgress: return "正在导入文件。"
            }
        }
    }

    private enum PythonOperation: String, CaseIterable { case textStats, jsonSummary }
    private static let textLimit = 32 * 1024
    private let ffmpeg = DSHMediaProcessor()
    private var grants: [URL: [String: Selection]] = [:]
    private var scripts: [URL: DSHWorkspacePython] = [:]
    private var importing = false

    nonisolated func tools(workspace: DSHWorkspace) -> [DSHHostTool] {
        let media = DSHMediaWorkspaceTool(workspace: workspace, processor: ffmpeg) { path in
            try await self.selectedBytes(path, kind: .media, workspace: workspace)
        }
        var tools = [Self.pythonTool(self, workspace: workspace), media.tool, media.commandTool]
        if let packages = pythonPackages(workspace: workspace) { tools.append(packages.idnaTool()) }
        tools.append(DSHWorkspacePython.selectedScriptTool(installedWheels: {
            try await self.workspacePythonWheels(workspace: workspace)
        }) { await self.script(workspace: workspace) })
        return tools
    }

    func script(workspace: DSHWorkspace) -> DSHWorkspacePython? { scripts[workspace.rootURL] }

    func approveScript(_ script: DSHWorkspacePython, workspace: DSHWorkspace) {
        scripts[workspace.rootURL] = script
    }

    nonisolated func pythonPackages(workspace: DSHWorkspace) -> DSHOfflinePythonPackages? {
        guard DSHOfflinePythonPackages.isShipped else { return nil }
        return try? DSHOfflinePythonPackages(accountID: "verification", workspaceID: workspace.rootURL.lastPathComponent)
    }

    nonisolated func workspacePythonWheels(workspace: DSHWorkspace) async throws -> [String: Data] {
        try await pythonPackages(workspace: workspace)?.workspaceWheels() ?? [:]
    }

    func importFile(from source: URL, workspace: DSHWorkspace) async throws -> Selection {
        let type = UTType(filenameExtension: source.pathExtension)
        let kind: Selection.Kind
        let limit: Int
        switch type {
        case let type? where type.conforms(to: .audio) || type.conforms(to: .movie):
            kind = .media
            limit = DSHMediaWorkspaceTool.inputLimit
        case let type? where type.conforms(to: .text) || type.conforms(to: .json):
            kind = .text
            limit = Self.textLimit
        default: throw SelectionError.unsupportedFile
        }
        guard !importing else { throw SelectionError.importInProgress }
        importing = true
        defer { importing = false }
        guard (grants[workspace.rootURL]?.count ?? 0) < 64 else { throw SelectionError.tooManyFiles }
        let data = try await workspace.readSelectedFile(source, maxBytes: limit)
        if kind == .text, String(data: data, encoding: .utf8) == nil { throw SelectionError.unsupportedFile }
        try Task.checkCancellation()
        let directory = "attachments/\(UUID().uuidString)"
        let path = "\(directory)/\(source.lastPathComponent)"
        try await workspace.createDirectory(directory)
        try await workspace.write(data, to: path)
        let selection = Selection(path: path, kind: kind, digest: SHA256.hash(data: data))
        grants[workspace.rootURL, default: [:]][path] = selection
        return selection
    }

    func selections(workspace: DSHWorkspace) -> [Selection] {
        grants[workspace.rootURL]?.values.sorted { $0.path < $1.path } ?? []
    }

    func revoke(_ path: String, workspace: DSHWorkspace) {
        grants[workspace.rootURL]?.removeValue(forKey: path)
    }

    private func selectedBytes(_ path: String, kind: Selection.Kind, workspace: DSHWorkspace) async throws -> Data? {
        guard let grant = grants[workspace.rootURL]?[path], grant.kind == kind else { return nil }
        let limit = kind == .media ? DSHMediaWorkspaceTool.inputLimit : Self.textLimit
        let bytes = try await workspace.read(path, maxBytes: limit)
        guard grant.digest == SHA256.hash(data: bytes), grants[workspace.rootURL]?[path]?.digest == grant.digest else {
            throw SelectionError.changedFile
        }
        return bytes
    }

    private static func pythonTool(_ selection: VerificationNativeMediaTools, workspace: DSHWorkspace) -> DSHHostTool {
        DSHHostTool(
            name: "host_workspace_python",
            description: "Summarize a selected UTF-8 text or JSON file using the bundled CPython interpreter.",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "path": .object(["type": .string("string")]),
                    "operation": .object(["type": .string("string"), "enum": .array(
                        PythonOperation.allCases.map { .string($0.rawValue) }
                    )]),
                ]),
                "required": .array([.string("path"), .string("operation")]),
                "additionalProperties": .bool(false),
            ]
        ) { input in
            guard input.object?.count == 2, let path = input["path"]?.string,
                  let operation = input["operation"]?.string.flatMap(PythonOperation.init(rawValue:)),
                  let bytes = try await selection.selectedBytes(path, kind: .text, workspace: workspace),
                  let text = String(data: bytes, encoding: .utf8) else {
                return .init(text: "Select a UTF-8 workspace text file and a supported operation.", isError: true)
            }
            let result = try await DSHBundledPython(module: "dsh_workspace_text").run(
                input: text, arguments: [operation.rawValue]
            )
            guard result.status == .exited, result.exitCode == 0, !result.stdoutTruncated else {
                let message = result.stderr.isEmpty ? "CPython could not summarize this file (\(result.status.rawValue))." : result.stderr
                return .init(text: message, isError: true)
            }
            return .init(text: result.stdout)
        }
    }
}
