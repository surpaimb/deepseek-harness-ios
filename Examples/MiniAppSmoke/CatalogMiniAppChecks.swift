import DSHRuntime
import Foundation
import WebKit

@MainActor
enum CatalogMiniAppChecks {
    static func run(runID: UUID, port: Int, key: Data, show: (DSHMiniAppViewer) -> Void) async throws -> [String: Bool] {
        let base = URL(string: "http://127.0.0.1:\(port)")!
        let endpoint = base.appendingPathComponent("catalog/mini-apps.json")
        let origin = URL(string: "https://mini-apps.example")!
        let directory = URL.temporaryDirectory.appendingPathComponent(runID.uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try DSHMiniAppCatalogSource(endpoint: endpoint, signingKey: key,
                                                 universalLinkOrigin: origin, cacheDirectory: directory)
        let owner = "catalog-\(runID.uuidString)"
        let otherOwner = owner + "-other"
        let initial = try await source.refresh()
        guard let entry = initial.entries.first else { throw DSHMiniAppCatalogError.entryUnavailable }
        let id = entry.id
        let link = entry.universalLink
        let resolved = try await source.route(for: link, viewerAge: 13)
        let wrongLink = try await source.route(for: URL(string: link.absoluteString + "?override=1")!, viewerAge: 15)
        let hidden = try await source.route(for: link)
        let tooYoung = await rejects(.ageRestricted) { try await source.preview(id: id, accountID: owner, viewerAge: 12) }
        let preview = try await source.preview(id: id, accountID: owner, viewerAge: 13)
        let switchedAccount = await rejects(.staleReview) { try await source.install(preview, accountID: otherOwner, viewerAge: 13) }
        let changedAge = await rejects(.ageRestricted) { try await source.install(preview, accountID: owner, viewerAge: 12) }

        try await changeMode("tampered", base: base)
        let badArchive = await rejects(.invalidArchive) { try await source.install(preview, accountID: owner, viewerAge: 13) }
        let store = try await source.installationStore(for: owner)
        let untouched = try await store.list().isEmpty
        try await changeMode("initial", base: base)
        let route = try await source.install(preview, accountID: owner, viewerAge: 13)
        let otherStore = try await source.installationStore(for: otherOwner)
        let otherEmpty = try await otherStore.list().isEmpty
        let consumed = await rejects(.staleReview) { try await source.install(preview, accountID: owner, viewerAge: 13) }
        let oldInstalled = try await store.open(route).manifest.version
        let reopened = try DSHMiniAppCatalogSource(endpoint: endpoint, signingKey: key,
                                                   universalLinkOrigin: origin, cacheDirectory: directory)
        let cached = try await reopened.cached()

        try await changeMode("upgrade", base: base)
        let updated = try await reopened.refresh()
        let stale = await rejects(.staleReview) { try await source.install(preview, accountID: owner, viewerAge: 13) }
        let upgrade = try await source.preview(id: id, accountID: owner, viewerAge: 13)
        let sameRoute = try await source.install(upgrade, accountID: owner, viewerAge: 13) == route
        let viewer = try await DSHMiniAppViewer.open(route, store: store)
        show(viewer)
        let painted = try await rendered(viewer.webView)

        try await changeMode("older", base: base)
        let rollback = await rejects(.catalogRollback) { try await source.refresh() }
        try await changeMode("conflicting", base: base)
        let conflict = await rejects(.catalogRollback) { try await source.refresh() }
        try await changeMode("invalid-signature", base: base)
        let signatureRejected = await rejects(.invalidSignature) { try await source.refresh() }
        try await changeMode("expired", base: base)
        let expired = await rejects(.expiredCatalog) { try await source.refresh() }
        try await changeMode("invalid-link", base: base)
        let invalidLink = await rejects(.invalidCatalog) { try await source.refresh() }
        let redirectSource = try DSHMiniAppCatalogSource(endpoint: base.appendingPathComponent("catalog/redirect.json"),
                                                         signingKey: key, universalLinkOrigin: origin, cacheDirectory: directory)
        let redirectRejected = await rejects(.invalidResponse) { try await redirectSource.refresh() }
        let cachedUpgrade = try await source.cached().revision == updated.revision

        try await changeMode("retired", base: base)
        _ = try await source.refresh()
        let retiredLink = try await source.route(for: link, viewerAge: 13)
        let preserved = try await store.open(route).manifest.version == 2
        try await store.remove(route)
        let removed = try await store.list().isEmpty
        return [
            "catalogExactLinkAndAgeGate": resolved?.id == id && wrongLink == nil && hidden == nil && tooYoung && changedAge,
            "catalogRejectsAccountSwitch": switchedAccount && otherEmpty,
            "catalogRejectsTamperedArchive": badArchive && untouched,
            "catalogCacheAndPlanReplay": cached.revision == initial.revision && consumed && oldInstalled == 1,
            "catalogUpgradeAndOfflineRender": stale && upgrade.installedVersion == 1 && sameRoute && painted,
            "catalogSignatureExpiryAndRevisionChecks": rollback && conflict && signatureRejected && expired && cachedUpgrade,
            "catalogRejectsLinkMismatchAndHTTPRedirect": invalidLink && redirectRejected,
            "catalogRetirementPreservesInstalledPackage": retiredLink == nil && preserved && removed,
        ]
    }

    private static func changeMode(_ mode: String, base: URL) async throws {
        var request = URLRequest(url: base.appendingPathComponent("mode/\(mode)"))
        request.httpMethod = "POST"
        let (_, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 204 else { throw DSHMiniAppCatalogError.invalidResponse }
    }

    private static func rendered(_ webView: WKWebView) async throws -> Bool {
        for _ in 0..<50 {
            let state = try? await webView.evaluateJavaScript("document.body.dataset.ready === 'yes' && document.getElementById('title').textContent === 'Catalog version 2'")
            if state as? Bool == true { return true }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    private static func rejects<T>(_ expected: DSHMiniAppCatalogError, _ operation: () async throws -> T) async -> Bool {
        do { _ = try await operation(); return false }
        catch { return error as? DSHMiniAppCatalogError == expected }
    }
}
