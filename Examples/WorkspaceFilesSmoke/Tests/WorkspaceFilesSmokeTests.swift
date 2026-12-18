import UIKit
import XCTest

@MainActor
final class WorkspaceFilesSmokeTests: XCTestCase {
    func testFilesCancellationMultipleImportsAndFolderExport() {
        continueAfterFailure = false
        let searchKey: String?
        if #available(iOS 27, *), UIDevice.current.userInterfaceIdiom == .pad {
            // A unique name excludes stale items from previous provider installs in Files search.
            searchKey = "dsh" + UUID().uuidString.prefix(8).lowercased()
        } else {
            searchKey = nil
        }
        let provider = XCUIApplication(bundleIdentifier: "dev.dshruntime.workspace-files-provider")
        if let searchKey { provider.launchArguments = ["--picker-fixture-key", searchKey] }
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
        openLocalFiles(in: app)
        if let searchKey {
            search(searchKey, in: app)
            tapSearchResult(searchKey + "-in-1", in: app)
            tapSearchResult(searchKey + "-in-2", in: app)
        } else {
            tapFolder("DSH Files Provider", in: app)
            tapFolder("DSH Inbox", in: app)
            let select = app.buttons["Select"].firstMatch
            if select.exists && select.isHittable { select.tap() }
            selectFile("incoming-dsh-1", in: app)
            selectFile("incoming-dsh-2", in: app)
        }
        confirmSelection(in: app)
        wait(for: "Imported synthetic first,synthetic second; errors 0", in: status)

        tap(outbound, in: app)
        selectOutbox(searchKey: searchKey, in: app)
        wait(for: "Exported outgoing-dsh.txt", in: status)

        tap(outbound, in: app)
        selectOutbox(searchKey: searchKey, in: app)
        wait(for: "Export failed outgoing-dsh.txt", in: status)
    }

    private func selectOutbox(searchKey: String?, in app: XCUIApplication) {
        openLocalFiles(in: app)
        if let searchKey {
            let outbox = searchKey + "-outbox"
            search(outbox, in: app)
            tapSearchResult(outbox, in: app)
            // In folder mode the first Open leaves search and navigates to the result.
            confirmSelection(in: app)
            XCTAssertTrue(app.buttons[outbox + ", Actions Menu"].waitForExistence(timeout: 12), app.debugDescription)
        } else {
            tapFolder("DSH Files Provider", in: app)
            tapFolder("DSH Outbox", in: app)
        }
        confirmSelection(in: app)
    }

    private func openLocalFiles(in app: XCUIApplication) {
        let location = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label IN %@", ["On My iPad", "On My iPhone"])).firstMatch
        if !location.waitForExistence(timeout: 4) {
            let browse = app.buttons["Browse"].firstMatch
            if browse.waitForExistence(timeout: 5) { browse.tap() }
        }
        tap(location, in: app)
    }

    private func search(_ term: String, in app: XCUIApplication) {
        let field = app.searchFields.firstMatch
        if !field.isHittable { tap(app.buttons["Search"].firstMatch, in: app) }
        tap(field, in: app)
        field.typeText(term)
        let submit = app.keyboards.buttons["Search"].firstMatch
        if submit.exists && submit.isHittable {
            submit.tap()
        } else {
            let suggestion = app.buttons.matching(
                NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "Name Contains", term)
            ).firstMatch
            if suggestion.waitForExistence(timeout: 4) { suggestion.tap() }
        }
    }

    private func tapSearchResult(_ name: String, in app: XCUIApplication) {
        let predicate = NSPredicate(format: "identifier BEGINSWITH %@ OR label BEGINSWITH %@", name, name)
        let cell = app.collectionViews.cells.matching(predicate).firstMatch
        XCTAssertTrue(cell.waitForExistence(timeout: 14), app.debugDescription)
        let label = cell.staticTexts[name].firstMatch
        if label.isHittable { label.tap() } else { cell.tap() }
    }

    private func confirmSelection(in app: XCUIApplication) {
        let open = app.buttons["Open"].firstMatch
        let enabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true"), object: open
        )
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 10), .completed, app.debugDescription)
        open.tap()
    }

    private func tapFolder(_ name: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let predicate = NSPredicate(format: "identifier BEGINSWITH %@ OR label BEGINSWITH %@", name + ",", name + ",")
        let folder = app.collectionViews["File View"].cells.matching(predicate).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 12), app.debugDescription, file: file, line: line)
        // In Files grid mode the icon opens the folder. The title label has a separate hit area.
        folder.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.26)).tap()
        XCTAssertTrue(app.buttons[name + ", Actions Menu"].waitForExistence(timeout: 8), app.debugDescription, file: file, line: line)
    }

    private func selectFile(_ name: String, in app: XCUIApplication) {
        if UIDevice.current.userInterfaceIdiom == .pad {
            let predicate = NSPredicate(format: "identifier BEGINSWITH %@ OR label BEGINSWITH %@", name, name)
            let cell = app.collectionViews["File View"].cells.matching(predicate).firstMatch
            XCTAssertTrue(cell.waitForExistence(timeout: 12), app.debugDescription)
            let icon = cell.images.firstMatch
            if icon.exists { icon.tap() }
            else { cell.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap() }
        } else {
            let names = [name, name + ".txt"]
            let item = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label IN %@", names)).firstMatch
            tap(item, in: app)
        }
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
