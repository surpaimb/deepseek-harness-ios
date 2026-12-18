import XCTest

@MainActor
final class MiniAppShortcutsSmokeTests: XCTestCase {
    func testSystemDiscoversMiniAppShortcut() {
        continueAfterFailure = false
        let shortcuts = openCollection()
        XCTAssertTrue(miniAppButton(in: shortcuts).waitForExistence(timeout: 15), shortcuts.debugDescription)
    }

    func testSystemConversationShortcutControl() {
        continueAfterFailure = false
        let host = XCUIApplication(bundleIdentifier: "dev.dshruntime.verification")
        if host.state != .notRunning { host.terminate() }
        let shortcuts = openCollection()
        tap(shortcuts.otherElements["Conversations"].buttons["bubble.left.and.bubble.right"].firstMatch, in: shortcuts)
        XCTAssertFalse(shortcuts.alerts["Unable to run App Shortcut"].waitForExistence(timeout: 3), shortcuts.debugDescription)
        XCTAssertTrue(host.wait(for: .runningForeground, timeout: 15), shortcuts.debugDescription)
    }

    func testSystemRunsIndependentShortcutControl() {
        continueAfterFailure = false
        let control = XCUIApplication(bundleIdentifier: "dev.dshruntime.shortcut-control")
        control.launch()
        XCTAssertTrue(control.staticTexts["Control ready"].waitForExistence(timeout: 10))
        control.terminate()

        let shortcuts = openCollection(named: "DSH Shortcut Control")
        tap(shortcuts.otherElements["Run Control"].buttons["bolt.circle"].firstMatch, in: shortcuts)
        XCTAssertFalse(shortcuts.alerts["Unable to run App Shortcut"].waitForExistence(timeout: 3), shortcuts.debugDescription)
        XCTAssertTrue(control.wait(for: .runningForeground, timeout: 15), shortcuts.debugDescription)
        XCTAssertTrue(control.staticTexts["System intent executed"].waitForExistence(timeout: 10), control.debugDescription)
    }

    func testSystemShortcutsOpensOfflineMiniApp() throws {
        let name = try XCTUnwrap(ProcessInfo.processInfo.environment["DSH_MINI_APP_SHORTCUT_NAME"])
        continueAfterFailure = false
        let host = XCUIApplication(bundleIdentifier: "dev.dshruntime.verification")
        if host.state != .notRunning { host.terminate() }

        let shortcuts = openCollection()
        let namedTile = shortcuts.otherElements[name].buttons["square.grid.2x2"].firstMatch
        tap(namedTile, in: shortcuts)
        XCTAssertFalse(shortcuts.alerts["Unable to run App Shortcut"].waitForExistence(timeout: 3), shortcuts.debugDescription)

        let confirm = shortcuts.alerts.buttons["Open"].firstMatch
        if confirm.exists && confirm.isHittable { confirm.tap() }
        XCTAssertTrue(host.wait(for: .runningForeground, timeout: 20), shortcuts.debugDescription)
        XCTAssertTrue(host.navigationBars[name].waitForExistence(timeout: 15), host.debugDescription)
        XCTAssertTrue(host.webViews.staticTexts[name].waitForExistence(timeout: 15), host.debugDescription)
    }

    private func openCollection(named appName: String = "DSH Verification") -> XCUIApplication {
        let shortcuts = XCUIApplication(bundleIdentifier: "com.apple.shortcuts")
        shortcuts.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        shortcuts.launch()

        if shortcuts.staticTexts["What’s New in Shortcuts"].exists {
            tap(shortcuts.buttons["Continue"].firstMatch, in: shortcuts)
        }
        let hostCollection = shortcuts.staticTexts[appName].firstMatch
        if !shortcuts.navigationBars[appName].exists {
            if !hostCollection.exists {
                let collections = shortcuts.navigationBars.buttons["Shortcuts"].firstMatch
                if collections.waitForExistence(timeout: 5), collections.isHittable { collections.tap() }
            }
            tap(hostCollection, in: shortcuts)
        }
        return shortcuts
    }

    private func miniAppButton(in shortcuts: XCUIApplication) -> XCUIElement {
        shortcuts.otherElements["Open Mini App"].buttons["square.grid.2x2"].firstMatch
    }

    private func tap(_ control: XCUIElement, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(control.waitForExistence(timeout: 15), app.debugDescription, file: file, line: line)
        control.tap()
    }
}
