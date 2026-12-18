#if DEBUG && targetEnvironment(simulator)
import CryptoKit
import DSHConnectorIcons
import DSHRuntime
import Foundation
import SwiftUI

@MainActor
struct SimulatorSmokeView: View {
    let configuration: SimulatorSmoke.Configuration
    @State private var summary = "Testing embedded DSH ACP"
    @State private var browserView: UIView?

    var body: some View {
        VStack {
            Text(summary).padding()
            if let browserView {
                VerificationBrowserCanvas(browserView: browserView)
                    .frame(height: 360)
            }
        }
        .task {
            summary = await SimulatorSmoke.run(configuration) { browserView = $0 }
        }
    }
}

@MainActor
enum SimulatorSmoke {
    struct Configuration {
        enum Phase: String { case create, resume, interrupt, recover, scope, image, imageResume = "image-resume" }

        let phase: Phase
        let runID: UUID
        let port: Int

        init?(arguments: [String]) {
            guard let flag = arguments.firstIndex(of: "--dsh-simulator-smoke") else { return nil }
            let values = Array(arguments.dropFirst(flag + 1))
            guard values.count == 3, let phase = Phase(rawValue: values[0]),
                  let runID = UUID(uuidString: values[1]),
                  let port = Int(values[2]), (1024...65535).contains(port) else { return nil }
            self.phase = phase
            self.runID = runID
            self.port = port
        }
    }

    private struct Report: Encodable {
        let phase: String
        let passed: Bool
        var sessionID: String? = nil
        var nodeVersion: String? = nil
        var mobileVersion: String? = nil
        var messageUpdates: Int? = nil
        var streamingDeltas: Int? = nil
        var bundledPluginVerified: Bool? = nil
        var reviewedImagePluginVerified: Bool? = nil
        var localGitVerified: Bool? = nil
        var approvalRequests: Int? = nil
        var interruptedTurnRecovered: Bool? = nil
        var unapprovedWriteSkipped: Bool? = nil
        var importedHistorySessionID: String? = nil
        var importedHistoryImage: Bool? = nil
        var sessionTrashVerified: Bool? = nil
        var reviewedTrashPluginVerified: Bool? = nil
        var priorScopeRejected: Bool? = nil
        var otherScopeEmpty: Bool? = nil
        var priorScopeRestored: Bool? = nil
        var imageVerified: Bool? = nil
        var imageTrashVerified: Bool? = nil
        var reviewedImageCanvasVerified: Bool? = nil
        var reviewedImageInspirationVerified: Bool? = nil
        var installedSkillPackage: Bool? = nil
        var liveInputVerified: Bool? = nil
        var executionCapabilitiesVerified: Bool? = nil
        var scheduleVerified: Bool? = nil
        var onlineSkillCatalogVerified: Bool? = nil
        var bundledNodeVerified: Bool? = nil
        var browserToolsVerified: Bool? = nil
        var browserActivityVerified: Bool? = nil
        var connectorBrandIconsVerified: Bool? = nil
        var presentationComponents: [String: Bool]? = nil
        var error: String? = nil
    }

    private struct Reply {
        let result: DSHValue
        let message: String
        let messageUpdates: Int
        let permissionRequests: Int
    }

    private struct SmokeFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private enum Permission {
        case allow
        case reject
        case cancel
        case awaitTermination((String, Int) async throws -> Void)
    }

    private static let unapprovedFile = "unapproved.txt"

    static func run(_ configuration: Configuration, mountBrowser: @MainActor (UIView) -> Void) async -> String {
        let reportDirectory = URL.documentsDirectory
            .appendingPathComponent("DSHSimulatorSmoke", isDirectory: true)
            .appendingPathComponent(configuration.runID.uuidString, isDirectory: true)
        let report: Report
        do {
            try FileManager.default.createDirectory(at: reportDirectory, withIntermediateDirectories: true)
            report = try await exercise(configuration, reportDirectory: reportDirectory, mountBrowser: mountBrowser)
        } catch {
            report = Report(phase: configuration.phase.rawValue, passed: false, error: error.localizedDescription)
        }
        do {
            try publish(report, in: reportDirectory)
        } catch {
            return "Could not write smoke report: \(error.localizedDescription)"
        }
        return report.passed ? "Embedded DSH ACP smoke passed" : report.error ?? "Embedded DSH ACP smoke failed"
    }

    private static func publish(_ report: Report, in directory: URL) throws {
        let reportFile = directory.appendingPathComponent("\(report.phase).json")
        try JSONEncoder().encode(report).write(to: reportFile, options: .atomic)
    }

