import DSHRuntime
import SwiftUI
import WidgetKit

private struct VerificationProgressEntry: TimelineEntry {
    let date = Date()
    let snapshot: DSHSessionProgress?
}

private struct VerificationProgressProvider: TimelineProvider {
    func placeholder(in context: Context) -> VerificationProgressEntry {
        .init(snapshot: .init(routeID: UUID(), phase: .running))
    }

    func getSnapshot(in context: Context, completion: @escaping (VerificationProgressEntry) -> Void) {
        completion(current())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<VerificationProgressEntry>) -> Void) {
        completion(Timeline(entries: [current()], policy: .never))
    }

    private func current() -> VerificationProgressEntry {
        .init(snapshot: try? VerificationProgressSurface.store().read())
    }
}

struct VerificationProgressWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: VerificationProgressSurface.widgetKind, provider: VerificationProgressProvider()) { entry in
            Label(status(entry.snapshot?.phase), systemImage: "bubble.left.and.bubble.right")
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(entry.snapshot.flatMap {
                    DSHSessionProgressLink.make(scheme: VerificationProgressSurface.scheme, routeID: $0.routeID)
                })
        }
        .configurationDisplayName("会话进度")
        .description("查看当前本机会话的状态。")
        .supportedFamilies([.systemSmall, .accessoryRectangular])
    }

    private func status(_ phase: DSHSessionProgress.Phase?) -> LocalizedStringKey {
        switch phase {
        case .running: "正在运行"
        case .awaitingApproval: "等待确认"
        case .completed: "已完成"
        case .interrupted: "已中断"
        case nil: "暂无会话进度"
        }
    }
}

@available(iOS 18.0, *)
struct VerificationProgressControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: VerificationProgressSurface.controlKind) {
            ControlWidgetButton(action: OpenVerificationProgressIntent(target: .currentSession)) {
                Label("当前会话", systemImage: "bubble.left.and.bubble.right")
            }
        }
        .displayName("打开当前会话")
        .description("在 DSH 验证 App 中打开当前本机会话。")
    }
}
