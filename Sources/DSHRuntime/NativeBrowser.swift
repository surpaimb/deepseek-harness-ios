import Foundation

#if os(iOS)
import UIKit
import WebKit
#endif

public enum NativeBrowserError: Error, Equatable, LocalizedError, Sendable {
    case invalidOrigins
    case originNotAllowed
    case filterUnavailable
    case pageNotReady
    case pageChanged
    case invalidSnapshotLimits
    case invalidSnapshot
    case invalidInteraction
    case interactionDenied
    case interactionInProgress
    case interactionTargetUnavailable
    case fileTransferFailed
    case fileTransferTooLarge

    public var errorDescription: String? {
        switch self {
        case .invalidOrigins: return "Approve up to 16 HTTPS or local loopback origins."
        case .originNotAllowed: return "This address is outside the browser's approved origins."
        case .filterUnavailable: return "The browser could not start its resource filter."
        case .pageNotReady: return "The browser has no loaded page to inspect."
        case .pageChanged: return "The page changed while the operation was pending."
        case .invalidSnapshotLimits: return "The text or link limit is out of range."
        case .invalidSnapshot: return "The browser could not read this page."
        case .invalidInteraction: return "Use a listed control and valid browser action parameters."
        case .interactionDenied: return "The browser action was declined."
        case .interactionInProgress: return "A browser action is already awaiting approval."
        case .interactionTargetUnavailable: return "The approved control is unavailable or has changed."
        case .fileTransferFailed: return "The browser file transfer could not be completed."
        case .fileTransferTooLarge: return "The file exceeds the browser's transfer limit."
        }
    }
}

public struct NativeBrowserLink: Codable, Equatable, Sendable {
    public let title: String
    public let url: URL
    public let isApproved: Bool
}

public struct NativeBrowserPage: Codable, Equatable, Sendable {
    public let url: URL
    public let title: String
    public let text: String
    public let textTruncated: Bool
    public let links: [NativeBrowserLink]
}

public enum NativeBrowserInteraction: Equatable, Sendable {
    case pressButton
    case fillText(String)
    case selectOption(NativeBrowserOption)

    var controlKind: NativeBrowserControl.Kind {
        switch self {
        case .pressButton: .button
        case .fillText: .textEntry
        case .selectOption: .select
        }
    }
}

public struct NativeBrowserInteractionPreview: Equatable, Sendable {
    public let pageURL: URL
    public let elementID: String
    public let label: String
    public let interaction: NativeBrowserInteraction
}

public struct NativeBrowserOption: Codable, Equatable, Sendable {
    /// Page-local index. Use it with the control from the same read.
    public let id: Int
    public let label: String
}

public struct NativeBrowserControl: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case button, textEntry, select }

    public let elementID: String
    public let label: String
    public let kind: Kind
    public let options: [NativeBrowserOption]?
}

public enum NativeBrowserScrollDirection: String, Codable, CaseIterable, Sendable { case up, down, left, right }

public struct NativeBrowserRegionScrollPreview: Equatable, Sendable {
    public let pageURL: URL
    public let regionID: String
    public let label: String
    public let direction: NativeBrowserScrollDirection
}

public struct NativeBrowserFormSubmission: Equatable, Sendable {
    public let pageURL: URL
    public let actionURL: URL
}

#if os(iOS)
struct NativeBrowserDocument: Equatable {
    let url: URL
    let generation: UInt64
}

struct NativeBrowserOutline: Encodable {
    let outline: String
    let pageTop: Double
    let pageBelow: Double
    let viewportHeight: Double
    let pageLeft: Double
    let pageRight: Double
    let viewportWidth: Double
    let regions: [NativeBrowserScrollRegion]?
}

struct NativeBrowserScrollRegion: Encodable {
    let id: String
    let label: String
    let directions: [NativeBrowserScrollDirection]
}

/// An isolated browser which loads resources from a finite set of host-approved origins.
/// The host presents the view and obtains consent before sharing a page snapshot with another component.
@MainActor
public final class NativeBrowser: NSObject, WKNavigationDelegate, WKUIDelegate {
    public typealias ApproveForm = @MainActor @Sendable (NativeBrowserFormSubmission) async throws -> Bool
    public struct UploadAccess: Sendable {
        let workspace: DSHWorkspace
        let selectFile: @MainActor @Sendable (URL) async throws -> URL?

        public init(workspace: DSHWorkspace, selectFile: @escaping @MainActor @Sendable (URL) async throws -> URL?) {
            self.workspace = workspace
            self.selectFile = selectFile
        }
    }

    private let webView: WKWebView
    private let container = UIView()
    private let feedback = NativeBrowserActivityOverlay()
    private let origins: Set<BrowserOrigin>
    private let ruleDirectory: URL
    private let uploadAccess: UploadAccess?
    private let approveForm: ApproveForm?
    private var stagedUploads = 0
    private var stagedUploadBytes = 0
    private var approvedFormUpload: NativeBrowserDocument?
    private static let inspectionWorld = WKContentWorld.world(name: "DSHPageInspection")
    private var inspector: WKContentWorld { Self.inspectionWorld }
    private static let pageControllerSource = Bundle.module.url(forResource: "PageController", withExtension: "js", subdirectory: "PageController")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    private var navigationGeneration: UInt64 = 0
    private var interactionPending = false
    private var viewportObservations: [NSKeyValueObservation] = []

