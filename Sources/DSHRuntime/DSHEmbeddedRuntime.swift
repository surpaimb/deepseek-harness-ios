import Foundation
import Darwin

public enum DSHLaunchError: Error, LocalizedError, Sendable {
    case missingEngine
    case engineExited(Int32)
    case startupTimedOut
    case incompatibleProtocol(Int)
    case alreadyStarted
    case incompatibleMode
    case scopeAlreadyActive
    case scopeClosed
    case scopeTeardownFailed
    #if os(macOS)
    case missingNodeExecutable
    #endif

    public var errorDescription: String? {
        switch self {
        case .missingEngine: return "The app bundle is missing the DSH engine entry point."
        case .engineExited(let code): return "The embedded Node engine exited (\(code))."
        case .startupTimedOut: return "The embedded Node engine did not start in time."
        case .incompatibleProtocol(let version): return "The embedded engine speaks protocol \(version)."
        case .alreadyStarted: return "An embedded Node engine is already owned by this app process."
        case .incompatibleMode: return "The embedded runtime is running in a different account mode."
        case .scopeAlreadyActive: return "Close the active account scope before opening another."
        case .scopeClosed: return "The account scope was closed."
        case .scopeTeardownFailed: return "The previous account could not be closed. Restart the app to use local DSH."
        #if os(macOS)
        case .missingNodeExecutable: return "The configured macOS Node.js executable is unavailable."
        #endif
        }
    }
}

public struct DSHRuntimeScope: Sendable {
    public let id: String
    public let workspace: URL
    public let model: DSHModelConfiguration
    public let tools: [DSHHostTool]
    public let acpMCPEndpoints: [URL]
    public let enableTimeline: Bool

    public init(
        id: String, workspace: URL, model: DSHModelConfiguration,
        tools: [DSHHostTool] = [], acpMCPEndpoints: [URL] = [], enableTimeline: Bool = false
    ) {
        self.id = id
        self.workspace = workspace
        self.model = model
        self.tools = tools
        self.acpMCPEndpoints = acpMCPEndpoints
        self.enableTimeline = enableTimeline
    }
}

public enum DSHEmbeddedNodeProfile: Sendable {
    /// The project's standard Node.js 24.23.0 runtime.
    case projectDefault
    /// An opt-in host build linked against the official Digidem iOS NodeMobile 24.20.0-0 framework.
    case digidem24_20_0
}

