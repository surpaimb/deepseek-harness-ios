import XCTest

@MainActor
final class VerificationShareInboxUITests: XCTestCase {
    func testSystemShareToConversationBotAndGroup() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let endpoint = environment["DSH_VERIFICATION_SHARE_MODEL"],
              let path = environment["DSH_VERIFICATION_SHARE_FILE"] else {
            throw XCTSkip("Run the verification share smoke script with its local fixtures.")
        }
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "dev.dshruntime.verification")
        let token = UUID().uuidString.lowercased().prefix(8)
        let link = "https://example.invalid/verification-share-\(token)"
        let firstBot = "Share A \(token)"
        let secondBot = "Share B \(token)"
        let group = "Share Group \(token)"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-modelProvider", "anthropic-compatible",
                               "-modelName", "share-fixture", "-modelURL", endpoint, "-modelImages", "NO"]
        app.launchEnvironment["DSH_VERIFICATION_SHARE_FIXTURE_URL"] = link
        app.launchEnvironment["DSH_VERIFICATION_SHARE_FIXTURE_FILE"] = path
        app.launch()

        // Saving the system extension alone cannot queue a prompt. Configure the model separately.
        tap(app.buttons["verification-share-fixture"])
        selectExtension(in: app)
        tap(app.buttons["share-inbox-cancel"])
        tap(app.buttons["verification-share-fixture"])
        selectExtension(in: app)
        tap(app.buttons["share-inbox-save"])
        let key = app.secureTextFields["API Key"]
        tap(key)
        key.typeText("dsh-simulator-fixture")
        tap(app.buttons.matching(NSPredicate(format: "label IN %@", ["创建会话", "恢复会话"])).firstMatch)
        let session = app.staticTexts["verification-session-id"]
        let newSession = app.buttons["新建会话"]
        waitUntil(timeout: 60) { newSession.exists && newSession.isEnabled }
        let previous = session.label
        tap(newSession)
        waitUntil(timeout: 15) { session.exists && session.label != previous }
        let initialSession = session.label

        openInbox(in: app)
        openDraft(in: app, expected: link)
        tap(app.buttons["verification-share-deliver"])
        let message = app.descendants(matching: .any).matching(identifier: "verification-message-draft").firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 8))
        XCTAssertEqual(message.value as? String, link)
        XCTAssertEqual(session.label, initialSession)
        tap(app.buttons["发送"])
        assertReply("Share fixture reply", in: app)

        configureBots(first: firstBot, second: secondBot, group: group, in: app)
        openInbox(in: app)
        openDraft(in: app, expected: link)
        let editable = app.textViews["verification-share-draft"]
        tap(editable)
        editable.typeText(" DirectShareFixture")
        choose("Bot · \(firstBot)", in: app)
        tap(app.buttons["verification-share-deliver"])
        assertReply("Share direct edited reply", in: app)
        let directSession = session.label
        XCTAssertNotEqual(directSession, initialSession)

        openInbox(in: app)
        openDraft(in: app, expected: link)
        choose("\(group) · \(secondBot)", in: app)
        tap(app.buttons["verification-share-deliver"])
        assertReply("Share group reply for \(secondBot)", in: app)
        XCTAssertNotEqual(session.label, directSession)
        XCTAssertNotEqual(session.label, initialSession)

        tap(app.buttons["verification-share-file-fixture"])
        selectExtension(in: app)
        tap(app.buttons["share-inbox-save"])
        openInbox(in: app)
        tap(app.buttons["share-inbox-entry"].firstMatch)
        tap(app.buttons["verification-share-copy-file"])
        tap(app.buttons["verification-share-prepare"])
        let fileDraft = app.textViews["verification-share-draft"]
        XCTAssertTrue(fileDraft.waitForExistence(timeout: 8))
        XCTAssertTrue((fileDraft.value as? String)?.contains(URL(fileURLWithPath: path).lastPathComponent) == true)
    }

    private func configureBots(first: String, second: String, group: String, in app: XCUIApplication) {
        tap(app.buttons["本机工具"])
        tap(app.buttons["本机 Bot"])
        let name = app.textFields["Bot 名称"]
        for bot in [first, second] {
            tap(name)
            name.typeText(bot)
            tap(app.buttons["创建 Bot"])
            XCTAssertTrue(app.buttons[bot].waitForExistence(timeout: 8))
        }
        tap(app.buttons["新建群组"])
        let groupName = app.textFields["群组名称"]
        XCTAssertTrue(groupName.waitForExistence(timeout: 8))
        tap(app.buttons.matching(identifier: first).allElementsBoundByIndex.last { $0.isHittable } ?? app.buttons[first])
        tap(app.buttons.matching(identifier: second).allElementsBoundByIndex.last { $0.isHittable } ?? app.buttons[second])
        tap(groupName)
        groupName.typeText(group)
        tap(app.buttons["创建"])
        XCTAssertTrue(app.buttons[group].waitForExistence(timeout: 8))
        tap(app.buttons["关闭"])
    }

    private func openInbox(in app: XCUIApplication) {
        tap(app.buttons["本机工具"])
        tap(app.buttons["分享收件箱"])
    }

    private func openDraft(in app: XCUIApplication, expected: String) {
        tap(app.buttons["share-inbox-entry"].firstMatch)
        tap(app.buttons["verification-share-select-link"])
        tap(app.buttons["verification-share-prepare"])
        let draft = app.textViews["verification-share-draft"]
        XCTAssertTrue(draft.waitForExistence(timeout: 8))
        XCTAssertEqual(draft.value as? String, expected)
    }

    private func choose(_ title: String, in app: XCUIApplication) {
        tap(app.descendants(matching: .any).matching(identifier: "verification-share-destination").firstMatch)
        tap(app.buttons[title])
    }

    private func assertReply(_ reply: String, in app: XCUIApplication) {
        let result = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", reply)).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 30))
    }

    private func selectExtension(in app: XCUIApplication) {
        let activities = app.collectionViews["activityCollectionView"]
        let shareLabels = NSPredicate(format: "label IN %@", ["DSH Share", "DSH Verification"])
        let share = activities.cells.matching(shareLabels).firstMatch
        if share.waitForExistence(timeout: 3), share.isHittable { share.tap(); return }
        let more = activities.cells.matching(NSPredicate(format: "label IN %@", ["More", "More Apps"])).firstMatch
        if !more.isHittable, activities.isHittable { activities.swipeLeft() }
        tap(more)
        tap(app.staticTexts.matching(shareLabels).firstMatch)
    }

    private func tap(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), element.debugDescription)
        element.tap()
    }

    private func waitUntil(timeout: TimeInterval, _ condition: @escaping () -> Bool, file: StaticString = #filePath,
                           line: UInt = #line) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: timeout), .completed, file: file, line: line)
    }
}
