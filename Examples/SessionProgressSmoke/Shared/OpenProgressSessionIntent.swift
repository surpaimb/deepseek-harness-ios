import AppIntents
import Combine
import DSHRuntime
import Foundation

@MainActor
final class ProgressControlRouter: ObservableObject {
    static let shared = ProgressControlRouter()

    @Published private(set) var requestedRoute: UUID?

    func request(_ id: UUID) {
        requestedRoute = id
    }

    func consume(_ id: UUID) -> Bool {
        guard requestedRoute == id else { return false }
        requestedRoute = nil
        return true
    }
}

@available(iOS 18.0, *)
enum SessionControlDestination: String, AppEnum {
    case currentSession

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Session")
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .currentSession: "Current session",
    ]
}

/// Both application and extension targets include this file so WidgetKit opens the host app.
@available(iOS 18.0, *)
struct OpenProgressSessionIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open current session"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @Parameter(title: "Session")
    var target: SessionControlDestination

    init() {}

    init(target: SessionControlDestination) {
        self.target = target
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        if let current = try DSHSessionProgressStore(appGroup: ProgressDemo.appGroup).read() {
            ProgressControlRouter.shared.request(current.routeID)
        }
        return .result()
    }
}
