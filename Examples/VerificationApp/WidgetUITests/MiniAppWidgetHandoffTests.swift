import XCTest

final class MiniAppWidgetHandoffTests: XCTestCase {
    func testWidgetAppearsInSystemGallery() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("The gallery navigation in this test uses iOS 26.") }
        continueAfterFailure = false
        let ui = HomeScreenWidgetFixture(test: self)
        let springboard = ui.springboard
        XCUIDevice.shared.press(.home)
        defer { XCUIDevice.shared.press(.home) }
        _ = ui.openWidgetGallery(on: springboard)
        ui.capture("Widget gallery search results")
    }

    func testInstalledHomeScreenWidgetOpensSelectedMiniApp() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("The gallery navigation in this test uses iOS 26.") }
        guard let name = ProcessInfo.processInfo.environment["DSH_MINI_APP_WIDGET_NAME"] else {
            throw XCTSkip("The widget placement script provides a pinned fixture.")
        }
        continueAfterFailure = false
        let ui = HomeScreenWidgetFixture(test: self)
        let springboard = ui.springboard
        let host = XCUIApplication(bundleIdentifier: "dev.dshruntime.verification")
        let selectionLabel = "选择 Mini App"
        XCUIDevice.shared.press(.home)
        let placeholder = springboard.staticTexts[selectionLabel].firstMatch
        XCTAssertFalse(placeholder.exists, "Use a Home Screen page without an unconfigured DSH widget.")
        let entry = ui.openWidgetGallery(on: springboard)
        ui.tapCenter(of: entry, in: springboard)
        let addWidget = springboard.buttons.matching(NSPredicate(format: "label MATCHES %@", "\\s*Add Widget\\s*")).firstMatch
        XCTAssertTrue(addWidget.waitForExistence(timeout: 8), springboard.debugDescription)
        ui.capture("Mini App WidgetKit preview")
        addWidget.tap()
        let done = springboard.buttons["Done"].firstMatch
        if done.waitForExistence(timeout: 5) { done.tap() }

        XCTAssertTrue(placeholder.waitForExistence(timeout: 12), springboard.debugDescription)
        ui.capture("Mini App widget placed on the home screen")
        let page = ui.homePageIndex(on: springboard)
        addTeardownBlock { ui.removeTestWidget(named: name, or: selectionLabel, on: page, from: springboard, host: host) }
        placeholder.press(forDuration: 1.2)
        let editWidget = springboard.buttons["Edit Widget"].firstMatch
        XCTAssertTrue(editWidget.waitForExistence(timeout: 6), springboard.debugDescription)
        editWidget.tap()
        let choose = springboard.buttons["Mini App"].firstMatch
        XCTAssertTrue(choose.waitForExistence(timeout: 6), springboard.debugDescription)
        choose.tap()
        let fixture = springboard.buttons[name].firstMatch
        XCTAssertTrue(fixture.waitForExistence(timeout: 8), springboard.debugDescription)
        ui.capture("Named Mini App in the system widget picker")
        fixture.tap()
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.84)).tap()

        let widget = springboard.staticTexts[name].firstMatch
        XCTAssertTrue(widget.waitForExistence(timeout: 20), springboard.debugDescription)
        ui.capture("Configured Mini App home-screen widget")
        if host.state != .notRunning { host.terminate() }
        ui.tapCenter(of: widget, in: springboard)
        XCTAssertTrue(host.wait(for: .runningForeground, timeout: 12), springboard.debugDescription)
        XCTAssertTrue(host.navigationBars[name].waitForExistence(timeout: 10), host.debugDescription)
        XCTAssertTrue(host.webViews.staticTexts[name].waitForExistence(timeout: 10), host.debugDescription)
        ui.capture("Offline Mini App opened from the home-screen widget")
    }

    func testOpenFromSystem() throws {
        guard let link = ProcessInfo.processInfo.environment["DSH_MINI_APP_WIDGET_LINK"] else {
            throw XCTSkip("The widget handoff script provides a pinned fixture.")
        }
        let url = try XCTUnwrap(URL(string: link))
        XCUIDevice.shared.system.open(url)

        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let confirmation = springboard.alerts.containing(NSPredicate(format: "label CONTAINS %@", "DSH Verification")).firstMatch
        if confirmation.waitForExistence(timeout: 4), confirmation.buttons["Open"].exists {
            confirmation.buttons["Open"].tap()
        }

        XCTAssertTrue(XCUIApplication(bundleIdentifier: "dev.dshruntime.verification")
            .wait(for: .runningForeground, timeout: 10))
    }
}

struct HomeScreenWidgetFixture {
    let test: XCTestCase
    let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    func openWidgetGallery(on springboard: XCUIApplication) -> XCUIElement {
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.84)).press(forDuration: 1.3)
        let edit = springboard.buttons["Edit"].firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        edit.tap()
        let add = springboard.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Add Widget")).firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.tap()
        let search = springboard.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("DSH")
        let entry = springboard.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "DSH Verification")).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 8))
        return entry
    }

    func tapCenter(of element: XCUIElement, in app: XCUIApplication) {
        let frame = element.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
    }

    func homePageIndex(on springboard: XCUIApplication) -> Int? {
        let page = springboard.otherElements["spotlight-pill"].firstMatch
        guard page.waitForExistence(timeout: 5), let value = page.value as? String else { return nil }
        let words = value.split(separator: " ")
        guard words.first == "Page", words.count >= 2 else { return nil }
        return Int(words[1])
    }

    func removeTestWidget(named name: String, or placeholder: String, on page: Int?, from springboard: XCUIApplication, host: XCUIApplication) {
        if host.state == .runningForeground || springboard.buttons["Mini App"].firstMatch.exists || springboard.buttons[name].firstMatch.exists {
            XCUIDevice.shared.press(.home)
        }
        if let page, let current = homePageIndex(on: springboard), abs(page - current) == 1 {
            if current < page { springboard.swipeLeft() }
            else { springboard.swipeRight() }
        }
        let widget = springboard.staticTexts.matching(NSPredicate(format: "label IN %@", [name, placeholder])).firstMatch
        guard widget.waitForExistence(timeout: 10) else {
            XCTFail("The system test widget could not be found for removal.\n\(springboard.debugDescription)")
            return
        }
        let frame = widget.frame
        XCTAssertTrue(!frame.isEmpty && springboard.windows.firstMatch.frame.contains(frame), springboard.debugDescription)
        springboard.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).press(forDuration: 1.2)
        let remove = springboard.buttons["Remove Widget"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 6), springboard.debugDescription)
        tapCenter(of: remove, in: springboard)
        let confirm = springboard.alerts.buttons["Remove"].firstMatch
        if confirm.waitForExistence(timeout: 4) { confirm.tap() }
        XCTAssertTrue(widget.waitForNonExistence(timeout: 10), springboard.debugDescription)
        capture("Home Screen after removing the test widget")
    }

    func capture(_ name: String) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        test.add(screenshot)
    }
}