    private static func exercise(_ configuration: Configuration, reportDirectory: URL,
                                 mountBrowser: @MainActor (UIView) -> Void) async throws -> Report {
        let runtime = VerificationRuntimeProfile.makeRuntime(
            dataDirectory: reportDirectory.appendingPathComponent("Runtime", isDirectory: true)
        )
        if configuration.phase == .image || configuration.phase == .imageResume {
            return try await verifyImages(runtime, configuration: configuration, directory: reportDirectory)
        }
        let model = DSHModelConfiguration(
            provider: "deepseek-official", model: "deepseek-v4-pro",
            baseURL: URL(string: "http://127.0.0.1:\(configuration.port)"), apiKey: "dsh-simulator-fixture"
        )
        if configuration.phase == .scope {
            return try await verifyScopeSwitch(runtime, model: model, runID: configuration.runID)
        }
        let project = try DSHWorkspace(id: "simulator-smoke-\(configuration.runID.uuidString)")
        let marker = "dsh-simulator-marker-\(configuration.runID.uuidString.lowercased())"
        if configuration.phase == .create {
            try await project.write(Data(marker.utf8), to: "welcome.txt", replaceExisting: true)
        }
        let client = try await runtime.start()
        let info = try await client.call("runtime/info")
        try require(VerificationRuntimeProfile.matches(info), "Expected embedded Node \(VerificationRuntimeProfile.mobileVersion)")
        let browser = configuration.phase == .create
            ? try await BrowserToolsSmoke.open(port: configuration.port, workspace: project, mount: mountBrowser) : nil
        try await client.initialize(workspace: project.rootURL, model: model, tools: browser?.tools ?? [])
        let streamingDeltas = configuration.phase == .create ? try await verifyStreaming(client) : nil
        var localGitVerified: Bool?
        var presentation: [String: Bool]?
        if configuration.phase == .resume {
            var components = try await VerificationPresentationSmoke.resumeHeadless(client: client, marker: marker,
                                                                                      reportDirectory: reportDirectory) ?? [:]
            if let bots = try await VerificationPresentationSmoke.resumeBotRound(client: client, reportDirectory: reportDirectory) {
                components.merge(bots) { first, _ in first }
            }
            if !components.isEmpty { presentation = components }
        }
        if configuration.phase == .create {
            try require(DSHConnectorBrand.allCases.allSatisfy { ($0.image?.size.width ?? 0) > 0 },
                        "A bundled connector icon could not be loaded")
            let capabilities = try await client.executionCapabilities()
            try require(capabilities.nodeVersion == info["nodeVersion"]?.string &&
                        capabilities.shellCommands.contains("jq") &&
                        capabilities.terminalCommands.contains("git") &&
                        capabilities.workspaceTools.contains("read_image"), "The runtime did not report its installed tools")
            try await verifyWorkspaceGit(client, workspace: project)
            var components = try await VerificationPresentationSmoke.run(client: client, marker: marker, workspace: project,
                                                                          reportDirectory: reportDirectory)
            if try await verifyBundledMCP(client, workspace: project) { components["BundledMCPStdio"] = true }
            #if DSH_MINI_APP_REACT
            let miniApp = try await VerificationMiniAppStudioSmoke.run()
            components.merge(miniApp) { first, _ in first }
            #endif
            presentation = components
            try await verifyBundledNode(client)
            try await SkillPackageSmoke.run(using: client)
            try await SkillCatalogSmoke.run(using: client, port: configuration.port, directory: reportDirectory)
            try await verifyLiveInput(client)
            try await verifySchedule(client)
            try await browser?.verify(using: client, reportDirectory: reportDirectory)
            localGitVerified = true
        }
        let importedHistory = configuration.phase == .create
            ? try await verifyDeepSeekImport(client, reportDirectory: reportDirectory) : nil
        let peer = try await client.openACP()
        defer { peer.close() }
        let initialize = try await exchange(peer, method: "initialize", params: [
            "protocolVersion": .integer(1), "clientCapabilities": .object([:])
        ])
        try require(initialize.result["protocolVersion"]?.integer == 1, "Expected ACP protocol 1")

        let sessionFile = reportDirectory.appendingPathComponent("session-id")
        var params: [String: DSHValue] = [
            "cwd": .string(project.rootURL.path), "mcpServers": .array([])
        ]
        let sessionID: String
        let messageUpdates: Int
        let approvalRequests: Int
        var bundledPluginVerified: Bool?
        var reviewedImagePluginVerified: Bool?
        var recovered = false
        switch configuration.phase {
        case .create:
            try await verifyBundledPlugin(client, peer: peer, params: params)
            bundledPluginVerified = true
            reviewedImagePluginVerified = try await verifyReviewedImagePlugin(client, workspace: project, reportDirectory: reportDirectory)
            let created = try await exchange(peer, method: "session/new", params: params)
            guard let id = created.result["sessionId"]?.string else {
                throw SmokeFailure(message: "ACP did not return the new session ID")
            }
            sessionID = id
            let denied = try await prompt(peer, id, text: "Read welcome.txt", permission: .reject)
            try require(denied.permissionRequests == 1 && !denied.message.contains(marker),
                        "A denied tool disclosed the workspace marker or no approval was requested")
            let approved = try await prompt(peer, id, text: "Read welcome.txt", permission: .allow)
            try require(approved.permissionRequests == 1 && approved.message.contains(marker),
                        "The approved file read did not return the workspace marker")
            let node = try await prompt(peer, id, text: "Verify bundled Node conversion", permission: .allow)
            try require(node.permissionRequests == 1 && node.message.contains("真机模拟") && node.message.contains("exit code 0"),
                        "The approved Bash tool did not execute the bundled Node program")
            let cancelled = try await prompt(peer, id, text: "Read welcome.txt", permission: .cancel)
            try require(cancelled.permissionRequests == 1 && cancelled.result["stopReason"]?.string == "cancelled",
                        "ACP cancellation did not stop the pending approval")
            messageUpdates = approved.messageUpdates
            approvalRequests = denied.permissionRequests + approved.permissionRequests + cancelled.permissionRequests + node.permissionRequests
            try Data(id.utf8).write(to: sessionFile, options: .atomic)
        case .resume, .interrupt, .recover:
            sessionID = try String(contentsOf: sessionFile, encoding: .utf8)
            params["sessionId"] = .string(sessionID)
            var historyParams: [String: DSHValue] = ["sessionId": .string(sessionID)]
            let pendingHistory = configuration.phase == .recover
                ? try await client.call("session/history", params: historyParams) : .null
            _ = try await exchange(peer, method: "session/resume", params: params)
            if configuration.phase == .interrupt {
                _ = try await prompt(peer, sessionID, text: "Write \(unapprovedFile)", permission: .awaitTermination { callID, updates in
                    let journal = try await client.call("session/history", params: historyParams)
                    let approval = journal["events"]?.array?.last
                    try require(approval?["type"]?.string == "approval/asked" &&
                                approval?["data"]?["callId"]?.string == callID &&
                                approval?["data"]?["toolName"]?.string == "write",
                                "The pending write approval was not stored in the session history")
                    try await requireNoUnapprovedWrite(in: project)
                    try publish(Report(
                        phase: configuration.phase.rawValue, passed: true, sessionID: sessionID,
                        nodeVersion: info["nodeVersion"]?.string, mobileVersion: info["mobileVersion"]?.string,
                        messageUpdates: updates, approvalRequests: 1
                    ), in: reportDirectory)
                    // Leave the prompt and approval unanswered until simctl terminates the app.
                })
                throw SmokeFailure(message: "The write prompt completed before the app was terminated")
            }
            if configuration.phase == .recover {
                let approval = pendingHistory["events"]?.array?.last
                guard approval?["type"]?.string == "approval/asked",
                      approval?["data"]?["toolName"]?.string == "write",
                      let callID = approval?["data"]?["callId"]?.string,
                      let offset = pendingHistory["nextOffset"]?.integer else {
                    throw SmokeFailure(message: "The terminated process did not leave the pending write approval in history")
                }
                historyParams["offset"] = .integer(offset)
                let history = try await client.call("session/history", params: historyParams)["events"]?.array ?? []
                try require(history.contains {
                    $0["type"]?.string == "turn/end" && $0["data"]?["reason"]?["kind"]?.string == "interrupted"
                }, "The recovered session did not record the interrupted turn")
                try require(history.contains {
                    $0["type"]?.string == "tool/result" && $0["data"]?["message"]?["toolCallId"]?.string == callID &&
                    $0["data"]?["message"]?["isError"] == .bool(true)
                }, "The recovered journal did not close the pending tool call with an error")
                recovered = true
            }
            let resumed = try await prompt(peer, sessionID, text: "Verify saved simulator smoke context")
            try require(resumed.message.contains(marker), "The resumed model context did not contain the prior result")
            if recovered { try await requireNoUnapprovedWrite(in: project) }
            messageUpdates = resumed.messageUpdates
            approvalRequests = resumed.permissionRequests
        case .scope, .image, .imageResume:
            throw SmokeFailure(message: "The selected test must start a separate embedded runtime")
        }
        let minimumUpdates = configuration.phase == .create ? 2 : 1
        try require(messageUpdates >= minimumUpdates, "Missing ACP assistant message updates")
        _ = try await exchange(peer, method: "session/close", params: ["sessionId": .string(sessionID)])
        return Report(
            phase: configuration.phase.rawValue, passed: true, sessionID: sessionID,
            nodeVersion: info["nodeVersion"]?.string, mobileVersion: info["mobileVersion"]?.string,
            messageUpdates: messageUpdates, streamingDeltas: streamingDeltas,
            bundledPluginVerified: bundledPluginVerified, reviewedImagePluginVerified: reviewedImagePluginVerified,
            localGitVerified: localGitVerified,
            approvalRequests: approvalRequests,
            interruptedTurnRecovered: recovered ? true : nil, unapprovedWriteSkipped: recovered ? true : nil,
            importedHistorySessionID: importedHistory?.sessionID,
            importedHistoryImage: importedHistory == nil ? nil : true,
            sessionTrashVerified: importedHistory == nil ? nil : true,
            reviewedTrashPluginVerified: importedHistory?.reviewedPluginVerified,
            installedSkillPackage: configuration.phase == .create ? true : nil,
            liveInputVerified: configuration.phase == .create ? true : nil,
            executionCapabilitiesVerified: configuration.phase == .create ? true : nil,
            scheduleVerified: configuration.phase == .create ? true : nil,
            onlineSkillCatalogVerified: configuration.phase == .create ? true : nil,
            bundledNodeVerified: configuration.phase == .create ? true : nil,
            browserToolsVerified: browser == nil ? nil : true,
            browserActivityVerified: browser == nil ? nil : true,
            connectorBrandIconsVerified: configuration.phase == .create ? true : nil,
            presentationComponents: presentation
        )
    }

