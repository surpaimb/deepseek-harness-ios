import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct DSHImageGenerationConfiguration: Sendable {
    public enum Size: String, Sendable {
        case automatic = "auto"
        case square = "1024x1024"
        case landscape = "1536x1024"
        case portrait = "1024x1536"

        fileprivate var dimensions: (width: Int, height: Int)? {
            switch self {
            case .automatic: nil
            case .square: (1024, 1024)
            case .landscape: (1536, 1024)
            case .portrait: (1024, 1536)
            }
        }
    }

    public enum InlineResponse: Sendable {
        case providerDefault
        case requestBase64
    }

    public let endpoint: URL
    let editEndpoint: URL
    public let model: String
    public let size: Size
    public let inlineResponse: InlineResponse

    public init(baseURL: URL, model: String, size: Size = .square,
                inlineResponse: InlineResponse = .providerDefault) throws {
        guard let base = DSHOAuthConfiguration.secureComponents(baseURL), base.percentEncodedQuery == nil,
              let url = base.url, (1...256).contains(model.utf8.count),
              model.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw DSHImageGenerationError.invalidConfiguration
        }
        let images = url.appendingPathComponent("images", isDirectory: true)
        endpoint = images.appendingPathComponent("generations", isDirectory: false)
        editEndpoint = images.appendingPathComponent("edits", isDirectory: false)
        self.model = model
        self.size = size
        self.inlineResponse = inlineResponse
    }
}

public enum DSHImageGenerationCredentials: Sendable {
    case ephemeralAPIKey(String)
    case keychain(DSHCredentials, account: String)

    func key() throws -> String {
        let value: String?
        switch self {
        case .ephemeralAPIKey(let key): value = key
        case .keychain(let keychain, let account): value = try keychain.get(account: account)
        }
        guard let value, (1...8192).contains(value.utf8.count),
              value.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw DSHImageGenerationError.missingCredential
        }
        return value
    }
}

public struct DSHImageGenerationPreview: Sendable {
    public let configuration: DSHImageGenerationConfiguration
    public let prompt: String
}

public enum DSHImageGenerationError: Error, Equatable, LocalizedError, Sendable {
    case invalidConfiguration, invalidPrompt, missingCredential, responseTooLarge
    case providerStatus(Int), invalidResponse, invalidImage

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration: "Use an HTTPS image provider base URL and a valid model identifier."
        case .invalidPrompt: "Provide an image prompt of up to 4096 UTF-8 bytes."
        case .missingCredential: "The configured image provider credential is unavailable."
        case .responseTooLarge: "The image provider response exceeds the workspace image size limit."
        case .providerStatus(let status): "The image provider returned HTTP \(status)."
        case .invalidResponse: "The image provider must return one inline base64 image."
        case .invalidImage: "The response did not contain a valid PNG or JPEG at the requested size."
        }
    }
}

/// Binds one image provider and workspace to the host's current account scope.
public struct DSHImageGenerator: Sendable {
    public typealias Confirmation = @MainActor @Sendable (DSHImageGenerationPreview) async throws -> Bool
    public static let toolName = "host_generate_workspace_image"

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

    /// Register with the scoped DSH client and present the full immutable request in `confirm`.
    public func hostTool(confirm: @escaping Confirmation) -> DSHHostTool {
        DSHHostTool(name: Self.toolName,
                    description: "Generate one image from a text prompt and save it to the current workspace after user approval.",
                    parameters: imagePromptParameters) { input in
            do {
                let preview = DSHImageGenerationPreview(configuration: configuration, prompt: try imageToolPrompt(from: input))
                try Task.checkCancellation()
                guard try await confirm(preview) else {
                    return DSHHostToolResult(text: "The user declined the image generation request.", isError: true)
                }
                let image = try await self.generate(preview)
                let path = try await self.workspace.saveGeneratedImage(image)
                return DSHHostToolResult(text: "Saved \(image.width)×\(image.height) image to \(path).")
            } catch let error as DSHImageGenerationError {
                return DSHHostToolResult(text: error.localizedDescription, isError: true)
            }
        }
    }

