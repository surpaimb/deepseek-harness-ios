import CryptoKit
import DSHRuntime
import Foundation

public enum DSHQuickJSPluginError: Error, LocalizedError, Equatable, Sendable {
    case invalidPackage, invalidStorage, invalidState, staleReview, versionConflict, catalogFull

    public var errorDescription: String? {
        switch self {
        case .invalidPackage: "Provide a valid local JavaScript plug-in package."
        case .invalidStorage: "Use a private account directory separate from the workspace."
        case .invalidState: "The saved JavaScript plug-in catalog could not be verified."
        case .staleReview: "The JavaScript plug-in changed. Review its current entry."
        case .versionConflict: "Choose a newer version of the JavaScript plug-in."
        case .catalogFull: "The local JavaScript plug-in catalog is full."
        }
    }
}

/// One versioned, dependency-free script. Its source is available for review before installation.
public struct DSHQuickJSPluginPackage: Codable, Equatable, Sendable {
    static let maximumArchiveBytes = 400 * 1024
    private enum CodingKeys: String, CodingKey, CaseIterable { case formatVersion, id, version, description, source }

    public let formatVersion: Int
    public let id: String
    public let version: String
    public let description: String
    public let source: String

    public init(id: String, version: String, description: String, source: String) throws {
        guard Self.validMetadata(id: id, version: version, description: description),
              (1...64 * 1024).contains(source.utf8.count), !source.utf8.contains(0) else {
            throw DSHQuickJSPluginError.invalidPackage
        }
        formatVersion = 1
        self.id = id
        self.version = version
        self.description = description
        self.source = source
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard try fields.decode(Int.self, forKey: .formatVersion) == 1 else { throw DSHQuickJSPluginError.invalidPackage }
        try self.init(id: fields.decode(String.self, forKey: .id), version: fields.decode(String.self, forKey: .version),
                      description: fields.decode(String.self, forKey: .description), source: fields.decode(String.self, forKey: .source))
    }

    public init(archive: Data) throws {
        guard archive.count <= Self.maximumArchiveBytes, String(data: archive, encoding: .utf8) != nil,
              let fields = (try? JSONSerialization.jsonObject(with: archive)) as? [String: Any],
              Set(fields.keys) == Set(CodingKeys.allCases.map(\.rawValue)) else { throw DSHQuickJSPluginError.invalidPackage }
        guard let package = try? JSONDecoder().decode(Self.self, from: archive) else { throw DSHQuickJSPluginError.invalidPackage }
        self = package
    }

    public func archive() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    fileprivate func digest() throws -> String {
        SHA256.hash(data: try archive()).map { String(format: "%02x", $0) }.joined()
    }

    static func validMetadata(id: String, version: String, description: String) -> Bool {
        let parts = id.utf8
        guard (1...32).contains(parts.count), let first = parts.first, (97...122).contains(first) else { return false }
        return parts.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }) &&
            versionParts(version) != nil && (1...280).contains(description.utf16.count) &&
            !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !description.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func versionParts(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ part in
            (1...6).contains(part.utf8.count) && (part.count == 1 || part.first != "0") && part.utf8.allSatisfy { (48...57).contains($0) }
        }) else { return nil }
        return parts.compactMap { Int($0) }
    }
}

