#if DEBUG && targetEnvironment(simulator)
import DSHRuntime
import Foundation
import UIKit
import WebKit

@MainActor
final class BrowserToolsSmoke {
    private struct Failure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    @MainActor
    private final class Consent {
        var allow = false
        var requests: [DSHBrowserApproval] = []
        var phases: [NativeBrowserActivity.Phase?] = []
        var scrolls: [NativeBrowserScrollDirection] = []
        var regionScrolls: [NativeBrowserRegionScrollPreview] = []
        var beforeRegionDecision: (@MainActor (NativeBrowserRegionScrollPreview) async throws -> Void)?
        var downloads: [NativeBrowserDownloadPreview] = []
        var beforeDecision: (@MainActor (DSHBrowserApproval) async throws -> Void)?
    }

    private let browser: NativeBrowser
    private let consent: Consent
    private let dispatcher: DSHHostToolDispatcher
    private let workspace: DSHWorkspace
    private let fixtureOrigin: URL
    var tools: [DSHHostTool] { dispatcher.tools }

    private init(browser: NativeBrowser, workspace: DSHWorkspace, fixtureOrigin: URL) {
        self.browser = browser
        self.workspace = workspace
        self.fixtureOrigin = fixtureOrigin
        let consent = Consent()
        self.consent = consent
        let downloads = DSHBrowserTools.Downloads(workspace: workspace) { preview in
            consent.downloads.append(preview)
            return consent.allow
        }
        let browserTools = DSHBrowserTools(browser: browser, approveScroll: { _, direction in
            consent.scrolls.append(direction)
            return consent.allow
        }, approveRegionScroll: { preview in
            consent.regionScrolls.append(preview)
            try await consent.beforeRegionDecision?(preview)
            return consent.allow
        }, downloads: downloads) { [weak browser] approval in
            consent.requests.append(approval)
            consent.phases.append(browser?.activity?.phase)
            try await consent.beforeDecision?(approval)
            return consent.allow
        }
        dispatcher = DSHHostToolDispatcher(tools: browserTools.tools)
    }

