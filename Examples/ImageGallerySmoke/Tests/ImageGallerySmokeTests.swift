import XCTest

final class ImageGallerySmokeTests: XCTestCase {
    @MainActor
    func testSavedCanvasReopensAfterColdLaunchAndUpdatesItsLayers() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["DSH_GALLERY_FIXTURE_ID"] = UUID().uuidString
        app.launch()

        let original = app.buttons["image-gallery-item-3a568884-0889-47a1-9b03-83136b73b9ab.png"]
        XCTAssertTrue(original.waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["Select images"].tap()
        original.tap()
        app.buttons["image-gallery-compose"].tap()
        XCTAssertTrue(app.buttons["image-canvas-layer-0"].waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["Add canvas note"].tap()
        let note = app.textFields["image-canvas-note"]
        XCTAssertTrue(note.waitForExistence(timeout: 8), app.debugDescription)
        note.tap()
        note.typeText("Before restart")
        app.buttons["Done"].tap()
        app.buttons["image-canvas-save-project"].tap()
        let name = app.textFields["image-canvas-project-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 8), app.debugDescription)
        name.tap()
        name.typeText("Editable cover")
        app.buttons["Save"].tap()

        let library = app.buttons["image-gallery-canvas-library"]
        XCTAssertTrue(library.waitForExistence(timeout: 10), app.debugDescription)
        library.tap()
        let project = app.buttons["image-gallery-canvas-project"]
        XCTAssertTrue(project.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(project.label.contains("Editable cover"))
        app.terminate()
        app.launch()
        XCTAssertTrue(library.waitForExistence(timeout: 10))
        library.tap()
        XCTAssertTrue(project.waitForExistence(timeout: 10), app.debugDescription)
        project.tap()
        XCTAssertTrue(app.buttons["image-canvas-layer-0"].waitForExistence(timeout: 10))
        let noteLayer = app.buttons["image-canvas-layer-1"]
        XCTAssertTrue(noteLayer.exists)
        noteLayer.tap()
        app.buttons["Selected layer options"].tap()
        app.buttons["Edit note"].tap()
        XCTAssertTrue(note.waitForExistence(timeout: 8))
        XCTAssertEqual(note.value as? String, "Before restart")
        note.tap()
        note.typeText(" and edited")
        app.buttons["Done"].tap()
        app.buttons["image-canvas-save-project"].tap()
        XCTAssertTrue(project.waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons.matching(identifier: "image-gallery-canvas-project").count, 1)
        project.tap()
        XCTAssertTrue(noteLayer.waitForExistence(timeout: 10))
        noteLayer.tap()
        app.buttons["Selected layer options"].tap()
        app.buttons["Edit note"].tap()
        XCTAssertTrue(note.waitForExistence(timeout: 8))
        XCTAssertEqual(note.value as? String, "Before restart and edited")
    }

    @MainActor
    func testComposesTwoGalleryImagesWithNoteAndDrawing() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["DSH_GALLERY_FIXTURE_ID"] = UUID().uuidString
        app.launchEnvironment["DSH_GALLERY_TWO_IMAGES"] = "1"
        app.launch()

        let png = app.buttons["image-gallery-item-3a568884-0889-47a1-9b03-83136b73b9ab.png"]
        let jpeg = app.buttons["image-gallery-item-c6f75720-7ab0-4356-9384-3263c89145b0.jpg"]
        XCTAssertTrue(png.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(jpeg.exists, app.debugDescription)
        app.buttons["Select images"].tap()
        png.tap()
        jpeg.tap()
        app.buttons["image-gallery-compose"].tap()
        let stage = app.descendants(matching: .any)["image-canvas-stage"].firstMatch
        let second = app.buttons["image-canvas-layer-1"]
        XCTAssertTrue(second.waitForExistence(timeout: 10), app.debugDescription)
        second.tap()
        let initialPosition = try? XCTUnwrap(stage.value as? String)
        XCTAssertNotNil(initialPosition)
        let start = stage.coordinate(withNormalizedOffset: CGVector(dx: 0.67, dy: 0.56))
        let end = stage.coordinate(withNormalizedOffset: CGVector(dx: 0.58, dy: 0.37))
        start.press(forDuration: 0.05, thenDragTo: end)
        XCTAssertNotEqual(stage.value as? String, initialPosition)

        app.buttons["Add canvas note"].tap()
        let note = app.textFields["image-canvas-note"]
        XCTAssertTrue(note.waitForExistence(timeout: 8), app.debugDescription)
        note.tap()
        note.typeText("Local note")
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["image-canvas-layer-2"].waitForExistence(timeout: 8), app.debugDescription)
        app.buttons["Draw stroke"].tap()
        let penStart = stage.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.72))
        let penEnd = stage.coordinate(withNormalizedOffset: CGVector(dx: 0.67, dy: 0.84))
        penStart.press(forDuration: 0.05, thenDragTo: penEnd)
        let ink = app.buttons["image-canvas-layer-3"]
        XCTAssertTrue(ink.waitForExistence(timeout: 8), app.debugDescription)
        app.buttons["Undo canvas edit"].tap()
        XCTAssertFalse(ink.exists)
        app.buttons["Redo canvas edit"].tap()
        XCTAssertTrue(ink.waitForExistence(timeout: 5), app.debugDescription)

        let composed = XCTAttachment(screenshot: app.screenshot())
        composed.name = "Two gallery images, a note and a pen stroke on the same canvas"
        composed.lifetime = .keepAlways
        add(composed)
        app.buttons["image-canvas-save"].tap()
        XCTAssertTrue(png.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertTrue(jpeg.exists, app.debugDescription)
        let copies = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND identifier != %@ AND identifier != %@",
            "image-gallery-item-", png.identifier, jpeg.identifier))
        XCTAssertTrue(copies.firstMatch.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(copies.count, 1, app.debugDescription)
        copies.firstMatch.tap()
        XCTAssertTrue(app.images["image-gallery-preview"].waitForExistence(timeout: 8), app.debugDescription)
    }

