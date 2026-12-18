import CryptoKit
import Foundation

public struct DSHSkillCatalog: Decodable, Sendable {
    public struct Entry: Decodable, Equatable, Sendable, Identifiable {
        public let id: String
        public let version: Int
        public let title: String
        public let summary: String
        public let archive: String
        public let sha256: String
        public let dependencies: [DSHSkillDependency]?
    }

    public let formatVersion: Int
    public let revision: Int
    /// Expiration as UTC Unix seconds.
    public let expiresAt: Int
    public let entries: [Entry]
}

public struct DSHSkillInstallPlan: Sendable {
    public struct Release: Equatable, Sendable, Identifiable {
        public let entry: DSHSkillCatalog.Entry
        public let installedVersion: Int?
        public var id: String { entry.id }
        public var changesVersion: Bool { installedVersion != entry.version }
    }

    public let packageIDs: [String]
    public let placement: DSHSkillPlacement
    public let releases: [Release]
    fileprivate let source: String
    fileprivate let revision: Int
}

/// A portable archive-set containing the signed catalog and the exact package bytes.
public struct DSHSkillPackageTransfer: Codable, Sendable {
    private static let maximumBytes = 6 * 1024 * 1024
    fileprivate let formatVersion: Int
    fileprivate let packageIDs: [String]
    fileprivate let signedCatalog: Data
    fileprivate let archives: [String: Data]

    fileprivate init(packageIDs: [String], signedCatalog: Data, archives: [String: Data]) {
        formatVersion = 1
        self.packageIDs = packageIDs
        self.signedCatalog = signedCatalog
        self.archives = archives
    }

    public init(archive: Data) throws {
        guard archive.count <= Self.maximumBytes else { throw DSHSkillCatalogError.tooLarge }
        self = try JSONDecoder().decode(Self.self, from: archive)
    }

    public func archive() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(self)
        guard bytes.count <= Self.maximumBytes else { throw DSHSkillCatalogError.tooLarge }
        return bytes
    }
}

public enum DSHSkillCatalogError: Error, LocalizedError, Equatable, Sendable {
    case invalidSource
    case invalidSigningKey
    case invalidResponse
    case tooLarge
    case signatureInvalid
    case catalogInvalid
    case catalogExpired
    case catalogRollback
    case catalogUnavailable
    case invalidCachePath
    case entryUnavailable
    case digestMismatch
    case packageMismatch
    case invalidDependencyGraph
    case releaseConflict(String)
    case stalePlan

    public var errorDescription: String? {
        switch self {
        case .invalidSource: "Use an HTTPS skill catalog URL."
        case .invalidSigningKey: "The skill catalog signing key is invalid."
        case .invalidResponse: "The skill catalog server returned an unexpected response."
        case .tooLarge: "The skill catalog response exceeds the size limit."
        case .signatureInvalid: "The skill catalog signature failed validation."
        case .catalogInvalid: "The skill catalog has an invalid format."
        case .catalogExpired: "The skill catalog has expired."
        case .catalogRollback: "The server returned an older or changed catalog revision."
        case .catalogUnavailable: "No verified catalog is cached."
        case .invalidCachePath: "The skill catalog cache path is invalid."
        case .entryUnavailable: "This release is no longer listed in the verified catalog."
        case .digestMismatch: "The downloaded skill archive failed its integrity check."
        case .packageMismatch: "The archive identity differs from the catalog entry."
        case .invalidDependencyGraph: "The selected skill releases have missing, mismatched, or circular dependencies."
        case .releaseConflict(let id): "The installed release of \(id) conflicts with this catalog."
        case .stalePlan: "The skill catalog or installed packages changed. Review a new installation plan."
        }
    }
}