    public var contentView: UIView { container }
    public var activity: NativeBrowserActivity? { feedback.activity }
    public var showsActivityFeedback: Bool {
        get { feedback.enabled }
        set { feedback.enabled = newValue }
    }
    public var url: URL? { webView.url }
    public var isLoading: Bool { webView.isLoading }
    public var canGoBack: Bool { webView.canGoBack }
    public var canGoForward: Bool { webView.canGoForward }
    public var supportsControlledFileUpload: Bool {
        if #available(iOS 18.4, *) { return uploadAccess != nil }
        return false
    }
    var supportsPageController: Bool { Self.pageControllerSource != nil }

    var loadedDocument: NativeBrowserDocument? {
        guard let url = webView.url, isApproved(url), !webView.isLoading else { return nil }
        return NativeBrowserDocument(url: url, generation: navigationGeneration)
    }

    /// The host supplies origins as root URLs. Approving an origin includes its paths and subresources.
    public static func open(allowedOrigins: [URL], uploadAccess: UploadAccess? = nil,
                            approveForm: ApproveForm? = nil) async throws -> NativeBrowser {
        let origins = Set(try allowedOrigins.map { url in
            guard let origin = BrowserOrigin(url: url, originOnly: true) else { throw NativeBrowserError.invalidOrigins }
            return origin
        })
        guard (1...16).contains(origins.count) else { throw NativeBrowserError.invalidOrigins }
        guard uploadAccess == nil || origins.count == 1 else { throw NativeBrowserError.invalidOrigins }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DSHBrowser-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            let filter = try await makeFilter(for: origins, at: directory)
            try Task.checkCancellation()
            configuration.userContentController.add(filter)
            if let source = Self.pageControllerSource {
                configuration.userContentController.addUserScript(WKUserScript(
                    source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Self.inspectionWorld
                ))
            }
            configuration.userContentController.addUserScript(WKUserScript(
                source: """
                for (const name of ["RTCPeerConnection", "webkitRTCPeerConnection", "WebTransport"]) {
                    Object.defineProperty(globalThis, name, { value: undefined, writable: false, configurable: false });
                }
                for (const name of ["geolocation", "credentials", "clipboard", "mediaDevices"]) {
                    for (const owner of [Object.getPrototypeOf(navigator), navigator]) {
                        try { Object.defineProperty(owner, name, { value: undefined, writable: false, configurable: false }); }
                        catch { }
                    }
                }
                """,
                injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page
            ))
            return NativeBrowser(configuration: configuration, origins: origins, ruleDirectory: directory,
                                 uploadAccess: uploadAccess, approveForm: approveForm)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private init(configuration: WKWebViewConfiguration, origins: Set<BrowserOrigin>, ruleDirectory: URL,
                 uploadAccess: UploadAccess?, approveForm: ApproveForm?) {
        self.origins = origins
        self.ruleDirectory = ruleDirectory
        self.uploadAccess = uploadAccess
        self.approveForm = approveForm
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsLinkPreview = false
        for view in [webView, feedback] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                view.topAnchor.constraint(equalTo: container.topAnchor),
                view.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
        }
        viewportObservations = [
            webView.scrollView.observe(\.contentOffset, options: [.old, .new]) { [weak self] _, change in
                guard change.oldValue != change.newValue else { return }
                Task { @MainActor [weak self] in self?.feedback.clearTarget() }
            },
            webView.scrollView.observe(\.zoomScale, options: [.old, .new]) { [weak self] _, change in
                guard change.oldValue != change.newValue else { return }
                Task { @MainActor [weak self] in self?.feedback.clearTarget() }
            }
        ]
    }

    deinit { try? FileManager.default.removeItem(at: ruleDirectory) }

    public func navigate(to url: URL) throws {
        guard isApproved(url) else { throw NativeBrowserError.originNotAllowed }
        navigationGeneration &+= 1
        feedback.clear()
        container.layoutIfNeeded()
        webView.load(URLRequest(url: url, timeoutInterval: 30))
    }

    @discardableResult
    public func goBack() -> Bool {
        guard isApproved(webView.backForwardList.backItem?.url) else { return false }
        navigationGeneration &+= 1
        feedback.clear()
        return webView.goBack() != nil
    }

    @discardableResult
    public func goForward() -> Bool {
        guard isApproved(webView.backForwardList.forwardItem?.url) else { return false }
        navigationGeneration &+= 1
        feedback.clear()
        return webView.goForward() != nil
    }

    public func stopLoading() {
        webView.stopLoading()
    }

