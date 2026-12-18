import CryptoKit
import DSHRuntime
import Foundation

public struct DSHQuickJSPluginCatalog: Decodable, Sendable {
    public struct Entry: Decodable, Equatable, Identifiable, Sendable {
        public let id: String
        public let version: String
        public let description: String
        public let archive: String
        public let sha256: String
        public let bytes: Int
        public let minimumAge: Int
        public let universalLink: URL

        public func isAvailable(viewerAge: Int?) -> Bool {
            Self.allows(minimumAge: minimumAge, viewerAge: viewerAge)
        }

        static func allows(minimumAge: Int, viewerAge: Int?) -> Bool {
            minimumAge == 0 || (viewerAge ?? -1) >= minimumAge
        }
    }

    public let revision: Int
    /// Expiration time in UTC Unix seconds.
    public let expiresAt: Int
    public let entries: [Entry]

    fileprivate let kind: String
    fileprivate let formatVersion: Int
}

public enum DSHQuickJSPluginCatalogError: Error, Equatable, LocalizedError, Sendable {
    case invalidSource, invalidSigningKey, invalidResponse, tooLarge, invalidCatalog, invalidSignature
    case expiredCatalog, catalogUnavailable, catalogRollback, entryUnavailable, ageRestricted
    case invalidArchive, staleReview, publisherConflict

    public var errorDescription: String? {
        switch self {
        case .invalidSource: "Use an HTTPS catalog URL and a trusted HTTPS link origin."
        case .invalidSigningKey: "The publisher signing key is invalid."
        case .invalidResponse: "The catalog server returned an unexpected response."
        case .tooLarge: "The catalog or plug-in archive exceeded its size limit."
        case .invalidCatalog: "The signed JavaScript plug-in catalog has an invalid format."
        case .invalidSignature: "The JavaScript plug-in catalog signature failed validation."
        case .expiredCatalog: "The JavaScript plug-in catalog has expired."
        case .catalogUnavailable: "Refresh the JavaScript plug-in catalog first."
        case .catalogRollback: "The publisher returned an older or conflicting catalog or release."
        case .entryUnavailable: "This release is unavailable in the current catalog."
        case .ageRestricted: "This plug-in requires an eligible account age."
        case .invalidArchive: "The JavaScript plug-in archive differs from its signed listing."
        case .staleReview: "The catalog or release changed. Review the current entry again."
        case .publisherConflict: "This plug-in ID is already installed from another source."
        }
    }
}

