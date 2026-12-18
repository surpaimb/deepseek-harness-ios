import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A generated image within the workspace that listed it.
public struct DSHWorkspaceImage: Identifiable, Sendable, Equatable {
    public var id: String { relativePath }
    public var name: String { entry.name }
    public var relativePath: String { "generated-images/\(entry.name)" }
    public var byteCount: Int64 { entry.size ?? 0 }
    public var modifiedAt: Date { entry.modifiedAt }
    public let mediaType: DSHImageAttachment.MediaType

    fileprivate let workspaceURL: URL
    fileprivate let entry: DSHWorkspaceEntry

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.workspaceURL == rhs.workspaceURL && lhs.entry == rhs.entry && lhs.mediaType == rhs.mediaType &&
            lhs.modifiedAt == rhs.modifiedAt && lhs.entry.fileIdentifier == rhs.entry.fileIdentifier
    }
}

public struct DSHWorkspaceImagePreview: Sendable {
    public let image: CGImage
    public let originalData: Data
}

public struct DSHReviewedGalleryArchive: Sendable {
    public let filename: String
    public let data: Data
    public let imageCount: Int
    public let version: String
}

public enum DSHReviewedGalleryArchiveError: LocalizedError, Sendable, Equatable {
    case invalidSelection

    public var errorDescription: String? { "Choose up to 16 gallery images totaling 8 MiB or less." }
}

public enum DSHWorkspaceImageGalleryError: LocalizedError, Sendable, Equatable {
    case wrongWorkspace, invalidImage, imageChanged, editedCopyTooLarge

    public var errorDescription: String? {
        switch self {
        case .wrongWorkspace: return "Select an image from this workspace."
        case .invalidImage: return "This file could not be opened as a supported generated image."
        case .imageChanged: return "The file changed. Refresh the gallery before trying again."
        case .editedCopyTooLarge: return "The edited copy exceeds the gallery’s 8 MiB limit."
        }
    }
}

