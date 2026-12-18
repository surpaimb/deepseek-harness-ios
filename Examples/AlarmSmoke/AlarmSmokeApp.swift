import DSHRuntime
import SwiftUI

@main
struct AlarmSmokeApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var authorization = NativeCapabilityStatus.temporarilyUnavailable
    @State private var weekly: NativeScheduledWeeklyAlarm?
    @State private var fixed: NativeScheduledAlarm?
    @State private var result = ""
    @State private var working = false

    private let capabilities = NativeCapabilities()
    private let weeklyID = UUID(uuidString: "2b031b96-63a1-463d-a13f-c6cf7293df27")!
    private let fixedID = UUID(uuidString: "8323559a-25c3-4268-b54f-c38198c9402c")!

    private enum FixtureFailure: Error { case ownership }

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 16) {
                Text(String(describing: authorization)).accessibilityIdentifier("alarm-status")
                HStack(spacing: 20) {
                    action("Enable alarms", "bell.badge", id: "alarm-enable") { await authorize() }
                        .disabled(authorization != .requiresAuthorization)
                    action("Add fixture alarms", "alarm", id: "alarm-add") { await schedule() }
                        .disabled(authorization != .available)
                    action("Cancel fixture alarms", "alarm.waves.left.and.right.slash", id: "alarm-cancel") { cancel() }
                        .disabled(weekly == nil && fixed == nil)
                }
                .disabled(working)
                if let schedule = weekly?.schedule {
                    Text("\(schedule.hour):\(schedule.minute) \(schedule.weekdays.map(\.rawValue).joined(separator: ","))")
                        .accessibilityIdentifier("alarm-weekly")
                }
                if fixed != nil { Text("Fixed fixture alarm").accessibilityIdentifier("alarm-fixed") }
                Text(result).accessibilityIdentifier("alarm-result")
            }
            .task {
                refresh()
                if ProcessInfo.processInfo.arguments.contains("--cleanup-fixture") { cleanup() }
                else if authorization == .requiresAuthorization { await checkUnauthorized() }
            }
            .onChange(of: scenePhase) { phase in
                if phase == .active { refresh() }
            }
        }
    }

    private func action(_ name: String, _ icon: String, id: String, perform: @escaping @MainActor () async -> Void) -> some View {
        Button {
            working = true
            Task {
                defer { working = false }
                await perform()
            }
        } label: {
            Label(name, systemImage: icon).labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityIdentifier(id)
    }

    private func authorize() async {
        do { authorization = try await capabilities.requestAlarmAuthorization() }
        catch { result = "Alarm authorization failed: \(error)" }
        refresh()
    }

    private func checkUnauthorized() async {
        do {
            let schedule = try NativeWeeklyAlarmSchedule(hour: 9, minute: 37, weekdays: [.monday, .wednesday])
            try await capabilities.scheduleWeeklyAlarm(id: weeklyID, schedule: schedule, title: "Synthetic denied fixture")
            try? capabilities.cancelAlarm(id: weeklyID)
            result = "Unauthorized schedule unexpectedly accepted"
        } catch NativeCapabilityError.unavailable(.alarms, .requiresAuthorization) {
            result = "Unauthorized write blocked"
        } catch { result = "Unexpected preauthorization result: \(error)" }
    }

    private func schedule() async {
        do {
            let now = Date()
            // Foundation weekdays are Sunday-first. Future weekdays avoid ringing during the test.
            let days: [NativeAlarmWeekday] = [.sunday, .monday, .tuesday, .wednesday, .thursday, .friday, .saturday]
            let weekday = Calendar.current.component(.weekday, from: now) - 1
            let nextDays = [days[(weekday + 1) % days.count], days[(weekday + 2) % days.count]]
            let schedule = try NativeWeeklyAlarmSchedule(hour: 9, minute: 37, weekdays: nextDays)
            try await capabilities.scheduleWeeklyAlarm(id: weeklyID, schedule: schedule, title: "Synthetic weekly fixture")
            do {
                try await capabilities.scheduleAlarm(id: fixedID, at: now.addingTimeInterval(7200), title: "Synthetic fixed fixture")
            } catch {
                try? capabilities.cancelAlarm(id: weeklyID)
                throw error
            }
            refresh()
            if weekly?.schedule == schedule, fixed != nil {
                try await checkWorkspaceOwnership()
                result = "Both schedules and workspace ownership verified"
            }
            else { result = "Stored schedules differ" }
        } catch { result = "Scheduling failed: \(error)" }
    }

    private func checkWorkspaceOwnership() async throws {
        let owner = try workspaceRegistry(scope: "fixture-owner")
        let other = try workspaceRegistry(scope: "fixture-other")
        guard try owner.list().isEmpty, try other.list().isEmpty else { throw FixtureFailure.ownership }
        let alarm = try await owner.create(title: "Synthetic owned fixture", schedule: .once(Date().addingTimeInterval(10_800)))
        defer { try? owner.cancel(id: alarm.id, title: alarm.title) }
        guard try owner.list().map(\.id) == [alarm.id], try other.list().isEmpty else { throw FixtureFailure.ownership }
        do {
            try other.cancel(id: alarm.id, title: alarm.title)
            throw FixtureFailure.ownership
        } catch DSHWorkspaceAlarmError.notFound {}
        do {
            try owner.cancel(id: alarm.id, title: "Stale title")
            throw FixtureFailure.ownership
        } catch DSHWorkspaceAlarmError.titleChanged {}
        guard try owner.list().map(\.id) == [alarm.id] else { throw FixtureFailure.ownership }
        try owner.cancel(id: alarm.id, title: alarm.title)
        guard try owner.list().isEmpty else { throw FixtureFailure.ownership }
    }

    private func workspaceRegistry(scope: String) throws -> DSHWorkspaceAlarms {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return try DSHWorkspaceAlarms(privateDirectory: support.appendingPathComponent("AlarmFixture"), scopeID: scope)
    }

    private func cancel() {
        do {
            if try capabilities.scheduledWeeklyAlarms().contains(where: { $0.id == weeklyID }) {
                try capabilities.cancelAlarm(id: weeklyID)
            }
            if try capabilities.scheduledAlarms().contains(where: { $0.id == fixedID }) {
                try capabilities.cancelAlarm(id: fixedID)
            }
            let weeklyCleared = try !capabilities.scheduledWeeklyAlarms().contains { $0.id == weeklyID }
            let fixedCleared = try !capabilities.scheduledAlarms().contains { $0.id == fixedID }
            refresh()
            result = weeklyCleared && fixedCleared ? "Both alarms cancelled" : "Cancellation incomplete"
        } catch {
            refresh()
            result = "Cancellation failed: \(error)"
        }
    }

    private func refresh() {
        authorization = capabilities.status(for: .alarms)
        weekly = try? capabilities.scheduledWeeklyAlarms().first { $0.id == weeklyID }
        fixed = try? capabilities.scheduledAlarms().first { $0.id == fixedID }
    }

    private func cleanup() {
        if authorization == .available {
            cancel()
            guard result == "Both alarms cancelled" else { return }
            do {
                let owner = try workspaceRegistry(scope: "fixture-owner")
                for alarm in try owner.list() { try owner.cancel(id: alarm.id, title: alarm.title) }
            } catch {
                result = "Alarm ownership cleanup failed: \(error)"
                return
            }
        }
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        try? FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try? Data("clean".utf8).write(to: documents.appendingPathComponent("fixture-cleanup"), options: .atomic)
    }
}
