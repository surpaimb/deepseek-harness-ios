import XCTest

final class SessionProgressTests: XCTestCase {
    func testControlCenterOpensCurrentSession() throws {
        guard #available(iOS 18.0, *) else { throw XCTSkip("Control widgets require iOS 18 or later.") }
        guard ProcessInfo.processInfo.environment["DSH_PROGRESS_CONTROL_CENTER_TEST"] == "1" else {
            throw XCTSkip("Run the control placement fixture on a test simulator.")
        }
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "dev.dshruntime.progress")
        app.launch()
        let start = app.buttons["Start session"]
        XCTAssertTrue(start.waitForExistence(timeout: 8), app.debugDescription)
        start.tap()
        let complete = app.buttons["Complete"]
        XCTAssertTrue(complete.waitForExistence(timeout: 8), app.debugDescription)
        complete.tap()
        XCTAssertTrue(app.staticTexts["Completed"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.staticTexts["Session opened"].exists)
        app.terminate()

        let fixture = SessionControlCenterFixture(test: self, app: app, controlName: "Open current session",
                                                  controlID: "dev.dshruntime.progress.open-session",
                                                  searchText: "Open current session")
        fixture.installAndTap()
        XCTAssertTrue(app.staticTexts["Session opened"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Completed"].exists, app.debugDescription)
        fixture.capture("Current session opened from the system control")
    }

    func testProgressAndWarmAndColdDeepLinks() throws {
        continueAfterFailure = false
        let run = ProcessInfo.processInfo.environment["DSH_PROGRESS_RUN_ID"] ?? UUID().uuidString
        let url = try XCTUnwrap(URL(string: "dsh-progress-demo://session/" + run))
        let app = XCUIApplication(bundleIdentifier: "dev.dshruntime.progress")
        app.launchArguments = ["--dsh-progress-smoke", run]
        app.launch()
        XCTAssertTrue(app.staticTexts["progress-fixture-finished"].waitForExistence(timeout: 20))

        open(url)
        XCTAssertTrue(app.staticTexts["Session opened"].waitForExistence(timeout: 10))

        app.terminate()
        app.launchArguments = []
        open(url)
        XCTAssertTrue(app.staticTexts["Session opened"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Completed"].exists)
    }

    private func open(_ url: URL) {
        XCUIDevice.shared.system.open(url)
        let confirmation = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if confirmation.waitForExistence(timeout: 3),
           confirmation.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "DSH Progress")).firstMatch.exists,
           confirmation.buttons["Open"].exists {
            confirmation.buttons["Open"].tap()
        }
    }
}
