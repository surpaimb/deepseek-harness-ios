import CryptoKit
import Foundation

public struct DSHMiniAppManifest: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let version: Int
    public let entryPoint: String

    public init(id: String, name: String, version: Int, entryPoint: String = "index.html") {
        self.id = id
        self.name = name
        self.version = version
        self.entryPoint = entryPoint
    }
}

public enum DSHMiniAppError: Error, Equatable, LocalizedError, Sendable {
    case invalidManifest
    case invalidAccountScope
    case invalidAssetPath
    case unsupportedAssetType
    case invalidHTML
    case missingEntryPoint
    case packageTooLarge
    case alreadyInstalled
    case notInstalled
    case versionMustIncrease
    case isolationUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidManifest: return "The Mini App manifest is invalid."
        case .invalidAccountScope: return "The Mini App account scope is invalid."
        case .invalidAssetPath: return "The Mini App contains an invalid asset path."
        case .unsupportedAssetType: return "The Mini App contains an unsupported asset type."
        case .invalidHTML: return "The Mini App HTML must use UTF-8."
        case .missingEntryPoint: return "The Mini App has no HTML entry point."
        case .packageTooLarge: return "The Mini App exceeds the package size or asset count limit."
        case .alreadyInstalled: return "This Mini App is already installed."
        case .notInstalled: return "This Mini App is not installed."
        case .versionMustIncrease: return "A Mini App update must increase its version."
        case .isolationUnavailable: return "The Mini App web view could not start its resource policy."
        }
    }
}

/// A bounded JSON package. Each asset is encoded as base64, keyed by its relative path.
public struct DSHMiniAppPackage: Codable, Equatable, Sendable {
    public static let maximumArchiveBytes = 10 * 1024 * 1024
    public let formatVersion: Int
    public let manifest: DSHMiniAppManifest
    public let assets: [String: Data]

    public init(manifest: DSHMiniAppManifest, assets: [String: Data]) {
        self.formatVersion = 1
        self.manifest = manifest
        self.assets = assets
    }

    /// Decode a model-generated package or a package read from a user-selected workspace file.
    public init(archive: Data) throws {
        guard archive.count <= Self.maximumArchiveBytes else { throw DSHMiniAppError.packageTooLarge }
        self = try JSONDecoder().decode(Self.self, from: archive)
        try validate()
    }

    public func archive() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let archive = try encoder.encode(self)
        guard archive.count <= Self.maximumArchiveBytes else { throw DSHMiniAppError.packageTooLarge }
        return archive
    }

    func validate() throws {
        guard formatVersion == 1, Self.isValidManifest(manifest) else {
            throw DSHMiniAppError.invalidManifest
        }
        guard Self.isValidAssetPath(manifest.entryPoint), Self.mimeType(for: manifest.entryPoint) == "text/html",
              let entry = assets[manifest.entryPoint], !entry.isEmpty else { throw DSHMiniAppError.missingEntryPoint }
        guard assets.count <= 128 else { throw DSHMiniAppError.packageTooLarge }
        var remaining = 6 * 1024 * 1024
        for (path, bytes) in assets {
            guard Self.isValidAssetPath(path) else { throw DSHMiniAppError.invalidAssetPath }
            guard bytes.count <= remaining else { throw DSHMiniAppError.packageTooLarge }
            remaining -= bytes.count
            guard let type = Self.mimeType(for: path) else { throw DSHMiniAppError.unsupportedAssetType }
            if type == "text/html", String(data: bytes, encoding: .utf8) == nil { throw DSHMiniAppError.invalidHTML }
        }
    }

    static func isValidManifest(_ manifest: DSHMiniAppManifest) -> Bool {
        isValidID(manifest.id) && manifest.version > 0 && manifest.name.utf8.count <= 160 &&
            !manifest.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            manifest.name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    static func isValidID(_ id: String) -> Bool {
        let bytes = id.utf8
        guard (1...64).contains(bytes.count), let first = bytes.first, isLowercaseOrDigit(first) else { return false }
        return bytes.allSatisfy { isLowercaseOrDigit($0) || $0 == 45 }
    }

    static func isValidAssetPath(_ path: String) -> Bool {
        guard (1...240).contains(path.utf8.count) else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { component in
            !component.isEmpty && component.first != "." && component.utf8.allSatisfy {
                isLowercaseOrDigit($0) || (65...90).contains($0) || [45, 46, 95].contains($0)
            }
        }
    }

    static func mimeType(for path: String) -> String? {
        switch (path as NSString).pathExtension.lowercased() {
        case "html": return "text/html"
        case "css": return "text/css"
        case "js": return "text/javascript"
        case "json": return "application/json"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "woff2": return "font/woff2"
        default: return nil
        }
    }

    private static func isLowercaseOrDigit(_ byte: UInt8) -> Bool {
        (97...122).contains(byte) || (48...57).contains(byte)
    }
}

