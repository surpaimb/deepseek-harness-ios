import AppIntents
import SwiftUI
import WidgetKit

struct PinnedVerificationMiniApp: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Mini App"
    static let defaultQuery = PinnedVerificationMiniAppQuery()

    let id: UUID
    let name: String

    init(_ pin: VerificationMiniAppPin) {
        id = pin.id
        name = pin.name
    }

    var displayRepresentation: DisplayRepresentation {
        .init(title: "\(name)", image: .init(systemName: "square.grid.2x2"))
    }
}

struct PinnedVerificationMiniAppQuery: EntityQuery {
    func entities(for identifiers: [UUID]) async throws -> [PinnedVerificationMiniApp] {
        let entries = try VerificationMiniAppPins().read()
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        return identifiers.compactMap { byID[$0].map(PinnedVerificationMiniApp.init) }
    }

    func suggestedEntities() async throws -> [PinnedVerificationMiniApp] {
        try VerificationMiniAppPins().read()
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map(PinnedVerificationMiniApp.init)
    }
}

struct SelectVerificationMiniApp: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "选择 Mini App"

    @Parameter(title: "Mini App") var miniApp: PinnedVerificationMiniApp?
}

struct VerificationMiniAppWidgetProvider: AppIntentTimelineProvider {
    struct Entry: TimelineEntry {
        let date = Date()
        var pin: VerificationMiniAppPin? = nil
    }

    func placeholder(in context: Context) -> Entry { Entry() }

    func snapshot(for configuration: SelectVerificationMiniApp, in context: Context) async -> Entry {
        entry(for: configuration)
    }

    func timeline(for configuration: SelectVerificationMiniApp, in context: Context) async -> Timeline<Entry> {
        Timeline(entries: [entry(for: configuration)], policy: .never)
    }

    private func entry(for configuration: SelectVerificationMiniApp) -> Entry {
        guard let id = configuration.miniApp?.id,
              let pin = try? VerificationMiniAppPins().read().first(where: { $0.id == id }) else { return Entry() }
        return Entry(pin: pin)
    }
}

@main
struct VerificationWidgets: WidgetBundle {
    var body: some Widget {
        VerificationMiniAppWidget()
        VerificationProgressWidget()
        if #available(iOS 18.0, *) { VerificationProgressControl() }
    }
}

struct VerificationMiniAppWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: VerificationMiniAppPins.widgetKind, intent: SelectVerificationMiniApp.self,
                               provider: VerificationMiniAppWidgetProvider()) { entry in
            VStack(alignment: .leading, spacing: 12) {
                Image(systemName: "square.grid.2x2")
                    .font(.title2)
                    .accessibilityHidden(true)
                    .widgetAccentable()
                if let pin = entry.pin {
                    Text(pin.name).lineLimit(2)
                } else {
                    Text("选择 Mini App").lineLimit(2)
                }
            }
            .font(.headline)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .containerBackground(.fill.tertiary, for: .widget)
            .widgetURL(entry.pin.flatMap { VerificationMiniAppPins.link(for: $0.id) })
        }
        .configurationDisplayName("Mini App 快捷入口")
        .description("从主屏幕打开一个已固定的离线 Mini App。")
        .supportedFamilies([.systemSmall])
    }
}
