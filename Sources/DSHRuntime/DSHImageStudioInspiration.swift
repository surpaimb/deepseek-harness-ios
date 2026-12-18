import Foundation

public struct DSHImageStudioInspirationSearch: Decodable, Equatable, Sendable {
    public struct Source: Decodable, Equatable, Sendable {
        public let id: String
        public let author: String
        public let repository: URL
        public let revision: String
        public let license: String
    }

    public struct Hit: Decodable, Equatable, Identifiable, Sendable {
        public let id: String
        public let title: String
        public let category: String
        public let prompt: String
    }

    public let id: String
    public let version: String
    public let schemaVersion: Int
    public let source: Source
    public let total: Int
    public let hits: [Hit]
}

public enum DSHImageStudioInspirationError: LocalizedError, Sendable {
    case invalidSearch

    public var errorDescription: String? { "Use a brief keyword or category and request up to 20 prompts." }
}

public extension DSHClient {
    /// Searches the licensed Handraw prompt library using the enabled original Image Studio plug-in.
    /// Display the returned source attribution alongside the prompt results.
    func searchBundledImageInspiration(
        query: String = "", category: String? = nil, limit: Int = 8
    ) async throws -> DSHImageStudioInspirationSearch {
        guard query.utf16.count <= 256, (1...20).contains(limit),
              category.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf16.count <= 120 }) ?? true else {
            throw DSHImageStudioInspirationError.invalidSearch
        }
        var search: [String: DSHValue] = ["query": .string(query), "limit": .integer(limit)]
        if let category { search["category"] = .string(category) }
        let result = try await call("plugins/image-inspiration", params: ["id": .string("dsh-image-gen"), "search": .object(search)])
        let found = try JSONDecoder().decode(DSHImageStudioInspirationSearch.self, from: JSONEncoder().encode(result))
        guard found.id == "dsh-image-gen", found.schemaVersion == 1, found.source.id == "handraw-style",
              found.total >= found.hits.count, found.hits.count <= limit else { throw DSHTransportError.unexpectedResponse }
        return found
    }
}
