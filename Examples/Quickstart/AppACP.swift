import Darwin
import DSHLocalRuntime
import Foundation

enum ACPError: Error {
    case workspacePath, busy, unsupportedVersion, missingSession, streamEnded, invalidPermission
    case resumeUnavailable
    case remote(code: Int?)
}

@MainActor
final class AppACP {
    // One account scope, one reader and one outstanding client RPC at a time.
    private let runtime: DSHLocalRuntime
    private let peer: DSHACPConnection
    private let cwd: String
    private var nextID = 0
    private var pending = false

    static func makeRuntime() throws -> DSHLocalRuntime {
        let support = try FileManager.default.url(for: .applicationSupportDirectory,
                                                  in: .userDomainMask, appropriateFor: nil, create: true)
        return DSHLocalRuntime(dataDirectory: support.appendingPathComponent("DSHRuntime", isDirectory: true))
    }

    static func open(runtime: DSHLocalRuntime, scopeID: String,
                     model: DSHModelConfiguration) async throws -> AppACP {
        let workspace = try DSHWorkspace(id: scopeID)
        guard let path = realpath(workspace.rootURL.path, nil) else { throw ACPError.workspacePath }
        defer { free(path) }
        let url = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        let peer = try await runtime.openACP(scope: .init(id: scopeID, workspace: url, model: model))
        return AppACP(runtime: runtime, peer: peer, cwd: url.path)
    }

    private init(runtime: DSHLocalRuntime, peer: DSHACPConnection, cwd: String) {
        self.runtime = runtime
        self.peer = peer
        self.cwd = cwd
    }

    func start(savedID: String?) async throws -> String {
        let hello = try await request("initialize", [
            "protocolVersion": .integer(1), "clientCapabilities": .object([:])
        ])
        guard hello["protocolVersion"]?.integer == 1 else { throw ACPError.unsupportedVersion }
        var params: [String: DSHValue] = ["cwd": .string(cwd), "mcpServers": .array([])]
        if let savedID {
            guard hello["agentCapabilities"]?["sessionCapabilities"]?["resume"]?.object != nil else {
                throw ACPError.resumeUnavailable
            }
            params["sessionId"] = .string(savedID)
            _ = try await request("session/resume", params)
            return savedID
        }
        guard let id = try await request("session/new", params)["sessionId"]?.string else {
            throw ACPError.missingSession
        }
        return id
    }

    func prompt(_ text: String, sessionID: String, onFrame: (DSHValue) async throws -> Void) async throws -> DSHValue {
        try await request("session/prompt", [
            "sessionId": .string(sessionID),
            "prompt": .array([.object(["type": .string("text"), "text": .string(text)])])
        ], onFrame: onFrame)
    }

    func answerPermission(_ frame: DSHValue, optionID: String?) async throws {
        guard frame["method"]?.string == "session/request_permission", let id = frame["id"] else {
            throw ACPError.invalidPermission
        }
        var outcome: [String: DSHValue] = ["outcome": .string("cancelled")]
        if let optionID {
            let options = frame["params"]?["options"]?.array ?? []
            guard options.contains(where: { $0["optionId"]?.string == optionID }) else {
                throw ACPError.invalidPermission
            }
            outcome = ["outcome": .string("selected"), "optionId": .string(optionID)]
        }
        try await peer.send(.object([
            "jsonrpc": .string("2.0"), "id": id, "result": .object(["outcome": .object(outcome)])
        ]))
    }

    func cancel(sessionID: String) async throws {
        try await peer.send(.object([
            "jsonrpc": .string("2.0"), "method": .string("session/cancel"),
            "params": .object(["sessionId": .string(sessionID)])
        ]))
    }

    func close() async throws {
        try await runtime.close()
    }

    private func request(_ method: String, _ params: [String: DSHValue],
                         onFrame: (DSHValue) async throws -> Void = { _ in }) async throws -> DSHValue {
        guard !pending else { throw ACPError.busy }
        pending = true
        defer { pending = false }
        nextID += 1
        let id = DSHValue.integer(nextID)
        try await peer.send(.object([
            "jsonrpc": .string("2.0"), "id": id, "method": .string(method), "params": .object(params)
        ]))
        for try await frame in peer.frames {
            if frame["method"] != nil {
                try await onFrame(frame)
                continue
            }
            guard frame["id"] == id else { continue }
            if let error = frame["error"] { throw ACPError.remote(code: error["code"]?.integer) }
            return frame["result"] ?? .null
        }
        throw ACPError.streamEnded
    }
}
