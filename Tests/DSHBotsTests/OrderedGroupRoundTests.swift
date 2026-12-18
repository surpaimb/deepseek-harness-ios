import Foundation
import XCTest
@testable import DSHRuntime

@MainActor
final class OrderedGroupRoundTests: XCTestCase {
    func testConfirmedRosterRecoversUncertainDeliveryAndCollectsInOrder() async throws {
        let fixture = try await Fixture()
        defer { fixture.clean() }
        let (router, group, first, second) = fixture.routes
        let declined = try await router.beginOrderedRound(group: group.id, text: "Review the plan", admin: second.id) { plan in
            XCTAssertEqual(plan.members, [second.id, first.id])
            return false
        }
        XCTAssertNil(declined)
        let initiallySaved = try await router.orderedRound(group: group.id)
        XCTAssertNil(initiallySaved)

        let started = try await router.beginOrderedRound(group: group.id, text: "Review the plan", admin: second.id) { plan in
            XCTAssertTrue(plan.ordered)
            XCTAssertEqual(plan.members, [second.id, first.id])
            return true
        }
        let round = try XCTUnwrap(started)
        XCTAssertEqual(round.nextMember, second.id)
        let beforeConfirmationDispatch = await fixture.service.prompts
        XCTAssertTrue(beforeConfirmationDispatch.isEmpty)
        do {
            _ = try await router.submit("Interleave", to: .group(group: group.id, member: first.id))
            XCTFail("The manual prompt displaced a confirmed round")
        } catch let error as DSHBotsError { XCTAssertEqual(error, .pendingGroupTurn) }

        let secondSession = try await router.sessionID(for: .group(group: group.id, member: second.id))
        await fixture.service.nextReceipt(.lostAfterAcceptance)
        do {
            _ = try await router.advanceOrderedRound(group: group.id, roundID: round.id) { session in
                XCTAssertEqual(session, secondSession)
            }
            XCTFail("The fixture should lose the first receipt")
        } catch FakeBotService.DeliveryError.receiptLost {}

        let reopened = try fixture.reopen()
        let pending = try await reopened.orderedRound(group: group.id)
        XCTAssertEqual(pending?.pendingMember, second.id)
        let recovered = try await reopened.advanceOrderedRound(group: group.id, roundID: round.id) { _ in
            XCTFail("Recovering a journal entry must not submit another prompt")
        }
        XCTAssertEqual(recovered.completedMembers, [second.id])
        XCTAssertEqual(recovered.nextMember, first.id)
        let afterRecovery = await fixture.service.prompts
        XCTAssertEqual(afterRecovery.map(\.session), [secondSession])

        let firstSession = try await reopened.sessionID(for: .group(group: group.id, member: first.id))
        let running = try await reopened.advanceOrderedRound(group: group.id, roundID: round.id) { session in
            XCTAssertEqual(session, firstSession)
        }
        XCTAssertEqual(running.pendingMember, first.id)
        let prompts = await fixture.service.prompts
        XCTAssertEqual(prompts.map(\.session), [secondSession, firstSession])
        XCTAssertTrue(prompts[1].text.contains("Visible reply 1"))
        let finished = try await reopened.advanceOrderedRound(group: group.id, roundID: round.id)
        XCTAssertTrue(finished.completed)
        XCTAssertEqual(finished.completedMembers, [second.id, first.id])

        let afterFinish = try fixture.reopen()
        let settled = try await afterFinish.advanceOrderedRound(group: group.id, roundID: round.id) { _ in
            XCTFail("An already completed round cannot send again")
        }
        XCTAssertEqual(settled, finished)
        let transcript = try await afterFinish.transcript(group: group.id)
        XCTAssertEqual(transcript.map(\.memberID), [second.id, first.id])
        XCTAssertEqual(transcript.map(\.reply), ["Visible reply 1", "Visible reply 2"])
    }

