import DSHRuntime
import Foundation
import SwiftUI
import WebKit

@MainActor
@main
struct MiniAppSmoke: App {
    @State private var current: DSHMiniAppViewer?
    @State private var summary = "Checking Mini Apps"

    var body: some Scene {
        WindowGroup {
            VStack {
                Text(summary)
                if let current { MiniAppContent(webView: current.webView) }
            }
            .task { await run() }
        }
    }

    private struct Report: Encodable {
        let passed: Bool
        let checks: [String: Bool]
        var error: String?
    }

    private func run() async {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.count == 4, let runID = UUID(uuidString: arguments[1]),
              let port = Int(arguments[2]), (1024...65_535).contains(port),
              let key = Data(base64Encoded: arguments[3]) else { return }
        let report: Report
        do {
            var checks = try await exercise(runID: runID, port: port)
            let catalog = try await CatalogMiniAppChecks.run(runID: runID, port: port, key: key) { current = $0 }
            checks.merge(catalog) { _, result in result }
            report = Report(passed: checks.values.allSatisfy { $0 }, checks: checks)
        } catch {
            report = Report(passed: false, checks: [:], error: error.localizedDescription)
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let file = URL.documentsDirectory.appendingPathComponent("\(runID.uuidString).json")
            try encoder.encode(report).write(to: file, options: .atomic)
            summary = report.passed ? "Mini App checks passed" : "Mini App checks failed"
        } catch {
            summary = error.localizedDescription
        }
    }

    private func exercise(runID: UUID, port: Int) async throws -> [String: Bool] {
        let id = "smoke-\(runID.uuidString.lowercased())"
        let store = try DSHMiniAppStore.scoped(to: "\(id)-one")
        let sameStore = try DSHMiniAppStore.scoped(to: "\(id)-one")
        let otherStore = try DSHMiniAppStore.scoped(to: "\(id)-two")
        let listenerReachable = try await canReachNetworkFixture(port: port)
        let first = package(id: id, version: 1, port: port)
        let decoded = try DSHMiniAppPackage(archive: first.archive())
        let route = try await store.install(decoded)
        let routing = DSHMiniAppRoute(path: route.path) == route && DSHMiniAppRoute(path: route.path + "/other") == nil
        let installed = try await store.list().contains(first.manifest)
        let duplicateRejected = await rejects(.alreadyInstalled) { try await store.install(decoded) }
        let otherAccountCannotOpen = await rejects(.notInstalled) { try await otherStore.open(route) }
        let appDefaultCannotOpen = await rejects(.notInstalled) { try await DSHMiniAppStore.shared.open(route) }

        let second = package(id: id, version: 2, port: port)
        try await store.update(second)
        let staleUpdate = await rejects(.versionMustIncrease) { try await store.update(first) }
        let updatePreserved = try await store.open(route) == second
        let traversalRejected = ["../outside.js", "x/%2e%2e/outside.js", "x\\outside.js"].allSatisfy { path in
            var assets = second.assets
            assets[path] = Data("unsafe".utf8)
            do {
                _ = try DSHMiniAppPackage(manifest: second.manifest, assets: assets).archive()
                return false
            } catch {
                return error as? DSHMiniAppError == .invalidAssetPath
            }
        }

        let viewer = try await DSHMiniAppViewer.open(route, store: store)
        current = viewer
        let painted = try await pageIsReady(viewer.webView)
        let originalURL = viewer.webView.url
        let noExternalTraffic = try await viewer.webView.evaluateJavaScript("""
            document.body.dataset.fetchBlocked === 'yes' && document.body.dataset.imageBlocked === 'yes' &&
            !document.body.dataset.inline && typeof RTCPeerConnection === 'undefined'
            """) as? Bool == true
        _ = try await viewer.webView.evaluateJavaScript("document.getElementById('external').click(); true")
        try await Task.sleep(nanoseconds: 500_000_000)
        let navigationBlocked = originalURL != nil && viewer.webView.url == originalURL

        let secondViewer = try await DSHMiniAppViewer.open(route, store: store)
        current = secondViewer
        _ = try await pageIsReady(secondViewer.webView)
        let isolated = !viewer.webView.configuration.websiteDataStore.isPersistent &&
            !secondViewer.webView.configuration.websiteDataStore.isPersistent &&
            originalURL?.host != secondViewer.webView.url?.host
        try await store.remove(route)
        let removeVerified = try await store.list().allSatisfy { $0.id != id }
        let removedCannotOpen = await rejects(.notInstalled) { try await store.open(route) }
        var checks = ["archiveRoundTrip": decoded == first, "route": routing, "install": installed,
                "duplicateRejected": duplicateRejected, "versionPreserved": staleUpdate && updatePreserved,
                "pathTraversalRejected": traversalRejected, "htmlCssJs": painted,
                "networkAPIsAndInlineCodeBlocked": noExternalTraffic, "externalNavigationBlocked": navigationBlocked,
                "networkCanaryReachableWithoutPolicy": listenerReachable, "freshOriginAndSession": isolated,
                "accountStores": store === sameStore && otherAccountCannotOpen && appDefaultCannotOpen,
                "remove": removeVerified && removedCannotOpen]
        let react = try await ReactMiniAppChecks.run(id: "\(id)-react", store: store, port: port) { current = $0 }
        checks.merge(react) { old, _ in old }
        return checks
    }

