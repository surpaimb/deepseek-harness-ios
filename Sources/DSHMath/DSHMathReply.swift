#if os(iOS)
import SwiftUI
import WebKit

/// Displays plain reply text with local KaTeX formulas. Retain it while displaying its view.
@MainActor
public final class DSHMathRenderer: NSObject, WKNavigationDelegate {
    public static let maximumReplyBytes = 64 * 1024
    public let webView: WKWebView

    private enum Content: Equatable {
        case reply(String)
        case formula(String, displayMode: Bool)
    }

    private var content: Content = .reply("")
    private var loaded = false

    public override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.setURLSchemeHandler(MathAssets(), forURLScheme: MathAssets.scheme)
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.allowsLinkPreview = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.load(URLRequest(url: MathAssets.page))
    }

    public func display(_ text: String) {
        setContent(.reply(bounded(text)))
    }

    /// Displays one formula as LaTeX without scanning it for reply delimiters.
    public func displayFormula(_ latex: String, displayMode: Bool = true) {
        setContent(.formula(bounded(latex), displayMode: displayMode))
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView.url == MathAssets.page else { return }
        loaded = true
        renderContent()
    }

    public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.targetFrame?.isMainFrame == true && action.request.url == MathAssets.page ? .allow : .cancel
    }

    private func bounded(_ text: String) -> String {
        String(decoding: text.utf8.prefix(Self.maximumReplyBytes), as: UTF8.self)
    }

    private func setContent(_ content: Content) {
        guard content != self.content else { return }
        self.content = content
        if loaded { renderContent() }
    }

    private func renderContent() {
        let script: String
        let arguments: [String: Any]
        switch content {
        case .reply(let reply):
            script = "window.renderDSHReply(reply)"
            arguments = ["reply": reply]
        case .formula(let latex, let displayMode):
            script = "window.renderDSHFormula(latex, displayMode)"
            arguments = ["latex": latex, "displayMode": displayMode]
        }
        webView.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page, completionHandler: nil)
    }
}

@MainActor
public struct DSHMathReply: UIViewRepresentable {
    private let text: String

    public init(_ text: String) {
        self.text = text
    }

    public func makeCoordinator() -> DSHMathRenderer { DSHMathRenderer() }

    public func makeUIView(context: Context) -> WKWebView { context.coordinator.webView }

    public func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.display(text)
    }
}

@MainActor
private final class MathAssets: NSObject, WKURLSchemeHandler {
    static let scheme = "dsh-math"
    static let page = URL(string: "dsh-math://renderer/index.html")!
    private static let assetTypes = ["/index.html": "text/html", "/reply.js": "text/javascript", "/reply.css": "text/css",
                                     "/katex/katex.min.js": "text/javascript", "/katex/auto-render.min.js": "text/javascript",
                                     "/katex/katex.min.css": "text/css"]

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, url.scheme == Self.scheme, url.host == Self.page.host,
              url.port == nil, url.user == nil, url.password == nil, url.query == nil,
              let type = Self.contentType(path: url.path),
              let data = try? Data(contentsOf: Bundle.module.bundleURL.appendingPathComponent("Resources" + url.path)) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let contentType = type.hasPrefix("text/") ? "\(type); charset=utf-8" : type
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": contentType,
            "X-Content-Type-Options": "nosniff",
        ]) else {
            task.didFailWithError(URLError(.badServerResponse))
            return
        }
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

    private static func contentType(path: String) -> String? {
        if let type = assetTypes[path] { return type }
        return path.range(of: #"^/katex/fonts/KaTeX_[A-Za-z0-9-]+\.woff2$"#, options: .regularExpression) == nil ? nil : "font/woff2"
    }
}
#endif
