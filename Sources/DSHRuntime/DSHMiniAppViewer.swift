import Foundation

#if os(iOS)
import WebKit

/// Owns a Mini App's temporary web view and navigation policy. Retain the viewer while displaying it.
@MainActor
public final class DSHMiniAppViewer: NSObject, WKNavigationDelegate, WKUIDelegate {
    public let webView: WKWebView
    private let resources: MiniAppResources

    /// Load an installed snapshot. A new viewer gets a fresh origin and website data store.
    public static func open(_ route: DSHMiniAppRoute, store: DSHMiniAppStore = .shared) async throws -> DSHMiniAppViewer {
        let package = try await store.open(route)
        guard let rules = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "dsh-mini-app-offline-v1",
            encodedContentRuleList: """
            [
              {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^dsh-miniapp://"},"action":{"type":"ignore-previous-rules"}}
            ]
            """
        ) else { throw DSHMiniAppError.isolationUnavailable }
        try Task.checkCancellation()
        return try DSHMiniAppViewer(package: package, rules: rules)
    }

    private init(package: DSHMiniAppPackage, rules: WKContentRuleList) throws {
        let resources = MiniAppResources(package: package)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.userContentController.add(rules)
        configuration.userContentController.addUserScript(WKUserScript(
            source: """
            for (const name of ["RTCPeerConnection", "webkitRTCPeerConnection", "WebTransport",
                                "SharedWorker", "Worker", "BroadcastChannel"]) {
                Object.defineProperty(globalThis, name, { value: undefined, writable: false, configurable: false });
            }
            """,
            injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page
        ))
        configuration.setURLSchemeHandler(resources, forURLScheme: MiniAppResources.scheme)
        self.resources = resources
        self.webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsLinkPreview = false
        webView.load(URLRequest(url: try resources.entryURL()))
    }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard navigationAction.targetFrame?.isMainFrame == true, !navigationAction.shouldPerformDownload,
              navigationAction.request.httpMethod == "GET", resources.isHTML(navigationAction.request.url) else {
            return .cancel
        }
        return .allow
    }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard navigationResponse.isForMainFrame, navigationResponse.canShowMIMEType,
              resources.isHTML(navigationResponse.response.url) else { return .cancel }
        return .allow
    }

    public func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                        initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        .deny
    }

    public func webView(_ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin,
                        initiatedByFrame frame: WKFrameInfo, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }

    @available(iOS 27.0, *)
    public func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                        initiatedBy frame: WKFrameInfo) async -> WKPermissionDecision {
        .deny
    }
}

@MainActor
private final class MiniAppResources: NSObject, WKURLSchemeHandler {
    static let scheme = "dsh-miniapp"
    private let host = UUID().uuidString.lowercased()
    private let package: DSHMiniAppPackage

    private static let policy = """
        default-src 'none'; script-src dsh-miniapp:; style-src dsh-miniapp: 'unsafe-inline'; \
        img-src dsh-miniapp:; font-src dsh-miniapp:; connect-src 'none'; worker-src 'none'; \
        frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'
        """

    init(package: DSHMiniAppPackage) {
        self.package = package
    }

    func entryURL() throws -> URL {
        guard let url = URL(string: "\(Self.scheme)://\(host)/\(package.manifest.entryPoint)") else {
            throw DSHMiniAppError.invalidAssetPath
        }
        return url
    }

    func isHTML(_ url: URL?) -> Bool {
        guard let path = path(for: url), package.assets[path] != nil else { return false }
        return DSHMiniAppPackage.mimeType(for: path) == "text/html"
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let request = urlSchemeTask.request
        guard request.httpMethod == "GET", let url = request.url, let path = path(for: url),
              let asset = package.assets[path], let type = DSHMiniAppPackage.mimeType(for: path) else {
            urlSchemeTask.didFailWithError(URLError(.resourceUnavailable))
            return
        }
        let bytes: Data
        var headers = ["Content-Type": type, "X-Content-Type-Options": "nosniff", "Cache-Control": "no-store"]
        if type == "text/html" {
            headers["Content-Type"] = "text/html; charset=utf-8"
            headers["Content-Security-Policy"] = Self.policy + "; sandbox allow-scripts"
            headers["Referrer-Policy"] = "no-referrer"
            headers["X-DNS-Prefetch-Control"] = "off"
            let shell = """
                <!doctype html><html><head><meta charset="utf-8">
                <meta http-equiv="Content-Security-Policy" content="\(Self.policy)">
                <meta name="referrer" content="no-referrer">
                </head><body>
                """
            bytes = Data(shell.utf8) + asset + Data("</body></html>".utf8)
        } else {
            bytes = asset
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else {
            urlSchemeTask.didFailWithError(URLError(.badServerResponse))
            return
        }
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(bytes)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    private func path(for url: URL?) -> String? {
        guard let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == Self.scheme, parts.host == host,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.query == nil,
              parts.percentEncodedPath.first == "/" else { return nil }
        let path = String(parts.percentEncodedPath.dropFirst())
        return DSHMiniAppPackage.isValidAssetPath(path) ? path : nil
    }
}
#endif
