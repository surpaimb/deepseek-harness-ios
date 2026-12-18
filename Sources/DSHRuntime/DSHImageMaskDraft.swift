import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct DSHImagePaintedMask: Sendable {
    static let maximumBytes = 3_999_999
    let workspace: URL
    let sourceDigest: SHA256.Digest
    let png: Data
}

enum DSHImageMaskDraftError: Error, Equatable {
    case emptyMask
    case rasterizationFailed
    case tooLarge
}

struct DSHImageMaskStroke: Sendable {
    enum Mode: Equatable, Sendable { case draw, erase }
    let mode: Mode
    /// Diameter as a fraction of the image's shorter side.
    let diameter: CGFloat
    /// Points in normalized, top-left image coordinates.
    var points: [CGPoint]

    func path(in size: CGSize) -> (path: CGPath, diameter: CGFloat, dot: CGRect?)? {
        guard let start = points.first else { return nil }
        let lineWidth = max(diameter * min(size.width, size.height), 2)
        func scale(_ point: CGPoint) -> CGPoint {
            CGPoint(x: point.x * size.width, y: point.y * size.height)
        }
        let beginning = scale(start)
        let path = CGMutablePath()
        path.move(to: beginning)
        for point in points.dropFirst() { path.addLine(to: scale(point)) }
        let dot = points.count == 1 ? CGRect(x: beginning.x - lineWidth / 2, y: beginning.y - lineWidth / 2,
                                             width: lineWidth, height: lineWidth) : nil
        return (path, lineWidth, dot)
    }
}

struct DSHImageMaskHistory {
    private(set) var strokes: [DSHImageMaskStroke] = []
    private var redoStrokes: [DSHImageMaskStroke] = []
    private var pointCount = 0

    var canUndo: Bool { !strokes.isEmpty }
    var canRedo: Bool { !redoStrokes.isEmpty }
    var remainingPoints: Int { DSHImageMaskDraft.maximumPoints - pointCount }
    var canStartStroke: Bool { strokes.count < DSHImageMaskDraft.maximumStrokes && remainingPoints > 0 }

    mutating func record(_ stroke: DSHImageMaskStroke) {
        guard canStartStroke, !stroke.points.isEmpty, stroke.points.count <= remainingPoints else { return }
        redoStrokes.removeAll()
        append(stroke)
    }

    mutating func undo() {
        guard let stroke = strokes.popLast() else { return }
        pointCount -= stroke.points.count
        redoStrokes.append(stroke)
    }

    mutating func redo() {
        guard let stroke = redoStrokes.popLast() else { return }
        append(stroke)
    }

    mutating func reset() { self = Self() }

    private mutating func append(_ stroke: DSHImageMaskStroke) {
        strokes.append(stroke)
        pointCount += stroke.points.count
    }
}

struct DSHImageMaskDraft: Sendable {
    static let maximumStrokes = 128
    static let maximumPoints = 2_048
    let sourcePath: String
    let preview: CGImage
    let width: Int
    let height: Int
    private let workspace: URL
    private let sourceDigest: SHA256.Digest

    static func load(sourcePath: String, in workspace: DSHWorkspace) async throws -> Self {
        do {
            let bytes = try await workspace.read(sourcePath, maxBytes: GeneratedImage.maximumBytes)
            try Task.checkCancellation()
            let image = try GeneratedImage(bytes)
            guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1_600,
                  ] as CFDictionary) else { throw DSHImageEditingError.invalidSource }
            try Task.checkCancellation()
            return Self(sourcePath: sourcePath, preview: thumbnail, width: image.width, height: image.height,
                        workspace: workspace.rootURL, sourceDigest: SHA256.hash(data: bytes))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DSHImageEditingError.invalidSource
        }
    }

    func selection(for strokes: [DSHImageMaskStroke]) throws -> DSHImageEditSelection {
        try Task.checkCancellation()
        guard strokes.count <= Self.maximumStrokes,
              strokes.reduce(0, { $0 + $1.points.count }) <= Self.maximumPoints else { throw DSHImageMaskDraftError.tooLarge }
        guard strokes.contains(where: { $0.mode == .draw && !$0.points.isEmpty }) else {
            throw DSHImageMaskDraftError.emptyMask
        }
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else {
            throw DSHImageMaskDraftError.rasterizationFailed
        }
        let size = CGSize(width: width, height: height)
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.setStrokeColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for stroke in strokes {
            try Task.checkCancellation()
            guard let shape = stroke.path(in: size) else { continue }
            context.setBlendMode(stroke.mode == .draw ? .clear : .normal)
            if let dot = shape.dot { context.fillEllipse(in: dot) }
            else {
                context.setLineWidth(shape.diameter)
                context.addPath(shape.path)
                context.strokePath()
            }
        }
        let hasSelection = (0..<height).contains { row in
            let alphaRow = pixels.advanced(by: row * context.bytesPerRow + 3)
            return (0..<width).contains { alphaRow[$0 * 4] == 0 }
        }
        guard hasSelection else { throw DSHImageMaskDraftError.emptyMask }
        let output = NSMutableData()
        guard let image = context.makeImage(),
              let encoder = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            throw DSHImageMaskDraftError.rasterizationFailed
        }
        CGImageDestinationAddImage(encoder, image, nil)
        guard CGImageDestinationFinalize(encoder) else { throw DSHImageMaskDraftError.rasterizationFailed }
        guard output.length <= DSHImagePaintedMask.maximumBytes else { throw DSHImageMaskDraftError.tooLarge }
        try Task.checkCancellation()
        return DSHImageEditSelection(sourcePath: sourcePath, paintedMask: .init(workspace: workspace, sourceDigest: sourceDigest,
                                                                              png: output as Data))
    }
}
