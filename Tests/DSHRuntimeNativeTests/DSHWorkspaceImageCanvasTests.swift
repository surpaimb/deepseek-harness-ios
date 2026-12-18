import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import DSHRuntime

final class DSHWorkspaceImageCanvasTests: XCTestCase {
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private let rgba = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

    func testComposesTopLeftCoordinatesBackToFrontAndRendersOnlyTheSelectedLayer() throws {
        let red = try imageSource(red: 1, blue: 0)
        let blue = try imageSource(red: 0, blue: 1)
        var canvas = DSHWorkspaceImageCanvas(images: [red, blue])
        canvas.layers[0].center = CGPoint(x: 0.25, y: 0.25)
        canvas.layers[1].center = CGPoint(x: 0.5, y: 0.5)
        canvas.layers[0].span = 0.5
        canvas.layers[1].span = 0.5

        let rendered = try canvas.render(edge: 64)
        XCTAssertEqual(try pixel(in: rendered, x: 8, y: 8), [255, 0, 0, 255])
        XCTAssertEqual(try pixel(in: rendered, x: 22, y: 22), [0, 0, 255, 255])
        XCTAssertEqual(try pixel(in: rendered, x: 8, y: 54), [0, 0, 0, 0])

        let selection = try canvas.render(edge: 64, selection: canvas.layers[0].id)
        XCTAssertEqual(try pixel(in: selection, x: 22, y: 22), [255, 0, 0, 255])
        XCTAssertEqual(try pixel(in: selection, x: 40, y: 40), [0, 0, 0, 0])
        XCTAssertThrowsError(try canvas.render(edge: 64, selection: UUID()))
    }

    func testPromptReferencesExcludeUnselectedLayersAndPreserveVisualOrder() throws {
        let red = try imageSource(red: 1, blue: 0)
        let blue = try imageSource(red: 0, blue: 1)
        let purple = try imageSource(red: 1, blue: 1)
        var canvas = DSHWorkspaceImageCanvas(images: [red, blue, purple])
        canvas.layers[0].center = CGPoint(x: 0.18, y: 0.24)
        canvas.layers[1].center = CGPoint(x: 0.50, y: 0.50)
        canvas.layers[2].center = CGPoint(x: 0.76, y: 0.78)
        let selection = Set([canvas.layers[2].id, canvas.layers[0].id])
        let composition = try XCTUnwrap(canvas.promptReferences(for: selection, separate: false).first)
        let rendered = try decodePNG(composition)
        XCTAssertEqual(rendered.width, 1024)
        XCTAssertEqual(try pixel(in: rendered, x: 180, y: 240), [255, 0, 0, 255])
        XCTAssertEqual(try pixel(in: rendered, x: 506, y: 506), [0, 0, 0, 0])
        XCTAssertEqual(try pixel(in: rendered, x: 780, y: 800), [255, 0, 255, 255])

        let separate = try canvas.promptReferences(for: selection, separate: true)
        XCTAssertEqual(separate.map(\.name), ["canvas-layer-1.png", "canvas-layer-2.png"])
        let images = try separate.map(decodePNG)
        XCTAssertTrue(images.allSatisfy { $0.width < 512 && $0.height < 512 })
        XCTAssertEqual(try images.map { try pixel(in: $0, x: $0.width / 2, y: $0.height / 2) },
                       [[255, 0, 0, 255], [255, 0, 255, 255]])
        XCTAssertThrowsError(try canvas.promptReferences(for: [], separate: false))
        XCTAssertThrowsError(try canvas.promptReferences(for: selection.union([UUID()]), separate: true))
        let five = DSHWorkspaceImageCanvas(images: Array(repeating: red, count: 5))
        XCTAssertThrowsError(try five.promptReferences(for: Set(five.layers.map(\.id)), separate: true))
        XCTAssertNoThrow(try five.promptReferences(for: Set(five.layers.map(\.id)), separate: false))
    }