    private func generate(_ preview: DSHImageGenerationPreview) async throws -> GeneratedImage {
        try Task.checkCancellation()
        let configuration = preview.configuration
        let fields = ImageRequest(model: configuration.model, prompt: preview.prompt, size: configuration.size.rawValue,
                                  response_format: configuration.inlineResponse == .requestBase64 ? "b64_json" : nil)
        var request = URLRequest(url: configuration.endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(try credentials.key())", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(fields)
        return try await transport.requestImage(request, size: configuration.size)
    }
}

let imagePromptParameters: [String: DSHValue] = [
    "type": .string("object"), "required": .array([.string("prompt")]),
    "properties": .object([
        "prompt": .object(["type": .string("string"), "description": .string("The image prompt, up to 4096 UTF-8 bytes.")])
    ]),
    "additionalProperties": .bool(false)
]

func imageToolPrompt(from input: DSHValue) throws -> String {
    guard let arguments = input.object, arguments.count == 1, let prompt = arguments["prompt"]?.string else {
        throw DSHImageGenerationError.invalidPrompt
    }
    return try validatedImagePrompt(prompt)
}

func validatedImagePrompt(_ prompt: String) throws -> String {
    guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, prompt.utf8.count <= 4096,
          !prompt.utf8.contains(where: { $0 < 32 && ![9, 10, 13].contains($0) || $0 == 127 }) else {
        throw DSHImageGenerationError.invalidPrompt
    }
    return prompt
}

extension DSHImageGenerationTransport {
    func requestImage(_ request: URLRequest, size: DSHImageGenerationConfiguration.Size) async throws -> GeneratedImage {
        let body = try await send(request)
        guard let envelope = try? JSONDecoder().decode(ImageResponse.self, from: body), envelope.data.count == 1,
              let encoded = envelope.data.first?.b64_json, !encoded.isEmpty else {
            throw DSHImageGenerationError.invalidResponse
        }
        guard encoded.utf8.count <= 4 * ((GeneratedImage.maximumBytes + 2) / 3) else {
            throw DSHImageGenerationError.responseTooLarge
        }
        guard let bytes = Data(base64Encoded: encoded) else { throw DSHImageGenerationError.invalidResponse }
        guard bytes.count <= GeneratedImage.maximumBytes else { throw DSHImageGenerationError.responseTooLarge }
        try Task.checkCancellation()
        return try GeneratedImage(bytes, requestedSize: size)
    }
}

private struct ImageRequest: Encodable {
    let model: String
    let prompt: String
    let size: String
    let response_format: String?
    let n = 1
}

private struct ImageResponse: Decodable {
    struct Item: Decodable { let b64_json: String? }
    let data: [Item]
}

struct GeneratedImage: Sendable {
    static let maximumBytes = 8 * 1024 * 1024
    let data: Data
    let fileExtension: String
    var mediaType: String { fileExtension == "png" ? "image/png" : "image/jpeg" }
    let width: Int
    let height: Int

