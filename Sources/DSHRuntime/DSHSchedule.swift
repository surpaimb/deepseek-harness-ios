import Foundation

public enum DSHScheduleTiming: Sendable {
    case after(seconds: Int)
    case at(Date)
    case every(seconds: Int)
    case daily(time: String, timeZone: String)
    case weekly(time: String, timeZone: String, weekdays: [Int])
    case cron(expression: String, timeZone: String)
    case recurrence(String)

    fileprivate var value: DSHValue {
        switch self {
        case .after(let seconds):
            return .object(["kind": .string("after"), "after_seconds": .integer(seconds)])
        case .at(let date):
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return .object(["kind": .string("at"), "at": .string(iso.string(from: date))])
        case .every(let seconds):
            return .object(["kind": .string("every"), "every_seconds": .integer(seconds)])
        case .daily(let time, let zone):
            return .object(["kind": .string("daily"), "daily": .object(["time": .string(time), "time_zone": .string(zone)])])
        case .weekly(let time, let zone, let days):
            return .object(["kind": .string("weekly"), "weekly": .object([
                "time": .string(time), "time_zone": .string(zone), "weekdays": .array(days.map(DSHValue.integer))
            ])])
        case .cron(let expression, let zone):
            return .object(["kind": .string("cron"), "cron": .object([
                "expression": .string(expression), "time_zone": .string(zone)
            ])])
        case .recurrence(let rule):
            return .object(["kind": .string("rrule"), "rrule": .string(rule)])
        }
    }
}

public struct DSHScheduledTask: Decodable, Sendable, Identifiable {
    public enum Status: String, Decodable, Sendable { case active, paused, ended }

    public struct Target: Decodable, Sendable {
        public let kind: String
        public let sessionId: String
    }

    public struct Delivery: Decodable, Sendable {
        public let scheduledAt: String
        public let deliveredAt: String
        public let messageId: String
        public let targetSessionId: String
        public let prompt: String?
    }

    public let id: String
    public let title: String
    public let prompt: String
    public let kind: String
    public let scheduledAt: String
    public let target: Target
    public let status: Status
    public let updatedAt: String?
    public let executionActive: Bool?
    public let lastDelivery: Delivery?
}

public struct DSHScheduledTaskPage: Decodable, Sendable {
    public let items: [DSHScheduledTask]
    public let total: Int
    public let limit: Int
    public let offset: Int
}

public struct DSHScheduleDeliveryPage: Decodable, Sendable {
    public let records: [DSHScheduledTask.Delivery]
    public let nextBefore: String?
    public let earlierRecordsPruned: Bool
}

public struct DSHScheduleChange: Sendable {
    public var title: String?
    public var prompt: String?
    public var timing: DSHScheduleTiming?
    public var sessionID: String?
    public var active: Bool?

    public init(
        title: String? = nil, prompt: String? = nil, timing: DSHScheduleTiming? = nil,
        sessionID: String? = nil, active: Bool? = nil
    ) {
        self.title = title
        self.prompt = prompt
        self.timing = timing
        self.sessionID = sessionID
        self.active = active
    }

    fileprivate var value: DSHValue {
        var fields: [String: DSHValue] = [:]
        fields["title"] = title.map(DSHValue.string)
        fields["prompt"] = prompt.map(DSHValue.string)
        fields["timing"] = timing?.value
        fields["target"] = sessionID.map(scheduleTarget)
        fields["active"] = active.map(DSHValue.bool)
        return .object(fields)
    }
}

public enum DSHScheduleError: Error, LocalizedError, Equatable, Sendable {
    case notFound
    case conflict
    case executionPending
    case cursorNotFound

    public var errorDescription: String? {
        switch self {
        case .notFound: "The schedule no longer exists."
        case .conflict: "The schedule changed. Reload it before editing."
        case .executionPending: "A delivery is already queued or running."
        case .cursorNotFound: "The delivery history cursor is no longer available."
        }
    }
}

public enum DSHScheduleObservationError: String, Error, LocalizedError, Sendable {
    case inputTooLarge = "SOURCE_INPUT_TOO_LARGE"
    case taskUnavailable = "SOURCE_TASK_UNAVAILABLE"
    case taskInactive = "SOURCE_TASK_INACTIVE"
    case taskBusy = "SOURCE_TASK_BUSY"
    case receiverUnavailable = "SOURCE_TASK_RECEIVER_UNAVAILABLE"
    case receiverClosed = "SOURCE_CLOSED"

