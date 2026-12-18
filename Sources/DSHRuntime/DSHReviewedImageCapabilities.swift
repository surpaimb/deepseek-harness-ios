import Foundation

/// Offline output options advertised by the bundled Image Studio release.
public struct DSHReviewedImageCapabilities: Decodable, Sendable, Equatable {
    public struct Option: Decodable, Sendable, Equatable, Identifiable {
        public let value: String
        public let label: String

        public var id: String { value }
    }

    public enum WatermarkStatus: String, Decodable, Sendable, Equatable {
        case supported, unavailable, unknown
    }

    public struct Watermark: Decodable, Sendable, Equatable {
        public let generate: WatermarkStatus
        public let edit: WatermarkStatus
    }

    public struct Provider: Decodable, Sendable, Equatable, Identifiable {
        public let provider: String
        public let label: String
        public let model: String?
        public let supportsEditing: Bool
        public let modelOptions: [Option]
        public let ratioOptions: [Option]
        public let qualityOptions: [Option]
        public let defaultRatio: String
        public let defaultQuality: String
        public let resolutionOptions: [String: [Option]]
        public let defaultResolution: String?
        public let generationQualityOptions: [Option]
        public let defaultGenerationQuality: String?
        public let watermark: Watermark?

        public var id: String { provider }
    }

    public let id: String
    public let version: String
    public let schemaVersion: Int
    public let defaultProvider: String
    public let providers: [Provider]
}

public extension DSHClient {
    /// Reads the original Studio's offline capability catalog after enabling its app-bundled plug-in.
    func inspectBundledImageCapabilities() async throws -> DSHReviewedImageCapabilities {
        let result = try await call("plugins/inspect", params: ["id": .string("dsh-image-gen")])
        let capabilities = try JSONDecoder().decode(DSHReviewedImageCapabilities.self, from: JSONEncoder().encode(result))
        guard capabilities.id == "dsh-image-gen", capabilities.schemaVersion == 1 else {
            throw DSHTransportError.unexpectedResponse
        }
        return capabilities
    }
}
