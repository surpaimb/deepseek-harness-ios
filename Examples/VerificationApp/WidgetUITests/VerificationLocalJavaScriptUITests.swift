import XCTest

@MainActor
final class VerificationLocalJavaScriptUITests: XCTestCase {
    func testLocalPluginUpdatesTheOpenConversation() throws {
        guard let endpoint = ProcessInfo.processInfo.environment["DSH_VERIFICATION_LOCAL_JS_MODEL"] else {
            throw XCTSkip("Run the local JavaScript verification script with its loopback model.")
        }
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "dev.dshruntime.verification")
        let id = "fixture_\(UUID().uuidString.lowercased().prefix(8))"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-modelProvider", "anthropic-compatible",
                               "-modelName", "local-js-fixture", "-modelURL", endpoint, "-modelImages", "NO",
                               "-generateWorkspaceImages", "NO"]
        app.launch()
        let key = app.secureTextFields["API Key"]
        tap(key)
        key.typeText("dsh-simulator-fixture")
        tap(app.buttons.matching(NSPredicate(format: "label IN %@", ["创建会话", "恢复会话"])).firstMatch)
        let session = app.staticTexts["verification-session-id"]
        let newSession = app.buttons["新建会话"]
        waitUntil(timeout: 60) { newSession.exists && newSession.isEnabled }
        let previous = session.label
        tap(newSession)
        waitUntil { session.exists && session.label != previous }
        let openSession = session.label

        tap(app.buttons["本机工具"])
        tap(app.buttons["工作区文件"])
        XCTAssertTrue(app.buttons["dsh.workspace.files.import"].waitForExistence(timeout: 8))
        tap(app.buttons["关闭"])

        openPlugins(in: app)
        tap(app.buttons["local-js-plugins-new"])
        enter(id, in: app.textFields["local-js-plugin-id"])
        let description = app.descendants(matching: .any).matching(identifier: "local-js-plugin-description").firstMatch
        enter("Echo the approved text", in: description)
        reviewAndInstall(in: app)
        expectStatus("停用", id: id, in: app)
        enable(id: id, in: app)
        tap(app.buttons["local-js-plugins-close"])

        send("local-js-run \(id) alpha", in: app)
        let approvalInput = app.staticTexts["local-js-plugin-approval-input"]
        XCTAssertTrue(approvalInput.waitForExistence(timeout: 20))
        XCTAssertTrue(approvalInput.label.contains("local-js-proof-alpha"))
        tap(app.buttons["拒绝"])
        expectText("Local JavaScript was denied", in: app)
        send("local-js-run \(id) alpha", in: app)
        tap(app.buttons["仅允许一次"])
        expectText("Script returned local-js-proof-alpha", in: app)

        openPlugins(in: app)
        tap(app.buttons["local-js-plugin-detail-\(id)"])
        tap(app.buttons["local-js-plugin-edit-\(id)"])
        let version = app.textFields["local-js-plugin-version"]
        tap(version)
        version.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5) + "1.0.1")
        reviewAndInstall(in: app)
        expectStatus("1.0.1", id: id, in: app)
        expectStatus("停用", id: id, in: app)
        enable(id: id, in: app)
        tap(app.buttons["local-js-plugins-close"])

        send("local-js-run \(id) beta", in: app)
        tap(app.buttons["仅允许一次"])
        expectText("Script returned local-js-proof-beta", in: app)
        XCTAssertEqual(session.label, openSession)

        openPlugins(in: app)
        tap(app.buttons["local-js-plugin-disable-\(id)"])
        expectStatus("停用", id: id, in: app)
        tap(app.buttons["local-js-plugins-close"])
        send("local-js-disabled \(id) beta", in: app)
        expectText("Disabled script is absent", in: app)
        XCTAssertEqual(session.label, openSession)

        openPlugins(in: app)
        tap(app.buttons["local-js-plugin-detail-\(id)"])
        tap(app.buttons["local-js-plugin-remove-\(id)"])
        tap(app.buttons["local-js-plugin-remove-\(id)-confirm"])
        waitUntil { !app.staticTexts["local-js-plugin-installed-\(id)"].exists }
    }

    private func openPlugins(in app: XCUIApplication) {
        tap(app.buttons["本机工具"])
        tap(app.buttons["verification-local-js-plugins"])
    }

    private func reviewAndInstall(in app: XCUIApplication) {
        tap(app.buttons["local-js-plugin-preview"])
        XCTAssertTrue(app.staticTexts["local-js-plugin-review-digest"].waitForExistence(timeout: 8))
        tap(app.buttons["local-js-plugin-install"])
        tap(app.buttons["local-js-plugin-install-confirm"])
    }

    private func enable(id: String, in app: XCUIApplication) {
        tap(app.buttons["local-js-plugin-enable-\(id)"])
        tap(app.buttons["local-js-plugin-enable-\(id)-confirm"])
        expectStatus("已启用", id: id, in: app)
    }

    private func expectStatus(_ value: String, id: String, in app: XCUIApplication) {
        let item = app.staticTexts["local-js-plugin-installed-\(id)"]
        waitUntil { item.exists && item.label.contains(value) }
    }

    private func expectText(_ text: String, in app: XCUIApplication) {
        let item = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 25), text)
    }

    private func send(_ text: String, in app: XCUIApplication) {
        let draft = app.descendants(matching: .any).matching(identifier: "verification-message-draft").firstMatch
        enter(text, in: draft)
        XCTAssertEqual(draft.value as? String, text)
        tap(app.buttons["发送"])
    }

    private func enter(_ text: String, in element: XCUIElement) {
        tap(element)
        element.typeText(text)
    }

    private func tap(_ element: XCUIElement) {
        waitUntil { element.exists && element.isEnabled }
        element.tap()
    }

    private func waitUntil(timeout: TimeInterval = 12, _ condition: @escaping () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: timeout), .completed, file: file, line: line)
    }
}
