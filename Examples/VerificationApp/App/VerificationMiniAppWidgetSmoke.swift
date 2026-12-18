#if DEBUG && DSH_MINI_APP_WIDGET && targetEnvironment(simulator)
import DSHRuntime
import Foundation

@MainActor
enum VerificationMiniAppWidgetSmoke {
    private struct PhaseReport: Codable {
        var passed: Bool
        var link: URL? = nil
        var name: String? = nil
        var error: String? = nil
    }

    private struct OpenExpectation: Codable {
        let run: UUID
        let name: String
    }

    static func runIfRequested() async {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: "--dsh-mini-app-widget-smoke"), arguments.count > flag + 2,
              let run = UUID(uuidString: arguments[flag + 2]) else { return }
        let stage = arguments[flag + 1]
        guard ["seed", "update", "unpin", "cleanup"].contains(stage) else { return }
        do {
            let report = try await exercise(stage, run: run)
            try save(report, at: reportURL(run, stage))
        } catch {
            try? save(PhaseReport(passed: false, error: error.localizedDescription), at: reportURL(run, stage))
        }
    }

    private static func exercise(_ stage: String, run: UUID) async throws -> PhaseReport {
        let key = run.uuidString.lowercased()
        let id = "widget-smoke-" + key
        let name = "Widget Fixture " + String(key.prefix(6))
        let route = try DSHMiniAppRoute(id: id)
        let scope = VerificationMiniAppStudio.defaultAccountScope
        let store = try DSHMiniAppStore.scoped(to: scope)
        let privateScope = "widget-smoke-private-" + key
        let privateStore = try DSHMiniAppStore.scoped(to: privateScope)
        let model = VerificationMiniAppStudioModel(accountScope: scope)
        let pins = try VerificationMiniAppPins()
        if stage == "cleanup" {
            let pin = try? pins.read().first { $0.routeID == id }
            _ = try? pins.setPinned(false, routeID: id, name: "")
            try? await store.remove(route)
            try? await privateStore.remove(route)
            if let pin { try? FileManager.default.removeItem(at: expectationURL(pin.id)) }
            if let seed = try? JSONDecoder().decode(PhaseReport.self, from: Data(contentsOf: reportURL(run, "seed"))),
               let original = seed.link.flatMap(VerificationMiniAppPins.pinID(from:)) {
                try? FileManager.default.removeItem(at: expectationURL(original))
            }
            return .init(passed: true)
        }
        if stage == "seed" {
            let fixture = package(id: id, name: name, version: 1)
            try await store.install(fixture)
            try await privateStore.install(package(id: id, name: "Private account fixture", version: 1))
            let privateModel = VerificationMiniAppStudioModel(accountScope: privateScope)
            await privateModel.loadLibrary()
            guard let privateFixture = privateModel.installed.first else { throw VerificationMiniAppPins.Failure.invalid }
            privateModel.setPinned(true, manifest: privateFixture)
            let privatePinRefused = !(try pins.read().contains { $0.routeID == id })
            await model.loadLibrary()
            model.setPinned(true, manifest: fixture.manifest)
            guard let pin = try pins.read().first(where: { $0.routeID == id }),
                  let link = VerificationMiniAppPins.link(for: pin.id),
                  let modified = URL(string: link.absoluteString + "?route=private") else {
                throw VerificationMiniAppPins.Failure.expired
            }
            try save(OpenExpectation(run: run, name: name), at: expectationURL(pin.id))
            let strictLink = VerificationMiniAppPins.pinID(from: link) == pin.id &&
                VerificationMiniAppPins.pinID(from: modified) == nil && !link.absoluteString.contains(id)
            return .init(passed: privatePinRefused && strictLink && model.pinnedIDs.contains(id), link: link, name: name)
        }

        let seed = try JSONDecoder().decode(PhaseReport.self, from: Data(contentsOf: reportURL(run, "seed")))
        guard let original = seed.link.flatMap(VerificationMiniAppPins.pinID(from:)) else {
            throw VerificationMiniAppPins.Failure.invalid
        }
        if stage == "update" {
            let newName = name + " Updated"
            try await store.update(package(id: id, name: newName, version: 2))
            await model.loadLibrary()
            let entry = try pins.read().first { $0.routeID == id }
            try save(OpenExpectation(run: run, name: newName), at: expectationURL(original))
            return .init(passed: entry?.id == original && entry?.name == newName, name: newName)
        }
        await model.loadLibrary()
        let current = try await store.open(route)
        model.setPinned(false, manifest: current.manifest)
        let revoked = try pins.read().allSatisfy { $0.id != original }
        return .init(passed: !model.pinnedIDs.contains(id) && revoked)
    }

    static func recordOpen(_ pin: UUID, presentation: VerificationIntentRouter.MiniAppPresentation?) async {
        guard let expected = expectation(pin), let presentation else { return }
        var rendered = false
        for _ in 0..<50 {
            if let text = try? await presentation.viewer.webView.evaluateJavaScript("document.querySelector('h1')?.textContent") as? String,
               text == expected.name {
                rendered = true
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let report = PhaseReport(passed: rendered && presentation.name == expected.name, name: presentation.name)
        try? save(report, at: reportURL(expected.run, "opened"))
    }

    static func recordRejection(_ pin: UUID) {
        guard let expected = expectation(pin) else { return }
        try? save(PhaseReport(passed: true), at: reportURL(expected.run, "rejected"))
    }

    private static func package(id: String, name: String, version: Int) -> DSHMiniAppPackage {
        .init(manifest: .init(id: id, name: name, version: version), assets: ["index.html": Data("<h1>\(name)</h1>".utf8)])
    }

    private static func reportURL(_ run: UUID, _ phase: String) -> URL {
        URL.documentsDirectory.appendingPathComponent("DSHMiniAppWidget-\(run.uuidString)-\(phase).json")
    }

    private static func expectationURL(_ id: UUID) -> URL {
        URL.temporaryDirectory.appendingPathComponent("DSHMiniAppWidget-\(id.uuidString).json")
    }

    private static func expectation(_ id: UUID) -> OpenExpectation? {
        guard let data = try? Data(contentsOf: expectationURL(id)) else { return nil }
        return try? JSONDecoder().decode(OpenExpectation.self, from: data)
    }

    private static func save(_ value: some Encodable, at url: URL) throws {
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }
}
#endif
