#if DSH_MINI_APP_WIDGET
import DSHRuntime
import Foundation
import WidgetKit

@MainActor
struct VerificationSessionProgress {
    private struct Binding: Codable, Equatable {
        let routeID: UUID
        let sessionID: String
        let accountID: String
        let workspacePath: String
    }

    private let scope: VerificationHarnessScope
    private var file: URL { scope.supportRoot.appendingPathComponent("CurrentSessionProgress-v1.json") }

    init(scope: VerificationHarnessScope) { self.scope = scope }

    func publish(_ phase: DSHSessionProgress.Phase, sessionID: String, workspace: DSHWorkspace) throws {
        let store = try VerificationProgressSurface.store()
        let path = workspace.rootURL.standardizedFileURL.path
        let binding: Binding
        if let saved = try? readBinding(), saved.sessionID == sessionID,
           saved.accountID == scope.accountID, saved.workspacePath == path {
            binding = saved
        } else {
            binding = Binding(routeID: UUID(), sessionID: sessionID, accountID: scope.accountID, workspacePath: path)
            try FileManager.default.createDirectory(at: scope.supportRoot, withIntermediateDirectories: true)
            try JSONEncoder().encode(binding).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        let previous = try? store.read()
        guard previous?.routeID != binding.routeID || previous?.phase != phase else { return }
        try store.publish(.init(routeID: binding.routeID, phase: phase))
        WidgetCenter.shared.reloadTimelines(ofKind: VerificationProgressSurface.widgetKind)
    }

    func resolve(_ route: UUID, selectedSessionID: String, workspace: DSHWorkspace) -> Bool {
        guard let binding = try? readBinding(), binding.routeID == route, binding.sessionID == selectedSessionID,
              binding.accountID == scope.accountID, binding.workspacePath == workspace.rootURL.standardizedFileURL.path,
              let current = try? VerificationProgressSurface.store().read(), current.routeID == route else { return false }
        return true
    }

    func resumeAfterApproval(sessionID: String, workspace: DSHWorkspace) throws {
        guard let current = try VerificationProgressSurface.store().read(), current.phase == .awaitingApproval,
              resolve(current.routeID, selectedSessionID: sessionID, workspace: workspace) else { return }
        try publish(.running, sessionID: sessionID, workspace: workspace)
    }

    func clear() {
        try? VerificationProgressSurface.store().clear()
        try? FileManager.default.removeItem(at: file)
        WidgetCenter.shared.reloadTimelines(ofKind: VerificationProgressSurface.widgetKind)
    }

    private func readBinding() throws -> Binding {
        let file = try FileHandle(forReadingFrom: file)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: 4097), data.count <= 4096 else { throw DSHSessionProgressError.invalidSnapshot }
        return try JSONDecoder().decode(Binding.self, from: data)
    }
}
#endif
