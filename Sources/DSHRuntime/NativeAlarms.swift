import Foundation

#if os(iOS) && canImport(AlarmKit) && !targetEnvironment(macCatalyst)
import AlarmKit
#endif

public struct NativeScheduledAlarm: Codable, Sendable, Equatable {
    public let id: UUID
    public let date: Date
}

public enum NativeAlarmWeekday: String, CaseIterable, Sendable {
    case monday, tuesday, wednesday, thursday, friday, saturday, sunday
}

/// A weekly alarm at a wall-clock time in the device's current time zone.
public struct NativeWeeklyAlarmSchedule: Sendable, Equatable {
    public let hour: Int
    public let minute: Int
    public let weekdays: [NativeAlarmWeekday]

    public init(hour: Int, minute: Int, weekdays: [NativeAlarmWeekday]) throws {
        guard (0..<24).contains(hour), (0..<60).contains(minute),
              (1...7).contains(weekdays.count), Set(weekdays).count == weekdays.count else {
            throw NativeCapabilityError.invalidAlarmSchedule
        }
        self.hour = hour
        self.minute = minute
        self.weekdays = NativeAlarmWeekday.allCases.filter(weekdays.contains)
    }
}

public struct NativeScheduledWeeklyAlarm: Sendable, Equatable {
    public let id: UUID
    public let schedule: NativeWeeklyAlarmSchedule
}

extension NativeCapabilities {
    func alarmAuthorizationStatus() -> NativeCapabilityStatus {
        #if os(iOS) && canImport(AlarmKit) && !targetEnvironment(macCatalyst)
        if #available(iOS 26.0, *) { return Self.alarmStatus(AlarmManager.shared.authorizationState) }
        #endif
        return .unsupported
    }

