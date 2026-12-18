import ActivityKit
import DSHRuntime
import SwiftUI
import WidgetKit

private struct ProgressEntry: TimelineEntry {
    let date: Date
    let snapshot: DSHSessionProgress?

    var stale: Bool {
        guard let snapshot, !snapshot.phase.isTerminal else { return false }
        return date >= snapshot.updatedAt.addingTimeInterval(900)
    }
}

private struct ProgressTimeline: TimelineProvider {
    func placeholder(in context: Context) -> ProgressEntry {
        ProgressEntry(date: Date(), snapshot: DSHSessionProgress(routeID: UUID(), phase: .running))
    }

    func getSnapshot(in context: Context, completion: @escaping (ProgressEntry) -> Void) {
        if context.isPreview {
            completion(placeholder(in: context))
        } else {
            completion(current())
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ProgressEntry>) -> Void) {
        let entry = current()
        var entries = [entry]
        if let snapshot = entry.snapshot, !entry.stale, !snapshot.phase.isTerminal {
            entries.append(ProgressEntry(date: snapshot.updatedAt.addingTimeInterval(900), snapshot: snapshot))
        }
        completion(Timeline(entries: entries, policy: .never))
    }

    private func current() -> ProgressEntry {
        let snapshot = try? DSHSessionProgressStore(appGroup: ProgressDemo.appGroup).read()
        return ProgressEntry(date: Date(), snapshot: snapshot)
    }
}

private struct SessionWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: ProgressDemo.widgetKind, provider: ProgressTimeline()) { entry in
            ProgressSurface(phase: entry.snapshot?.phase, stale: entry.stale)
                .font(.headline)
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(entry.snapshot.flatMap {
                    DSHSessionProgressLink.make(scheme: ProgressDemo.scheme, routeID: $0.routeID)
                })
        }
        .configurationDisplayName("Session progress")
        .description("See whether a session is running or needs review.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct SessionActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DSHSessionActivityAttributes.self) { context in
            ProgressSurface(phase: context.state.phase, stale: context.isStale)
                .font(.headline)
                .padding()
                .widgetURL(link(context.attributes))
        } dynamicIsland: { context in
            let icon = context.isStale ? "clock.badge.questionmark" : context.state.phase.icon
            return DynamicIsland {
                DynamicIslandExpandedRegion(.center) {
                    ProgressSurface(phase: context.state.phase, stale: context.isStale)
                }
            } compactLeading: {
                Image(systemName: "bubble.left.fill").accessibilityLabel("Session")
            } compactTrailing: {
                statusIcon(icon, context: context)
            } minimal: {
                statusIcon(icon, context: context)
            }
            .widgetURL(link(context.attributes))
        }
    }

    private func link(_ attributes: DSHSessionActivityAttributes) -> URL? {
        DSHSessionProgressLink.make(scheme: ProgressDemo.scheme, routeID: attributes.routeID)
    }

    private func statusIcon(_ icon: String, context: ActivityViewContext<DSHSessionActivityAttributes>) -> some View {
        Image(systemName: icon)
            .accessibilityLabel(Text(context.isStale ? "Open for current progress" : context.state.phase.label))
    }
}

@main
struct ProgressWidgets: WidgetBundle {
    @WidgetBundleBuilder
    var body: some Widget {
        SessionWidget()
        SessionActivityWidget()
        if #available(iOS 18.0, *) {
            SessionProgressControl()
        }
    }
}
