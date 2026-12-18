#if os(iOS) || os(macOS)
import CoreGraphics
import CoreText
import Foundation

enum DSHWorkspaceImageCanvasError: LocalizedError, Equatable {
    case invalidSelection
    case invalidReferenceSelection
    case tooManyReferences

    var errorDescription: String? {
        switch self {
        case .invalidSelection: return "Choose up to eight distinct images totaling 8 MiB or less."
        case .invalidReferenceSelection: return "Choose at least one layer on this canvas."
        case .tooManyReferences: return "Choose up to four layers for separate images."
        }
    }
}

/// A bounded, offline canvas using decoded snapshots from the current workspace gallery.
struct DSHWorkspaceImageCanvas: Sendable {
    static let maximumImages = 8
    static let maximumLayers = 16
    static let maximumStrokePoints = 256
    static let maximumNoteLength = 160

    struct ImageSource: Sendable {
        let preview: DSHWorkspaceImagePreview
        let mediaType: DSHImageAttachment.MediaType
    }

    struct Layer: Identifiable, Sendable {
        enum Content: Sendable {
            case image(ImageSource)
            case note(String)
            case ink([CGPoint])
        }

        let id: UUID
        var content: Content
        var center: CGPoint
        var span: CGFloat

        init(id: UUID = UUID(), content: Content, center: CGPoint, span: CGFloat) {
            self.id = id
            self.content = content
            self.center = center
            self.span = span
        }

        func bounds(edge: CGFloat) -> CGRect {
            let ratio: CGFloat
            switch content {
            case .image(let source):
                ratio = CGFloat(source.preview.image.width) / CGFloat(source.preview.image.height)
            case .note: ratio = 2
            case .ink: ratio = 1
            }
            let size = CGSize(width: edge * span * min(ratio, 1), height: edge * span / max(ratio, 1))
            return CGRect(x: edge * center.x - size.width / 2, y: edge * center.y - size.height / 2,
                          width: size.width, height: size.height)
        }

        func moved(by offset: CGSize) -> Self {
            var copy = self
            copy.center.x = min(1, max(0, center.x + offset.width))
            copy.center.y = min(1, max(0, center.y + offset.height))
            return copy
        }

        func resized(by change: CGFloat) -> Self {
            var copy = self
            copy.span = min(1, max(0.08, span + change))
            return copy
        }

        var studioNode: DSHImageStudioCanvasNode {
            let size = bounds(edge: 1024).size
            switch content {
            case .image: return .init(kind: .image, width: Double(size.width), height: Double(size.height))
            case .note(let text): return .init(kind: .note, text: text, width: Double(size.width), height: Double(size.height))
            case .ink: return .init(kind: .draw, width: Double(size.width), height: Double(size.height))
            }
        }

        static func note(_ value: String) -> Self? {
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.utf16.count <= DSHWorkspaceImageCanvas.maximumNoteLength else { return nil }
            return .init(content: .note(text), center: CGPoint(x: 0.5, y: 0.5), span: 0.5)
        }

