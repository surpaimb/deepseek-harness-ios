import Foundation

#if os(iOS)
import EventKit
#endif

public struct NativeCalendarDraft: Codable, Equatable, Sendable {
    public let title: String
    public let start: Date
    public let end: Date
    public let isAllDay: Bool
    public let notes: String?

    public init(title: String, start: Date, end: Date, isAllDay: Bool = false, notes: String? = nil) {
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.notes = notes
    }
}

public struct NativeReminderDraft: Codable, Equatable, Sendable {
    public let title: String
    public let due: Date?
    public let isAllDay: Bool
    public let notes: String?

    public init(title: String, due: Date? = nil, isAllDay: Bool = false, notes: String? = nil) {
        self.title = title
        self.due = due
        self.isAllDay = isAllDay
        self.notes = notes
    }
}

extension NativeCapabilities {
    /// Save to the user's default calendar after they approve the draft in the host.
    /// Creation supports write-only access. EventKit may later change the returned identifier during a sync.
    @discardableResult
    public func createCalendarEvent(_ draft: NativeCalendarDraft) throws -> String? {
        let status = status(for: .calendarWrite)
        guard status == .available || status == .writeOnly else {
            throw NativeCapabilityError.unavailable(.calendarWrite, status)
        }
        #if os(iOS)
        guard let calendar = events.defaultCalendarForNewEvents, status == .writeOnly || calendar.allowsContentModifications else {
            throw NativeCapabilityError.noWritableCalendar(.calendarWrite)
        }
        let event = EKEvent(eventStore: events)
        event.calendar = calendar
        return try save(event, draft: draft)
        #else
        throw NativeCapabilityError.unavailable(.calendarWrite, .unsupported)
        #endif
    }

    /// Replace a selected nonrecurring event after host confirmation. Requires full calendar access.
    @discardableResult
    public func updateCalendarEvent(id: String, draft: NativeCalendarDraft) throws -> String? {
        try requireReadAccess(.calendar)
        #if os(iOS)
        return try save(writableEvent(id), draft: draft)
        #else
        throw NativeCapabilityError.unavailable(.calendar, .unsupported)
        #endif
    }

    /// Remove a selected nonrecurring event after host confirmation. Requires full calendar access.
    public func removeCalendarEvent(id: String) throws {
        try requireReadAccess(.calendar)
        #if os(iOS)
        try events.remove(writableEvent(id), span: .thisEvent, commit: true)
        #else
        throw NativeCapabilityError.unavailable(.calendar, .unsupported)
        #endif
    }

    /// Save a draft in the default reminder list after host confirmation.
    @discardableResult
    public func createReminder(_ draft: NativeReminderDraft) throws -> String {
        try requireReadAccess(.remindersWrite)
        #if os(iOS)
        guard let calendar = events.defaultCalendarForNewReminders(), calendar.allowsContentModifications else {
            throw NativeCapabilityError.noWritableCalendar(.remindersWrite)
        }
        let reminder = EKReminder(eventStore: events)
        reminder.calendar = calendar
        try save(reminder, draft: draft)
        return reminder.calendarItemIdentifier
        #else
        throw NativeCapabilityError.unavailable(.remindersWrite, .unsupported)
        #endif
    }

    public func updateReminder(id: String, draft: NativeReminderDraft) throws {
        try requireReadAccess(.remindersWrite)
        #if os(iOS)
        try save(writableReminder(id), draft: draft)
        #else
        throw NativeCapabilityError.unavailable(.remindersWrite, .unsupported)
        #endif
    }

    public func setReminderCompletion(id: String, isCompleted: Bool) throws {
        try requireReadAccess(.remindersWrite)
        #if os(iOS)
        let reminder = try writableReminder(id)
        reminder.isCompleted = isCompleted
        try events.save(reminder, commit: true)
        #else
        throw NativeCapabilityError.unavailable(.remindersWrite, .unsupported)
        #endif
    }

    public func removeReminder(id: String) throws {
        try requireReadAccess(.remindersWrite)
        #if os(iOS)
        try events.remove(writableReminder(id), commit: true)
        #else
        throw NativeCapabilityError.unavailable(.remindersWrite, .unsupported)
        #endif
    }

    #if os(iOS)
    private func save(_ event: EKEvent, draft: NativeCalendarDraft) throws -> String? {
        try checkDateRange(from: draft.start, to: draft.end)
        event.title = try calendarTitle(draft.title, notes: draft.notes)
        event.startDate = draft.start
        event.endDate = draft.end
        event.isAllDay = draft.isAllDay
        event.notes = draft.notes
        try events.save(event, span: .thisEvent, commit: true)
        return event.eventIdentifier
    }

    private func writableEvent(_ id: String) throws -> EKEvent {
        guard let event = events.event(withIdentifier: id) else { throw NativeCapabilityError.calendarItemNotFound }
        guard event.calendar?.allowsContentModifications == true else { throw NativeCapabilityError.noWritableCalendar(.calendar) }
        guard !event.hasRecurrenceRules, !event.isDetached else { throw NativeCapabilityError.recurringCalendarEvent }
        return event
    }

    private func save(_ reminder: EKReminder, draft: NativeReminderDraft) throws {
        let title = try calendarTitle(draft.title, notes: draft.notes)
        if let due = draft.due, !due.timeIntervalSinceReferenceDate.isFinite { throw NativeCapabilityError.invalidDateRange }
        reminder.title = title
        reminder.notes = draft.notes
        reminder.dueDateComponents = draft.due.map { date in
            let calendar = Calendar.current
            var components = calendar.dateComponents(draft.isAllDay ? [.year, .month, .day] : [.year, .month, .day, .hour, .minute], from: date)
            components.calendar = calendar
            if !draft.isAllDay { components.timeZone = calendar.timeZone }
            return components
        }
        try events.save(reminder, commit: true)
    }

    private func writableReminder(_ id: String) throws -> EKReminder {
        guard let reminder = events.calendarItem(withIdentifier: id) as? EKReminder else { throw NativeCapabilityError.calendarItemNotFound }
        guard reminder.calendar?.allowsContentModifications == true else { throw NativeCapabilityError.noWritableCalendar(.remindersWrite) }
        return reminder
    }

    private func calendarTitle(_ value: String, notes: String?) throws -> String {
        let title = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...256).contains(title.utf8.count), (notes?.utf8.count ?? 0) <= 8192 else {
            throw NativeCapabilityError.invalidCalendarItem
        }
        return title
    }
    #endif
}