    func verifyScopedScrolling(using client: DSHClient, reportDirectory: URL) async throws {
        guard let webView = browser.contentView.subviews.compactMap({ $0 as? WKWebView }).first else {
            throw Failure(reason: "Missing WebKit surface for scoped scrolling")
        }
        func read() async throws -> DSHValue {
            let text = try await run("Verify DSH browser read", using: client, decision: .allowOnce)
            return try parseSnapshot(text)
        }
        func offsets() async throws -> [Double] {
            let value = try await webView.callAsyncJavaScript("""
                const panel = document.getElementById('delivery-panel');
                return [window.scrollX, window.scrollY, panel.scrollLeft, panel.scrollTop];
                """, arguments: [:], in: nil, contentWorld: .page)
            guard let result = value as? [Double], result.count == 4 else { throw Failure(reason: "Invalid scroll offsets") }
            return result
        }

        consent.allow = true
        let initial = try await read()
        let viewport = initial["controller"]?["viewportWidth"]?.integer ?? 0
        try require(viewport > 0 && (initial["controller"]?["pageRight"]?.integer ?? 0) > 0, "Snapshot lost horizontal viewport metrics")
        let right = "Verify DSH browser scroll \(try snapshotID(initial)) right"
        _ = try await run(right, using: client, decision: .reject)
        try require(consent.scrolls.isEmpty, "DSH-denied scroll reached native confirmation")
        consent.allow = false
        let denied = try await run(right, using: client, decision: .allowOnce)
        let deniedOffsets = try await offsets()
        try require(denied.contains("declined") && deniedOffsets == [0, 0, 0, 0], "Native denial moved the page or a region")

        consent.allow = true
        let refreshed = try await read()
        let approvedRight = "Verify DSH browser scroll \(try snapshotID(refreshed)) right"
        let movedRight = try await run(approvedRight, using: client, decision: .allowOnce)
        let position = try await offsets()
        let stalePage = try await run(approvedRight, using: client, decision: .allowOnce)
        try require(movedRight.contains("Page scrolled") && position[0] > 0 && position[0] <= min(1000, Double(viewport) * 0.8) + 1 &&
                    position.dropFirst().allSatisfy { $0 == 0 } && stalePage.contains("page changed"), "Document scroll switched targets or reused its snapshot")
        let rightPage = try await read()
        try require((rightPage["controller"]?["pageLeft"]?.integer ?? 0) > 0, "Snapshot did not update the left scroll range")
        let movedLeft = try await run("Verify DSH browser scroll \(snapshotID(rightPage)) left", using: client, decision: .allowOnce)
        let leftOffsets = try await offsets()
        try require(movedLeft.contains("Page scrolled") && leftOffsets == [0, 0, 0, 0], "Document did not scroll back to its left edge")

        let pageWithRegions = try await read()
        let regions = pageWithRegions["controller"]?["regions"]?.array ?? []
        try require(regions.compactMap { $0["id"]?.string } == ["delivery-panel"] &&
                    regions.first?["label"]?.string == "Delivery history" &&
                    regions.first?["directions"]?.array?.compactMap(\.string) == ["up", "down", "left", "right"],
                    "Snapshot exposed hidden or clipped scrollers, or missed the visible region")
        let regionSnapshot = try snapshotID(pageWithRegions)
        let unlisted = try await run("Verify DSH browser region \(regionSnapshot) hidden-panel right", using: client, decision: .allowOnce)
        try require(unlisted.contains("unavailable") && consent.regionScrolls.isEmpty, "Unlisted region reached native confirmation")
        consent.allow = false
        let regionDenied = try await run("Verify DSH browser region \(regionSnapshot) delivery-panel right", using: client, decision: .allowOnce)
        let regionDeniedOffsets = try await offsets()
        try require(regionDenied.contains("declined") && regionDeniedOffsets == [0, 0, 0, 0], "Native denial moved the region")

        consent.allow = true
        let current = try await read()
        let innerRight = "Verify DSH browser region \(try snapshotID(current)) delivery-panel right"
        let regionMoved = try await run(innerRight, using: client, decision: .allowOnce)
        let regionPosition = try await offsets()
        try require(regionMoved.contains("Region scrolled"), "Scoped horizontal tool result: \(regionMoved)")
        try require(regionPosition[2] > 0 && regionPosition[2] <= 193 && regionPosition[0] == 0 && regionPosition[1] == 0 && regionPosition[3] == 0,
                    "Unexpected document and region offsets: \(regionPosition)")
        try require(consent.regionScrolls.last?.label == "Delivery history" && consent.regionScrolls.last?.direction == .right,
                    "Scoped horizontal scroll lost its confirmation label or direction")
        try require(browser.activity?.operation == .scroll && browser.activity?.phase == .completed,
                    "Scoped horizontal scroll lost completion activity: \(String(describing: browser.activity))")
        try await verifyAndCaptureOverlay(reportDirectory: reportDirectory, approvedLabel: "Delivery history", prefix: "browser-region-scroll")
        let staleRegion = try await run(innerRight, using: client, decision: .allowOnce)
        try require(staleRegion.contains("page changed"), "Region action did not invalidate the snapshot")

        let beforeReplacement = try await read()
        consent.beforeRegionDecision = { _ in
            _ = try await webView.callAsyncJavaScript("""
                const panel = document.getElementById('delivery-panel');
                panel.replaceWith(panel.cloneNode(true));
                """, arguments: [:], in: nil, contentWorld: .page)
        }
        defer { consent.beforeRegionDecision = nil }
        let replaced = try await run("Verify DSH browser region \(snapshotID(beforeReplacement)) delivery-panel down",
                                     using: client, decision: .allowOnce)
        consent.beforeRegionDecision = nil
        let replacedOffsets = try await offsets()
        try require(replaced.contains("has changed") && replacedOffsets == [0, 0, 0, 0], "A replacement element reused approval")
        let afterReplacement = try await read()
        let innerDown = try await run("Verify DSH browser region \(snapshotID(afterReplacement)) delivery-panel down",
                                      using: client, decision: .allowOnce)
        let vertical = try await offsets()
        try require(innerDown.contains("Region scrolled") && vertical[3] > 0 && vertical[3] <= 61 &&
                    vertical.prefix(3).allSatisfy { $0 == 0 }, "Scoped vertical scroll moved the wrong surface")

        try JSONEncoder().encode(["passed": true, "documentLeftRight": true, "nestedBothAxes": true,
                                  "dshAndNativeDenials": true, "replacementRejected": true, "hiddenAndClippedExcluded": true,
                                  "snapshotInvalidated": true, "nativeRegionMarker": true])
            .write(to: reportDirectory.appendingPathComponent("browser-scroll-regions.json"), options: .atomic)
    }

