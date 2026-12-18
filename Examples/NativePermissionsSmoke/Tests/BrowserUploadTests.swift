import XCTest

final class BrowserUploadTests: XCTestCase {
    @MainActor
    func testAuthenticatedDownloadUsesTheLiveBrowserSession() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-browser-session-ui", "41757", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let web = app.webViews.firstMatch
        let signIn = web.buttons["Sign in to fixture"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 15), app.debugDescription)
        signIn.tap()
        let decline = app.buttons["Decline fixture sign-in"]
        XCTAssertTrue(decline.waitForExistence(timeout: 6), app.debugDescription)
        decline.tap()
        XCTAssertTrue(signIn.waitForExistence(timeout: 5))
        signIn.tap()
        let approve = app.buttons["Approve fixture sign-in"]
        XCTAssertTrue(approve.waitForExistence(timeout: 6), app.debugDescription)
        approve.tap()
        XCTAssertTrue(web.staticTexts["Browser session active"].waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["Check session downloads"].tap()
        let result = app.staticTexts["browser-session-result"]
        XCTAssertTrue(result.waitForExistence(timeout: 25), app.debugDescription)
        XCTAssertEqual(result.label, "Browser-session download checks passed")
    }

    @MainActor
    func testConfirmedSelectionUsesActualWebKitFormUpload() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-browser-upload-ui", "41757", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let browser = app.webViews.firstMatch
        let standby = browser.staticTexts["No file selected"]
        XCTAssertTrue(standby.waitForExistence(timeout: 15), app.debugDescription)
        let input = browser.coordinate(withNormalizedOffset: CGVector(dx: 0.24, dy: 0.20))
        let approve = app.buttons["Approve fixture file"]
        let discard = app.buttons["Cancel fixture selection"]
        input.tap()
        XCTAssertTrue(discard.waitForExistence(timeout: 5), app.debugDescription)
        discard.tap()
        XCTAssertTrue(standby.waitForExistence(timeout: 5))
        input.tap()
        XCTAssertTrue(approve.waitForExistence(timeout: 5), app.debugDescription)
        approve.tap()
        XCTAssertTrue(browser.staticTexts["Selected selected.txt"].waitForExistence(timeout: 8), app.debugDescription)
        browser.buttons["Send fixture file"].tap()
        XCTAssertTrue(browser.staticTexts["Exact fixture upload received"].waitForExistence(timeout: 12), app.debugDescription)
    }
}
