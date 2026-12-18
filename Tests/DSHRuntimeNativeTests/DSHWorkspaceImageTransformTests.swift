import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import DSHRuntime

final class DSHWorkspaceImageTransformTests: XCTestCase {
    private let red: [UInt8] = [255, 0, 0, 255]
    private let green: [UInt8] = [0, 255, 0, 255]
    private let blue: [UInt8] = [0, 0, 255, 255]
    private let clear: [UInt8] = [0, 0, 0, 0]
    private let yellow: [UInt8] = [255, 255, 0, 255]
    private let magenta: [UInt8] = [255, 0, 255, 255]
    private let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private let rgba = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)

    func testCropUsesDisplayedTopLeftCoordinatesAndPreservesTransparentPixels() throws {
        typealias Crop = DSHWorkspaceImageTransform.Crop
        XCTAssertNil(Crop(left: .nan, top: 0, right: 1, bottom: 1))
        XCTAssertNil(Crop(left: -0.001, top: 0, right: 1, bottom: 1))
        XCTAssertNil(Crop(left: 0, top: 0.5, right: 1, bottom: 0.5))
        XCTAssertNil(Crop(left: 0.5, top: 0, right: 0.4, bottom: 1))
        let base = DSHWorkspaceImageTransform()
        XCTAssertTrue(base.cropped(to: .fullImage).isIdentity)
        let crop = try XCTUnwrap(Crop(left: 0.5, top: 0.5, right: 1, bottom: 1))
        let transform = base.applying(.rotateRight).applying(.flipHorizontal).cropped(to: crop)
        let cropped = try transform.render(pattern())
        XCTAssertEqual(cropped.width, 2)
        XCTAssertEqual(cropped.height, 1)
        XCTAssertEqual(try pixels(in: cropped), clear + magenta)
        XCTAssertEqual(transform.cropped(to: nil), base.applying(.rotateRight).applying(.flipHorizontal))

        let tiny = try XCTUnwrap(Crop(left: 0.98, top: 0.98, right: 0.9801, bottom: 0.9801))
        let onePixel = try base.cropped(to: tiny).render(pattern())
        XCTAssertEqual(onePixel.width, 1)
        XCTAssertEqual(onePixel.height, 1)
        XCTAssertEqual(try pixels(in: onePixel), magenta)
    }

    func testSubsequentGeometryKeepsTheSelectedSourcePixels() throws {
        let source = try pattern()
        let region = try XCTUnwrap(DSHWorkspaceImageTransform.Crop(left: 0.15, top: 0.39, right: 0.49, bottom: 0.91))
        let base = DSHWorkspaceImageTransform()
        let selection = base.cropped(to: region)
        let expected = try base.applying(.flipHorizontal).applying(.rotateRight).render(selection.render(source))
        let composited = selection.applying(.flipHorizontal).applying(.rotateRight)
        let result = try composited.render(source)
        XCTAssertEqual(result.width, 2)
        XCTAssertEqual(result.height, 1)
        XCTAssertEqual(try pixels(in: result), try pixels(in: expected))
        XCTAssertEqual(composited.applying(.rotateLeft).applying(.flipHorizontal), selection)
    }

    func testRotateAndFlipRenderExpectedPixelsWithoutResampling() throws {
        let original = try pattern()
        let base = DSHWorkspaceImageTransform()
        let cases: [(DSHWorkspaceImageTransform, Int, Int, [[UInt8]])] = [
            (base.applying(.rotateRight), 3, 2, [yellow, blue, red, magenta, clear, green]),
            (base.applying(.rotateLeft), 3, 2, [green, clear, magenta, red, blue, yellow]),
            (base.applying(.flipHorizontal), 2, 3, [green, red, clear, blue, magenta, yellow]),
            (base.applying(.flipVertical), 2, 3, [yellow, magenta, blue, clear, red, green]),
            (base.applying(.flipHorizontal).applying(.rotateRight), 3, 2, [magenta, clear, green, yellow, blue, red]),
            (base.applying(.rotateRight).applying(.flipHorizontal), 3, 2, [red, blue, yellow, green, clear, magenta]),
        ]
        for (transform, width, height, expected) in cases {
            let output = try transform.render(original)
            XCTAssertEqual(output.width, width)
            XCTAssertEqual(output.height, height)
            XCTAssertEqual(try pixels(in: output), expected.flatMap { $0 })
        }
        XCTAssertTrue(base.applying(.flipHorizontal).applying(.flipHorizontal).isIdentity)
        XCTAssertTrue(base.applying(.rotateRight).applying(.rotateLeft).isIdentity)
        XCTAssertEqual(base.applying(.flipHorizontal).applying(.flipVertical), base.applying(.rotateRight).applying(.rotateRight))
    }

    func testSavePNGCreatesDistinctFilesAndRejectsStaleOrCrossWorkspaceSelection() async throws {
        let workspace = try makeWorkspace()
        let other = try makeWorkspace()
        defer {
            try? FileManager.default.removeItem(at: workspace.rootURL)
            try? FileManager.default.removeItem(at: other.rootURL)
        }
        let path = "generated-images/\(UUID().uuidString).png"
        let original = try encoded(pattern(), type: .png)
        try await workspace.createDirectory("generated-images")
        try await workspace.write(original, to: path)
        let gallery = DSHWorkspaceImageGallery(workspace: workspace)
        let before = try await gallery.entries()
        let selected = try XCTUnwrap(before.first)
        let transform = DSHWorkspaceImageTransform().applying(.rotateRight)
        let copy = try await gallery.saveEditedCopy(of: selected, transform: transform)
        let anotherCopy = try await gallery.saveEditedCopy(of: selected, transform: transform)
        let region = try XCTUnwrap(DSHWorkspaceImageTransform.Crop(left: 0, top: 0.5, right: 0.6, bottom: 1))
        let cropCopy = try await gallery.saveEditedCopy(of: selected, transform: transform.cropped(to: region))
        XCTAssertEqual(Set([path, copy, anotherCopy, cropCopy]).count, 4)
        let sourceAfter = try await workspace.read(path)
        XCTAssertEqual(sourceAfter, original)

        let bytes = try await workspace.read(copy)
        let image = try decoded(bytes, as: .png)
        XCTAssertEqual(image.width, 3)
        XCTAssertEqual(image.height, 2)
        XCTAssertEqual(try pixels(in: image), [yellow, blue, red, magenta, clear, green].flatMap { $0 })
        let cropBytes = try await workspace.read(cropCopy)
        let cropped = try decoded(cropBytes, as: .png)
        XCTAssertEqual(cropped.width, 2)
        XCTAssertEqual(cropped.height, 1)
        XCTAssertEqual(try pixels(in: cropped), magenta + clear)

        do {
            _ = try await DSHWorkspaceImageGallery(workspace: other).saveEditedCopy(of: selected, transform: transform)
            XCTFail("Cross-workspace save accepted")
        } catch DSHWorkspaceImageGalleryError.wrongWorkspace {}
        try await workspace.write(original, to: path, replaceExisting: true)
        do {
            _ = try await gallery.saveEditedCopy(of: selected, transform: transform)
            XCTFail("Stale image snapshot was reused")
        } catch DSHWorkspaceImageGalleryError.imageChanged {}
        let final = try await gallery.entries()
        XCTAssertEqual(Set(final.map(\.relativePath)), Set([path, copy, anotherCopy, cropCopy]))
    }

    func testSaveJPEGRespectsEXIFOrientationAndUsesFullResolution() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.rootURL) }
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 1_720, height: 1_220, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: rgb, bitmapInfo: rgba.rawValue))
        canvas.setFillColor(CGColor(red: 0.5, green: 0.2, blue: 0.8, alpha: 1))
        canvas.fill(CGRect(x: 0, y: 0, width: 1_720, height: 1_220))
        let original = try encoded(XCTUnwrap(canvas.makeImage()), type: .jpeg, orientation: 6)
        let path = "generated-images/\(UUID().uuidString).jpg"
        try await workspace.createDirectory("generated-images")
        try await workspace.write(original, to: path)
        let gallery = DSHWorkspaceImageGallery(workspace: workspace)
        let listed = try await gallery.entries()
        let item = try XCTUnwrap(listed.first)
        let preview = try await gallery.preview(for: item)
        XCTAssertEqual(preview.image.height, 1_600)
        XCTAssertLessThan(preview.image.width, preview.image.height)

        let output = try await gallery.saveEditedCopy(of: item, transform: .init().applying(.rotateLeft))
        let saved = try await workspace.read(output)
        let jpeg = try decoded(saved, as: .jpeg)
        XCTAssertTrue(output.hasSuffix(".jpg"))
        XCTAssertEqual(jpeg.width, 1_720)
        XCTAssertEqual(jpeg.height, 1_220)
        let region = try XCTUnwrap(DSHWorkspaceImageTransform.Crop(left: 0.25, top: 0.25, right: 0.75, bottom: 0.75))
        let crop = DSHWorkspaceImageTransform().applying(.rotateLeft).cropped(to: region)
        let cropCopy = try await gallery.saveEditedCopy(of: item, transform: crop)
        let cropped = try decoded(await workspace.read(cropCopy), as: .jpeg)
        XCTAssertEqual(cropped.width, 860)
        XCTAssertEqual(cropped.height, 610)
        let unchanged = try await workspace.read(path)
        XCTAssertEqual(unchanged, original)
    }

    private func makeWorkspace() throws -> DSHWorkspace {
        try DSHWorkspace(id: ".gallery-transform-test-\(UUID().uuidString)")
    }

    private func pattern() throws -> CGImage {
        let bytes = Data([red, green, blue, clear, yellow, magenta].flatMap { $0 })
        let provider = try XCTUnwrap(CGDataProvider(data: bytes as CFData))
        return try XCTUnwrap(CGImage(width: 2, height: 3, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8,
                                     space: rgb, bitmapInfo: rgba, provider: provider, decode: nil,
                                     shouldInterpolate: false, intent: .defaultIntent))
    }

    private func encoded(_ image: CGImage, type: UTType, orientation: Int = 1) throws -> Data {
        let data = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        return data as Data
    }

    private func decoded(_ data: Data, as type: UTType) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, type.identifier)
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private func pixels(in image: CGImage) throws -> [UInt8] {
        let rowBytes = image.width * 4
        let canvas = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                             bytesPerRow: rowBytes, space: rgb, bitmapInfo: rgba.rawValue))
        canvas.setBlendMode(.copy)
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let start = try XCTUnwrap(canvas.data?.assumingMemoryBound(to: UInt8.self))
        return Array(UnsafeBufferPointer(start: start, count: rowBytes * image.height))
    }
}