    private func decodePNG(_ attachment: DSHImageAttachment) throws -> CGImage {
        XCTAssertEqual(attachment.mediaType, .png)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(attachment.data as CFData, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    func testNotesAndInkRenderAndPreserveTheirKindForReview() throws {
        let note = try XCTUnwrap(DSHWorkspaceImageCanvas.Layer.note("Local note"))
        let ink = try XCTUnwrap(DSHWorkspaceImageCanvas.Layer.ink([
            CGPoint(x: 0.12, y: 0.15), CGPoint(x: 0.62, y: 0.15),
        ]))
        var canvas = DSHWorkspaceImageCanvas(images: [])
        canvas.layers = [note, ink]
        let output = try canvas.render(edge: 128)
        XCTAssertGreaterThan(try pixel(in: output, x: 64, y: 61)[3], 0)
        XCTAssertGreaterThan(try pixel(in: output, x: 48, y: 19)[3], 0)
        XCTAssertEqual(try pixel(in: output, x: 45, y: 110)[3], 0)
        XCTAssertEqual(note.studioNode.kind, .note)
        XCTAssertEqual(note.studioNode.text, "Local note")
        XCTAssertEqual(ink.studioNode.kind, .draw)
        XCTAssertNil(DSHWorkspaceImageCanvas.Layer.ink([CGPoint(x: -1, y: 0)]))
    }

    func testRevalidatesSourceSelectionAndSavesANewPrivatePNG() async throws {
        let workspace = try DSHWorkspace(id: ".canvas-tests-\(UUID())")
        let other = try DSHWorkspace(id: ".canvas-tests-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: workspace.rootURL)
            try? FileManager.default.removeItem(at: other.rootURL)
        }
        let gallery = DSHWorkspaceImageGallery(workspace: workspace)
        let sourceImage = try GeneratedImage(rendered: solid(red: 1, blue: 0), as: .png)
        let path = try await workspace.saveGeneratedImage(sourceImage)
        let initial = try await gallery.entries()
        let item = try XCTUnwrap(initial.first)

        do {
            _ = try await gallery.prepareCanvas(from: [item, item])
            XCTFail("Duplicate snapshot accepted")
        } catch DSHWorkspaceImageCanvasError.invalidSelection {}
        do {
            _ = try await DSHWorkspaceImageGallery(workspace: other).prepareCanvas(from: [item])
            XCTFail("Cross-workspace snapshot accepted")
        } catch DSHWorkspaceImageGalleryError.wrongWorkspace {}

        let canvas = try await gallery.prepareCanvas(from: [item])
        let copy = try await gallery.saveCanvasCopy(canvas)
        XCTAssertNotEqual(copy, path)
        let entries = try await gallery.entries()
        XCTAssertEqual(Set(entries.map { $0.relativePath }), Set([path, copy]))
        let original = try await workspace.read(path)
        XCTAssertEqual(original, sourceImage.data)
        let output = try XCTUnwrap(entries.first { $0.relativePath == copy })
        let preview = try await gallery.preview(for: output)
        XCTAssertEqual(preview.image.width, 1024)
        XCTAssertEqual(preview.image.height, 1024)

        try await workspace.write(sourceImage.data, to: path, replaceExisting: true)
        do {
            _ = try await gallery.prepareCanvas(from: [item])
            XCTFail("Replaced source accepted")
        } catch DSHWorkspaceImageGalleryError.imageChanged {}
    }

    func testEditableCanvasSurvivesItsSourceAndRejectsAnOutdatedEditor() async throws {
        let id = ".canvas-project-\(UUID())"
        let workspace = try DSHWorkspace(id: id)
        let other = try DSHWorkspace(id: ".canvas-project-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: workspace.rootURL)
            try? FileManager.default.removeItem(at: other.rootURL)
        }
        let gallery = DSHWorkspaceImageGallery(workspace: workspace)
        let reopened = try DSHWorkspaceImageGallery(workspace: DSHWorkspace(id: id))
        let source = try GeneratedImage(rendered: solid(red: 1, blue: 0), as: .png)
        _ = try await workspace.saveGeneratedImage(source)
        let images = try await gallery.entries()
        let item = try XCTUnwrap(images.first)
        var canvas = try await gallery.prepareCanvas(from: [item])
        canvas.layers[0] = canvas.layers[0].moved(by: CGSize(width: -0.15, height: 0)).resized(by: -0.3)
        let note = try XCTUnwrap(DSHWorkspaceImageCanvas.Layer.note("分层项目"))
        let ink = try XCTUnwrap(DSHWorkspaceImageCanvas.Layer.ink([.zero, CGPoint(x: 1, y: 0.9)]))
        canvas.layers.append(contentsOf: [note, ink])
        try await gallery.saveCanvasProject(canvas, title: "  Cover sketch  ")
        _ = try await gallery.archive(item)
        let remaining = try await gallery.entries()
        XCTAssertTrue(remaining.isEmpty)

        let projects = try await reopened.canvasProjects()
        let project = try XCTUnwrap(projects.first)
        XCTAssertEqual(project.title, "Cover sketch")
        var restored = try await reopened.openCanvasProject(project)
        XCTAssertEqual(restored.layers.map { $0.id }, canvas.layers.map { $0.id })
        XCTAssertEqual(restored.layers[0].center, canvas.layers[0].center)
        XCTAssertEqual(restored.layers[0].span, canvas.layers[0].span)
        XCTAssertEqual(restored.layers[1].studioNode.text, "分层项目")
        if case .ink(let points) = restored.layers[2].content {
            XCTAssertEqual(points, [CGPoint(x: -0.5, y: -0.45), CGPoint(x: 0.5, y: 0.45)])
        } else {
            XCTFail("The original ink layer was not restored")
        }
        let before = try GeneratedImage(rendered: canvas.render(), as: .png)
        let after = try GeneratedImage(rendered: restored.render(), as: .png)
        XCTAssertEqual(after.data, before.data)
        do {
            _ = try await DSHWorkspaceImageGallery(workspace: other).openCanvasProject(project)
            XCTFail("A saved canvas could be opened from another workspace")
        } catch DSHWorkspaceImageGalleryError.wrongWorkspace {}

        restored.layers[1].content = .note("Second revision")
        try await reopened.updateCanvasProject(project, with: restored)
        do {
            try await gallery.updateCanvasProject(project, with: canvas)
            XCTFail("An editor with a stale file snapshot overwrote a newer project")
        } catch DSHImageCanvasProjectError.changed {}
        let latestProjects = try await gallery.canvasProjects()
        let latest = try XCTUnwrap(latestProjects.first)
        XCTAssertEqual(latestProjects.count, 1)
        XCTAssertEqual(latest.id, project.id)
        let edited = try await gallery.openCanvasProject(latest)
        XCTAssertEqual(edited.layers[1].studioNode.text, "Second revision")
        try await gallery.archiveCanvasProject(latest)
        let afterArchive = try await reopened.canvasProjects()
        XCTAssertTrue(afterArchive.isEmpty)
        let archives = try await workspace.list(DSHWorkspaceImageCanvasProject.archiveDirectory)
        XCTAssertEqual(archives.count, 1)
    }

    func testSavedCanvasRejectsMalformedGeometryAndUnsupportedVersions() async throws {
        let workspace = try DSHWorkspace(id: ".canvas-project-\(UUID())")
        defer { try? FileManager.default.removeItem(at: workspace.rootURL) }
        let gallery = DSHWorkspaceImageGallery(workspace: workspace)
        let note = try XCTUnwrap(DSHWorkspaceImageCanvas.Layer.note("Visible only in this project"))
        var canvas = DSHWorkspaceImageCanvas(layers: [note])
        try await gallery.saveCanvasProject(canvas, title: "Safe title")

        canvas.layers[0].span = 0
        do {
            try await gallery.saveCanvasProject(canvas, title: "Invalid geometry")
            XCTFail("An empty layer extent was saved")
        } catch DSHImageCanvasProjectError.invalidDocument {}
        do {
            try await gallery.saveCanvasProject(canvas, title: "not/a/title")
            XCTFail("A path was accepted as a document title")
        } catch DSHImageCanvasProjectError.invalidTitle {}

        let results = try await gallery.canvasProjects()
        let project = try XCTUnwrap(results.first)
        let data = try await workspace.read(project.relativePath)
        var document = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        document["version"] = 200
        let unsupported = try PropertyListSerialization.data(fromPropertyList: document, format: .binary, options: 0)
        try await workspace.write(unsupported, to: project.relativePath, replaceExisting: true)
        let unsupportedEntries = try await gallery.canvasProjects()
        do {
            _ = try await gallery.openCanvasProject(XCTUnwrap(unsupportedEntries.first))
            XCTFail("An unrecognized project format was opened")
        } catch DSHImageCanvasProjectError.invalidDocument {}
    }

    private func imageSource(red: CGFloat, blue: CGFloat) throws -> DSHWorkspaceImageCanvas.ImageSource {
        let image = try solid(red: red, blue: blue)
        let data = try GeneratedImage(rendered: image, as: .png).data
        return .init(preview: .init(image: image, originalData: data), mediaType: .png)
    }

    private func solid(red: CGFloat, blue: CGFloat) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: space, bitmapInfo: rgba))
        context.setFillColor(red: red, green: 0, blue: blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        return try XCTUnwrap(context.makeImage())
    }

    private func pixel(in image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        let cropped = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        var values = [UInt8](repeating: 0, count: 4)
        try values.withUnsafeMutableBytes { storage in
            let context = try XCTUnwrap(CGContext(data: storage.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                                bytesPerRow: 4, space: space, bitmapInfo: rgba))
            context.setBlendMode(.copy)
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return values
    }
}
