import XCTest

@MainActor
final class VerificationWorkspaceAlarmsUITests: XCTestCase {
    func testApprovedWorkspaceAlarmsSurviveRelaunchAndCancel() throws {
        guard let endpoint = ProcessInfo.processInfo.environment["DSH_VERIFICATION_ALARM_MODEL"] else {
            throw XCTSkip("Run the verification UI smoke with --alarms.")
        }
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "dev.dshruntime.verification")
        let tag = UUID().uuidString.lowercased().prefix(8)
        let weekly = "DSH Weekly \(tag)"
        let once = "DSH Once \(tag)"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-modelProvider", "anthropic-compatible",
                               "-modelName", "workspace-alarms-fixture", "-modelURL", endpoint, "-modelImages", "NO",
                               "-generateWorkspaceImages", "NO"]
        app.launch()
        openAlarms(app)
        let authorize = app.buttons["授权闹钟"]
        if authorize.waitForExistence(timeout: 3) {
            tap(authorize)
            let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            tap(system.alerts.buttons["Allow"].firstMatch)
        }
        XCTAssertTrue(app.textFields["workspace-alarm-title"].waitForExistence(timeout: 15))
        if let cleanupTag = ProcessInfo.processInfo.environment["DSH_VERIFICATION_CLEANUP_ALARM_TAG"] {
            XCTAssertNotNil(cleanupTag.range(of: "^[a-f0-9]{8}$", options: .regularExpression))
            cancelIfPresent("DSH Weekly \(cleanupTag)", in: app)
            cancelIfPresent("DSH Once \(cleanupTag)", in: app)
        }
        tap(app.buttons["workspace-alarms-close"])

        connect(app)
        let session = app.staticTexts["verification-session-id"]
        let previous = session.label
        tap(app.buttons["新建会话"])
        waitUntil { session.exists && session.label != previous }
        let ownedSession = session.label
        send("workspace-alarm-create \(tag)", in: app)
        review(weekly, localTime: true, in: app)
        tap(app.buttons["拒绝"])
        expectText("Alarm request denied", in: app)
        openAlarms(app)
        XCTAssertFalse(app.staticTexts[weekly].exists)
        tap(app.buttons["workspace-alarms-close"])

        send("workspace-alarm-create \(tag)", in: app)
        review(weekly, localTime: true, in: app)
        tap(app.buttons["仅允许一次"])
        expectText("Alarm scheduled \(weekly)", in: app)
        openAlarms(app)
        XCTAssertTrue(app.staticTexts[weekly].waitForExistence(timeout: 10))
        expectText("07:45 · 周二、周四", in: app)
        let title = app.textFields["workspace-alarm-title"]
        tap(title)
        title.typeText(once)
        tap(app.buttons["审阅闹钟"])
        let create = app.alerts["设置闹钟？"]
        XCTAssertTrue(create.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", once)).firstMatch.exists)
        tap(create.buttons["设置闹钟"])
        XCTAssertTrue(app.staticTexts[once].waitForExistence(timeout: 10))

        app.terminate()
        app.launch()
        openAlarms(app)
        XCTAssertTrue(app.staticTexts[weekly].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts[once].exists)
        tap(app.buttons["workspace-alarms-close"])
        connect(app)
        XCTAssertEqual(session.label, ownedSession)

        send("workspace-alarm-list \(tag)", in: app)
        tap(app.buttons["仅允许一次"])
        expectText("Alarm list restored", in: app)
        send("workspace-alarm-cancel \(tag)", in: app)
        review(weekly, localTime: false, in: app)
        tap(app.buttons["仅允许一次"])
        expectText("Alarm canceled", in: app)

        openAlarms(app)
        XCTAssertFalse(app.staticTexts[weekly].exists)
        XCTAssertTrue(app.staticTexts[once].exists)
        cancelIfPresent(once, in: app)
    }

    private func cancelIfPresent(_ title: String, in app: XCUIApplication) {
        guard app.staticTexts[title].exists else { return }
        tap(app.buttons["取消 \(title)"])
        let cancel = app.alerts["取消闹钟？"]
        XCTAssertTrue(cancel.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", title)).firstMatch.exists)
        tap(cancel.buttons["取消闹钟"])
        waitUntil { !app.staticTexts[title].exists }
    }

    private func connect(_ app: XCUIApplication) {
        let key = app.secureTextFields["API Key"]
        tap(key)
        key.typeText("dsh-simulator-fixture")
        tap(app.buttons.matching(NSPredicate(format: "label IN %@", ["创建会话", "恢复会话"])).firstMatch)
        let ready = app.buttons["新建会话"]
        waitUntil(timeout: 60) { ready.exists && ready.isEnabled }
    }

    private func openAlarms(_ app: XCUIApplication) {
        tap(app.buttons["本机工具"])
        tap(app.buttons["工作区闹钟"])
    }

    private func send(_ text: String, in app: XCUIApplication) {
        let draft = app.descendants(matching: .any).matching(identifier: "verification-message-draft").firstMatch
        for _ in 0..<4 {
            if draft.exists && draft.isHittable { break }
            app.swipeUp()
        }
        tap(draft)
        draft.typeText(text)
        XCTAssertEqual(draft.value as? String, text)
        tap(app.buttons["发送"])
    }

    private func review(_ title: String, localTime: Bool, in app: XCUIApplication) {
        let review = app.staticTexts["workspace-alarm-approval-input"]
        XCTAssertTrue(review.waitForExistence(timeout: 20))
        XCTAssertTrue(review.label.contains(title))
        if localTime {
            for field in ["\"hour\": 7", "\"minute\": 45", "tuesday", "thursday"] {
                XCTAssertTrue(review.label.contains(field), field)
            }
        }
    }

    private func expectText(_ text: String, in app: XCUIApplication) {
        let item = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 25), text)
    }

    private func tap(_ element: XCUIElement) {
        waitUntil { element.exists && element.isEnabled }
        element.tap()
    }

    private func waitUntil(timeout: TimeInterval = 15, _ condition: @escaping () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: timeout), .completed, file: file, line: line)
    }
}
