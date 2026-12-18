import XCTest

@MainActor
final class VerificationWatchProfileUITests: XCTestCase {
    func testWatchOptInActivatesOnlyTheUnpairedConnection() throws {
        guard ProcessInfo.processInfo.environment["DSH_VERIFICATION_WATCH_TEST"] == "1" else {
            throw XCTSkip("Run with the full Watch profile on an unpaired iPhone simulator.")
        }
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "dev.dshruntime.verification")
        app.launch()
        let toggle = openSettings(in: app)
        let notPaired = app.staticTexts["请配对 Apple Watch"]
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertFalse(notPaired.exists)

        // The Switch accessibility element covers the full Form row. Tap the native switch on the trailing side.
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        XCTAssertTrue(notPaired.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertEqual(toggle.value as? String, "1")
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "Generic iPhone host reports the real unpaired Watch connection"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        app.terminate()
        app.launch()
        let restarted = openSettings(in: app)
        XCTAssertEqual(restarted.value as? String, "0")
        XCTAssertFalse(notPaired.exists)
    }

    private func openSettings(in app: XCUIApplication) -> XCUIElement {
        let tools = app.buttons["verification-local-tools"]
        XCTAssertTrue(tools.waitForExistence(timeout: 12), app.debugDescription)
        tools.tap()
        let menuItem = app.buttons["Apple Watch"]
        XCTAssertTrue(menuItem.waitForExistence(timeout: 8), app.debugDescription)
        menuItem.tap()
        let toggle = app.switches["verification-watch-enabled"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 8), app.debugDescription)
        return toggle
    }
}