    private static func verifyImages(
        _ runtime: DSHEmbeddedRuntime, configuration: Configuration, directory: URL
    ) async throws -> Report {
        let workspace = try DSHWorkspace(id: "image-smoke-\(configuration.runID.uuidString)")
        let model = DSHModelConfiguration(
            provider: "anthropic-compatible", model: "fixture-vision",
            baseURL: URL(string: "http://127.0.0.1:\(configuration.port)"),
            apiKey: "dsh-simulator-fixture", inputModalities: [.text, .image]
        )
        let client = try await runtime.start()
        try await client.initialize(workspace: workspace.rootURL, model: model)
        let peer = try await client.openACP()
        defer { peer.close() }
        let initialized = try await exchange(peer, method: "initialize", params: [
            "protocolVersion": .integer(1), "clientCapabilities": .object([:])
        ])
        try require(initialized.result["agentCapabilities"]?["promptCapabilities"]?["image"] == .bool(true),
                    "ACP did not advertise image prompts")
        let sessionFile = directory.appendingPathComponent("image-session-id")
        let params: [String: DSHValue] = ["cwd": .string(workspace.rootURL.path), "mcpServers": .array([])]
        let sessionID: String
        var permissionRequests = 0
        var reviewedImageStudioVerified: Bool?
        if configuration.phase == .image {
            let fixture = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAAEUlEQVR4AWP4z8Dwn4Hhfz0AD3kDfR1kNrwAAAAASUVORK5CYII="
            guard let source = Data(base64Encoded: fixture),
                  let id = try await exchange(peer, method: "session/new", params: params).result["sessionId"]?.string else {
                throw SmokeFailure(message: "Could not create the image session")
            }
            sessionID = id
            let image = try DSHImageAttachment(selectedImage: source, name: "verification.png")
            let reply = try await prompt(peer, id, text: "Verify selected image payload", images: [image])
            try require(reply.message.contains("Selected image received"), "The DSH adapter did not route the ACP image")
            try await workspace.write(source, to: "verification.png", replaceExisting: true)
            let denied = try await prompt(peer, id, text: "Verify workspace image tool", permission: .reject)
            try require(denied.permissionRequests == 1 && !denied.message.contains("Workspace image received"),
                        "A denied image tool returned an image or failed to request permission")
            let approved = try await prompt(peer, id, text: "Verify workspace image tool", permission: .allow)
            try require(approved.permissionRequests == 1 && approved.message.contains("Workspace image received"),
                        "The approved official read_image tool did not route the image")
            reviewedImageStudioVerified = try await verifyReviewedImageStudio(client, png: source)
            permissionRequests = denied.permissionRequests + approved.permissionRequests
            try Data(id.utf8).write(to: sessionFile, options: .atomic)
        } else {
            sessionID = try String(contentsOf: sessionFile, encoding: .utf8)
            _ = try await exchange(peer, method: "session/resume", params: params.merging([
                "sessionId": .string(sessionID)
            ]) { _, value in value })
            let reply = try await prompt(peer, sessionID, text: "Verify image history after restart")
            try require(reply.message.contains("Saved image received"), "Relaunch did not replay the durable image")
        }
        let archive = try JSONDecoder().decode(DSHValue.self, from: try await client.exportSession(sessionID: sessionID))
        try require(archive["version"] == .integer(2) && !(archive["images"]?.array?.isEmpty ?? true),
                    "The session export omitted its images")
        var imageTrashVerified: Bool?
        if configuration.phase == .imageResume {
            _ = try await exchange(peer, method: "session/close", params: ["sessionId": .string(sessionID)])
            try await verifyImageTrash(client, workspace: workspace, runtimeDirectory: runtime.dataDirectory,
                                       sessionID: sessionID, archive: archive)
            imageTrashVerified = true
        }
        return Report(phase: configuration.phase.rawValue, passed: true, sessionID: sessionID,
                      approvalRequests: permissionRequests, imageVerified: true,
                      imageTrashVerified: imageTrashVerified,
                      reviewedImageCanvasVerified: reviewedImageStudioVerified,
                      reviewedImageInspirationVerified: reviewedImageStudioVerified)
    }

