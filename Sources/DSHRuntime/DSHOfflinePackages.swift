import Foundation

public struct DSHOfflinePackageCatalog: Decodable, Sendable {
    public struct Package: Decodable, Sendable, Identifiable {
        public let id: String
        public let name: String
        public let version: String
        public let license: String
        public let installed: Bool
        public let assets: [String]
    }

    public let available: Bool
    public let managerVersion: String?
    public let packages: [Package]
}

public extension DSHClient {
    func offlinePackages() async throws -> DSHOfflinePackageCatalog {
        try await offlinePackageRequest("catalog")
    }

    /// Install an app-bundled, fixed dependency profile after host confirmation.
    @discardableResult
    func installOfflinePackage(_ id: String) async throws -> DSHOfflinePackageCatalog {
        try await offlinePackageRequest("install", params: ["id": .string(id)])
    }

    @discardableResult
    func removeOfflinePackage(_ id: String) async throws -> DSHOfflinePackageCatalog {
        try await offlinePackageRequest("remove", params: ["id": .string(id)])
    }

    func readOfflinePackageAsset(_ asset: String, packageID: String) async throws -> [String] {
        let value = try await call("offline-packages/read", params: ["id": .string(packageID), "asset": .string(asset)])
        guard let items = value["items"]?.array else { throw DSHTransportError.unexpectedResponse }
        let strings = items.compactMap(\.string)
        guard strings.count == items.count else { throw DSHTransportError.unexpectedResponse }
        return strings
    }

    private func offlinePackageRequest(_ method: String, params: [String: DSHValue] = [:]) async throws -> DSHOfflinePackageCatalog {
        let value = try await call("offline-packages/\(method)", params: params)
        return try JSONDecoder().decode(DSHOfflinePackageCatalog.self, from: JSONEncoder().encode(value))
    }
}
