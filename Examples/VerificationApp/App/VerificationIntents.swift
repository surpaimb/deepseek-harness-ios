import AppIntents
import DSHRuntime
import SwiftUI
import WebKit

struct OpenVerificationConversations: AppIntent {
    static let title: LocalizedStringResource = "Open DSH Conversations"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @available(*, deprecated) static var openAppWhenRun: Bool { true }
    @available(iOS 26.0, *) static var supportedModes: IntentModes { .foreground(.immediate) }

    @MainActor func perform() async throws -> some IntentResult {
        VerificationIntentRouter.shared.openConversations()
        return .result()
    }
}

struct OpenVerificationMiniApp: AppIntent {
    static let title: LocalizedStringResource = "Open Installed Mini App"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @available(*, deprecated) static var openAppWhenRun: Bool { true }
    @available(iOS 26.0, *) static var supportedModes: IntentModes { .foreground(.immediate) }

    @Parameter(title: "Mini App") var miniApp: VerificationMiniAppEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$miniApp)")
    }

    init() {}

    init(miniApp: VerificationMiniAppEntity) {
        self.miniApp = miniApp
    }

    @MainActor func perform() async throws -> some IntentResult {
        try await VerificationIntentRouter.shared.openMiniApp(identifier: miniApp.id)
        return .result()
    }
}

struct VerificationMiniAppEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Offline Mini App"
    static let defaultQuery = VerificationMiniAppQuery()

    let id: String
    let name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)",
                              subtitle: id.hasPrefix(VerificationMiniAppSelection.studioPrefix) ? "Mini App 工作室" : nil,
                              image: .init(systemName: "square.grid.2x2"))
    }
}

struct VerificationMiniAppQuery: EntityStringQuery {
    func entities(for identifiers: [VerificationMiniAppEntity.ID]) async throws -> [VerificationMiniAppEntity] {
        var entities: [VerificationMiniAppEntity] = []
        for identifier in identifiers {
            guard let selection = try? VerificationMiniAppSelection(identifier: identifier) else { continue }
            let store = try await selection.store()
            do {
                let name = try await store.open(selection.route).manifest.name
                entities.append(.init(id: identifier, name: name))
            } catch DSHMiniAppError.notInstalled {
                continue
            }
        }
        return entities
    }

    func suggestedEntities() async throws -> [VerificationMiniAppEntity] {
        let shared = try await DSHMiniAppStore.shared.list().map {
            VerificationMiniAppEntity(id: $0.id, name: $0.name)
        }
        #if DSH_MINI_APP_REACT
        let studio = try await VerificationMiniAppSelection.studioStore()
        let local = (try? await studio.list()) ?? []
        return shared + local.map { .init(id: VerificationMiniAppSelection.studioPrefix + $0.id, name: $0.name) }
        #else
        return shared
        #endif
    }

    func entities(matching string: String) async throws -> [VerificationMiniAppEntity] {
        let term = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...160).contains(term.utf8.count) else { return [] }
        return try await suggestedEntities().filter { entity in
            entity.name.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                              locale: .current) != nil
        }
    }
}

private struct VerificationMiniAppSelection: Sendable {
    // Original shortcuts persist bare route IDs. The separator is outside the route ID alphabet.
    static let studioPrefix = "studio:"
    let route: DSHMiniAppRoute
    private let isStudio: Bool

    init(identifier: String) throws {
        #if DSH_MINI_APP_REACT
        isStudio = identifier.hasPrefix(Self.studioPrefix)
        #else
        isStudio = false
        #endif
        route = try DSHMiniAppRoute(id: isStudio ? String(identifier.dropFirst(Self.studioPrefix.count)) : identifier)
    }

    @MainActor
    func store() throws -> DSHMiniAppStore {
        #if DSH_MINI_APP_REACT
        if isStudio { return try Self.studioStore() }
        #endif
        return .shared
    }

    #if DSH_MINI_APP_REACT
    @MainActor
    static func studioStore() throws -> DSHMiniAppStore {
        try DSHMiniAppStore.scoped(to: VerificationMiniAppStudio.defaultAccountScope)
    }
    #endif
}