    /// Invoke after the user chooses to enable alarms in the host. AlarmKit is available from iOS 26.
    public func requestAlarmAuthorization() async throws -> NativeCapabilityStatus {
        let status = status(for: .alarms)
        #if os(iOS) && canImport(AlarmKit) && !targetEnvironment(macCatalyst)
        if #available(iOS 26.0, *), status == .requiresAuthorization {
            try Task.checkCancellation()
            return Self.alarmStatus(try await AlarmManager.shared.requestAuthorization())
        }
        #endif
        return status
    }

    /// Schedules a one-time alarm after host confirmation. Keep the supplied ID for reconciliation or cancellation.
    public func scheduleAlarm(id: UUID, at date: Date, title: String) async throws {
        try requireReadAccess(.alarms)
        #if os(iOS) && canImport(AlarmKit) && !targetEnvironment(macCatalyst)
        if #available(iOS 26.0, *) {
            guard date.timeIntervalSinceReferenceDate.isFinite, date > Date() else { throw NativeCapabilityError.invalidDateRange }
            try await scheduleAlarm(id: id, schedule: .fixed(date), title: title)
            return
        }
        #endif
        throw NativeCapabilityError.unavailable(.alarms, .unsupported)
    }

    /// Schedules a weekly alarm after host confirmation. Keep the supplied ID for cancellation.
    public func scheduleWeeklyAlarm(id: UUID, schedule: NativeWeeklyAlarmSchedule, title: String) async throws {
        try requireReadAccess(.alarms)
        #if os(iOS) && canImport(AlarmKit) && !targetEnvironment(macCatalyst)
        if #available(iOS 26.0, *) {
            let time = Alarm.Schedule.Relative.Time(hour: schedule.hour, minute: schedule.minute)
            let repeats = Alarm.Schedule.Relative.Recurrence.weekly(schedule.weekdays.map(\.alarmKitWeekday))
            try await scheduleAlarm(id: id, schedule: .relative(.init(time: time, repeats: repeats)), title: title)
            return
        }
        #endif
        throw NativeCapabilityError.unavailable(.alarms, .unsupported)
    }

    /// Lists the host's one-time AlarmKit alarms. The system Clock app's alarms are outside the host's store.
    public func scheduledAlarms() throws -> [NativeScheduledAlarm] {
        try requireReadAccess(.alarms)
        #if os(iOS) && canImport(AlarmKit) && !targetEnvironment(macCatalyst)
        if #available(iOS 26.0, *) {
            return try AlarmManager.shared.alarms.compactMap { alarm in
                guard case .fixed(let date)? = alarm.schedule else { return nil }
                return NativeScheduledAlarm(id: alarm.id, date: date)
            }
            .sorted { $0.date < $1.date }
        }
        #endif
        throw NativeCapabilityError.unavailable(.alarms, .unsupported)
    }

    /// Lists weekly schedules belonging to this app, including after relaunch.
    public func scheduledWeeklyAlarms() throws -> [NativeScheduledWeeklyAlarm] {
        try requireReadAccess(.alarms)
        #if os(iOS) && canImport(AlarmKit) && !targetEnvironment(macCatalyst)
        if #available(iOS 26.0, *) {
            return try AlarmManager.shared.alarms.compactMap { alarm in
                guard case .relative(let relative)? = alarm.schedule,
                      case .weekly(let days) = relative.repeats else { return nil }
                let weekdays = days.compactMap(NativeAlarmWeekday.init)
                guard weekdays.count == days.count,
                      let schedule = try? NativeWeeklyAlarmSchedule(hour: relative.time.hour, minute: relative.time.minute,
                                                                     weekdays: weekdays) else { return nil }
                return .init(id: alarm.id, schedule: schedule)
            }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        }
        #endif
        throw NativeCapabilityError.unavailable(.alarms, .unsupported)
    }

    public func cancelAlarm(id: UUID) throws {
        #if os(iOS) && canImport(AlarmKit) && !targetEnvironment(macCatalyst)
        if #available(iOS 26.0, *) {
            try AlarmManager.shared.cancel(id: id)
            return
        }
        #endif
        throw NativeCapabilityError.unavailable(.alarms, .unsupported)
    }

    #if os(iOS) && canImport(AlarmKit) && !targetEnvironment(macCatalyst)
    @available(iOS 26.0, *)
    private func scheduleAlarm(id: UUID, schedule: Alarm.Schedule, title: String) async throws {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...256).contains(title.utf8.count) else { throw NativeCapabilityError.invalidAlarmTitle }
        try Task.checkCancellation()
        let titleResource = LocalizedStringResource(stringLiteral: title)
        let alert: AlarmPresentation.Alert
        if #available(iOS 26.1, *) {
            alert = AlarmPresentation.Alert(title: titleResource)
        } else {
            let stop = AlarmButton(text: "Stop", textColor: .primary, systemImageName: "stop.fill")
            alert = AlarmPresentation.Alert(title: titleResource, stopButton: stop)
        }
        let attributes = AlarmAttributes<NativeAlarmMetadata>(presentation: .init(alert: alert), tintColor: .accentColor)
        let configuration = AlarmManager.AlarmConfiguration.alarm(schedule: schedule, attributes: attributes)
        _ = try await AlarmManager.shared.schedule(id: id, configuration: configuration)
    }

    @available(iOS 26.0, *)
    private static func alarmStatus(_ status: AlarmManager.AuthorizationState) -> NativeCapabilityStatus {
        switch status {
        case .notDetermined: return .requiresAuthorization
        case .authorized: return .available
        case .denied: return .denied
        @unknown default: return .temporarilyUnavailable
        }
    }
    #endif
}

#if os(iOS) && canImport(AlarmKit) && !targetEnvironment(macCatalyst)
@available(iOS 26.0, *)
private struct NativeAlarmMetadata: AlarmMetadata {}

@available(iOS 26.0, *)
private extension NativeAlarmWeekday {
    var alarmKitWeekday: Locale.Weekday {
        switch self {
        case .monday: return .monday
        case .tuesday: return .tuesday
        case .wednesday: return .wednesday
        case .thursday: return .thursday
        case .friday: return .friday
        case .saturday: return .saturday
        case .sunday: return .sunday
        }
    }

    init?(_ value: Locale.Weekday) {
        guard let weekday = Self.allCases.first(where: { $0.alarmKitWeekday == value }) else { return nil }
        self = weekday
    }
}
#endif