    /// Extracts bounded visible text and link metadata in an isolated JavaScript world.
    public func readPage(maxCharacters: Int = 8_000, maxLinks: Int = 20) async throws -> NativeBrowserPage {
        guard (1...20_000).contains(maxCharacters), (0...50).contains(maxLinks) else {
            throw NativeBrowserError.invalidSnapshotLimits
        }
        guard let url = webView.url, isApproved(url), !webView.isLoading else { throw NativeBrowserError.pageNotReady }
        let generation = navigationGeneration
        let result = try await webView.callAsyncJavaScript("""
            const bodyText = document.body?.innerText ?? '';
            const links = [];
            for (const link of document.links) {
                if (links.length >= maxLinks) break;
                if (link.href.length <= 4096) {
                    links.push({ url: link.href, title: link.innerText.trim().slice(0, 200) });
                }
            }
            return { url: document.URL, title: document.title.slice(0, 512),
                     text: bodyText.slice(0, maxCharacters), truncated: bodyText.length > maxCharacters, links };
            """, arguments: ["maxCharacters": maxCharacters, "maxLinks": maxLinks], in: nil, contentWorld: inspector)
        try Task.checkCancellation()
        guard generation == navigationGeneration, webView.url == url, !webView.isLoading else { throw NativeBrowserError.pageChanged }
        guard let response = result as? [String: Any], let address = response["url"] as? String,
              URL(string: address) == url, let title = response["title"] as? String,
              let text = response["text"] as? String, let truncated = response["truncated"] as? Bool,
              let links = response["links"] as? [[String: String]] else { throw NativeBrowserError.invalidSnapshot }
        let metadata = links.compactMap { link -> NativeBrowserLink? in
            guard let address = link["url"], let target = URL(string: address),
                  let scheme = target.scheme?.lowercased(), ["http", "https"].contains(scheme),
                  target.user == nil, target.password == nil else { return nil }
            return NativeBrowserLink(title: link["title"] ?? "", url: target, isApproved: isApproved(target))
        }
        return NativeBrowserPage(url: url, title: title, text: text, textTruncated: truncated, links: metadata)
    }

    /// Lists visible same-origin links that the page marked for download.
    public func readDownloadLinks() async throws -> [NativeBrowserDownloadLink] {
        guard let document = loadedDocument else { throw NativeBrowserError.pageNotReady }
        let response = try await webView.callAsyncJavaScript("""
            if (document.URL !== address) return null;
            const selected = [];
            const anchors = document.querySelectorAll('a[download][href]');
            for (let index = 0; index < Math.min(anchors.length, 256) && selected.length < 12; index++) {
                const link = anchors[index];
                if (link.closest('[hidden], [inert], [aria-hidden="true"]') || link.href.length > 4096) continue;
                const rect = link.getBoundingClientRect();
                const style = getComputedStyle(link);
                if (rect.width <= 0 || rect.height <= 0 || style.visibility !== 'visible' || style.opacity === '0' ||
                    (link.checkVisibility && !link.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true }))) continue;
                selected.push({ id: index, address: link.href,
                    title: (link.getAttribute('aria-label') || link.innerText).trim().slice(0, 160),
                    name: link.getAttribute('download').slice(0, 128) });
            }
            return selected;
            """, arguments: ["address": document.url.absoluteString], in: nil, contentWorld: inspector)
        try Task.checkCancellation()
        guard loadedDocument == document else { throw NativeBrowserError.pageChanged }
        guard let links = response as? [[String: Any]] else { throw NativeBrowserError.invalidSnapshot }
        return links.compactMap { link in
            guard let index = link["id"] as? Int, let rawAddress = link["address"] as? String,
                  var parts = URLComponents(string: rawAddress), let address = parts.url,
                  let origin = BrowserOrigin(url: address), origin == BrowserOrigin(url: document.url),
                  let title = link["title"] as? String, let name = link["name"] as? String else { return nil }
            parts.percentEncodedFragment = nil
            guard let resource = parts.url else { return nil }
            let fallback = NativeBrowserFileTransfer.filename(resource.lastPathComponent, fallback: "download")
            let filename = NativeBrowserFileTransfer.filename(name, fallback: fallback)
            return NativeBrowserDownloadLink(id: index, title: title, filename: filename, address: resource)
        }
    }