/// The host supplies the trusted Ed25519 pin and associated link origin. Use a private cache directory.
/// The host controls distribution policy and provides the account's declared or verified age.
public actor DSHQuickJSPluginCatalogSource {
    public nonisolated let publisherFingerprint: String

    private let endpoint: URL
    private let cache: DSHQuickJSPluginCatalogCache
    private let http = DSHCatalogHTTP()

    public init(endpoint: URL, signingKey: Data, universalLinkOrigin: URL, cacheDirectory: URL,
                allowLoopbackHTTP: Bool = false) throws {
        let allowedLoopback: Bool
        #if DEBUG
        allowedLoopback = allowLoopbackHTTP
        #else
        allowedLoopback = false
        #endif
        guard var source = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              let host = source.host?.lowercased(), !host.isEmpty,
              source.scheme == "https" || (allowedLoopback && source.scheme == "http" && ["127.0.0.1", "::1", "[::1]"].contains(host)),
              source.user == nil, source.password == nil, source.query == nil, source.fragment == nil,
              source.percentEncodedPath.hasPrefix("/"),
              Self.isRelativePath(String(source.percentEncodedPath.dropFirst())),
              var link = URLComponents(url: universalLinkOrigin, resolvingAgainstBaseURL: false),
              link.scheme == "https", let linkHost = link.host?.lowercased(), !linkHost.isEmpty, link.port == nil,
              link.user == nil, link.password == nil, link.query == nil, link.fragment == nil,
              link.percentEncodedPath.isEmpty || link.percentEncodedPath == "/", cacheDirectory.isFileURL else {
            throw DSHQuickJSPluginCatalogError.invalidSource
        }
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: signingKey) else {
            throw DSHQuickJSPluginCatalogError.invalidSigningKey
        }
        source.host = host
        link.host = linkHost
        link.path = ""
        guard let catalogURL = source.url, let linkOrigin = link.url else { throw DSHQuickJSPluginCatalogError.invalidSource }
        let fingerprint = Self.digest(Data("dsh-quickjs-plugin-catalog\n\(catalogURL.absoluteString)\n\(linkOrigin.absoluteString)\n".utf8) + signingKey)
        publisherFingerprint = fingerprint
        self.endpoint = catalogURL
        cache = DSHQuickJSPluginCatalogCache(publisher: fingerprint, key: key, linkOrigin: linkOrigin,
                                            file: cacheDirectory.appendingPathComponent("quickjs-catalog-\(fingerprint).json"))
    }

    deinit { http.invalidate() }

    @discardableResult
    public func refresh() async throws -> DSHQuickJSPluginCatalog {
        let data = try await read(endpoint, maximumBytes: DSHQuickJSPluginCatalogCache.maximumBytes)
        try Task.checkCancellation()
        return try cache.remember(data)
    }

    public func cached() throws -> DSHQuickJSPluginCatalog { try cache.current() }

    /// Fetches only the exact selected release and snapshots its fully viewable source for review.
    public func preview(_ entry: DSHQuickJSPluginCatalog.Entry, viewerAge: Int? = nil,
                        using store: DSHQuickJSPluginStore) async throws -> DSHQuickJSPluginStore.Review {
        let catalog = try cached()
        guard catalog.entries.contains(entry) else { throw DSHQuickJSPluginCatalogError.entryUnavailable }
        guard entry.isAvailable(viewerAge: viewerAge) else { throw DSHQuickJSPluginCatalogError.ageRestricted }
        let authorization = DSHQuickJSPluginCatalogAuthorization(cache: cache, entry: entry, revision: catalog.revision)
        let archiveURL = entry.archive.split(separator: "/").reduce(endpoint.deletingLastPathComponent()) {
            $0.appendingPathComponent(String($1), isDirectory: false)
        }
        guard endpoint.scheme == archiveURL.scheme, endpoint.host == archiveURL.host, endpoint.port == archiveURL.port else {
            throw DSHQuickJSPluginCatalogError.invalidArchive
        }
        let bytes = try await read(archiveURL, maximumBytes: entry.bytes)
        guard bytes.count == entry.bytes, Self.digest(bytes) == entry.sha256,
              let package = try? DSHQuickJSPluginPackage(archive: bytes), package.id == entry.id,
              package.version == entry.version, package.description == entry.description else {
            throw DSHQuickJSPluginCatalogError.invalidArchive
        }
        try Task.checkCancellation()
        let review = try await store.preview(package, authorization: authorization)
        return try authorization.withCurrent(viewerAge: viewerAge) { review }
    }

    private func read(_ url: URL, maximumBytes: Int) async throws -> Data {
        do { return try await http.read(url, maximumBytes: maximumBytes) }
        catch DSHCatalogHTTP.Failure.invalidResponse { throw DSHQuickJSPluginCatalogError.invalidResponse }
        catch DSHCatalogHTTP.Failure.tooLarge { throw DSHQuickJSPluginCatalogError.tooLarge }
    }

    fileprivate static func isRelativePath(_ path: String) -> Bool {
        guard (1...240).contains(path.utf8.count) else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        return components.count <= 8 && components.allSatisfy { component in
            (1...128).contains(component.utf8.count) && component != "." && component != ".." && component.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
            }
        }
    }

    fileprivate static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

struct DSHQuickJSPluginCatalogAuthorization: Sendable {
    fileprivate let cache: DSHQuickJSPluginCatalogCache
    let entry: DSHQuickJSPluginCatalog.Entry
    fileprivate let revision: Int

    var publisher: String { cache.publisher }

    /// Serializes publish and install across source instances sharing a cache.
    func withCurrent<T>(viewerAge: Int?, _ body: () throws -> T) throws -> T {
        guard entry.isAvailable(viewerAge: viewerAge) else { throw DSHQuickJSPluginCatalogError.ageRestricted }
        return try cache.withCurrent(entry: entry, revision: revision, body)
    }
}