    @MainActor
    func testCropRotatedImageSavesDistinctCopy() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["DSH_GALLERY_FIXTURE_ID"] = UUID().uuidString
        app.launch()

        let originalID = "image-gallery-item-3a568884-0889-47a1-9b03-83136b73b9ab.png"
        let original = app.buttons[originalID]
        XCTAssertTrue(original.waitForExistence(timeout: 10))
        original.tap()
        XCTAssertTrue(app.images["image-gallery-preview"].waitForExistence(timeout: 8))
        app.buttons["image-gallery-local-edit"].tap()
        let preview = app.images["image-gallery-local-preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 8))
        app.buttons["Rotate right"].tap()
        let crop = app.buttons["image-gallery-crop"]
        XCTAssertTrue(crop.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        crop.tap()

        let left = app.descendants(matching: .any)["image-gallery-crop-left"].firstMatch
        XCTAssertTrue(left.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(left.label, "Left crop edge")
        XCTAssertEqual(left.value as? String, "0%")
        let start = left.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.5))
        let end = preview.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: end)
        XCTAssertNotEqual(left.value as? String, "0%")
        let handles = XCTAttachment(screenshot: app.screenshot())
        handles.name = "Crop edge over the rotated image"
        handles.lifetime = .keepAlways
        add(handles)
        crop.tap()
        XCTAssertFalse(left.exists)
        app.buttons["image-gallery-save-copy"].tap()

