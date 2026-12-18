#if DEBUG && targetEnvironment(simulator)
import DSHRuntime
import Foundation
#if canImport(DSHNativeMath)
import DSHNativeMath
#endif
#if canImport(DSHSwiftTermTerminal)
import DSHSwiftTermTerminal
#endif

@MainActor
enum VerificationPresentationSmoke {
    private struct Missing: LocalizedError {
        let component: String
        var errorDescription: String? { "Combined app check failed for \(component)." }
    }

    static func run(client: DSHClient, marker: String, workspace: DSHWorkspace, reportDirectory: URL) async throws -> [String: Bool] {
        var results: [String: Bool] = [:]
        #if canImport(DSHSwiftTermTerminal)
        let terminal = DSHWorkspaceTerminalController(client: client)
        try await terminal.loadCommands()
        let termOutput = try await terminal.run(.init(command: "cat", arguments: ["welcome.txt"], workspaceFiles: ["welcome.txt"]))
        guard termOutput.exitCode == 0, termOutput.stdout == marker, terminal.visibleText.contains(marker) else {
            throw Missing(component: "SwiftTerm")
        }
        results["SwiftTerm"] = true
        #endif

        #if canImport(DSHNativeMath)
        let content = #"Native $x^2$ `skip $y$` and \[\boxed{4}\]"#
        let formulas = VerificationMathView.Formula.extract(from: content)
        guard formulas.map(\.latex) == ["x^2", #"\boxed{4}"#],
              DSHNativeMathFormula(formulas[0].latex).backend == .swiftMath,
              DSHNativeMathFormula(formulas[1].latex).backend == .kaTeX,
              FileManager.default.fileExists(atPath: DSHNativeMathFormula.licenseDirectory.appendingPathComponent("Font-Notices.txt").path) else {
            throw Missing(component: "SwiftMath")
        }
        results["SwiftMath"] = true
        #endif

        #if canImport(DSHAEC3)
        let wav = DSHWorkspaceEchoFilter.PCMTrack.encode(samples: [Int16](repeating: 0, count: 1_603), rate: .hz16000)
        try await workspace.write(wav, to: "echo-smoke-reference.wav")
        try await workspace.write(wav, to: "echo-smoke-capture.wav")
        let filtered = try await DSHWorkspaceEchoFilter(workspace: workspace)
            .filter(renderPath: "echo-smoke-reference.wav", capturePath: "echo-smoke-capture.wav", delayMilliseconds: 40)
        let output = try DSHWorkspaceEchoFilter.PCMTrack(await workspace.read(filtered, maxBytes: 4_096))
        guard output.samples.count == 1_603, output.samples.allSatisfy({ $0 == 0 }), output.rate == .hz16000 else {
            throw Missing(component: "AEC3")
        }
        results["AEC3"] = true
        #endif

        #if DSH_NATIVE_MEDIA
        if let python = VerificationNativeMediaTools().pythonPackages(workspace: workspace) {
            let before = try await python.catalog()
            let installed = try await python.install()
            let encoded = try await python.encodeDomain("bücher.example")
            let removed = try await python.remove()
            guard before.available, before.pipVersion == "26.2.2", !before.installed, installed.installed,
                  encoded == "xn--bcher-kva.example", !removed.installed else {
                throw Missing(component: "offline CPython pip")
            }
            results["CPythonOfflinePip"] = true
        }
        let source = "import csv, sys\nfields = next(csv.reader(sys.stdin))\nprint('|'.join(fields))\n"
        try await workspace.write(Data(source.utf8), to: "workspace-python-fixture.py")
        let script = try await DSHWorkspacePython.select("workspace-python-fixture.py", in: workspace)
        let scriptResult = try await script.run(stdin: "alpha,雪,42\n")
        guard scriptResult.status == .exited, scriptResult.exitCode == 0, scriptResult.stdout == "alpha|雪|42\n" else {
            throw Missing(component: "selected workspace Python script")
        }
        results["IsolatedWorkspacePython"] = true
        #endif

        let packages = try await client.offlinePackages()
        if packages.available {
            let id = "spdx-licenses"
            let installed = try await client.installOfflinePackage(id)
            let identifiers = try await client.readOfflinePackageAsset("index.json", packageID: id)
            let removed = try await client.removeOfflinePackage(id)
            guard packages.managerVersion == "11.28.5", installed.packages.contains(where: { $0.id == id && $0.installed }),
                  identifiers.contains("MIT"), removed.packages.contains(where: { $0.id == id && !$0.installed }) else {
                throw Missing(component: "pnpm")
            }
            results["pnpm"] = true
        }
        if try await client.officialCLIDiagnosticsAvailable() {
            let version = try await client.readOfficialCLIDiagnostic(.version)
            let yaml = try await client.readOfficialCLIDiagnostic(.headlessDefaults)
            guard version.trimmingCharacters(in: .whitespacesAndNewlines) == "0.2.2-rc.5",
                  yaml.contains("@deepseek-ai/dsh-headless") else {
                throw Missing(component: "official DSH CLI")
            }
            results["OfficialDSHCLI"] = true
        }
        if try await client.officialHeadlessAvailable() {
            let session = try await client.prepareOfficialHeadlessSession()
            let approvals = try await client.events()
            async let approved: Bool = approveHeadlessRead(approvals, client: client, session: session)
            let run = try await client.runOfficialHeadless("Read welcome.txt", sessionID: session, format: .json)
            guard try await approved, run.exitCode == 0, run.stdout.contains(#""type":"tool_result""#),
                  run.stdout.contains(#""type":"final""#), run.stdout.contains(marker) else {
                throw Missing(component: "official DSH one-shot CLI task")
            }
            try Data(session.utf8).write(to: reportDirectory.appendingPathComponent("official-headless-session"), options: .atomic)
            results["OfficialDSHHeadless"] = true
        }
        let bots = try DSHBots(client: client, privateDirectory: reportDirectory, accountID: "fixture", workspaceID: "fixture")
        if try await bots.dsBotInvitePreviewAvailable() {
            let first = try await bots.createBot(name: "Planner")
            let second = try await bots.createBot(name: "Reviewer")
            let group = try await bots.createGroup(name: "Fixture team", members: [first.id, second.id])
            let plan = try await bots.planGroupInvite(group: group.id, mode: .everyone, admin: second.id)
            guard plan.members == [second.id, first.id], plan.ordered else { throw Missing(component: "DS Bot") }
            results["DSBotInviteRouting"] = true
            let destination = DSHBotDestination.group(group: group.id, member: second.id)
            let opened = try await bots.open(destination)
            let submitted = try await bots.submit("group-shared-fixture", to: destination)
            let reopened = try DSHBots(client: client, privateDirectory: reportDirectory, accountID: "fixture", workspaceID: "fixture")
            let pending = try await reopened.pendingMember(group: group.id)
            let completed = try await reopened.collect(group: group.id)
            let transcript = try await reopened.transcript(group: group.id)
            guard opened == submitted.sessionID, pending == second.id, completed.memberID == second.id,
                  completed.userText == "group-shared-fixture", !completed.reply.isEmpty, transcript == [completed] else {
                throw Missing(component: "local Bot group turn")
            }
            results["LocalBotGroupTurn"] = true
            let round = try await reopened.beginOrderedRound(group: group.id, text: "ordered-group-fixture", admin: second.id) { $0 == plan }
            guard let round, round.nextMember == second.id else { throw Missing(component: "confirmed DS Bot roster") }
            // Leave one completed model reply uncollected before the app is terminated.
            let step = try await reopened.advanceOrderedRound(group: group.id, roundID: round.id)
            _ = try await client.call("session/wait", params: ["sessionId": .string(submitted.sessionID)])
            guard step.pendingMember == second.id, step.completedMembers.isEmpty else {
                throw Missing(component: "first DS Bot round member")
            }
            try Data(group.id.uuidString.utf8).write(to: reportDirectory.appendingPathComponent("ordered-bot-group"), options: .atomic)
            results["OrderedBotRoundStarted"] = true
        }
        return results
    }

    static func resumeBotRound(client: DSHClient, reportDirectory: URL) async throws -> [String: Bool]? {
        let router = try DSHBots(client: client, privateDirectory: reportDirectory, accountID: "fixture", workspaceID: "fixture")
        guard try await router.dsBotInvitePreviewAvailable() else { return nil }
        let file = reportDirectory.appendingPathComponent("ordered-bot-group")
        guard let group = UUID(uuidString: try String(contentsOf: file, encoding: .utf8)),
              let round = try await router.orderedRound(group: group), round.members.count == 2,
              round.pendingMember == round.members.first else { throw Missing(component: "persistent DS Bot roster") }
        let first = try await router.advanceOrderedRound(group: group, roundID: round.id)
        guard first.completedMembers == [round.members[0]], first.nextMember == round.members[1] else {
            throw Missing(component: "recovered DS Bot first reply")
        }
        let second = try await router.advanceOrderedRound(group: group, roundID: round.id)
        guard second.pendingMember == round.members[1] else { throw Missing(component: "second DS Bot recipient") }
        let final = try await router.advanceOrderedRound(group: group, roundID: round.id)
        let turns = try await router.transcript(group: group).filter { $0.userText == "ordered-group-fixture" }
        guard final.completed, final.pendingMember == nil, turns.map(\.memberID) == round.members,
              turns.map(\.reply) == ["Ordered Reviewer reply", "Planner received Reviewer reply"] else {
            throw Missing(component: "ordered DS Bot context and duplicate prevention")
        }
        return ["OrderedBotRoundReplayed": true, "OrderedBotSharedContext": true]
    }

    static func resumeHeadless(client: DSHClient, marker: String, reportDirectory: URL) async throws -> [String: Bool]? {
        guard try await client.officialHeadlessAvailable() else { return nil }
        let file = reportDirectory.appendingPathComponent("official-headless-session")
        let session = try String(contentsOf: file, encoding: .utf8)
        let response = try await client.runOfficialHeadless("Verify saved simulator smoke context", sessionID: session)
        guard response.exitCode == 0, response.stdout.contains(marker) else { throw Missing(component: "official DSH one-shot resume") }
        return ["OfficialDSHHeadlessReplay": true]
    }

    private static func approveHeadlessRead(_ events: AsyncThrowingStream<DSHMessage, Error>, client: DSHClient, session: String) async throws -> Bool {
        for try await event in events where event.method == "approval/request" && event.sessionID == session {
            guard event.params?["toolName"]?.string == "read_workspace_text", let request = event.id else { return false }
            try await client.approve(requestID: request, decision: .allowOnce)
            return true
        }
        return false
    }
}
#endif
