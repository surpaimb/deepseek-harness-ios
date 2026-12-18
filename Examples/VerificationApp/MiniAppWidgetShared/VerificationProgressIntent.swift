import AppIntents
import Combine
import DSHRuntime
import Foundation

enum VerificationProgressSurface {
    static let scheme = "dsh-verification-progress"
    static let widgetKind = "DSHVerificationSessionProgress"
    static let controlKind = "dev.dshruntime.verification.open-current-session"

    static func store() throws -> DSHSessionProgressStore {
        try DSHSessionProgressStore(appGroup: VerificationMiniAppPins.appGroup)
    }
}

@MainActor
final class VerificationProgressRouter: ObservableObject {
    static let shared = VerificationProgressRouter()

    struct Request: Equatable {
        let id = UUID()
        let route: UUID
    }

    @Published private(set) var request: Request?
    private var handled: UUID?

    func open(_ route: UUID) { request = Request(route: route) }

    func claim(_ request: Request) -> Bool {
        guard self.request == request, handled != request.id else { return false }
        handled = request.id
        return true
    }
}

@available(iOS 18.0, *)
enum VerificationProgressDestination: String, AppEnum {
    case currentSession

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "会话"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.currentSession: "当前会话"]
}

/// Target membership in both the host and WidgetKit extension lets OpenIntent open the host.
@available(iOS 18.0, *)
struct OpenVerificationProgressIntent: OpenIntent {
    static let title: LocalizedStringResource = "打开当前会话"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @Parameter(title: "会话") var target: VerificationProgressDestination

    init() {}
    init(target: VerificationProgressDestination) { self.target = target }

    @MainActor
    func perform() async throws -> some IntentResult {
        if let snapshot = try VerificationProgressSurface.store().read() {
            VerificationProgressRouter.shared.open(snapshot.routeID)
        }
        return .result()
    }
}
