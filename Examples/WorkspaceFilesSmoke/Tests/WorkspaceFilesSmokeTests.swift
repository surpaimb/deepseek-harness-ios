import XCTest

@MainActor
final class WorkspaceFilesSmokeTests: XCTestCase {
    func testFilesCancellationMultipleImportsAndFolderExport() {
        continueAfterFailure = false
        let provider = XCUIApplication(bundleIdentifier: "dev.dshruntime.workspace-files-provider")
        provider.launch()
        XCTAssertTrue(provider.staticTexts["Synthetic files ready"].waitForExistence(timeout: 8), provider.debugDescription)

        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let inbound = app.buttons["dsh.workspace.files.import"]
        let outbound = app.buttons["dsh.workspace.files.export.outgoing-dsh.txt"]
        let status = app.staticTexts["fixture-event"]
        tap(inbound, in: app)
        tap(app.buttons["Cancel"].firstMatch, in: app)
        wait(for: "Cancelled: outgoing-dsh.txt", in: status)

        tap(inbound, in: app)
        openProvider(in: app)
        tapFolder("DSH Inbox", in: app)
        let select = app.buttons["Select"].firstMatch
        if select.exists && select.isHittable { select.tap() }
        tap(item("incoming-dsh-1", in: app), in: app)
        tap(item("incoming-dsh-2", in: app), in: app)
        tap(app.buttons["Open"].firstMatch, in: app)
        wait(for: "Imported synthetic first,synthetic second; errors 0", in: status)

        tap(outbound, in: app)
        selectOutbox(in: app)
        wait(for: "Exported outgoing-dsh.txt", in: status)

        tap(outbound, in: app)
        selectOutbox(in: app)
        wait(for: "Export failed outgoing-dsh.txt", in: status)
    }

    private func selectOutbox(in app: XCUIApplication) {
        openProvider(in: app)
        tapFolder("DSH Outbox", in: app)
        tap(app.buttons["Open"].firstMatch, in: app)
    }

    private func openProvider(in app: XCUIApplication) {
        let location = app.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", ["On My iPad", "On My iPhone"])).firstMatch
        if !location.exists {
            let browse = app.buttons["Browse"].firstMatch
            if browse.exists && browse.isHittable { browse.tap() }
        }
        tap(location, in: app)
        tapFolder("DSH Files Provider", in: app)
    }

    private func tapFolder(_ name: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let predicate = NSPredicate(format: "identifier BEGINSWITH %@ OR label BEGINSWITH %@", name + ",", name + ",")
        let folder = app.collectionViews["File View"].cells.matching(predicate).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 12), app.debugDescription, file: file, line: line)
        // In Files grid mode the icon opens the folder. The title label has a separate hit area.
        folder.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.26)).tap()
        XCTAssertTrue(app.buttons[name + ", Actions Menu"].waitForExistence(timeout: 8), app.debugDescription, file: file, line: line)
    }

    private func item(_ name: String, in app: XCUIApplication) -> XCUIElement {
        let names = [name, name + ".txt"]
        return app.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", names)).firstMatch
    }

    private func tap(_ element: XCUIElement, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 12), app.debugDescription, file: file, line: line)
        element.tap()
    }

    private func wait(for title: String, in element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let predicate = NSPredicate(format: "exists == true AND label == %@", title)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 15), .completed, element.debugDescription, file: file, line: line)
    }
}
