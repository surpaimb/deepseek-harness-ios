import XCTest

@MainActor
final class VerificationConversationShareUITests: XCTestCase {
    func testSelectedSettledTurnsOpenTheSystemImageShareSheet() throws {
        guard ProcessInfo.processInfo.environment["DSH_VERIFICATION_CONVERSATION_SHARE_TEST"] == "1" else {
            throw XCTSkip("Run with the isolated conversation share fixture.")
        }
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "dev.dshruntime.verification")
        app.launch()
        let start = app.buttons["创建会话"]
        reveal(start, in: app)
        start.tap()
        XCTAssertTrue(app.buttons["新建会话"].waitForExistence(timeout: 35), app.debugDescription)

        let synthetic = "SyntheticOnly123456789"
        send("First selected project note. API_KEY=\(synthetic)", in: app)
        send("Second excluded project note.", in: app)
        send("Third selected project note.", in: app)

        let menu = app.buttons["本机工具"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10), app.debugDescription)
        menu.tap()
        let share = app.buttons["分享会话长图"]
        XCTAssertTrue(share.waitForExistence(timeout: 10), app.debugDescription)
        share.tap()

        let first = row("First selected project note", in: app)
        let middle = row("Second excluded project note", in: app)
        let last = row("Third selected project note", in: app)
        XCTAssertTrue(first.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(middle.exists)
        XCTAssertTrue(last.exists)
        XCTAssertFalse(first.label.contains(synthetic))
        let preview = app.buttons["预览分享图片"]
        XCTAssertFalse(preview.isEnabled)
        first.tap()
        last.tap()
        preview.tap()
        XCTAssertTrue(app.images["conversation-share-preview"].waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "已遮盖 1 处")).firstMatch.exists)
        capture("Selected turns with one synthetic credential masked", in: app)

        app.buttons["分享会话图片"].tap()
        let activity = app.otherElements["ActivityListView"].firstMatch
        XCTAssertTrue(activity.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertTrue(activity.cells["Save Image"].firstMatch.exists, app.debugDescription)
        capture("System image share sheet", in: app)
    }

    private func row(_ prefix: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.containing(NSPredicate(format: "label CONTAINS %@", prefix)).firstMatch
    }

    private func send(_ text: String, in app: XCUIApplication) {
        let draft = app.textFields["verification-message-draft"]
        reveal(draft, in: app)
        draft.tap()
        draft.typeText(text)
        XCTAssertEqual(draft.value as? String, text)
        app.buttons["发送"].tap()
        let transcript = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "\(text)\n设备测试答复已完成")).firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 20), app.debugDescription)
    }

    private func capture(_ name: String, in app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        if element.waitForExistence(timeout: 6), element.isHittable { return }
        let lower = app.coordinate(withNormalizedOffset: CGVector(dx: 0.82, dy: 0.58))
        let upper = app.coordinate(withNormalizedOffset: CGVector(dx: 0.82, dy: 0.26))
        for _ in 0..<6 {
            if element.exists && element.isHittable { return }
            lower.press(forDuration: 0.05, thenDragTo: upper)
        }
        XCTAssertTrue(element.exists && element.isHittable, app.debugDescription)
    }
}
