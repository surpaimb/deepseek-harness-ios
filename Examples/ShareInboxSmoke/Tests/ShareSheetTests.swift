import XCTest

final class ShareSheetTests: XCTestCase {
    @MainActor
    func testSystemShareExtensionSavesLinkAndOpensEditableDraft() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let link = "https://example.invalid/\(UUID().uuidString)"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["DSH_SHARE_FIXTURE_URL"] = link
        app.launch()

        let share = app.buttons["Share test link"]
        let drafts = app.buttons.matching(identifier: "Draft from Shared Link.txt")
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        let initialDrafts = drafts.count
        share.tap()
        showInboxExtension(in: app)

        let cancel = app.buttons["share-inbox-cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 8))
        cancel.tap()
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        app.buttons["Refresh inbox"].tap()
        XCTAssertEqual(drafts.count, initialDrafts)

        share.tap()
        showInboxExtension(in: app)
        let save = app.buttons["share-inbox-save"]
        XCTAssertTrue(save.waitForExistence(timeout: 8))
        save.tap()
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        app.buttons["Refresh inbox"].tap()

        let compose = drafts.firstMatch
        XCTAssertTrue(compose.waitForExistence(timeout: 10))
        compose.tap()
        let text = app.textViews["Draft prompt"]
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        XCTAssertEqual(text.value as? String, link)
    }

    @MainActor
    private func showInboxExtension(in app: XCUIApplication) {
        let activities = app.collectionViews["activityCollectionView"]
        let inbox = activities.cells.matching(NSPredicate(format: "label == %@", "DSH Inbox")).firstMatch
        if inbox.waitForExistence(timeout: 3), inbox.isHittable {
            inbox.tap()
            return
        }
        let more = activities.cells.matching(NSPredicate(format: "label IN %@", ["More", "More Apps"])).firstMatch
        if !more.isHittable, activities.isHittable {
            activities.swipeLeft()
        }
        XCTAssertTrue(more.waitForExistence(timeout: 6), app.debugDescription)
        more.tap()
        let option = app.tables.staticTexts["DSH Inbox"].firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 6), app.debugDescription)
        option.tap()
    }
}