    static func open(port: Int, workspace: DSHWorkspace, mount: @MainActor (UIView) -> Void) async throws -> BrowserToolsSmoke {
        guard let url = URL(string: "http://127.0.0.1:\(port)"),
              let fixture = URL(string: "\(url.absoluteString)/browser-tool-fixture?fixture-page-token#fixture-page-fragment") else {
            throw Failure(reason: "Invalid browser fixture origin")
        }
        let browser = try await NativeBrowser.open(allowedOrigins: [url])
        mount(browser.contentView)
        try browser.navigate(to: fixture)
        for _ in 0..<240 {
            if let page = try? await browser.readPage(), page.text.contains("Fixture browser page"),
               browser.contentView.window != nil, browser.contentView.bounds.width > 0 {
                return BrowserToolsSmoke(browser: browser, workspace: workspace, fixtureOrigin: url)
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw Failure(reason: "WebKit did not load the local browser tool fixture")
    }

    func verify(using client: DSHClient, reportDirectory: URL) async throws {
        let read = "Verify DSH browser read"
        let denied = try await run(read, using: client, decision: .reject)
        try require(consent.requests.isEmpty && browser.activity == nil && !denied.contains("Fixture browser page"),
                    "DSH denial disclosed page data or produced an action indicator")
        let nativeDenial = try await run(read, using: client, decision: .allowOnce)
        try require(consent.requests.count == 1 && browser.activity?.phase == .declined
                    && nativeDenial.contains("declined") && !nativeDenial.contains("Fixture browser page"),
                    "Native denial disclosed page data")

        consent.allow = true
        let first = try parseSnapshot(try await run(read, using: client, decision: .allowOnce))
        let ids = first["controls"]?.array?.compactMap { $0["elementID"]?.string }.sorted()
        try require(ids == ["delivery", "entry", "reveal"] && first["page"]?["text"]?.string?.contains("Fixture browser page") == true,
                    "The snapshot exposed unsupported controls or lost the page text")
        guard let page = first["page"], let address = page["url"]?.string.flatMap({ URL(string: $0) }),
              let link = page["links"]?.array?.first?["url"]?.string.flatMap({ URL(string: $0) }) else {
            throw Failure(reason: "The snapshot lost its public page and link addresses")
        }
        try require(address.path == "/browser-tool-fixture" && address.query == nil && address.fragment == nil
                    && link.path == "/signed-resource" && link.query == nil && link.fragment == nil,
                    "The snapshot disclosed URL parameters or fragments to the model")
        guard let outline = first["controller"]?["outline"]?.string else {
            throw Failure(reason: "The app did not load the packaged PageController in WebKit")
        }
        try require(outline.contains("<h2>") && outline.contains("Fixture browser page") && outline.contains("entry"),
                    "PageController lost the visible fixture heading or control")
        try require(!outline.contains("entry-value-token") && !outline.contains("editor-value-token")
                    && !outline.contains("hidden-outline-token") && !outline.contains("fixture-page-token"),
                    "PageController disclosed a protected fixture value")
        let firstID = try snapshotID(first)
        let fill = try await run("Verify DSH browser fill \(firstID)", using: client, decision: .allowOnce)
        try require(fill.contains("Browser action applied") && browser.activity?.operation == .fill
                    && browser.activity?.phase == .completed, "Approved text input did not complete with feedback")
        let stale = try await run("Verify DSH browser press \(firstID)", using: client, decision: .allowOnce)
        try require(stale.contains("page changed"), "A previous snapshot was reused after a change")
        let second = try parseSnapshot(try await run(read, using: client, decision: .allowOnce))
        let press = try await run("Verify DSH browser press \(snapshotID(second))", using: client, decision: .allowOnce)
        let actual = try await browser.readPage()
        let interactions = consent.requests.compactMap { item -> NativeBrowserInteractionPreview? in
            if case .interaction(let preview) = item { return preview }
            return nil
        }
        try require(press.contains("Browser action applied") && actual.text.contains("已确认 👋")
                    && interactions.map(\.interaction) == [.fillText("已确认 👋"), .pressButton]
                    && interactions.map(\.label) == ["Approved text", "Reveal entered text"],
                    "Browser actions did not apply exactly the approved changes")
        try require(consent.phases.allSatisfy { $0 == .awaitingApproval } && browser.activity?.operation == .press
                    && browser.activity?.phase == .completed, "Native activity did not track the approval and completion phases")
        try await verifyAndCaptureOverlay(reportDirectory: reportDirectory)
        try await Task.sleep(nanoseconds: 2_100_000_000)
        try require(browser.activity == nil, "Completed browser activity did not clear")
        browser.showsActivityFeedback = false
        let scrollSnapshot = try parseSnapshot(try await run(read, using: client, decision: .allowOnce))
        try require(browser.activity == nil && consent.phases.last == .some(nil),
                    "Disabling browser feedback changed approval or left an activity on screen")
        try await verifyScrolling(from: scrollSnapshot, using: client, reportDirectory: reportDirectory)
        try await verifyDownloads(using: client, reportDirectory: reportDirectory)
    }

    func verifySelection(using client: DSHClient, reportDirectory: URL) async throws {
        let read = "Verify DSH browser read"
        consent.allow = true
        let firstReply = try await run(read, using: client, decision: .allowOnce)
        let first = try parseSnapshot(firstReply)
        let controls = first["controls"]?.array ?? []
        let options = controls.first { $0["elementID"]?.string == "delivery" }?["options"]?.array ?? []
        try require(options.compactMap { $0["id"]?.integer } == [0, 3, 4] &&
                    options.compactMap { $0["label"]?.string } == ["Standard", "加急", "加急"] &&
                    !controls.contains { $0["elementID"]?.string == "multi-delivery" } && !firstReply.contains("option-private-token"),
                    "The snapshot exposed unavailable options or private values")
        let command = "Verify DSH browser select \(try snapshotID(first))"
        let reads = consent.requests.count
        _ = try await run("\(command) 3", using: client, decision: .reject)
        let hidden = try await run("\(command) 1", using: client, decision: .allowOnce)
        try require(hidden.contains("unavailable") && consent.requests.count == reads, "An unavailable option reached native approval")

        consent.allow = false
        let denied = try await run("\(command) 3", using: client, decision: .allowOnce)
        let deniedPage = try await browser.readPage()
        try require(denied.contains("declined") && browser.activity?.operation == .select &&
                    browser.activity?.phase == .declined && deniedPage.text.contains("Selection unchanged"),
                    "Native rejection selected an option")

        consent.allow = true
        let beforeMutation = try parseSnapshot(try await run(read, using: client, decision: .allowOnce))
        guard let webView = browser.contentView.subviews.compactMap({ $0 as? WKWebView }).first else {
            throw Failure(reason: "Missing WebKit page")
        }
        consent.beforeDecision = { approval in
            guard case .interaction = approval else { return }
            _ = try await webView.evaluateJavaScript("document.getElementById('delivery').options[3].value = 'changed-fixture-value';")
        }
        defer { consent.beforeDecision = nil }
        let changed = try await run("Verify DSH browser select \(snapshotID(beforeMutation)) 3", using: client, decision: .allowOnce)
        consent.beforeDecision = nil
        let changedPage = try await browser.readPage()
        try require(changed.contains("has changed") && browser.activity?.phase == .failed && changedPage.text.contains("Selection unchanged"),
                    "A changed option was selected after approval")

        let current = try parseSnapshot(try await run(read, using: client, decision: .allowOnce))
        let selected = "Verify DSH browser select \(try snapshotID(current)) 4"
        let applied = try await run(selected, using: client, decision: .allowOnce)
        let actual = try await browser.readPage()
        guard case .interaction(let approval)? = consent.requests.last,
              case .selectOption(let option) = approval.interaction else { throw Failure(reason: "Missing option preview") }
        try require(applied.contains("Browser action applied") && option.id == 4 && option.label == "加急" &&
                    approval.label == "Delivery speed" && browser.activity?.operation == .select && browser.activity?.phase == .completed &&
                    consent.phases.last == .some(.awaitingApproval) && actual.text.contains("Selected index 4, input 1, change 1"),
                    "WebKit did not select the reviewed option exactly once")
        try await verifyAndCaptureOverlay(reportDirectory: reportDirectory, approvedLabel: "Delivery speed", prefix: "browser-select")
        let stale = try await run(selected, using: client, decision: .allowOnce)
        try require(stale.contains("page changed"), "The selection snapshot remained usable after the action")
        try JSONEncoder().encode(["passed": true, "dshDenial": true, "nativeDenial": true, "filteredOptions": true,
                                  "privateValuesFiltered": true, "mutationRejected": true, "exactDuplicateLabelIndex": true,
                                  "inputAndChangeEvents": true, "snapshotInvalidated": true, "nativeMarker": true])
            .write(to: reportDirectory.appendingPathComponent("browser-select.json"), options: .atomic)
    }

    private func verifyScrolling(from initial: DSHValue, using client: DSHClient, reportDirectory: URL) async throws {
        let initialScroll = try snapshotID(initial)
        consent.allow = false
        let denied = try await run("Verify DSH browser scroll \(initialScroll)", using: client, decision: .allowOnce)
        try require(denied.contains("declined") && consent.scrolls == [.down], "Scrolling bypassed native approval")
        consent.allow = true
        let read = "Verify DSH browser read"
        let before = try parseSnapshot(try await run(read, using: client, decision: .allowOnce))
        guard case .integer(0)? = before["controller"]?["pageTop"] else {
            throw Failure(reason: "Declined scrolling changed the viewport")
        }
        let approvedScroll = try snapshotID(before)
        let scrolled = try await run("Verify DSH browser scroll \(approvedScroll)", using: client, decision: .allowOnce)
        let stale = try await run("Verify DSH browser scroll \(approvedScroll)", using: client, decision: .allowOnce)
        let after = try parseSnapshot(try await run(read, using: client, decision: .allowOnce))
        let position = after["controller"]?["pageTop"]?.integer ?? 0
        try require(scrolled.contains("Page scrolled") && stale.contains("page changed") && position > 0
                    && consent.scrolls == [.down, .down], "PageController did not perform one approved scroll")
        try JSONEncoder().encode(["approvedScroll": true, "semanticOutline": true, "redaction": true, "snapshotInvalidated": true])
            .write(to: reportDirectory.appendingPathComponent("page-controller.json"), options: .atomic)
    }

    private func verifyAndCaptureOverlay(reportDirectory: URL, approvedLabel: String = "Reveal entered text",
                                         prefix: String = "browser") async throws {
        let view = browser.contentView
        view.layoutIfNeeded()
        guard let overlay = view.subviews.first(where: { $0.accessibilityIdentifier == "dsh.browser.activity" }),
              let target = overlay.subviews.first(where: { $0.accessibilityIdentifier == "dsh.browser.target" }),
              let pointer = overlay.subviews.first(where: { $0.accessibilityIdentifier == "dsh.browser.pointer" }),
              let status = overlay.subviews.first(where: { $0.accessibilityIdentifier == "dsh.browser.status" }) else {
            throw Failure(reason: "Missing native activity visuals")
        }
        try require(!overlay.isUserInteractionEnabled && view.window != nil, "The native overlay intercepted input or lost its window")
        try require(!target.isHidden && !pointer.isHidden, "The native outline or pointer was hidden after an approved click")
        try require(status.accessibilityLabel?.contains(approvedLabel) == true, "The native feedback lost the approved control name")
        try require(overlay.bounds.contains(target.frame) && !status.frame.intersects(target.frame), "The native status obscured the control marker")
        if !UIAccessibility.isReduceMotionEnabled {
            guard let effects = overlay.subviews.first(where: { $0.accessibilityIdentifier == "dsh.browser.web-effects" }) as? WKWebView else {
                throw Failure(reason: "The packaged browser effects layer was not created")
            }
            var effectState: [String: Bool]?
            for _ in 0..<25 {
                if let state = try? await effects.callAsyncJavaScript("return window.dshBrowserEffectsState?.()",
                                                                      arguments: [:], in: nil, contentWorld: .page) as? [String: Bool],
                   state["active"] == true, state["panelVisible"] == true, state["motionLoaded"] == true {
                    effectState = state
                    break
                }
                try await Task.sleep(nanoseconds: 28_000_000)
            }
            guard let effectState else { throw Failure(reason: "Pinned browser panel or motion assets did not load") }
            try JSONEncoder().encode(effectState).write(to: reportDirectory.appendingPathComponent("\(prefix)-effects.json"),
                                                        options: .atomic)
        }
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        guard let png = image.pngData() else { throw Failure(reason: "Could not capture the browser activity frame") }
        try png.write(to: reportDirectory.appendingPathComponent("\(prefix)-activity.png"), options: .atomic)
    }

    private func verifyDownloads(using client: DSHClient, reportDirectory: URL) async throws {
        let read = "Verify DSH browser read"
        let initialReply = try await run(read, using: client, decision: .allowOnce)
        let initial = try parseSnapshot(initialReply)
        let listed = initial["downloadLinks"]?.array ?? []
        let names = listed.compactMap { $0["filename"]?.string }
        try require(names == ["fixture.txt", "redirect.txt", "oversized.dat"] &&
                    !initialReply.contains("download-private-token"), "Browser download links exposed a hidden or unapproved URL")
        let firstAction = try downloadPrompt(initial, filename: "fixture.txt")
        let denied = try await run(firstAction, using: client, decision: .reject)
        try require(consent.downloads.isEmpty && !denied.contains("browser-downloads/"), "DSH rejection tried to download")
        consent.allow = false
        let nativeDenial = try await run(firstAction, using: client, decision: .allowOnce)
        let before = try await downloadCounts()
        try require(nativeDenial.contains("declined") && consent.downloads.count == 1 && before["file"] == 0,
                    "Native download rejection made a network request")
        consent.allow = true
        let snapshot = try parseSnapshot(try await run(read, using: client, decision: .allowOnce))
        let action = try downloadPrompt(snapshot, filename: "fixture.txt")
        let result = try parseSnapshot(try await run(action, using: client, decision: .allowOnce))
        guard let path = result["path"]?.string, let byteCount = result["byteCount"]?.integer else {
            throw Failure(reason: "The approved download did not return a workspace file")
        }
        let expected = Data("WebKit reviewed file bytes 👋\n".utf8)
        let actual = try await workspace.read(path, maxBytes: 1_024)
        let reused = try await run(action, using: client, decision: .allowOnce)
        try require(path.hasPrefix("browser-downloads/") && path.hasSuffix("-fixture.txt") && actual == expected &&
                    byteCount == expected.count && reused.contains("page changed"), "Download bytes or the one-use approval were incorrect")
        for (filename, expectedError) in [("redirect.txt", "could not be completed"), ("oversized.dat", "transfer limit")] {
            let snapshot = try parseSnapshot(try await run(read, using: client, decision: .allowOnce))
            let result = try await run(downloadPrompt(snapshot, filename: filename), using: client, decision: .allowOnce)
            try require(!result.contains("browser-downloads/") && result.contains(expectedError),
                        "An invalid download was not rejected")
        }
        let files = try await workspace.list("browser-downloads")
        let counts = try await downloadCounts()
        try require(files.count == 1 && counts == ["file": 1, "redirect": 1, "oversized": 1],
                    "A denied, redirected or oversized download was published")
        try JSONEncoder().encode(["dshAndHostApproval": true, "exactBytes": true, "redirectRejected": true,
                                  "oversizeRejected": true, "snapshotInvalidated": true, "privateAddressFiltered": true])
            .write(to: reportDirectory.appendingPathComponent("browser-files.json"), options: .atomic)
    }

    private func downloadPrompt(_ snapshot: DSHValue, filename: String) throws -> String {
        guard let id = snapshot["downloadLinks"]?.array?.first(where: { $0["filename"]?.string == filename })?["id"]?.integer else {
            throw Failure(reason: "Missing fixture download link")
        }
        return "Verify DSH browser download \(try snapshotID(snapshot)) \(id)"
    }

    private func downloadCounts() async throws -> [String: Int] {
        let (data, _) = try await URLSession.shared.data(from: fixtureOrigin.appendingPathComponent("browser-download-log"))
        return try JSONDecoder().decode([String: Int].self, from: data)
    }

    private func snapshotID(_ response: DSHValue) throws -> String {
        guard let id = response["snapshotID"]?.string, UUID(uuidString: id) != nil else {
            throw Failure(reason: "The browser tool returned an invalid snapshot identifier")
        }
        return id
    }

    private func parseSnapshot(_ text: String) throws -> DSHValue {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start <= end else {
            throw Failure(reason: "The model did not receive the WebKit snapshot")
        }
        return try JSONDecoder().decode(DSHValue.self, from: Data(text[start...end].utf8))
    }

    private func run(_ prompt: String, using client: DSHClient, decision: DSHApproval) async throws -> String {
        let session = try await client.createSession()
        let events = try await client.events()
        try await client.prompt(prompt, sessionID: session)
        var asked = false
        var executed = false
        var output = ""
        for try await event in events where event.sessionID == session {
            switch event.method {
            case "approval/request":
                guard let id = event.id, !asked else { throw Failure(reason: "Unexpected browser permission request") }
                asked = true
                try await client.approve(requestID: id, decision: decision)
            case "tool/execute":
                try require(asked && decision == .allowOnce, "Browser tool executed without DSH approval")
                executed = dispatcher.handle(event, client: client)
            case "session.assistant-stream":
                output += event.params?["frame"]?["chunk"]?["text"]?.string ?? ""
            case "session.event" where event.params?["event"]?["type"]?.string == "turn/end":
                try require(asked && executed == (decision == .allowOnce), "Unexpected browser tool execution state")
                return output
            default:
                break
            }
        }
        throw Failure(reason: "The browser tool turn did not finish")
    }

    private func require(_ condition: Bool, _ reason: String) throws {
        if !condition { throw Failure(reason: reason) }
    }
}
#endif
