import DSHRuntime
import Foundation

/// Connects one initialized runtime scope to the optional local QuickJS provider.
/// Retain the bridge while using its preset and stop it before closing the scope.
@MainActor
public final class DSHQuickJSPTCBridge {
    private struct ActiveRun: Sendable {
        let owner: UUID?
        let task: Task<Void, Never>
    }

    private let client: DSHClient
    private let supportsScopedPrograms: Bool
    private let bridgeID = UUID().uuidString.lowercased()
    private var reader: Task<Void, Never>?
    private var runs: [String: ActiveRun] = [:]
    private var retainedPrograms: [UUID: DSHQuickJSRetainedSession] = [:]
    private var retirements: [UUID: Task<Void, Never>] = [:]
    private var registered = false

    private init(client: DSHClient, supportsScopedPrograms: Bool) {
        self.client = client
        self.supportsScopedPrograms = supportsScopedPrograms
    }

    /// Makes the optional read-only PTC presets available after the native interpreter is listening.
    public static func start(client: DSHClient) async throws -> DSHQuickJSPTCBridge {
        let features = try await client.featureSupport().features
        let bridge = DSHQuickJSPTCBridge(client: client, supportsScopedPrograms: features["programToolScopedRepl"] != nil)
        let events = try await client.events()
        bridge.reader = Task { [weak bridge] in
            do {
                for try await event in events {
                    guard let bridge else { return }
                    bridge.receive(event)
                }
            } catch {}
            await bridge?.streamEnded()
        }
        do {
            var capabilities: [String: DSHValue] = [
                "bridgeId": .string(bridge.bridgeID),
                "supportsRetainedPrograms": .bool(true),
            ]
            if bridge.supportsScopedPrograms { capabilities["supportsScopedPrograms"] = .bool(true) }
            _ = try await client.call("runtime/ptc/enable", params: capabilities)
            bridge.registered = true
            guard bridge.reader != nil else {
                try await bridge.stop()
                throw DSHTransportError.eventsLost
            }
            return bridge
        } catch {
            bridge.cancelWork()
            // Enabling may have reached the engine before its HTTP reply was lost.
            await releaseInBackground(client, bridgeID: bridge.bridgeID).value
            throw error
        }
    }

    /// Requests reset of a live session's retained program state and aborts any active program.
    public func resetRetainedProgram(sessionID: String) async throws {
        guard registered, reader != nil else { throw DSHTransportError.eventsLost }
        _ = try await client.call("runtime/ptc/reset", params: [
            "bridgeId": .string(bridgeID),
            "sessionId": .string(sessionID),
        ])
    }

    /// Stops accepting programs, aborts binding requests, and discards retained interpreter state.
    public func stop() async throws {
        cancelWork()
        let pending = Array(retirements.values)
        for task in pending { await task.value }
        guard registered else { return }
        _ = try await client.call("runtime/ptc/disable", params: ["bridgeId": .string(bridgeID)])
        registered = false
    }

    deinit {
        reader?.cancel()
        for run in runs.values { run.task.cancel() }
        if registered { _ = Self.releaseInBackground(client, bridgeID: bridgeID) }
    }

    private func streamEnded() async {
        // A cancelled reader already had its work released by stop().
        guard reader != nil else { return }
        reader = nil
        try? await stop()
    }

    private nonisolated static func releaseInBackground(_ client: DSHClient, bridgeID: String) -> Task<Void, Never> {
        Task.detached {
            _ = try? await client.call("runtime/ptc/disable", params: ["bridgeId": .string(bridgeID)])
        }
    }

    private func cancelWork() {
        reader?.cancel()
        reader = nil
        for run in runs.values { run.task.cancel() }
        runs.removeAll()
        for owner in Array(retainedPrograms.keys) { retire(owner, cancelRun: false) }
    }

    private func retire(_ owner: UUID, cancelRun: Bool) {
        guard let interpreter = retainedPrograms.removeValue(forKey: owner) else { return }
        if cancelRun {
            for run in runs.values where run.owner == owner { run.task.cancel() }
        }
        retirements[owner] = Task { [weak self] in
            await interpreter.reset()
            self?.retirements[owner] = nil
        }
    }

    private func receive(_ event: DSHMessage) {
        guard reader != nil, let payload = event.params, payload["bridgeId"]?.string == bridgeID else { return }
        if event.method == "ptc/release" {
            if let owner = payload["ownerId"]?.string.flatMap(UUID.init(uuidString:)) {
                retire(owner, cancelRun: true)
            }
            return
        }
        guard let runID = payload["runId"]?.string else { return }
        if event.method == "ptc/cancelled" {
            if let run = runs.removeValue(forKey: runID) {
                run.task.cancel()
                if let owner = run.owner { retire(owner, cancelRun: false) }
            }
            return
        }
        guard event.method == "ptc/execute", let replyID = event.id, runs[runID] == nil else { return }

        let owner = payload["ownerId"]?.string.flatMap(UUID.init(uuidString:))
        var rejection: DSHValue?
        var interpreter: DSHQuickJSRetainedSession?
        if payload["scoped"] != nil && (!supportsScopedPrograms || owner == nil) {
            rejection = Self.failure("protocol", "The scoped program requires a retained interpreter.")
        } else if let owner {
            if runs.values.contains(where: { $0.owner == owner }) || retirements[owner] != nil {
                rejection = Self.failure("protocol", "This retained interpreter is busy.")
            } else if let existing = retainedPrograms[owner] {
                interpreter = existing
            } else if retainedPrograms.count < 2 {
                let created = DSHQuickJSRetainedSession()
                retainedPrograms[owner] = created
                interpreter = created
            } else {
                rejection = Self.failure("protocol", "All retained interpreter slots are in use.")
            }
        } else if payload["ownerId"] != nil {
            rejection = Self.failure("protocol", "Invalid retained interpreter owner.")
        }

        let pending = interpreter == nil ? [] : Array(retirements.values)
        let client = self.client
        let bridgeID = self.bridgeID
        let task = Task { [weak self] in
            defer { self?.runs[runID] = nil }
            for release in pending { await release.value }
            guard !Task.isCancelled else { return }
            let response: DSHValue
            if let rejection {
                response = rejection
            } else {
                response = await Self.execute(payload, bridgeID: bridgeID, runID: runID, client: client, interpreter: interpreter)
            }
            guard !Task.isCancelled else { return }
            if let owner, interpreter != nil, response["error"] != nil {
                self?.retire(owner, cancelRun: false)
            }
            self?.runs[runID] = nil
            // The engine may already have retired a request due to elapsed time or scope closure.
            try? await client.reply(to: replyID, result: response)
        }
        runs[runID] = ActiveRun(owner: owner, task: task)
    }

