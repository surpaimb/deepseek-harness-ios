import XCTest

@MainActor
final class VerificationCanvasReferencesUITests: XCTestCase {
    func testSelectedCanvasLayersReachTheNormalDSHPrompt() throws {
        guard ProcessInfo.processInfo.environment["DSH_VERIFICATION_CANVAS_TEST"] == "1" else {
            throw XCTSkip("Run with the isolated verification canvas fixture.")
        }
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "dev.dshruntime.verification")
        app.launch()
        let images = app.switches["模型支持图片"]
        reveal(images, in: app)
        images.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.5)).tap()
        XCTAssertEqual(images.value as? String, "1")
        let start = app.buttons["创建会话"]
        reveal(start, in: app)
        start.tap()
        XCTAssertTrue(app.buttons["新建会话"].waitForExistence(timeout: 35), app.debugDescription)
        reveal(app.buttons["添加图片"], in: app)

        stageReferences(in: app, separate: false)
        let draftImages = app.descendants(matching: .any)["verification-draft-images"].firstMatch
        XCTAssertTrue(draftImages.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(draftImages.value as? String, "1")
        XCTAssertFalse(transcript("Composite canvas reference verified", in: app).exists)
        send("Verify canvas composed reference", in: app)
        XCTAssertTrue(transcript("Composite canvas reference verified", in: app).waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(app.buttons["运行操作"].waitForNonExistence(timeout: 15), app.debugDescription)

        stageReferences(in: app, separate: true)
        XCTAssertTrue(draftImages.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(draftImages.value as? String, "2")
        send("Verify canvas separate references", in: app)
        XCTAssertTrue(transcript("Two separate canvas references verified", in: app).waitForExistence(timeout: 20), app.debugDescription)
    }

    private func stageReferences(in app: XCUIApplication, separate: Bool) {
        let gallery = app.buttons["工作区图库"]
        XCTAssertTrue(gallery.waitForExistence(timeout: 8), app.debugDescription)
        gallery.tap()
        let images = ["3a568884-0889-47a1-9b03-83136b73b9ab", "c6f75720-7ab0-4356-9384-3263c89145b0",
                      "1cf837ed-bbd5-40c2-820c-54ea421ef896"].map { app.buttons["image-gallery-item-\($0).png"] }
        XCTAssertTrue(images[0].waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["Select images"].tap()
        for image in images { image.tap() }
        app.buttons["image-gallery-compose"].tap()
        let choose = app.buttons["Choose reference layers"]
        XCTAssertTrue(choose.waitForExistence(timeout: 10), app.debugDescription)
        choose.tap()
        let one = app.buttons["Add as one image"]
        let multiple = app.buttons["Add as separate images"]
        XCTAssertFalse(one.isEnabled)
        XCTAssertFalse(multiple.isEnabled)
        app.buttons["image-canvas-layer-0"].tap()
        XCTAssertTrue(one.isEnabled)
        XCTAssertFalse(multiple.isEnabled)
        app.buttons["image-canvas-layer-2"].tap()
        XCTAssertTrue(multiple.isEnabled)
        if !separate {
            let preview = XCTAttachment(screenshot: app.screenshot())
            preview.name = "Only the selected canvas references are visible"
            preview.lifetime = .keepAlways
            add(preview)
        }
        (separate ? multiple : one).tap()
        XCTAssertTrue(app.buttons["Close canvas"].waitForNonExistence(timeout: 10), app.debugDescription)
    }

    private func send(_ text: String, in app: XCUIApplication) {
        let draft = app.descendants(matching: .any)["verification-message-draft"].firstMatch
        reveal(draft, in: app)
        draft.tap()
        draft.typeText(text)
        XCTAssertEqual(draft.value as? String, text)
        app.buttons.matching(NSPredicate(format: "label IN %@", ["发送", "排队发送"])).firstMatch.tap()
    }

    private func transcript(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        if element.waitForExistence(timeout: 6), element.isHittable { return }
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.26))
        let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.57))
        for fromTop in [false, true] {
            for _ in 0..<6 {
                if element.exists && element.isHittable { return }
                (fromTop ? top : bottom).press(forDuration: 0.05, thenDragTo: fromTop ? bottom : top)
            }
        }
        XCTAssertTrue(element.exists && element.isHittable, app.debugDescription, file: file, line: line)
    }
}
