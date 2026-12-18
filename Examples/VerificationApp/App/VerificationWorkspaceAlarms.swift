import DSHRuntime
import SwiftUI

@MainActor
struct VerificationWorkspaceAlarms: View {
    let alarms: DSHWorkspaceAlarms
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var records: [DSHWorkspaceAlarm] = []
    @State private var status: NativeCapabilityStatus = .unsupported
    @State private var title = ""
    @State private var date = Date().addingTimeInterval(3600)
    @State private var weekly = false
    @State private var weekdays: Set<NativeAlarmWeekday> = []
    @State private var confirmation: Confirmation?
    @State private var busy = false
    @State private var failure: String?

    private enum Confirmation: Identifiable {
        case create(String, DSHWorkspaceAlarm.Schedule)
        case cancel(DSHWorkspaceAlarm)

        var id: String { label }
        var label: String {
            switch self { case .create: "设置闹钟"; case .cancel: "取消闹钟" }
        }
        var summary: String {
            switch self {
            case .create(let title, let schedule): "\(title)\n\(schedule.alarmDescription)"
            case .cancel(let alarm): "\(alarm.title)\n\(alarm.schedule.alarmDescription)"
            }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                switch status {
                case .available:
                    alarmList
                    editor
                case .requiresAuthorization:
                    Section {
                        Button("授权闹钟", systemImage: "alarm.fill") { perform { _ = try await alarms.authorize() } }
                    } footer: { Text("你确认后，App 可使用系统闹钟。") }
                case .denied, .restricted:
                    Label("闹钟权限未开启", systemImage: "alarm")
                default:
                    Label("系统闹钟当前不可用", systemImage: "alarm")
                }
                if let failure { Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.secondary) }
            }
            .disabled(busy)
            .navigationTitle("工作区闹钟")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Label("关闭", systemImage: "xmark").labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityIdentifier("workspace-alarms-close")
                    .disabled(busy)
                }
            }
        }
        .interactiveDismissDisabled(busy)
        .task { reload() }
        .onChange(of: scenePhase) { _, phase in if phase == .active, !busy { reload() } }
        .alert(item: $confirmation) { choice in
            let message = Text(verbatim: choice.summary)
            switch choice {
            case .create(let label, let schedule):
                return Alert(title: Text("设置闹钟？"), message: message, primaryButton: .default(Text(choice.label)) {
                    perform { _ = try await alarms.create(title: label, schedule: schedule); title = "" }
                }, secondaryButton: .cancel(Text("返回")))
            case .cancel(let alarm):
                return Alert(title: Text("取消闹钟？"), message: message, primaryButton: .destructive(Text(choice.label)) {
                    perform { try alarms.cancel(id: alarm.id, title: alarm.title) }
                }, secondaryButton: .cancel(Text("返回")))
            }
        }
    }

    private var alarmList: some View {
        Section("已设置") {
            if records.isEmpty { Text("暂无闹钟").foregroundStyle(.secondary) }
            ForEach(records) { alarm in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: alarm.title)
                        Text(alarm.schedule.alarmDescription).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { confirmation = .cancel(alarm) } label: {
                        Label("取消 \(alarm.title)", systemImage: "trash").labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    private var editor: some View {
        Section("新闹钟") {
            TextField("标题", text: $title).accessibilityIdentifier("workspace-alarm-title")
            Toggle("每周重复", isOn: $weekly)
            if weekly {
                DatePicker("时间", selection: $date, displayedComponents: .hourAndMinute)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 44))], spacing: 4) {
                    ForEach(NativeAlarmWeekday.allCases, id: \.self) { day in
                        Button {
                            if !weekdays.insert(day).inserted { weekdays.remove(day) }
                        } label: {
                            Text(day.alarmLabel).frame(minWidth: 44, minHeight: 44)
                                .background(weekdays.contains(day) ? Color.accentColor.opacity(0.16) : .clear, in: Capsule())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityAddTraits(weekdays.contains(day) ? .isSelected : [])
                    }
                }
            } else {
                DatePicker("日期和时间", selection: $date, in: Date()...)
            }
            Button("审阅闹钟", systemImage: "alarm") { review() }
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (weekly && weekdays.isEmpty))
        }
    }

    private func review() {
        let calendar = Calendar.current
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if weekly {
            let time = calendar.dateComponents([.hour, .minute], from: date)
            guard let hour = time.hour, let minute = time.minute,
                  let schedule = try? NativeWeeklyAlarmSchedule(hour: hour, minute: minute, weekdays: Array(weekdays)) else { return }
            confirmation = .create(cleanTitle, .weekly(schedule))
        } else {
            let minute = calendar.dateInterval(of: .minute, for: date)?.start ?? date
            guard minute > Date() else { failure = "请选择未来的时间。"; return }
            confirmation = .create(cleanTitle, .once(minute))
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        failure = nil
        Task {
            defer { busy = false }
            do { try await action(); reload() }
            catch { failure = error.localizedDescription }
        }
    }

    private func reload() {
        status = alarms.status
        records = []
        guard status == .available else { return }
        do { records = try alarms.list() }
        catch { failure = error.localizedDescription }
    }
}

private extension DSHWorkspaceAlarm.Schedule {
    var alarmDescription: String {
        switch self {
        case .once(let date):
            "\(date.formatted(date: .abbreviated, time: .shortened)) \(TimeZone.current.abbreviation(for: date) ?? TimeZone.current.identifier)"
        case .weekly(let item):
            "\(String(format: "%02d:%02d", item.hour, item.minute)) · \(item.weekdays.map(\.alarmLabel).joined(separator: "、"))（设备当地时间）"
        }
    }
}

private extension NativeAlarmWeekday {
    var alarmLabel: String {
        switch self {
        case .monday: "周一"
        case .tuesday: "周二"
        case .wednesday: "周三"
        case .thursday: "周四"
        case .friday: "周五"
        case .saturday: "周六"
        case .sunday: "周日"
        }
    }
}
