import XCTest

@MainActor
final class VerificationDeepSeekHistoryUITests: XCTestCase {
    func testFilesPreviewSelectionAndOriginalBranchRemainSeparate() throws {
        guard let tag = ProcessInfo.processInfo.environment["DSH_VERIFICATION_DEEPSEEK_TAG"] else {
            throw XCTSkip("Run with the verification DeepSeek history fixture.")
        }
        continueAfterFailure = false
        let provider = XCUIApplication(bundleIdentifier: "dev.dshruntime.workspace-files-provider")
        provider.launch()
        XCTAssertTrue(provider.staticTexts["Synthetic files ready"].waitForExistence(timeout: 12))

        let app = XCUIApplication(bundleIdentifier: "dev.dshruntime.verification")
        app.launch()
        tap(app.buttons["创建会话"], in: app)
        XCTAssertTrue(app.buttons["新建会话"].waitForExistence(timeout: 35), app.debugDescription)
        let originalSession = sessionID(in: app)
        let archive = "dsh-deepseek-\(tag)"

        openImport(in: app)
        chooseArchive(archive, in: app)
        previewBranches(in: app)
        XCTAssertFalse(app.buttons["deepseek-history-import-branches"].isEnabled)
        app.buttons["deepseek-history-close"].tap()
        openLocalTool("会话回收站", in: app)
        XCTAssertTrue(app.staticTexts["暂无已关闭的会话"].waitForExistence(timeout: 12), app.debugDescription)
        app.buttons["关闭会话回收站"].tap()
        XCTAssertEqual(sessionID(in: app), originalSession)

        openImport(in: app)
        chooseArchive(archive, in: app)
        previewBranches(in: app)
        let selected = app.buttons["deepseek-history-branch-branch-proof-5"]
        let importBranches = app.buttons["deepseek-history-import-branches"]
        selected.tap()
        XCTAssertTrue(importBranches.isEnabled)
        selected.tap()
        XCTAssertFalse(importBranches.isEnabled)
        selected.tap()
        record("Selected alternate branch in the system-import workflow")
        tap(importBranches, in: app)
        let alternate = openResult("导入 1 · 已存在 0", in: app)
        XCTAssertTrue(alternate.hasPrefix("deepseek-branch-"))
        XCTAssertNotEqual(alternate, originalSession)
        expect("dsh-branch-proof-selected", in: app)
        XCTAssertFalse(transcript("dsh-branch-proof-unselected", in: app).exists)

        openImport(in: app)
        chooseArchive(archive, in: app)
        previewBranches(in: app)
        selected.tap()
        tap(importBranches, in: app)
        XCTAssertEqual(openResult("导入 0 · 已存在 1", in: app), alternate)

        openImport(in: app)
        chooseArchive(archive, in: app)
        tap(app.buttons["deepseek-history-import-current"], in: app)
        let current = openResult("导入 1 · 已存在 0", in: app)
        XCTAssertTrue(current.hasPrefix("deepseek-"))
        XCTAssertFalse(current.hasPrefix("deepseek-branch-"))
        XCTAssertNotEqual(alternate, current)
        expect("dsh-branch-proof-current", in: app)
        XCTAssertFalse(transcript("dsh-branch-proof-selected", in: app).exists)
        send("Verify DeepSeek branch context", in: app)
        expect("Restored DeepSeek branch: current", in: app)
        XCTAssertTrue(app.buttons["运行操作"].waitForNonExistence(timeout: 15))

        app.terminate()
        app.launch()
        tap(app.buttons["恢复会话"], in: app)
        XCTAssertTrue(app.buttons["新建会话"].waitForExistence(timeout: 35), app.debugDescription)
        XCTAssertEqual(sessionID(in: app), current)
        expect("Restored DeepSeek branch: current", in: app)
        openLocalTool("会话回收站", in: app)
        tap(app.buttons["打开会话 \(alternate)"], in: app)
        XCTAssertEqual(sessionID(in: app), alternate)
        expect("dsh-branch-proof-selected", in: app)
        send("Verify DeepSeek branch context", in: app)
        expect("Restored DeepSeek branch: selected", in: app)
        XCTAssertTrue(app.buttons["运行操作"].waitForNonExistence(timeout: 15))
        record("Embedded DSH continued the selected branch after cold launch")
    }