/// Lists and decodes only the current workspace's generated still images.
public actor DSHWorkspaceImageGallery {
    public static let studioZIPImageLimit = 16
    public static let studioZIPByteLimit = 8 * 1024 * 1024
    private static let directory = "generated-images"
    private static let archiveDirectory = ".generated-images-trash"
    private static let favoritesDirectory = ".generated-images-favorites"
    private static let maximumBytes = GeneratedImage.maximumBytes
    private let workspace: DSHWorkspace

    public init(workspace: DSHWorkspace) { self.workspace = workspace }

    public func entries() async throws -> [DSHWorkspaceImage] {
        let files: [DSHWorkspaceEntry]
        do { files = try await workspace.list(Self.directory) }
        catch DSHWorkspaceError.fileSystem(ENOENT) { return [] }
        return files.compactMap { entry -> DSHWorkspaceImage? in
            guard entry.kind == .file, let size = entry.size, (1...Int64(Self.maximumBytes)).contains(size) else { return nil }
            let name = entry.name as NSString
            guard UUID(uuidString: name.deletingPathExtension) != nil else { return nil }
            let type: DSHImageAttachment.MediaType
            switch name.pathExtension.lowercased() {
            case "png": type = .png
            case "jpg", "jpeg": type = .jpeg
            default: return nil
            }
            return DSHWorkspaceImage(mediaType: type, workspaceURL: workspace.rootURL, entry: entry)
        }.sorted {
            $0.modifiedAt == $1.modifiedAt ? $0.name < $1.name : $0.modifiedAt > $1.modifiedAt
        }
    }

    public func thumbnail(for item: DSHWorkspaceImage) async throws -> CGImage {
        try await decode(item, maximumEdge: 320).image
    }

    public func preview(for item: DSHWorkspaceImage) async throws -> DSHWorkspaceImagePreview {
        try await decode(item, maximumEdge: 1600)
    }

    #if os(iOS) || os(macOS)
    func prepareCanvas(from items: [DSHWorkspaceImage]) async throws -> DSHWorkspaceImageCanvas {
        guard (1...DSHWorkspaceImageCanvas.maximumImages).contains(items.count),
              Set(items.map { $0.id.lowercased() }).count == items.count,
              items.reduce(0, { $0 + $1.byteCount }) <= Int64(DSHImageCanvasFile.maximumImageBytes) else {
            throw DSHWorkspaceImageCanvasError.invalidSelection
        }
        guard items.allSatisfy({ $0.workspaceURL == workspace.rootURL }) else { throw DSHWorkspaceImageGalleryError.wrongWorkspace }
        var images: [DSHWorkspaceImageCanvas.ImageSource] = []
        for item in items {
            try Task.checkCancellation()
            let preview = try await decode(item, maximumEdge: 1024)
            images.append(.init(preview: preview, mediaType: item.mediaType))
        }
        return DSHWorkspaceImageCanvas(images: images)
    }

    @discardableResult
    func saveCanvasCopy(_ canvas: DSHWorkspaceImageCanvas) async throws -> String {
        try Task.checkCancellation()
        let output = try GeneratedImage(rendered: canvas.render(), as: .png)
        try Task.checkCancellation()
        return try await workspace.saveGeneratedImage(output)
    }

    func canvasProjects() async throws -> [DSHWorkspaceImageCanvasProject] {
        let entries: [DSHWorkspaceEntry]
        do { entries = try await workspace.list(DSHWorkspaceImageCanvasProject.directory) }
        catch DSHWorkspaceError.fileSystem(ENOENT) { return [] }
        return entries.compactMap { DSHWorkspaceImageCanvasProject(entry: $0, workspaceURL: workspace.rootURL) }
            .sorted { $0.modifiedAt == $1.modifiedAt ? $0.title < $1.title : $0.modifiedAt > $1.modifiedAt }
    }

    func openCanvasProject(_ project: DSHWorkspaceImageCanvasProject) async throws -> DSHWorkspaceImageCanvas {
        guard project.workspaceURL == workspace.rootURL else { throw DSHWorkspaceImageGalleryError.wrongWorkspace }
        let data: Data
        do {
            data = try await workspace.read(project.relativePath, matching: project.entry, maxBytes: DSHImageCanvasFile.maximumBytes)
        } catch DSHWorkspaceError.fileSystem(ESTALE), DSHWorkspaceError.fileSystem(ENOENT) {
            throw DSHImageCanvasProjectError.changed
        }
        guard let document = try? PropertyListDecoder().decode(DSHImageCanvasFile.self, from: data) else {
            throw DSHImageCanvasProjectError.invalidDocument
        }
        try document.validate()
        let layers = try document.layers.map { layer in
            try Task.checkCancellation()
            let content: DSHWorkspaceImageCanvas.Layer.Content
            switch layer.payload {
            case .note(let text): content = .note(text)
            case .ink(let points): content = .ink(points)
            case .image(let mediaType, let originalData):
                guard let format = DSHImageAttachment.MediaType(rawValue: mediaType) else {
                    throw DSHImageCanvasProjectError.invalidDocument
                }
                let (source, _, _) = try Self.validatedImage(originalData, mediaType: format)
                let image = try Self.thumbnail(source, maximumEdge: 1024)
                content = .image(.init(preview: .init(image: image, originalData: originalData), mediaType: format))
            }
            return DSHWorkspaceImageCanvas.Layer(id: layer.id, content: content, center: layer.center, span: layer.span)
        }
        return DSHWorkspaceImageCanvas(layers: layers)
    }

    func saveCanvasProject(_ canvas: DSHWorkspaceImageCanvas, title: String) async throws {
        let path = try DSHWorkspaceImageCanvasProject.newPath(title: title)
        let data = try Self.encodeCanvasProject(canvas)
        try await workspace.createDirectory(DSHWorkspaceImageCanvasProject.directory)
        try Task.checkCancellation()
        try await workspace.write(data, to: path)
    }

    func updateCanvasProject(_ project: DSHWorkspaceImageCanvasProject, with canvas: DSHWorkspaceImageCanvas) async throws {
        guard project.workspaceURL == workspace.rootURL else { throw DSHWorkspaceImageGalleryError.wrongWorkspace }
        let data = try Self.encodeCanvasProject(canvas)
        try Task.checkCancellation()
        do {
            try await workspace.replaceRegularFile(project.relativePath, matching: project.entry, with: data)
        } catch DSHWorkspaceError.fileSystem(ESTALE), DSHWorkspaceError.fileSystem(ENOENT) {
            throw DSHImageCanvasProjectError.changed
        } catch DSHWorkspaceError.fileSystem(EWOULDBLOCK) {
            throw DSHImageCanvasProjectError.busy
        }
    }

    func archiveCanvasProject(_ project: DSHWorkspaceImageCanvasProject) async throws {
        guard project.workspaceURL == workspace.rootURL else { throw DSHWorkspaceImageGalleryError.wrongWorkspace }
        try await workspace.createDirectory(DSHWorkspaceImageCanvasProject.archiveDirectory)
        let destination = "\(DSHWorkspaceImageCanvasProject.archiveDirectory)/\(UUID().uuidString)-\(project.entry.name)"
        do {
            try await workspace.moveRegularFile(project.relativePath, matching: project.entry, to: destination)
        } catch DSHWorkspaceError.fileSystem(ESTALE), DSHWorkspaceError.fileSystem(ENOENT) {
            throw DSHImageCanvasProjectError.changed
        } catch DSHWorkspaceError.fileSystem(EWOULDBLOCK) {
            throw DSHImageCanvasProjectError.busy
        }
    }

    private static func encodeCanvasProject(_ canvas: DSHWorkspaceImageCanvas) throws -> Data {
        let document = DSHImageCanvasFile(canvas: canvas)
        try document.validate()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(document)
        guard data.count <= DSHImageCanvasFile.maximumBytes else { throw DSHImageCanvasProjectError.invalidDocument }
        return data
    }
    #endif

    /// Renders an offline edit from the original snapshot and writes a distinct gallery file.
    @discardableResult
    public func saveEditedCopy(of item: DSHWorkspaceImage, transform: DSHWorkspaceImageTransform) async throws -> String {
        let source = try await decode(item, maximumEdge: 4096).image
        try Task.checkCancellation()
        let edited = try transform.render(source)
        try Task.checkCancellation()
        let type: UTType = item.mediaType == .png ? .png : .jpeg
        let output: GeneratedImage
        do { output = try GeneratedImage(rendered: edited, as: type, jpegQuality: type == .jpeg ? 0.92 : nil) }
        catch DSHImageGenerationError.responseTooLarge { throw DSHWorkspaceImageGalleryError.editedCopyTooLarge }
        catch DSHImageGenerationError.invalidImage { throw DSHWorkspaceImageGalleryError.invalidImage }
        return try await workspace.saveGeneratedImage(output)
    }

    /// Returns the favorites that still match the supplied workspace image snapshots.
    public func favoriteImageIDs(in items: [DSHWorkspaceImage]) async throws -> Set<String> {
        guard items.allSatisfy({ $0.workspaceURL == workspace.rootURL }) else { throw DSHWorkspaceImageGalleryError.wrongWorkspace }
        guard !items.isEmpty else { return [] }
        let markers: [DSHWorkspaceEntry]
        do { markers = try await workspace.list(Self.favoritesDirectory) }
        catch DSHWorkspaceError.fileSystem(ENOENT) { return [] }
        try Task.checkCancellation()
        let markerNames = Set(markers.lazy.filter { $0.kind == .file && $0.size == 1 }.map(\.name))
        return Set(items.lazy.filter { markerNames.contains(Self.favoriteSnapshotName(for: $0)) }.map(\.id))
    }

    /// Sets a favorite without changing the selected image. A replacement needs to be selected again.
    public func setFavorite(_ favorite: Bool, for item: DSHWorkspaceImage) async throws {
        _ = try await decode(item, maximumEdge: 1)
        try await workspace.createDirectory(Self.favoritesDirectory)
        let marker = favorite ? Data([1]) : Data()
        try Task.checkCancellation()
        let path = "\(Self.favoritesDirectory)/\(Self.favoriteSnapshotName(for: item))"
        try await workspace.write(marker, to: path, replaceExisting: true)
    }

    // Distinct snapshots write different markers even when the image path is reused during a save.
    private static func favoriteSnapshotName(for item: DSHWorkspaceImage) -> String {
        let modified = item.modifiedAt.timeIntervalSinceReferenceDate.bitPattern
        return "\(item.name).\(item.entry.fileIdentifier).\(item.byteCount).\(modified)"
    }

    /// Packages the explicitly selected snapshots using the enabled app-bundled Image Studio plug-in.
    public func exportStudioZIP(_ items: [DSHWorkspaceImage], using client: DSHClient) async throws -> DSHReviewedGalleryArchive {
        guard (1...Self.studioZIPImageLimit).contains(items.count), Set(items.map { $0.id.lowercased() }).count == items.count,
              items.reduce(0, { $0 + $1.byteCount }) <= Int64(Self.studioZIPByteLimit) else {
            throw DSHReviewedGalleryArchiveError.invalidSelection
        }
        guard items.allSatisfy({ $0.workspaceURL == workspace.rootURL }) else { throw DSHWorkspaceImageGalleryError.wrongWorkspace }
        var images: [DSHValue] = []
        var remaining = Self.studioZIPByteLimit
        for item in items {
            try Task.checkCancellation()
            let bytes: Data
            do { bytes = try await workspace.read(item.relativePath, matching: item.entry, maxBytes: remaining) }
            catch DSHWorkspaceError.fileSystem(ESTALE), DSHWorkspaceError.fileSystem(ENOENT) {
                throw DSHWorkspaceImageGalleryError.imageChanged
            }
            let (source, width, height) = try Self.validatedImage(bytes, mediaType: item.mediaType)
            _ = try Self.thumbnail(source, maximumEdge: 1)
            remaining -= bytes.count
            images.append(.object(["name": .string(item.name), "mediaType": .string(item.mediaType.rawValue),
                                   "width": .integer(width), "height": .integer(height), "base64": .string(bytes.base64EncodedString())]))
        }
        try Task.checkCancellation()
        let result = try await client.call("plugins/gallery-zip", params: ["id": .string("dsh-image-gen"), "images": .array(images)])
        let limit = Self.studioZIPByteLimit + 16 * 1024
        guard result["id"]?.string == "dsh-image-gen", let version = result["version"]?.string, !version.isEmpty,
              let filename = result["filename"]?.string, filename.range(of: #"^dsh-gallery-[0-9]{8}\.zip\z"#, options: .regularExpression) != nil,
              result["imageCount"]?.integer == items.count, let base64 = result["data"]?.string,
              base64.utf8.count <= 4 * ((limit + 2) / 3), let bytes = Data(base64Encoded: base64), bytes.count <= limit,
              bytes.starts(with: [0x50, 0x4B, 0x03, 0x04]) else { throw DSHTransportError.unexpectedResponse }
        return .init(filename: filename, data: bytes, imageCount: items.count, version: version)
    }

    /// Imports one host-selected Files URL after validating and normalizing its actual image content.
    @discardableResult
    public func importImage(from source: URL) async throws -> String {
        let data = try await workspace.readSelectedFile(source, maxBytes: Self.maximumBytes)
        try Task.checkCancellation()
        return try await workspace.saveGeneratedImage(GeneratedImage(data))
    }

    /// Call only after the user confirms. The file remains recoverable inside the private workspace.
    @discardableResult
    public func archive(_ item: DSHWorkspaceImage) async throws -> String {
        guard item.workspaceURL == workspace.rootURL else { throw DSHWorkspaceImageGalleryError.wrongWorkspace }
        try await workspace.createDirectory(Self.archiveDirectory)
        let destination = "\(Self.archiveDirectory)/\(UUID().uuidString.lowercased())-\(item.name)"
        do { try await workspace.moveRegularFile(item.relativePath, matching: item.entry, to: destination) }
        catch DSHWorkspaceError.fileSystem(ESTALE) { throw DSHWorkspaceImageGalleryError.imageChanged }
        return destination
    }

    private func decode(_ item: DSHWorkspaceImage, maximumEdge: Int) async throws -> DSHWorkspaceImagePreview {
        guard item.workspaceURL == workspace.rootURL else { throw DSHWorkspaceImageGalleryError.wrongWorkspace }
        let data: Data
        do { data = try await workspace.read(item.relativePath, matching: item.entry, maxBytes: Self.maximumBytes) }
        catch DSHWorkspaceError.fileSystem(ESTALE), DSHWorkspaceError.fileSystem(ENOENT) {
            throw DSHWorkspaceImageGalleryError.imageChanged
        }
        try Task.checkCancellation()
        let (source, _, _) = try Self.validatedImage(data, mediaType: item.mediaType)
        let image = try Self.thumbnail(source, maximumEdge: maximumEdge)
        try Task.checkCancellation()
        return DSHWorkspaceImagePreview(image: image, originalData: data)
    }

    private static func validatedImage(_ data: Data, mediaType: DSHImageAttachment.MediaType) throws -> (CGImageSource, Int, Int) {
        let properties = [kCGImageSourceShouldCache: false] as CFDictionary
        let expectedType: UTType = mediaType == .png ? .png : .jpeg
        guard let source = CGImageSourceCreateWithData(data as CFData, properties),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetType(source) as String? == expectedType.identifier,
              CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, properties) as? [CFString: Any],
              let width = metadata[kCGImagePropertyPixelWidth] as? Int, (1...4096).contains(width),
              let height = metadata[kCGImagePropertyPixelHeight] as? Int, (1...4096).contains(height),
              width * height <= 12_000_000 else { throw DSHWorkspaceImageGalleryError.invalidImage }
        return (source, width, height)
    }

    private static func thumbnail(_ source: CGImageSource, maximumEdge: Int) throws -> CGImage {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumEdge,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw DSHWorkspaceImageGalleryError.invalidImage
        }
        return image
    }
}
