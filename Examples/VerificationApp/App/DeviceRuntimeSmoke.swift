#if DEBUG && os(iOS)
import DSHRuntime
import Foundation
import SwiftUI

@MainActor
struct DeviceRuntimeSmokeView: View {
    private let configuration: DeviceRuntimeSmoke.Configuration
    @State private var started = false
    @State private var summary = "Checking embedded DSH"

    init?(arguments: [String]) {
        guard let configuration = DeviceRuntimeSmoke.Configuration(arguments: arguments) else { return nil }
        self.configuration = configuration
    }

    var body: some View {
        Text(summary)
            .padding()
            .accessibilityIdentifier("device-runtime-smoke-status")
            .task {
                guard !started else { return }
                started = true
                summary = await DeviceRuntimeSmoke.run(configuration)
            }
    }
}

@MainActor
private enum DeviceRuntimeSmoke {
    struct Configuration {
        enum Phase: String, Codable { case create, resume }
        let runID: UUID
        let phase: Phase

        init?(arguments: [String]) {
            guard let flag = arguments.firstIndex(of: "--dsh-device-runtime-smoke"),
                  let identifier = arguments.dropFirst(flag + 1).first.flatMap(UUID.init(uuidString:)) else { return nil }
            if let phaseFlag = arguments.firstIndex(of: "--dsh-device-runtime-phase") {
                guard let value = arguments.dropFirst(phaseFlag + 1).first, let phase = Phase(rawValue: value) else { return nil }
                self.phase = phase
            } else {
                phase = .create
            }
            runID = identifier
        }
    }

    struct Report: Encodable {
        let schemaVersion = 1
        let runID: UUID
        let phase: Configuration.Phase
        var passed = false
        var checks: [String: Bool] = [:]
        var nodeVersion: String?
        var mobileVersion: String?
        var failedStep: String?
    }

    private struct Checkpoint: Codable {
        let sessionID: UUID
        let launchID: UUID
    }

    private struct CheckFailed: Error {}
    private static let launchID = UUID()
    private static let markerPath = DeviceRuntimeSmokeModel.path
    private static let marker = DeviceRuntimeSmokeModel.marker

