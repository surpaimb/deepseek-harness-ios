import DSHRuntime
import Foundation

enum VerificationAlarmTool {
    static let name = "host_workspace_alarms"

    @MainActor
    static func registration(for alarms: DSHWorkspaceAlarms) -> DSHHostTool {
        DSHHostTool(name: name,
            description: "Use AlarmKit for this workspace. List with action=list. Create with title and an ISO 8601 at, or title, hour, minute and weekdays for device local time. Cancel with id and exact title from list. Each operation needs user approval.",
            parameters: ["type": .string("object"), "additionalProperties": .bool(false),
                "required": .array([.string("action")]), "properties": .object([
                    "action": .object(["type": .string("string"), "enum": .array(["list", "create", "cancel"].map(DSHValue.string))]),
                    "title": .object(["type": .string("string")]),
                    "at": .object(["type": .string("string"), "description": .string("ISO 8601 with explicit time zone")]),
                    "hour": .object(["type": .string("integer"), "description": .string("Device-local hour, 0 through 23")]),
                    "minute": .object(["type": .string("integer"), "description": .string("Minute, 0 through 59")]),
                    "weekdays": .object(["type": .string("array"), "description": .string("One to seven distinct weekdays"),
                        "items": .object(["type": .string("string"),
                            "enum": .array(NativeAlarmWeekday.allCases.map { .string($0.rawValue) })])]),
                    "id": .object(["type": .string("string")]),
                ])]) { input in
            guard let object = input.object else { return invalidRequest }
            let fields = Set(object.keys)
            guard alarms.status == .available else {
                return .init(text: "Enable workspace alarms in the app before using this tool.", isError: true)
            }
            do {
                switch object["action"]?.string {
                case "list" where fields == ["action"]:
                    return try result(.object(["alarms": .array(try alarms.list().map(record))]))
                case "create":
                    guard let title = object["title"]?.string, let schedule = try schedule(object, fields: fields) else {
                        return invalidRequest
                    }
                    let created = try await alarms.create(title: title, schedule: schedule)
                    return try result(record(created))
                case "cancel" where fields == ["action", "id", "title"]:
                    guard let suppliedID = object["id"]?.string, let id = UUID(uuidString: suppliedID),
                          let title = object["title"]?.string else { return invalidRequest }
                    try alarms.cancel(id: id, title: title)
                    return try result(.object(["canceled": .bool(true), "id": .string(id.uuidString.lowercased())]))
                default: return invalidRequest
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as DSHWorkspaceAlarmError {
                return .init(text: error.localizedDescription, isError: true)
            } catch NativeCapabilityError.invalidAlarmSchedule {
                return invalidRequest
            } catch {
                return .init(text: "AlarmKit could not complete the request.", isError: true)
            }
        }
    }

    private static var invalidRequest: DSHHostToolResult {
        .init(text: "Use action=list, action=create with an exact title and one schedule, or action=cancel with a listed ID and title.", isError: true)
    }

    private static func schedule(_ object: [String: DSHValue], fields: Set<String>) throws -> DSHWorkspaceAlarm.Schedule? {
        if fields == ["action", "title", "at"], let value = object["at"]?.string,
           let date = ISO8601DateFormatter().date(from: value) { return .once(date) }
        guard fields == ["action", "title", "hour", "minute", "weekdays"], let hour = object["hour"]?.integer,
              let minute = object["minute"]?.integer, let raw = object["weekdays"]?.array else { return nil }
        let weekdays = raw.compactMap { $0.string.flatMap(NativeAlarmWeekday.init(rawValue:)) }
        guard weekdays.count == raw.count else { return nil }
        return .weekly(try NativeWeeklyAlarmSchedule(hour: hour, minute: minute, weekdays: weekdays))
    }

    private static func record(_ alarm: DSHWorkspaceAlarm) -> DSHValue {
        var object: [String: DSHValue] = ["id": .string(alarm.id.uuidString.lowercased()), "title": .string(alarm.title)]
        switch alarm.schedule {
        case .once(let date): object["at"] = .string(ISO8601DateFormatter().string(from: date))
        case .weekly(let schedule):
            object["hour"] = .integer(schedule.hour)
            object["minute"] = .integer(schedule.minute)
            object["weekdays"] = .array(schedule.weekdays.map { .string($0.rawValue) })
        }
        return .object(object)
    }

    private static func result(_ value: DSHValue) throws -> DSHHostToolResult {
        .init(text: String(decoding: try JSONEncoder().encode(value), as: UTF8.self))
    }
}
