#if DEBUG && targetEnvironment(simulator)
import DSHRuntime
import Foundation
import WebKit

@MainActor
enum VerificationIntentSmoke {
    private struct Report: Encodable {
        let passed: Bool
        let checks: [String: Bool]
        var error: String? = nil
    }

    static func runIfRequested() async {
        let arguments = ProcessInfo.processInfo.arguments
        if let flag = arguments.firstIndex(of: "--dsh-mini-app-shortcuts-smoke"), arguments.count > flag + 2,
           let run = UUID(uuidString: arguments[flag + 2]) {
            await prepareSystemShortcut(arguments[flag + 1], run: run)
            return
        }
        guard let flag = arguments.firstIndex(of: "--dsh-intents-smoke"),
              let runID = arguments.dropFirst(flag + 1).first.flatMap(UUID.init(uuidString:)) else { return }
        let report: Report
        do {
            let checks = try await exercise(runID: runID)
            report = Report(passed: checks.values.allSatisfy { $0 }, checks: checks)
        } catch {
            report = Report(passed: false, checks: [:], error: error.localizedDescription)
        }
        let output = URL.documentsDirectory.appendingPathComponent("DSHIntents-\(runID.uuidString).json")
        try? JSONEncoder().encode(report).write(to: output, options: .atomic)
    }

    private struct ShortcutFixtureReport: Encodable {
        let passed: Bool
        let name: String
        let error: String?
    }

    private static func prepareSystemShortcut(_ phase: String, run: UUID) async {
        guard ["seed", "cleanup"].contains(phase) else { return }
        let token = run.uuidString.lowercased()
        let name = "Shortcut Mini App " + String(token.prefix(8))
        let report: ShortcutFixtureReport
        do {
            #if DSH_MINI_APP_REACT
            let store = try DSHMiniAppStore.scoped(to: VerificationMiniAppStudio.defaultAccountScope)
            let prefix = "studio:"
            #else
            let store = DSHMiniAppStore.shared
            let prefix = ""
            #endif
            let route = try DSHMiniAppRoute(id: "shortcut-fixture-" + token)
            if phase == "seed" {
                let manifest = DSHMiniAppManifest(id: route.id, name: name, version: 1)
                try await store.install(.init(manifest: manifest, assets: ["index.html": Data("<h1>\(name)</h1>".utf8)]))
            } else {
                do { try await store.remove(route) }
                catch DSHMiniAppError.notInstalled {}
            }
            VerificationShortcuts.refreshInstalledMiniApps()
            let matches = try await VerificationMiniAppQuery().entities(matching: name.uppercased())
            let present = matches.contains { $0.id == prefix + route.id && $0.name == name }
            report = .init(passed: present == (phase == "seed"), name: name, error: nil)
        } catch {
            report = .init(passed: false, name: name, error: error.localizedDescription)
        }
        let output = URL.documentsDirectory.appendingPathComponent("DSHMiniAppShortcuts-\(run.uuidString)-\(phase).json")
        try? JSONEncoder().encode(report).write(to: output, options: .atomic)
    }

    private static func exercise(runID: UUID) async throws -> [String: Bool] {
        let store = DSHMiniAppStore.shared
        let router = VerificationIntentRouter.shared
        let id = "intent-\(runID.uuidString.lowercased())"
        let package = DSHMiniAppPackage(manifest: .init(id: id, name: "Intent Fixture", version: 1), assets: [
            "index.html": Data("<h1 id=\"intent-fixture\">Offline Intent Fixture</h1>".utf8),
        ])
        let route = try await store.install(package)
        do {
            let installed = try await VerificationMiniAppQuery().entities(for: [id, "missing-\(id)"])
            let entity = VerificationMiniAppEntity(id: id, name: "Title provided by caller")
            _ = try await OpenVerificationMiniApp(miniApp: entity).perform()
            let presentation = router.miniApp
            let loaded = await pageRendered(presentation?.viewer.webView)

            router.conversationPath = [.acp]
            _ = try await OpenVerificationConversations().perform()
            let openedConversations = router.miniApp == nil && router.conversationPath.isEmpty
            let invalid = await rejectsMiniApp("../invalid")
            try await store.remove(route)
            let removed = await rejectsMiniApp(id)
            return [
                "onlyInstalledEntityResolved": installed.count == 1 && installed[0].id == id,
                "validatedMiniAppOpened": presentation?.route == route && presentation?.name == "Intent Fixture",
                "offlinePageRendered": loaded,
                "conversationsAreaOpened": openedConversations,
                "invalidRouteRejected": invalid,
                "removedMiniAppRejected": removed && router.miniApp == nil,
            ]
        } catch {
            router.openConversations()
            try? await store.remove(route)
            throw error
        }
    }

    private static func pageRendered(_ webView: WKWebView?) async -> Bool {
        guard let webView else { return false }
        for _ in 0..<50 {
            if let text = try? await webView.evaluateJavaScript("document.getElementById('intent-fixture')?.textContent") as? String,
               text == "Offline Intent Fixture" { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    private static func rejectsMiniApp(_ id: String) async -> Bool {
        do {
            _ = try await OpenVerificationMiniApp(miniApp: .init(id: id, name: "Missing")).perform()
            return false
        } catch DSHMiniAppError.invalidManifest {
            return true
        } catch DSHMiniAppError.notInstalled {
            return true
        } catch {
            return false
        }
    }
}
#endif
