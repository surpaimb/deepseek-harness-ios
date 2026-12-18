#if DEBUG && targetEnvironment(simulator)
import DSHRuntime
import Foundation

enum SkillCatalogSmoke {
    enum Failure: LocalizedError {
        case mismatch
        var errorDescription: String? { "The signed skill catalog fixture did not produce its expected results." }
    }

    static func run(using client: DSHClient, port: Int, directory: URL) async throws {
        let key = try Data(contentsOf: directory.appendingPathComponent("catalog-key"))
        let cacheDirectory = directory.appendingPathComponent("CatalogCache", isDirectory: true)
        guard let base = URL(string: "http://127.0.0.1:\(port)/skill-market/") else { throw Failure.mismatch }
        func source(_ path: String) throws -> DSHSkillCatalogSource {
            try DSHSkillCatalogSource(endpoint: base.appendingPathComponent(path), signingKey: key, cacheDirectory: cacheDirectory)
        }
        let catalog = try source("catalog.json")
        let first = try await catalog.refresh()
        guard first.revision == 1, let entry = first.entries.first(where: { $0.id == "signed-notes" }),
              let broken = first.entries.first(where: { $0.id == "broken-notes" }) else { throw Failure.mismatch }
        let reopened = try source("catalog.json")
        guard try await reopened.cached().revision == 1 else { throw Failure.mismatch }
        try await requireError(.digestMismatch) { _ = try await catalog.download(broken) }

        let installed = try await catalog.install(entry, using: client)
        guard installed.packages.contains(where: { $0.id == entry.id && !$0.enabled && $0.version == 1 }) else {
            throw Failure.mismatch
        }
        try await client.changeSkillPackage(entry.id, action: .enable)
        let sessionID = try await client.createSession()
        try await client.prompt("/signed-notes Recall the catalog note.", sessionID: sessionID)
        let params = ["sessionId": DSHValue.string(sessionID)]
        try await client.call("session/wait", params: params)
        let history = try await client.call("session/history", params: params)
        guard history["events"]?.array?.contains(where: { event in
            event["type"]?.string == "user/message" && event["data"]?["source"]?["kind"]?.string == "skill-invocation" &&
                event["data"]?["source"]?["name"]?.string == entry.id
        }) == true else { throw Failure.mismatch }

        let second = try await catalog.refresh()
        guard second.revision == 2, let update = second.entries.first else { throw Failure.mismatch }
        let upgraded = try await catalog.upgrade(update, using: client)
        guard upgraded.packages.contains(where: { $0.id == update.id && $0.enabled && $0.version == 2 }) else {
            throw Failure.mismatch
        }
        try await requireError(.catalogRollback) { _ = try await catalog.refresh() }
        try await requireError(.entryUnavailable) { _ = try await catalog.download(entry) }
        try await requireError(.signatureInvalid) { _ = try await source("tampered.json").refresh() }
        try await requireError(.catalogExpired) { _ = try await source("expired.json").refresh() }
        try await requireError(.catalogInvalid) { _ = try await source("invalid-path.json").refresh() }
        try await requireError(.catalogInvalid) { _ = try await source("invalid-id.json").refresh() }
        try await requireError(.invalidResponse) { _ = try await source("redirect.json").refresh() }
        let cachedFiles = try FileManager.default.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil)
        guard cachedFiles.count == 1, let cachedFile = cachedFiles.first else { throw Failure.mismatch }
        try Data("corrupt".utf8).write(to: cachedFile, options: .atomic)
        try await requireError(.signatureInvalid) { _ = try await catalog.cached() }
        guard try await catalog.refresh().revision == 2 else { throw Failure.mismatch }
        try await client.changeSkillPackage(update.id, action: .disable)
        try await client.changeSkillPackage(update.id, action: .remove)
    }

    private static func requireError(_ expected: DSHSkillCatalogError, perform: () async throws -> Void) async throws {
        do {
            try await perform()
            throw Failure.mismatch
        } catch let error as DSHSkillCatalogError where error == expected {
            return
        }
    }
}
#endif
