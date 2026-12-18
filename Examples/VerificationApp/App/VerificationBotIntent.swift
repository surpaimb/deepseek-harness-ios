import AppIntents
import DSHRuntime
import SwiftUI

struct OpenVerificationBot: AppIntent {
    static let title: LocalizedStringResource = "Open Bot"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @available(*, deprecated) static var openAppWhenRun: Bool { true }
    @available(iOS 26.0, *) static var supportedModes: IntentModes { .foreground(.immediate) }

    @Parameter(title: "Bot") var bot: VerificationBotEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$bot)")
    }

    init() {}

    init(bot: VerificationBotEntity) {
        self.bot = bot
    }

    @MainActor func perform() async throws -> some IntentResult {
        try VerificationIntentRouter.shared.openBot(identifier: bot.id)
        return .result()
    }
}

struct VerificationBotEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Local Bot"
    static let defaultQuery = VerificationBotQuery()

    let id: UUID
    let name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", image: .init(systemName: "person.crop.circle"))
    }
}

struct VerificationBotQuery: EntityStringQuery {
    static func localBots() throws -> [DSHBot] {
        let scope = VerificationHarnessScope()
        return try DSHBots.storedBots(privateDirectory: scope.supportRoot, accountID: scope.accountID,
                                      workspaceID: scope.workspaceID)
    }

    func entities(for identifiers: [UUID]) async throws -> [VerificationBotEntity] {
        let bots = try Self.localBots()
        return identifiers.compactMap { id in
            bots.first(where: { $0.id == id }).map { .init(id: $0.id, name: $0.name) }
        }
    }

    func suggestedEntities() async throws -> [VerificationBotEntity] {
        try Self.localBots().map { .init(id: $0.id, name: $0.name) }
    }

    func entities(matching string: String) async throws -> [VerificationBotEntity] {
        let term = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...128).contains(term.utf8.count) else { return [] }
        return try await suggestedEntities().filter {
            $0.name.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                          locale: .current) != nil
        }
    }
}

@MainActor
struct VerificationBotIntentNavigation: ViewModifier {
    @ObservedObject var harness: Harness
    @ObservedObject var routes: VerificationIntentRouter
    @State private var openingFailed = false

    func body(content: Content) -> some View {
        content.task(id: routes.botRequest?.id) {
            guard let request = routes.botRequest else { return }
            await routes.handOffBot(request) {
                do {
                    try await open(request)
                    routes.showOpenedBot(request)
                } catch is CancellationError {
                    return
                } catch {
                    guard routes.botRequest == request else { return }
                    openingFailed = true
                }
            }
        }
        .alert("无法打开 Bot", isPresented: $openingFailed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请确认 Bot 仍在当前工作区，以及当前会话已结束。")
        }
        #if DEBUG && targetEnvironment(simulator) && DSH_MINI_APP_WIDGET
        .task { await VerificationBotIntentSmoke.runIfRequested(harness: harness) }
        #endif
    }

    private func open(_ request: VerificationIntentRouter.BotRequest) async throws {
        guard !harness.connecting, !harness.running, harness.orderedBotRound == nil else {
            throw DSHBotsError.busy
        }
        if harness.client == nil || !harness.eventsConnected {
            await harness.connect()?.value
        }
        guard routes.botRequest == request else { throw CancellationError() }
        guard let botRouter = harness.botRouter, harness.eventsConnected else { throw DSHBotsError.notFound }
        let session = try await botRouter.open(.direct(bot: request.botID))
        guard routes.botRequest == request else { throw CancellationError() }
        guard harness.botRouter === botRouter, harness.orderedBotRound == nil else {
            throw DSHBotsError.busy
        }
        try await harness.focusSavedSession(session)
        #if DSH_MINI_APP_WIDGET
        if routes.botRequest == request { harness.focusProgressConversation() }
        #endif
    }
}

#if DEBUG && targetEnvironment(simulator) && DSH_MINI_APP_WIDGET
@MainActor
private enum VerificationBotIntentSmoke {
    private struct Report: Encodable {
        let checks: [String: Bool]
        let passed: Bool
        let error: String?
    }

