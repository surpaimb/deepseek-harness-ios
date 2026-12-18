import XCTest

@MainActor
final class VerificationQuickJSPluginCatalogUITests: XCTestCase {
    private struct Fixture: Decodable {
        let pluginID: String
        let linkOrigin: String
        let signingKey: String
        let endpoint: String
        let modelEndpoint: String
    }

    func testSignedPluginUpdatesTheOpenConversation() throws {
        guard let value = ProcessInfo.processInfo.environment["DSH_QUICKJS_CATALOG_UI_FIXTURE"] else {
            throw XCTSkip("Run the QuickJS catalog simulator fixture first.")
        }
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(value.utf8))
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "dev.dshruntime.verification")
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-modelProvider", "anthropic-compatible",
                               "-modelName", "quickjs-catalog-fixture", "-modelURL", fixture.modelEndpoint,
                               "-modelImages", "NO", "-generateWorkspaceImages", "NO",
                               "-dshQuickJSPluginCatalogEndpoint", fixture.endpoint,
                               "-dshQuickJSPluginCatalogKey", fixture.signingKey,
                               "-dshQuickJSPluginCatalogLinkOrigin", fixture.linkOrigin]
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
        let id = fixture.pluginID

        openPluginLibrary(app)
        openCatalog(app)
        selectAge("未填写", in: app)
        tap(app.buttons["quickjs-catalog-refresh"])
        expectRevision(1, in: app)
        let release = app.buttons["quickjs-catalog-review-\(id)"]
        XCTAssertTrue(release.waitForExistence(timeout: 10))
        XCTAssertFalse(release.isEnabled)
        tap(app.buttons["quickjs-catalog-review-corrupt_fixture"])
        expectCatalogError(in: app)
        XCTAssertFalse(app.buttons["local-js-plugin-install"].exists)

        selectAge("13 岁", in: app)
        tap(release)
        reviewAndInstall(source: "print(input.trim());", in: app)
        expectStatus("1.0.0 · 已停用", id: id, in: app)
        enable(id, in: app)
        tap(app.buttons["local-js-plugins-close"])
        send("local-js-run \(id) alpha", in: app)
        tap(app.buttons["仅允许一次"])
        expectText("Script returned local-js-proof-alpha", in: app)

        openPluginLibrary(app)
        openCatalog(app)
        expectRevision(1, in: app)
        tap(app.buttons["quickjs-catalog-refresh"])
        expectRevision(2, in: app)
        tap(release)
        reviewAndInstall(source: "print(input.trim().toUpperCase());", in: app)
        expectStatus("1.0.1 · 已停用", id: id, in: app)
        enable(id, in: app)
        tap(app.buttons["local-js-plugins-close"])
        send("local-js-run \(id) catalogv2", in: app)
        tap(app.buttons["仅允许一次"])
        expectText("Script returned LOCAL-JS-PROOF-CATALOGV2", in: app)
        XCTAssertEqual(session.label, openSession)

        openPluginLibrary(app)
        openCatalog(app)
        expectRevision(2, in: app)
        tap(app.buttons["quickjs-catalog-refresh"])
        expectCatalogError(in: app)
        expectRevision(2, in: app)
        selectAge("未填写", in: app)
        tap(app.navigationBars["JavaScript 目录"].buttons.firstMatch)
        expectStatus("年龄限制", id: id, in: app)
        tap(app.buttons["local-js-plugins-close"])
        send("local-js-disabled \(id) beta", in: app)
        expectText("Disabled script is absent", in: app)
        XCTAssertEqual(session.label, openSession)

        openPluginLibrary(app)
        tap(app.buttons["local-js-plugin-detail-\(id)"])
        XCTAssertFalse(app.buttons["local-js-plugin-edit-\(id)"].exists)
        tap(app.buttons["local-js-plugin-remove-\(id)"])
        tap(app.buttons["local-js-plugin-remove-\(id)-confirm"])
        waitUntil { !app.staticTexts["local-js-plugin-installed-\(id)"].exists }
    }

    private func openPluginLibrary(_ app: XCUIApplication) {
        tap(app.buttons["本机工具"])
        tap(app.buttons["verification-local-js-plugins"])
    }

    private func openCatalog(_ app: XCUIApplication) {
        tap(app.buttons["local-js-plugins-online-catalog"])
    }

    private func selectAge(_ choice: String, in app: XCUIApplication) {
        tap(app.buttons["quickjs-catalog-age"])
        tap(app.buttons[choice])
    }

    private func expectRevision(_ revision: Int, in app: XCUIApplication) {
        let header = app.staticTexts["quickjs-catalog-revision"]
        waitUntil { header.exists && header.label.hasSuffix("· \(revision)") }
    }

    private func expectCatalogError(in app: XCUIApplication) {
        let error = app.descendants(matching: .any).matching(identifier: "quickjs-catalog-error").firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 12))
    }

    private func reviewAndInstall(source: String, in app: XCUIApplication) {
        XCTAssertTrue(app.staticTexts["local-js-plugin-review-source"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["local-js-plugin-review-source"].label, source)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "quickjs-catalog-verified-publisher").firstMatch.exists)
        tap(app.buttons["local-js-plugin-install"])
        tap(app.buttons["local-js-plugin-install-confirm"])
    }

    private func enable(_ id: String, in app: XCUIApplication) {
        tap(app.buttons["local-js-plugin-enable-\(id)"])
        tap(app.buttons["local-js-plugin-enable-\(id)-confirm"])
        expectStatus("已启用", id: id, in: app)
    }

    private func expectStatus(_ status: String, id: String, in app: XCUIApplication) {
        let item = app.staticTexts["local-js-plugin-installed-\(id)"]
        waitUntil { item.exists && item.label.contains(status) }
    }

    private func send(_ text: String, in app: XCUIApplication) {
        let draft = app.descendants(matching: .any).matching(identifier: "verification-message-draft").firstMatch
        tap(draft)
        draft.typeText(text)
        XCTAssertEqual(draft.value as? String, text)
        tap(app.buttons["发送"])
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
