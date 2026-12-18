import DSHLocalRuntime
import Darwin
import Foundation

@MainActor
enum StandaloneACPProbe {
    private struct Reply {
        let payload: DSHValue
        let error: DSHValue?
        let chunks: [String]
        let approvals: Int
    }

    enum Phase: String {
        case create, rejectResume = "reject-resume", resume, rollback, features
        case historyImport = "history-import", historyReplay = "history-replay"
        case sessionsCreate = "sessions-create", sessionsReopen = "sessions-reopen"
        case sessionsInterrupt = "sessions-interrupt", sessionsContinue = "sessions-continue"
        case voicePlayback = "voice-playback", voiceBackground = "voice-background"
        case bundledMCP = "bundled-mcp"

        var checksSessionFeatures: Bool { self == .sessionsCreate || self == .sessionsReopen }
    }
    private enum Decision: String { case allow = "allow_once", reject = "reject_once", cancel }
    private struct CheckFailed: Error {}
    #if DSH_DISTRIBUTION_FEATURES
    private struct SessionCheckpoint: Codable {
        let parent: String
        let child: String
        let timelineSequence: Int
        let timelineProjection: DSHValue
    }
    #endif
    private struct RPCFailure: Error {
        let code: Int?
        let category: String

        init(_ value: DSHValue) {
            code = value["code"]?.integer
            let message = [value["message"]?.string, value["data"]?["message"]?.string,
                           value["data"]?["details"]?.string].compactMap { $0 }.joined(separator: " ")
            category = ["cwd does not match", "not resumable", "already active", "outside the workspace",
                        "outside the accessible workspace", "filesystem link", "ENOENT", "EACCES", "EPERM"]
                .first(where: message.contains) ?? "other"
        }
    }

