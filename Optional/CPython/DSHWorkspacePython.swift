import DSHRuntime
import Foundation
import WebKit

/// Runs a user-selected UTF-8 Python source snapshot in an offline CPython WebAssembly worker.
public struct DSHWorkspacePython: Sendable {
    /// Returns the host-reviewed IDNA wheel only while it is installed for the current workspace.
    public typealias IDNAWheelProvider = @Sendable () async throws -> Data?
    /// Returns a bounded wheel snapshot for each reviewed, installed package in the current scope.
    public typealias InstalledWheelProvider = @Sendable () async throws -> [String: Data]

    public enum PythonError: Error, LocalizedError {
        case invalidScript, invalidInput, missingRuntime, invalidDependency

        public var errorDescription: String? {
            switch self {
            case .invalidScript: "Select a UTF-8 .py source file of at most 64 KiB."
            case .invalidInput: "Python accepts up to 32 KiB of input, sixteen short arguments, and a 0.2–30 second deadline."
            case .missingRuntime: "This host has not bundled the offline Python workspace runtime."
            case .invalidDependency: "The supplied offline Python dependencies are invalid or exceed their size limits."
            }
        }
    }

    public struct Result: Codable, Sendable {
        public enum Status: String, Codable, Sendable { case exited, timedOut, busy, failed }
        public let status: Status
        public let exitCode: Int?
        public let stdout: String
        public let stderr: String
        public let stdoutTruncated: Bool
        public let stderrTruncated: Bool

        fileprivate init(_ status: Status, exitCode: Int? = nil, stdout: String = "", stderr: String = "",
                         stdoutTruncated: Bool = false, stderrTruncated: Bool = false) {
            self.status = status
            self.exitCode = exitCode
            self.stdout = stdout
            self.stderr = stderr
            self.stdoutTruncated = stdoutTruncated
            self.stderrTruncated = stderrTruncated
        }
    }

    public let path: String
    public let filename: String
    private let source: String
    @MainActor private static var running = false

    public var previewSource: String { source }

    /// Call in response to an explicit host selection. Edits require selecting a new snapshot.
    public static func select(_ path: String, in workspace: DSHWorkspace) async throws -> Self {
        guard path.hasSuffix(".py") else { throw PythonError.invalidScript }
        let bytes = try await workspace.read(path, maxBytes: 65_536)
        let source = try decodeSource(bytes)
        return Self(path: path, filename: (path as NSString).lastPathComponent, source: source)
    }

    /// Reads a document picked by the user and publishes a new validated, workspace-private copy.
    public static func importFile(from url: URL, into workspace: DSHWorkspace) async throws -> Self {
        guard url.pathExtension.lowercased() == "py" else { throw PythonError.invalidScript }
        let bytes = try await workspace.readSelectedFile(url, maxBytes: 65_536)
        let source = try decodeSource(bytes)
        let path = "python-scripts/\(UUID().uuidString.lowercased()).py"
        try Task.checkCancellation()
        try await workspace.createDirectory("python-scripts")
        try await workspace.write(bytes, to: path)
        return Self(path: path, filename: url.lastPathComponent, source: source)
    }

    private static func decodeSource(_ bytes: Data) throws -> String {
        guard !bytes.isEmpty, let source = String(data: bytes, encoding: .utf8), !source.contains("\0") else {
            throw PythonError.invalidScript
        }
        return source
    }

