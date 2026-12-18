import CryptoKit
import Foundation

public struct DSHMiniAppCatalog: Decodable, Sendable {
    public struct Entry: Decodable, Equatable, Identifiable, Sendable {
        public let manifest: DSHMiniAppManifest
        public let summary: String
        public let minimumAge: Int
        public let universalLink: URL
        public var id: String { manifest.id }

        fileprivate let archive: String
        fileprivate let sha256: String

        public func isAvailable(viewerAge: Int?) -> Bool {
            minimumAge == 0 || (viewerAge ?? -1) >= minimumAge
        }
    }

    public let revision: Int
    /// UTC Unix seconds.
    public let expiresAt: Int
    public let entries: [Entry]

    fileprivate let kind: String
    fileprivate let formatVersion: Int
}

public struct DSHMiniAppInstallReview: Sendable {
    public let entry: DSHMiniAppCatalog.Entry
    public let installedVersion: Int?

    fileprivate let publisher: String
    fileprivate let account: String
    fileprivate let revision: Int
}

public enum DSHMiniAppCatalogError: Error, Equatable, LocalizedError, Sendable {
    case invalidSource, invalidSigningKey, invalidResponse, tooLarge, invalidCatalog, invalidSignature
    case expiredCatalog, catalogUnavailable, catalogRollback, entryUnavailable, ageRestricted
    case invalidArchive, staleReview, versionNotNewer

    public var errorDescription: String? {
        switch self {
        case .invalidSource: "Use an HTTPS catalog and a valid HTTPS Mini App link origin."
        case .invalidSigningKey: "The publisher signing key is invalid."
        case .invalidResponse: "The catalog server returned an unexpected response."
        case .tooLarge: "The catalog or archive exceeded its size limit."
        case .invalidCatalog: "The signed Mini App catalog is invalid."
        case .invalidSignature: "The Mini App catalog signature failed validation."
        case .expiredCatalog: "The Mini App catalog has expired."
        case .catalogUnavailable: "Refresh the publisher's catalog first."
        case .catalogRollback: "The publisher returned an older or changed catalog revision."
        case .entryUnavailable: "The Mini App is unavailable in the current catalog."
        case .ageRestricted: "The current account does not meet this Mini App's age rating."
        case .invalidArchive: "The Mini App archive does not match the signed listing."
        case .staleReview: "The catalog, account, or installed release changed. Review the installation again."
        case .versionNotNewer: "This version is already installed or older than the installed release."
        }
    }
}

