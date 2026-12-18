import CryptoKit
import DSHRuntime
import Foundation

/// Optional wrapper for iOS hosts that embed Python.framework and PythonResources.
public struct DSHBundledPython: Sendable {
    public struct Result: Codable, Sendable {
        public enum Status: String, Codable, Sendable {
            case exited, timedOut, cancelled, busy, unavailable, moduleUnavailable, invalidInput, failed
        }

        public let status: Status
        public let exitCode: Int?
        public let stdout: String
        public let stderr: String
        public let stdoutTruncated: Bool
        public let stderrTruncated: Bool
    }

    public let module: String

    public init(module: String) {
        self.module = module
    }

    /// Runs one host-selected app resource on a utility worker. Input is UTF-8 data.
    public func run(input: String, arguments: [String] = [], timeout: TimeInterval = 3) async throws -> Result {
        let module = module
        return try await Self.execute { control in
            DSHRunBundledPython(module, input, arguments, timeout, control)
        }
    }

    fileprivate static func execute(_ invocation: @escaping @Sendable (DSHPythonRunControl) -> Data) async throws -> Result {
        let control = Cancellation()
        let reply = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: invocation(control.native))
                }
            }
        } onCancel: {
            control.native.cancel()
        }
        try Task.checkCancellation()
        return try JSONDecoder().decode(Result.self, from: reply)
    }

    /// Binds module, arguments and time limit as host configuration.
    public func tool(
        name: String, description: String, arguments: [String] = [], timeout: TimeInterval = 3
    ) -> DSHHostTool {
        DSHHostTool(name: name, description: description, parameters: [
            "type": .string("object"),
            "properties": .object(["stdin": .object(["type": .string("string")])]),
            "required": .array([.string("stdin")]),
            "additionalProperties": .bool(false),
        ]) { input in
            guard input.object?.count == 1, let stdin = input["stdin"]?.string else {
                return DSHHostToolResult(text: "Provide a string in stdin.", isError: true)
            }
            let result = try await run(input: stdin, arguments: arguments, timeout: timeout)
            let json = try JSONEncoder().encode(result)
            return DSHHostToolResult(
                text: String(decoding: json, as: UTF8.self),
                isError: result.status != .exited || result.exitCode != 0
            )
        }
    }

    // DSHPythonRunControl only exposes its atomic cancellation flag across workers.
    private final class Cancellation: @unchecked Sendable {
        let native = DSHPythonRunControl()
    }
}

/// Offline device wheels in an account and workspace's private App Support storage.
public struct DSHOfflinePythonPackages: Sendable {
    fileprivate struct Wheel: Decodable, Sendable {
        let name: String
        let wheel: String
        let sha256: String
    }

    public struct Package: Decodable, Identifiable, Sendable {
        public let name: String
        public let version: String
        public let license: String
        public let installed: Bool
        public let imported: Bool
        public let verified: Bool
        public var id: String { name }
    }

    public struct SelectedWheel: Sendable {
        public let filename: String
        public var name: String { review.name }
        public var version: String { review.version }
        public var license: String { review.license }
        public var sha256: String { review.sha256 }
        fileprivate let scope: String
        fileprivate let payload: String
        fileprivate let review: WheelReview
    }

    fileprivate struct WheelReview: Decodable, Sendable {
        let name: String
        let version: String
        let license: String
        let sha256: String
    }

    public struct Catalog: Decodable, Sendable {
        public let available: Bool
        public let name: String?
        public let version: String?
        public let license: String?
        public let installed: Bool
        public let pipVersion: String?
        public let pythonVersion: String?
        public let entries: [Package]
        fileprivate let domain: String?
        fileprivate let error: String?
        fileprivate let workspaceWheels: [Wheel]?
        fileprivate let reviewedWheel: WheelReview?

        fileprivate static let unshipped = Self(available: false, name: nil, version: nil, license: nil,
                                                installed: false, pipVersion: nil, pythonVersion: nil, entries: [], domain: nil, error: nil,
                                                workspaceWheels: nil, reviewedWheel: nil)
    }