fileprivate struct DSHQuickJSPluginCatalogCache: Sendable {
    private struct Envelope: Decodable {
        let payload: Data
        let signature: Data
    }

    static let maximumBytes = 256 * 1024
    private static let lock = NSLock()

    let publisher: String
    let key: Curve25519.Signing.PublicKey
    let linkOrigin: URL
    let file: URL

    func remember(_ bytes: Data) throws -> DSHQuickJSPluginCatalog {
        try Self.lock.withLock {
            let next = try decode(bytes)
            try ensureCurrent(next.catalog)
            if let previous = try stored() {
                guard next.catalog.revision >= previous.catalog.revision else { throw DSHQuickJSPluginCatalogError.catalogRollback }
                if next.catalog.revision == previous.catalog.revision {
                    guard next.payload == previous.payload else { throw DSHQuickJSPluginCatalogError.catalogRollback }
                    return previous.catalog
                }
                try checkReleaseVersions(previous: previous.catalog, next: next.catalog)
            }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try bytes.write(to: file, options: .atomic)
            return next.catalog
        }
    }

    func current() throws -> DSHQuickJSPluginCatalog { try Self.lock.withLock { try currentUnlocked() } }

    func withCurrent<T>(entry: DSHQuickJSPluginCatalog.Entry, revision: Int, _ body: () throws -> T) throws -> T {
        try Self.lock.withLock {
            let catalog = try currentUnlocked()
            guard catalog.revision == revision, catalog.entries.contains(entry) else { throw DSHQuickJSPluginCatalogError.staleReview }
            return try body()
        }
    }

    private func currentUnlocked() throws -> DSHQuickJSPluginCatalog {
        guard let signed = try stored() else { throw DSHQuickJSPluginCatalogError.catalogUnavailable }
        try ensureCurrent(signed.catalog)
        return signed.catalog
    }

    private func stored() throws -> (catalog: DSHQuickJSPluginCatalog, payload: Data)? {
        do {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize else {
                throw DSHQuickJSPluginCatalogError.invalidCatalog
            }
            guard size <= Self.maximumBytes else { throw DSHQuickJSPluginCatalogError.tooLarge }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            return try decode(handle.read(upToCount: Self.maximumBytes + 1) ?? Data())
        } catch CocoaError.fileReadNoSuchFile { return nil }
        catch CocoaError.fileNoSuchFile { return nil }
    }

    private func decode(_ bytes: Data) throws -> (catalog: DSHQuickJSPluginCatalog, payload: Data) {
        guard bytes.count <= Self.maximumBytes else { throw DSHQuickJSPluginCatalogError.tooLarge }
        let decoder = JSONDecoder()
        guard let envelope = try? decoder.decode(Envelope.self, from: bytes), envelope.signature.count == 64,
              key.isValidSignature(envelope.signature, for: envelope.payload) else { throw DSHQuickJSPluginCatalogError.invalidSignature }
        guard let fields = (try? JSONSerialization.jsonObject(with: envelope.payload)) as? [String: Any],
              Set(fields.keys) == ["kind", "formatVersion", "revision", "expiresAt", "entries"],
              let entries = fields["entries"] as? [[String: Any]],
              entries.count <= 200,
              entries.allSatisfy({ Set($0.keys) == ["id", "version", "description", "archive", "sha256", "bytes", "minimumAge", "universalLink"] }),
              let catalog = try? decoder.decode(DSHQuickJSPluginCatalog.self, from: envelope.payload),
              catalog.kind == "dsh-quickjs-plugin-catalog", catalog.formatVersion == 1, catalog.revision > 0, catalog.expiresAt > 0,
              Set(catalog.entries.map(\.id)).count == catalog.entries.count,
              Set(catalog.entries.map(\.archive)).count == catalog.entries.count,
              catalog.entries.allSatisfy(validEntry) else { throw DSHQuickJSPluginCatalogError.invalidCatalog }
        return (catalog, envelope.payload)
    }

    private func ensureCurrent(_ catalog: DSHQuickJSPluginCatalog) throws {
        guard Double(catalog.expiresAt) > Date().timeIntervalSince1970 else { throw DSHQuickJSPluginCatalogError.expiredCatalog }
    }

    private func validEntry(_ entry: DSHQuickJSPluginCatalog.Entry) -> Bool {
        DSHQuickJSPluginPackage.validMetadata(id: entry.id, version: entry.version, description: entry.description) &&
        entry.archive.hasSuffix(".json") && DSHQuickJSPluginCatalogSource.isRelativePath(entry.archive) &&
        (1...DSHQuickJSPluginPackage.maximumArchiveBytes).contains(entry.bytes) && (0...18).contains(entry.minimumAge) &&
        entry.sha256.utf8.count == 64 && entry.sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } &&
        entry.universalLink.absoluteString == "\(linkOrigin.absoluteString)/plugins/\(entry.id)"
    }

    private func checkReleaseVersions(previous: DSHQuickJSPluginCatalog, next: DSHQuickJSPluginCatalog) throws {
        let previousEntries = Dictionary(uniqueKeysWithValues: previous.entries.map { ($0.id, $0) })
        for entry in next.entries {
            guard let old = previousEntries[entry.id] else { continue }
            guard let oldParts = DSHQuickJSPluginPackage.versionParts(old.version),
                  let newParts = DSHQuickJSPluginPackage.versionParts(entry.version),
                  oldParts.lexicographicallyPrecedes(newParts) ||
                    (entry.version == old.version && entry.sha256 == old.sha256 && entry.bytes == old.bytes &&
                     entry.description == old.description && entry.minimumAge == old.minimumAge) else {
                throw DSHQuickJSPluginCatalogError.catalogRollback
            }
        }
    }
}