    public var errorDescription: String? {
        switch self {
        case .inputTooLarge: "The observation exceeds 10 MiB when JSON encoded."
        case .taskUnavailable: "This workspace no longer has that schedule."
        case .taskInactive: "Activate the schedule before submitting an observation."
        case .taskBusy: "The schedule cannot accept another delivery yet."
        case .receiverUnavailable, .receiverClosed: "The schedule service is unavailable."
        }
    }
}

public extension DSHClient {
    @discardableResult
    func createSchedule(title: String, prompt: String, timing: DSHScheduleTiming, sessionID: String) async throws -> DSHScheduledTask {
        try await scheduleRequest("create", [
            "title": .string(title), "prompt": .string(prompt), "timing": timing.value, "target": scheduleTarget(sessionID)
        ])
    }

    func schedules(active: Bool? = nil, limit: Int = 100, offset: Int = 0) async throws -> DSHScheduledTaskPage {
        var params: [String: DSHValue] = ["limit": .integer(limit), "offset": .integer(offset)]
        params["active"] = active.map(DSHValue.bool)
        return try await scheduleRequest("list", params)
    }

    func schedule(id: String) async throws -> DSHScheduledTask {
        try await scheduleRequest("view", ["id": .string(id)])
    }

    @discardableResult
    func updateSchedule(id: String, change: DSHScheduleChange, expectedUpdatedAt: String? = nil) async throws -> DSHScheduledTask {
        var params: [String: DSHValue] = ["id": .string(id), "action": .string("update"), "patch": change.value]
        params["expectedUpdatedAt"] = expectedUpdatedAt.map(DSHValue.string)
        return try await scheduleRequest("edit", params)
    }

    func removeSchedule(id: String, expectedUpdatedAt: String? = nil) async throws {
        var params: [String: DSHValue] = ["id": .string(id), "action": .string("delete")]
        params["expectedUpdatedAt"] = expectedUpdatedAt.map(DSHValue.string)
        let result: DSHValue = try await scheduleRequest("edit", params)
        guard result["deleted"] == .bool(true) else { throw DSHTransportError.unexpectedResponse }
    }

    /// Delivers to the target session inbox. Model completion is reported by the session.
    @discardableResult
    func runSchedule(id: String) async throws -> DSHScheduledTask {
        try await scheduleRequest("run", ["id": .string(id)])
    }

    /// Delivers observed text alongside the stored instruction without advancing the schedule.
    /// Returns after the session input and delivery receipt are saved. An error may follow inbox
    /// acceptance if the receipt cannot be saved. Check the session before resubmitting.
    func submitScheduleObservation(id: String, text: String) async throws {
        let result = try await call("schedule/submit-observation", params: ["id": .string(id), "text": .string(text)])
        if let code = result["code"]?.string, let error = DSHScheduleObservationError(rawValue: code) {
            throw error
        }
        guard result["submitted"] == .bool(true) else { throw DSHTransportError.unexpectedResponse }
    }

    func scheduleDeliveries(id: String, limit: Int = 50, before: String? = nil) async throws -> DSHScheduleDeliveryPage {
        var params: [String: DSHValue] = ["id": .string(id), "limit": .integer(limit)]
        params["before"] = before.map(DSHValue.string)
        return try await scheduleRequest("history", params)
    }

    private func scheduleRequest<Response: Decodable>(_ action: String, _ params: [String: DSHValue]) async throws -> Response {
        let result = try await call("schedule/" + action, params: params)
        switch result["code"]?.string {
        case "schedule_not_found": throw DSHScheduleError.notFound
        case "schedule_conflict": throw DSHScheduleError.conflict
        case "schedule_execution_pending": throw DSHScheduleError.executionPending
        case "delivery_cursor_not_found": throw DSHScheduleError.cursorNotFound
        default: return try JSONDecoder().decode(Response.self, from: JSONEncoder().encode(result))
        }
    }
}

private func scheduleTarget(_ sessionID: String) -> DSHValue {
    .object(["kind": .string("session"), "sessionId": .string(sessionID)])
}