    public enum Failure: LocalizedError, Sendable {
        case invalidScope
        case unavailable
        case invalidWorkspaceWheel
        case invalidSelectedWheel
        case operationFailed(DSHBundledPython.Result.Status, String)
        case invalidDomain(String)

        public var errorDescription: String? {
            switch self {
            case .invalidScope: return "Choose an account and workspace before using offline Python packages."
            case .unavailable: return "This host does not ship device-side Python packages."
            case .invalidWorkspaceWheel: return "The installed offline Python dependency could not be verified."
            case .invalidSelectedWheel: return "Select a self-contained pure-Python wheel file of at most 128 KiB."
            case .operationFailed(let status, let detail):
                return detail.isEmpty ? "Offline Python returned \(status.rawValue)." : detail
            case .invalidDomain(let reason): return reason
            }
        }
    }

    private let scope: String

    public init(accountID: String, workspaceID: String) throws {
        guard (1...256).contains(accountID.utf8.count), (1...256).contains(workspaceID.utf8.count) else {
            throw Failure.invalidScope
        }
        let scope = try JSONEncoder().encode([accountID, workspaceID])
        self.scope = SHA256.hash(data: scope).map { String(format: "%02x", $0) }.joined()
    }

    public func catalog() async throws -> Catalog {
        guard Self.isShipped else { return .unshipped }
        return try await manage("catalog")
    }

    /// Invoke after showing the packaged dependency and obtaining the user's confirmation.
    @discardableResult
    public func install(_ packageID: String = "idna") async throws -> Catalog { try await manage("install", packageID: packageID) }

    /// Read and review one Files selection without adding it to the package catalog.
    public func reviewWheel(from source: URL, in workspace: DSHWorkspace) async throws -> SelectedWheel {
        let filename = source.lastPathComponent
        guard Self.isWheelFilename(filename) else { throw Failure.invalidSelectedWheel }
        let contents = try await workspace.readSelectedFile(source, maxBytes: 128 * 1024)
        guard !contents.isEmpty else { throw Failure.invalidSelectedWheel }
        let digest = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        let payload = String(decoding: try JSONEncoder().encode([
            "filename": filename, "sha256": digest, "contents": contents.base64EncodedString(),
        ]), as: UTF8.self)
        let result = try await manage("inspect-wheel", input: payload)
        if let error = result.error { throw Failure.operationFailed(.failed, error) }
        guard let review = result.reviewedWheel, review.sha256 == digest else { throw Failure.invalidSelectedWheel }
        return .init(filename: filename, scope: scope, payload: payload, review: review)
    }

    /// Invoke after showing the package identity and SHA-256 and obtaining the user's confirmation.
    @discardableResult
    public func install(_ wheel: SelectedWheel) async throws -> Catalog {
        guard wheel.scope == scope else { throw Failure.invalidScope }
        let result = try await manage("install-wheel", input: wheel.payload)
        if let error = result.error { throw Failure.operationFailed(.failed, error) }
        return result
    }

    /// Invoke after asking the user to confirm removing this scope's local copy.
    @discardableResult
    public func remove(_ packageID: String = "idna") async throws -> Catalog { try await manage("remove", packageID: packageID) }

    /// Snapshots the reviewed wheel after checking this account and workspace's current installation.
    /// The caller may pass these bytes into an isolated Python worker without granting file access.
    public func workspaceIDNAWheel() async throws -> Data? {
        guard Self.isShipped else { return nil }
        let verified = try await manage("workspace-wheel")
        return try readWorkspaceWheels(verified, expecting: verified.installed ? ["idna"] : [])["idna"]
    }

    /// Returns fresh, verified wheel snapshots for this scope's installed entries.
    public func workspaceWheels() async throws -> [String: Data] {
        guard Self.isShipped else { return [:] }
        let verified = try await manage("workspace-wheels")
        return try readWorkspaceWheels(verified, expecting: Set(verified.entries.filter(\.installed).map(\.name)))
    }