        static func ink(_ points: [CGPoint]) -> Self? {
            guard let first = points.first, points.count <= DSHWorkspaceImageCanvas.maximumStrokePoints,
                  points.allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) }) else { return nil }
            let extent = points.reduce((left: first.x, top: first.y, right: first.x, bottom: first.y)) {
                (min($0.left, $1.x), min($0.top, $1.y), max($0.right, $1.x), max($0.bottom, $1.y))
            }
            let center = CGPoint(x: (extent.left + extent.right) / 2, y: (extent.top + extent.bottom) / 2)
            let span = min(1, max(0.08, max(extent.right - extent.left, extent.bottom - extent.top) + 0.02))
            let relative = points.map { CGPoint(x: ($0.x - center.x) / span, y: ($0.y - center.y) / span) }
            return .init(content: .ink(relative), center: center, span: span)
        }
    }

    var layers: [Layer]

    init(layers: [Layer]) {
        self.layers = layers
    }

    init(images: [ImageSource]) {
        let columns = images.count > 1 ? 2 : 1
        let rows = (images.count + columns - 1) / columns
        let span = 0.88 / CGFloat(max(columns, rows))
        layers = images.enumerated().map { index, image in
            let center = CGPoint(x: (CGFloat(index % columns) + 0.5) / CGFloat(columns),
                                 y: (CGFloat(index / columns) + 0.5) / CGFloat(rows))
            return Layer(content: .image(image), center: center, span: span)
        }
    }

    /// Preview, saved copy and opt-in selection review use the same drawing order and coordinates.
    func render(edge: Int = 1024, selection: Layer.ID? = nil) throws -> CGImage {
        try render(edge: edge, selectedLayers: selection.map { [$0] })
    }

    func render(edge: Int, selectedLayers: Set<Layer.ID>?) throws -> CGImage {
        guard (1...1024).contains(edge), (1...Self.maximumLayers).contains(layers.count) else {
            throw DSHWorkspaceImageGalleryError.invalidImage
        }
        let visibleLayers = try selectedLayers.map { try layers(in: $0) } ?? layers
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: edge, height: edge, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                          CGBitmapInfo.byteOrder32Big.rawValue) else {
            throw DSHWorkspaceImageGalleryError.invalidImage
        }
        let dimension = CGFloat(edge)
        for layer in visibleLayers {
            let display = layer.bounds(edge: dimension)
            let box = CGRect(x: display.minX, y: dimension - display.maxY, width: display.width, height: display.height)
            switch layer.content {
            case .image(let source):
                context.interpolationQuality = .high
                context.draw(source.preview.image, in: box)
            case .note(let text):
                Self.drawNote(text, in: box, context: context)
            case .ink(let points):
                Self.drawInk(points, in: box, context: context)
            }
        }
        guard let rendered = context.makeImage() else { throw DSHWorkspaceImageGalleryError.invalidImage }
        return rendered
    }

    private func layers(in selection: Set<Layer.ID>) throws -> [Layer] {
        let result = layers.filter { selection.contains($0.id) }
        guard !selection.isEmpty, result.count == selection.count else {
            throw DSHWorkspaceImageCanvasError.invalidReferenceSelection
        }
        return result
    }

    /// Encode only the explicitly chosen contents as a message draft preview or separate layer references.
    func promptReferences(for selection: Set<Layer.ID>, separate: Bool) throws -> [DSHImageAttachment] {
        if separate {
            let layers = try layers(in: selection)
            guard layers.count <= DSHImageAttachment.maximumPromptCount else {
                throw DSHWorkspaceImageCanvasError.tooManyReferences
            }
            let edge = 512
            let canvas = CGRect(x: 0, y: 0, width: edge, height: edge)
            let references = try layers.enumerated().map { index, layer in
                try Task.checkCancellation()
                let image = try render(edge: edge, selection: layer.id)
                let area = canvas.intersection(layer.bounds(edge: CGFloat(edge)).integral)
                guard let cropped = image.cropping(to: area) else { throw DSHWorkspaceImageGalleryError.invalidImage }
                let data = try GeneratedImage(rendered: cropped, as: .png).data
                return try DSHImageAttachment(data: data, mediaType: .png, name: "canvas-layer-\(index + 1).png")
            }
            try DSHImageAttachment.validatePromptBatch(references)
            return references
        }

        for edge in [1024, 768, 512] {
            try Task.checkCancellation()
            let rendered = try render(edge: edge, selectedLayers: selection)
            let data = try GeneratedImage(rendered: rendered, as: .png).data
            do {
                return [try DSHImageAttachment(data: data, mediaType: .png, name: "canvas-reference.png")]
            } catch DSHImageAttachment.ValidationError.imageTooLarge {
                continue
            }
        }
        throw DSHImageAttachment.ValidationError.imageTooLarge
    }

    func reviewSnapshot(for layer: Layer) throws -> DSHImageStudioCanvasSnapshot {
        let rendered = try render(edge: 512, selection: layer.id)
        let image = try GeneratedImage(rendered: rendered, as: .png)
        let screenshot = try DSHImageAttachment(data: image.data, mediaType: .png)
        return .init(nodes: [layer.studioNode], selectedIndices: [0], selectionImage: screenshot)
    }

    private static func drawNote(_ text: String, in box: CGRect, context: CGContext) {
        let corner = box.height * 0.11
        context.setFillColor(red: 1, green: 0.93, blue: 0.66, alpha: 1)
        context.addPath(CGPath(roundedRect: box, cornerWidth: corner, cornerHeight: corner, transform: nil))
        context.fillPath()
        let color = CGColor(red: 0.12, green: 0.09, blue: 0.05, alpha: 1)
        let font = CTFontCreateWithName("Helvetica Neue" as CFString, box.height * 0.18, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            .init(kCTForegroundColorAttributeName as String): color,
            .init(kCTFontAttributeName as String): font,
        ]
        let inset = box.insetBy(dx: box.height * 0.13, dy: box.height * 0.13)
        let path = CGPath(rect: inset, transform: nil)
        let content = NSAttributedString(string: text, attributes: attributes)
        let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(content as CFAttributedString),
                                            CFRange(location: 0, length: 0), path, nil)
        context.saveGState()
        context.clip(to: inset)
        context.textMatrix = .identity
        CTFrameDraw(frame, context)
        context.restoreGState()
    }

    private static func drawInk(_ points: [CGPoint], in box: CGRect, context: CGContext) {
        guard let first = points.first else { return }
        func position(_ point: CGPoint) -> CGPoint {
            CGPoint(x: box.midX + point.x * box.width, y: box.midY - point.y * box.height)
        }
        let start = position(first)
        let color = CGColor(red: 0.23, green: 0.32, blue: 0.87, alpha: 1)
        let weight = max(1, 0.026 * box.width)
        if points.count == 1 {
            context.setFillColor(color)
            context.fillEllipse(in: CGRect(x: start.x - weight / 2, y: start.y - weight / 2, width: weight, height: weight))
            return
        }
        context.setStrokeColor(color)
        context.setLineWidth(weight)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.beginPath()
        context.move(to: start)
        for point in points.dropFirst() { context.addLine(to: position(point)) }
        context.strokePath()
    }
}
#endif
