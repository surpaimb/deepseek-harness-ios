import Foundation
import XCTest
@testable import DSHWatchSupport

final class WatchClientStateTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 1_000)

    func testSnapshotValidationAndExpiry() throws {
        var client = WatchClientState()
        let first = approval(expiresIn: 20)
        let expired = approval(expiresIn: 0)
        let progress = DSHWatchProgress(sessionID: first.sessionID, phase: .waitingForApproval, percentComplete: 40)
        let encoded = try JSONEncoder().encode(DSHWatchSnapshot(progress: progress, approvals: [first, expired]))
        XCTAssertTrue(client.receiveSnapshot(encoded, now: now))
        XCTAssertEqual(client.progress, progress)
        XCTAssertEqual(client.pending(now: now), [first])
        XCTAssertTrue(client.pending(now: now.addingTimeInterval(20)).isEmpty)
        XCTAssertThrowsError(try client.begin(approvalID: first.id, choice: .allowOnce, now: now.addingTimeInterval(20))) {
            XCTAssertEqual($0 as? DSHWatchClientError, .noLongerPending)
        }
        let badProgress = DSHWatchProgress(sessionID: first.sessionID, phase: .running, percentComplete: 101)
        let malformed = try JSONEncoder().encode(DSHWatchSnapshot(progress: badProgress, approvals: []))
        XCTAssertFalse(client.receiveSnapshot(malformed, now: now))
        let duplicates = try JSONEncoder().encode(DSHWatchSnapshot(progress: nil, approvals: [first, first]))
        XCTAssertFalse(client.receiveSnapshot(duplicates, now: now))
        XCTAssertFalse(client.receiveSnapshot(Data(repeating: 0, count: 8193), now: now))
        XCTAssertEqual(client.progress, progress)
    }

    func testReceiptIsBoundToApprovalAndSessionAndCannotReappearFromCache() throws {
        var client = WatchClientState()
        let approval = approval(expiresIn: 20)
        let encoded = try JSONEncoder().encode(DSHWatchSnapshot(progress: nil, approvals: [approval]))
        XCTAssertTrue(client.receiveSnapshot(encoded, now: now))
        let decision = try client.begin(approvalID: approval.id, choice: .allowOnce, now: now)
        XCTAssertTrue(client.pending(now: now).isEmpty)
        XCTAssertThrowsError(try client.begin(approvalID: approval.id, choice: .deny, now: now)) {
            XCTAssertEqual($0 as? DSHWatchClientError, .decisionInFlight)
        }
        let forged = DSHWatchDecisionReceipt(approvalID: approval.id, sessionID: UUID(), status: .accepted)
        XCTAssertThrowsError(try client.complete(JSONEncoder().encode(forged), for: decision)) {
            XCTAssertEqual($0 as? DSHWatchClientError, .invalidReceipt)
        }
        let accepted = DSHWatchDecisionReceipt(approvalID: approval.id, sessionID: approval.sessionID, status: .accepted)
        XCTAssertEqual(try client.complete(JSONEncoder().encode(accepted), for: decision), accepted)
        client.finish(approval.id)
        XCTAssertTrue(client.receiveSnapshot(encoded, now: now))
        XCTAssertTrue(client.pending(now: now).isEmpty)
    }

    func testUnavailableDecisionCanBeRetriedAndExpiredPhoneResultClosesIt() throws {
        var client = WatchClientState()
        let approval = approval(expiresIn: 20)
        let encoded = try JSONEncoder().encode(DSHWatchSnapshot(progress: nil, approvals: [approval]))
        XCTAssertTrue(client.receiveSnapshot(encoded, now: now))
        let decision = try client.begin(approvalID: approval.id, choice: .deny, now: now)
        let unavailable = DSHWatchDecisionReceipt(approvalID: approval.id, sessionID: approval.sessionID, status: .unavailable)
        XCTAssertEqual(try client.complete(JSONEncoder().encode(unavailable), for: decision), unavailable)
        client.finish(approval.id)
        XCTAssertEqual(client.pending(now: now), [approval])
        let retry = try client.begin(approvalID: approval.id, choice: .deny, now: now)
        let expired = DSHWatchDecisionReceipt(approvalID: approval.id, sessionID: approval.sessionID, status: .noLongerPending)
        XCTAssertEqual(try client.complete(JSONEncoder().encode(expired), for: retry), expired)
        client.finish(approval.id)
        XCTAssertTrue(client.pending(now: now).isEmpty)
    }

    private func approval(expiresIn: TimeInterval) -> DSHWatchApproval {
        .init(id: UUID(), sessionID: UUID(), expiresAt: now.addingTimeInterval(expiresIn))
    }
}