    private static func verifyImageTrash(_ client: DSHClient, workspace: DSHWorkspace, runtimeDirectory: URL,
                                         sessionID: String, archive: DSHValue) async throws {
        let originals = workspace.rootURL.appendingPathComponent("verification.png")
        let source = try Data(contentsOf: originals)
        let files = FileManager.default
        let objects = try (archive["images"]?.array ?? []).map { image in
            guard let id = image["attachmentId"]?.string, id.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
                throw SmokeFailure(message: "The archive has an invalid image identity")
            }
            return runtimeDirectory.appendingPathComponent("attachments/images", isDirectory: true).appendingPathComponent(id)
        }
        try require(!objects.isEmpty && objects.allSatisfy { files.fileExists(atPath: $0.path) }, "Missing stored image objects")
        try require(try await client.moveSessionToTrash(sessionID: sessionID), "The closed image session could not enter the trash")
        guard let item = try await client.trashedSessions().first(where: { $0.id == sessionID }) else {
            throw SmokeFailure(message: "The image session is missing from the trash")
        }
        let declined = try await client.permanentlyDeleteTrashedSession(item) { _ in false }
        try require(!declined && objects.allSatisfy { files.fileExists(atPath: $0.path) }, "Declining deletion changed the images")
        let removed = try await client.purgeTrashedSession(item) { $0.id == sessionID }
        try require(removed.changed && !removed.attachmentCleanupPending, "Confirming deletion did not erase the session and its attachments")
        let trash = try await client.trashedSessions()
        try require(trash.allSatisfy { $0.id != sessionID } && objects.allSatisfy { !files.fileExists(atPath: $0.path) },
                    "The deleted session left private image objects")
        try require(try Data(contentsOf: originals) == source, "Deleting the session changed a workspace file")
    }

    private static func verifyReviewedImageStudio(_ client: DSHClient, png: Data) async throws -> Bool? {
        let id = "dsh-image-gen"
        let catalog = try await client.bundledPlugins()
        guard let plugin = catalog.plugins.first(where: { $0.id == id }) else { return nil }
        try require(plugin.version == "0.11.4" && plugin.canvasSnapshotAvailable == true && plugin.inspirationAvailable == true,
                    "The packaged image plug-in omitted its original canvas or inspiration tools")
        try await client.changeBundledPlugin(id, action: .install)
        try await client.changeBundledPlugin(id, action: .enable)
        let marker = "模拟器画布批注"
        let screenshot = try DSHImageAttachment(data: png, mediaType: .png)
        let review = try await client.inspectBundledImageCanvas(.init(nodes: [
            .init(kind: .note, text: marker), .init(kind: .image, width: 12.7, height: 20.2),
        ], selectedIndices: [0, 1], selectionImage: screenshot))
        try require(review.version == plugin.version && review.nodeCount == 2 && review.selectionCount == 2 &&
                    review.digest.contains("selected: note \"\(marker)\"") && review.digest.contains("selected: image 13x20"),
                    "The original canvas did not mirror the selected note and normalized image shape")
        let digest = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
        try require(review.selectionImage?.attachmentId == digest && review.selectionImage?.mediaType == "image/png" &&
                    review.selectionImage?.width == 2 && review.selectionImage?.height == 1 && review.selectionImage?.bytes == png.count,
                    "The original canvas did not review the selected PNG bytes")
        let empty = try await client.inspectBundledImageCanvas(.init(nodes: []))
        try require(empty.nodeCount == 0 && empty.selectionCount == 0 && empty.selectionImage == nil && !empty.digest.contains(marker),
                    "A fresh canvas review retained an earlier snapshot")
        let color = try await client.searchBundledImageInspiration(query: "克莱因蓝", limit: 4)
        let layouts = try await client.searchBundledImageInspiration(category: "排版 · 信息图", limit: 3)
        try require(color.hits.contains { $0.id == "c-c-01" && !$0.prompt.isEmpty } &&
                    color.source.author == "yang0" && color.source.license == "MIT" && layouts.total == 33,
                    "The original Image Studio did not return the bundled Handraw results and attribution")
        try await client.changeBundledPlugin(id, action: .disable)
        try await client.changeBundledPlugin(id, action: .uninstall)
        return true
    }

    private static func verifyWorkspaceGit(_ client: DSHClient, workspace: DSHWorkspace) async throws {
        func git(_ args: [String]) async throws -> DSHValue {
            try await client.call("terminal/run", params: [
                "runId": .string(UUID().uuidString.lowercased()), "command": .string("git"),
                "args": .array(args.map(DSHValue.string)), "timeoutMs": .integer(5_000),
            ])
        }

        for args in [["init"], ["add", "welcome.txt"], ["commit", "-m", "Simulator workspace history"],
                     ["branch", "review/simulator"], ["switch", "review/simulator"]] {
            let result = try await git(args)
            try require(result["exitCode"]?.integer == 0, "Workspace Git did not complete \(args[0]): \(result["stderr"]?.string ?? "")")
        }
        let history = try await git(["log", "-n", "1"])
        try require(history["stdout"]?.string?.contains("Simulator workspace history") == true,
                    "Workspace Git did not return its local commit")
        let reviewed = Data("Accepted local Git change\n".utf8)
        try await workspace.write(reviewed, to: "review.txt")
        for args in [["add", "review.txt"], ["commit", "-m", "Simulator branch review"], ["switch", "main"]] {
            let result = try await git(args)
            try require(result["exitCode"]?.integer == 0, "Workspace Git did not complete \(args[0]): \(result["stderr"]?.string ?? "")")
        }
        let branches = try await git(["branch"])
        try require(branches["stdout"]?.string == "* main\n  review/simulator\n",
                    "Workspace Git did not identify the active branch")
        let original = try await workspace.read("welcome.txt")
        try await workspace.write(Data("Uncommitted change\n".utf8), to: "welcome.txt", replaceExisting: true)
        let dirty = try await git(["merge", "--ff-only", "review/simulator"])
        try require(dirty["exitCode"]?.integer == 1 && dirty["stderr"]?.string?.contains("dirty") == true,
                    "Workspace Git accepted a fast-forward over local edits")
        try await workspace.write(original, to: "welcome.txt", replaceExisting: true)

        let sessionID = try await client.createSession()
        let events = try await client.events()
        try await client.prompt("Verify workspace Git fast-forward", sessionID: sessionID)
        for try await event in events where event.sessionID == sessionID && event.method == "approval/request" {
            guard let approval = event.id, event.params?["toolName"]?.string == "bash" else {
                throw SmokeFailure(message: "The Git fixture did not request Bash approval")
            }
            let files = try await workspace.list()
            try require(!files.contains { $0.name == "review.txt" }, "The branch was merged before approval")
            try await client.approve(requestID: approval, decision: .allowOnce)
            try await client.call("session/wait", params: ["sessionId": .string(sessionID)])
            let result = try await workspace.read("review.txt")
            let final = try await git(["log", "-n", "1"])
            try require(result == reviewed && final["stdout"]?.string?.contains("Simulator branch review") == true,
                        "Approved Git fast-forward did not update the file and current branch")
            return
        }
        throw SmokeFailure(message: "Workspace Git did not request approval for its Bash fast-forward")
    }

    private static func verifyBundledNode(_ client: DSHClient) async throws {
        let installed = try await client.executionCapabilities()
        try require(installed.bundledNodePrograms?.contains("yaml-to-json") == true,
                    "The worker program was not advertised")
        let result = try await client.call("terminal/run", params: [
            "runId": .string(UUID().uuidString.lowercased()), "command": .string("node"),
            "args": .array([.string("yaml-to-json")]), "stdin": .string("fixture: Apple Silicon"),
            "timeoutMs": .integer(5_000),
        ])
        try require(result["exitCode"]?.integer == 0 && result["stdout"]?.string?.contains("Apple Silicon") == true,
                    "The embedded Node worker did not convert the YAML input")
    }

    private static func verifyBundledPlugin(
        _ client: DSHClient, peer: DSHACPConnection, params: [String: DSHValue]
    ) async throws {
        let plugin = "workspace-overview"
        let available = try await client.bundledPlugins().plugins
        try require(available.contains { $0.id == plugin && $0.installedVersion == nil }, "Missing bundled plug-in")
        try await client.changeBundledPlugin(plugin, action: .install)
        let enabled = try await client.changeBundledPlugin(plugin, action: .enable).plugins
        try require(enabled.contains { $0.id == plugin && $0.enabled }, "The bundled plug-in did not enable")

        let created = try await exchange(peer, method: "session/new", params: params)
        guard let id = created.result["sessionId"]?.string else { throw SmokeFailure(message: "Missing plug-in session") }
        let skill = try await prompt(peer, id, text: "Load the bundled overview skill")
        try require(skill.message.contains("<skill_content name=\"workspace-overview\">"), "The official skill loader failed")
        let tool = try await prompt(peer, id, text: "Run the bundled overview tool", permission: .allow)
        try require(tool.permissionRequests == 1 && tool.message.contains("Workspace entries:"), "The approved plug-in tool did not run")
        _ = try await exchange(peer, method: "session/close", params: ["sessionId": .string(id)])

        try await client.changeBundledPlugin(plugin, action: .disable)
        let skills = try await client.listSkills()
        try require(skills.isEmpty, "The disabled plug-in still published a skill")
        try await client.changeBundledPlugin(plugin, action: .uninstall)
    }

    private static func verifyBundledMCP(_ client: DSHClient, workspace: DSHWorkspace) async throws -> Bool {
        let programs = try await client.bundledACPMCPPrograms()
        guard let program = programs.first(where: { $0.id == "text-tools" }) else { return false }
        try require(!program.approved, "A bundled MCP program was enabled without host approval")
        try await client.updateBundledACPMCPPrograms([program.id])
        let connection = try await client.openACP()
        defer { connection.close() }
        _ = try await exchange(connection, method: "initialize", params: [
            "protocolVersion": .integer(1), "clientCapabilities": .object([:])
        ])
        let created = try await exchange(connection, method: "session/new", params: [
            "cwd": .string(workspace.rootURL.path), "mcpServers": .array([program.acpMCPServer(named: "fixture")])
        ])
        guard let id = created.result["sessionId"]?.string else { throw SmokeFailure(message: "Missing stdio MCP session") }
        let result = try await prompt(connection, id, text: "Run the bundled MCP text tool", permission: .allow)
        try require(result.permissionRequests == 1 && result.message.contains("\"codePoints\":11") && result.message.contains("\"bytes\":15"),
                    "The approved bundled stdio MCP tool did not return the Worker result")
        try await client.updateBundledACPMCPPrograms([])
        let revoked = try await client.bundledACPMCPPrograms()
        try require(revoked.allSatisfy { !$0.approved }, "The bundled MCP approval was not revoked")
        return true
    }

    private static func verifyReviewedImagePlugin(
        _ client: DSHClient, workspace: DSHWorkspace, reportDirectory: URL
    ) async throws -> Bool? {
        let id = "dsh-image-gen"
        let catalog = try await client.bundledPlugins()
        guard let plugin = catalog.plugins.first(where: { $0.id == id }) else { return nil }
        try require(plugin.inspection == "image-studio-capabilities", "The reviewed image plug-in manifest changed")
        try await client.changeBundledPlugin(id, action: .install)
        try await client.changeBundledPlugin(id, action: .enable)
        let result = try await client.inspectBundledImageCapabilities()
        let openAI = result.providers.first { $0.id == "openai" }
        let square = openAI?.resolutionOptions["1:1"]?.map(\.label) ?? []
        try require(result.version == "0.11.4" && result.defaultProvider == "google" && result.providers.count == 10
                    && openAI?.supportsEditing == true && square.contains("1K · 1024x1024") && square.contains("2K · 2048x2048"),
                    "The original Image Studio did not return the expected offline capability catalog")
        if plugin.galleryZIPAvailable == true {
            let gallery = DSHWorkspaceImageGallery(workspace: workspace)
            let bounds = CGRect(origin: .zero, size: CGSize(width: 8, height: 8))
            let renderer = UIGraphicsImageRenderer(size: bounds.size)
            var selectedPaths: [String] = []
            for (index, color) in [UIColor.blue, UIColor.green].enumerated() {
                let selectedFile = reportDirectory.appendingPathComponent("gallery-selection-\(index).png")
                let png = renderer.pngData { context in
                    color.setFill()
                    context.fill(bounds)
                }
                try png.write(to: selectedFile, options: .atomic)
                selectedPaths.append(try await gallery.importImage(from: selectedFile))
            }
            let entries = try await gallery.entries()
            let images = selectedPaths.compactMap { path in entries.first { $0.relativePath == path } }
            try require(images.count == 2, "The selected ZIP fixtures were missing from the native gallery")
            let archive = try await gallery.exportStudioZIP(images, using: client)
            try require(archive.imageCount == images.count && archive.version == result.version,
                        "The original gallery archive returned an unexpected image count or version")
            for image in images {
                let bytes = try await workspace.read(image.relativePath, maxBytes: 8_192)
                try require(archive.data.range(of: bytes) != nil, "The gallery ZIP lost the selected workspace image bytes")
            }
            try JSONEncoder().encode(["originalGalleryZIP": true, "exactImageBytes": true])
                .write(to: reportDirectory.appendingPathComponent("gallery-zip.json"), options: .atomic)
        }
        try await client.changeBundledPlugin(id, action: .disable)
        try await client.changeBundledPlugin(id, action: .uninstall)
        return true
    }

    private static func verifyScopeSwitch(
        _ runtime: DSHEmbeddedRuntime, model: DSHModelConfiguration, runID: UUID
    ) async throws -> Report {
        let workspaceA = try DSHWorkspace(id: "simulator-\(runID.uuidString)-account-a")
        let workspaceB = try DSHWorkspace(id: "simulator-\(runID.uuidString)-account-b")
        let accountA = DSHRuntimeScope(id: "fixture-account-a", workspace: workspaceA.rootURL, model: model)
        let accountB = DSHRuntimeScope(id: "fixture-account-b", workspace: workspaceB.rootURL, model: model)
        let first = try await runtime.activateScope(accountA)
        let info = try await first.call("runtime/info")
        try require(VerificationRuntimeProfile.matches(info), "Expected embedded Node \(VerificationRuntimeProfile.mobileVersion)")
        let sessionID = try await first.createSession()
        try await first.prompt("Say hello for account A.", sessionID: sessionID)
        let session = ["sessionId": DSHValue.string(sessionID)]
        try await first.call("session/wait", params: session)
        let history = try await first.call("session/history", params: session)
        try require(history["events"]?.array?.contains { $0["type"]?.string == "assistant/message" } == true,
                    "Account A did not complete its prompt")
        async let firstClose: Void = runtime.closeScope()
        async let secondClose: Void = runtime.closeScope()
        try await secondClose
        try await firstClose
        let second = try await runtime.activateScope(accountB)
        do {
            try await first.call("session/list")
            throw SmokeFailure(message: "The closed account client could still list sessions")
        } catch DSHTransportError.httpStatus(401) {
            // The old lease must fail authentication at the loopback server.
        }

        let otherSessions = try await second.call("session/list")
        try require(otherSessions["sessions"]?.array?.isEmpty == true, "Account B could see account A's sessions")
        try await runtime.closeScope()

        let restored = try await runtime.activateScope(accountA)
        let restoredSessions = try await restored.call("session/list")
        try require(restoredSessions["sessions"]?.array?.contains { $0["header"]?["id"]?.string == sessionID } == true,
                    "Account A did not recover its original session after switching back")
        try await runtime.closeScope()
        return Report(phase: Configuration.Phase.scope.rawValue, passed: true, sessionID: sessionID,
                      nodeVersion: info["nodeVersion"]?.string, mobileVersion: info["mobileVersion"]?.string,
                      priorScopeRejected: true, otherScopeEmpty: true, priorScopeRestored: true)
    }

    private static func verifyDeepSeekImport(
        _ client: DSHClient, reportDirectory: URL
    ) async throws -> (sessionID: String, reviewedPluginVerified: Bool?) {
        let data = try Data(contentsOf: reportDirectory.appendingPathComponent("deepseek-export.zip"))
        let imported = try await client.importDeepSeekHistory(from: data)
        guard imported.format == .v3, imported.sessions.count == 1, let session = imported.sessions.first,
              session.title == "Synthetic park history", session.status == .imported, session.storedImages == 1 else {
            throw SmokeFailure(message: "The embedded runtime did not import the DeepSeek v3 archive")
        }
        let repeated = try await client.importDeepSeekHistory(from: data)
        try require(repeated.sessions.first?.status == .alreadyImported && repeated.sessions.first?.sessionID == session.sessionID &&
                    repeated.sessions.first?.storedImages == 0,
                    "The repeated DeepSeek import did not reuse its original session")
        let archive = try JSONDecoder().decode(DSHValue.self, from: try await client.exportSession(sessionID: session.sessionID))
        guard let image = archive["images"]?.array?.first, let encoded = image["data"]?.string,
              let bytes = Data(base64Encoded: encoded), let native = UIImage(data: bytes)?.cgImage else {
            throw SmokeFailure(message: "The imported image could not be read from the archived session")
        }
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        try require(archive["version"] == .integer(2) && archive["images"]?.array?.count == 1 &&
                    image["attachmentId"]?.string == digest && native.width == 2 && native.height == 1,
                    "The original DeepSeek attachment did not round-trip through the private image store")
        let params = ["sessionId": DSHValue.string(session.sessionID)]
        let original = try await client.call("session/history", params: params)
        let moved = try await client.moveSessionToTrash(sessionID: session.sessionID)
        let trash = try await client.trashedSessions()
        try require(moved && trash.contains { $0.id == session.sessionID }, "The imported session did not enter the recycle bin")
        let pluginID = "@xrn1997/dsh-session-delete"
        let reviewedPlugin = try await client.bundledPlugins().plugins.first(where: { $0.id == pluginID })
        if let reviewedPlugin {
            try require(reviewedPlugin.version == "0.14.1" && reviewedPlugin.inspection == "session-trash-list",
                        "The reviewed trash plug-in manifest changed")
            try await client.changeBundledPlugin(pluginID, action: .install)
            try await client.changeBundledPlugin(pluginID, action: .enable)
            let result = try await client.inspectBundledPlugin(pluginID)
            try require(result.version == reviewedPlugin.version && !result.truncated && result.sessions == trash,
                        "The original Cordis handler did not return the scoped recycle bin")
        }
        let hidden: Bool
        do {
            _ = try await client.call("session/history", params: params)
            hidden = false
        } catch is DSHRPCError {
            hidden = true
        }
        try require(hidden, "Trashed session history remained visible")
        let restored = try await client.restoreTrashedSession(sessionID: session.sessionID)
        let restoredHistory = try await client.call("session/history", params: params)
        let remaining = try await client.trashedSessions()
        try require(restored && remaining.allSatisfy { $0.id != session.sessionID }
                    && restoredHistory["events"] == original["events"], "The restored history did not match the source journal")
        if reviewedPlugin != nil {
            let result = try await client.inspectBundledPlugin(pluginID)
            try require(result.sessions == remaining, "The reviewed handler did not see the restored session leave the recycle bin")
            try await client.changeBundledPlugin(pluginID, action: .disable)
            try await client.changeBundledPlugin(pluginID, action: .uninstall)
        }
        try await client.resume(sessionID: session.sessionID)
        try await client.prompt("Verify imported DeepSeek history", sessionID: session.sessionID)
        try await client.call("session/wait", params: params)
        let history = try await client.call("session/history", params: params)
        let replies = history["events"]?.array?.filter { $0["type"]?.string == "assistant/message" } ?? []
        let importedReply = replies.first?["data"]?["message"]?["content"]?.array ?? []
        let lastBlocks = replies.last?["data"]?["message"]?["content"]?.array ?? []
        let lastReply = lastBlocks.compactMap { $0["text"]?.string }.joined()
        try require(importedReply.contains {
            $0["type"]?.string == "reasoning" && $0["text"]?.string == "Record the park name."
        } && lastReply == "Imported context: dsh-history-harborclock",
                    "The resumed prompt did not recover the imported DeepSeek history")
        return (session.sessionID, reviewedPlugin == nil ? nil : true)
    }

    private static func verifyStreaming(_ client: DSHClient) async throws -> Int {
        let sessionID = try await client.createSession()
        let events = try await client.events()
        try await client.prompt("Say hello for the simulator streaming test.", sessionID: sessionID)

        var attemptID: String?
        var previousIndex = -1
        var previousRevision = -1
        var deltas = [String]()
        for try await message in events where message.sessionID == sessionID {
            if message.method == "session.assistant-stream",
               let frame = message.params?["frame"], frame["type"]?.string == "chunk",
               let chunk = frame["chunk"], chunk["type"]?.string == "text-delta",
               let text = chunk["text"]?.string, !text.isEmpty {
                guard let attempt = frame["attemptId"]?.string, attemptID == nil || attemptID == attempt,
                      let index = frame["index"]?.integer, index > previousIndex,
                      let revision = frame["revision"]?.integer, revision > previousRevision else {
                    throw SmokeFailure(message: "The Swift event stream returned out-of-order text deltas")
                }
                attemptID = attempt
                previousIndex = index
                previousRevision = revision
                deltas.append(text)
            }
            if message.method == "session.event", let event = message.params?["event"] {
                if event["type"]?.string == "assistant/message" {
                    let finalText = event["data"]?["message"]?["content"]?.array?
                        .compactMap { $0["text"]?.string }.joined()
                    try require(Set(deltas).count >= 2 && finalText == deltas.joined(),
                                "Expected distinct Swift text deltas before the committed assistant message")
                    try await client.call("session/wait", params: ["sessionId": .string(sessionID)])
                    return deltas.count
                }
                if event["type"]?.string == "turn/end" {
                    throw SmokeFailure(message: "The streaming test ended before receiving an assistant message")
                }
            }
        }
        throw SmokeFailure(message: "The Swift event stream closed before receiving an assistant message")
    }

    private static func verifySchedule(_ client: DSHClient) async throws {
        let sessionID = try await client.createSession()
        let task = try await client.createSchedule(
            title: "Schedule smoke", prompt: "Report the simulator schedule marker.", timing: .after(seconds: 1),
            sessionID: sessionID
        )
        try require(task.status == .active && task.target.sessionId == sessionID, "The scheduled target was not saved")
        let clock = ContinuousClock()
        let timeout = clock.now + .seconds(8)
        var ended = task
        while ended.status != .ended && clock.now < timeout {
            try await clock.sleep(for: .milliseconds(100))
            ended = try await client.schedule(id: task.id)
        }
        try require(ended.status == .ended && ended.lastDelivery?.targetSessionId == sessionID,
                    "The scheduled prompt did not reach its session")
        try await client.call("session/wait", params: ["sessionId": .string(sessionID)])
        let history = try await client.scheduleDeliveries(id: task.id)
        try require(history.records.map(\.messageId) == [ended.lastDelivery?.messageId].compactMap { $0 },
                    "Expected exactly one scheduled delivery")
        try await client.removeSchedule(id: task.id, expectedUpdatedAt: ended.updatedAt)
        let remaining = try await client.schedules()
        try require(!remaining.items.contains { $0.id == task.id }, "The removed schedule remained visible")
    }

    private static func verifyLiveInput(_ client: DSHClient) async throws {
        let sessionID = try await client.createSession()
        let events = try await client.events()
        try await client.prompt("Read welcome.txt", sessionID: sessionID)
        for try await event in events where event.sessionID == sessionID && event.method == "approval/request" {
            guard let approval = event.id,
                  let editID = try await client.prompt("Original simulator input", sessionID: sessionID)["messageId"]?.string,
                  let movedID = try await client.prompt("Moved simulator input", sessionID: sessionID)["messageId"]?.string else {
                throw SmokeFailure(message: "DSH input did not return its message ID")
            }
            try await client.updateQueuedInput(editID, action: .edit("Edited simulator input"), sessionID: sessionID)
            try await client.updateQueuedInput(movedID, action: .steer, sessionID: sessionID)
            let directID = try await client.steer("Direct simulator input", sessionID: sessionID)
            let pending = try await client.pendingInput(sessionID: sessionID)
            try require(pending.nextTurn.map(\.text) == ["Edited simulator input"] &&
                        pending.nextStep.map(\.id) == [movedID, directID], "The DSH queue was not updated")
            try await client.approve(requestID: approval, decision: .allowOnce)
            let params = ["sessionId": DSHValue.string(sessionID)]
            try await client.call("session/wait", params: params)
            let history = try await client.call("session/history", params: params)
            let committed = history["events"]?.array?.compactMap { event in
                event["type"]?.string == "user/message" ? event["data"]?["id"]?.string : nil
            } ?? []
            try require(committed.filter { [movedID, directID, editID].contains($0) } == [movedID, directID, editID],
                        "DSH did not commit the steered and queued input in order")
            return
        }
        throw SmokeFailure(message: "The DSH live-input fixture did not ask for tool approval")
    }

    private static func requireNoUnapprovedWrite(in workspace: DSHWorkspace) async throws {
        let files = try await workspace.list()
        try require(!files.contains { $0.name == unapprovedFile }, "The write ran without approval")
    }

    private static func prompt(
        _ peer: DSHACPConnection, _ sessionID: String, text: String, permission: Permission? = nil,
        images: [DSHImageAttachment] = []
    ) async throws -> Reply {
        let reply = try await exchange(peer, method: "session/prompt", params: [
            "sessionId": .string(sessionID),
            "prompt": .array([.object(["type": .string("text"), "text": .string(text)])] + images.map(\.acpContent))
        ], permission: permission)
        if case .cancel = permission { return reply }
        try require(reply.result["stopReason"]?.string == "end_turn", "The ACP prompt did not finish")
        return reply
    }

    private static func exchange(
        _ peer: DSHACPConnection, method: String, params: [String: DSHValue], permission: Permission? = nil
    ) async throws -> Reply {
        let requestID = DSHValue.string(UUID().uuidString)
        try await peer.send(.object([
            "jsonrpc": .string("2.0"), "id": requestID, "method": .string(method), "params": .object(params)
        ]))
        var message = ""
        var messageUpdates = 0
        var permissionRequests = 0
        for try await frame in peer.frames {
            if frame["id"] == requestID {
                if let error = frame["error"]?["message"]?.string {
                    throw SmokeFailure(message: "\(method): \(error)")
                }
                return Reply(result: frame["result"] ?? .null, message: message,
                             messageUpdates: messageUpdates, permissionRequests: permissionRequests)
            }
            if frame["method"]?.string == "session/update",
               let update = frame["params"]?["update"], update["sessionUpdate"]?.string == "agent_message_chunk",
               let text = update["content"]?["text"]?.string {
                message += text
                messageUpdates += 1
            }
            if frame["method"]?.string == "session/request_permission" {
                guard let permission, let id = frame["id"],
                      let sessionID = params["sessionId"], sessionID == frame["params"]?["sessionId"] else {
                    throw SmokeFailure(message: "Unexpected ACP approval request")
                }
                permissionRequests += 1
                switch permission {
                case .cancel:
                    try await peer.send(.object([
                        "jsonrpc": .string("2.0"), "method": .string("session/cancel"),
                        "params": .object(["sessionId": sessionID])
                    ]))
                case .awaitTermination(let reachedApproval):
                    guard permissionRequests == 1,
                          let callID = frame["params"]?["toolCall"]?["toolCallId"]?.string else {
                        throw SmokeFailure(message: "The pending approval did not identify a single tool call")
                    }
                    try await reachedApproval(callID, messageUpdates)
                case .allow, .reject:
                    let kind: String
                    if case .allow = permission { kind = "allow_once" } else { kind = "reject_once" }
                    guard let option = frame["params"]?["options"]?.array?.first(where: {
                        $0["kind"]?.string == kind
                    }), let optionID = option["optionId"] else {
                        throw SmokeFailure(message: "Missing ACP option \(kind)")
                    }
                    try await peer.send(.object([
                        "jsonrpc": .string("2.0"), "id": id,
                        "result": .object(["outcome": .object([
                            "outcome": .string("selected"), "optionId": optionID
                        ])])
                    ]))
                }
            }
        }
        throw SmokeFailure(message: "ACP stream ended during \(method)")
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw SmokeFailure(message: message) }
    }
}
#endif
