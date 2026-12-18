@preconcurrency import Capacitor
import DSHRuntime
import Foundation

/// Register one instance for the current native-owned account and workspace.
@objc(CapacitorDSHPlugin)
public final class CapacitorDSHPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "CapacitorDSHPlugin"
    public let jsName = "NativeDSH"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "start", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "subscribe", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "unsubscribe", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "list", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "create", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "resume", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "history", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "prompt", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "approve", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "cancel", returnType: CAPPluginReturnPromise),
    ]

    public typealias ModelLoader = @MainActor () async throws -> DSHModelConfiguration
    public typealias ScopeLoader = @MainActor () async throws -> DSHRuntimeScope

    private enum Configuration {
        case fixed(URL, ModelLoader)
        case scoped(ScopeLoader)

        var isScoped: Bool {
            if case .scoped = self { return true }
            return false
        }
    }

    private let runtime: DSHEmbeddedRuntime
    private let configuration: Configuration
    @MainActor private var initializing: Task<DSHClient, Error>?
    @MainActor private var client: DSHClient?
    @MainActor private var revoked = false
    @MainActor private var accountGeneration = UUID()
    @MainActor private var streamGeneration: UUID?
    @MainActor private var openingStream: Task<AsyncThrowingStream<DSHMessage, Error>, Error>?
    @MainActor private var stream: Task<Void, Never>?
    @MainActor private var pendingApprovals: [String: String] = [:]
    @MainActor private var promptedSessions: Set<String> = []

    public init(runtime: DSHEmbeddedRuntime, workspace: URL, loadModel: @escaping ModelLoader) {
        self.runtime = runtime
        self.configuration = .fixed(workspace, loadModel)
        super.init()
    }

    public init(runtime: DSHEmbeddedRuntime, scopeLoader: @escaping ScopeLoader) {
        self.runtime = runtime
        self.configuration = .scoped(scopeLoader)
        super.init()
    }

    /// Call from the native account lifecycle before exposing a different user to the WebView.
    /// A fixed configuration is retired permanently. A scoped configuration can start again after teardown.
    @MainActor
    public func invalidateAccount() async {
        try? await invalidateAccountAndWait()
    }

    /// Reports a teardown failure. The scoped bridge remains retired if it cannot confirm teardown.
    @MainActor
    public func invalidateAccountAndWait() async throws {
        let generation = UUID()
        accountGeneration = generation
        revoked = true
        let startup = initializing
        startup?.cancel()
        closeStream()
        let client = self.client
        self.client = nil
        let sessions = promptedSessions
        promptedSessions.removeAll()
        if configuration.isScoped {
            _ = await startup?.result
            try await runtime.closeScope()
            if accountGeneration == generation {
                initializing = nil
                revoked = false
            }
            return
        }
        guard let client else { return }
        await withTaskGroup(of: Void.self) { group in
            for session in sessions {
                group.addTask { _ = try? await client.cancel(sessionID: session) }
            }
        }
    }

    @objc public func start(_ call: CAPPluginCall) {
        handle(call, requiresScopeToken: false) {
            let generation = self.accountGeneration
            let result: [String: Any] = self.configuration.isScoped ? ["scopeToken": generation.uuidString] : [:]
            guard self.client == nil else { return result }
            if self.initializing == nil {
                self.initializing = Task { @MainActor in
                    switch self.configuration {
                    case .fixed(let workspace, let loadModel):
                        let model = try await self.loadConfiguration(generation, using: loadModel)
                        let client = try await self.runtime.start()
                        try Task.checkCancellation()
                        try await client.initialize(workspace: workspace, model: model)
                        return client
                    case .scoped(let loadScope):
                        let scope = try await self.loadConfiguration(generation, using: loadScope)
                        do {
                            return try await self.runtime.activateScope(scope)
                        } catch {
                            if self.accountGeneration == generation { self.initializing = nil }
                            throw error
                        }
                    }
                }
            }
            guard let initializing = self.initializing else { throw BridgeError.notStarted }
            let client = try await initializing.value
            guard !self.revoked, self.accountGeneration == generation else { throw BridgeError.accountChanged }
            self.client = client
            return result
        }
    }

    @MainActor private func loadConfiguration<T>(
        _ generation: UUID, using load: @MainActor () async throws -> T
    ) async throws -> T {
        do {
            let configuration = try await load()
            try Task.checkCancellation()
            return configuration
        } catch {
            if accountGeneration == generation { initializing = nil }
            throw error
        }
    }

    @objc public func subscribe(_ call: CAPPluginCall) {
        handle(call) {
            guard self.hasListeners("dshEvent") else { throw BridgeError.listenerRequired }
            if self.stream != nil { return [:] }
            guard self.streamGeneration == nil else { throw BridgeError.subscriptionPending }
            let client = try self.activeClient()
            let generation = UUID()
            self.streamGeneration = generation
            let opening = Task { try await client.events() }
            self.openingStream = opening
            do {
                let events = try await opening.value
                guard !self.revoked, self.streamGeneration == generation else {
                    throw BridgeError.subscriptionClosed
                }
                self.openingStream = nil
                self.stream = Task { @MainActor [weak self] in
                    do {
                        for try await event in events {
                            guard let self, self.streamGeneration == generation, !Task.isCancelled else { return }
                            self.send(event)
                        }
                        self?.streamEnded(generation: generation, reason: "closed")
                    } catch {
                        self?.streamEnded(generation: generation, reason: "interrupted")
                    }
                }
                return [:]
            } catch {
                if self.streamGeneration == generation { self.closeStream() }
                throw error
            }
        }
    }

    @objc public func unsubscribe(_ call: CAPPluginCall) {
        handle(call) {
            self.closeStream()
            return [:]
        }
    }

    @objc public func create(_ call: CAPPluginCall) {
        handle(call) { ["sessionId": try await self.activeClient().createSession()] }
    }

    @objc public func list(_ call: CAPPluginCall) {
        handle(call) {
            let value = try await self.activeClient().call("session/list")
            return ["value": value.capacitorValue]
        }
    }

    @objc public func resume(_ call: CAPPluginCall) {
        handle(call) {
            let id = try Self.sessionID(call)
            let value = try await self.activeClient().resume(sessionID: id)
            return ["value": value.capacitorValue]
        }
    }

    @objc public func history(_ call: CAPPluginCall) {
        handle(call) {
            let id = try Self.sessionID(call)
            guard let input = try? call.decode(HistoryInput.self) else { throw BridgeError.invalidInput }
            let value = try await self.activeClient().call("session/history", params: [
                "sessionId": .string(id), "offset": .integer(input.offset ?? 0),
                "limit": .integer(input.limit ?? 100),
            ])
            return ["value": value.capacitorValue]
        }
    }

    @objc public func prompt(_ call: CAPPluginCall) {
        handle(call) {
            let id = try Self.sessionID(call)
            guard let text = call.getString("text"), text.utf8.count <= 65_536,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw BridgeError.invalidInput
            }
            guard self.stream != nil, self.hasListeners("dshEvent") else { throw BridgeError.listenerRequired }
            let client = try self.activeClient()
            self.promptedSessions.insert(id)
            let value: DSHValue
            do {
                value = try await client.prompt(text, sessionID: id)
            } catch {
                if self.revoked { try? await client.cancel(sessionID: id) }
                throw error
            }
            if self.revoked { try? await client.cancel(sessionID: id) }
            return ["value": value.capacitorValue]
        }
    }

    @objc public func approve(_ call: CAPPluginCall) {
        handle(call) {
            let id = try Self.sessionID(call)
            guard let value = call.getString("decision"), let decision = DSHApproval(rawValue: value),
                  let approval = try? call.decode(ApprovalInput.self),
                  let key = Self.approvalKey(approval.requestId),
                  self.pendingApprovals[key] == id else { throw BridgeError.invalidApproval }
            let client = try self.activeClient()
            // Remove before suspending, so double-clicking cannot send a second decision.
            self.pendingApprovals.removeValue(forKey: key)
            try await client.approve(requestID: approval.requestId, decision: decision)
            return [:]
        }
    }

    @objc public func cancel(_ call: CAPPluginCall) {
        handle(call) {
            let id = try Self.sessionID(call)
            let generation = self.accountGeneration
            try await self.activeClient().cancel(sessionID: id)
            guard self.accountGeneration == generation else { throw BridgeError.accountChanged }
            self.promptedSessions.remove(id)
            self.pendingApprovals = self.pendingApprovals.filter { $0.value != id }
            return [:]
        }
    }

    private func handle(
        _ call: CAPPluginCall, requiresScopeToken: Bool = true,
        _ action: @escaping @MainActor () async throws -> [String: Any]
    ) {
        Task { @MainActor in
            let generation = self.accountGeneration
            do {
                guard !self.revoked, !requiresScopeToken || !self.configuration.isScoped ||
                        call.getString("scopeToken") == generation.uuidString else { throw BridgeError.accountChanged }
                let result = try await action()
                guard !self.revoked, self.accountGeneration == generation else { throw BridgeError.accountChanged }
                call.resolve(result)
            } catch {
                let changed = self.revoked || self.accountGeneration != generation
                let known = changed ? .accountChanged : (error as? BridgeError ?? .requestFailed)
                call.reject(known.message, known.rawValue)
            }
        }
    }

    @MainActor private func activeClient() throws -> DSHClient {
        guard !revoked else { throw BridgeError.accountChanged }
        guard let client else { throw BridgeError.notStarted }
        return client
    }

    @MainActor private func send(_ event: DSHMessage) {
        if event.method == "approval/request", let session = event.sessionID,
           let id = event.id, let key = Self.approvalKey(id) {
            pendingApprovals[key] = session
        }
        if event.method == "session.event", event.params?["event"]?["type"]?.string == "turn/end",
           let session = event.sessionID {
            promptedSessions.remove(session)
            pendingApprovals = pendingApprovals.filter { $0.value != session }
        }
        var body: [String: Any] = [
            "id": (event.id ?? .null).capacitorValue,
            "method": event.method,
            "params": (event.params ?? .null).capacitorValue,
        ]
        if configuration.isScoped { body["scopeToken"] = accountGeneration.uuidString }
        notifyListeners("dshEvent", data: body)
    }

    @MainActor private func closeStream() {
        streamGeneration = nil
        openingStream?.cancel()
        openingStream = nil
        stream?.cancel()
        stream = nil
        pendingApprovals.removeAll()
    }

    @MainActor private func streamEnded(generation: UUID, reason: String) {
        guard streamGeneration == generation else { return }
        closeStream()
        var body = ["reason": reason]
        if configuration.isScoped { body["scopeToken"] = accountGeneration.uuidString }
        notifyListeners("dshStreamEnded", data: body)
    }

    private static func sessionID(_ call: CAPPluginCall) throws -> String {
        guard let raw = call.getString("sessionId"), let id = UUID(uuidString: raw),
              id.uuidString.lowercased() == raw else { throw BridgeError.invalidInput }
        return raw
    }

    private static func approvalKey(_ id: DSHValue) -> String? {
        switch id {
        case .integer(let value): return "i:\(value)"
        case .string(let value): return "s:\(value)"
        default: return nil
        }
    }
}