    static func run(directory documents: URL, phase: Phase) async -> String {
        var step = "configure"
        var outcomes: [String: DSHValue] = ["phase": .string(phase.rawValue), "passed": .bool(false)]
        do {
            #if DSH_DISTRIBUTION_FEATURES
            if phase == .voicePlayback || phase == .voiceBackground {
                try await StandaloneVoiceProbe.run(phase, documents: documents, step: &step, outcomes: &outcomes)
                outcomes["passed"] = .bool(true)
                return finish(outcomes, phase: phase, step: step, documents: documents)
            }
            #endif
            let proposedWorkspace = documents.appendingPathComponent("workspace", isDirectory: true)
            try FileManager.default.createDirectory(at: proposedWorkspace, withIntermediateDirectories: true)
            guard let canonicalWorkspace = realpath(proposedWorkspace.path, nil) else { throw CheckFailed() }
            defer { free(canonicalWorkspace) }
            let workspace = URL(fileURLWithPath: String(cString: canonicalWorkspace), isDirectory: true)
            outcomes["workspacePathAliasResolved"] = .bool(workspace.path != proposedWorkspace.path)
            let storage = documents.appendingPathComponent("runtime", isDirectory: true)
            let checkpoint = documents.appendingPathComponent("session-id")
            let model = try DeviceRuntimeSmokeModel(tool: "read_workspace_text")
            defer { model.close() }
            let configuration = try await model.start()
            let runtime = DSHLocalRuntime(dataDirectory: storage)
            #if DSH_DISTRIBUTION_FEATURES
            let scope = DSHRuntimeScope(id: "distribution-smoke", workspace: workspace, model: configuration,
                                        enableTimeline: phase.checksSessionFeatures)
            if phase == .bundledMCP {
                try await checkBundledMCP(runtime: runtime, scope: scope, step: &step, outcomes: &outcomes)
                outcomes["passed"] = .bool(true)
                return finish(outcomes, phase: phase, step: step, documents: documents)
            }
            if phase == .sessionsInterrupt || phase == .sessionsContinue {
                try await checkInterruptedSession(phase, runtime: runtime, scope: scope, documents: documents,
                                                  step: &step, outcomes: &outcomes)
                outcomes["passed"] = .bool(true)
                return finish(outcomes, phase: phase, step: step, documents: documents)
            }
            if phase.checksSessionFeatures {
                try await checkSessionFeatures(phase, runtime: runtime, scope: scope, checkpoint: checkpoint,
                                               step: &step, outcomes: &outcomes)
                outcomes["passed"] = .bool(true)
                return finish(outcomes, phase: phase, step: step, documents: documents)
            }
            if phase == .historyImport || phase == .historyReplay {
                try await StandaloneHistoryProbe.run(
                    phase, runtime: runtime, scope: scope, storage: storage, checkpoint: checkpoint,
                    step: &step, outcomes: &outcomes
                )
                outcomes["passed"] = .bool(true)
                return finish(outcomes, phase: phase, step: step, documents: documents)
            }
            if phase == .features {
                step = "open-feature-client"
                let client = try await runtime.openClient(scope: scope)
                let support = try await client.featureSupport()
                try require(support.dshVersion.hasPrefix("0.3.") &&
                            support.features["computerUse"]?.state == .unavailable &&
                            support.features["sessionReading"]?.state == .available &&
                            support.features["sideConversations"]?.state == .available)
                outcomes["embeddedHarness"] = .string(support.dshVersion)
                step = "reading-state"
                let id = try String(contentsOf: checkpoint, encoding: .utf8)
                let before = try await client.sessionReadingState(sessionID: id)
                try require(before.completedTurn > 0)
                try await client.markSessionReading(sessionID: id, action: .read(throughTurn: before.completedTurn))
                let read = try await client.sessionReadingState(sessionID: id)
                try require(!read.isUnread)
                try await client.markSessionReading(sessionID: id, action: .unread)
                let unread = try await client.sessionReadingState(sessionID: id)
                try require(unread.isUnread && unread.readTurn == read.readTurn)
                try await runtime.close()
                outcomes["readingRoundTrip"] = .bool(true)
                outcomes["sessionID"] = .string(id)
                outcomes["passed"] = .bool(true)
                return finish(outcomes, phase: phase, step: step, documents: documents)
            }
            #else
            let scope = DSHRuntimeScope(id: "distribution-smoke", workspace: workspace, model: configuration)
            #endif
            step = "open-acp"
            let peer = try await runtime.openACP(scope: scope)
            defer { peer.close() }
            let initialize = try await exchange(peer, "initialize", [
                "protocolVersion": .integer(1), "clientCapabilities": .object([:])
            ])
            try require(initialize.payload["protocolVersion"]?.integer == 1)
            outcomes["agentInfo"] = initialize.payload["agentInfo"]
            outcomes["protocolVersion"] = .integer(1)

            var params: [String: DSHValue] = ["cwd": .string(workspace.path), "mcpServers": .array([])]
            if phase == .create {
                try FileManager.default.createDirectory(at: workspace.appendingPathComponent("nested"), withIntermediateDirectories: true)
                try Data(DeviceRuntimeSmokeModel.marker.utf8).write(
                    to: workspace.appendingPathComponent(DeviceRuntimeSmokeModel.path), options: .atomic)
                step = "create-session"
                let session = try await exchange(peer, "session/new", params)
                guard let id = session.payload["sessionId"]?.string, !id.isEmpty else { throw CheckFailed() }

                step = "reject-and-stream"
                let denied = try await prompt(peer, id, .denied, .reject)
                outcomes["rejectedDeltas"] = .integer(denied.chunks.count)
                outcomes["rejectedApprovals"] = .integer(denied.approvals)
                outcomes["rejectedReplyMatched"] = .bool(denied.chunks.joined() == DeviceRuntimeSmokeModel.Turn.denied.reply)
                try require(denied.approvals == 1 && !denied.chunks.isEmpty &&
                            denied.chunks.joined() == DeviceRuntimeSmokeModel.Turn.denied.reply)

                step = "approve-and-stream"
                let approved = try await prompt(peer, id, .approved, .allow)
                try require(approved.approvals == 1 && !approved.chunks.isEmpty &&
                            approved.chunks.joined() == DeviceRuntimeSmokeModel.Turn.approved.reply)
                outcomes["approvedDeltas"] = .integer(approved.chunks.count)

                step = "cancel-awaiting-approval"
                let cancelled = try await prompt(peer, id, .cancelled, .cancel)
                try require(cancelled.approvals == 1 && cancelled.payload["stopReason"]?.string == "cancelled")
                outcomes["cancelledPendingApproval"] = .bool(true)
                try Data(id.utf8).write(to: checkpoint, options: .atomic)
                outcomes["sessionID"] = .string(id)
            } else {
                let id = try String(contentsOf: checkpoint, encoding: .utf8)
                params["sessionId"] = .string(id)
                outcomes["sessionID"] = .string(id)

                if phase == .rejectResume {
                    step = "reject-mismatched-workspace"
                    let before = try journal(id, in: storage)
                    params["cwd"] = .string(workspace.appendingPathComponent("nested").path)
                    let failure = try await exchange(peer, "session/resume", params, expectsError: true)
                    try require(failure.error?["code"]?.integer == -32602)
                    peer.close()
                    try await runtime.close()
                    try require(try journal(id, in: storage) == before)
                    outcomes["resumeRejectedWithoutJournalMutation"] = .bool(true)
                } else {
                    step = "resume-existing-session"
                    _ = try await exchange(peer, "session/resume", params)
                    step = "continue-restored-context"
                    let continued = try await prompt(peer, id, .resumed)
                    try require(continued.approvals == 0 && !continued.chunks.isEmpty &&
                                continued.chunks.joined() == DeviceRuntimeSmokeModel.Turn.resumed.reply)
                    outcomes["continuedDeltas"] = .integer(continued.chunks.count)
                }
            }
            step = "close"
            peer.close()
            if phase != .rejectResume { try await runtime.close() }
            outcomes["passed"] = .bool(true)
        } catch let error as RPCFailure {
            outcomes["failedStep"] = .string(step)
            outcomes["rpcErrorCode"] = error.code.map(DSHValue.integer)
            outcomes["rpcErrorCategory"] = .string(error.category)
        } catch {
            outcomes["failedStep"] = .string(step)
        }
        return finish(outcomes, phase: phase, step: step, documents: documents)
    }

