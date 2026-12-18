import Foundation
import XCTest
@testable import DSHRuntime

@MainActor
final class TelegramBotTransportTests: XCTestCase {
    func testTelegramTransportWithOfficialDSH() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["DSH_TELEGRAM_FIXTURE_DSH"].flatMap(Int.init), let token = env["DSH_TELEGRAM_FIXTURE_DSH_TOKEN"],
              let directory = env["DSH_TELEGRAM_FIXTURE_DIRECTORY"],
              let endpoint = env["DSH_TELEGRAM_FIXTURE_HTTP"].flatMap(URL.init(string:)) else {
            throw XCTSkip("Run the synthetic Telegram and DSH loopback fixture.")
        }
        let client = try DSHClient(port: port, token: token)
        let privateDirectory = URL(fileURLWithPath: directory).appendingPathComponent("private-host", isDirectory: true)
        let bots = try DSHBots(client: client, privateDirectory: privateDirectory, accountID: "fixture", workspaceID: "one")
        let direct = try await bots.createBot(name: "Telegram private")
        let group = try await bots.createBot(name: "Telegram topic")
        let bindings: [DSHTelegramBot.Binding] = try [
            .init(chatID: 1001, allowedSenderIDs: [1001], localBotID: direct.id),
            .init(chatID: -2202, threadID: 44, allowedSenderIDs: [3303], localBotID: group.id),
        ]
        func open() throws -> DSHTelegramBot {
            try .init(client: client, bots: bots, token: "1234567890:synthetic_fixture_main_token", bindings: bindings,
                      privateDirectory: privateDirectory, accountID: "fixture", workspaceID: "one", fixtureEndpoint: endpoint)
        }

        do {
            let connector = try open()
            do {
                _ = try open()
                XCTFail("The connector accepted a second poller for the same provider bot")
            } catch let error as DSHTelegramBot.Failure { XCTAssertEqual(error, .busy) }
            let firstPoll = try await connector.poll(waitSeconds: 0)
            XCTAssertEqual(firstPoll.map(\.message.id), [101, 105])
            XCTAssertEqual(firstPoll.map(\.message.localBotID), [direct.id, group.id])
            let nextPoll = try await connector.poll(waitSeconds: 0)
            XCTAssertEqual(nextPoll, firstPoll)
            let declined = try await connector.submit(updateID: 101) { _ in false }
            XCTAssertNil(declined)
            let sessions = try await client.call("session/list", params: [:])
            XCTAssertEqual(sessions["sessions"]?.array?.count, 0)
            do {
                _ = try await connector.submit(updateID: 100) { _ in true }
                XCTFail("An unapproved Telegram sender reached the DSH session")
            } catch let error as DSHTelegramBot.Failure { XCTAssertEqual(error, .missingMessage) }

            let events = try await client.events()
            let accepted = try await connector.submit(updateID: 101) { message in
                message.chatID == 1001 && message.senderID == 1001 && message.messageID == 7 &&
                    message.text == "read welcome.txt" && message.localBotID == direct.id
            }
            let submission = try XCTUnwrap(accepted)
            XCTAssertEqual(submission.sessionID, direct.id.uuidString.lowercased())
            var ordinaryApproval = false
            for try await event in events where event.sessionID == submission.sessionID && event.method == "approval/request" {
                try await client.approve(requestID: try XCTUnwrap(event.id), decision: .reject)
                ordinaryApproval = true
                break
            }
            XCTAssertTrue(ordinaryApproval)
            try await client.call("session/wait", params: ["sessionId": .string(submission.sessionID)])
            let subsequent = try await bots.submit("Unrelated later local prompt", to: .direct(bot: direct.id))
            try await client.call("session/wait", params: ["sessionId": .string(subsequent.sessionID)])
            let declinedReply = try await connector.sendReply(updateID: 101) { preview in
                XCTAssertEqual(preview.incoming.chatID, 1001)
                XCTAssertTrue(preview.text.hasPrefix("工具调用已返回。"))
                return false
            }
            XCTAssertNil(declinedReply)
        }

        do {
            let connector = try open()
            let restored = await connector.inbox()
            XCTAssertEqual(restored.map(\.status), [.readyForReply, .awaitingReview])
            let message = try await connector.sendReply(updateID: 101) { preview in
                preview.incoming.messageID == 7 && preview.text.hasPrefix("工具调用已返回。")
            }
            XCTAssertEqual(message, 71)
            let accepted = try await connector.submit(updateID: 105) { item in
                item.chatID == -2202 && item.threadID == 44 && item.localBotID == group.id
            }
            XCTAssertEqual(accepted?.sessionID, group.id.uuidString.lowercased())
            do {
                _ = try await connector.sendReply(updateID: 105) { preview in preview.text == "设备测试答复已完成。" }
                XCTFail("Expected the synthetic send response to be ambiguous")
            } catch let error as DSHTelegramBot.Failure { XCTAssertEqual(error, .rejected(503)) }
        }

        let connector = try open()
        let reopened = await connector.inbox()
        XCTAssertEqual(reopened.map(\.status), [.deliveryUncertain])
        do {
            _ = try await connector.sendReply(updateID: 105) { _ in true }
            XCTFail("An uncertain Telegram response was sent again")
        } catch let error as DSHTelegramBot.Failure { XCTAssertEqual(error, .missingMessage) }
        try await connector.discard(updateID: 105)
        let empty = try await connector.poll(waitSeconds: 0)
        XCTAssertTrue(empty.isEmpty)

        let redirect = try DSHTelegramHTTP(token: "1234567890:synthetic_fixture_redirect_token", fixtureEndpoint: endpoint)
        do {
            _ = try await redirect.poll(offset: nil, timeout: 0)
            XCTFail("The Telegram transport followed a redirect")
        } catch let error as DSHTelegramBot.Failure { XCTAssertEqual(error, .rejected(307)) }
        let oversized = try DSHTelegramHTTP(token: "1234567890:synthetic_fixture_oversized_token", fixtureEndpoint: endpoint)
        do {
            _ = try await oversized.poll(offset: nil, timeout: 0)
            XCTFail("The Telegram transport opened an unbounded response")
        } catch let error as DSHTelegramBot.Failure { XCTAssertEqual(error, .responseLimit) }
    }
}
