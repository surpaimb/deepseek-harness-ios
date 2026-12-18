import DSHRuntime
import Foundation
import WebKit

@MainActor
enum NativeActionsSmoke {
    enum Phase: String { case eventWritesGranted, eventWritesRevoked, browser }

    struct Report: Encodable {
        let passed: Bool
        let checks: [String: Bool]
        var error: String? = nil
    }

    enum FixtureError: Error { case identifierUnavailable, listenerUnavailable, pageTimedOut }

    static func verify(_ phase: Phase, runID: UUID) async -> Report {
        do {
            let checks: [String: Bool]
            switch phase {
            case .eventWritesGranted:
                checks = try await verifyEventWrites(runID: runID)
            case .eventWritesRevoked:
                checks = verifyWriteDenial(runID: runID)
            case .browser:
                checks = try await verifyBrowser()
            }
            return Report(passed: checks.values.allSatisfy { $0 }, checks: checks)
        } catch {
            return Report(passed: false, checks: [:], error: String(describing: error))
        }
    }

    private static func verifyEventWrites(runID: UUID) async throws -> [String: Bool] {
        let capabilities = NativeCapabilities()
        let name = "Synthetic \(runID.uuidString)"
        let start = Date().addingTimeInterval(600)
        let end = start.addingTimeInterval(3600)
        let revised = name + " revised"

        let calendarAllowed = capabilities.status(for: .calendarWrite) == .available
        var eventID = try capabilities.createCalendarEvent(.init(title: name, start: start, end: end))
        defer { if let eventID { try? capabilities.removeCalendarEvent(id: eventID) } }
        guard let originalID = eventID else { throw FixtureError.identifierUnavailable }
        let eventCreated = try capabilities.calendarEvents(from: start, to: end).contains { $0.title == name }
        let draft = NativeCalendarDraft(title: revised, start: start, end: end)
        eventID = try capabilities.updateCalendarEvent(id: originalID, draft: draft) ?? originalID
        let eventUpdated = try capabilities.calendarEvents(from: start, to: end).contains { $0.title == revised }
        try capabilities.removeCalendarEvent(id: eventID ?? originalID)
        eventID = nil
        let eventRemoved = try capabilities.calendarEvents(from: start, to: end).allSatisfy { $0.title != revised && $0.title != name }

        let remindersAllowed = capabilities.status(for: .remindersWrite) == .available
        let reminderID = try capabilities.createReminder(.init(title: name, due: start.addingTimeInterval(600)))
        defer { try? capabilities.removeReminder(id: reminderID) }
        let reminderCreated = try await capabilities.incompleteReminders(from: start, to: end).contains { $0.identifier == reminderID && $0.title == name }
        try capabilities.updateReminder(id: reminderID, draft: .init(title: revised, due: start.addingTimeInterval(900)))
        let reminderUpdated = try await capabilities.incompleteReminders(from: start, to: end).contains { $0.identifier == reminderID && $0.title == revised }
        try capabilities.setReminderCompletion(id: reminderID, isCompleted: true)
        let reminderCompleted = try await capabilities.incompleteReminders(from: start, to: end).allSatisfy { $0.identifier != reminderID }
        try capabilities.removeReminder(id: reminderID)
        let reminderRemoved = rejects(.calendarItemNotFound) { try capabilities.removeReminder(id: reminderID) }
        return ["calendarAuthorized": calendarAllowed, "eventCreated": eventCreated, "eventUpdated": eventUpdated,
                "eventRemoved": eventRemoved, "remindersAuthorized": remindersAllowed, "reminderCreated": reminderCreated,
                "reminderUpdated": reminderUpdated, "reminderCompleted": reminderCompleted, "reminderRemoved": reminderRemoved]
    }

    private static func verifyWriteDenial(runID: UUID) -> [String: Bool] {
        let capabilities = NativeCapabilities()
        let name = "Unapproved synthetic \(runID.uuidString)"
        let start = Date().addingTimeInterval(600)
        let blockedCalendar = rejects(.unavailable(.calendarWrite, .denied)) {
            if let id = try capabilities.createCalendarEvent(.init(title: name, start: start, end: start.addingTimeInterval(60))) {
                try? capabilities.removeCalendarEvent(id: id)
            }
        }
        let blockedReminders = rejects(.unavailable(.remindersWrite, .denied)) {
            let id = try capabilities.createReminder(.init(title: name))
            try? capabilities.removeReminder(id: id)
        }
        return ["calendarDenied": capabilities.status(for: .calendarWrite) == .denied && blockedCalendar,
                "remindersDenied": capabilities.status(for: .remindersWrite) == .denied && blockedReminders]
    }

    private static func rejects(_ expected: NativeCapabilityError, operation: () throws -> Void) -> Bool {
        do { try operation(); return false }
        catch { return error as? NativeCapabilityError == expected }
    }

