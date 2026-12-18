#if os(iOS)
import UIKit
import WebKit

/// A separate, passive WebKit view that receives activity states but never the visited page or its data.
@MainActor
final class NativeBrowserWebEffects: NSObject, WKNavigationDelegate {
    let view: WKWebView
    private var phase = ""
    private var ready = false
    private var lastMode = "light"

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.setURLSchemeHandler(BrowserEffectsAssets(), forURLScheme: BrowserEffectsAssets.scheme)
        view = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        view.navigationDelegate = self
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        view.accessibilityIdentifier = "dsh.browser.web-effects"
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false
        view.load(URLRequest(url: BrowserEffectsAssets.page))
    }

    func update(_ phase: NativeBrowserActivity.Phase?, dark: Bool) {
        switch phase {
        case .performing: self.phase = "performing"
        case .completed: self.phase = "completed"
        default: self.phase = ""
        }
        lastMode = dark ? "dark" : "light"
        apply()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView.url == BrowserEffectsAssets.page else { return }
        ready = true
        apply()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.request.url == BrowserEffectsAssets.page && action.targetFrame?.isMainFrame == true ? .allow : .cancel
    }

    private func apply() {
        view.isHidden = phase.isEmpty || !ready
        guard ready else { return }
        view.callAsyncJavaScript("window.updateDSHBrowserEffects?.(phase, mode)",
                                 arguments: ["phase": phase, "mode": lastMode], in: nil, in: .page, completionHandler: nil)
    }
}

@MainActor
private final class BrowserEffectsAssets: NSObject, WKURLSchemeHandler {
    static let scheme = "dsh-browser-effects"
    static let page = URL(string: "dsh-browser-effects://activity/index.html")!
    private static let types = ["index.html": "text/html", "activity.js": "text/javascript",
                                "ai-motion.js": "text/javascript", "page-agent-ui.js": "text/javascript"]

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, url.scheme == Self.scheme, url.host == Self.page.host,
              url.port == nil, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              let type = Self.types[url.lastPathComponent], url.path == "/" + url.lastPathComponent,
              let data = try? Data(contentsOf: Bundle.module.bundleURL
                    .appendingPathComponent("BrowserEffects", isDirectory: true).appendingPathComponent(url.lastPathComponent)),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                  "Content-Type": type + "; charset=utf-8", "X-Content-Type-Options": "nosniff",
              ]) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}
#endif