/// Fetches and caches a publisher-signed catalog of DSH skill packages.
public actor DSHSkillCatalogSource {
    private struct Envelope: Decodable {
        let payload: Data
        let signature: Data
    }

    private static let catalogByteLimit = 256 * 1024
    private static let packageByteLimit = 512 * 1024
    private static let cacheLock = NSLock()
    private let endpoint: URL
    private let key: Curve25519.Signing.PublicKey
    private let cacheURL: URL
    private let fingerprint: String
    private let http = DSHCatalogHTTP()

    public init(endpoint: URL, signingKey: Data, cacheDirectory: URL) throws {
        guard let scheme = endpoint.scheme?.lowercased(), let host = endpoint.host?.lowercased(),
              scheme == "https" || (scheme == "http" && ["127.0.0.1", "::1", "[::1]"].contains(host)),
              endpoint.user == nil, endpoint.password == nil, endpoint.query == nil, endpoint.fragment == nil,
              !endpoint.hasDirectoryPath, cacheDirectory.isFileURL else { throw DSHSkillCatalogError.invalidSource }
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: signingKey) else {
            throw DSHSkillCatalogError.invalidSigningKey
        }
        self.endpoint = endpoint
        self.key = key
        let fingerprint = Self.digest(Data(endpoint.absoluteString.utf8) + signingKey)
        self.fingerprint = fingerprint
        self.cacheURL = cacheDirectory.appendingPathComponent("skill-catalog-\(fingerprint).json")
    }

    deinit { http.invalidate() }

    /// Refreshes the catalog from its pinned publisher. The previous cache survives download and validation errors.
    public func refresh() async throws -> DSHSkillCatalog {
        try remember(await read(endpoint, maximumBytes: Self.catalogByteLimit))
    }

    @discardableResult
    private func remember(_ data: Data) throws -> DSHSkillCatalog {
        let signed = try verify(data)
        try ensureCurrent(signed.catalog)
        return try Self.cacheLock.withLock {
            let previous: (catalog: DSHSkillCatalog, payload: Data, envelope: Data)?
            do {
                previous = try stored()
            } catch DSHSkillCatalogError.signatureInvalid, DSHSkillCatalogError.catalogInvalid, DSHSkillCatalogError.tooLarge {
                previous = nil
            }
            if let previous {
                guard previous.catalog.revision < signed.catalog.revision ||
                      (previous.catalog.revision == signed.catalog.revision && previous.payload == signed.payload) else {
                    throw DSHSkillCatalogError.catalogRollback
                }
            }
            try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: cacheURL, options: .atomic)
            return signed.catalog
        }
    }

    public func cached() throws -> DSHSkillCatalog {
        try Self.cacheLock.withLock {
            guard let signed = try stored() else { throw DSHSkillCatalogError.catalogUnavailable }
            try ensureCurrent(signed.catalog)
            return signed.catalog
        }
    }

    /// Downloads the release selected by the host and checks both signed metadata and the archive body.
    public func download(_ entry: DSHSkillCatalog.Entry) async throws -> DSHSkillPackage {
        try checkedPackage(await downloadBytes(entry), entry: entry)
    }

    private func downloadBytes(_ entry: DSHSkillCatalog.Entry) async throws -> Data {
        guard try cached().entries.contains(entry) else { throw DSHSkillCatalogError.entryUnavailable }
        let url = entry.archive.split(separator: "/").reduce(endpoint.deletingLastPathComponent()) { result, part in
            result.appendingPathComponent(String(part))
        }
        let archive = try await read(url, maximumBytes: Self.packageByteLimit)
        guard try cached().entries.contains(entry) else { throw DSHSkillCatalogError.entryUnavailable }
        return archive
    }

    @discardableResult
    public func install(
        _ entry: DSHSkillCatalog.Entry, using client: DSHClient, placement: DSHSkillPlacement = .user
    ) async throws -> DSHInstalledSkillCatalog {
        try await client.installSkillPackage(download(entry), placement: placement)
    }

    @discardableResult
    public func upgrade(
        _ entry: DSHSkillCatalog.Entry, using client: DSHClient, placement: DSHSkillPlacement = .user
    ) async throws -> DSHInstalledSkillCatalog {
        try await client.upgradeSkillPackage(download(entry), placement: placement)
    }

    /// Resolve one or more selected releases and their exact dependencies before user confirmation.
    public func preview(
        packageIDs: [String], using client: DSHClient, placement: DSHSkillPlacement = .user
    ) async throws -> DSHSkillInstallPlan {
        try await preview(packageIDs: packageIDs, in: cached(), using: client, placement: placement)
    }

    /// Download all resolved releases so the signed archive-set can be transferred through Files.
    public func stage(_ plan: DSHSkillInstallPlan) async throws -> DSHSkillPackageTransfer {
        try check(plan)
        var archives = [String: Data]()
        for release in plan.releases {
            let bytes = try await downloadBytes(release.entry)
            _ = try checkedPackage(bytes, entry: release.entry)
            archives[release.id] = bytes
        }
        try check(plan)
        let envelope = try Self.cacheLock.withLock {
            guard let signed = try stored(), signed.catalog.revision == plan.revision else {
                throw DSHSkillCatalogError.stalePlan
            }
            return signed.envelope
        }
        return DSHSkillPackageTransfer(packageIDs: plan.packageIDs, signedCatalog: envelope, archives: archives)
    }

    /// Verify a selected transfer against this configured publisher, without fetching anything.
    public func preview(
        transfer: DSHSkillPackageTransfer, using client: DSHClient, placement: DSHSkillPlacement = .user
    ) async throws -> DSHSkillInstallPlan {
        let catalog = try verifyTransfer(transfer)
        try remember(transfer.signedCatalog)
        return try await preview(packageIDs: transfer.packageIDs, in: catalog, using: client, placement: placement)
    }

    /// Perform the confirmed selection in one DSH transaction. A transfer supplies all bytes offline.
    @discardableResult
    public func apply(
        _ plan: DSHSkillInstallPlan, using client: DSHClient, transfer: DSHSkillPackageTransfer? = nil
    ) async throws -> DSHInstalledSkillCatalog {
        try check(plan)
        if let transfer {
            let supplied = try verifyTransfer(transfer)
            guard supplied.revision == plan.revision, transfer.packageIDs == plan.packageIDs,
                  try cached().entries == supplied.entries else { throw DSHSkillCatalogError.stalePlan }
        }
        let updated = try await preview(packageIDs: plan.packageIDs, using: client, placement: plan.placement)
        guard updated.revision == plan.revision, updated.releases == plan.releases else {
            throw DSHSkillCatalogError.stalePlan
        }
        var changes = [DSHClient.PlannedSkillRelease]()
        for release in plan.releases where release.changesVersion {
            let archive: Data
            if let transfer {
                guard let staged = transfer.archives[release.id] else { throw DSHSkillCatalogError.packageMismatch }
                archive = staged
            } else {
                archive = try await downloadBytes(release.entry)
            }
            changes.append(.init(package: try checkedPackage(archive, entry: release.entry),
                                 previousVersion: release.installedVersion, digest: release.entry.sha256))
        }
        try Task.checkCancellation()
        try check(plan)
        if changes.isEmpty { return try await client.installedSkillPackages() }
        return try await client.applySkillReleases(changes, catalogSource: fingerprint, placement: plan.placement)
    }

    private func preview(
        packageIDs: [String], in catalog: DSHSkillCatalog, using client: DSHClient, placement: DSHSkillPlacement
    ) async throws -> DSHSkillInstallPlan {
        let entries = try resolve(packageIDs, in: catalog)
        let installed = try await client.installedSkillPackages()
        let local = installed.packages.filter { $0.placement == placement }
        let releases: [DSHSkillInstallPlan.Release] = try entries.map { entry in
            let previous = local.first { $0.id == entry.id }
            if let previous, previous.catalogSource != fingerprint || previous.version > entry.version ||
                (previous.version == entry.version && previous.catalogDigest != entry.sha256) {
                throw DSHSkillCatalogError.releaseConflict(entry.id)
            }
            return .init(entry: entry, installedVersion: previous?.version)
        }
        let plan = DSHSkillInstallPlan(packageIDs: packageIDs.sorted(), placement: placement, releases: releases,
                                       source: fingerprint, revision: catalog.revision)
        try check(plan)
        return plan
    }

    private func check(_ plan: DSHSkillInstallPlan) throws {
        guard plan.source == fingerprint, try cached().revision == plan.revision else { throw DSHSkillCatalogError.stalePlan }
    }

    private func resolve(_ roots: [String], in catalog: DSHSkillCatalog) throws -> [DSHSkillCatalog.Entry] {
        guard (1...8).contains(roots.count), Set(roots).count == roots.count else {
            throw DSHSkillCatalogError.invalidDependencyGraph
        }
        let available = Dictionary(uniqueKeysWithValues: catalog.entries.map { ($0.id, $0) })
        var result = [DSHSkillCatalog.Entry]()
        var seen = Set<String>()
        var visiting = Set<String>()
        func visit(_ id: String, version: Int? = nil) throws {
            guard let entry = available[id], version == nil || entry.version == version, !visiting.contains(id) else {
                throw DSHSkillCatalogError.invalidDependencyGraph
            }
            if seen.contains(id) { return }
            guard seen.count < 8 else { throw DSHSkillCatalogError.invalidDependencyGraph }
            seen.insert(id)
            visiting.insert(id)
            for dependency in (entry.dependencies ?? []).sorted(by: { $0.id < $1.id }) {
                try visit(dependency.id, version: dependency.version)
            }
            visiting.remove(id)
            result.append(entry)
        }
        for root in roots.sorted() { try visit(root) }
        return result
    }

    private func verifyTransfer(_ transfer: DSHSkillPackageTransfer) throws -> DSHSkillCatalog {
        guard transfer.formatVersion == 1 else { throw DSHSkillCatalogError.catalogInvalid }
        let catalog = try verify(transfer.signedCatalog).catalog
        try ensureCurrent(catalog)
        let entries = try resolve(transfer.packageIDs, in: catalog)
        guard Set(entries.map(\.id)) == Set(transfer.archives.keys) else { throw DSHSkillCatalogError.packageMismatch }
        for entry in entries {
            guard let bytes = transfer.archives[entry.id] else { throw DSHSkillCatalogError.packageMismatch }
            _ = try checkedPackage(bytes, entry: entry)
        }
        return catalog
    }

    private func checkedPackage(_ bytes: Data, entry: DSHSkillCatalog.Entry) throws -> DSHSkillPackage {
        guard bytes.count <= Self.packageByteLimit else { throw DSHSkillCatalogError.tooLarge }
        guard Self.digest(bytes) == entry.sha256 else { throw DSHSkillCatalogError.digestMismatch }
        // Reject extra archive content before Swift decoding can discard unrecognized keys.
        guard let document = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              Set(document.keys).isSubset(of: ["formatVersion", "id", "version", "skills", "dependencies"]),
              let skills = document["skills"] as? [[String: Any]],
              skills.allSatisfy({ skill in
                  Set(skill.keys).isSubset(of: ["markdown", "resources"]) &&
                    ((skill["resources"] as? [[String: Any]]) ?? []).allSatisfy { Set($0.keys) == ["path", "text"] }
              }),
              ((document["dependencies"] as? [[String: Any]]) ?? []).allSatisfy({ Set($0.keys) == ["id", "version"] }) else {
            throw DSHSkillCatalogError.packageMismatch
        }
        let package = try DSHSkillPackage(archive: bytes)
        guard package.formatVersion == 1, package.id == entry.id, package.version == entry.version,
              (package.dependencies ?? []).sorted(by: { $0.id < $1.id }) ==
                (entry.dependencies ?? []).sorted(by: { $0.id < $1.id }) else {
            throw DSHSkillCatalogError.packageMismatch
        }
        return package
    }

    private func stored() throws -> (catalog: DSHSkillCatalog, payload: Data, envelope: Data)? {
        do {
            let values = try cacheURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize else {
                throw DSHSkillCatalogError.invalidCachePath
            }
            guard size <= Self.catalogByteLimit else { throw DSHSkillCatalogError.tooLarge }
            let data = try Data(contentsOf: cacheURL)
            let signed = try verify(data)
            return (signed.catalog, signed.payload, data)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch CocoaError.fileNoSuchFile {
            return nil
        }
    }

    private func verify(_ bytes: Data) throws -> (catalog: DSHSkillCatalog, payload: Data) {
        guard bytes.count <= Self.catalogByteLimit else { throw DSHSkillCatalogError.tooLarge }
        let decoder = JSONDecoder()
        guard let envelope = try? decoder.decode(Envelope.self, from: bytes),
              key.isValidSignature(envelope.signature, for: envelope.payload) else { throw DSHSkillCatalogError.signatureInvalid }
        guard let catalog = try? decoder.decode(DSHSkillCatalog.self, from: envelope.payload),
              catalog.formatVersion == 1, catalog.revision > 0, catalog.expiresAt > 0,
              catalog.entries.count <= 512, Set(catalog.entries.map(\.id)).count == catalog.entries.count,
              catalog.entries.allSatisfy(Self.isValidEntry) else { throw DSHSkillCatalogError.catalogInvalid }
        return (catalog, envelope.payload)
    }

    private func ensureCurrent(_ catalog: DSHSkillCatalog) throws {
        guard Double(catalog.expiresAt) > Date().timeIntervalSince1970 else { throw DSHSkillCatalogError.catalogExpired }
    }

    private func read(_ url: URL, maximumBytes: Int) async throws -> Data {
        do { return try await http.read(url, maximumBytes: maximumBytes) }
        catch DSHCatalogHTTP.Failure.invalidResponse { throw DSHSkillCatalogError.invalidResponse }
        catch DSHCatalogHTTP.Failure.tooLarge { throw DSHSkillCatalogError.tooLarge }
    }

    private static func isValidEntry(_ entry: DSHSkillCatalog.Entry) -> Bool {
        let parts = entry.archive.split(separator: "/", omittingEmptySubsequences: false)
        let dependencies = entry.dependencies ?? []
        return validID(entry.id) && dependencies.count <= 8 && Set(dependencies.map(\.id)).count == dependencies.count &&
            dependencies.allSatisfy { validID($0.id) && $0.id != entry.id && $0.version > 0 } &&
            entry.version > 0 && !entry.title.isEmpty && entry.title.utf8.count <= 160 &&
            entry.summary.utf8.count <= 2048 && entry.sha256.utf8.count == 64 &&
            entry.sha256.utf8.allSatisfy { (97...102).contains($0) || (48...57).contains($0) } &&
            entry.archive.utf8.count <= 256 && entry.archive.hasSuffix(".json") &&
            parts.allSatisfy { part in
                !part.isEmpty && part != "." && part != ".." && part.utf8.allSatisfy { byte in
                    (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) ||
                        [45, 46, 95].contains(byte)
                }
            }
    }

    private static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64 && id.split(separator: "-", omittingEmptySubsequences: false).allSatisfy { segment in
            !segment.isEmpty && segment.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