    private static func isWheelFilename(_ filename: String) -> Bool {
        filename.range(of: #"^[A-Za-z0-9_.-]{1,180}-py[0-9]+(?:\.py[0-9]+)*-none-any\.whl$"#,
                       options: .regularExpression) == filename.startIndex..<filename.endIndex
    }

    private func readWorkspaceWheels(_ catalog: Catalog, expecting names: Set<String>) throws -> [String: Data] {
        guard let wheels = catalog.workspaceWheels, wheels.count == names.count, Set(wheels.map(\.name)) == names,
              let resources = Bundle.main.resourceURL else { throw Failure.invalidWorkspaceWheel }
        let bundled = resources.appendingPathComponent("PythonResources/OfflinePip/wheels", isDirectory: true)
        let local = URL.applicationSupportDirectory.appendingPathComponent("DSHOfflinePython/\(scope)/local-wheels", isDirectory: true)
        let limit = 128 * 1024
        var result: [String: Data] = [:]
        for wheel in wheels {
            try Task.checkCancellation()
            guard Self.isWheelFilename(wheel.wheel),
                  let entry = catalog.entries.first(where: { $0.name == wheel.name }),
                  wheel.name.range(of: #"^[a-z][a-z0-9_-]{0,31}$"#,
                                   options: .regularExpression) == wheel.name.startIndex..<wheel.name.endIndex else {
                throw Failure.invalidWorkspaceWheel
            }
            let directory = entry.imported ? local.appendingPathComponent("\(entry.name)/source", isDirectory: true) : bundled
            let handle = try FileHandle(forReadingFrom: directory.appendingPathComponent(wheel.wheel))
            defer { try? handle.close() }
            let data = try handle.read(upToCount: limit + 1) ?? Data()
            guard (1...limit).contains(data.count), SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == wheel.sha256 else {
                throw Failure.invalidWorkspaceWheel
            }
            result[wheel.name] = data
        }
        return result
    }

    /// Converts a host-selected domain to its ASCII IDNA representation using the verified local installation.
    public func encodeDomain(_ name: String) async throws -> String {
        let result = try await manage("encode", input: name)
        if let error = result.error { throw Failure.invalidDomain(error) }
        guard let domain = result.domain else { throw DSHTransportError.unexpectedResponse }
        return domain
    }

    /// Allows the model to use an installed package after the normal DSH tool approval.
    /// Installation and removal remain host operations.
    public func idnaTool() -> DSHHostTool {
        DSHHostTool(name: "host_python_idna", description: "Convert one domain to its ASCII IDNA form locally using the installed Python package.", parameters: [
            "type": .string("object"),
            "properties": .object(["domain": .object(["type": .string("string")])]),
            "required": .array([.string("domain")]),
            "additionalProperties": .bool(false),
        ]) { input in
            guard input.object?.count == 1, let name = input["domain"]?.string else {
                return .init(text: "Provide one domain name.", isError: true)
            }
            do { return .init(text: try await encodeDomain(name)) }
            catch Failure.invalidDomain(let reason) { return .init(text: reason, isError: true) }
            catch is Failure { return .init(text: "The local Python package is unavailable.", isError: true) }
        }
    }

    public static var isShipped: Bool {
        guard let resources = Bundle.main.resourceURL else { return false }
        return FileManager.default.fileExists(atPath: resources.appendingPathComponent("PythonResources/OfflinePip/Lock.json").path)
    }

    private func manage(_ operation: String, packageID: String = "idna", input: String = "") async throws -> Catalog {
        guard Self.isShipped else { throw Failure.unavailable }
        let scope = scope
        let result = try await DSHBundledPython.execute { control in
            DSHManageOfflinePythonPackage(operation, scope, packageID, input, 10, control)
        }
        guard result.status == .exited, result.exitCode == 0 else {
            throw Failure.operationFailed(result.status, result.stderr)
        }
        return try JSONDecoder().decode(Catalog.self, from: Data(result.stdout.utf8))
    }
}