    private static func execute(
        _ params: DSHValue, bridgeID: String, runID: String, client: DSHClient,
        interpreter: DSHQuickJSRetainedSession?
    ) async -> DSHValue {
        let timeout: Double
        switch params["timeoutMs"] {
        case .integer(let value): timeout = Double(value)
        case .number(let value): timeout = value
        default: return failure("protocol", "Missing program timeout.")
        }
        guard timeout.isFinite, (1...30_000).contains(timeout),
              let source = params["source"]?.string, (1...64 * 1024).contains(source.utf8.count),
              let bindings = params["bindings"]?.array, bindings.count == 1,
              bindings[0]["global"]?.string == "tools",
              let tools = bindings[0]["functions"]?.array, let toolNames = allowedNames(tools),
              bindings[0]["errorClass"]?["name"]?.string == "ToolCallError",
              bindings[0]["errorClass"]?["memberNameProperty"]?.string == "toolName",
              case .bool(let discardCompletion) = params["discardCompletion"] else {
            return failure("protocol", "Unsupported mobile program configuration.")
        }
        var scoped: DSHQuickJSScopedBindings?
        if let configuration = params["scoped"]?.object {
            guard configuration.count == 2,
                  let count = configuration["bindingCount"]?.integer, (0...128).contains(count),
                  let encoded = configuration["carryIndices"]?.array, encoded.count <= count else {
                return failure("protocol", "Invalid scoped program metadata.")
            }
            let indices = encoded.compactMap(\.integer)
            guard indices.count == encoded.count, Set(indices).count == indices.count,
                  indices.allSatisfy({ (0..<128).contains($0) }) else {
                return failure("protocol", "Invalid scoped program metadata.")
            }
            scoped = DSHQuickJSScopedBindings(carryIndices: indices, bindingCount: count)
        } else if params["scoped"] != nil {
            return failure("protocol", "Invalid scoped program metadata.")
        }
        do {
            let result = try await DSHQuickJSBoundProgram(source: source).run(
                toolNames: toolNames, timeout: timeout / 1000, discardCompletion: discardCompletion,
                retainedIn: interpreter, scoped: scoped
            ) { name, arguments in
                try Task.checkCancellation()
                let reply = try await client.call("runtime/ptc/invoke", params: [
                    "bridgeId": .string(bridgeID), "runId": .string(runID), "callId": .string(UUID().uuidString.lowercased()),
                    "namespace": .string("tools"), "name": .string(name), "args": arguments,
                ])
                try Task.checkCancellation()
                guard let value = reply["value"] else { throw DSHTransportError.unexpectedResponse }
                return value
            }
            let output: [DSHValue] = result.stdout.isEmpty ? [] : [
                .object(["type": .string("text"), "text": .string(result.stdout)]),
            ]
            var response: [String: DSHValue] = ["output": .array(output), "outputTruncated": .bool(result.stdoutTruncated)]
            if let value = result.value { response["value"] = value }
            let outcome: (String, String)?
            switch result.status.rawValue {
            case "completed": outcome = nil
            case "timedOut": outcome = ("timeout", "The program exceeded its elapsed-time budget.")
            case "cancelled": outcome = ("abort", "The program was cancelled.")
            case "failed", "invalidInput": outcome = ("exception", "QuickJS could not complete the program.")
            default: outcome = ("protocol", "The mobile program runtime could not accept the program.")
            }
            if let (kind, message) = outcome {
                response["error"] = .object(["kind": .string(kind), "message": .string(message)])
            }
            return .object(response)
        } catch is CancellationError {
            return failure("abort", "The program was cancelled.")
        } catch {
            return failure("protocol", "The mobile program runtime could not complete the request.")
        }
    }

    private static func allowedNames(_ values: [DSHValue]) -> [String]? {
        let allowed = Set(["read_workspace_text", "list_workspace_directory", "search_workspace_text"])
        let names = values.compactMap(\.string)
        let unique = Set(names)
        guard unique.count == values.count, unique.isSubset(of: allowed) else { return nil }
        return names
    }

    private static func failure(_ kind: String, _ message: String) -> DSHValue {
        .object(["output": .array([]), "error": .object(["kind": .string(kind), "message": .string(message)])])
    }
}
