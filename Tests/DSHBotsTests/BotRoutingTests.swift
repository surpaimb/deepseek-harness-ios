import Foundation
import XCTest
@testable import DSHRuntime

@MainActor
final class BotRoutingTests: XCTestCase {
    func testStoredBotLookupWithoutClientRequiresCurrentAccountAndWorkspace() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let rpc: DSHBots.RPC = { _, _ in
            XCTFail("Listing or creating Bot metadata issued a DSH request")
            throw DSHBotsError.notFound
        }

        let empty = try DSHBots.storedBots(privateDirectory: directory, accountID: "one", workspaceID: "project-a")
        XCTAssertTrue(empty.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))

        let local = try DSHBots(privateDirectory: directory, accountID: "one", workspaceID: "project-a", rpc: rpc)
        let first = try await local.createBot(name: "Research")
        let duplicate = try await local.createBot(name: "Research")
        let otherAccount = try DSHBots(privateDirectory: directory, accountID: "two", workspaceID: "project-a", rpc: rpc)
        let accountBot = try await otherAccount.createBot(name: "Research")
        let otherWorkspace = try DSHBots(privateDirectory: directory, accountID: "one", workspaceID: "project-b", rpc: rpc)
        let workspaceBot = try await otherWorkspace.createBot(name: "Research")

        XCTAssertEqual(try DSHBots.storedBots(privateDirectory: directory, accountID: "one", workspaceID: "project-a"),
                       [first, duplicate])
        XCTAssertEqual(try DSHBots.storedBots(privateDirectory: directory, accountID: "two", workspaceID: "project-a"),
                       [accountBot])
        XCTAssertEqual(try DSHBots.storedBots(privateDirectory: directory, accountID: "one", workspaceID: "project-b"),
                       [workspaceBot])
        let session = try await local.sessionID(for: .direct(bot: duplicate.id))
        XCTAssertEqual(session, duplicate.id.uuidString.lowercased())
        XCTAssertNotEqual(session, first.id.uuidString.lowercased())
    }

    func testRoutesPersistAndRequireGroupMembership() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let rpc: DSHBots.RPC = { _, _ in
            XCTFail("Route metadata should not issue a DSH request")
            throw DSHBotsError.notFound
        }
        let local = try DSHBots(privateDirectory: directory, accountID: "one", workspaceID: "project-a", rpc: rpc)
        let alpha = try await local.createBot(name: "Alpha")
        let bravo = try await local.createBot(name: "Bravo")
        let charlie = try await local.createBot(name: "Charlie")
        let group = try await local.createGroup(name: "Pair", members: [alpha.id, bravo.id])
        let original = try await local.sessionID(for: .group(group: group.id, member: alpha.id))
        let reopened = try DSHBots(privateDirectory: directory, accountID: "one", workspaceID: "project-a", rpc: rpc)
        let otherWorkspace = try DSHBots(privateDirectory: directory, accountID: "one", workspaceID: "project-b", rpc: rpc)
        let restored = try await reopened.sessionID(for: .group(group: group.id, member: alpha.id))
        let unscoped = try await reopened.sessionID(for: .direct(bot: alpha.id))
        XCTAssertEqual(restored, original)
        XCTAssertNotEqual(restored, unscoped)
        let otherGroups = await otherWorkspace.groups()
        XCTAssertTrue(otherGroups.isEmpty)
        do {
            _ = try await otherWorkspace.sessionID(for: .group(group: group.id, member: alpha.id))
            XCTFail("The other workspace could read the member session ID")
        } catch let error as DSHBotsError { XCTAssertEqual(error, .notFound) }
        do {
            _ = try await reopened.submit("Out of group", to: .group(group: group.id, member: charlie.id))
            XCTFail("Expected a missing member error")
        } catch let error as DSHBotsError { XCTAssertEqual(error, .notFound) }
    }

    func testGroupRoutesWithOfficialLoopbackDSH() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["DSH_BOT_FIXTURE_PHASE"] != "resume" else { throw XCTSkip("The routing test runs before the restart.") }
        guard let value = env["DSH_BOT_FIXTURE_PORT"], let port = Int(value),
              let token = env["DSH_BOT_FIXTURE_TOKEN"], let directory = env["DSH_BOT_FIXTURE_DIRECTORY"] else {
            throw XCTSkip("Run the loopback Bot fixture.")
        }
        let client = try DSHClient(port: port, token: token)
        let privateDirectory = URL(fileURLWithPath: directory).appendingPathComponent("accounts")
        let bots = try DSHBots(client: client, privateDirectory: privateDirectory, accountID: "fixture-a", workspaceID: "project-a")
        let first = try await bots.createBot(name: "Planner")
        let second = try await bots.createBot(name: "Reviewer")
        let group = try await bots.createGroup(name: "Current project", members: [first.id, second.id])
        let other = try await bots.createGroup(name: "Other project", members: [first.id, second.id])

        let direct = try await bots.submit("private-direct-fixture", to: .direct(bot: first.id))
        try await client.call("session/wait", params: ["sessionId": .string(direct.sessionID)])
        let firstReply = try await bots.submit("group-shared-fixture", to: .group(group: group.id, member: first.id))
        let firstTurn = try await bots.collect(group: group.id)
        XCTAssertEqual(firstTurn.userText, "group-shared-fixture")
        XCTAssertEqual(firstTurn.memberID, first.id)

        // Reopen the local index, then route a prompt to a different member's actual DSH session.
        let reopened = try DSHBots(client: client, privateDirectory: privateDirectory, accountID: "fixture-a", workspaceID: "project-a")
        let secondReply = try await reopened.submit("verify-context-fixture", to: .group(group: group.id, member: second.id))
        let secondTurn = try await reopened.collect(group: group.id)
        let events = try await client.events()
        let otherReply = try await reopened.submit("other-room-fixture: read welcome.txt",
                                                   to: .group(group: other.id, member: first.id))
        var requestedApproval = false
        for try await event in events where event.sessionID == otherReply.sessionID && event.method == "approval/request" {
            let approval = try XCTUnwrap(event.id)
            let pending = try await reopened.pendingMember(group: other.id)
            XCTAssertEqual(pending, first.id)
            do {
                _ = try await reopened.submit("Do not send while an approval is pending",
                                               to: .group(group: other.id, member: second.id))
                XCTFail("The group accepted a second turn while waiting for approval")
            } catch let error as DSHBotsError { XCTAssertEqual(error, .pendingGroupTurn) }
            try await client.approve(requestID: approval, decision: .reject)
            requestedApproval = true
            break
        }
        XCTAssertTrue(requestedApproval)
        _ = try await reopened.collect(group: other.id)
        XCTAssertEqual(Set([direct.sessionID, firstReply.sessionID, secondReply.sessionID, otherReply.sessionID]).count, 4)
        XCTAssertEqual(secondTurn.memberID, second.id)

        let groups = await reopened.groups()
        XCTAssertEqual(groups.map(\.id), [group.id, other.id])
        let shared = try await reopened.transcript(group: group.id)
        XCTAssertEqual(shared.map(\.id), [firstTurn.id, secondTurn.id])
        let savedDirect = try await reopened.sessionID(for: .direct(bot: first.id))
        XCTAssertEqual(savedDirect, direct.sessionID)
        let otherAccount = try DSHBots(client: client, privateDirectory: privateDirectory, accountID: "fixture-b", workspaceID: "project-a")
        let isolated = await otherAccount.groups()
        XCTAssertTrue(isolated.isEmpty)

        let secondWire = try await historyPayload(client, session: secondReply.sessionID, id: secondReply.messageID)
        XCTAssertTrue(secondWire.contains("group-shared-fixture"))
        XCTAssertFalse(secondWire.contains("private-direct-fixture"))
        let otherWire = try await historyPayload(client, session: otherReply.sessionID, id: otherReply.messageID)
        XCTAssertFalse(otherWire.contains("group-shared-fixture"))

        let hasSearch = try await reopened.groupSearchAvailable()
        XCTAssertTrue(hasSearch)
        let historyBeforeSearch = try await client.call("session/history", params: ["sessionId": .string(firstReply.sessionID)])
        let results = try await reopened.searchGroupTranscript(group: group.id, query: "GROUP-SHARED-FIXTURE")
        let firstMessage = try XCTUnwrap(results.hits.first { $0.id.turnID == firstTurn.id && $0.id.author == .user })
        XCTAssertEqual(firstMessage.message.text, firstTurn.userText)
        XCTAssertEqual(firstMessage.next?.text, firstTurn.reply)
        XCTAssertNil(firstMessage.previous)
        let previousResults = try await reopened.searchGroupTranscript(group: group.id, query: "group", before: firstMessage.id)
        XCTAssertTrue(previousResults.hits.isEmpty)
        let privateResults = try await reopened.searchGroupTranscript(group: group.id, query: "private-direct-fixture")
        XCTAssertTrue(privateResults.hits.isEmpty)
        let otherRoomResults = try await reopened.searchGroupTranscript(group: other.id, query: "group-shared-fixture")
        XCTAssertTrue(otherRoomResults.hits.isEmpty)
        do {
            _ = try await reopened.searchGroupTranscript(group: other.id, query: "group", before: firstMessage.id)
            XCTFail("A search cursor from another group was accepted")
        } catch let error as DSHBotsError { XCTAssertEqual(error, .notFound) }
        do {
            _ = try await otherAccount.searchGroupTranscript(group: group.id, query: "group")
            XCTFail("Another account could search this group")
        } catch let error as DSHBotsError { XCTAssertEqual(error, .notFound) }
        let historyAfterSearch = try await client.call("session/history", params: ["sessionId": .string(firstReply.sessionID)])
        XCTAssertEqual(historyAfterSearch, historyBeforeSearch)

        let archiveGroup = try await reopened.createGroup(name: "Archive", members: [first.id, second.id])
        let oldest = "archival-oldest-marker"
        var latest: DSHBotSubmission?
        for index in 0...13 {
            let member = index == 13 ? second.id : first.id
            latest = try await reopened.submit(index == 0 ? oldest : "archive entry \(index)",
                                               to: .group(group: archiveGroup.id, member: member))
            _ = try await reopened.collect(group: archiveGroup.id)
        }
        let archiveMatches = try await reopened.searchGroupTranscript(group: archiveGroup.id, query: oldest)
        XCTAssertTrue(archiveMatches.hits.contains { $0.message.text == oldest })
        let latestArchived = try XCTUnwrap(latest)
        let latestWire = try await historyPayload(client, session: latestArchived.sessionID, id: latestArchived.messageID)
        XCTAssertFalse(latestWire.contains(oldest))

        let beforeShutdown = try await reopened.submit("recover-after-engine-relaunch", to: .group(group: group.id, member: second.id))
        try await client.call("session/wait", params: ["sessionId": .string(beforeShutdown.sessionID)])
    }

    func testGroupCollectsCompletedTurnAfterEngineRestart() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["DSH_BOT_FIXTURE_PHASE"] == "resume",
              let value = env["DSH_BOT_FIXTURE_PORT"], let port = Int(value),
              let token = env["DSH_BOT_FIXTURE_TOKEN"], let directory = env["DSH_BOT_FIXTURE_DIRECTORY"] else {
            throw XCTSkip("Run the loopback Bot fixture with a runtime restart.")
        }
        let client = try DSHClient(port: port, token: token)
        let bots = try DSHBots(client: client, privateDirectory: URL(fileURLWithPath: directory).appendingPathComponent("accounts"),
                               accountID: "fixture-a", workspaceID: "project-a")
        let groups = await bots.groups()
        let group = try XCTUnwrap(groups.first)
        let restored = try await bots.collect(group: group.id)
        XCTAssertEqual(restored.userText, "recover-after-engine-relaunch")
        let transcript = try await bots.transcript(group: group.id)
        XCTAssertEqual(transcript.count, 3)
        XCTAssertEqual(transcript.last, restored)
        let results = try await bots.searchGroupTranscript(group: group.id, query: "recover-after-engine-relaunch")
        XCTAssertTrue(results.hits.contains { $0.id.turnID == restored.id && $0.id.author == .user })
    }

    private func historyPayload(_ client: DSHClient, session: String, id: String) async throws -> String {
        let history = try await client.call("session/history", params: ["sessionId": .string(session)])
        let event = history["events"]?.array?.first { $0["type"]?.string == "user/message" && $0["data"]?["id"]?.string == id }
        return try XCTUnwrap(event?["data"]?["content"]?.array?.first?["text"]?.string)
    }
}
