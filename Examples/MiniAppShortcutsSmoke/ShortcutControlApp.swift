import AppIntents
import SwiftUI

@MainActor
private final class ShortcutControlState: ObservableObject {
    static let shared = ShortcutControlState()
    @Published var ran = false
}

struct RunShortcutControl: AppIntent {
    static let title: LocalizedStringResource = "Run Shortcut Control"
    @available(*, deprecated) static var openAppWhenRun: Bool { true }
    @available(iOS 26.0, *) static var supportedModes: IntentModes { .foreground(.immediate) }

    @MainActor func perform() async throws -> some IntentResult {
        ShortcutControlState.shared.ran = true
        return .result()
    }
}

struct ShortcutControlShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: RunShortcutControl(), phrases: ["Run the control in \(.applicationName)"],
                    shortTitle: "Run Control", systemImageName: "bolt.circle")
    }
}

@main
@MainActor
struct ShortcutControlApp: App {
    @StateObject private var state = ShortcutControlState.shared

    init() { ShortcutControlShortcuts.updateAppShortcutParameters() }

    var body: some Scene {
        WindowGroup {
            Text(state.ran ? "System intent executed" : "Control ready")
        }
    }
}
