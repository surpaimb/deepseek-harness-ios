import XCTest

struct SessionControlCenterFixture {
    let test: XCTestCase
    let app: XCUIApplication
    let controlName: String
    let controlID: String
    let searchText: String
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    func installAndTap() {
        XCUIDevice.shared.press(.home)
        openControlCenter(on: springboard)
        test.addTeardownBlock {
            self.dismissControlGallery(on: springboard)
            XCUIDevice.shared.press(.home)
        }
        dismissControlGallery(on: springboard)
        let panel = springboard.otherElements["cc-root-folder-view"].firstMatch
        let icon = panel.icons[controlName].firstMatch
        XCTAssertFalse(icon.exists, "The progress control is already installed on this Control Center page.")
        let add = springboard.buttons["Add a Control"].firstMatch
        if !add.exists {
            let edit = springboard.buttons["Add Controls"].firstMatch
            XCTAssertTrue(edit.waitForExistence(timeout: 6), springboard.debugDescription)
            edit.tap()
        }
        XCTAssertTrue(add.waitForExistence(timeout: 6), springboard.debugDescription)
        add.tap()
        let search = springboard.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 6), springboard.debugDescription)
        search.tap()
        search.typeText(searchText)
        let gallery = springboard.collectionViews["add-sheet-collection-view"].firstMatch
        let result = gallery.icons[controlName].firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 8), springboard.debugDescription)
        capture("Session progress control in the system gallery")
        let frame = result.frame
        springboard.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
        test.addTeardownBlock { self.removeControl(from: springboard, app: app) }
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 8), springboard.debugDescription)
        XCTAssertTrue(icon.waitForExistence(timeout: 8), springboard.debugDescription)
        let done = springboard.buttons["Done"].firstMatch
        if done.exists { done.tap() }
        else if add.exists {
            // The empty header between the add and power buttons exits iOS 26 editing.
            springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.055)).tap()
        }
        XCTAssertTrue(add.waitForNonExistence(timeout: 6), springboard.debugDescription)
        capture("Session progress control installed in Control Center")
        let tile = panel.buttons[controlID].firstMatch
        if tile.exists { tile.tap() }
        else { icon.tap() }

        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 12), springboard.debugDescription)
    }

    private func openControlCenter(on springboard: XCUIApplication) {
        let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.012))
        let center = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.78, dy: 0.63))
        top.press(forDuration: 0.03, thenDragTo: center)
    }

    private func dismissControlGallery(on springboard: XCUIApplication) {
        let gallery = springboard.collectionViews["add-sheet-collection-view"].firstMatch
        guard gallery.exists else { return }
        let grabber = springboard.buttons["Sheet Grabber"].firstMatch
        XCTAssertTrue(grabber.exists, springboard.debugDescription)
        let start = grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let bottom = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.92))
        start.press(forDuration: 0.03, thenDragTo: bottom)
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 6), springboard.debugDescription)
    }

    private func removeControl(from springboard: XCUIApplication, app: XCUIApplication) {
        if app.state == .runningForeground {
            XCUIDevice.shared.press(.home)
            openControlCenter(on: springboard)
        }
        dismissControlGallery(on: springboard)
        let add = springboard.buttons["Add a Control"].firstMatch
        if !add.exists {
            let edit = springboard.buttons["Add Controls"].firstMatch
            XCTAssertTrue(edit.waitForExistence(timeout: 5), springboard.debugDescription)
            edit.tap()
        }
        let panel = springboard.otherElements["cc-root-folder-view"].firstMatch
        let icon = panel.icons[controlName].firstMatch
        let remove = icon.buttons["DeleteButton"].firstMatch
        guard remove.waitForExistence(timeout: 6) else {
            XCTFail("The test control removal button was unavailable.\n\(springboard.debugDescription)")
            return
        }
        remove.tap()
        XCTAssertTrue(icon.waitForNonExistence(timeout: 6), springboard.debugDescription)
        capture("Control Center after removing the session control")
    }

    func capture(_ name: String) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        test.add(screenshot)
    }
}
