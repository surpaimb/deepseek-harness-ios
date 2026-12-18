import Foundation
import ImageIO
import UniformTypeIdentifiers

/// An image selected by the host for a single DSH prompt.
public struct DSHImageAttachment: Sendable {
    public static let maximumPromptCount = 4
    public static let maximumPromptBytes = 6 * 1024 * 1024

    public enum MediaType: String, Sendable {
        case png = "image/png"
        case jpeg = "image/jpeg"
    }

    public enum ValidationError: Error {
        case unsupportedImage
        case imageTooLarge
        case batchTooLarge
    }

    public let data: Data
    public let mediaType: MediaType
    public let name: String?

    public init(data: Data, mediaType: MediaType, name: String? = nil) throws {
        guard !data.isEmpty else { throw ValidationError.unsupportedImage }
        guard data.count <= 2 * 1024 * 1024 else { throw ValidationError.imageTooLarge }
        self.data = data
        self.mediaType = mediaType
        self.name = name
    }

    /// Re-encode a user-selected still image with its display orientation and without source metadata.
    public init(selectedImage data: Data, name: String? = nil) throws {
        guard data.count <= 32 * 1024 * 1024 else { throw ValidationError.imageTooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let sourceType = CGImageSourceGetType(source),
              let type = UTType(sourceType as String), type.conforms(to: .image),
              CGImageSourceGetCount(source) == 1 else { throw ValidationError.unsupportedImage }

        for edge in [1536, 1024, 768, 512] {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: edge
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                throw ValidationError.unsupportedImage
            }
            let hasAlpha = [CGImageAlphaInfo.first, .last, .premultipliedFirst, .premultipliedLast].contains(image.alphaInfo)
            let format: MediaType = hasAlpha ? .png : .jpeg
            let output = NSMutableData()
            let identifier = hasAlpha ? UTType.png.identifier : UTType.jpeg.identifier
            guard let destination = CGImageDestinationCreateWithData(output, identifier as CFString, 1, nil) else {
                throw ValidationError.unsupportedImage
            }
            let properties: [CFString: Any] = hasAlpha ? [:] : [kCGImageDestinationLossyCompressionQuality: 0.86]
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw ValidationError.unsupportedImage }
            if output.length <= 2 * 1024 * 1024 {
                try self.init(data: output as Data, mediaType: format, name: name)
                return
            }
        }
        throw ValidationError.imageTooLarge
    }

    /// A standard ACP v1 prompt image block.
    public var acpContent: DSHValue {
        .object([
            "type": .string("image"),
            "data": .string(data.base64EncodedString()),
            "mimeType": .string(mediaType.rawValue)
        ])
    }

    public static func validatePromptBatch(_ images: [Self]) throws {
        guard images.count <= maximumPromptCount, images.reduce(0, { $0 + $1.data.count }) <= maximumPromptBytes else {
            throw ValidationError.batchTooLarge
        }
    }

    fileprivate var sdkContent: DSHValue {
        guard let name, case var .object(block) = acpContent else { return acpContent }
        block["name"] = .string(name)
        return .object(block)
    }
}

public extension DSHClient {
    /// Submits text and selected images to a model configured to accept image input.
    @discardableResult
    func prompt(_ text: String, images: [DSHImageAttachment], sessionID: String) async throws -> DSHValue {
        try DSHImageAttachment.validatePromptBatch(images)
        let textBlocks: [DSHValue] = text.isEmpty ? [] : [.object(["type": .string("text"), "text": .string(text)])]
        return try await call("session/prompt", params: [
            "sessionId": .string(sessionID),
            "contentBlocks": .array(textBlocks + images.map(\.sdkContent))
        ])
    }
}
