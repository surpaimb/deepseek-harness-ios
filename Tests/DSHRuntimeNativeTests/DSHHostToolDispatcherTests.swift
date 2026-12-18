import Foundation
import XCTest
@testable import DSHRuntime

@MainActor
final class DSHHostToolDispatcherTests: XCTestCase {
    func testAcknowledgementCanArriveOnEitherSideOfToolRequests() async throws {
        let fixture = ManagedToolFixture()
        try await fixture.register("Original")
        let original = try XCTUnwrap(fixture.revision)

        let replacement = fixture.holdRegistration("Replacement", accepted: true)
        let next = try await fixture.candidate()
        let beforeAcknowledgement = try await fixture.execute(revision: original)
        XCTAssertEqual(beforeAcknowledgement.text, "Original")
        let candidate = try await fixture.execute(revision: next)
        XCTAssertEqual(candidate.text, "Replacement")
        try fixture.finishRegistration()
        try await replacement.value

        // The acknowledgement and an already approved old request use different connections.
        let lateOldRequest = try await fixture.execute(revision: original)
        XCTAssertEqual(lateOldRequest.text, "Original")
        let active = try await fixture.execute(revision: next)
        XCTAssertEqual(active.text, "Replacement")

        try await fixture.register("Third")
        let longRetired = try await fixture.execute(revision: original)
        XCTAssertTrue(longRetired.isError)
    }

    func testRejectionAndLostAcknowledgementKeepRegisteredHandlersReachable() async throws {
        let fixture = ManagedToolFixture()
        try await fixture.register("Original")
        let original = try XCTUnwrap(fixture.revision)

        let rejected = fixture.holdRegistration("Rejected", accepted: false)
        let rejectedRevision = try await fixture.candidate()
        let whilePending = try await fixture.execute(revision: original)
        XCTAssertEqual(whilePending.text, "Original")
        try fixture.finishRegistration(error: DSHRPCError(code: .integer(-32000), message: "Rejected"))
        do {
            try await rejected.value
            XCTFail("Expected a rejected registration")
        } catch is DSHRPCError {}
        let unavailable = try await fixture.execute(revision: rejectedRevision)
        XCTAssertTrue(unavailable.isError)
        let afterRejection = try await fixture.execute(revision: original)
        XCTAssertEqual(afterRejection.text, "Original")

        let interrupted = fixture.holdRegistration("Accepted by engine", accepted: true)
        let uncertain = try await fixture.candidate()
        try fixture.finishRegistration(error: URLError(.networkConnectionLost))
        do {
            try await interrupted.value
            XCTFail("Expected a lost acknowledgement")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .networkConnectionLost)
        }
        let afterLostAcknowledgement = try await fixture.execute(revision: uncertain)
        XCTAssertEqual(afterLostAcknowledgement.text, "Accepted by engine")
        let originalAfterLostAcknowledgement = try await fixture.execute(revision: original)
        XCTAssertEqual(originalAfterLostAcknowledgement.text, "Original")

        try await fixture.register("Next registration")
        let lateAcceptedRequest = try await fixture.execute(revision: uncertain)
        XCTAssertEqual(lateAcceptedRequest.text, "Accepted by engine")
    }
}

@MainActor
private final class ManagedToolFixture {
    private let dispatcher = DSHHostToolDispatcher(tools: [])
    private var pendingMode: Bool?
    private var pending: (revision: String, reply: CheckedContinuation<DSHValue, Error>)?
    private var replies: [String: DSHHostToolResult] = [:]
    private(set) var revision: String?

    func register(_ text: String) async throws {
        let tool = DSHHostTool(name: "host_test_echo", description: "Fixture echo", parameters: ["type": .string("object")]) { _ in
            DSHHostToolResult(text: text)
        }
        try await dispatcher.replaceManagedTools([tool], call: call)
    }

    func holdRegistration(_ text: String, accepted: Bool) -> Task<Void, Error> {
        pendingMode = accepted
        return Task { try await register(text) }
    }

    func candidate() async throws -> String {
        try await observe { self.pending?.revision }
    }

    func finishRegistration(error: Error? = nil) throws {
        let request = try XCTUnwrap(pending)
        pending = nil
        if let error { request.reply.resume(throwing: error) }
        else { request.reply.resume(returning: .object(["revision": .string(request.revision)])) }
    }

    func execute(revision: String) async throws -> DSHHostToolResult {
        let id = UUID().uuidString
        let data = try JSONEncoder().encode(DSHValue.object([
            "method": .string("tool/execute"), "id": .string(id),
            "params": .object(["toolName": .string("host_test_echo"), "revision": .string(revision)])
        ]))
        let event = try JSONDecoder().decode(DSHMessage.self, from: data)
        XCTAssertTrue(dispatcher.handle(event) { id, result in self.replies[id] = result })
        return try await observe { self.replies.removeValue(forKey: id) }
    }

    private func call(_ method: String, _ parameters: [String: DSHValue]) async throws -> DSHValue {
        if method == "runtime/managed-host-tools/status" {
            return .object(["revision": revision.map(DSHValue.string) ?? .null])
        }
        XCTAssertEqual(method, "runtime/managed-host-tools/replace")
        XCTAssertEqual(parameters["expectedRevision"], revision.map(DSHValue.string) ?? .null)
        let next = try XCTUnwrap(parameters["revision"]?.string)
        guard let accepted = pendingMode else {
            revision = next
            return .object(["revision": .string(next)])
        }
        pendingMode = nil
        if accepted { revision = next }
        return try await withCheckedThrowingContinuation { pending = (next, $0) }
    }

    private func observe<T>(_ value: () -> T?) async throws -> T {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            if let result = value() { return result }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(value(), "Fixture response did not arrive")
    }
}