    private static func verifyBrowser() async throws -> [String: Bool] {
        let environment = ProcessInfo.processInfo.environment
        guard let allowedOrigin = fixtureOrigin(environment["DSH_BROWSER_ALLOWED_PORT"]),
              let deniedOrigin = fixtureOrigin(environment["DSH_BROWSER_DENIED_PORT"]) else { throw FixtureError.listenerUnavailable }
        let listener = try await reachCanary(at: deniedOrigin.appendingPathComponent("baseline"))
        let browser = try await NativeBrowser.open(allowedOrigins: [allowedOrigin])
        browser.contentView.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        try browser.navigate(to: allowedOrigin.appendingPathComponent("one"))
        let first = try await page("Browser first", in: browser)
        let limits = try await browser.readPage(maxCharacters: 8, maxLinks: 1)
        let links = first.links.contains { $0.isApproved && $0.url.path == "/two" }
            && first.links.contains { !$0.isApproved && $0.url.path == "/external" }

        try browser.navigate(to: allowedOrigin.appendingPathComponent("two"))
        let second = try await page("Browser second", in: browser)
        let backAllowed = browser.canGoBack && browser.goBack()
        let back = try await page("Browser first", in: browser)
        let forwardAllowed = browser.canGoForward && browser.goForward()
        let forward = try await page("Browser second", in: browser)
        let actions = try await verifyBrowserInteractions(browser, firstURL: first.url)

        let originDenied: Bool
        do {
            try browser.navigate(to: deniedOrigin.appendingPathComponent("direct"))
            originDenied = false
        } catch NativeBrowserError.originNotAllowed {
            originDenied = true
        }
        try browser.navigate(to: allowedOrigin.appendingPathComponent("redirect"))
        try await Task.sleep(nanoseconds: 500_000_000)
        var checks = ["listenerReachable": listener, "visibleText": first.text.contains("First fixture content") && second.text.contains("Second fixture content"),
                "snapshotLimits": limits.text.utf16.count <= 8 && limits.textTruncated && limits.links.count == 1,
                "linksAndConsent": links, "back": backAllowed && back.url.path == "/one",
                "forward": forwardAllowed && forward.url.path == "/two", "directDenied": originDenied,
                "redirectDenied": browser.url?.port != deniedOrigin.port]
        checks.merge(actions) { first, _ in first }
        return checks
    }

    private static func verifyBrowserInteractions(_ browser: NativeBrowser, firstURL: URL) async throws -> [String: Bool] {
        let denied = try await interactionRejected(.interactionDenied) {
            try await browser.interact(.fillText("declined"), elementID: "note") { _ in false }
        }
        let unchanged = try await browser.readPage().text.contains("declined") == false
        let value = "短句 🧪"
        var previewMatches = false
        try await browser.interact(.fillText(value), elementID: "note") { preview in
            previewMatches = preview.pageURL.path == "/two" && preview.elementID == "note" &&
                preview.label == "Fixture note" && preview.interaction == .fillText(value)
            return previewMatches
        }
        let filled = try await browser.readPage().text.contains("input:" + value)
        try await browser.interact(.pressButton, elementID: "render") { preview in
            preview.pageURL.path == "/two" && preview.label == "Render fixture note"
        }
        let pressed = try await browser.readPage().text.contains("clicked:" + value)
        let passwordBlocked = try await interactionRejected(.interactionTargetUnavailable) {
            try await browser.interact(.fillText("placeholder"), elementID: "secret") { _ in true }
        }
        let submitBlocked = try await interactionRejected(.interactionTargetUnavailable) {
            try await browser.interact(.pressButton, elementID: "submit") { _ in true }
        }
        let pageChangeBlocked = try await interactionRejected(.pageChanged) {
            try await browser.interact(.pressButton, elementID: "render") { _ in
                try browser.navigate(to: firstURL)
                return true
            }
        }
        return ["previewMatches": previewMatches, "declined": denied && unchanged, "filled": filled,
                "pressed": pressed, "passwordBlocked": passwordBlocked, "submitBlocked": submitBlocked,
                "pageChangeBlocked": pageChangeBlocked]
    }

    private static func interactionRejected(
        _ expected: NativeBrowserError, _ body: () async throws -> Void
    ) async throws -> Bool {
        do { try await body(); return false }
        catch let error as NativeBrowserError where error == expected { return true }
    }

    private static func fixtureOrigin(_ port: String?) -> URL? {
        guard let port, let value = Int(port), (1024...65535).contains(value) else { return nil }
        return URL(string: "http://127.0.0.1:\(value)/")
    }

    private static func reachCanary(at url: URL) async throws -> Bool {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.load(URLRequest(url: url))
        for _ in 0..<40 {
            try await Task.sleep(nanoseconds: 200_000_000)
            if (try? await view.evaluateJavaScript("document.body.innerText.trim() === 'Canary reached'") as? Bool) == true { return true }
        }
        return false
    }

    private static func page(_ title: String, in browser: NativeBrowser) async throws -> NativeBrowserPage {
        for _ in 0..<40 {
            try await Task.sleep(nanoseconds: 200_000_000)
            if let page = try? await browser.readPage(), page.title == title { return page }
        }
        throw FixtureError.pageTimedOut
    }
}