    /// The guest sees the source, stdin, and these arguments. The host workspace is never mounted.
    @MainActor
    public func run(stdin: String = "", arguments: [String] = [], timeout: TimeInterval = 12,
                    bundle: Bundle = .main, installedIDNAWheel: IDNAWheelProvider? = nil,
                    installedWheels: InstalledWheelProvider? = nil) async throws -> Result {
        try Task.checkCancellation()
        guard stdin.utf8.count <= 32768, arguments.count <= 16,
              arguments.allSatisfy({ $0.utf8.count <= 256 && !$0.contains("\0") }),
              timeout.isFinite, (0.2...30).contains(timeout) else { throw PythonError.invalidInput }
        guard !Self.running else { return .init(.busy) }
        guard let resources = bundle.resourceURL?.appendingPathComponent("WorkspacePython", isDirectory: true) else {
            throw PythonError.missingRuntime
        }
        Self.running = true
        defer { Self.running = false }
        var wheels = try await installedWheels?() ?? [:]
        if let idna = try await installedIDNAWheel?() {
            guard wheels.updateValue(idna, forKey: "idna") == nil else { throw PythonError.invalidDependency }
        }
        guard wheels.count <= 8, wheels.allSatisfy({ key, bytes in
            key.range(of: #"^[a-z][a-z0-9_-]{0,31}$"#, options: .regularExpression) == key.startIndex..<key.endIndex &&
                (1...128 * 1024).contains(bytes.count)
        }), wheels.values.reduce(0, { $0 + $1.count }) <= 512 * 1024 else { throw PythonError.invalidDependency }
        let assets = try await Task.detached(priority: .utility) { try PythonAssets(directory: resources) }.value
        try Task.checkCancellation()
        let job = PythonWorker(assets: assets, source: source, stdin: stdin, arguments: arguments, timeout: timeout, wheels: wheels)
        let result = try await job.run()
        try Task.checkCancellation()
        return result
    }

    /// Only the bound source snapshot is exposed to the model. Register with the DSH approval dispatcher.
    public func tool(arguments: [String] = [], timeout: TimeInterval = 12,
                     installedIDNAWheel: IDNAWheelProvider? = nil, installedWheels: InstalledWheelProvider? = nil) -> DSHHostTool {
        DSHHostTool(name: "host_workspace_python",
                    description: "Run the user-selected Python script offline with UTF-8 stdin. The script can return text but has no workspace file access.",
                    parameters: [
                        "type": .string("object"),
                        "properties": .object(["stdin": .object(["type": .string("string")])]),
                        "required": .array([.string("stdin")]),
                        "additionalProperties": .bool(false),
                    ]) { request in
            guard request.object?.count == 1, let stdin = request["stdin"]?.string else {
                return DSHHostToolResult(text: "Provide a string in stdin.", isError: true)
            }
            return try await toolResult(stdin: stdin, arguments: arguments, timeout: timeout,
                                        installedIDNAWheel: installedIDNAWheel, installedWheels: installedWheels)
        }
    }

    /// Resolves the host's current Files import when an approved request executes. Each import has a new workspace path.
    public static func selectedScriptTool(
        installedIDNAWheel: IDNAWheelProvider? = nil,
        installedWheels: InstalledWheelProvider? = nil,
        resolve: @escaping @MainActor @Sendable () async -> Self?
    ) -> DSHHostTool {
        DSHHostTool(name: "host_workspace_python_script",
                    description: "Run the user-selected workspace Python script offline. Supply its exact selected relative path and UTF-8 stdin. The script has no workspace file access.",
                    parameters: [
                        "type": .string("object"),
                        "properties": .object([
                            "path": .object(["type": .string("string")]),
                            "stdin": .object(["type": .string("string")]),
                        ]),
                        "required": .array([.string("path"), .string("stdin")]),
                        "additionalProperties": .bool(false),
                    ]) { request in
            guard request.object?.count == 2, let path = request["path"]?.string, let stdin = request["stdin"]?.string else {
                return DSHHostToolResult(text: "Provide the selected relative path and a stdin string.", isError: true)
            }
            guard let current = await resolve(), current.path == path else {
                return DSHHostToolResult(text: "This script is no longer the current selection. Ask the user to select the script again.", isError: true)
            }
            return try await current.toolResult(stdin: stdin, arguments: [], timeout: 12,
                                                installedIDNAWheel: installedIDNAWheel, installedWheels: installedWheels)
        }
    }

    @MainActor
    private func toolResult(stdin: String, arguments: [String], timeout: TimeInterval,
                            installedIDNAWheel: IDNAWheelProvider?, installedWheels: InstalledWheelProvider?) async throws -> DSHHostToolResult {
        let result = try await run(stdin: stdin, arguments: arguments, timeout: timeout,
                                   installedIDNAWheel: installedIDNAWheel, installedWheels: installedWheels)
        let text = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        return DSHHostToolResult(text: text, isError: result.status != .exited || result.exitCode != 0)
    }
}

private struct PythonAssets: Sendable {
    let page: String
    let lock: String
    let binary: [String: String]

