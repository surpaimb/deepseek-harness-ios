import Foundation
import XCTest
@testable import DSHWatchSupport

final class WatchApprovalWindowTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)
    private let uptime: TimeInterval = 300

    func testDecisionsAreSessionBoundAndConsumedOnce() throws {
        var tracker = WatchApprovalWindow()
        let approval = try tracker.issue(sessionID: UUID(), lifetime: 30, now: start, uptime: uptime)
        let forged = DSHWatchApproval(id: approval.id, sessionID: UUID(), expiresAt: approval.expiresAt)
        XCTAssertNil(tracker.consume(.init(approval: forged, choice: .allowOnce), now: start, uptime: uptime))
        let legitimate = DSHWatchDecision(approval: approval, choice: .allowOnce)
        XCTAssertEqual(tracker.consume(legitimate, now: start, uptime: uptime), approval)
        XCTAssertNil(tracker.consume(legitimate, now: start, uptime: uptime))
        XCTAssertNil(tracker.consume(.init(approval: approval, choice: .deny), now: start, uptime: uptime))
    }

    func testEitherDeadlineInvalidatesApproval() throws {
        var tracker = WatchApprovalWindow()
        let first = try tracker.issue(sessionID: UUID(), lifetime: 30, now: start, uptime: uptime)
        let second = try tracker.issue(sessionID: UUID(), lifetime: 50, now: start, uptime: uptime)
        XCTAssertNil(tracker.consume(.init(approval: first, choice: .deny), now: start.addingTimeInterval(30), uptime: uptime))
        XCTAssertNil(tracker.consume(.init(approval: second, choice: .allowOnce), now: start, uptime: uptime + 50))
    }

    func testRevocationClearsOffersAndSnapshotRoundTrips() throws {
        var tracker = WatchApprovalWindow()
        let session = UUID()
        let approval = try tracker.issue(sessionID: session, lifetime: 10, now: start, uptime: uptime)
        let snapshot = DSHWatchSnapshot(progress: .init(sessionID: session, phase: .waitingForApproval),
                                        approvals: tracker.active(now: start, uptime: uptime))
        let encoded = try JSONEncoder().encode(snapshot)
        XCTAssertEqual(try JSONDecoder().decode(DSHWatchSnapshot.self, from: encoded), snapshot)
        tracker.revokeAll()
        XCTAssertTrue(tracker.active(now: start, uptime: uptime).isEmpty)
        XCTAssertNil(tracker.consume(.init(approval: approval, choice: .allowOnce), now: start, uptime: uptime))
        XCTAssertThrowsError(try tracker.issue(sessionID: session, lifetime: 121, now: start, uptime: uptime))
    }
}
