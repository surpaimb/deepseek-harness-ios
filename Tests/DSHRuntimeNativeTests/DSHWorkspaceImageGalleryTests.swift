import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import DSHRuntime

final class DSHWorkspaceImageGalleryTests: XCTestCase {
    func testFavoritesPersistAndRemainScopedToTheSelectedImage() async throws {
        let workspace = try makeWorkspace()
        let anotherWorkspace = try makeWorkspace()
        defer {
            try? FileManager.default.removeItem(at: workspace.rootURL)
            try? FileManager.default.removeItem(at: anotherWorkspace.rootURL)
        }
        let path = "generated-images/\(UUID().uuidString).png"
        let png = try imageData(width: 64, height: 48)
        try await workspace.createDirectory("generated-images")
        try await anotherWorkspace.createDirectory("generated-images")
        try await workspace.write(png, to: path)
        try await anotherWorkspace.write(png, to: path)
        let gallery = DSHWorkspaceImageGallery(workspace: workspace)
        let images = try await gallery.entries()
        let item = try XCTUnwrap(images.first)
        try await gallery.setFavorite(true, for: item)
        let reopened = DSHWorkspaceImageGallery(workspace: workspace)
        let saved = try await reopened.favoriteImageIDs(in: reopened.entries())
        XCTAssertEqual(saved, [item.id])
        let other = DSHWorkspaceImageGallery(workspace: anotherWorkspace)
        let isolated = try await other.favoriteImageIDs(in: other.entries())
        XCTAssertTrue(isolated.isEmpty)
        do {
            try await other.setFavorite(true, for: item)
            XCTFail("Cross-workspace favorite was accepted")
        } catch DSHWorkspaceImageGalleryError.wrongWorkspace {}

        try await workspace.write(png, to: path, replaceExisting: true)
        let current = try await reopened.entries()
        let replacement = try XCTUnwrap(current.first)
        let inherited = try await reopened.favoriteImageIDs(in: current)
        XCTAssertTrue(inherited.isEmpty)
        do {
            try await reopened.setFavorite(false, for: item)
            XCTFail("Stale image updated favorite metadata")
        } catch DSHWorkspaceImageGalleryError.imageChanged {}
        try await reopened.setFavorite(true, for: replacement)
        try await gallery.setFavorite(false, for: replacement)
        let cleared = try await reopened.favoriteImageIDs(in: current)
        let unchanged = try await workspace.read(path)
        XCTAssertTrue(cleared.isEmpty)
        XCTAssertEqual(unchanged, png)
    }

