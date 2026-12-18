import XCTest
@testable import DSHRuntime

final class DSHConversationShareHistoryTests: XCTestCase {
    func testReadsAcrossPagesAndReturnsOnlyCompletedVisibleMessages() async throws {
        var events = Array(repeating: DSHValue.object(["type": .string("unrelated")]), count: 98)
        events += [
            event("turn/start", seq: 98, ["turn": .integer(1)]),
            user("visible prompt", kind: "user"),
            user("hidden agent context", kind: "runtime-context"),
            user("hidden goal", kind: "goal-continuation"),
            event("assistant/message", ["turn": .integer(2), "message": .object(["content": .array([text("other turn")])])]),
            event("assistant/message", ["turn": .integer(1), "message": .object([
                "content": .array([.object(["type": .string("reasoning"), "text": .string("hidden reasoning")]),
                                   text("visible reply"), .object(["type": .string("image"), "text": .string("attachment")])])
            ])]),
            event("turn/end", ["turn": .integer(1)]),
            event("turn/start", seq: 105, ["turn": .integer(2)]),
            user("still running", kind: "user")
        ]
        let archive = events
        let history = try await DSHConversationShareHistory.read { offset, limit in
            let selected = Array(archive.dropFirst(offset).prefix(limit))
            return .object(["events": .array(selected), "nextOffset": .integer(offset + selected.count)])
        }
        XCTAssertEqual(history.omittedTurnCount, 0)
        XCTAssertEqual(history.turns, [.init(id: "98", messages: [.init(role: .user, text: "visible prompt"),
                                                                  .init(role: .assistant, text: "visible reply")])])
    }

    func testOmitsOversizedAndOldTurnsBeforeSelection() async throws {
        let events = (0...33).flatMap { index in
            [event("turn/start", seq: index * 3, ["turn": .integer(index)]),
             user(index == 18 ? String(repeating: "X", count: 131_073) : "Turn \(index)", kind: "user"),
             event("turn/end", ["turn": .integer(index)])]
        }
        let history = try await DSHConversationShareHistory.read { offset, limit in
            let selected = Array(events.dropFirst(offset).prefix(limit))
            return .object(["events": .array(selected), "nextOffset": .integer(offset + selected.count)])
        }
        XCTAssertEqual(history.omittedTurnCount, 2)
        XCTAssertEqual(history.turns.count, 32)
        XCTAssertEqual(history.turns.first?.id, "3")
        XCTAssertFalse(history.turns.contains { $0.id == "54" })
        XCTAssertEqual(history.turns.last?.id, "99")
    }

    private func event(_ type: String, seq: Int = 0, _ data: [String: DSHValue]) -> DSHValue {
        .object(["type": .string(type), "seq": .integer(seq), "data": .object(data)])
    }

    private func user(_ value: String, kind: String) -> DSHValue {
        event("user/message", ["source": .object(["kind": .string(kind)]), "content": .array([text(value)])])
    }

    private func text(_ value: String) -> DSHValue {
        .object(["type": .string("text"), "text": .string(value)])
    }
}