    static func runIfRequested(harness: Harness) async {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: "--dsh-bot-intent-smoke"),
              let run = arguments.dropFirst(flag + 1).first.flatMap(UUID.init(uuidString:)) else { return }
        let report: Report
        do {
            let checks = try await exercise(harness: harness, run: run)
            report = Report(checks: checks, passed: checks.values.allSatisfy { $0 }, error: nil)
        } catch {
            report = Report(checks: [:], passed: false, error: error.localizedDescription)
        }
        let output = URL.documentsDirectory.appendingPathComponent("DSHBotIntent-\(run.uuidString).json")
        try? JSONEncoder().encode(report).write(to: output, options: .atomic)
    }

    private static func exercise(harness: Harness, run: UUID) async throws -> [String: Bool] {
        let scope = VerificationHarnessScope()
        guard scope.fixtureEndpoint != nil,
              scope.accountID == "verification-progress-" + run.uuidString.lowercased() else {
            throw DSHBotsError.invalidInput
        }
        let noRPC = try DSHClient(port: 1, token: "offline-roster")
        let local = try DSHBots(client: noRPC, privateDirectory: scope.supportRoot, accountID: scope.accountID,
                                workspaceID: scope.workspaceID)
        let elsewhere = try DSHBots(client: noRPC, privateDirectory: scope.supportRoot, accountID: scope.accountID,
                                    workspaceID: "other-workspace")
        let name = "Résumé Planner"
        let first = try await local.createBot(name: name)
        let second = try await local.createBot(name: name)
        let inaccessible = try await elsewhere.createBot(name: name)
        VerificationShortcuts.refreshLocalBots()

        let query = VerificationBotQuery()
        let cold = harness.client == nil
        let matches = try await query.entities(matching: " RESUME planner ")
        let resolved = try await query.entities(for: [second.id, inaccessible.id, first.id])
        let otherWorkspaceRejected: Bool
        do {
            _ = try await OpenVerificationBot(bot: .init(id: inaccessible.id, name: name)).perform()
            otherWorkspaceRejected = false
        } catch DSHBotsError.notFound {
            otherWorkspaceRejected = VerificationIntentRouter.shared.botRequest == nil
        }

        let expected = second.id.uuidString.lowercased()
        _ = try await OpenVerificationBot(bot: .init(id: first.id, name: name)).perform()
        let clock = ContinuousClock()
        let startingDeadline = clock.now.advanced(by: .seconds(8))
        while !harness.connecting, harness.sessionID == nil, clock.now < startingDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let supersededWhileConnecting = harness.connecting
        let firstRequest = VerificationIntentRouter.shared.botRequest
        _ = try await OpenVerificationBot(bot: .init(id: second.id, name: "Stale shortcut title")).perform()
        let currentRequest = VerificationIntentRouter.shared.botRequest
        let deadline = clock.now.advanced(by: .seconds(20))
        while (harness.sessionID != expected || harness.connecting), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        let opened = harness.sessionID == expected && harness.eventsConnected && !harness.connecting
        let history = opened ? try await harness.client?.call("session/history", params: [
            "sessionId": .string(expected), "offset": .integer(0), "limit": .integer(100)
        ]) : nil
        return [
            "queryBeforeRuntimeStart": cold,
            "normalizedNameMatchKeepsBothIds": matches.map(\.id) == [first.id, second.id],
            "onlyCurrentScopeIdsResolve": resolved.map(\.id) == [second.id, first.id],
            "otherWorkspaceIntentRejected": otherWorkspaceRejected,
            "selectedBotOpensViaColdHost": opened,
            "latestRequestWinsDuringColdStart": supersededWhileConnecting && firstRequest?.botID == first.id &&
                currentRequest?.botID == second.id && VerificationIntentRouter.shared.openedBotRequest == currentRequest?.id,
            "openingDoesNotStartModelTurn": !harness.running &&
                history?["events"]?.array?.allSatisfy { $0["type"]?.string != "turn/start" } == true,
        ]
    }
}
#endif
