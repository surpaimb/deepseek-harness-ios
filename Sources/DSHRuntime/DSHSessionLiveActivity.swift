#if os(iOS)
import ActivityKit
import Foundation

@available(iOS 16.2, *)
public struct DSHSessionActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        public let phase: DSHSessionProgress.Phase
        public let updatedAt: Date

        public init(phase: DSHSessionProgress.Phase, updatedAt: Date) {
            self.phase = phase
            self.updatedAt = updatedAt
        }
    }

    public let routeID: UUID

    public init(routeID: UUID) {
        self.routeID = routeID
    }
}

/// Host entry points for a foreground-initiated session Live Activity.
@available(iOS 16.2, *)
@MainActor
public enum DSHSessionLiveActivities {
    public static var areEnabled: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    @discardableResult
    public static func start(_ snapshot: DSHSessionProgress) throws -> Activity<DSHSessionActivityAttributes> {
        guard areEnabled else { throw DSHSessionProgressError.activitiesDisabled }
        guard !snapshot.phase.isTerminal else { throw DSHSessionProgressError.terminalActivity }
        if let existing = activity(for: snapshot.routeID) { return existing }
        return try Activity.request(
            attributes: DSHSessionActivityAttributes(routeID: snapshot.routeID),
            content: content(for: snapshot),
            pushType: nil
        )
    }

    /// Update the current activity or complete it. Returns false when the user dismissed it.
    @discardableResult
    public static func publish(_ snapshot: DSHSessionProgress) async -> Bool {
        guard let activity = activity(for: snapshot.routeID) else { return false }
        let content = content(for: snapshot)
        if snapshot.phase.isTerminal {
            await activity.end(content, dismissalPolicy: .after(Date().addingTimeInterval(30)))
        } else {
            await activity.update(content)
        }
        return true
    }

    public static func dismissAll() async {
        for activity in Activity<DSHSessionActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    private static func activity(for routeID: UUID) -> Activity<DSHSessionActivityAttributes>? {
        Activity<DSHSessionActivityAttributes>.activities.first {
            $0.attributes.routeID == routeID && ($0.activityState == .active || $0.activityState == .stale)
        }
    }

    private static func content(for snapshot: DSHSessionProgress) -> ActivityContent<DSHSessionActivityAttributes.ContentState> {
        let state = DSHSessionActivityAttributes.ContentState(phase: snapshot.phase, updatedAt: snapshot.updatedAt)
        return ActivityContent(state: state, staleDate: snapshot.phase.isTerminal ? nil : snapshot.updatedAt.addingTimeInterval(900))
    }
}
#endif
