import DSHRuntime
import Foundation
#if os(iOS)
import NodeMobile
#endif

public typealias DSHACPConnection = DSHRuntime.DSHACPConnection
public typealias DSHClient = DSHRuntime.DSHClient
public typealias DSHFeatureSupport = DSHRuntime.DSHFeatureSupport
public typealias DSHSessionReadingState = DSHRuntime.DSHSessionReadingState
public typealias DSHSessionRecoveryState = DSHRuntime.DSHSessionRecoveryState
public typealias DSHSessionPreset = DSHRuntime.DSHSessionPreset
public typealias DSHSessionPresetState = DSHRuntime.DSHSessionPresetState
public typealias DSHSideConversation = DSHRuntime.DSHSideConversation
public typealias DSHTimelineSnapshot = DSHRuntime.DSHTimelineSnapshot
public typealias DSHScheduleObservationError = DSHRuntime.DSHScheduleObservationError
public typealias DSHGitHubPullRequestClient = DSHRuntime.DSHGitHubPullRequestClient
public typealias DSHGitHubPullRequestReference = DSHRuntime.DSHGitHubPullRequestReference
public typealias DSHGitHubPullRequestError = DSHRuntime.DSHGitHubPullRequestError
public typealias DSHMCPConfigurationFormat = DSHRuntime.DSHMCPConfigurationFormat
public typealias DSHMCPConfigurationCandidate = DSHRuntime.DSHMCPConfigurationCandidate
public typealias DSHMCPConfigurationError = DSHRuntime.DSHMCPConfigurationError
public typealias DSHMCPToolLoading = DSHRuntime.DSHMCPToolLoading
public typealias DSHValue = DSHRuntime.DSHValue
public typealias DSHRuntimeScope = DSHRuntime.DSHRuntimeScope
public typealias DSHWorkspace = DSHRuntime.DSHWorkspace
public typealias DSHModelConfiguration = DSHRuntime.DSHModelConfiguration
public typealias DSHHostTool = DSHRuntime.DSHHostTool
public typealias DSHHostToolResult = DSHRuntime.DSHHostToolResult

public enum DSHLocalRuntimeError: LocalizedError {
    case missingEngine
    case missingDesktopNode
    case scopeAlreadyOpen
    case closing
    case unsupportedPlatform

    public var errorDescription: String? {
        switch self {
        case .missingEngine: return "The application is missing the bundled DSH engine."
        case .missingDesktopNode: return "Install Node.js 24.23.0 or supply its executable URL to the macOS host."
        case .scopeAlreadyOpen: return "Close the current DSH account before opening another account."
        case .closing: return "The DSH account is closing."
        case .unsupportedPlatform: return "The bundled DSH runtime supports iOS and macOS."
        }
    }
}

/// Own one instance per application process. The caller uses the same ACP frames on both platforms.
@MainActor
public final class DSHLocalRuntime {
    private let dataDirectory: URL
    private let desktopNodeExecutable: URL?
    private var runtime: DSHEmbeddedRuntime?
    private var connection: DSHACPConnection?
    private var scopeID: UUID?
    private var closing = false

    public init(dataDirectory: URL, desktopNodeExecutable: URL? = nil) {
        self.dataDirectory = dataDirectory
        self.desktopNodeExecutable = desktopNodeExecutable
    }

    /// Opens the same local scope as `openACP` and exposes its runtime features and events.
    /// Use the returned client's `openACP()` if the host also needs an ACP stream.
    public func openClient(scope: DSHRuntimeScope) async throws -> DSHClient {
        let opened = try await activate(scope: scope)
        return opened.client
    }

    public func openACP(scope: DSHRuntimeScope) async throws -> DSHACPConnection {
        let (client, id) = try await activate(scope: scope)
        do {
            let peer = try await client.openACP()
            guard scopeID == id, !Task.isCancelled else {
                peer.close()
                throw CancellationError()
            }
            connection = peer
            return peer
        } catch {
            if scopeID == id { try? await close() }
            throw error
        }
    }

    private func activate(scope: DSHRuntimeScope) async throws -> (client: DSHClient, id: UUID) {
        guard !closing else { throw DSHLocalRuntimeError.closing }
        guard scopeID == nil else { throw DSHLocalRuntimeError.scopeAlreadyOpen }
        let engine = try runtime ?? makeRuntime()
        runtime = engine
        let id = UUID()
        scopeID = id
        do {
            let client = try await engine.activateScope(scope)
            try Task.checkCancellation()
            guard scopeID == id else { throw CancellationError() }
            return (client, id)
        } catch {
            if scopeID == id { try? await close() }
            throw error
        }
    }

    public func close() async throws {
        guard !closing else { throw DSHLocalRuntimeError.closing }
        closing = true
        defer { closing = false }
        scopeID = nil
        connection?.close()
        connection = nil
        try await runtime?.closeScope()
    }

    private func makeRuntime() throws -> DSHEmbeddedRuntime {
        guard let engine = Bundle.module.url(forResource: "main", withExtension: "mjs", subdirectory: "Engine") else {
            throw DSHLocalRuntimeError.missingEngine
        }
        #if os(iOS)
        return DSHEmbeddedRuntime(engineScript: engine, dataDirectory: dataDirectory,
                                  nodeEntry: { argc, argv in node_start(argc, argv) })
        #elseif os(macOS)
        guard let node = desktopNodeExecutable ?? Self.nodeOnPath() else { throw DSHLocalRuntimeError.missingDesktopNode }
        return DSHEmbeddedRuntime(engineScript: engine, dataDirectory: dataDirectory, nodeExecutable: node)
        #else
        throw DSHLocalRuntimeError.unsupportedPlatform
        #endif
    }

    #if os(macOS)
    private static func nodeOnPath() -> URL? {
        let directories = ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":") ?? []
        return directories.lazy.filter { $0.hasPrefix("/") }.map {
            URL(fileURLWithPath: String($0), isDirectory: true).appendingPathComponent("node")
        }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
    #endif
}