    init(_ bytes: Data, requestedSize: DSHImageGenerationConfiguration.Size = .automatic,
         requireTransparentPNG: Bool = false) throws {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(bytes as CFData, options),
              CGImageSourceGetStatus(source) == .statusComplete, CGImageSourceGetCount(source) == 1,
              let identifier = CGImageSourceGetType(source), let type = UTType(identifier as String),
              type == .png || type == .jpeg,
              let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let pixelWidth = metadata[kCGImagePropertyPixelWidth] as? Int, (1...4096).contains(pixelWidth),
              let pixelHeight = metadata[kCGImagePropertyPixelHeight] as? Int, (1...4096).contains(pixelHeight),
              pixelWidth * pixelHeight <= 12_000_000, CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            throw DSHImageGenerationError.invalidImage
        }
        let transform = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                         kCGImageSourceCreateThumbnailWithTransform: true,
                         kCGImageSourceShouldCacheImmediately: true,
                         kCGImageSourceThumbnailMaxPixelSize: max(pixelWidth, pixelHeight)] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, transform) else {
            throw DSHImageGenerationError.invalidImage
        }
        if requireTransparentPNG, type != .png || !Self.hasFullyTransparentPixel(in: image) {
            throw DSHImageEditingError.invalidMask
        }
        if let dimensions = requestedSize.dimensions,
           image.width != dimensions.width || image.height != dimensions.height {
            throw DSHImageGenerationError.invalidImage
        }
        try self.init(rendered: image, as: type)
    }

    init(rendered image: CGImage, as type: UTType, jpegQuality: Double? = nil) throws {
        guard type == .png || type == .jpeg, (1...4096).contains(image.width), (1...4096).contains(image.height),
              image.width * image.height <= 12_000_000 else { throw DSHImageGenerationError.invalidImage }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else {
            throw DSHImageGenerationError.invalidImage
        }
        let options: CFDictionary? = jpegQuality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary }
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination) else { throw DSHImageGenerationError.invalidImage }
        guard output.length <= Self.maximumBytes else { throw DSHImageGenerationError.responseTooLarge }
        data = output as Data
        fileExtension = type == .png ? "png" : "jpg"
        width = image.width
        height = image.height
    }

    private static func hasFullyTransparentPixel(in image: CGImage) -> Bool {
        let formats: [CGImageAlphaInfo] = [.first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly]
        guard formats.contains(image.alphaInfo),
              let canvas = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = canvas.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        canvas.setBlendMode(.copy)
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        for row in 0..<image.height {
            for column in 0..<image.width where pixels[row * canvas.bytesPerRow + column * 4 + 3] == 0 {
                return true
            }
        }
        return false
    }
}

extension DSHWorkspace {
    func saveGeneratedImage(_ image: GeneratedImage) throws -> String {
        try Task.checkCancellation()
        let directory = "generated-images"
        try createDirectory(directory)
        let path = "\(directory)/\(UUID().uuidString.lowercased()).\(image.fileExtension)"
        try write(image.data, to: path)
        return path
    }
}

struct DSHImageGenerationTransport: Sendable {
    private let trustEvaluator: (@Sendable (URLProtectionSpace) -> URLCredential?)?

    init(trustEvaluator: (@Sendable (URLProtectionSpace) -> URLCredential?)? = nil) {
        self.trustEvaluator = trustEvaluator
    }

    func send(_ request: URLRequest) async throws -> Data {
        let maximumResponseBytes = 12 * 1024 * 1024
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 90
        configuration.timeoutIntervalForResource = 120
        let session = URLSession(configuration: configuration,
                                 delegate: ImageGenerationDelegate(trustEvaluator), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, response.url == request.url else {
            throw DSHImageGenerationError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else { throw DSHImageGenerationError.providerStatus(http.statusCode) }
        guard let mime = http.mimeType?.lowercased(), mime == "application/json" || mime.hasSuffix("+json") else {
            throw DSHImageGenerationError.invalidResponse
        }
        guard response.expectedContentLength <= Int64(maximumResponseBytes) else {
            throw DSHImageGenerationError.responseTooLarge
        }
        var body = Data()
        for try await byte in bytes {
            guard body.count < maximumResponseBytes else { throw DSHImageGenerationError.responseTooLarge }
            body.append(byte)
        }
        return body
    }
}

private final class ImageGenerationDelegate: NSObject, URLSessionTaskDelegate {
    private let trustEvaluator: (@Sendable (URLProtectionSpace) -> URLCredential?)?

    init(_ trustEvaluator: (@Sendable (URLProtectionSpace) -> URLCredential?)?) { self.trustEvaluator = trustEvaluator }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) { completionHandler(nil) }

    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        if let trustEvaluator {
            guard let credential = trustEvaluator(challenge.protectionSpace) else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            completionHandler(.useCredential, credential)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) { urlSession(session, didReceive: challenge, completionHandler: completionHandler) }
}