/// Starts the shared engine in an embedded Node environment or a host-owned macOS process.
@MainActor
public final class DSHEmbeddedRuntime {
    public typealias NodeEntryPoint = @Sendable (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32

    private enum Backend {
        case embedded(DSHEmbeddedNodeProfile, NodeEntryPoint)
        #if os(macOS)
        case process(URL)
        #endif
    }

    public let engineScript: URL
    public let dataDirectory: URL
    private let backend: Backend
    #if os(macOS)
    private var nodeProcess: DSHMacOSNodeProcess?
    #endif
    private var startup: Task<DSHClient, Error>?
    private var scopedStartup = false
    private var leaseID: String?
    private var scopeOpening: Task<DSHClient, Error>?
    private var scopeClosing: Task<Void, Error>?
    private static var nodeStarted = false

    public convenience init(engineScript: URL, dataDirectory: URL, nodeEntry: @escaping NodeEntryPoint) {
        self.init(engineScript: engineScript, dataDirectory: dataDirectory, nodeProfile: .projectDefault, nodeEntry: nodeEntry)
    }

    public init(engineScript: URL, dataDirectory: URL, nodeProfile: DSHEmbeddedNodeProfile, nodeEntry: @escaping NodeEntryPoint) {
        self.engineScript = engineScript
        self.dataDirectory = dataDirectory
        self.backend = .embedded(nodeProfile, nodeEntry)
    }

    #if os(macOS)
    /// Use an installed Node.js 24.23.0 executable with the same Engine used by the embedded runtime.
    public init(engineScript: URL, dataDirectory: URL, nodeExecutable: URL) {
        self.engineScript = engineScript
        self.dataDirectory = dataDirectory
        self.backend = .process(nodeExecutable)
    }
    #endif

    public func start() async throws -> DSHClient {
        try await boot(scoped: false)
    }

    /// Opens an account-specific runtime. Provide a private workspace per account.
    public func activateScope(_ scope: DSHRuntimeScope) async throws -> DSHClient {
        try Task.checkCancellation()
        guard leaseID == nil else { throw DSHLaunchError.scopeAlreadyActive }
        let lease = UUID().uuidString.lowercased()
        leaseID = lease
        let opening = Task {
            let control = try await boot(scoped: true)
            guard scopeClosing == nil else { throw DSHLaunchError.scopeClosed }
            let params = DSHClient.initializationParameters(
                workspace: scope.workspace, model: scope.model, tools: scope.tools,
                acpMCPEndpoints: scope.acpMCPEndpoints, enableTimeline: scope.enableTimeline
            )
            let reply = try await control.call("runtime/scope/open", params: [
                "scopeId": .string(scope.id), "leaseId": .string(lease), "configuration": .object(params),
            ])
            guard let token = reply["token"]?.string else { throw DSHTransportError.unexpectedResponse }
            return try control.scopedClient(token: token)
        }
        scopeOpening = opening
        do {
            let client: DSHClient
            #if os(macOS)
            if case .process = backend {
                client = try await withTaskCancellationHandler {
                    try await opening.value
                } onCancel: { opening.cancel() }
            } else {
                client = try await opening.value
            }
            #else
            client = try await opening.value
            #endif
            try Task.checkCancellation()
            guard leaseID == lease, scopeClosing == nil else { throw DSHLaunchError.scopeClosed }
            return client
        } catch {
            if leaseID == lease { try? await closeScope() }
            throw error
        }
    }

    /// Revokes all clients and waits for the current account's work to drain before reuse.
    public func closeScope() async throws {
        if let scopeClosing { return try await scopeClosing.value }
        guard let leaseID else { return }
        let opening = scopeOpening
        let closing = Task {
            defer { scopeClosing = nil }
            _ = await opening?.result
            if scopedStartup, let control = try? await startup?.value {
                do {
                    try await control.call("runtime/scope/close", params: ["leaseId": .string(leaseID)])
                } catch {
                    throw DSHLaunchError.scopeTeardownFailed
                }
            }
            self.leaseID = nil
            scopeOpening = nil
        }
        scopeClosing = closing
        try await closing.value
    }

    private func boot(scoped: Bool) async throws -> DSHClient {
        if let startup {
            guard scopedStartup == scoped else { throw DSHLaunchError.incompatibleMode }
            return try await awaitStartup(startup)
        }
        if case .embedded = backend {
            guard !Self.nodeStarted else { throw DSHLaunchError.alreadyStarted }
        }

        let files = FileManager.default
        guard engineScript.isFileURL, files.isReadableFile(atPath: engineScript.path) else {
            throw DSHLaunchError.missingEngine
        }
        try files.createDirectory(at: dataDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let startupDirectory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: startupDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let ready = startupDirectory.appendingPathComponent("ready.json")
        let token = UUID().uuidString + UUID().uuidString
        let exit = NodeExit()
        let nodeArguments = ["--max-old-space-size=256", engineScript.path, ready.path]
        let scopeArguments = [dataDirectory.path] + (scoped ? ["scoped"] : [])
        switch backend {
        case .embedded(let profile, let entry):
            let argv = ["node"] + nodeArguments + [token] + scopeArguments
                + (profile == .digidem24_20_0 ? ["digidem-24.20.0-0"] : [])
            Self.launchEmbeddedNode(argv: argv, entry: entry, exit: exit)
            Self.nodeStarted = true
        #if os(macOS)
        case .process(let executable):
            do {
                try Task.checkCancellation()
                nodeProcess = try DSHMacOSNodeProcess(
                    executable: executable, arguments: nodeArguments + ["macos-parent-pipe"] + scopeArguments,
                    token: token, exit: exit
                )
            } catch {
                try? files.removeItem(at: startupDirectory)
                throw error
            }
        #endif
        }

        let boot = Task<DSHClient, Error> {
            defer { try? files.removeItem(at: startupDirectory) }
            let deadline = ProcessInfo.processInfo.systemUptime + 45
            repeat {
                try Task.checkCancellation()
                if let code = exit.code { throw DSHLaunchError.engineExited(code) }
                if files.fileExists(atPath: ready.path) {
                    let descriptor = try JSONDecoder().decode(ReadyDescriptor.self, from: Data(contentsOf: ready))
                    guard descriptor.protocolVersion == 1 else {
                        throw DSHLaunchError.incompatibleProtocol(descriptor.protocolVersion)
                    }
                    return try DSHClient(port: descriptor.port, token: token)
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            } while ProcessInfo.processInfo.systemUptime < deadline
            throw DSHLaunchError.startupTimedOut
        }
        scopedStartup = scoped
        startup = boot
        return try await awaitStartup(boot)
    }

    private func awaitStartup(_ task: Task<DSHClient, Error>) async throws -> DSHClient {
        #if os(macOS)
        if let process = nodeProcess {
            do {
                let client = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: { task.cancel() }
                try Task.checkCancellation()
                if let code = process.exit.code { throw DSHLaunchError.engineExited(code) }
                return client
            } catch {
                if case .failure = await task.result, nodeProcess === process {
                    process.stop()
                    nodeProcess = nil
                    startup = nil
                }
                throw error
            }
        }
        #endif
        return try await task.value
    }

    private static func launchEmbeddedNode(argv: [String], entry: @escaping NodeEntryPoint, exit: NodeExit) {
        let thread = Thread {
            // libuv can use the contiguous argv area for the process title.
            let strings = argv.map { Array($0.utf8CString) }
            var bytes = strings.flatMap { $0 }
            let status = bytes.withUnsafeMutableBufferPointer { storage in
                let base = storage.baseAddress!
                var offset = 0
                var arguments: [UnsafeMutablePointer<CChar>?] = []
                for string in strings {
                    arguments.append(base.advanced(by: offset))
                    offset += string.count
                }
                arguments.append(nil)
                return arguments.withUnsafeMutableBufferPointer { pointers in
                    entry(Int32(strings.count), pointers.baseAddress!)
                }
            }
            exit.record(status)
        }
        thread.name = "DeepSeek Harness"
        thread.qualityOfService = .userInitiated
        thread.stackSize = 8 * 1024 * 1024
        thread.start()
    }
}

private struct ReadyDescriptor: Decodable {
    let port: Int
    let protocolVersion: Int
}

private final class NodeExit: @unchecked Sendable {
    private let lock = NSLock()
    private var status: Int32?

    var code: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return status
    }

    func record(_ value: Int32) {
        lock.lock()
        defer { lock.unlock() }
        status = value
    }
}

#if os(macOS)
private final class DSHMacOSNodeProcess {
    private let process: Process
    private let input: FileHandle
    let exit: NodeExit

    init(executable: URL, arguments: [String], token: String, exit: NodeExit) throws {
        guard executable.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw DSHLaunchError.missingNodeExecutable
        }

        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETFD, FD_CLOEXEC) != -1,
              fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let inherited = ProcessInfo.processInfo.environment
        let environmentKeys = ["HOME", "LANG", "LC_ALL", "PATH", "TMPDIR"]
        process.environment = Dictionary(uniqueKeysWithValues: environmentKeys.compactMap { key in
            inherited[key].map { (key, $0) }
        })
        process.terminationHandler = { terminated in exit.record(terminated.terminationStatus) }
        self.process = process
        self.input = writer
        self.exit = exit
        try process.run()
        do {
            try writer.write(contentsOf: Data((token + "\n").utf8))
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        try? input.close()
        if process.isRunning { process.terminate() }
    }

    deinit { stop() }
}
#endif