    #if DSH_DISTRIBUTION_FEATURES
    private static func checkBundledMCP(
        runtime: DSHLocalRuntime, scope: DSHRuntimeScope, step: inout String, outcomes: inout [String: DSHValue]
    ) async throws {
        step = "check-program-catalog"
        let client = try await runtime.openClient(scope: scope)
        let support = try await client.featureSupport()
        outcomes["embeddedHarness"] = .string(support.dshVersion)
        let programs = try await client.bundledACPMCPPrograms()
        guard let program = programs.first(where: { $0.id == "text-tools" }), !program.approved else { throw CheckFailed() }

        func openPeer() async throws -> DSHACPConnection {
            let peer = try await client.openACP()
            let reply = try await exchange(peer, "initialize", ["protocolVersion": .integer(1), "clientCapabilities": .object([:])])
            try require(reply.payload["protocolVersion"]?.integer == 1)
            return peer
        }

        var session: [String: DSHValue] = ["cwd": .string(scope.workspace.path),
                                           "mcpServers": .array([program.acpMCPServer(named: "fixture")])]
        step = "reject-unapproved-program"
        let disabled = try await openPeer()
        defer { disabled.close() }
        let unapproved = try await exchange(disabled, "session/new", session, expectsError: true)
        try require(unapproved.error?["code"]?.integer == -32602 &&
                    unapproved.error?["message"]?.string?.contains("not approved by the host") == true)
        outcomes["unapprovedProgramRejected"] = .bool(true)

        step = "deny-and-approve-the-worker-tool"
        try await client.updateBundledACPMCPPrograms([program.id])
        let peer = try await openPeer()
        defer { peer.close() }
        let created = try await exchange(peer, "session/new", session)
        guard let id = created.payload["sessionId"]?.string else { throw CheckFailed() }
        let denied = try await prompt(peer, id, .mcpDenied, .reject)
        try require(denied.approvals == 1 && denied.chunks.joined() == DeviceRuntimeSmokeModel.Turn.mcpDenied.reply)
        outcomes["toolDenialWithheldWorkerResult"] = .bool(true)
        let approved = try await prompt(peer, id, .mcpApproved, .allow)
        try require(approved.approvals == 1 && approved.chunks.joined() == DeviceRuntimeSmokeModel.Turn.mcpApproved.reply)
        outcomes["approvedWorkerReturnedExactStatistics"] = .bool(true)

        step = "revoke-with-approval-pending"
        let pending = try await sendMCPPromptAndWaitForApproval(peer, sessionID: id)
        try await client.updateBundledACPMCPPrograms([])
        guard let approvalID = pending["id"], let optionID = pending["params"]?["options"]?.array?
            .first(where: { $0["kind"]?.string == Decision.allow.rawValue })?["optionId"] else { throw CheckFailed() }
        do {
            try await peer.send(.object(["jsonrpc": .string("2.0"), "id": approvalID,
                "result": .object(["outcome": .object(["outcome": .string("selected"), "optionId": optionID])])]))
            throw CheckFailed()
        } catch where error.localizedDescription == "DSH returned HTTP 409." {
            outcomes["revokedConnectionRejectedLateApproval"] = .bool(true)
        }
        for try await frame in peer.frames {
            let contents = frame["params"]?["update"]?["content"]?.array ?? []
            try require(!contents.contains { DeviceRuntimeSmokeModel.hasMCPWorkerResult($0["content"]?["text"]?.string ?? "") })
        }
        outcomes["revocationClosedStreamWithoutWorkerResult"] = .bool(true)
        let revokedPrograms = try await client.bundledACPMCPPrograms()
        try require(revokedPrograms.contains { $0.id == program.id && !$0.approved })

        step = "resume-without-the-revoked-worker"
        let restored = try await openPeer()
        defer { restored.close() }
        session["sessionId"] = .string(id)
        let rejected = try await exchange(restored, "session/resume", session, expectsError: true)
        try require(rejected.error?["code"]?.integer == -32602 &&
                    rejected.error?["message"]?.string?.contains("not approved by the host") == true)
        session["mcpServers"] = .array([])
        _ = try await exchange(restored, "session/resume", session)
        let continued = try await prompt(restored, id, .mcpResumed)
        try require(continued.approvals == 0 && continued.chunks.joined() == DeviceRuntimeSmokeModel.Turn.mcpResumed.reply)
        outcomes["revokedProgramRejectedAndOriginalSessionResumed"] = .bool(true)

        step = "reauthorize-and-close-fresh-workers"
        let declaration = program.acpMCPServer(named: "fixture")
        let request: [String: DSHValue] = ["cwd": .string(scope.workspace.path), "mcpServers": .array([declaration])]
        for cycle in 0..<5 {
            try await client.updateBundledACPMCPPrograms([program.id])
            let fresh = try await openPeer()
            defer { fresh.close() }
            let reply = try await exchange(fresh, "session/new", request)
            guard let freshID = reply.payload["sessionId"]?.string else { throw CheckFailed() }
            if cycle == 0 {
                let result = try await prompt(fresh, freshID, .mcpApproved, .allow)
                try require(result.approvals == 1 && result.chunks.joined() == DeviceRuntimeSmokeModel.Turn.mcpApproved.reply)
            }
            try await client.updateBundledACPMCPPrograms([])
        }
        outcomes["reauthorizedWorkerCycles"] = .integer(5)
        try await runtime.close()
    }