    private func openLocalTool(_ item: String, in app: XCUIApplication) {
        tap(app.buttons["verification-local-tools"], in: app)
        tap(app.buttons[item], in: app)
    }

    private func openImport(in app: XCUIApplication) {
        openLocalTool("verification-deepseek-history", in: app)
        XCTAssertTrue(app.navigationBars["导入 DeepSeek 历史"].waitForExistence(timeout: 10), app.debugDescription)
    }

    private func chooseArchive(_ name: String, in app: XCUIApplication) {
        tap(app.buttons["deepseek-history-choose-file"], in: app)
        let archive = fileCell(name, in: app)
        if !archive.waitForExistence(timeout: 2) {
            let folder = fileCell("DSH Files Provider", in: app)
            if !folder.exists {
                let location = app.descendants(matching: .any).matching(
                    NSPredicate(format: "label IN %@", ["On My iPad", "On My iPhone"])
                ).firstMatch
                if !location.exists {
                    let browse = app.buttons["Browse"].firstMatch
                    if browse.exists && browse.isHittable { browse.tap() }
                }
                tap(location, in: app)
            }
            XCTAssertTrue(folder.waitForExistence(timeout: 12), app.debugDescription)
            folder.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.26)).tap()
        }
        XCTAssertTrue(archive.waitForExistence(timeout: 12), app.debugDescription)
        archive.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.26)).tap()
        let importCurrent = app.buttons["deepseek-history-import-current"]
        if !importCurrent.waitForExistence(timeout: 2) {
            let confirm = app.buttons["Open"].firstMatch
            if confirm.exists && confirm.isHittable { confirm.tap() }
        }
        XCTAssertTrue(importCurrent.waitForExistence(timeout: 12), app.debugDescription)
    }

    private func fileCell(_ name: String, in app: XCUIApplication) -> XCUIElement {
        app.collectionViews["File View"].cells.matching(
            NSPredicate(format: "identifier BEGINSWITH %@ OR label BEGINSWITH %@", name, name)
        ).firstMatch
    }

    private func previewBranches(in app: XCUIApplication) {
        tap(app.buttons["deepseek-history-preview-branches"], in: app)
        XCTAssertTrue(app.buttons["deepseek-history-branch-branch-proof-5"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.buttons["deepseek-history-branch-branch-proof-9"].exists, app.debugDescription)
    }

    private func openResult(_ summaryLabel: String, in app: XCUIApplication) -> String {
        let summary = app.staticTexts["deepseek-history-import-summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertEqual(summary.label, summaryLabel)
        let results = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "deepseek-history-result-"))
        XCTAssertEqual(results.count, 1, app.debugDescription)
        let row = results.firstMatch
        let id = String(row.identifier.dropFirst("deepseek-history-result-".count))
        row.tap()
        let importer = app.navigationBars["导入 DeepSeek 历史"]
        XCTAssertTrue(importer.waitForNonExistence(timeout: 12), app.debugDescription)
        XCTAssertEqual(sessionID(in: app), id)
        return id
    }

    private func sessionID(in app: XCUIApplication) -> String {
        let id = app.staticTexts["verification-session-id"]
        reveal(id, in: app)
        return id.label
    }

    private func send(_ text: String, in app: XCUIApplication) {
        let draft = app.descendants(matching: .any).matching(identifier: "verification-message-draft").firstMatch
        reveal(draft, in: app)
        draft.tap()
        draft.typeText(text)
        tap(app.buttons.matching(NSPredicate(format: "label IN %@", ["发送", "排队发送"])).firstMatch, in: app)
    }

    private func transcript(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    private func expect(_ text: String, in app: XCUIApplication) {
        let line = transcript(text, in: app)
        if !line.waitForExistence(timeout: 6) { reveal(line, in: app, upward: true) }
    }

    private func tap(_ element: XCUIElement, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 12), app.debugDescription, file: file, line: line)
        element.tap()
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication, upward: Bool = false) {
        if element.waitForExistence(timeout: 2), element.isHittable { return }
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.82, dy: 0.28))
        let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.82, dy: 0.57))
        for scrollUp in [upward, !upward] {
            for _ in 0..<5 {
                if element.exists && element.isHittable { return }
                let start = scrollUp ? top : bottom
                let end = scrollUp ? bottom : top
                start.press(forDuration: 0.03, thenDragTo: end)
            }
        }
        XCTAssertTrue(element.exists && element.isHittable, app.debugDescription)
    }

    private func record(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