    func testStopDuringHostFocusPreventsSubmission() async throws {
        let fixture = try await Fixture()
        defer { fixture.clean() }
        let (router, group, _, _) = fixture.routes
        let started = try await router.beginOrderedRound(group: group.id, text: "Review") { _ in true }
        let round = try XCTUnwrap(started)
        let gate = Gate()
        let advancing = Task {
            try await router.advanceOrderedRound(group: group.id, roundID: round.id) { _ in await gate.pause() }
        }
        await gate.waitForPause()
        let stopped = try await router.stopOrderedRound(group: group.id, roundID: round.id)
        XCTAssertTrue(stopped.stopped)
        XCTAssertNil(stopped.pendingMember)
        await gate.release()
        let afterFocus = try await advancing.value
        XCTAssertEqual(afterFocus, stopped)
        let reopened = try fixture.reopen()
        let stillStopped = try await reopened.advanceOrderedRound(group: group.id, roundID: round.id)
        XCTAssertEqual(stillStopped, stopped)
        let prompts = await fixture.service.prompts
        XCTAssertTrue(prompts.isEmpty)
    }

    func testStopWhileAwaitingReplyPreservesOnlyTheActiveMember() async throws {
        let fixture = try await Fixture()
        defer { fixture.clean() }
        let (router, group, first, _) = fixture.routes
        let started = try await router.beginOrderedRound(group: group.id, text: "Review") { _ in true }
        let round = try XCTUnwrap(started)
        _ = try await router.advanceOrderedRound(group: group.id, roundID: round.id)
        let gate = Gate()
        await fixture.service.setWaitGate(gate)
        let collecting = Task { try await router.advanceOrderedRound(group: group.id, roundID: round.id) }
        await gate.waitForPause()
        let stopped = try await router.stopOrderedRound(group: group.id, roundID: round.id)
        XCTAssertEqual(stopped.pendingMember, first.id)
        XCTAssertNil(stopped.nextMember)
        XCTAssertTrue(stopped.stopped)
        await gate.release()
        let afterReply = try await collecting.value
        XCTAssertEqual(afterReply.completedMembers, [first.id])
        XCTAssertNil(afterReply.pendingMember)
        XCTAssertNil(afterReply.nextMember)
        XCTAssertTrue(afterReply.stopped)
        let reopened = try fixture.reopen()
        let stillStopped = try await reopened.advanceOrderedRound(group: group.id, roundID: round.id)
        XCTAssertEqual(stillStopped, afterReply)
        let prompts = await fixture.service.prompts
        XCTAssertEqual(prompts.count, 1)
    }

    func testClearingUnsentPendingStopsRoundWithoutRetry() async throws {
        let fixture = try await Fixture()
        defer { fixture.clean() }
        let (router, group, first, _) = fixture.routes
        let started = try await router.beginOrderedRound(group: group.id, text: "Review") { _ in true }
        let round = try XCTUnwrap(started)
        await fixture.service.nextReceipt(.lostBeforeAcceptance)
        do {
            _ = try await router.advanceOrderedRound(group: group.id, roundID: round.id)
            XCTFail("The fixture should reject transport before acceptance")
        } catch FakeBotService.DeliveryError.receiptLost {}
        let reopened = try fixture.reopen()
        let pending = try await reopened.orderedRound(group: group.id)
        XCTAssertEqual(pending?.pendingMember, first.id)
        do {
            _ = try await reopened.advanceOrderedRound(group: group.id, roundID: round.id)
            XCTFail("An uncertain pending cannot be automatically resent")
        } catch let error as DSHBotsError { XCTAssertEqual(error, .interruptedTurn) }
        try await reopened.clearPendingTurn(group: group.id)
        let stopped = try await reopened.advanceOrderedRound(group: group.id, roundID: round.id)
        XCTAssertTrue(stopped.stopped)
        XCTAssertNil(stopped.pendingMember)
        XCTAssertTrue(stopped.completedMembers.isEmpty)
        let prompts = await fixture.service.prompts
        XCTAssertTrue(prompts.isEmpty)
    }
}