    private static func sendMCPPromptAndWaitForApproval(_ peer: DSHACPConnection, sessionID: String) async throws -> DSHValue {
        let id = DSHValue.string(UUID().uuidString)
        try await peer.send(.object(["jsonrpc": .string("2.0"), "id": id, "method": .string("session/prompt"),
            "params": .object(["sessionId": .string(sessionID), "prompt": .array([
                .object(["type": .string("text"), "text": .string(DeviceRuntimeSmokeModel.Turn.mcpRevoked.prompt)])
            ])])]))
        for try await frame in peer.frames {
            if frame["id"] == id { throw CheckFailed() }
            if frame["method"]?.string == "session/request_permission" {
                try require(frame["params"]?["sessionId"]?.string == sessionID)
                return frame
            }
        }
        throw CheckFailed()
    }

    private static func checkInterruptedSession(
        _ phase: Phase, runtime: DSHLocalRuntime, scope: DSHRuntimeScope, documents: URL,
        step: inout String, outcomes: inout [String: DSHValue]
    ) async throws {
        step = "open-recovery-client"
        let client = try await runtime.openClient(scope: scope)
        let checkpoint = documents.appendingPathComponent("interrupted-session-id")
        outcomes["processID"] = .integer(Int(ProcessInfo.processInfo.processIdentifier))
        if phase == .sessionsInterrupt {
            step = "wait-for-unanswered-approval"
            let marker = scope.workspace.appendingPathComponent(DeviceRuntimeSmokeModel.path)
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(DeviceRuntimeSmokeModel.marker.utf8).write(to: marker, options: .atomic)
            let id = try await client.createSession()
            let events = try await client.events()
            try await client.prompt(DeviceRuntimeSmokeModel.Turn.interrupted.prompt, sessionID: id)
            for try await event in events where event.method == "approval/request" && event.sessionID == id {
                try require(event.params?["callId"]?.string == DeviceRuntimeSmokeModel.Turn.interrupted.callID)
                let history = try await client.call("session/history", params: ["sessionId": .string(id)])
                try require(history["events"]?.array?.last?["type"]?.string == "approval/asked")
                try Data(id.utf8).write(to: checkpoint, options: .atomic)
                outcomes["approvalUnanswered"] = .bool(true)
                outcomes["passed"] = .bool(true)
                _ = finish(outcomes, phase: phase, step: step, documents: documents)
                // Keep the runtime alive so the runner can terminate the app with approval still pending.
                try await Task.sleep(for: .seconds(120))
                try await runtime.close()
                outcomes["passed"] = .bool(false)
                throw CheckFailed()
            }
            throw CheckFailed()
        }

        step = "find-interrupted-turn-after-relaunch"
        let id = try String(contentsOf: checkpoint, encoding: .utf8)
        let pending = try await client.sessionRecoveryState(sessionID: id)
        try require(pending.available && pending.turn == 1)
        outcomes["interruptedTurnAvailable"] = .bool(true)

        step = "confirm-only-the-interrupted-turn"
        do {
            try await client.continueInterruptedSession(sessionID: id, confirmedTurn: 2)
            throw CheckFailed()
        } catch where error.localizedDescription.contains("no longer available") {
            outcomes["wrongConfirmationRejected"] = .bool(true)
        }
        let accepted = try await client.continueInterruptedSession(sessionID: id, confirmedTurn: 1)
        try require(accepted["messageId"]?.string?.isEmpty == false)
        let params: [String: DSHValue] = ["sessionId": .string(id)]
        try await client.call("session/wait", params: params)
        let history = try await client.call("session/history", params: params)
        let events = history["events"]?.array ?? []
        try require(events.contains { $0["type"]?.string == "turn/end" && $0["data"]?["reason"]?["kind"]?.string == "interrupted" })
        try require(events.contains { $0["type"]?.string == "user/message" && $0["data"]?["source"]?["kind"]?.string == "session-auto-resume" })
        let reply = events.last(where: { $0["type"]?.string == "assistant/message" })?["data"]?["message"]?["content"]?.array
        try require(reply?.compactMap { $0["text"]?.string }.joined() == DeviceRuntimeSmokeModel.Turn.continued.reply)
        do {
            try await client.continueInterruptedSession(sessionID: id, confirmedTurn: 1)
            throw CheckFailed()
        } catch where error.localizedDescription.contains("no longer available") {
            outcomes["duplicateConfirmationRejected"] = .bool(true)
        }
        outcomes["confirmedContinuationCompleted"] = .bool(true)
        try await runtime.close()
    }

