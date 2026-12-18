import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct DSHImageStudioCanvasNode: Sendable {
    public enum Kind: String, Sendable {
        case image, draw, text, note, geo, arrow, frame, other
    }

    public let kind: Kind
    public let name: String?
    public let text: String?
    public let width: Double?
    public let height: Double?

    public init(kind: Kind, name: String? = nil, text: String? = nil, width: Double? = nil, height: Double? = nil) {
        self.kind = kind
        self.name = name
        self.text = text
        self.width = width
        self.height = height
    }

    fileprivate func parameters() throws -> DSHValue {
        guard (name?.utf16.count ?? 0) <= 256, (text?.utf16.count ?? 0) <= 200,
              (0...1_000_000).contains(width ?? 0), (0...1_000_000).contains(height ?? 0) else {
            throw DSHImageStudioCanvasError.invalidSnapshot
        }
        var values: [String: DSHValue] = ["kind": .string(kind.rawValue)]
        if let name { values["name"] = .string(name) }
        if let text { values["text"] = .string(text) }
        if let width { values["width"] = .number(width) }
        if let height { values["height"] = .number(height) }
        return .object(values)
    }
}

public struct DSHImageStudioCanvasSnapshot: Sendable {
    public let nodes: [DSHImageStudioCanvasNode]
    public let selectedIndices: [Int]
    public let selectionImage: DSHImageAttachment?

    public init(nodes: [DSHImageStudioCanvasNode], selectedIndices: [Int] = [], selectionImage: DSHImageAttachment? = nil) {
        self.nodes = nodes
        self.selectedIndices = selectedIndices
        self.selectionImage = selectionImage
    }
}

public struct DSHImageStudioCanvasReview: Decodable, Equatable, Sendable {
    /// A content identifier for this one review. The host still owns the screenshot bytes.
    public struct SelectionImage: Decodable, Equatable, Sendable {
        public let attachmentId: String
        public let mediaType: String
        public let bytes: Int
        public let width: Int
        public let height: Int
    }

    public let id: String
    public let version: String
    public let schemaVersion: Int
    public let digest: String
    public let nodeCount: Int
    public let selectionCount: Int
    public let selectionImage: SelectionImage?
}

public enum DSHImageStudioCanvasError: LocalizedError, Sendable, Equatable {
    case invalidSnapshot, invalidScreenshot

    public var errorDescription: String? {
        switch self {
        case .invalidSnapshot: return "Choose up to 16 of the 48 supported canvas shapes."
        case .invalidScreenshot: return "Use a still PNG or JPEG screenshot with a longest edge of up to 2048 pixels."
        }
    }
}

public extension DSHClient {
    /// Reviews explicitly supplied shapes and a selection screenshot locally through the original Image Studio canvas.
    func inspectBundledImageCanvas(_ snapshot: DSHImageStudioCanvasSnapshot) async throws -> DSHImageStudioCanvasReview {
        guard snapshot.nodes.count <= 48, snapshot.selectedIndices.count <= 16,
              Set(snapshot.selectedIndices).count == snapshot.selectedIndices.count,
              snapshot.selectedIndices.allSatisfy(snapshot.nodes.indices.contains),
              snapshot.selectionImage == nil || !snapshot.selectedIndices.isEmpty else {
            throw DSHImageStudioCanvasError.invalidSnapshot
        }
        try Task.checkCancellation()
        var payload: [String: DSHValue] = [
            "nodes": .array(try snapshot.nodes.map { try $0.parameters() }),
            "selectedIndices": .array(snapshot.selectedIndices.map(DSHValue.integer)),
        ]
        var expected: DSHImageStudioCanvasReview.SelectionImage?
        if let image = snapshot.selectionImage {
            let (width, height) = try image.canvasDimensions()
            expected = .init(attachmentId: SHA256.hash(data: image.data).map { String(format: "%02x", $0) }.joined(),
                             mediaType: image.mediaType.rawValue, bytes: image.data.count, width: width, height: height)
            payload["image"] = .object(["mediaType": .string(image.mediaType.rawValue), "base64": .string(image.data.base64EncodedString()),
                                        "width": .integer(width), "height": .integer(height)])
        }
        try Task.checkCancellation()
        let result = try await call("plugins/image-canvas", params: ["id": .string("dsh-image-gen"), "snapshot": .object(payload)])
        let review = try JSONDecoder().decode(DSHImageStudioCanvasReview.self, from: JSONEncoder().encode(result))
        guard review.id == "dsh-image-gen", review.schemaVersion == 1, review.nodeCount == snapshot.nodes.count,
              review.selectionCount == snapshot.selectedIndices.count, review.selectionImage == expected else {
            throw DSHTransportError.unexpectedResponse
        }
        return review
    }
}

private extension DSHImageAttachment {
    func canvasDimensions() throws -> (Int, Int) {
        let type = mediaType == .png ? UTType.png : UTType.jpeg
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetStatus(source) == .statusComplete, CGImageSourceGetType(source) as String? == type.identifier,
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let size = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = size[kCGImagePropertyPixelWidth] as? Int, (1...2048).contains(width),
              let height = size[kCGImagePropertyPixelHeight] as? Int, (1...2048).contains(height) else {
            throw DSHImageStudioCanvasError.invalidScreenshot
        }
        return (width, height)
    }
}