    private func pageIsReady(_ webView: WKWebView) async throws -> Bool {
        try await waitForJavaScript("""
            document.body.dataset.ready === 'yes' && document.getElementById('title').textContent === 'Version 2' &&
            getComputedStyle(document.getElementById('title')).color === 'rgb(11, 22, 33)'
            """, in: webView)
    }

    private func canReachNetworkFixture(port: Int) async throws -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/baseline") else { return false }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let control = WKWebView(frame: .zero, configuration: configuration)
        control.load(URLRequest(url: url))
        return try await waitForJavaScript("document.body.innerText.trim() === 'baseline'", in: control)
    }

    private func waitForJavaScript(_ expression: String, in webView: WKWebView) async throws -> Bool {
        for _ in 0..<50 {
            try await Task.sleep(nanoseconds: 200_000_000)
            if (try? await webView.evaluateJavaScript(expression) as? Bool) == true { return true }
        }
        return false
    }

    private func rejects<T>(_ expected: DSHMiniAppError, operation: () async throws -> T) async -> Bool {
        do { _ = try await operation(); return false }
        catch { return error as? DSHMiniAppError == expected }
    }

    private func package(id: String, version: Int, port: Int) -> DSHMiniAppPackage {
        let fixture = "http://127.0.0.1:\(port)"
        let index = """
            <link rel="stylesheet" href="assets/style.css">
            <h1 id="title">Version \(version)</h1>
            <a id="external" href="\(fixture)/navigation">External</a>
            <script>document.body.dataset.inline = 'yes';</script>
            <script src="assets/main.js"></script>
            """
        let script = """
            const finish = (key, blocked) => {
                document.body.dataset[key] = blocked ? 'yes' : 'no';
                if (document.body.dataset.fetchBlocked && document.body.dataset.imageBlocked) {
                    document.body.dataset.ready = 'yes';
                }
            };
            fetch('\(fixture)/fetch').then(() => finish('fetchBlocked', false), () => finish('fetchBlocked', true));
            const image = new Image();
            image.onload = () => finish('imageBlocked', false);
            image.onerror = () => finish('imageBlocked', true);
            image.src = '\(fixture)/image';
            document.body.appendChild(image);
            """
        return DSHMiniAppPackage(manifest: .init(id: id, name: "Fixture Mini App", version: version), assets: [
            "index.html": Data(index.utf8), "assets/style.css": Data("h1 { color: rgb(11, 22, 33); }".utf8),
            "assets/main.js": Data(script.utf8),
        ])
    }
}

@MainActor
private struct MiniAppContent: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
