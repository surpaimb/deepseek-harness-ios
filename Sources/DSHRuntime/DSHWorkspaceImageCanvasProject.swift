#if os(iOS) || os(macOS)
import CoreGraphics
import Foundation

enum DSHImageCanvasProjectError: LocalizedError, Equatable {
    case invalidTitle, invalidDocument, changed, busy

    var errorDescription: String? {
        switch self {
        case .invalidTitle: return "Use a short canvas name without slashes or line breaks."
        case .invalidDocument: return "This canvas could not be opened as a supported editable project."
        case .changed: return "This canvas changed. Close it and reopen the latest version before saving."
        case .busy: return "Another canvas operation is in progress. Try again shortly."
        }
    }
}

struct DSHWorkspaceImageCanvasProject: Identifiable, Sendable {
    static let directory = ".image-canvases"
    static let archiveDirectory = ".image-canvases-trash"
    private static let suffix = ".dshcanvas"

    let id: UUID
    let title: String
    let entry: DSHWorkspaceEntry
    let workspaceURL: URL
    var modifiedAt: Date { entry.modifiedAt }
    var relativePath: String { "\(Self.directory)/\(entry.name)" }

    init?(entry: DSHWorkspaceEntry, workspaceURL: URL) {
        guard entry.kind == .file, let size = entry.size, (1...Int64(DSHImageCanvasFile.maximumBytes)).contains(size),
              entry.name.hasSuffix(Self.suffix), let id = UUID(uuidString: String(entry.name.prefix(36))),
              entry.name.dropFirst(36).first == "-" else { return nil }
        let name = String(entry.name.dropFirst(37).dropLast(Self.suffix.count))
        guard let title = Self.validatedTitle(name) else { return nil }
        self.id = id
        self.title = title
        self.entry = entry
        self.workspaceURL = workspaceURL
    }

    static func validatedTitle(_ value: String) -> String? {
        let title = value.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard (1...120).contains(title.utf8.count), !title.contains("/"), !title.contains("\\"),
              title.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return title
    }

    static func newPath(title: String) throws -> String {
        guard let title = validatedTitle(title) else { throw DSHImageCanvasProjectError.invalidTitle }
        return "\(directory)/\(UUID().uuidString.lowercased())-\(title)\(suffix)"
    }
}

/// One atomically published, self-contained project containing only explicitly selected gallery snapshots.
struct DSHImageCanvasFile: Codable {
    static let maximumImageBytes = 8 * 1024 * 1024
    static let maximumBytes = maximumImageBytes + 256 * 1024
    private static let currentVersion = 1

    let version: Int
    let layers: [Layer]

    struct Layer: Codable {
        enum Payload: Codable {
            case image(mediaType: String, data: Data)
            case note(String)
            case ink([CGPoint])

            var imageBytes: Int? {
                if case .image(_, let data) = self { return data.count }
                return nil
            }
        }

        let id: UUID
        let center: CGPoint
        let span: CGFloat
        let payload: Payload

        init(_ layer: DSHWorkspaceImageCanvas.Layer) {
            id = layer.id
            center = layer.center
            span = layer.span
            switch layer.content {
            case .image(let source):
                payload = .image(mediaType: source.mediaType.rawValue, data: source.preview.originalData)
            case .note(let text): payload = .note(text)
            case .ink(let points): payload = .ink(points)
            }
        }

        func validate() throws {
            guard (0...1).contains(center.x), (0...1).contains(center.y),
                  (0.08...1).contains(span) else { throw DSHImageCanvasProjectError.invalidDocument }
            switch payload {
            case .image(let type, let data):
                guard DSHImageAttachment.MediaType(rawValue: type) != nil, !data.isEmpty else {
                    throw DSHImageCanvasProjectError.invalidDocument
                }
            case .note(let text):
                guard DSHWorkspaceImageCanvas.Layer.note(text) != nil else { throw DSHImageCanvasProjectError.invalidDocument }
            case .ink(let points):
                guard (1...DSHWorkspaceImageCanvas.maximumStrokePoints).contains(points.count),
                      points.allSatisfy({ (-0.5...0.5).contains($0.x) && (-0.5...0.5).contains($0.y) }) else {
                    throw DSHImageCanvasProjectError.invalidDocument
                }
            }
        }
    }

    init(canvas: DSHWorkspaceImageCanvas) {
        version = Self.currentVersion
        layers = canvas.layers.map(Layer.init)
    }

    func validate() throws {
        guard version == Self.currentVersion, (1...DSHWorkspaceImageCanvas.maximumLayers).contains(layers.count),
              Set(layers.map { $0.id }).count == layers.count else { throw DSHImageCanvasProjectError.invalidDocument }
        let images = layers.compactMap { $0.payload.imageBytes }
        guard images.count <= DSHWorkspaceImageCanvas.maximumImages,
              images.reduce(0, +) <= Self.maximumImageBytes else { throw DSHImageCanvasProjectError.invalidDocument }
        for layer in layers { try layer.validate() }
    }
}
#endif