struct VerificationShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: OpenVerificationConversations(), phrases: [
            "Open conversations in \(.applicationName)"
        ], shortTitle: "Conversations", systemImageName: "bubble.left.and.bubble.right")
        AppShortcut(intent: OpenVerificationMiniApp(), phrases: [
            "Open a Mini App in \(.applicationName)",
            "Open \(\.$miniApp) in \(.applicationName)"
        ], shortTitle: "Open Mini App", systemImageName: "square.grid.2x2")
        AppShortcut(intent: OpenVerificationBot(), phrases: [
            "Open a Bot in \(.applicationName)",
            "Open Bot \(\.$bot) in \(.applicationName)"
        ], shortTitle: "Open Bot", systemImageName: "person.crop.circle")
    }

    static func refreshInstalledMiniApps() {
        updateAppShortcutParameters()
    }

    static func refreshLocalBots() {
        updateAppShortcutParameters()
    }
}

@MainActor
final class VerificationIntentRouter: ObservableObject {
    static let shared = VerificationIntentRouter()

    enum ConversationPage: Hashable { case acp }

    struct BotRequest: Equatable {
        let id = UUID()
        let botID: UUID
    }

    struct MiniAppPresentation: Identifiable {
        let id = UUID()
        let route: DSHMiniAppRoute
        let name: String
        let viewer: DSHMiniAppViewer
    }

    @Published var conversationPath: [ConversationPage] = []
    @Published var miniApp: MiniAppPresentation?
    @Published private(set) var botRequest: BotRequest?
    @Published private(set) var openedBotRequest: UUID?
    #if DSH_MINI_APP_WIDGET
    @Published var miniAppLinkFailed = false
    #endif
    private var navigation = UUID()
    private var claimedBotRequest: UUID?
    private var botHandoff: Task<Void, Never>?

    private init() {}

    func openConversations() {
        navigation = UUID()
        miniApp = nil
        botRequest = nil
        conversationPath.removeAll()
    }

    func openBot(identifier: UUID) throws {
        guard try VerificationBotQuery.localBots().contains(where: { $0.id == identifier }) else {
            throw DSHBotsError.notFound
        }
        openConversations()
        botRequest = BotRequest(botID: identifier)
    }

    func handOffBot(_ request: BotRequest, open: @escaping @MainActor () async -> Void) async {
        guard botRequest == request, claimedBotRequest != request.id else { return }
        claimedBotRequest = request.id
        let previous = botHandoff
        let handoff = Task {
            await previous?.value
            guard botRequest == request else { return }
            await open()
        }
        botHandoff = handoff
        await handoff.value
        if claimedBotRequest == request.id { botHandoff = nil }
    }

    func showOpenedBot(_ request: BotRequest) {
        guard botRequest == request else { return }
        openedBotRequest = request.id
    }

    func openMiniApp(identifier: String) async throws {
        let selection = try VerificationMiniAppSelection(identifier: identifier)
        let request = UUID()
        navigation = request
        botRequest = nil
        let store = try selection.store()
        let name = try await store.open(selection.route).manifest.name
        let viewer = try await DSHMiniAppViewer.open(selection.route, store: store)
        try Task.checkCancellation()
        guard navigation == request else { throw CancellationError() }
        miniApp = MiniAppPresentation(route: selection.route, name: name, viewer: viewer)
    }

    #if DSH_MINI_APP_WIDGET
    func openMiniAppWidgetLink(_ url: URL) async {
        guard url.scheme == VerificationMiniAppPins.scheme else { return }
        miniAppLinkFailed = false
        let id = VerificationMiniAppPins.pinID(from: url)
        do {
            guard let id, let pin = try VerificationMiniAppPins().read().first(where: { $0.id == id }) else {
                throw VerificationMiniAppPins.Failure.expired
            }
            try await openMiniApp(identifier: VerificationMiniAppSelection.studioPrefix + pin.routeID)
            #if DEBUG && targetEnvironment(simulator)
            await VerificationMiniAppWidgetSmoke.recordOpen(id, presentation: miniApp)
            #endif
        } catch is CancellationError {
            return
        } catch {
            miniAppLinkFailed = true
            #if DEBUG && targetEnvironment(simulator)
            if let id { VerificationMiniAppWidgetSmoke.recordRejection(id) }
            #endif
        }
    }
    #endif
}

@MainActor
struct VerificationMiniAppSheet: View {
    @Environment(\.dismiss) private var dismiss
    let presentation: VerificationIntentRouter.MiniAppPresentation

    var body: some View {
        NavigationStack {
            VerificationMiniAppWebView(webView: presentation.viewer.webView)
                .navigationTitle(presentation.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { dismiss() } label: { Image(systemName: "xmark").frame(minWidth: 44, minHeight: 44) }
                            .accessibilityLabel("关闭 Mini App")
                    }
                }
        }
    }
}

@MainActor
private struct VerificationMiniAppWebView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