/// A stable path that a host can map into its own deep link or Shortcut.
public struct DSHMiniAppRoute: Hashable, Sendable {
    private static let prefix = "/dsh-mini-apps/"
    public let id: String
    public var path: String { Self.prefix + id }

    public init(id: String) throws {
        guard DSHMiniAppPackage.isValidID(id) else { throw DSHMiniAppError.invalidManifest }
        self.id = id
    }

    public init?(path: String) {
        guard path.hasPrefix(Self.prefix),
              let route = try? Self(id: String(path.dropFirst(Self.prefix.count))) else { return nil }
        self = route
    }
}

/// Stores per-host Mini Apps outside the agent workspace. Mutations are serialized in the host process.
public actor DSHMiniAppStore {
    public static let shared = DSHMiniAppStore(scopeDirectory: nil)
    @MainActor private static var scopedStores: [String: DSHMiniAppStore] = [:]
    private let scopeDirectory: String?

    private init(scopeDirectory: String?) {
        self.scopeDirectory = scopeDirectory
    }

    /// Use a stable, opaque host account ID. Routing should resolve against the current account's store.
    @MainActor
    public static func scoped(to accountScope: String) throws -> DSHMiniAppStore {
        guard (1...256).contains(accountScope.utf8.count),
              !accountScope.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              accountScope.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw DSHMiniAppError.invalidAccountScope
        }
        let key = SHA256.hash(data: Data(accountScope.utf8)).map { String(format: "%02x", $0) }.joined()
        if let store = scopedStores[key] { return store }
        let store = DSHMiniAppStore(scopeDirectory: key)
        scopedStores[key] = store
        return store
    }

    @discardableResult
    public func install(_ package: DSHMiniAppPackage) throws -> DSHMiniAppRoute {
        let route = try DSHMiniAppRoute(id: package.manifest.id)
        let file = try file(for: route)
        guard !FileManager.default.fileExists(atPath: file.path) else { throw DSHMiniAppError.alreadyInstalled }
        try package.archive().write(to: file, options: .atomic)
        return route
    }

    @discardableResult
    public func update(_ package: DSHMiniAppPackage) throws -> DSHMiniAppRoute {
        let route = try DSHMiniAppRoute(id: package.manifest.id)
        let file = try file(for: route)
        let previous = try read(file, expectedID: route.id)
        guard package.manifest.version > previous.manifest.version else { throw DSHMiniAppError.versionMustIncrease }
        try package.archive().write(to: file, options: .atomic)
        return route
    }

    public func remove(_ route: DSHMiniAppRoute) throws {
        let file = try file(for: route)
        guard FileManager.default.fileExists(atPath: file.path) else { throw DSHMiniAppError.notInstalled }
        try FileManager.default.removeItem(at: file)
    }

    public func open(_ route: DSHMiniAppRoute) throws -> DSHMiniAppPackage {
        try read(file(for: route), expectedID: route.id)
    }

    public func list() throws -> [DSHMiniAppManifest] {
        try FileManager.default.contentsOfDirectory(at: directory(), includingPropertiesForKeys: nil)
            .compactMap { file in
                let id = file.deletingPathExtension().lastPathComponent
                guard file.pathExtension == "dshminiapp", DSHMiniAppPackage.isValidID(id) else { return nil }
                return try read(file, expectedID: id).manifest
            }
            .sorted { $0.id < $1.id }
    }

    private func directory() throws -> URL {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        let host = Bundle.main.bundleIdentifier ?? "dsh-ios-runtime"
        let base = support.appendingPathComponent(host, isDirectory: true)
            .appendingPathComponent("DSHMiniApps", isDirectory: true)
        let directory = scopeDirectory.map {
            base.appendingPathComponent("Accounts", isDirectory: true).appendingPathComponent($0, isDirectory: true)
        } ?? base
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }

    private func file(for route: DSHMiniAppRoute) throws -> URL {
        try directory().appendingPathComponent(route.id).appendingPathExtension("dshminiapp")
    }

    private func read(_ file: URL, expectedID: String) throws -> DSHMiniAppPackage {
        guard FileManager.default.fileExists(atPath: file.path) else { throw DSHMiniAppError.notInstalled }
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false else { throw DSHMiniAppError.invalidAssetPath }
        guard let size = values.fileSize, size <= DSHMiniAppPackage.maximumArchiveBytes else {
            throw DSHMiniAppError.packageTooLarge
        }
        let package = try DSHMiniAppPackage(archive: Data(contentsOf: file))
        guard package.manifest.id == expectedID else { throw DSHMiniAppError.invalidManifest }
        return package
    }
}
