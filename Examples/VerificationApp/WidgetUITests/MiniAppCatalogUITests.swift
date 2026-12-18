import XCTest

final class MiniAppCatalogUITests: XCTestCase {
    func testCatalogFromStudioInstallsAndOpens() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let endpoint = environment["DSH_MINI_APP_UI_ENDPOINT"], let key = environment["DSH_MINI_APP_UI_KEY"] else {
            throw XCTSkip("The catalog UI script provides a signed fixture.")
        }
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "dev.dshruntime.verification")
        app.launchArguments = ["-dshMiniAppCatalogEndpoint", endpoint, "-dshMiniAppCatalogKey", key,
                               "-dshMiniAppCatalogLinkOrigin", "https://mini-apps.example"]
        app.launch()
        tap(app.buttons["本机工具"])
        tap(app.buttons["小应用"])
        tap(app.buttons["mini-app-catalog-open"])
        tap(app.buttons["刷新目录"])

        let install = app.buttons["安装 Catalog Counter"]
        XCTAssertTrue(install.waitForExistence(timeout: 12))
        XCTAssertFalse(install.isEnabled)
        let age = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "年龄")).firstMatch
        tap(age)
        tap(app.buttons["13 岁"])
        tap(install)
        tap(app.buttons["安装"])
        tap(app.buttons["打开 Catalog Counter"])

        XCTAssertTrue(app.webViews.firstMatch.staticTexts["Catalog version 1"].waitForExistence(timeout: 12))
        tap(app.buttons["关闭 Mini App"])
        let remove = app.buttons["移除 Catalog Counter"]
        tap(remove)
        tap(app.buttons["移除"])
        XCTAssertTrue(install.waitForExistence(timeout: 8))
    }

    private func tap(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 10))
        element.tap()
    }
}