        let saved = app.alerts["Edited copy saved"]
        XCTAssertTrue(saved.waitForExistence(timeout: 12), app.debugDescription)
        saved.buttons["OK"].tap()
        app.navigationBars["Image"].buttons.firstMatch.tap()
        let copies = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND identifier != %@",
                                                      "image-gallery-item-", originalID))
        XCTAssertTrue(original.waitForExistence(timeout: 8))
        XCTAssertTrue(copies.firstMatch.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(copies.count, 1)
    }

    @MainActor
    func testRotateAndFlipSaveCopyKeepsBothGalleryImages() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["DSH_GALLERY_FIXTURE_ID"] = UUID().uuidString
        app.launch()

        let originalID = "image-gallery-item-3a568884-0889-47a1-9b03-83136b73b9ab.png"
        let original = app.buttons[originalID]
        XCTAssertTrue(original.waitForExistence(timeout: 10), app.debugDescription)
        original.tap()
        XCTAssertTrue(app.images["image-gallery-preview"].waitForExistence(timeout: 8))
        let edit = app.buttons["image-gallery-local-edit"]
        XCTAssertEqual(edit.label, "Rotate or flip a copy")
        edit.tap()

        let preview = app.images["image-gallery-local-preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(preview.label, "Local edit preview")
        let save = app.buttons["image-gallery-save-copy"]
        XCTAssertEqual(save.label, "Save edited copy")
        XCTAssertFalse(save.isEnabled)
        app.buttons["Rotate right"].tap()
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        app.buttons["Flip horizontally"].tap()
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        let edited = XCTAttachment(screenshot: app.screenshot())
        edited.name = "Rotate right and flip horizontally before saving"
        edited.lifetime = .keepAlways
        add(edited)
        save.tap()

        let saved = app.alerts["Edited copy saved"]
        XCTAssertTrue(saved.waitForExistence(timeout: 12), app.debugDescription)
        saved.buttons["OK"].tap()
        app.navigationBars["Image"].buttons.firstMatch.tap()
        let copies = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND identifier != %@",
                                                      "image-gallery-item-", originalID))
        XCTAssertTrue(original.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(copies.firstMatch.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(copies.count, 1)
        copies.firstMatch.tap()
        XCTAssertTrue(app.images["image-gallery-preview"].waitForExistence(timeout: 8))
    }

    @MainActor
    func testFavoritesAndFormatsAfterRestart() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["DSH_GALLERY_FIXTURE_ID"] = UUID().uuidString
        app.launchEnvironment["DSH_GALLERY_TWO_IMAGES"] = "1"
        app.launch()

        let png = app.descendants(matching: .any)["image-gallery-item-3a568884-0889-47a1-9b03-83136b73b9ab.png"].firstMatch
        let jpeg = app.descendants(matching: .any)["image-gallery-item-c6f75720-7ab0-4356-9384-3263c89145b0.jpg"].firstMatch
        let filter = app.buttons["image-gallery-filter"]
        XCTAssertTrue(png.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(jpeg.exists)
        filter.tap()
        app.buttons["JPEG"].tap()
        XCTAssertFalse(png.exists)
        XCTAssertTrue(jpeg.exists)
        jpeg.tap()

        let star = app.buttons["image-gallery-favorite"]
        XCTAssertTrue(star.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.images["image-gallery-preview"].waitForExistence(timeout: 8))
        XCTAssertEqual(star.label, "Add to favorites")
        star.tap()
        XCTAssertTrue(star.wait(for: \.label, toEqual: "Remove from favorites", timeout: 10))

        app.terminate()
        app.launch()
        XCTAssertTrue(filter.waitForExistence(timeout: 10))
        filter.tap()
        app.buttons["PNG"].tap()
        XCTAssertTrue(png.exists)
        XCTAssertFalse(jpeg.exists)
        filter.tap()
        app.buttons["Favorites"].tap()
        XCTAssertTrue(jpeg.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(png.exists)
        jpeg.tap()
        XCTAssertTrue(app.images["image-gallery-preview"].waitForExistence(timeout: 8))
        XCTAssertEqual(star.label, "Remove from favorites")
        star.tap()
        // Removing the visible item dismisses its preview from the filtered navigation list.
        let empty = app.descendants(matching: .any)["image-gallery-empty"].firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(jpeg.exists)
    }

    @MainActor
    func testPaintEraseResetAndApplyMask() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["DSH_GALLERY_FIXTURE_ID"] = UUID().uuidString
        app.launchEnvironment["DSH_GALLERY_MASK_FIXTURE"] = "1"
        app.launch()

        let open = app.buttons["Open mask canvas"]
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        open.tap()
        let surface = app.descendants(matching: .any)["image-mask-surface"].firstMatch
        XCTAssertTrue(surface.waitForExistence(timeout: 10), app.debugDescription)
        let apply = app.buttons["image-mask-apply"]
        let undo = app.buttons["image-mask-undo"]
        let redo = app.buttons["image-mask-redo"]
        XCTAssertEqual(undo.label, "撤销笔画")
        XCTAssertEqual(redo.label, "重做笔画")
        XCTAssertFalse(undo.isEnabled)
        XCTAssertFalse(redo.isEnabled)
        XCTAssertFalse(apply.isEnabled)
        let start = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.20, dy: 0.35))
        let end = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.80, dy: 0.35))
        start.press(forDuration: 0.1, thenDragTo: end)
        XCTAssertTrue(apply.isEnabled)
        XCTAssertTrue(undo.isEnabled)
        XCTAssertFalse(redo.isEnabled)
        app.buttons["image-mask-erase"].tap()
        surface.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Painted mask with an erased center"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        undo.tap()
        XCTAssertTrue(redo.isEnabled)
        let restored = XCTAttachment(screenshot: app.screenshot())
        restored.name = "Mask after undoing the eraser"
        restored.lifetime = .keepAlways
        add(restored)
        undo.tap()
        XCTAssertFalse(apply.isEnabled)
        XCTAssertFalse(undo.isEnabled)
        redo.tap()
        XCTAssertTrue(apply.isEnabled)
        XCTAssertTrue(redo.isEnabled)
        redo.tap()
        XCTAssertFalse(redo.isEnabled)
        undo.tap()
        app.buttons["image-mask-draw"].tap()
        surface.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.65)).tap()
        XCTAssertFalse(redo.isEnabled)

        app.buttons["image-mask-reset"].tap()
        XCTAssertFalse(apply.isEnabled)
        XCTAssertFalse(undo.isEnabled)
        XCTAssertFalse(redo.isEnabled)
        app.buttons["image-mask-draw"].tap()
        start.tap()
        XCTAssertTrue(apply.isEnabled)
        apply.tap()
        XCTAssertTrue(app.staticTexts["Mask applied"].waitForExistence(timeout: 12), app.debugDescription)
    }

    @MainActor
    func testPreviewEditShareAndConfirmedArchive() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["DSH_GALLERY_FIXTURE_ID"] = UUID().uuidString
        app.launch()

        let name = "3a568884-0889-47a1-9b03-83136b73b9ab.png"
        let item = app.descendants(matching: .any)["image-gallery-item-\(name)"].firstMatch
        let preview = app.images["image-gallery-preview"]
        XCTAssertTrue(item.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertTrue(app.buttons["Import image"].exists)
        item.tap()
        XCTAssertTrue(preview.waitForExistence(timeout: 8), app.debugDescription)
        app.buttons["Edit image"].tap()
        XCTAssertEqual(app.staticTexts["gallery-edit-selection"].label, "generated-images/\(name)")

        app.buttons["Share or export image"].tap()
        XCTAssertTrue(app.collectionViews["activityCollectionView"].waitForExistence(timeout: 12), app.debugDescription)
        let close = app.buttons["Close"].firstMatch
        if close.isHittable { close.tap() }
        else { app.collectionViews["activityCollectionView"].swipeDown() }
        let remove = app.buttons["image-gallery-remove"]
        let confirmation = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@",
                                                            "Remove from gallery", "image-gallery-remove")).firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 8), app.debugDescription)
        remove.tap()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 8), app.debugDescription)
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.isHittable { cancel.tap() }
        else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.70)).tap() }
        XCTAssertTrue(preview.exists)
        XCTAssertFalse(confirmation.exists)
        remove.tap()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 8), app.debugDescription)
        confirmation.tap()
        let empty = app.descendants(matching: .any)["image-gallery-empty"].firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 10), app.debugDescription)
        app.terminate()
        app.launch()
        XCTAssertTrue(empty.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(item.exists)
    }
}