/// The host supplies the trusted publisher key, associated link origin, and current account.
public actor DSHMiniAppCatalogSource {
    private let endpoint: URL
    private let cache: DSHMiniAppCatalogCache
    private let http = DSHCatalogHTTP()

    public init(endpoint: URL, signingKey: Data, universalLinkOrigin: URL, cacheDirectory: URL) throws {
        let loopback = ["127.0.0.1", "::1", "[::1]"]
        guard let source = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              let host = source.host, !host.isEmpty,
              source.scheme == "https" || (source.scheme == "http" && loopback.contains(host)),
              source.user == nil, source.password == nil, source.query == nil, source.fragment == nil,
              !endpoint.path.isEmpty, !endpoint.hasDirectoryPath,
              var link = URLComponents(url: universalLinkOrigin, resolvingAgainstBaseURL: false),
              link.scheme == "https", let linkHost = link.host, !linkHost.isEmpty, link.port == nil,
              link.user == nil, link.password == nil, link.query == nil, link.fragment == nil,
              link.path.isEmpty || link.path == "/", cacheDirectory.isFileURL else {
            throw DSHMiniAppCatalogError.invalidSource
        }
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: signingKey) else {
            throw DSHMiniAppCatalogError.invalidSigningKey
        }
        link.host = linkHost.lowercased()
        link.path = ""
        guard let linkOrigin = link.url else { throw DSHMiniAppCatalogError.invalidSource }
        self.endpoint = endpoint
        let publisher = Self.digest(Data("\(endpoint.absoluteString)\n\(linkOrigin.absoluteString)\n".utf8) + signingKey)
        cache = DSHMiniAppCatalogCache(publisher: publisher, key: key, linkOrigin: linkOrigin,
                                       file: cacheDirectory.appendingPathComponent("mini-app-\(publisher).json"))
    }

    deinit { http.invalidate() }

    @discardableResult
    public func refresh() async throws -> DSHMiniAppCatalog {
        let bytes = try await read(endpoint, maximumBytes: DSHMiniAppCatalogCache.maximumBytes)
        try Task.checkCancellation()
        return try cache.remember(bytes)
    }

    public func cached() throws -> DSHMiniAppCatalog { try cache.current() }

    /// Only links listed in the current verified catalog are resolved by this source.
    public func route(for universalLink: URL, viewerAge: Int? = nil) throws -> DSHMiniAppRoute? {
        guard let entry = try cached().entries.first(where: { $0.universalLink.absoluteString == universalLink.absoluteString }),
              entry.isAvailable(viewerAge: viewerAge) else { return nil }
        return try DSHMiniAppRoute(id: entry.id)
    }

    public func installationStore(for accountID: String) async throws -> DSHMiniAppStore {
        try await store(account: Self.accountKey(accountID))
    }

    /// Reads only verified metadata and local installation state. The archive is fetched after approval.
    public func preview(id: String, accountID: String, viewerAge: Int? = nil) async throws -> DSHMiniAppInstallReview {
        let catalog = try cached()
        guard let entry = catalog.entries.first(where: { $0.id == id }) else { throw DSHMiniAppCatalogError.entryUnavailable }
        guard entry.isAvailable(viewerAge: viewerAge) else { throw DSHMiniAppCatalogError.ageRestricted }
        let account = try Self.accountKey(accountID)
        let store = try await store(account: account)
        let version = try await store.catalogVersion(DSHMiniAppRoute(id: id))
        guard version.map({ $0 < entry.manifest.version }) ?? true else { throw DSHMiniAppCatalogError.versionNotNewer }
        let review = DSHMiniAppInstallReview(entry: entry, installedVersion: version, publisher: cache.publisher,
                                             account: account, revision: catalog.revision)
        try cache.withCurrentReview(review) {}
        return review
    }

    /// Call after confirming the selected release. A concurrent catalog or installation change invalidates the review.
    @discardableResult
    public func install(_ review: DSHMiniAppInstallReview, accountID: String,
                        viewerAge: Int? = nil) async throws -> DSHMiniAppRoute {
        let account = try Self.accountKey(accountID)
        guard account == review.account else { throw DSHMiniAppCatalogError.staleReview }
        guard review.entry.isAvailable(viewerAge: viewerAge) else { throw DSHMiniAppCatalogError.ageRestricted }
        try cache.withCurrentReview(review) {}
        let store = try await store(account: account)
        let before = try await store.catalogVersion(DSHMiniAppRoute(id: review.entry.id))
        guard before == review.installedVersion else { throw DSHMiniAppCatalogError.staleReview }
        try cache.withCurrentReview(review) {}
        let url = review.entry.archive.split(separator: "/").reduce(endpoint.deletingLastPathComponent()) {
            $0.appendingPathComponent(String($1))
        }
        let bytes = try await read(url, maximumBytes: DSHMiniAppPackage.maximumArchiveBytes)
        guard Self.digest(bytes) == review.entry.sha256,
              let package = try? DSHMiniAppPackage(archive: bytes), package.manifest == review.entry.manifest else {
            throw DSHMiniAppCatalogError.invalidArchive
        }
        try Task.checkCancellation()
        return try await store.applyCatalogInstall(package, review: review, cache: cache)
    }

    private func store(account: String) async throws -> DSHMiniAppStore {
        try await DSHMiniAppStore.scoped(to: "catalog-\(cache.publisher)-\(account)")
    }

    private func read(_ url: URL, maximumBytes: Int) async throws -> Data {
        do { return try await http.read(url, maximumBytes: maximumBytes) }
        catch DSHCatalogHTTP.Failure.invalidResponse { throw DSHMiniAppCatalogError.invalidResponse }
        catch DSHCatalogHTTP.Failure.tooLarge { throw DSHMiniAppCatalogError.tooLarge }
    }

    private static func accountKey(_ id: String) throws -> String {
        guard (1...256).contains(id.utf8.count),
              !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              id.rangeOfCharacter(from: .controlCharacters) == nil else { throw DSHMiniAppError.invalidAccountScope }
        return digest(Data(id.utf8))
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

fileprivate struct DSHMiniAppCatalogCache: Sendable {
    struct Envelope: Decodable {
        let payload: Data
        let signature: Data
    }

    static let maximumBytes = 256 * 1024
    private static let lock = NSLock()

    let publisher: String
    let key: Curve25519.Signing.PublicKey
    let linkOrigin: URL
    let file: URL

    func remember(_ bytes: Data) throws -> DSHMiniAppCatalog {
        try Self.lock.withLock {
            let next = try decode(bytes)
            try ensureCurrent(next.catalog)
            if let previous = try stored() {
                guard next.catalog.revision > previous.catalog.revision ||
                      (next.catalog.revision == previous.catalog.revision && next.payload == previous.payload) else {
                    throw DSHMiniAppCatalogError.catalogRollback
                }
            }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try bytes.write(to: file, options: .atomic)
            return next.catalog
        }
    }

    func current() throws -> DSHMiniAppCatalog { try Self.lock.withLock { try currentUnlocked() } }

    func withCurrentReview<T>(_ review: DSHMiniAppInstallReview, _ body: () throws -> T) throws -> T {
        try Self.lock.withLock {
            let catalog = try currentUnlocked()
            guard publisher == review.publisher, catalog.revision == review.revision,
                  catalog.entries.contains(review.entry) else { throw DSHMiniAppCatalogError.staleReview }
            return try body()
        }
    }

    private func currentUnlocked() throws -> DSHMiniAppCatalog {
        guard let signed = try stored() else { throw DSHMiniAppCatalogError.catalogUnavailable }
        try ensureCurrent(signed.catalog)
        return signed.catalog
    }

    private func stored() throws -> (catalog: DSHMiniAppCatalog, payload: Data)? {
        do {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize else {
                throw DSHMiniAppCatalogError.invalidCatalog
            }
            guard size <= Self.maximumBytes else { throw DSHMiniAppCatalogError.tooLarge }
            return try decode(Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile { return nil }
        catch CocoaError.fileNoSuchFile { return nil }
    }

    private func decode(_ bytes: Data) throws -> (catalog: DSHMiniAppCatalog, payload: Data) {
        guard bytes.count <= Self.maximumBytes else { throw DSHMiniAppCatalogError.tooLarge }
        let decoder = JSONDecoder()
        guard let envelope = try? decoder.decode(Envelope.self, from: bytes),
              key.isValidSignature(envelope.signature, for: envelope.payload) else { throw DSHMiniAppCatalogError.invalidSignature }
        guard let catalog = try? decoder.decode(DSHMiniAppCatalog.self, from: envelope.payload),
              catalog.kind == "dsh-mini-app-catalog", catalog.formatVersion == 1, catalog.revision > 0,
              catalog.expiresAt > 0, catalog.entries.count <= 200,
              Set(catalog.entries.map(\.id)).count == catalog.entries.count,
              catalog.entries.allSatisfy(validEntry) else { throw DSHMiniAppCatalogError.invalidCatalog }
        return (catalog, envelope.payload)
    }

    private func ensureCurrent(_ catalog: DSHMiniAppCatalog) throws {
        guard Double(catalog.expiresAt) > Date().timeIntervalSince1970 else { throw DSHMiniAppCatalogError.expiredCatalog }
    }

    private func validEntry(_ entry: DSHMiniAppCatalog.Entry) -> Bool {
        guard DSHMiniAppPackage.isValidManifest(entry.manifest),
              DSHMiniAppPackage.isValidAssetPath(entry.manifest.entryPoint),
              DSHMiniAppPackage.mimeType(for: entry.manifest.entryPoint) == "text/html",
              (0...18).contains(entry.minimumAge), entry.summary.utf8.count <= 2048,
              !entry.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              entry.archive.hasSuffix(".json"), DSHMiniAppPackage.isValidAssetPath(entry.archive),
              entry.sha256.utf8.count == 64, entry.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let route = try? DSHMiniAppRoute(id: entry.id) else { return false }
        return entry.universalLink.absoluteString == linkOrigin.absoluteString + route.path
    }
}

extension DSHMiniAppStore {
    fileprivate func catalogVersion(_ route: DSHMiniAppRoute) throws -> Int? {
        do { return try open(route).manifest.version }
        catch DSHMiniAppError.notInstalled { return nil }
    }

    fileprivate func applyCatalogInstall(_ package: DSHMiniAppPackage, review: DSHMiniAppInstallReview,
                                         cache: DSHMiniAppCatalogCache) throws -> DSHMiniAppRoute {
        try cache.withCurrentReview(review) {
            try Task.checkCancellation()
            let route = try DSHMiniAppRoute(id: package.manifest.id)
            let version = try catalogVersion(route)
            guard version == review.installedVersion else { throw DSHMiniAppCatalogError.staleReview }
            return try version == nil ? install(package) : update(package)
        }
    }
}