private struct Fixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let service = FakeBotService()
    let routes: (DSHBots, DSHBotGroup, DSHBot, DSHBot)

    init() async throws {
        let router = try Self.open(directory, service)
        let first = try await router.createBot(name: "Planner")
        let second = try await router.createBot(name: "Reviewer")
        let group = try await router.createGroup(name: "Project group", members: [first.id, second.id])
        routes = (router, group, first, second)
    }

    func reopen() throws -> DSHBots { try Self.open(directory, service) }

    func clean() { try? FileManager.default.removeItem(at: directory) }

    private static func open(_ directory: URL, _ service: FakeBotService) throws -> DSHBots {
        try DSHBots(privateDirectory: directory, accountID: "test", workspaceID: "project") {
            try await service.call($0, $1)
        }
    }
}

private actor FakeBotService {
    enum Delivery { case accepted, lostBeforeAcceptance, lostAfterAcceptance }
    enum DeliveryError: Error { case receiptLost }

    struct Prompt {
        let session: String
        let text: String
    }

    private(set) var prompts: [Prompt] = []
    private var delivery: Delivery = .accepted
    private var gate: Gate?
    private var histories: [String: [DSHValue]] = [:]

    func setWaitGate(_ gate: Gate) { self.gate = gate }
    func nextReceipt(_ result: Delivery) { delivery = result }

    func call(_ method: String, _ parameters: [String: DSHValue]) async throws -> DSHValue {
        switch method {
        case "ds-bot/group/invite":
            XCTAssertEqual(parameters["mode"]?.string, "everyone")
            guard let members = parameters["members"]?.array else { throw DSHBotsError.invalidInput }
            let admin = parameters["admin"].flatMap { members.contains($0) ? $0 : nil }
            let ordered = admin.map { [ $0 ] + members.filter { $0 != admin } } ?? members
            return .object(["members": .array(ordered), "ordered": .bool(true), "reason": .string("user_everyone")])
        case "session/status/get":
            return .object(["status": .string("idle")])
        case "session/wait":
            let paused = gate
            gate = nil
            await paused?.pause()
            return .object([:])
        case "session/prompt":
            guard let session = parameters["sessionId"]?.string,
                  let text = parameters["contentBlocks"]?.array?.first?["text"]?.string else { throw DSHBotsError.invalidInput }
            let result = delivery
            delivery = .accepted
            if result == .lostBeforeAcceptance { throw DeliveryError.receiptLost }
            prompts.append(Prompt(session: session, text: text))
            let id = UUID().uuidString
            let user = event("user/message", ["id": .string(id), "content": .array([textBlock(text)])])
            let assistant = event("assistant/message", ["message": .object(["content": .array([textBlock("Visible reply \(prompts.count)")])])])
            histories[session, default: []] += [user, assistant, event("turn/end", ["reason": .object(["kind": .string("completed")])])]
            if result == .lostAfterAcceptance { throw DeliveryError.receiptLost }
            return .object(["messageId": .string(id)])
        case "session/history":
            let events = histories[parameters["sessionId"]?.string ?? ""] ?? []
            return .object(["events": .array(events), "nextOffset": .integer(events.count)])
        default:
            XCTFail("Unexpected RPC \(method)")
            throw DSHBotsError.invalidInput
        }
    }

    private func event(_ type: String, _ data: [String: DSHValue]) -> DSHValue {
        .object(["type": .string(type), "data": .object(data)])
    }

    private func textBlock(_ text: String) -> DSHValue { .object(["type": .string("text"), "text": .string(text)]) }
}

private actor Gate {
    private var paused: CheckedContinuation<Void, Never>?
    private var waiting: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation {
            paused = $0
            waiting?.resume()
            waiting = nil
        }
    }

    func waitForPause() async {
        if paused == nil { await withCheckedContinuation { waiting = $0 } }
    }

    func release() {
        paused?.resume()
        paused = nil
    }
}