    func testImportsNormalizedUserSelectedImageWithoutOverwrite() async throws {
        let workspace = try makeWorkspace()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            try? FileManager.default.removeItem(at: workspace.rootURL)
            try? FileManager.default.removeItem(at: directory)
        }
        let picked = directory.appendingPathComponent("picked.jpg")
        let invalid = directory.appendingPathComponent("invalid.jpg")
        let source = try imageData(width: 94, height: 62, type: .jpeg)
        try source.write(to: picked)
        try Data("invalid".utf8).write(to: invalid)
        let gallery = DSHWorkspaceImageGallery(workspace: workspace)
        let first = try await gallery.importImage(from: picked)
        let second = try await gallery.importImage(from: picked)
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.hasSuffix(".jpg"))
        do {
            _ = try await gallery.importImage(from: invalid)
            XCTFail("Invalid selected image was published")
        } catch DSHImageGenerationError.invalidImage {}
        let entries = try await gallery.entries()
        XCTAssertEqual(Set(entries.map(\.relativePath)), Set([first, second]))
        let item = try XCTUnwrap(entries.first)
        let preview = try await gallery.preview(for: item)
        XCTAssertEqual(preview.image.width, 94)
        XCTAssertEqual(preview.image.height, 62)
        XCTAssertEqual(try Data(contentsOf: picked), source)
    }

    func testDecodeExportBytesAndArchiveAcrossGalleryInstances() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.rootURL) }
        let gallery = DSHWorkspaceImageGallery(workspace: workspace)
        let empty = try await gallery.entries()
        XCTAssertTrue(empty.isEmpty)
        try await workspace.createDirectory("generated-images")
        let data = try imageData(width: 1800, height: 900)
        let name = "\(UUID().uuidString).png"
        try await workspace.write(data, to: "generated-images/\(name)")
        try await workspace.write(data, to: "generated-images/notes.png")
        try await workspace.write(data, to: "\(UUID().uuidString).png")
        let listed = try await gallery.entries()
        XCTAssertEqual(listed.map(\.name), [name])
        let item = try XCTUnwrap(listed.first)
        let thumbnail = try await gallery.thumbnail(for: item)
        XCTAssertEqual(thumbnail.width, 320)
        XCTAssertEqual(thumbnail.height, 160)
        let preview = try await gallery.preview(for: item)
        XCTAssertEqual(preview.image.width, 1600)
        XCTAssertEqual(preview.image.height, 800)
        XCTAssertEqual(preview.originalData, data)
        let archived = try await gallery.archive(item)
        let after = try await DSHWorkspaceImageGallery(workspace: workspace).entries()
        XCTAssertTrue(after.isEmpty)
        let recovered = try await workspace.read(archived)
        XCTAssertEqual(recovered, data)
    }

    func testRejectsWrongWorkspaceTypeMismatchAndStaleSelection() async throws {
        let first = try makeWorkspace()
        let second = try makeWorkspace()
        defer {
            try? FileManager.default.removeItem(at: first.rootURL)
            try? FileManager.default.removeItem(at: second.rootURL)
        }
        try await first.createDirectory("generated-images")
        let valid = try imageData(width: 64, height: 64)
        let path = "generated-images/\(UUID().uuidString).png"
        let falseJPEG = "generated-images/\(UUID().uuidString).jpg"
        try await first.write(valid, to: path)
        try await first.write(valid, to: falseJPEG)
        let gallery = DSHWorkspaceImageGallery(workspace: first)
        let entries = try await gallery.entries()
        let item = try XCTUnwrap(entries.first { $0.relativePath == path })
        let mismatched = try XCTUnwrap(entries.first { $0.relativePath == falseJPEG })
        do {
            _ = try await DSHWorkspaceImageGallery(workspace: second).preview(for: item)
            XCTFail("Cross-workspace preview was accepted")
        } catch DSHWorkspaceImageGalleryError.wrongWorkspace {}
        do {
            _ = try await gallery.preview(for: mismatched)
            XCTFail("PNG with a JPEG extension was accepted")
        } catch DSHWorkspaceImageGalleryError.invalidImage {}
        let replacement = try imageData(width: 84, height: 84)
        try await first.write(replacement, to: path, replaceExisting: true)
        do {
            _ = try await gallery.archive(item)
            XCTFail("A stale confirmation archived a replacement")
        } catch DSHWorkspaceImageGalleryError.imageChanged {}
        let actual = try await first.read(path)
        XCTAssertEqual(actual, replacement)
    }

    func testRejectsSymbolicLinksAndFilesOutsideDecodeBounds() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.rootURL) }
        let gallery = DSHWorkspaceImageGallery(workspace: workspace)
        try await workspace.createDirectory("generated-images")
        let data = try imageData(width: 96, height: 96)
        let name = "\(UUID().uuidString).png"
        try await workspace.write(data, to: "generated-images/\(name)")
        try await workspace.write(data, to: "outside.png")
        let oversized = try imageData(width: 4097, height: 2)
        let largeName = "\(UUID().uuidString).png"
        try await workspace.write(oversized, to: "generated-images/\(largeName)")
        let entries = try await gallery.entries()
        let large = try XCTUnwrap(entries.first { $0.name == largeName })
        do {
            _ = try await gallery.thumbnail(for: large)
            XCTFail("Oversized dimensions were accepted")
        } catch DSHWorkspaceImageGalleryError.invalidImage {}

        let item = try XCTUnwrap(entries.first { $0.name == name })
        let candidate = workspace.rootURL.appendingPathComponent("generated-images/\(name)")
        try FileManager.default.removeItem(at: candidate)
        try FileManager.default.createSymbolicLink(at: candidate, withDestinationURL: workspace.rootURL.appendingPathComponent("outside.png"))
        do {
            _ = try await gallery.preview(for: item)
            XCTFail("A swapped symbolic link was followed")
        } catch DSHWorkspaceError.symbolicLink {}
        do {
            _ = try await gallery.archive(item)
            XCTFail("A symbolic link was archived")
        } catch DSHWorkspaceError.symbolicLink {}
        let outside = try await workspace.read("outside.png")
        XCTAssertEqual(outside, data)
    }

    func testStudioZIPRejectsDuplicatesCrossWorkspaceStaleAndDisguisedSelections() async throws {
        let workspace = try makeWorkspace()
        let otherWorkspace = try makeWorkspace()
        defer {
            try? FileManager.default.removeItem(at: workspace.rootURL)
            try? FileManager.default.removeItem(at: otherWorkspace.rootURL)
        }
        let gallery = DSHWorkspaceImageGallery(workspace: workspace)
        let client = try DSHClient(port: 9, token: "fixture-placeholder")
        try await workspace.createDirectory("generated-images")
        let png = try imageData(width: 64, height: 64)
        let validPath = "generated-images/\(UUID().uuidString).png"
        let fakePath = "generated-images/\(UUID().uuidString).jpg"
        try await workspace.write(png, to: validPath)
        try await workspace.write(png, to: fakePath)
        let entries = try await gallery.entries()
        let valid = try XCTUnwrap(entries.first { $0.relativePath == validPath })
        let fake = try XCTUnwrap(entries.first { $0.relativePath == fakePath })

        do {
            _ = try await gallery.exportStudioZIP([valid, valid], using: client)
            XCTFail("Duplicate selection reached the plug-in")
        } catch DSHReviewedGalleryArchiveError.invalidSelection {}
        do {
            _ = try await DSHWorkspaceImageGallery(workspace: otherWorkspace).exportStudioZIP([valid], using: client)
            XCTFail("The other workspace accepted the gallery item")
        } catch DSHWorkspaceImageGalleryError.wrongWorkspace {}
        do {
            _ = try await gallery.exportStudioZIP([fake], using: client)
            XCTFail("Disguised PNG was accepted as a JPEG")
        } catch DSHWorkspaceImageGalleryError.invalidImage {}
        try await workspace.write(png, to: validPath, replaceExisting: true)
        do {
            _ = try await gallery.exportStudioZIP([valid], using: client)
            XCTFail("A stale selection accepted a replacement with the same bytes")
        } catch DSHWorkspaceImageGalleryError.imageChanged {}
    }

    #if os(macOS)
    func testStudioOperationsRunThroughActualStagedRuntime() async throws {
        guard let bundle = ProcessInfo.processInfo.environment["DSH_TEST_REVIEWED_ENGINE"] else {
            throw XCTSkip("Set DSH_TEST_REVIEWED_ENGINE to an Engine staged with reviewed plug-ins.")
        }
        let workspace = try makeWorkspace()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            try? FileManager.default.removeItem(at: workspace.rootURL)
            try? FileManager.default.removeItem(at: directory)
        }
        let ready = directory.appendingPathComponent("ready.json")
        let bearer = UUID().uuidString
        let runner = Process()
        runner.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        runner.arguments = ["node", URL(fileURLWithPath: bundle).appendingPathComponent("main.mjs").path,
                            ready.path, bearer, directory.appendingPathComponent("runtime").path]
        try runner.run()
        defer { if runner.isRunning { runner.terminate(); runner.waitUntilExit() } }
        var port: Int?
        for _ in 0..<200 where port == nil && runner.isRunning {
            if let data = try? Data(contentsOf: ready),
               let info = try? JSONDecoder().decode([String: DSHValue].self, from: data) {
                port = info["port"]?.integer
            }
            if port == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        }
        let client = try DSHClient(port: XCTUnwrap(port), token: bearer)
        try await client.initialize(workspace: workspace.rootURL, model: .init(provider: "openai-compatible", model: "offline-fixture",
                                                                                baseURL: URL(string: "http://127.0.0.1:9/v1"), apiKey: "synthetic"))
        try await client.changeBundledPlugin("dsh-image-gen", action: .install)
        let catalog = try await client.changeBundledPlugin("dsh-image-gen", action: .enable)
        XCTAssertEqual(catalog.plugins.first { $0.id == "dsh-image-gen" }?.galleryZIPAvailable, true)

        let png = try imageData(width: 36, height: 24, type: .png)
        let jpeg = try imageData(width: 48, height: 30, type: .jpeg)
        try await workspace.createDirectory("generated-images")
        try await workspace.write(png, to: "generated-images/\(UUID().uuidString).png")
        try await workspace.write(jpeg, to: "generated-images/\(UUID().uuidString).jpg")
        let gallery = DSHWorkspaceImageGallery(workspace: workspace)
        let items = try await gallery.entries()
        let zip = try await gallery.exportStudioZIP(items, using: client)
        XCTAssertEqual(zip.imageCount, 2)
        XCTAssertEqual(zip.version, "0.11.4")
        XCTAssertNotNil(zip.data.range(of: png))
        XCTAssertNotNil(zip.data.range(of: jpeg))

        XCTAssertEqual(catalog.plugins.first { $0.id == "dsh-image-gen" }?.canvasSnapshotAvailable, true)
        let screenshot = try DSHImageAttachment(data: png, mediaType: .png)
        let snapshot = DSHImageStudioCanvasSnapshot(nodes: [
            .init(kind: .note, text: "原生选择"), .init(kind: .image, name: "Synthetic image", width: 12.7, height: 20.2),
        ], selectedIndices: [0, 1], selectionImage: screenshot)
        let review = try await client.inspectBundledImageCanvas(snapshot)
        XCTAssertEqual(review.nodeCount, 2)
        XCTAssertEqual(review.selectionCount, 2)
        XCTAssertEqual(review.selectionImage?.width, 36)
        XCTAssertEqual(review.selectionImage?.height, 24)
        XCTAssertEqual(review.selectionImage?.bytes, png.count)
        XCTAssertTrue(review.digest.contains("selected: note \"原生选择\""))
        XCTAssertTrue(review.digest.contains("selected: image 13x20"))

        var canvas = try await gallery.prepareCanvas(from: items)
        let note = try XCTUnwrap(DSHWorkspaceImageCanvas.Layer.note("Selected for local review"))
        canvas.layers.append(note)
        let otherNote = try XCTUnwrap(DSHWorkspaceImageCanvas.Layer.note("Private unselected note"))
        canvas.layers.append(otherNote)
        let selectedLayer = try await client.inspectBundledImageCanvas(canvas.reviewSnapshot(for: note))
        XCTAssertEqual(selectedLayer.nodeCount, 1)
        XCTAssertEqual(selectedLayer.selectionCount, 1)
        XCTAssertEqual(selectedLayer.selectionImage?.width, 512)
        XCTAssertEqual(selectedLayer.selectionImage?.height, 512)
        XCTAssertTrue(selectedLayer.digest.contains("Selected for local review"))
        XCTAssertFalse(selectedLayer.digest.contains("Private unselected note"))

        let empty = try await client.inspectBundledImageCanvas(.init(nodes: []))
        XCTAssertEqual(empty.selectionCount, 0)
        XCTAssertNil(empty.selectionImage)

        XCTAssertEqual(catalog.plugins.first { $0.id == "dsh-image-gen" }?.inspirationAvailable, true)
        let inspiration = try await client.searchBundledImageInspiration(query: "克莱因蓝")
        XCTAssertEqual(inspiration.version, "0.11.4")
        XCTAssertEqual(inspiration.source.author, "yang0")
        XCTAssertEqual(inspiration.source.repository.absoluteString, "https://github.com/yang0/handraw-style")
        XCTAssertEqual(inspiration.source.license, "MIT")
        XCTAssertEqual(inspiration.total, 1)
        XCTAssertEqual(inspiration.hits.first?.id, "c-c-01")
        XCTAssertTrue(inspiration.hits.first?.prompt.contains("克莱因蓝") == true)
        let layouts = try await client.searchBundledImageInspiration(category: "排版 · 信息图", limit: 1)
        XCTAssertEqual(layouts.total, 33)
        XCTAssertEqual(layouts.hits.map(\.id), ["l-ig-001"])
        try await client.call("shutdown")
    }
    #endif

    private func makeWorkspace() throws -> DSHWorkspace {
        try DSHWorkspace(id: ".gallery-test-\(UUID().uuidString)")
    }

    private func imageData(width: Int, height: Int, type: UTType = .png) throws -> Data {
        let space = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.1, green: 0.3, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let output = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        return data as Data
    }
}