    init(directory: URL) throws {
        func read(_ name: String, limit: Int) throws -> Data {
            let url = directory.appendingPathComponent(name)
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  (1...limit).contains(size) else { throw DSHWorkspacePython.PythonError.missingRuntime }
            return try Data(contentsOf: url, options: .mappedIfSafe)
        }
        page = String(decoding: try read("workspace-python.html", limit: 16_384), as: UTF8.self)
        lock = String(decoding: try read("pyodide-lock.json", limit: 16_384), as: UTF8.self)
        binary = [
            "worker": try read("workspace-python-worker.mjs", limit: 16_384).base64EncodedString(),
            "loader": try read("pyodide.mjs", limit: 65_536).base64EncodedString(),
            "module": try read("pyodide.asm.mjs", limit: 2_097_152).base64EncodedString(),
            "stdlib": try read("python_stdlib.zip", limit: 4_194_304).base64EncodedString(),
            "wasm": try read("pyodide.asm.wasm", limit: 12_582_912).base64EncodedString(),
        ]
    }
}

@MainActor
private final class PythonWorker: NSObject, WKNavigationDelegate {
    private let assets: PythonAssets
    private let payload: [String: Any]
    private let timeout: TimeInterval
    private var view: WKWebView?
    private var completion: CheckedContinuation<DSHWorkspacePython.Result, any Error>?
    private var timer: Task<Void, Never>?
    private var started = false

    init(assets: PythonAssets, source: String, stdin: String, arguments: [String], timeout: TimeInterval, wheels: [String: Data]) {
        self.assets = assets
        self.timeout = timeout
        var payload: [String: Any] = assets.binary
        payload["lock"] = assets.lock
        payload["source"] = source
        payload["stdin"] = stdin
        payload["arguments"] = arguments
        payload["milliseconds"] = Int(timeout * 1000)
        payload["wheels"] = wheels.mapValues { $0.base64EncodedString() }
        self.payload = payload
    }

    func run() async throws -> DSHWorkspacePython.Result {
        // Independently block external URL loads at WebKit's request layer in addition to the page CSP.
        guard let rules = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "org.dshruntime.workspace-python.offline",
            encodedContentRuleList: #"""
            [
              {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^blob:"},"action":{"type":"ignore-previous-rules"}},
              {"trigger":{"url-filter":"^about:blank$"},"action":{"type":"ignore-previous-rules"}}
            ]
            """#
        ) else { return .init(.failed) }
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                completion = continuation
                let configuration = WKWebViewConfiguration()
                configuration.websiteDataStore = .nonPersistent()
                configuration.userContentController.add(rules)
                let view = WKWebView(frame: .zero, configuration: configuration)
                self.view = view
                view.navigationDelegate = self
                timer = Task { [weak self, timeout] in
                    do { try await Task.sleep(for: .seconds(timeout)) }
                    catch { return }
                    self?.finish(.success(.init(.timedOut)))
                }
                view.loadHTMLString(assets.page, baseURL: nil)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(.failure(CancellationError())) }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        !started && action.targetFrame?.isMainFrame == true && action.request.url?.absoluteString == "about:blank" ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard completion != nil, !started else { return }
        started = true
        webView.callAsyncJavaScript("return await runWorkspacePython(payload)", arguments: ["payload": payload],
                                    in: nil, in: .page) { [weak self] result in
            guard let self else { return }
            switch result {
            case let .success(value): self.finish(.success(Self.decode(value)))
            case .failure: self.finish(.success(.init(.failed)))
            }
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        finish(.success(.init(.failed)))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.success(.init(.failed)))
    }

    private static func decode(_ value: Any) -> DSHWorkspacePython.Result {
        guard let response = value as? [String: Any], let raw = response["status"] as? String,
              let status = DSHWorkspacePython.Result.Status(rawValue: raw) else { return .init(.failed) }
        let exitCode = response["exitCode"] as? Int
        if status == .exited, exitCode.map({ (0...255).contains($0) }) != true { return .init(.failed) }
        let stdout = response["stdout"] as? [String: Any]
        let stderr = response["stderr"] as? [String: Any]
        let output = stdout?["text"] as? String ?? ""
        let errors = stderr?["text"] as? String ?? ""
        guard output.utf8.count <= 8192, errors.utf8.count <= 8192 else { return .init(.failed) }
        return .init(status, exitCode: exitCode, stdout: output, stderr: errors,
                     stdoutTruncated: stdout?["truncated"] as? Bool ?? false,
                     stderrTruncated: stderr?["truncated"] as? Bool ?? false)
    }

    private func finish(_ result: Swift.Result<DSHWorkspacePython.Result, any Error>) {
        guard let completion else { return }
        self.completion = nil
        timer?.cancel()
        timer = nil
        if started { view?.evaluateJavaScript("stopWorkspacePython()", completionHandler: nil) }
        view?.navigationDelegate = nil
        view?.stopLoading()
        view = nil
        completion.resume(with: result)
    }
}