#if DEBUG && DSH_MINI_APP_REACT && targetEnvironment(simulator)
@MainActor
enum VerificationStudioIntentSmoke {
    static func run() async throws -> [String: Bool] {
        let key = UUID().uuidString.lowercased()
        let route = try DSHMiniAppRoute(id: "scoped-intent-\(key)")
        let privateRoute = try DSHMiniAppRoute(id: "private-intent-\(key)")
        let studioID = VerificationMiniAppSelection.studioPrefix + route.id
        let privateID = VerificationMiniAppSelection.studioPrefix + privateRoute.id
        let studio = try VerificationMiniAppSelection.studioStore()
        let privateAccount = try DSHMiniAppStore.scoped(to: "private-studio-intent-fixture-\(key)")
        let router = VerificationIntentRouter.shared

        do {
            try await DSHMiniAppStore.shared.install(package(route, title: "Shared Mini App"))
            let draft = VerificationMiniAppStudioModel.Draft(id: route.id, name: "Studio Mini App",
                                                             entry: "src/main.jsx", code: """
                import React from 'react';
                import { createRoot } from 'react-dom/client';
                createRoot(document.getElementById('root')).render(<h1 id="intent-marker">Studio Mini App</h1>);
                """)
            let review = try await VerificationMiniAppStudioModel.prepare(draft, store: studio)
            _ = try await VerificationMiniAppStudioModel.publish(review, store: studio)
            try await privateAccount.install(package(privateRoute, title: "Private Mini App"))
            let query = VerificationMiniAppQuery()
            let choices = try await query.suggestedEntities()
            let nameMatches = try await query.entities(matching: "  MINI APP ")
            let selection = try await query.entities(for: [studioID, route.id, privateID, privateRoute.id, "studio:../escape"])
            let openedStudio = try await opens(studioID, title: "Studio Mini App")
            let openedShared = try await opens(route.id, title: "Shared Mini App")
            let privateStudioRejected = await missing(privateID)
            let privateSharedRejected = await missing(privateRoute.id)
            try await studio.remove(route)
            let removedStudioRejected = await missing(studioID)
            let stillShared = try await query.entities(for: [studioID, route.id])
            try await DSHMiniAppStore.shared.remove(route)
            try await privateAccount.remove(privateRoute)
            router.openConversations()

            return [
                "sameMiniAppIDHasTwoDistinctShortcutEntities": selection.map(\.id) == [studioID, route.id],
                "studioShortcutOpensScopedPage": openedStudio,
                "legacyShortcutOpensSharedPage": openedShared,
                "studioAndSharedPackagesSuggested": choices.contains { $0.id == studioID } &&
                    choices.contains { $0.id == route.id },
                "nameLookupFindsInstalledScopes": nameMatches.contains { $0.id == studioID } &&
                    nameMatches.contains { $0.id == route.id } && !nameMatches.contains { $0.id == privateID || $0.id == privateRoute.id },
                "unrelatedAccountStaysPrivate": privateStudioRejected && privateSharedRejected &&
                    !choices.contains { $0.id == privateID || $0.id == privateRoute.id },
                "removedStudioShortcutDoesNotFallBackToShared": removedStudioRejected && stillShared.map(\.id) == [route.id],
            ]
        } catch {
            router.openConversations()
            try? await studio.remove(route)
            try? await DSHMiniAppStore.shared.remove(route)
            try? await privateAccount.remove(privateRoute)
            throw error
        }
    }

    private static func package(_ route: DSHMiniAppRoute, title: String) -> DSHMiniAppPackage {
        .init(manifest: .init(id: route.id, name: title, version: 1),
              assets: ["index.html": Data("<h1 id=\"intent-marker\">\(title)</h1>".utf8)])
    }

    private static func opens(_ identifier: String, title: String) async throws -> Bool {
        _ = try await OpenVerificationMiniApp(miniApp: .init(id: identifier, name: "Untrusted caller title")).perform()
        guard let page = VerificationIntentRouter.shared.miniApp, page.name == title else { return false }
        for _ in 0..<45 {
            let text = try? await page.viewer.webView.evaluateJavaScript("document.getElementById('intent-marker')?.textContent")
            if text as? String == title { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    private static func missing(_ identifier: String) async -> Bool {
        do {
            _ = try await OpenVerificationMiniApp(miniApp: .init(id: identifier, name: "Missing")).perform()
            return false
        } catch DSHMiniAppError.notInstalled {
            return true
        } catch {
            return false
        }
    }
}
#endif
