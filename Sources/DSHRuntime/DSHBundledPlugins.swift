import Foundation

public struct DSHBundledPlugin: Decodable, Identifiable, Sendable {
    public let id: String
    public let version: String
    public let description: String
    public let tools: [String]
    public let source: String
    public let installedVersion: String?
    public let enabled: Bool
    public let upgradeAvailable: Bool
    public let inspection: String?
    public let galleryZIPAvailable: Bool?
    public let canvasSnapshotAvailable: Bool?
    public let inspirationAvailable: Bool?
}

public struct DSHBundledPluginCatalog: Decodable, Sendable {
    public let plugins: [DSHBundledPlugin]
    public let error: String?
}

public enum DSHBundledPluginAction: String, Sendable {
    case install, enable, disable, upgrade, uninstall
}

public struct DSHReviewedPluginInspection: Decodable, Sendable {
    public let id: String
    public let version: String
    public let sessions: [DSHTrashedSession]
    public let truncated: Bool
}

public struct DSHSkillSummary: Decodable, Identifiable, Sendable {
    public let name: String
    public let description: String
    public var id: String { name }
}

public extension DSHClient {
    func bundledPlugins() async throws -> DSHBundledPluginCatalog {
        let value = try await call("plugins/catalog")
        return try JSONDecoder().decode(DSHBundledPluginCatalog.self, from: JSONEncoder().encode(value))
    }

    @discardableResult
    func changeBundledPlugin(_ id: String, action: DSHBundledPluginAction) async throws -> DSHBundledPluginCatalog {
        let value = try await call("plugins/\(action.rawValue)", params: ["id": .string(id)])
        return try JSONDecoder().decode(DSHBundledPluginCatalog.self, from: JSONEncoder().encode(value))
    }

    /// Runs the approved read-only operation for an enabled app-bundled plug-in.
    func inspectBundledPlugin(_ id: String) async throws -> DSHReviewedPluginInspection {
        let value = try await call("plugins/inspect", params: ["id": .string(id)])
        return try JSONDecoder().decode(DSHReviewedPluginInspection.self, from: JSONEncoder().encode(value))
    }

    func listSkills() async throws -> [DSHSkillSummary] {
        struct Result: Decodable { let skills: [DSHSkillSummary] }
        let value = try await call("skills/list")
        return try JSONDecoder().decode(Result.self, from: JSONEncoder().encode(value)).skills
    }
}
