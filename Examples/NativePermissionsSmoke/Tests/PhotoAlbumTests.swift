import XCTest

@MainActor
final class PhotoAlbumTests: XCTestCase {
    func testSystemPhotoAccessAndAlbumLifecycle() throws {
        let variables = ProcessInfo.processInfo.environment
        guard let runID = variables["DSH_PHOTO_RUN_ID"] else { throw XCTSkip("Run the Photos fixture script.") }
        let app = XCUIApplication(bundleIdentifier: "dev.dshruntime.native-permissions-smoke")
        app.launchArguments = ["photoAlbumsGranted", runID]
        for name in ["DSH_PHOTO_ENGINE_PORT", "DSH_PHOTO_ENGINE_TOKEN", "DSH_PHOTO_MODEL_PORT", "DSH_PHOTO_WORKSPACE"] {
            app.launchEnvironment[name] = try XCTUnwrap(variables[name])
        }
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let permissionLabels = ["Allow Full Access", "Allow Access to All Photos"]
        let visibilityLabels = ["Hide", "Hide Photo", "Hide Photos", "Unhide", "Unhide Photo", "Unhide Photos", "Show Photo"]
        let deletionLabels = ["Delete Album", "Delete Photo", "Delete Photos", "Delete"]
        let cancellationLabels = ["Cancel", "Don’t Allow", "Don't Allow"]
        let complete = app.staticTexts["Native capability report written"]
        var granted = false
        var cancelledAssetDeletion = false
        var confirmedDeletionCount = 0
        let deadline = Date().addingTimeInterval(100)
        while Date() < deadline, !complete.exists {
            let allow = springboard.buttons.matching(NSPredicate(format: "label IN %@", permissionLabels)).firstMatch
            if allow.exists {
                attach("Photos authorization")
                allow.tap()
                granted = true
                continue
            }
            let visibility = springboard.alerts.buttons.matching(NSPredicate(format: "label IN %@", visibilityLabels)).firstMatch
            if visibility.exists {
                attach("Confirm synthetic photo visibility change")
                visibility.tap()
                continue
            }
            let remove = springboard.alerts.buttons.matching(NSPredicate(format: "label IN %@", deletionLabels)).firstMatch
            if remove.exists {
                if !cancelledAssetDeletion {
                    let cancel = springboard.alerts.buttons.matching(NSPredicate(format: "label IN %@", cancellationLabels)).firstMatch
                    XCTAssertTrue(cancel.exists, "Missing cancel control for the first synthetic asset deletion.")
                    attach("Cancel synthetic asset deletion")
                    cancel.tap()
                    cancelledAssetDeletion = true
                } else {
                    attach("Confirm synthetic Photos deletion")
                    remove.tap()
                    confirmedDeletionCount += 1
                }
                continue
            }
            if complete.waitForExistence(timeout: 1) { break }
        }
        XCTAssertTrue(granted, "The system never presented full Photos access to the fixture.")
        XCTAssertTrue(cancelledAssetDeletion, "The system never asked to confirm deleting the selected photo.")
        XCTAssertGreaterThan(confirmedDeletionCount, 0, "The selected asset deletion was never confirmed at the system level.")
        XCTAssertTrue(complete.exists, "The album fixture did not write its report.")
    }

    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