    private static func checkSessionFeatures(
        _ phase: Phase, runtime: DSHLocalRuntime, scope: DSHRuntimeScope, checkpoint: URL,
        step: inout String, outcomes: inout [String: DSHValue]
    ) async throws {
        step = "open-session-feature-client"
        let client = try await runtime.openClient(scope: scope)
        let support = try await client.featureSupport()
        try require(support.features["timeline"]?.state == .available)
        outcomes["embeddedHarness"] = .string(support.dshVersion)

        if phase == .sessionsCreate {
            step = "approve-timeline-tool"
            let parent = try await client.createSession()
            let events = try await client.events()
            let approval = Task {
                for try await event in events where event.method == "approval/request" && event.sessionID == parent {
                    guard event.params?["callId"]?.string == DeviceRuntimeSmokeModel.Turn.timeline.callID,
                          let id = event.id else { throw CheckFailed() }
                    try await client.approve(requestID: id, decision: .allowOnce)
                    return
                }
                throw CheckFailed()
            }
            defer { approval.cancel() }
            guard let timeZone = TimeZone(identifier: "Asia/Shanghai") else { throw CheckFailed() }
            let parentParams: [String: DSHValue] = ["sessionId": .string(parent)]
            try await client.prompt(DeviceRuntimeSmokeModel.Turn.timeline.prompt, sessionID: parent, timeZone: timeZone)
            try await approval.value
            try await client.call("session/wait", params: parentParams)

            step = "read-timeline-and-time-zone"
            let timeline = try await client.timeline(sessionID: parent)
            let history = try await client.call("session/history", params: parentParams)
            guard let parentEvents = history["events"]?.array, let sequence = parentEvents.last?["seq"]?.integer,
                  let user = parentEvents.first(where: { $0["type"]?.string == "user/message" }) else { throw CheckFailed() }
            try require(!timeline.stopped && timeline.projection["trees"]?.array?.first?["title"]?.string == DeviceRuntimeSmokeModel.timelineTitle)
            try require(user["data"]?["source"]?["clientTimeZone"]?.string == timeZone.identifier)
            outcomes["approvedTimelineProjection"] = .bool(true)
            outcomes["persistedPromptTimeZone"] = .bool(true)

            step = "branch-and-rename-side-conversation"
            do {
                _ = try await client.createSideConversation(sessionID: parent, throughSequence: sequence + 1, title: "Invalid branch")
                throw CheckFailed()
            } catch where error.localizedDescription.contains("missing") {
                outcomes["invalidBranchRejected"] = .bool(true)
            }
            let side = try await client.createSideConversation(sessionID: parent, throughSequence: sequence, title: "Side review")
            try require(side.parentSessionId == parent && side.sessionId != parent && side.inheritedEventCount == parentEvents.count)
            try await client.renameSideConversation(sessionID: side.sessionId, title: "Follow-up notes")
            let childHistory = try await client.call("session/history", params: ["sessionId": .string(side.sessionId)])
            try require(childHistory["events"]?.array.map { Array($0.prefix(parentEvents.count)) } == parentEvents)
            try require(childHistory["events"]?.array?.last?["data"]?["title"]?.string == "Follow-up notes")
            let after = try await client.call("session/history", params: parentParams)
            try require(history == after)
            let saved = SessionCheckpoint(parent: parent, child: side.sessionId, timelineSequence: timeline.asOfSeq,
                                          timelineProjection: timeline.projection)
            try JSONEncoder().encode(saved).write(to: checkpoint, options: .atomic)
            outcomes["sideConversationInheritedWithoutChangingParent"] = .bool(true)
        } else {
            step = "reload-parent-timeline"
            let saved = try JSONDecoder().decode(SessionCheckpoint.self, from: Data(contentsOf: checkpoint))
            let timeline = try await client.timeline(sessionID: saved.parent)
            try require(!timeline.stopped && timeline.asOfSeq == saved.timelineSequence && timeline.projection == saved.timelineProjection)
            outcomes["timelinePreservedAfterRelaunch"] = .bool(true)

            step = "resume-side-conversation-through-acp"
            let peer = try await client.openACP()
            defer { peer.close() }
            let handshake = try await exchange(peer, "initialize", ["protocolVersion": .integer(1), "clientCapabilities": .object([:])])
            try require(handshake.payload["protocolVersion"]?.integer == 1)
            _ = try await exchange(peer, "session/resume", ["sessionId": .string(saved.child),
                                                            "cwd": .string(scope.workspace.path), "mcpServers": .array([])])
            let reply = try await prompt(peer, saved.child, .sideResumed)
            try require(reply.chunks.joined() == DeviceRuntimeSmokeModel.Turn.sideResumed.reply)
            outcomes["sideConversationRestoredContext"] = .bool(true)
            peer.close()
        }
        step = "close-session-feature-client"
        try await runtime.close()
    }
    #endif

