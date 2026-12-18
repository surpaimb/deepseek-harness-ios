import XCTest

final class VerificationProgressControlUITests: XCTestCase {
    func testControlCenterRestoresThePersistedWorkspaceSession() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("This fixture uses the iOS 26 Control Center editor.") }
        guard let tag = ProcessInfo.processInfo.environment["DSH_VERIFICATION_PROGRESS_TAG"] else {
            throw XCTSkip("Run with the isolated verification session progress script.")
        }
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "dev.dshruntime.verification")
        let ready = app.buttons["新建会话"]
        let selected = app.staticTexts["verification-session-id"]
        let sessionID = startSession(in: app)

        send("Write unapproved.txt", in: app)
        let reject = app.buttons["拒绝"]
        reveal(reject, in: app)
        reject.tap()
        expect("工具调用已返回", in: app)

        send("Write unapproved.txt", in: app)
        reveal(reject, in: app)
        let runningActions = app.buttons["运行操作"]
        reveal(runningActions, in: app, towardBottom: false)
        runningActions.tap()
        let cancel = app.buttons["打断"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 6), app.debugDescription)
        cancel.tap()
        XCTAssertTrue(reject.waitForNonExistence(timeout: 10), app.debugDescription)

        send("Control Center fixture \(tag)", in: app)
        expect("设备测试答复已完成", in: app)
        expect(tag, in: app)
        XCTAssertTrue(app.buttons["运行操作"].waitForNonExistence(timeout: 10), app.debugDescription)
        reveal(ready, in: app, towardBottom: false)
        XCTAssertTrue(ready.isEnabled, app.debugDescription)
        app.terminate()
        XCTAssertEqual(app.state, .notRunning)

        let fixture = SessionControlCenterFixture(test: self, app: app, controlName: "打开当前会话",
                                                  controlID: "dev.dshruntime.verification.open-current-session",
                                                  searchText: "DSH")
        fixture.installAndTap()
        reveal(selected, in: app)
        XCTAssertEqual(selected.label, sessionID)
        expect(tag, in: app, towardBottom: true)
        expect("设备测试答复已完成", in: app, towardBottom: true)
        fixture.capture("The Control Center opened the persisted DSH session and transcript")
    }

    func testHomeScreenWidgetRestoresThePersistedWorkspaceSession() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("This fixture uses the iOS 26 widget gallery.") }
        guard let tag = ProcessInfo.processInfo.environment["DSH_VERIFICATION_PROGRESS_TAG"] else {
            throw XCTSkip("Run with the isolated verification session progress script.")
        }
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "dev.dshruntime.verification")
        let sessionID = startSession(in: app)
        send("Home screen widget fixture \(tag)", in: app)
        expect("设备测试答复已完成", in: app)
        expect(tag, in: app)
        let ready = app.buttons["新建会话"]
        reveal(ready, in: app, towardBottom: false)
        XCTAssertTrue(ready.isEnabled, app.debugDescription)
        app.terminate()
        XCTAssertEqual(app.state, .notRunning)

        let ui = HomeScreenWidgetFixture(test: self)
        let home = ui.springboard
        XCUIDevice.shared.press(.home)
        let phase = "已完成"
        let empty = "暂无会话进度"
        let existingProgress = home.staticTexts.matching(NSPredicate(format: "label IN %@", [phase, empty, "正在运行", "等待确认", "已中断"]))
        XCTAssertTrue(existingProgress.count == 0, "Use a Home Screen page without an existing session progress widget.")
        let page = ui.homePageIndex(on: home)
        let entry = ui.openWidgetGallery(on: home)
        ui.tapCenter(of: entry, in: home)
        let add = home.buttons.matching(NSPredicate(format: "label MATCHES %@", "\\s*Add Widget\\s*")).firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 8), home.debugDescription)

        let title = home.staticTexts["会话进度"].firstMatch
        if !title.exists {
            let preview = home.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "DSH Verification,")).firstMatch
            XCTAssertTrue(preview.waitForExistence(timeout: 5), home.debugDescription)
            preview.swipeLeft()
        }
        XCTAssertTrue(title.waitForExistence(timeout: 8), home.debugDescription)
        ui.capture("Session progress widget in the system gallery")
        add.tap()
        addTeardownBlock { ui.removeTestWidget(named: phase, or: empty, on: page, from: home, host: app) }
        let done = home.buttons["Done"].firstMatch
        if done.waitForExistence(timeout: 5) { done.tap() }
        let placed = home.staticTexts[phase].firstMatch
        XCTAssertTrue(placed.waitForExistence(timeout: 20), home.debugDescription)
        ui.capture("Session progress widget shows the finished phase on the Home Screen")

        XCTAssertEqual(app.state, .notRunning)
        ui.tapCenter(of: placed, in: home)
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 12), home.debugDescription)
        // The resumed Form adds connections and tools above the conversation.
        reveal(ready, in: app, towardBottom: false)
        let connected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in ready.exists && ready.isEnabled }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [connected], timeout: 20), .completed, app.debugDescription)
        let selected = app.staticTexts["verification-session-id"]
        reveal(selected, in: app)
        XCTAssertEqual(selected.label, sessionID)
        expect(tag, in: app, towardBottom: true)
        expect("设备测试答复已完成", in: app, towardBottom: true)
        ui.capture("The Home Screen widget opened the persisted DSH session and transcript")
    }

    private func startSession(in app: XCUIApplication) -> String {
        app.launch()
        let connect = app.buttons["创建会话"]
        XCTAssertTrue(connect.waitForExistence(timeout: 12), app.debugDescription)
        connect.tap()
        XCTAssertTrue(app.buttons["新建会话"].waitForExistence(timeout: 30), app.debugDescription)
        let selected = app.staticTexts["verification-session-id"]
        reveal(selected, in: app)
        XCTAssertNotNil(UUID(uuidString: selected.label))
        return selected.label
    }

    private func send(_ text: String, in app: XCUIApplication) {
        let draft = app.descendants(matching: .any).matching(identifier: "verification-message-draft").firstMatch
        reveal(draft, in: app)
        draft.tap()
        draft.typeText(text)
        let send = app.buttons.matching(NSPredicate(format: "label IN %@", ["发送", "排队发送"])).firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 6), app.debugDescription)
        send.tap()
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication, towardBottom: Bool = true) {
        // Keep the gesture inside the form when the message keyboard is still on screen.
        let upper = app.coordinate(withNormalizedOffset: CGVector(dx: 0.82, dy: 0.23))
        let lower = app.coordinate(withNormalizedOffset: CGVector(dx: 0.82, dy: 0.53))
        for _ in 0..<4 {
            if element.exists && element.isHittable { break }
            let start = towardBottom ? lower : upper
            let end = towardBottom ? upper : lower
            start.press(forDuration: 0.03, thenDragTo: end)
        }
        XCTAssertTrue(element.waitForExistence(timeout: 12), app.debugDescription)
    }

    private func expect(_ text: String, in app: XCUIApplication, towardBottom: Bool = false) {
        let result = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        if !result.waitForExistence(timeout: 6) { reveal(result, in: app, towardBottom: towardBottom) }
    }
}
