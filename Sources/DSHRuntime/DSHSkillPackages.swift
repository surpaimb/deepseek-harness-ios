import Foundation

public struct DSHSkillResource: Codable, Equatable, Sendable {
    public let path: String
    public let text: String

    public init(path: String, text: String) {
        self.path = path
        self.text = text
    }
}

public struct DSHSkillDocument: Codable, Equatable, Sendable {
    public let markdown: String
    public let resources: [DSHSkillResource]

    public init(markdown: String, resources: [DSHSkillResource] = []) {
        self.markdown = markdown
        self.resources = resources
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        markdown = try container.decode(String.self, forKey: .markdown)
        resources = try container.decodeIfPresent([DSHSkillResource].self, forKey: .resources) ?? []
    }

    private enum CodingKeys: CodingKey {
        case markdown, resources
    }
}

public struct DSHSkillDependency: Codable, Equatable, Sendable {
    public let id: String
    public let version: Int

    public init(id: String, version: Int) {
        self.id = id
        self.version = version
    }
}

public struct DSHSkillPackage: Codable, Equatable, Sendable {
    public let formatVersion: Int
    public let id: String
    public let version: Int
    public let skills: [DSHSkillDocument]
    public let dependencies: [DSHSkillDependency]?

    public init(id: String, version: Int = 1, skills: [DSHSkillDocument], dependencies: [DSHSkillDependency] = []) {
        self.formatVersion = 1
        self.id = id
        self.version = version
        self.skills = skills
        self.dependencies = dependencies.isEmpty ? nil : dependencies
    }

    public init(archive: Data) throws {
        self = try JSONDecoder().decode(Self.self, from: archive)
    }

    public func archive() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// Writes an editable package in a host-authorized workspace.
    public func write(to path: String, in workspace: DSHWorkspace) async throws {
        try await workspace.write(archive(), to: path)
    }
}

public struct DSHSkillPlacement: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case user, project }
    public let kind: Kind
    public let projectPath: String?

    public static let user = Self(kind: .user, projectPath: nil)

    public static func project(_ relativePath: String = "") -> Self {
        Self(kind: .project, projectPath: relativePath)
    }
}

public struct DSHInstalledSkillPackage: Decodable, Sendable {
    public struct Skill: Decodable, Identifiable, Sendable {
        public struct Invocation: Decodable, Sendable {
            public let modelInvocable: Bool
            public let userInvocable: Bool
        }

        public let name: String
        public let description: String
        public let whenToUse: String?
        public let invocation: Invocation
        public let metadata: [String: DSHValue]?
        public let resourcePaths: [String]
        public var id: String { name }
    }

    public let id: String
    public let version: Int
    public let placement: DSHSkillPlacement
    public let enabled: Bool
    public let skills: [Skill]
    public let dependencies: [DSHSkillDependency]?
    public let catalogSource: String?
    public let catalogDigest: String?
}

public struct DSHInstalledSkillCatalog: Decodable, Sendable {
    public let packages: [DSHInstalledSkillPackage]
    public let error: String?
}

public enum DSHSkillPackageAction: String, Sendable {
    case enable, disable, remove
}

public extension DSHClient {
    func installedSkillPackages() async throws -> DSHInstalledSkillCatalog {
        try await skillRequest("installed")
    }

    @discardableResult
    func installSkill(_ skill: DSHSkillDocument, placement: DSHSkillPlacement = .user) async throws -> DSHInstalledSkillCatalog {
        try await skillRequest("install-markdown", params: [
            "placement": try skillValue(placement), "markdown": .string(skill.markdown),
            "resources": try skillValue(skill.resources),
        ])
    }

    @discardableResult
    func installSkillPackage(_ package: DSHSkillPackage, placement: DSHSkillPlacement = .user) async throws -> DSHInstalledSkillCatalog {
        try await skillRequest("install", params: ["package": try skillValue(package), "placement": try skillValue(placement)])
    }

    @discardableResult
    func upgradeSkillPackage(_ package: DSHSkillPackage, placement: DSHSkillPlacement = .user) async throws -> DSHInstalledSkillCatalog {
        try await skillRequest("upgrade", params: ["package": try skillValue(package), "placement": try skillValue(placement)])
    }

    @discardableResult
    func changeSkillPackage(
        _ id: String, placement: DSHSkillPlacement = .user, action: DSHSkillPackageAction
    ) async throws -> DSHInstalledSkillCatalog {
        try await skillRequest(action.rawValue, params: ["id": .string(id), "placement": try skillValue(placement)])
    }

    func exportSkillPackage(_ id: String, placement: DSHSkillPlacement = .user) async throws -> DSHSkillPackage {
        let result: SkillPackageReply = try await skillRequest("export", params: ["id": .string(id), "placement": try skillValue(placement)])
        return result.package
    }

    func scaffoldSkillPackage(name: String, description: String) async throws -> DSHSkillPackage {
        let result: SkillPackageReply = try await skillRequest("scaffold", params: ["name": .string(name), "description": .string(description)])
        return result.package
    }

    private func skillValue<T: Encodable>(_ input: T) throws -> DSHValue {
        try JSONDecoder().decode(DSHValue.self, from: JSONEncoder().encode(input))
    }

    private func skillRequest<Response: Decodable>(_ method: String, params: [String: DSHValue] = [:]) async throws -> Response {
        let value = try await call("skills/\(method)", params: params)
        return try JSONDecoder().decode(Response.self, from: JSONEncoder().encode(value))
    }
}

extension DSHClient {
    struct PlannedSkillRelease: Sendable {
        let package: DSHSkillPackage
        let previousVersion: Int?
        let digest: String
    }

    func applySkillReleases(_ releases: [PlannedSkillRelease], catalogSource: String,
                            placement: DSHSkillPlacement) async throws -> DSHInstalledSkillCatalog {
        let releases: [DSHValue] = try releases.map { release in
            .object(["package": try skillValue(release.package),
                     "digest": .string(release.digest),
                     "previousVersion": release.previousVersion.map(DSHValue.integer) ?? .null])
        }
        return try await skillRequest("apply", params: [
            "packages": .array(releases), "catalogSource": .string(catalogSource), "placement": try skillValue(placement),
        ])
    }
}

private struct SkillPackageReply: Decodable {
    let package: DSHSkillPackage
}