/// An account's host-controlled plug-ins. No package management endpoint is exposed to DSH.
public actor DSHQuickJSPluginStore {
    public struct Entry: Equatable, Identifiable, Sendable {
        public let id: String
        public let version: String
        public let description: String
        public let sha256: String
        public let enabled: Bool
        public let publisherFingerprint: String?
        public let minimumAge: Int
        public let universalLink: URL?
        fileprivate let stamp: UUID

        public var toolName: String { "host_javascript_plugin_\(id)" }

        public func isAvailable(viewerAge: Int?) -> Bool {
            DSHQuickJSPluginCatalog.Entry.allows(minimumAge: minimumAge, viewerAge: viewerAge)
        }
    }

    public struct Review: Sendable {
        public let package: DSHQuickJSPluginPackage
        public let sha256: String
        public let installed: Entry?
        fileprivate let storeURL: URL
        fileprivate let authorization: DSHQuickJSPluginCatalogAuthorization?

        public var catalogEntry: DSHQuickJSPluginCatalog.Entry? { authorization?.entry }
        public var publisherFingerprint: String? { authorization?.publisher }
    }

    private struct Record: Codable {
        let package: DSHQuickJSPluginPackage
        let sha256: String
        var stamp: UUID
        var enabled = false
        var publisherFingerprint: String?
        var minimumAge: Int?
        var universalLink: URL?

        var entry: Entry {
            Entry(id: package.id, version: package.version, description: package.description,
                  sha256: sha256, enabled: enabled, publisherFingerprint: publisherFingerprint,
                  minimumAge: minimumAge ?? 0, universalLink: universalLink, stamp: stamp)
        }

        var validProvenance: Bool {
            guard let publisherFingerprint else { return minimumAge == nil && universalLink == nil }
            return publisherFingerprint.utf8.count == 64 &&
                publisherFingerprint.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } &&
                minimumAge.map { (0...18).contains($0) } == true && universalLink?.scheme == "https"
        }
    }

    private static let maximumPackages = 12
    private static let maximumStateBytes = maximumPackages * (DSHQuickJSPluginPackage.maximumArchiveBytes + 256)
    private static let stateLock = NSLock()
    private let workspace: DSHWorkspace
    private let stateURL: URL
    private var executionViewerAge: Int?

    public init(privateAccountDirectory: URL, workspace: DSHWorkspace) throws {
        let storage = privateAccountDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let exposed = workspace.rootURL.standardizedFileURL.resolvingSymlinksInPath()
        let shared = zip(storage.pathComponents, exposed.pathComponents).allSatisfy { $0.0 == $0.1 }
        guard privateAccountDirectory.isFileURL, !shared else { throw DSHQuickJSPluginError.invalidStorage }
        self.workspace = workspace
        stateURL = storage.appendingPathComponent("local-javascript-plugins.json")
    }

    public func entries() throws -> [Entry] {
        try Self.stateLock.withLock { try read().map(\.entry) }
    }

    /// Returns the exact installed source so the host can display it or start a new draft.
    public func package(for entry: Entry, viewerAge: Int? = nil) throws -> DSHQuickJSPluginPackage {
        guard entry.isAvailable(viewerAge: viewerAge) else { throw DSHQuickJSPluginCatalogError.ageRestricted }
        guard let package = try selectedPackage(for: entry) else { throw DSHQuickJSPluginError.staleReview }
        return package
    }

    /// Reads one user-selected archive through the workspace boundary and freezes its exact source.
    public func preview(selectedPath: String) async throws -> Review {
        try preview(DSHQuickJSPluginPackage(archive: await workspace.read(
            selectedPath, maxBytes: DSHQuickJSPluginPackage.maximumArchiveBytes)))
    }

    /// Previews a draft created by the user in the host, or an explicitly selected local transfer.
    public func preview(_ package: DSHQuickJSPluginPackage) throws -> Review {
        try preview(package, authorization: nil)
    }

    func preview(_ package: DSHQuickJSPluginPackage, authorization: DSHQuickJSPluginCatalogAuthorization?) throws -> Review {
        let installed = try entries().first { $0.id == package.id }
        if let installed, installed.publisherFingerprint != authorization?.publisher {
            throw DSHQuickJSPluginCatalogError.publisherConflict
        }
        return Review(package: package, sha256: try package.digest(), installed: installed, storeURL: stateURL, authorization: authorization)
    }

    /// Call after displaying the source and receiving confirmation. New or upgraded code starts disabled.
    @discardableResult
    public func install(_ reviewed: Review, viewerAge: Int? = nil) throws -> Entry {
        guard reviewed.storeURL == stateURL else { throw DSHQuickJSPluginError.staleReview }
        if let authorization = reviewed.authorization {
            return try authorization.withCurrent(viewerAge: viewerAge) { try commit(reviewed) }
        }
        return try commit(reviewed)
    }

    private func commit(_ reviewed: Review) throws -> Entry {
        return try update { records in
            let index = records.firstIndex { $0.package.id == reviewed.package.id }
            let replacement = Record(package: reviewed.package, sha256: reviewed.sha256, stamp: UUID(),
                                     publisherFingerprint: reviewed.publisherFingerprint, minimumAge: reviewed.catalogEntry?.minimumAge,
                                     universalLink: reviewed.catalogEntry?.universalLink)
            if let index {
                let installed = records[index]
                guard installed.entry == reviewed.installed else { throw DSHQuickJSPluginError.staleReview }
                guard let old = DSHQuickJSPluginPackage.versionParts(installed.package.version),
                      let new = DSHQuickJSPluginPackage.versionParts(reviewed.package.version),
                      old.lexicographicallyPrecedes(new) else { throw DSHQuickJSPluginError.versionConflict }
                records[index] = replacement
            } else {
                guard reviewed.installed == nil else { throw DSHQuickJSPluginError.staleReview }
                guard records.count < Self.maximumPackages else { throw DSHQuickJSPluginError.catalogFull }
                records.append(replacement)
            }
            return replacement.entry
        }
    }

    /// Change only the exact installed entry the host selected. A new registration grants the enabled revision.
    @discardableResult
    public func setEnabled(_ enabled: Bool, for entry: Entry, viewerAge: Int? = nil) throws -> Entry {
        guard !enabled || entry.isAvailable(viewerAge: viewerAge) else { throw DSHQuickJSPluginCatalogError.ageRestricted }
        return try update { records in
            guard let index = records.firstIndex(where: { $0.entry == entry }) else { throw DSHQuickJSPluginError.staleReview }
            if records[index].enabled != enabled {
                records[index].enabled = enabled
                records[index].stamp = UUID()
            }
            return records[index].entry
        }
    }

    public func remove(_ entry: Entry) throws {
        try update { records in
            guard let index = records.firstIndex(where: { $0.entry == entry }) else { throw DSHQuickJSPluginError.staleReview }
            records.remove(at: index)
        }
    }

    /// Build the definitions to pass to the next DSH scope. Existing scopes keep their definitions.
    public func tools(viewerAge: Int? = nil) throws -> [DSHHostTool] {
        executionViewerAge = viewerAge
        return try entries().filter { $0.enabled && $0.isAvailable(viewerAge: viewerAge) }.map { entry in
            DSHHostTool(name: entry.toolName, description: entry.description, parameters: DSHQuickJSProgram.parameters) { input in
                guard let package = try await self.executablePackage(for: entry) else {
                    return DSHHostToolResult(text: "This local JavaScript plug-in is no longer enabled for this scope.", isError: true)
                }
                return try await DSHQuickJSProgram(source: package.source).toolResult(input)
            }
        }
    }

    private func executablePackage(for entry: Entry) throws -> DSHQuickJSPluginPackage? {
        guard entry.enabled, entry.isAvailable(viewerAge: executionViewerAge) else { return nil }
        return try selectedPackage(for: entry)
    }

    private func selectedPackage(for entry: Entry) throws -> DSHQuickJSPluginPackage? {
        try Self.stateLock.withLock {
            try read().first { $0.entry == entry }?.package
        }
    }

    private func read() throws -> [Record] {
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: stateURL.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return [] }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.intValue <= Self.maximumStateBytes else {
            throw DSHQuickJSPluginError.invalidState
        }
        let file = try FileHandle(forReadingFrom: stateURL)
        defer { try? file.close() }
        let data = try file.read(upToCount: Self.maximumStateBytes + 1) ?? Data()
        guard data.count <= Self.maximumStateBytes, let records = try? JSONDecoder().decode([Record].self, from: data),
              records.count <= Self.maximumPackages, Set(records.map(\.package.id)).count == records.count,
              records.allSatisfy({ $0.validProvenance && (try? $0.package.digest()) == $0.sha256 }) else {
            throw DSHQuickJSPluginError.invalidState
        }
        return records
    }

    private func update<T>(_ change: (inout [Record]) throws -> T) throws -> T {
        try Self.stateLock.withLock {
            var records = try read()
            let result = try change(&records)
            records.sort { $0.package.id < $1.package.id }
            let data = try JSONEncoder().encode(records)
            guard data.count <= Self.maximumStateBytes else { throw DSHQuickJSPluginError.invalidState }
            try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: stateURL, options: .atomic)
            return result
        }
    }
}
