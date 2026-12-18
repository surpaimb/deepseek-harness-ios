import DSHRuntime
import SwiftUI

enum ProgressDemo {
    static let appGroup = "group.dev.dshruntime.progress"
    static let scheme = "dsh-progress-demo"
    static let widgetKind = "DSHSessionProgressWidget"
}

extension DSHSessionProgress.Phase {
    var label: LocalizedStringKey {
        switch self {
        case .running: "Running"
        case .awaitingApproval: "Review"
        case .completed: "Completed"
        case .interrupted: "Interrupted"
        }
    }

    var icon: String {
        switch self {
        case .running: "play.circle.fill"
        case .awaitingApproval: "exclamationmark.bubble.fill"
        case .completed: "checkmark.circle.fill"
        case .interrupted: "pause.circle.fill"
        }
    }
}

struct ProgressSurface: View {
    let phase: DSHSessionProgress.Phase?
    var stale = false

    var body: some View {
        if stale {
            Label("Open for current progress", systemImage: "clock.badge.questionmark")
        } else if let phase {
            Label(phase.label, systemImage: phase.icon)
        } else {
            Label("No active session", systemImage: "bubble.left")
        }
    }
}
