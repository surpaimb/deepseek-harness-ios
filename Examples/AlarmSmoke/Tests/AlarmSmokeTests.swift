import XCTest

@MainActor
final class AlarmSmokeTests: XCTestCase {
    func testSystemAuthorizationWeeklyScheduleRelaunchAndCancellation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()

        let permission = app.staticTexts["alarm-status"]
        XCTAssertTrue(permission.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(permission.label, "requiresAuthorization")
        let add = app.buttons["alarm-add"]
        XCTAssertFalse(add.isEnabled)
        wait(for: "Unauthorized write blocked", in: app.staticTexts["alarm-result"])
        app.buttons["alarm-enable"].tap()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = system.alerts.buttons["Allow"].firstMatch
        XCTAssertTrue(allow.waitForExistence(timeout: 12), system.alerts.debugDescription)
        allow.tap()
        wait(for: "available", in: permission)

        add.tap()
        wait(for: "Both schedules and workspace ownership verified", in: app.staticTexts["alarm-result"])
        let week = app.staticTexts["alarm-weekly"]
        let fixed = app.staticTexts["alarm-fixed"]
        XCTAssertTrue(week.exists)
        XCTAssertTrue(fixed.exists)
        let expected = week.label
        XCTAssertTrue(expected.hasPrefix("9:37 "))
        XCTAssertEqual(expected.split(separator: ",").count, 2)

        app.terminate()
        app.launch()
        wait(for: expected, in: week)
        XCTAssertTrue(fixed.exists)
        app.buttons["alarm-cancel"].tap()
        wait(for: "Both alarms cancelled", in: app.staticTexts["alarm-result"])
        XCTAssertFalse(week.exists)
        XCTAssertFalse(fixed.exists)

        app.terminate()
        app.launch()
        wait(for: "available", in: permission)
        XCTAssertFalse(week.exists)
        XCTAssertFalse(fixed.exists)
    }

    private func wait(for title: String, in element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let predicate = NSPredicate(format: "exists == true AND label == %@", title)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 15), .completed, element.debugDescription, file: file, line: line)
    }
}
