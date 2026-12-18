import Foundation

public struct DSHWorkspaceAlarm: Equatable, Identifiable, Sendable {
    public enum Schedule: Equatable, Sendable {
        case once(Date)
        case weekly(NativeWeeklyAlarmSchedule)
    }

    public let id: UUID
    public let title: String
    public let schedule: Schedule
}

public enum DSHWorkspaceAlarmError: Error, LocalizedError, Equatable, Sendable {
    case invalidStorage, invalidTitle, invalidDate, busy, limitReached, notFound, titleChanged

    public var errorDescription: String? {
        switch self {
        case .invalidStorage: "The workspace alarm registry could not be opened."
        case .invalidTitle: "Provide a single-line title of up to 256 UTF-8 bytes."
        case .invalidDate: "Select a future time for the alarm."
        case .busy: "An alarm change is already in progress."
        case .limitReached: "This workspace has reached its alarm limit."
        case .notFound: "No active alarm with that ID belongs to this workspace."
        case .titleChanged: "The alarm title does not match. Read the current record before canceling."
        }
    }
}

/// Ownership metadata for AlarmKit, whose underlying list is shared by all accounts in the app.
@MainActor
public final class DSHWorkspaceAlarms {
    private struct Record: Codable, Equatable {
        let id: UUID
        let title: String
    }

    private static let limit = 32
    private static let maximumBytes = 24 * 1024
    private static var inProgress: Set<URL> = []
    private let capabilities = NativeCapabilities()
    private let index: URL

    /// The directory must be private to the host and outside the agent's workspace.
    /// Use a distinct account/workspace scope for every independent tool registration.
    public init(privateDirectory: URL, scopeID: String) throws {
        guard privateDirectory.isFileURL, (1...96).contains(scopeID.utf8.count),
              scopeID.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else {
            throw DSHWorkspaceAlarmError.invalidStorage
        }
        index = privateDirectory.resolvingSymlinksInPath().appendingPathComponent("alarms-\(scopeID).json")
    }

    public var status: NativeCapabilityStatus { capabilities.status(for: .alarms) }

    /// Only a user-initiated host control should call this method.
    public func authorize() async throws -> NativeCapabilityStatus {
        try await capabilities.requestAlarmAuthorization()
    }

    public func list() throws -> [DSHWorkspaceAlarm] {
        guard !Self.inProgress.contains(index) else { throw DSHWorkspaceAlarmError.busy }
        return try reconcile()
    }

    /// Call after the host obtains confirmation for this exact schedule and title.
    @discardableResult
    public func create(title: String, schedule: DSHWorkspaceAlarm.Schedule) async throws -> DSHWorkspaceAlarm {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validTitle(title) else { throw DSHWorkspaceAlarmError.invalidTitle }
        if case .once(let date) = schedule {
            guard date.timeIntervalSinceReferenceDate.isFinite && date > Date() else { throw DSHWorkspaceAlarmError.invalidDate }
        }
        guard Self.inProgress.insert(index).inserted else { throw DSHWorkspaceAlarmError.busy }
        defer { Self.inProgress.remove(index) }
        let existing = try reconcile()
        guard existing.count < Self.limit else { throw DSHWorkspaceAlarmError.limitReached }
        try Task.checkCancellation()
        let id = UUID()
        // Reserve ownership before the system side effect. Reconciliation removes unused reservations.
        try save(existing.map { Record(id: $0.id, title: $0.title) } + [Record(id: id, title: title)])
        switch schedule {
        case .once(let date): try await capabilities.scheduleAlarm(id: id, at: date, title: title)
        case .weekly(let value): try await capabilities.scheduleWeeklyAlarm(id: id, schedule: value, title: title)
        }
        return .init(id: id, title: title, schedule: schedule)
    }

    /// The caller supplies the title seen during approval, in addition to the owned UUID.
    public func cancel(id: UUID, title: String) throws {
        let existing = try list()
        guard let alarm = existing.first(where: { $0.id == id }) else { throw DSHWorkspaceAlarmError.notFound }
        guard alarm.title == title else { throw DSHWorkspaceAlarmError.titleChanged }
        try Task.checkCancellation()
        try capabilities.cancelAlarm(id: id)
        // If storage is temporarily unavailable, the native deletion remains authoritative.
        try? save(existing.filter { $0.id != id }.map { Record(id: $0.id, title: $0.title) })
    }

    private func reconcile() throws -> [DSHWorkspaceAlarm] {
        let records = try read()
        var schedules: [UUID: DSHWorkspaceAlarm.Schedule] = [:]
        for alarm in try capabilities.scheduledAlarms() { schedules[alarm.id] = .once(alarm.date) }
        for alarm in try capabilities.scheduledWeeklyAlarms() { schedules[alarm.id] = .weekly(alarm.schedule) }
        let owned = records.compactMap { record in
            schedules[record.id].map { DSHWorkspaceAlarm(id: record.id, title: record.title, schedule: $0) }
        }
        if owned.count != records.count { try save(owned.map { Record(id: $0.id, title: $0.title) }) }
        return owned
    }

    private func read() throws -> [Record] {
        do {
            let values = try index.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink == false,
                  let size = values.fileSize, size <= Self.maximumBytes else { throw DSHWorkspaceAlarmError.invalidStorage }
            let file = try FileHandle(forReadingFrom: index)
            defer { try? file.close() }
            let data = try file.read(upToCount: Self.maximumBytes + 1) ?? Data()
            guard data.count <= Self.maximumBytes,
                  let records = try? JSONDecoder().decode([Record].self, from: data), records.count <= Self.limit,
                  Set(records.map(\.id)).count == records.count, records.allSatisfy({ Self.validTitle($0.title) }) else {
                throw DSHWorkspaceAlarmError.invalidStorage
            }
            return records
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
    }

    private func save(_ records: [Record]) throws {
        try FileManager.default.createDirectory(at: index.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(records).write(to: index, options: .atomic)
    }

    private static func validTitle(_ text: String) -> Bool {
        (1...256).contains(text.utf8.count) && !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}
