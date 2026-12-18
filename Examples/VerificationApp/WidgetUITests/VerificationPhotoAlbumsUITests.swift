import XCTest

@MainActor
final class VerificationPhotoAlbumsUITests: XCTestCase {
    func testNormalConversationUsesOptInAndPerActionPhotosApproval() throws {
        guard let tag = ProcessInfo.processInfo.environment["DSH_VERIFICATION_PHOTO_TAG"] else {
            throw XCTSkip("Run with the isolated verification Photos fixture.")
        }
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "dev.dshruntime.verification")
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        app.launch()
        let start = app.buttons["创建会话"]
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        start.tap()
        let ready = app.buttons["新建会话"]
        XCTAssertTrue(ready.waitForExistence(timeout: 35), app.debugDescription)

        send("photo-album-absent \(tag)", in: app)
        expect("Photos unavailable \(tag)", in: app)
        let connect = app.buttons["photo-albums-connect"]
        reveal(connect, in: app, upper: true)
        connect.tap()
        let fullAccess = system.buttons.matching(NSPredicate(format: "label IN %@",
            ["Allow Full Access", "Allow Access to All Photos"])).firstMatch
        XCTAssertTrue(fullAccess.waitForExistence(timeout: 10), system.debugDescription)
        capture("System prompt requests Full Photos Access")
        fullAccess.tap()
        let disconnect = app.buttons["photo-albums-disconnect"]
        XCTAssertTrue(disconnect.waitForExistence(timeout: 10), app.debugDescription)

        let approveTool = app.buttons["photo-albums-agent-approve"]
        let denyNative = app.buttons["photo-albums-deny"]
        let approveNative = app.buttons["photo-albums-approve"]
        send("photo-album-create \(tag)", in: app)
        reveal(approveTool, in: app)
        XCTAssertFalse(approveNative.exists)
        approveTool.tap()
        reveal(denyNative, in: app, upper: true)
        capture("Separate host confirmation displays the requested album")
        denyNative.tap()
        expect("Photos confirmation declined", in: app)

        send("photo-album-create \(tag)", in: app)
        reveal(approveTool, in: app)
        approveTool.tap()
        reveal(approveNative, in: app, upper: true)
        approveNative.tap()
        expect("Synthetic Photos album created", in: app)

        send("photo-album-delete \(tag)", in: app)
        reveal(approveTool, in: app)
        approveTool.tap()
        reveal(approveNative, in: app, upper: true)
        approveNative.tap()
        let delete = system.alerts.buttons.matching(NSPredicate(format: "label IN %@", ["Delete Album", "Delete"])).firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 10), system.debugDescription)
        delete.tap()
        expect("Synthetic Photos album deleted", in: app)

        reveal(disconnect, in: app, upper: true)
        disconnect.tap()
        XCTAssertTrue(connect.waitForExistence(timeout: 8), app.debugDescription)
        let lastTag = String(tag.reversed())
        send("photo-album-absent \(lastTag)", in: app)
        expect("Photos unavailable \(lastTag)", in: app)
    }

    private func send(_ text: String, in app: XCUIApplication) {
        let draft = app.descendants(matching: .any).matching(identifier: "verification-message-draft").firstMatch
        reveal(draft, in: app)
        draft.tap()
        draft.typeText(text)
        let send = app.buttons.matching(NSPredicate(format: "label IN %@", ["发送", "排队发送"])).firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 8), app.debugDescription)
        send.tap()
    }

    private func expect(_ text: String, in app: XCUIApplication) {
        let reply = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        if !reply.waitForExistence(timeout: 5) { reveal(reply, in: app, upper: true) }
        XCTAssertTrue(app.buttons["运行操作"].waitForNonExistence(timeout: 12), app.debugDescription)
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication, upper: Bool = false) {
        if element.waitForExistence(timeout: 2), element.isHittable { return }
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.82, dy: 0.28))
        let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.82, dy: 0.57))
        for scrollUp in [upper, !upper] {
            for _ in 0..<5 {
                if element.exists && element.isHittable { return }
                let start = scrollUp ? top : bottom
                let end = scrollUp ? bottom : top
                start.press(forDuration: 0.03, thenDragTo: end)
            }
        }
        XCTAssertTrue(element.exists && element.isHittable, app.debugDescription)
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