private extension DSHValue {
    // Preserve empty JSON containers, including a newly created session's history.
    var capacitorValue: JSValue {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .integer(let value): return value
        case .number(let value): return value
        case .string(let value): return value
        case .array(let value): return value.map(\.capacitorValue)
        case .object(let value): return value.mapValues(\.capacitorValue)
        }
    }
}

private struct ApprovalInput: Decodable {
    let requestId: DSHValue
}

private struct HistoryInput: Decodable {
    let offset: Int?
    let limit: Int?
}

private enum BridgeError: String, Error {
    case accountChanged, invalidInput, invalidApproval, notStarted
    case listenerRequired, subscriptionPending, subscriptionClosed, requestFailed

    var message: String {
        switch self {
        case .accountChanged: return "账号已切换，请重新打开 App。"
        case .invalidInput: return "本机会话参数无效。"
        case .invalidApproval: return "这项操作已处理或已失效，请刷新会话。"
        case .notStarted: return "请先启动本机运行时。"
        case .listenerRequired: return "请先订阅本机会话事件。"
        case .subscriptionPending: return "本机会话事件订阅正在打开。"
        case .subscriptionClosed: return "本机会话事件订阅已关闭。"
        case .requestFailed: return "本机运行时请求失败，请检查模型设置和会话状态。"
        }
    }
}