    private static func finish(_ outcomes: [String: DSHValue], phase: Phase, step: String, documents: URL) -> String {
        let output = documents.appendingPathComponent("\(phase.rawValue).json")
        try? JSONEncoder().encode(outcomes).write(to: output, options: .atomic)
        return outcomes["passed"] == .bool(true) ? "ACP checks passed" : "ACP check failed: \(step)"
    }

    private static func journal(_ id: String, in root: URL) throws -> Data {
        let matching = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.lastPathComponent == "\(id).session.json" } ?? []
        guard matching.count == 1, let path = matching.first else { throw CheckFailed() }
        return try Data(contentsOf: path)
    }

    private static func require(_ condition: @autoclosure () throws -> Bool) throws {
        guard try condition() else { throw CheckFailed() }
    }

    private static func prompt(_ peer: DSHACPConnection, _ id: String, _ turn: DeviceRuntimeSmokeModel.Turn,
                               _ decision: Decision? = nil) async throws -> Reply {
        let reply = try await exchange(peer, "session/prompt", [
            "sessionId": .string(id),
            "prompt": .array([.object(["type": .string("text"), "text": .string(turn.prompt)])])
        ], decision: decision)
        if decision != .cancel { try require(reply.payload["stopReason"]?.string == "end_turn") }
        return reply
    }

    private static func exchange(_ peer: DSHACPConnection, _ method: String, _ params: [String: DSHValue],
                                 decision: Decision? = nil, expectsError: Bool = false) async throws -> Reply {
        let id = DSHValue.string(UUID().uuidString)
        try await peer.send(.object(["jsonrpc": .string("2.0"), "id": id, "method": .string(method), "params": .object(params)]))
        var chunks: [String] = []
        var approvals = 0
        for try await frame in peer.frames {
            if frame["id"] == id {
                let rpcError = frame["error"]
                if let rpcError, !expectsError { throw RPCFailure(rpcError) }
                try require((rpcError != nil) == expectsError)
                return Reply(payload: frame["result"] ?? .null, error: rpcError, chunks: chunks, approvals: approvals)
            }
            if frame["method"]?.string == "session/update", let update = frame["params"]?["update"],
               update["sessionUpdate"]?.string == "agent_message_chunk", let text = update["content"]?["text"]?.string,
               !text.isEmpty {
                chunks.append(text)
            }
            if frame["method"]?.string == "session/request_permission" {
                guard let decision, let callID = frame["id"], let session = params["sessionId"],
                      session == frame["params"]?["sessionId"], approvals == 0 else { throw CheckFailed() }
                approvals += 1
                if decision == .cancel {
                    try await peer.send(.object(["jsonrpc": .string("2.0"), "method": .string("session/cancel"),
                                                 "params": .object(["sessionId": session])]))
                } else {
                    guard let option = frame["params"]?["options"]?.array?.first(where: { $0["kind"]?.string == decision.rawValue }),
                          let optionID = option["optionId"] else { throw CheckFailed() }
                    try await peer.send(.object(["jsonrpc": .string("2.0"), "id": callID,
                                                 "result": .object(["outcome": .object(["outcome": .string("selected"), "optionId": optionID])])]))
                }
            }
        }
        throw CheckFailed()
    }
}
