import CryptoKit
import Foundation

public struct DSHImageEditSelection: Sendable {
    public let sourcePath: String
    public let maskPath: String?
    let paintedMask: DSHImagePaintedMask?
    public var hasMask: Bool { maskPath != nil || paintedMask != nil }

    public init(sourcePath: String, maskPath: String? = nil) {
        self.sourcePath = sourcePath
        self.maskPath = maskPath
        paintedMask = nil
    }

    init(sourcePath: String, paintedMask: DSHImagePaintedMask) {
        self.sourcePath = sourcePath
        maskPath = nil
        self.paintedMask = paintedMask
    }
}

/// The normalized bytes presented to the user and sent to the provider.
public struct DSHImageEditSnapshot: Sendable {
    public let path: String
    public let data: Data
    public let width: Int
    public let height: Int
    public let mediaType: String
    fileprivate let fileExtension: String

    fileprivate init(path: String, image: GeneratedImage) {
        self.path = path
        data = image.data
        width = image.width
        height = image.height
        mediaType = image.mediaType
        fileExtension = image.fileExtension
    }
}

public struct DSHImageEditPreview: Sendable {
    public let endpoint: URL
    public let configuration: DSHImageGenerationConfiguration
    public let prompt: String
    public let source: DSHImageEditSnapshot
    public let mask: DSHImageEditSnapshot?
}

public struct DSHImageEditResult: Sendable {
    public let relativePath: String
    public let width: Int
    public let height: Int
    public let mediaType: String
}

public enum DSHImageEditingError: Error, Equatable, LocalizedError, Sendable {
    case invalidSource
    case invalidMask
    case sourceChanged

    public var errorDescription: String? {
        switch self {
        case .invalidSource: "Select a readable, single-frame PNG or JPEG from this workspace, up to 8 MiB."
        case .invalidMask: "Select a same-size PNG mask under 4 MB with a fully transparent region."
        case .sourceChanged: "The image changed after the mask was drawn. Reopen the image and redraw its mask."
        }
    }
}

/// Edits one explicitly selected image in a host-owned workspace.
public struct DSHImageEditor: Sendable {
    public typealias Selection = @MainActor @Sendable (String) async throws -> DSHImageEditSelection?
    public typealias Confirmation = @MainActor @Sendable (DSHImageEditPreview) async throws -> Bool
    public static let toolName = "host_edit_workspace_image"

    private let configuration: DSHImageGenerationConfiguration
    private let workspace: DSHWorkspace
    private let credentials: DSHImageGenerationCredentials
    private let transport: DSHImageGenerationTransport

    public init(configuration: DSHImageGenerationConfiguration, workspace: DSHWorkspace,
                credentials: DSHImageGenerationCredentials) {
        self.init(configuration: configuration, workspace: workspace, credentials: credentials, transport: .init())
    }

    init(configuration: DSHImageGenerationConfiguration, workspace: DSHWorkspace,
         credentials: DSHImageGenerationCredentials, transport: DSHImageGenerationTransport) {
        self.configuration = configuration
        self.workspace = workspace
        self.credentials = credentials
        self.transport = transport
    }

    /// The host selects paths after DSH approves the tool, then confirms the prepared snapshots.
    public func hostTool(select: @escaping Selection, confirm: @escaping Confirmation) -> DSHHostTool {
        DSHHostTool(name: Self.toolName,
                    description: "Edit one image the user selects from the workspace, and save a new image after confirmation.",
                    parameters: imagePromptParameters) { input in
            do {
                let prompt = try imageToolPrompt(from: input)
                try Task.checkCancellation()
                guard let selection = try await select(prompt) else {
                    return DSHHostToolResult(text: "The user did not select an image to edit.", isError: true)
                }
                guard let result = try await edit(prompt, selection: selection, confirm: confirm) else {
                    return DSHHostToolResult(text: "The user declined the image editing request.", isError: true)
                }
                return DSHHostToolResult(text: "Saved \(result.width)×\(result.height) edited image to \(result.relativePath).")
            } catch let error as DSHImageEditingError {
                return DSHHostToolResult(text: error.localizedDescription, isError: true)
            } catch let error as DSHImageGenerationError {
                return DSHHostToolResult(text: error.localizedDescription, isError: true)
            }
        }
    }

    /// Use after an explicit host selection, then present the snapshots for confirmation.
    public func edit(_ prompt: String, selection: DSHImageEditSelection,
                     confirm: @escaping Confirmation) async throws -> DSHImageEditResult? {
        let prompt = try validatedImagePrompt(prompt)
        try Task.checkCancellation()
        let painted = selection.paintedMask
        if let painted, painted.workspace != workspace.rootURL { throw DSHImageEditingError.invalidSource }
        let bytes = try await read(selection.sourcePath, mask: false)
        if let painted, SHA256.hash(data: bytes) != painted.sourceDigest { throw DSHImageEditingError.sourceChanged }
        let source = try snapshot(bytes, path: selection.sourcePath, mask: false)
        let mask: DSHImageEditSnapshot?
        if let path = selection.maskPath {
            let bytes = try await read(path, mask: true)
            mask = try snapshot(bytes, path: path, mask: true)
        } else if let painted {
            mask = try snapshot(painted.png, path: "painted-mask.png", mask: true)
        } else {
            mask = nil
        }
        if let mask, mask.width != source.width || mask.height != source.height { throw DSHImageEditingError.invalidMask }
        try Task.checkCancellation()
        let preview = DSHImageEditPreview(endpoint: configuration.editEndpoint, configuration: configuration,
                                          prompt: prompt, source: source, mask: mask)
        guard try await confirm(preview) else { return nil }
        try Task.checkCancellation()
        let image = try await transport.requestImage(try request(for: preview), size: preview.configuration.size)
        let path = try await workspace.saveGeneratedImage(image)
        return .init(relativePath: path, width: image.width, height: image.height, mediaType: image.mediaType)
    }

    private func read(_ path: String, mask: Bool) async throws -> Data {
        do {
            return try await workspace.read(path, maxBytes: mask ? DSHImagePaintedMask.maximumBytes : GeneratedImage.maximumBytes)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw mask ? DSHImageEditingError.invalidMask : DSHImageEditingError.invalidSource
        }
    }

    private func snapshot(_ bytes: Data, path: String, mask: Bool) throws -> DSHImageEditSnapshot {
        do {
            try Task.checkCancellation()
            let image = try GeneratedImage(bytes, requireTransparentPNG: mask)
            guard !mask || image.data.count <= DSHImagePaintedMask.maximumBytes else { throw DSHImageEditingError.invalidMask }
            return .init(path: path, image: image)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw mask ? DSHImageEditingError.invalidMask : DSHImageEditingError.invalidSource
        }
    }

    private func request(for preview: DSHImageEditPreview) throws -> URLRequest {
        let boundary = "DSH-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        func file(_ name: String, _ filename: String, _ image: DSHImageEditSnapshot) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\nContent-Type: \(image.mediaType)\r\n\r\n".utf8))
            body.append(image.data)
            body.append(Data("\r\n".utf8))
        }
        field("model", preview.configuration.model)
        field("prompt", preview.prompt)
        field("size", preview.configuration.size.rawValue)
        field("n", "1")
        if preview.configuration.inlineResponse == .requestBase64 { field("response_format", "b64_json") }
        file("image[]", "source.\(preview.source.fileExtension)", preview.source)
        if let mask = preview.mask { file("mask", "mask.png", mask) }
        body.append(Data("--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: preview.endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(try credentials.key())", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }
}