    /// Saves one confirmed link, with a fresh check of the page, and without overwriting workspace files.
    public func download(
        _ link: NativeBrowserDownloadLink, to workspace: DSHWorkspace,
        authentication: NativeBrowserDownloadAuthentication = .independent,
        approve: @MainActor (NativeBrowserDownloadPreview) async throws -> Bool
    ) async throws -> NativeBrowserDownloadedFile {
        guard !interactionPending else { throw NativeBrowserError.interactionInProgress }
        guard let document = loadedDocument else { throw NativeBrowserError.pageNotReady }
        interactionPending = true
        defer { interactionPending = false }
        guard try await readDownloadLinks().contains(link) else { throw NativeBrowserError.interactionTargetUnavailable }
        return try await withActivity(.download, label: link.title) { token in
            let preview = NativeBrowserDownloadPreview(pageURL: document.url, resourceURL: link.address,
                                                       title: link.title, filename: link.filename, authentication: authentication)
            guard try await approve(preview) else { throw NativeBrowserError.interactionDenied }
            try Task.checkCancellation()
            guard loadedDocument == document, try await readDownloadLinks().contains(link) else {
                throw NativeBrowserError.pageChanged
            }
            startActivity(token)
            let data: Data
            do {
                switch authentication {
                case .independent: data = try await NativeBrowserFileTransfer.download(link.address)
                case .browserSession: data = try await downloadWithBrowserSession(link.address, pageURL: document.url)
                }
            }
            catch let error as NativeBrowserError { throw error }
            catch {
                try Task.checkCancellation()
                throw NativeBrowserError.fileTransferFailed
            }
            try Task.checkCancellation()
            guard loadedDocument == document else { throw NativeBrowserError.pageChanged }
            try await workspace.createDirectory("browser-downloads")
            let path = "browser-downloads/\(UUID().uuidString.lowercased())-\(link.filename)"
            try await workspace.write(data, to: path)
            return (.init(path: path, byteCount: data.count), nil)
        }
    }

