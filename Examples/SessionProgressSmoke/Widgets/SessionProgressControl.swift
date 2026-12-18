import SwiftUI
import WidgetKit

@available(iOS 18.0, *)
struct SessionProgressControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "dev.dshruntime.progress.open-session") {
            ControlWidgetButton(action: OpenProgressSessionIntent(target: .currentSession)) {
                Label("Open session", systemImage: "bubble.left.and.bubble.right")
            }
        }
        .displayName("Open current session")
        .description("Open the current DSH conversation.")
    }
}
