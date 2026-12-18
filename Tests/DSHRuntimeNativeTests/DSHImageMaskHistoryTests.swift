import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import DSHRuntime

final class DSHImageMaskHistoryTests: XCTestCase {
    func testUndoRedoRasterizesOnlyAppliedPaintAndEraserGestures() async throws {
        let workspace = try DSHWorkspace(id: ".mask-history-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: workspace.rootURL) }
        let image = try sourceImage()
        let path = "source.png"
        try await workspace.write(image, to: path)
        let draft = try await DSHImageMaskDraft.load(sourcePath: path, in: workspace)
        let paint = DSHImageMaskStroke(mode: .draw, diameter: 0.18, points: [.init(x: 0.2, y: 0.4), .init(x: 0.8, y: 0.4)])
        let erase = DSHImageMaskStroke(mode: .erase, diameter: 0.18, points: [.init(x: 0.5, y: 0.4)])
        let replacement = DSHImageMaskStroke(mode: .draw, diameter: 0.18, points: [.init(x: 0.5, y: 0.8)])
        var history = DSHImageMaskHistory()

        history.record(paint)
        let painted = try mask(from: draft, history: history)
        let paintedAlpha = try alphaBytes(painted.png)
        XCTAssertEqual(paintedAlpha[25 * 96 + 48], 0)

        history.record(erase)
        let erased = try mask(from: draft, history: history)
        let erasedAlpha = try alphaBytes(erased.png)
        XCTAssertEqual(erasedAlpha[25 * 96 + 48], 255)
        XCTAssertEqual(erasedAlpha[25 * 96 + 25], 0)

        history.undo()
        XCTAssertEqual(try alphaBytes(mask(from: draft, history: history).png), paintedAlpha)
        history.undo()
        XCTAssertFalse(history.canUndo)
        XCTAssertTrue(history.canRedo)
        XCTAssertThrowsError(try draft.selection(for: history.strokes)) { XCTAssertEqual($0 as? DSHImageMaskDraftError, .emptyMask) }
        history.redo()
        XCTAssertEqual(try alphaBytes(mask(from: draft, history: history).png), paintedAlpha)
        history.redo()
        XCTAssertEqual(try alphaBytes(mask(from: draft, history: history).png), erasedAlpha)

        history.undo()
        history.record(replacement)
        XCTAssertFalse(history.canRedo)
        let revised = try mask(from: draft, history: history)
        let revisedAlpha = try alphaBytes(revised.png)
        XCTAssertEqual(revisedAlpha[25 * 96 + 48], 0)
        XCTAssertEqual(revisedAlpha[51 * 96 + 48], 0)
        XCTAssertEqual(revised.sourceDigest, SHA256.hash(data: image))
        XCTAssertEqual(revised.workspace, workspace.rootURL)
        let intact = try await workspace.read(path)
        XCTAssertEqual(intact, image)
    }

    func testHistoryBoundsAndReset() {
        var history = DSHImageMaskHistory()
        let maximum = DSHImageMaskDraft.maximumPoints
        let point = CGPoint(x: 0.5, y: 0.5)
        let single = DSHImageMaskStroke(mode: .draw, diameter: 0.12, points: [point])
        let maximumStroke = DSHImageMaskStroke(mode: .draw, diameter: 0.12, points: Array(repeating: point, count: maximum))
        history.record(maximumStroke)
        history.record(single)
        XCTAssertEqual(history.strokes.count, 1)
        XCTAssertEqual(history.remainingPoints, 0)
        history.undo()
        XCTAssertEqual(history.remainingPoints, maximum)
        history.redo()
        XCTAssertEqual(history.remainingPoints, 0)
        history.undo()
        history.reset()
        XCTAssertFalse(history.canUndo)
        XCTAssertFalse(history.canRedo)
        for _ in 0...DSHImageMaskDraft.maximumStrokes { history.record(single) }
        XCTAssertEqual(history.strokes.count, DSHImageMaskDraft.maximumStrokes)
        XCTAssertFalse(history.canStartStroke)
        history.undo()
        XCTAssertTrue(history.canStartStroke)
        history.redo()
        XCTAssertFalse(history.canStartStroke)
    }

    private func mask(from draft: DSHImageMaskDraft, history: DSHImageMaskHistory) throws -> DSHImagePaintedMask {
        try XCTUnwrap(draft.selection(for: history.strokes).paintedMask)
    }

    private func sourceImage() throws -> Data {
        let context = try canvas(width: 96, height: 64)
        context.setFillColor(CGColor(red: 1, green: 0.5, blue: 0.25, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 96, height: 64))
        let image = try XCTUnwrap(context.makeImage())
        let png = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        return png as Data
    }

    private func alphaBytes(_ png: Data) throws -> [UInt8] {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 96)
        XCTAssertEqual(image.height, 64)
        let context = try canvas(width: image.width, height: image.height)
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt8.self))
        return (0..<image.height).flatMap { row in
            (0..<image.width).map { bytes[row * context.bytesPerRow + $0 * 4 + 3] }
        }
    }

    private func canvas(width: Int, height: Int) throws -> CGContext {
        let bitmap = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        return try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                       bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmap))
    }
}