    static func run(_ configuration: Configuration) async -> String {
        let output = URL.documentsDirectory.appendingPathComponent("DSHDeviceRuntimeSmoke", isDirectory: true)
            .appendingPathComponent(configuration.runID.uuidString, isDirectory: true)
        let reportURL = output.appendingPathComponent("\(configuration.phase.rawValue).json")
        var report = Report(runID: configuration.runID, phase: configuration.phase)
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try await exercise(configuration, report: &report)
            report.passed = true
            report.failedStep = nil
        } catch {
            // Report the fixed check name only. Underlying errors can contain local paths or transport details.
            if report.failedStep == nil { report.failedStep = "prepare-report" }
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(report).write(to: reportURL, options: [.atomic, .completeFileProtection])
        } catch {
            return "Could not save the device runtime report"
        }
        return report.passed ? "Embedded DSH checks passed" : "Embedded DSH checks failed"
    }

    private static func exercise(_ configuration: Configuration, report: inout Report) async throws {
        report.failedStep = "prepare-workspace"
        let identifier = configuration.runID.uuidString
        let home = URL.applicationSupportDirectory.appendingPathComponent("DSHDeviceRuntimeSmoke", isDirectory: true)
            .appendingPathComponent(identifier, isDirectory: true)
        let checkpointURL = home.appendingPathComponent("checkpoint.json")
        let workspace = try DSHWorkspace(id: ".device-runtime-smoke-\(identifier)")
        if configuration.phase == .create {
            try require(!FileManager.default.fileExists(atPath: checkpointURL.path))
            try await workspace.createDirectory("nested")
            try await workspace.write(Data(marker.utf8), to: markerPath, replaceExisting: true)
        }

        report.failedStep = "model-loopback"
        let modelServer = try DeviceRuntimeSmokeModel()
        defer { modelServer.close() }
        let model = try await modelServer.start()
        try require(model.baseURL?.host == "127.0.0.1" && model.baseURL?.port != nil)
        report.checks["deviceLoopbackModel"] = true

        report.failedStep = "bootstrap"
        let runtime = VerificationRuntimeProfile.makeRuntime(
            dataDirectory: home.appendingPathComponent("Runtime", isDirectory: true)
        )
        let probe = NativeProbe(workspace: workspace)
        let dispatcher = DSHHostToolDispatcher(tools: [probe.tool])
        let client = try await runtime.activateScope(.init(id: "device-smoke", workspace: workspace.rootURL,
                                                           model: model, tools: dispatcher.tools))
        do {
            let info = try await client.call("runtime/info")
            try require(VerificationRuntimeProfile.matches(info))
            report.nodeVersion = info["nodeVersion"]?.string
            report.mobileVersion = info["mobileVersion"]?.string
            report.checks["embeddedNode"] = true

            report.failedStep = "workspace-read"
            let terminal = try await client.call("terminal/run", params: [
                "runId": .string(UUID().uuidString), "command": .string("cat"),
                "args": .array([.string(markerPath)]), "workspaceFiles": .array([.string(markerPath)]),
            ])
            try require(terminal["stdout"]?.string == marker && terminal["exitCode"]?.integer == 0)
            report.checks["workspaceRead"] = true

            report.failedStep = "workspace-bounds"
            do {
                _ = try await workspace.read(markerPath, maxBytes: 1)
                throw CheckFailed()
            } catch DSHWorkspaceError.fileTooLarge {}
            do {
                _ = try await workspace.read("../marker.txt")
                throw CheckFailed()
            } catch DSHWorkspaceError.invalidPath {}
            report.checks["workspaceBounds"] = true

            let destination = workspace.rootURL.appendingPathComponent("nested").path
            report.failedStep = configuration.phase == .create ? "persist-session" : "resume-session"
            let sessionID: String
            switch configuration.phase {
            case .create:
                sessionID = try await client.createSession()
                try await client.call("session/working-directory/set", params: [
                    "sessionId": .string(sessionID), "path": .string("nested"),
                ])
            case .resume:
                let checkpoint = try JSONDecoder().decode(Checkpoint.self, from: Data(contentsOf: checkpointURL))
                try require(checkpoint.launchID != launchID)
                sessionID = checkpoint.sessionID.uuidString.lowercased()
                let known = try await client.call("session/list")["sessions"]?.array ?? []
                try require(known.contains { $0["header"]?["id"]?.string == sessionID })
                try await client.resume(sessionID: sessionID)
                report.checks["resumedAfterRestart"] = true
            }
            let params: [String: DSHValue] = ["sessionId": .string(sessionID)]
            let current = try await client.call("session/working-directory/get", params: params)
            try require(current["cwd"]?.string == destination)
            let archive = try JSONDecoder().decode(DSHValue.self, from: try await client.exportSession(sessionID: sessionID))
            let events = archive["events"]?.array ?? []
            try require(archive["header"]?["id"]?.string == sessionID && events.contains {
                $0["type"]?.string == "working-directory/change" && $0["data"]?["cwd"]?.string == destination
            })
            report.checks["persistedJournal"] = true

            report.failedStep = "engine-workspace-boundary"
            do {
                try await client.call("session/working-directory/set", params: [
                    "sessionId": .string(sessionID), "path": .string("../.."),
                ])
                throw CheckFailed()
            } catch let error as DSHRPCError {
                try require(error.message.contains("outside the workspace"))
            }
            let confirmed = try await client.call("session/working-directory/get", params: params)
            try require(confirmed["cwd"]?.string == destination)
            report.checks["engineWorkspaceBound"] = true

            if configuration.phase == .create {
                report.failedStep = "first-turn-denial-and-stream"
                try await verifyTurn(.denied, sessionID: sessionID, client: client, dispatcher: dispatcher)
                try require(probe.reads == 0)
                report.checks["streamedFirstTurn"] = true
                report.checks["deniedNativeTool"] = true

                report.failedStep = "approved-native-tool"
                try await verifyTurn(.approved, sessionID: sessionID, client: client, dispatcher: dispatcher)
                try require(probe.reads == 1)
                report.checks["approvedNativeTool"] = true

                report.failedStep = "session-trash"
                try await verifyTrash(client, activeID: sessionID)
                report.checks["sessionTrash"] = true
            } else {
                report.failedStep = "persisted-streamed-transcript"
                let replies = events.filter { $0["type"]?.string == "assistant/message" }
                    .map { replyText($0) }.filter { !$0.isEmpty }
                try require(replies == [DeviceRuntimeSmokeModel.Turn.denied.reply, DeviceRuntimeSmokeModel.Turn.approved.reply])
                report.checks["persistedStreamedTranscript"] = true

                report.failedStep = "continued-with-persisted-context"
                try await verifyTurn(.resumed, sessionID: sessionID, client: client, dispatcher: dispatcher)
                try require(probe.reads == 0)
                report.checks["continuedWithPersistedContext"] = true
            }
            report.failedStep = "close-scope"
            try await runtime.closeScope()
            report.checks["scopeClosed"] = true
            if configuration.phase == .create {
                report.failedStep = "save-checkpoint"
                guard let session = UUID(uuidString: sessionID) else { throw CheckFailed() }
                let checkpoint = Checkpoint(sessionID: session, launchID: launchID)
                try JSONEncoder().encode(checkpoint).write(to: checkpointURL, options: [.atomic, .completeFileProtection])
            }
        } catch {
            try? await runtime.closeScope()
            throw error
        }
    }

    @MainActor
    private final class NativeProbe {
        let workspace: DSHWorkspace
        private(set) var reads = 0

        init(workspace: DSHWorkspace) { self.workspace = workspace }

        var tool: DSHHostTool {
            DSHHostTool(name: DeviceRuntimeSmokeModel.toolName, description: "Read the synthetic device smoke marker.", parameters: [
                "type": .string("object"), "properties": .object(["path": .object(["type": .string("string")])]),
                "required": .array([.string("path")]), "additionalProperties": .bool(false),
            ]) { [self] input in
                guard input.object?.count == 1, input["path"]?.string == DeviceRuntimeSmoke.markerPath else {
                    return .init(text: "The fixture only reads its workspace marker.", isError: true)
                }
                reads += 1
                let data = try await workspace.read(DeviceRuntimeSmoke.markerPath, maxBytes: 256)
                return .init(text: String(decoding: data, as: UTF8.self))
            }
        }
    }

    private static func verifyTurn(
        _ turn: DeviceRuntimeSmokeModel.Turn, sessionID: String, client: DSHClient, dispatcher: DSHHostToolDispatcher
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await exerciseTurn(turn, sessionID: sessionID, client: client, dispatcher: dispatcher)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(20))
                throw CheckFailed()
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    private static func exerciseTurn(
        _ turn: DeviceRuntimeSmokeModel.Turn, sessionID: String, client: DSHClient, dispatcher: DSHHostToolDispatcher
    ) async throws {
        let events = try await client.events()
        try await client.prompt(turn.prompt, sessionID: sessionID)
        var approvedOrRejected = false
        var dispatched = false
        var chunks: [String] = []
        var attempt: String?
        var lastChunkIndex = -1
        var finalText: String?
        for try await message in events where message.sessionID == sessionID {
            switch message.method {
            case "approval/request":
                try require(turn != .resumed && !approvedOrRejected && message.params?["toolName"]?.string == DeviceRuntimeSmokeModel.toolName)
                guard let id = message.id else { throw CheckFailed() }
                approvedOrRejected = true
                try await client.approve(requestID: id, decision: turn == .approved ? .allowOnce : .reject)
            case "tool/execute":
                try require(turn == .approved && approvedOrRejected && !dispatched &&
                            message.params?["toolName"]?.string == DeviceRuntimeSmokeModel.toolName)
                dispatched = dispatcher.handle(message, client: client)
                try require(dispatched)
            case "session.assistant-stream":
                if let frame = message.params?["frame"], frame["type"]?.string == "chunk",
                   let chunk = frame["chunk"], chunk["type"]?.string == "text-delta", let text = chunk["text"]?.string, !text.isEmpty {
                    guard let id = frame["attemptId"]?.string, attempt == nil || attempt == id,
                          let index = frame["index"]?.integer, index > lastChunkIndex else { throw CheckFailed() }
                    attempt = id
                    lastChunkIndex = index
                    chunks.append(text)
                }
            case "session.event":
                guard let event = message.params?["event"] else { continue }
                if event["type"]?.string == "assistant/message" {
                    let reply = replyText(event)
                    if !reply.isEmpty {
                        try require(finalText == nil && chunks.count >= 2 && chunks.joined() == reply)
                        finalText = reply
                    }
                } else if event["type"]?.string == "turn/end" {
                    try require(event["data"]?["reason"]?["kind"]?.string == "completed" && finalText == turn.reply &&
                                approvedOrRejected == (turn != .resumed) && dispatched == (turn == .approved))
                    try await client.call("session/wait", params: ["sessionId": .string(sessionID)])
                    return
                }
            default: break
            }
        }
        throw CheckFailed()
    }

    private static func replyText(_ event: DSHValue) -> String {
        event["data"]?["message"]?["content"]?.array?.filter { $0["type"]?.string == "text" }
            .compactMap { $0["text"]?.string }.joined() ?? ""
    }

    private static func verifyTrash(_ client: DSHClient, activeID: String) async throws {
        let input = Data(#"""
          [{"id":"offline-recycle-fixture","title":"Offline recycle fixture","inserted_at":"2026-01-01T00:00:00Z",
            "mapping":{"root":{"id":"root","parent":null,"message":null},
            "1":{"id":"1","parent":"root","message":{"inserted_at":"2026-01-01T00:00:01Z","fragments":[
              {"type":"REQUEST","content":"Remember the synthetic workspace."},
              {"type":"RESPONSE","content":"Synthetic workspace saved."}]}}}}]
          """#.utf8)
        let imported = try await client.importDeepSeekHistory(from: input)
        guard let id = imported.sessions.first?.sessionID else { throw CheckFailed() }
        let candidates = try await client.sessionTrashCandidates()
        try require(candidates.contains { $0.id == id } && candidates.allSatisfy { $0.id != activeID })
        try require(try await client.moveSessionToTrash(sessionID: id))
        try require(try await client.trashedSessions().contains { $0.id == id })
        try require(try await client.sessionTrashCandidates().allSatisfy { $0.id != id })
        try require(try await client.restoreTrashedSession(sessionID: id))
        try require(try await client.trashedSessions().allSatisfy { $0.id != id })
        try await client.resume(sessionID: id)
        try require(try await client.sessionTrashCandidates().allSatisfy { $0.id != id })
    }

    private static func require(_ condition: Bool) throws {
        guard condition else { throw CheckFailed() }
    }
}
#endif