    private func downloadWithBrowserSession(_ address: URL, pageURL: URL) async throws -> Data {
        let id = UUID().uuidString
        let limit = NativeBrowserFileTransfer.byteLimit
        let response = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await webView.callAsyncJavaScript(Self.sessionDownloadScript, arguments: [
                "id": id, "page": pageURL.absoluteString, "address": address.absoluteString, "limit": limit,
            ], in: nil, contentWorld: inspector)
        } onCancel: { [weak self] in
            Task { @MainActor in await self?.cancelBrowserSessionDownload(id) }
        }
        try Task.checkCancellation()
        guard let result = response as? [String: String] else { throw NativeBrowserError.fileTransferFailed }
        if result["status"] == "tooLarge" { throw NativeBrowserError.fileTransferTooLarge }
        guard result["status"] == "complete", let base64 = result["body"],
              base64.utf8.count <= ((limit + 2) / 3) * 4, let data = Data(base64Encoded: base64),
              data.count <= limit else { throw NativeBrowserError.fileTransferFailed }
        return data
    }

    private func cancelBrowserSessionDownload(_ id: String) async {
        _ = try? await webView.callAsyncJavaScript("""
            const active = globalThis.dshSessionDownload;
            if (active?.id === id) active.abort.abort();
            """, arguments: ["id": id], in: nil, contentWorld: inspector)
    }

    // Fetch runs in the approved document context so WebKit handles its own Cookie policy.
    private static let sessionDownloadScript = """
        if (document.URL !== page || new URL(address).origin !== location.origin) return { status: 'failed' };
        const abort = new AbortController();
        const active = { id, abort };
        globalThis.dshSessionDownload = active;
        const timer = setTimeout(() => abort.abort(), 30_000);
        try {
            const response = await fetch(address, { credentials: 'same-origin', redirect: 'error', cache: 'no-store', signal: abort.signal });
            if (response.status !== 200 || response.url !== address || !response.body) return { status: 'failed' };
            if (Number(response.headers.get('Content-Length')) > limit) return { status: 'tooLarge' };
            const reader = response.body.getReader();
            const parts = [];
            let total = 0;
            for (;;) {
                const { done, value } = await reader.read();
                if (done) break;
                total += value.length;
                if (total > limit) return { status: 'tooLarge' };
                for (let index = 0; index < value.length; index += 8192) {
                    parts.push(String.fromCharCode(...value.subarray(index, index + 8192)));
                }
            }
            return { status: 'complete', body: btoa(parts.join('')) };
        } catch (_) {
            return { status: 'failed' };
        } finally {
            abort.abort();
            clearTimeout(timer);
            if (globalThis.dshSessionDownload === active) delete globalThis.dshSessionDownload;
        }
        """

    /// Lists visible, supported controls from the main document without reading their values.
    public func readControls() async throws -> [NativeBrowserControl] {
        guard let document = loadedDocument else { throw NativeBrowserError.pageNotReady }
        let result = try await webView.callAsyncJavaScript(Self.controlInspector + """
            const controls = [];
            let inspected = 0;
            let remainingOptions = 48;
            for (const element of document.querySelectorAll('button[id], input[id], textarea[id], select[id]')) {
                if (controls.length === 24 || ++inspected > 512) break;
                if (!element.id || element.id.length > 128 || document.getElementById(element.id) !== element) continue;
                const control = inspectControl(element);
                if (!control) continue;
                const entry = { elementID: element.id, label: control.label, kind: control.kind };
                if (control.kind === 'select') {
                    const options = [];
                    for (let id = 0; id < Math.min(element.options.length, 64) && options.length < Math.min(12, remainingOptions); id++) {
                        const optionLabel = inspectOption(element.options[id]);
                        if (optionLabel !== null) options.push({ id, label: optionLabel });
                    }
                    if (!options.length) continue;
                    remainingOptions -= options.length;
                    entry.options = options;
                }
                controls.push(entry);
            }
            return controls;
            """, arguments: [:], in: nil, contentWorld: inspector)
        try Task.checkCancellation()
        guard loadedDocument == document else { throw NativeBrowserError.pageChanged }
        guard let values = result as? [[String: Any]] else { throw NativeBrowserError.invalidSnapshot }
        return values.compactMap { value in
            guard let id = value["elementID"] as? String, (1...128).contains(id.utf8.count), let label = value["label"] as? String,
                  let kind = (value["kind"] as? String).flatMap(NativeBrowserControl.Kind.init(rawValue:)) else { return nil }
            let options = (value["options"] as? [[String: Any]])?.compactMap { row -> NativeBrowserOption? in
                guard let id = row["id"] as? Int, (0..<64).contains(id), let label = row["label"] as? String else { return nil }
                return .init(id: id, label: label)
            }
            if kind == .select && options?.isEmpty != false { return nil }
            return NativeBrowserControl(elementID: id, label: label, kind: kind, options: options)
        }
    }

    func readOutline(for controls: [NativeBrowserControl], snapshotID: UUID, includeRegions: Bool) async throws -> NativeBrowserOutline? {
        guard supportsPageController else { return nil }
        guard let document = loadedDocument else { throw NativeBrowserError.pageNotReady }
        let result = try await webView.callAsyncJavaScript("""
            if (document.URL !== address) return null;
            return await globalThis.dshPageController.inspect(ids, snapshot, includeRegions);
            """, arguments: ["address": document.url.absoluteString, "ids": controls.map(\.elementID),
                             "snapshot": snapshotID.uuidString, "includeRegions": includeRegions],
            in: nil, contentWorld: inspector)
        try Task.checkCancellation()
        guard loadedDocument == document else { throw NativeBrowserError.pageChanged }
        guard let fields = result as? [String: Any], let outline = fields["outline"] as? String,
              outline.utf8.count <= 16_800, let pageTop = fields["pageTop"] as? Double,
              let pageBelow = fields["pageBelow"] as? Double, let height = fields["viewportHeight"] as? Double,
              let left = fields["pageLeft"] as? Double, let right = fields["pageRight"] as? Double,
              let width = fields["viewportWidth"] as? Double, let items = fields["regions"] as? [[String: Any]], items.count <= 12,
              [pageTop, pageBelow, height, left, right, width].allSatisfy({ $0.isFinite && $0 >= 0 }) else {
            throw NativeBrowserError.invalidSnapshot
        }
        let regions = items.compactMap { item -> NativeBrowserScrollRegion? in
            guard let id = item["id"] as? String, (1...128).contains(id.utf8.count),
                  let label = item["label"] as? String, (1...640).contains(label.utf8.count),
                  let raw = item["directions"] as? [String], (1...4).contains(raw.count) else { return nil }
            let directions = raw.compactMap(NativeBrowserScrollDirection.init(rawValue:))
            guard directions.count == raw.count, Set(directions).count == directions.count else { return nil }
            return .init(id: id, label: label, directions: directions)
        }
        return .init(outline: outline, pageTop: pageTop, pageBelow: pageBelow, viewportHeight: height,
                     pageLeft: left, pageRight: right, viewportWidth: width, regions: includeRegions ? regions : nil)
    }

    func scrollPage(
        _ direction: NativeBrowserScrollDirection,
        approve: @MainActor (URL, NativeBrowserScrollDirection) async throws -> Bool
    ) async throws -> Double {
        guard supportsPageController else { throw NativeBrowserError.invalidInteraction }
        guard !interactionPending else { throw NativeBrowserError.interactionInProgress }
        guard let document = loadedDocument else { throw NativeBrowserError.pageNotReady }
        interactionPending = true
        defer { interactionPending = false }
        return try await withActivity(.scroll) { token in
            guard try await approve(document.url, direction) else { throw NativeBrowserError.interactionDenied }
            try Task.checkCancellation()
            guard loadedDocument == document else { throw NativeBrowserError.pageChanged }
            startActivity(token)
            let value = try await webView.callAsyncJavaScript("""
                if (document.URL !== address) return null;
                return await globalThis.dshPageController.scrollPage(direction);
                """, arguments: ["address": document.url.absoluteString, "direction": direction.rawValue],
                in: nil, contentWorld: inspector)
            try Task.checkCancellation()
            guard loadedDocument == document else { throw NativeBrowserError.pageChanged }
            guard let offset = value as? Double, offset.isFinite, abs(offset) < 1_000_000_000 else {
                throw NativeBrowserError.invalidInteraction
            }
            return (offset, nil)
        }
    }

    func scrollRegion(_ region: NativeBrowserScrollRegion, direction: NativeBrowserScrollDirection, snapshotID: UUID,
                      approve: @MainActor (NativeBrowserRegionScrollPreview) async throws -> Bool) async throws -> Double {
        guard supportsPageController else { throw NativeBrowserError.invalidInteraction }
        guard !interactionPending else { throw NativeBrowserError.interactionInProgress }
        guard let document = loadedDocument else { throw NativeBrowserError.pageNotReady }
        interactionPending = true
        defer { interactionPending = false }
        let arguments = ["address": document.url.absoluteString, "snapshot": snapshotID.uuidString,
                         "id": region.id, "direction": direction.rawValue]
        let result = try await webView.callAsyncJavaScript("""
            if (document.URL !== address) return null;
            return globalThis.dshPageController.previewRegion(snapshot, id, direction);
            """, arguments: arguments, in: nil, contentWorld: inspector)
        try Task.checkCancellation()
        guard loadedDocument == document else { throw NativeBrowserError.pageChanged }
        guard result as? String == region.label else { throw NativeBrowserError.interactionTargetUnavailable }
        return try await withActivity(.scroll, label: region.label) { token in
            guard try await approve(.init(pageURL: document.url, regionID: region.id, label: region.label, direction: direction)) else {
                throw NativeBrowserError.interactionDenied
            }
            try Task.checkCancellation()
            guard loadedDocument == document else { throw NativeBrowserError.pageChanged }
            startActivity(token)
            let value = try await webView.callAsyncJavaScript("""
                if (document.URL !== address) return null;
                return globalThis.dshPageController.scrollRegion(snapshot, id, direction);
                """, arguments: arguments, in: nil, contentWorld: inspector)
            try Task.checkCancellation()
            guard loadedDocument == document else { throw NativeBrowserError.pageChanged }
            guard let fields = value as? [String: Any], let offset = fields["offset"] as? Double,
                  offset.isFinite, abs(offset) < 1_000_000_000 else { throw NativeBrowserError.interactionTargetUnavailable }
            return (offset, offset == 0 ? nil : Self.activityTarget(fields["target"]))
        }
    }

    /// Previews a rendered control on the current page and asks the host for one action-specific decision.
    public func interact(
        _ interaction: NativeBrowserInteraction, elementID: String,
        approve: @MainActor (NativeBrowserInteractionPreview) async throws -> Bool
    ) async throws {
        guard !interactionPending else { throw NativeBrowserError.interactionInProgress }
        guard (1...128).contains(elementID.utf8.count) else { throw NativeBrowserError.invalidInteraction }
        let operation: NativeBrowserActivity.Operation
        var text = ""
        var optionIndex = -1
        var optionLabel = ""
        switch interaction {
        case .pressButton:
            operation = .press
        case .fillText(let value):
            guard value.utf8.count <= 4096 else { throw NativeBrowserError.invalidInteraction }
            operation = .fill
            text = value
        case .selectOption(let option):
            guard (0..<64).contains(option.id), (1...384).contains(option.label.utf8.count) else { throw NativeBrowserError.invalidInteraction }
            operation = .select
            optionIndex = option.id
            optionLabel = option.label
        }
        guard let url = webView.url, isApproved(url), !webView.isLoading else { throw NativeBrowserError.pageNotReady }
        interactionPending = true
        defer { interactionPending = false }
        let generation = navigationGeneration
        var arguments: [String: Any] = [
            "elementID": elementID, "pageURL": url.absoluteString, "kind": interaction.controlKind.rawValue,
            "previewToken": UUID().uuidString, "perform": false, "text": "",
            "optionIndex": optionIndex, "optionLabel": optionLabel,
        ]
        let preview = try await webView.callAsyncJavaScript(
            Self.interactionScript, arguments: arguments, in: nil, contentWorld: inspector
        )
        guard generation == navigationGeneration, webView.url == url, !webView.isLoading else { throw NativeBrowserError.pageChanged }
        guard let label = preview as? String else { throw NativeBrowserError.interactionTargetUnavailable }
        try Task.checkCancellation()
        try await withActivity(operation, label: label) { token in
            let allowed = try await approve(.init(pageURL: url, elementID: elementID, label: label, interaction: interaction))
            guard allowed else { throw NativeBrowserError.interactionDenied }
            try Task.checkCancellation()
            guard generation == navigationGeneration, webView.url == url, !webView.isLoading else { throw NativeBrowserError.pageChanged }
            startActivity(token)
            arguments["perform"] = true
            arguments["text"] = text
            let completed = try await webView.callAsyncJavaScript(
                Self.interactionScript, arguments: arguments, in: nil, contentWorld: inspector
            )
            guard let response = completed as? [String: Any] else { throw NativeBrowserError.interactionTargetUnavailable }
            return ((), Self.activityTarget(response["target"]))
        }
    }

    func withActivity<Value>(
        _ operation: NativeBrowserActivity.Operation, label: String? = nil,
        _ work: (UUID) async throws -> (Value, CGRect?)
    ) async throws -> Value {
        let token = feedback.begin(operation, label: label)
        do {
            let (value, target) = try await work(token)
            feedback.advance(token, to: .completed, target: target)
            return value
        } catch {
            let phase: NativeBrowserActivity.Phase
            if Task.isCancelled || error is CancellationError { phase = .cancelled }
            else if (error as? NativeBrowserError) == .interactionDenied { phase = .declined }
            else { phase = .failed }
            feedback.advance(token, to: phase)
            throw error
        }
    }

    func startActivity(_ token: UUID) { feedback.advance(token, to: .performing) }

    private static func activityTarget(_ input: Any?) -> CGRect? {
        guard let values = input as? [Double], values.count == 4,
              values.allSatisfy({ $0.isFinite && (0...1).contains($0) }),
              values[2] > values[0], values[3] > values[1] else { return nil }
        return CGRect(x: values[0], y: values[1], width: values[2] - values[0], height: values[3] - values[1])
    }

    private static let controlInspector = """
        function inspectControl(element) {
            if (!element || element.closest('[hidden], [inert], [aria-hidden="true"]') || element.matches(':disabled')) return null;
            const bounds = element.getBoundingClientRect();
            if (bounds.width <= 0 || bounds.height <= 0) return null;
            const style = getComputedStyle(element);
            if (style.visibility !== 'visible' || style.opacity === '0') return null;
            if (element.checkVisibility && !element.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true })) return null;
            const isButton = element instanceof HTMLButtonElement && element.type === 'button';
            const isInput = element instanceof HTMLInputElement && ['text', 'search', 'email', 'url', 'tel'].includes(element.type);
            const isTextarea = element instanceof HTMLTextAreaElement;
            const isSelect = element instanceof HTMLSelectElement && !element.multiple && element.size <= 1;
            if (!isButton && !isSelect && (!(isInput || isTextarea) || element.readOnly)) return null;
            const label = (element.getAttribute('aria-label') || element.labels?.[0]?.innerText ||
                           (isButton ? element.innerText : '') || element.id).trim().slice(0, 160);
            return { kind: isButton ? 'button' : isSelect ? 'select' : 'textEntry', label,
                     subtype: isTextarea ? 'textarea' : element.type };
        }

        function inspectOption(option) {
            if (!option || option.matches(':disabled') || option.closest('[hidden], [inert], [aria-hidden="true"]')) return null;
            const group = option.parentElement;
            for (const item of group instanceof HTMLOptGroupElement ? [option, group] : [option]) {
                const style = getComputedStyle(item);
                if (style.display === 'none' || style.visibility !== 'visible' || style.opacity === '0') return null;
            }
            return option.label.trim().slice(0, 96) || null;
        }

        """

    private static let interactionScript = controlInspector + """
        const element = document.getElementById(elementID);
        const pending = globalThis.dshPendingControl;
        globalThis.dshPendingControl = null;
        if (document.URL !== pageURL) return null;
        const control = inspectControl(element);
        if (!control || control.kind !== kind) return null;
        const option = kind === 'select' ? element.options[optionIndex] : null;
        if (kind === 'select' && inspectOption(option) !== optionLabel) return null;
        if (!perform) {
            globalThis.dshPendingControl = { element, control, previewToken, option, optionValue: option?.value };
            return control.label;
        }
        if (pending?.previewToken !== previewToken || pending.element !== element ||
            pending.control.label !== control.label || pending.control.subtype !== control.subtype ||
            pending.option !== option || pending.optionValue !== option?.value) return null;
        const bounds = element.getBoundingClientRect();
        const viewport = window.visualViewport;
        const width = viewport?.width ?? window.innerWidth;
        const height = viewport?.height ?? window.innerHeight;
        const x = viewport?.offsetLeft ?? 0;
        const y = viewport?.offsetTop ?? 0;
        const unit = value => Math.min(1, Math.max(0, value));
        const target = width > 0 && height > 0 ? [unit((bounds.left - x) / width), unit((bounds.top - y) / height),
            unit((bounds.right - x) / width), unit((bounds.bottom - y) / height)] : [];
        if (kind === 'button') {
            element.click();
        } else if (kind === 'select') {
            if (element.selectedIndex !== optionIndex) {
                element.selectedIndex = optionIndex;
                if (element.selectedIndex !== optionIndex) return null;
                element.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
                element.dispatchEvent(new Event('change', { bubbles: true }));
            }
        } else {
            if (element.maxLength >= 0 && text.length > element.maxLength) return null;
            const previous = element.value;
            element.value = text;
            if (element.value !== text) {
                element.value = previous;
                return null;
            }
            element.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
        }
        return { target };
        """

    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard navigationAction.targetFrame != nil, !navigationAction.shouldPerformDownload,
              let address = navigationAction.request.url, isApproved(address) else { return .cancel }
        if navigationAction.request.httpMethod != "GET" {
            guard navigationAction.request.httpMethod == "POST", navigationAction.navigationType == .formSubmitted,
                  navigationAction.sourceFrame.isMainFrame, navigationAction.targetFrame?.isMainFrame == true,
                  let page = webView.url, let origin = BrowserOrigin(url: address), origin == BrowserOrigin(url: page) else {
                return .cancel
            }
            if approvedFormUpload != NativeBrowserDocument(url: page, generation: navigationGeneration) {
                guard await confirmForm(page: page, action: address) else { return .cancel }
            }
        }
        if navigationAction.targetFrame?.isMainFrame == true {
            approvedFormUpload = nil
            navigationGeneration &+= 1
            feedback.clear()
        }
        return .allow
    }


    private func confirmForm(page: URL, action: URL) async -> Bool {
        guard let approveForm, !interactionPending else { return false }
        let generation = navigationGeneration
        interactionPending = true
        defer { interactionPending = false }
        do {
            guard !Task.isCancelled,
                  try await approveForm(.init(pageURL: page, actionURL: action)), !Task.isCancelled else { return false }
            return navigationGeneration == generation && webView.url == page
        } catch { return false }
    }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        navigationResponse.canShowMIMEType && isApproved(navigationResponse.response.url) ? .allow : .cancel
    }

    public func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let disposition: URLSession.AuthChallengeDisposition = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            ? .performDefaultHandling : .cancelAuthenticationChallenge
        return (disposition, nil)
    }

    @available(iOS 18.4, *)
    public func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                        initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        guard let uploadAccess, frame.isMainFrame, !parameters.allowsDirectories, !interactionPending,
              let document = loadedDocument, let address = frame.request.url,
              isApproved(address), stagedUploads < 8 else { return nil }
        interactionPending = true
        defer { interactionPending = false }
        do {
            return try await withActivity(.upload) { token in
                guard let chosen = try await uploadAccess.selectFile(document.url) else { throw NativeBrowserError.interactionDenied }
                try Task.checkCancellation()
                guard loadedDocument == document else { throw NativeBrowserError.pageChanged }
                startActivity(token)
                let byteLimit = min(NativeBrowserFileTransfer.byteLimit, 2 * NativeBrowserFileTransfer.byteLimit - stagedUploadBytes)
                let bytes = try await uploadAccess.workspace.readSelectedFile(chosen, maxBytes: byteLimit)
                try Task.checkCancellation()
                guard loadedDocument == document else { throw NativeBrowserError.pageChanged }
                let directory = ruleDirectory.appendingPathComponent("upload-\(UUID().uuidString)", isDirectory: true)
                let filename = NativeBrowserFileTransfer.filename(chosen.lastPathComponent, fallback: "upload")
                let stagedFile = directory.appendingPathComponent(filename)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                do {
                    try bytes.write(to: stagedFile, options: [.atomic, .completeFileProtection])
                } catch {
                    try? FileManager.default.removeItem(at: directory)
                    throw error
                }
                stagedUploads += 1
                stagedUploadBytes += bytes.count
                approvedFormUpload = document
                return ([stagedFile], nil)
            }
        } catch { return nil }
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

    private func isApproved(_ url: URL?) -> Bool {
        guard let url, let origin = BrowserOrigin(url: url) else { return false }
        return origins.contains(origin)
    }

    private static func makeFilter(for origins: Set<BrowserOrigin>, at directory: URL) async throws -> WKContentRuleList {
        var rules = [["trigger": ["url-filter": ".*"], "action": ["type": "block"]]]
        for prefix in origins.flatMap(\.prefixes).sorted() {
            for suffix in ["/", "$"] {
                let pattern = "^" + NSRegularExpression.escapedPattern(for: prefix) + suffix
                rules.append(["trigger": ["url-filter": pattern], "action": ["type": "ignore-previous-rules"]])
            }
        }
        let data = try JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys])
        guard let store = WKContentRuleListStore(url: directory), let rules = try await store.compileContentRuleList(
            forIdentifier: "dsh-authorized-browser",
            encodedContentRuleList: String(decoding: data, as: UTF8.self)
        ) else { throw NativeBrowserError.filterUnavailable }
        return rules
    }
}

private struct BrowserOrigin: Hashable {
    let scheme: String
    let host: String
    let port: Int

    init?(url: URL, originOnly: Bool = false) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased(), !host.isEmpty,
              host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || [45, 46, 58, 91, 93].contains($0) }),
              parts.user == nil, parts.password == nil,
              scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)) else { return nil }
        if originOnly && ((!parts.path.isEmpty && parts.path != "/") || parts.query != nil || parts.fragment != nil) { return nil }
        let port = parts.port ?? (scheme == "https" ? 443 : 80)
        guard (1...65_535).contains(port) else { return nil }
        self.scheme = scheme
        self.host = host.hasPrefix("[") ? String(host.dropFirst().dropLast()) : host
        self.port = port
    }

    var prefixes: [String] {
        let address = host.contains(":") ? "[\(host)]" : host
        let origin = "\(scheme)://\(address)"
        let portPrefix = "\(origin):\(port)"
        return port == (scheme == "https" ? 443 : 80) ? [origin, portPrefix] : [portPrefix]
    }
}
#endif
