#if DSH_DISTRIBUTION_FEATURES
import DSHLocalRuntime
import Foundation

@MainActor
enum StandaloneHistoryProbe {
    private struct Failure: Error {}
    private static let selection = "distribution-history"
    private static let alternate = "The alternate city is Cedar Hill."
    private static let legacy = "The synthetic number is 407."

    static func run(
        _ phase: StandaloneACPProbe.Phase, runtime: DSHLocalRuntime, scope: DSHRuntimeScope,
        storage: URL, checkpoint: URL, step: inout String, outcomes: inout [String: DSHValue]
    ) async throws {
        step = "open-history-client"
        let client = try await runtime.openClient(scope: scope)
        outcomes["embeddedHarness"] = .string(try await client.featureSupport().dshVersion)
        if phase == .historyImport {
            let session = try await importArchive(client, storage: storage, step: &step, outcomes: &outcomes)
            try Data(session.utf8).write(to: checkpoint, options: .atomic)
        } else {
            let session = try String(contentsOf: checkpoint, encoding: .utf8)
            try await replay(session, client: client, step: &step, outcomes: &outcomes)
        }
        step = "close-history"
        try await runtime.close()
    }

    private static func importArchive(
        _ client: DSHClient, storage: URL, step: inout String, outcomes: inout [String: DSHValue]
    ) async throws -> String {
        step = "preview-v3"
        let zip = try resource("HistoryV3", "zip")
        let preview = try await client.previewDeepSeekHistoryBranches(from: zip)
        guard let entry = preview.conversations.first, entry.id == selection, entry.currentMessageID == 2,
              entry.branches.map(\.endMessageID) == [9] else { throw Failure() }
        try require(try journalSnapshot(storage).isEmpty)
        outcomes["previewHasNoWrites"] = .bool(true)

        step = "import-v3-and-deduplicate"
        let result = try await client.importDeepSeekHistory(from: zip)
        guard result.format == .v3, result.sessions.count == 1,
              let row = result.sessions.first, row.status == .imported,
              row.fileReferences == 1, row.storedImages == 1 else { throw Failure() }
        let repeated = try await client.importDeepSeekHistory(from: zip)
        try require(repeated.sessions.count == 1 && repeated.sessions[0].status == .alreadyImported &&
                    repeated.sessions[0].sessionID == row.sessionID)
        let archive = try await client.exportSession(sessionID: row.sessionID)
        let exported = try JSONDecoder().decode(DSHValue.self, from: archive)
        try require(exported["images"]?.array?.count == 1)
        outcomes["v3ImportedDeduplicatedWithImage"] = .bool(true)

        step = "import-selected-alternate"
        let branch = try await client.importDeepSeekHistoryBranches(
            from: zip, preview: preview, selecting: [.init(conversationID: entry.id, endMessageID: 9)]
        )
        guard let alternateSession = branch.sessions.first, branch.sessions.count == 1,
              alternateSession.status == .imported, alternateSession.sessionID != row.sessionID else { throw Failure() }
        try require(try await history(client, alternateSession.sessionID).contains(alternate))
        try require(try await !history(client, row.sessionID).contains(alternate))
        outcomes["branchSelectionIsolated"] = .bool(true)

        step = "import-legacy-json"
        let old = try await client.importDeepSeekHistory(from: resource("HistoryLegacy", "json"))
        guard old.format == .legacy, old.sessions.count == 1, let oldSession = old.sessions.first,
              oldSession.status == .imported else { throw Failure() }
        try require(try await history(client, oldSession.sessionID).contains(legacy))
        outcomes["legacyJSONImported"] = .bool(true)

        step = "reject-malformed-archive"
        let before = try journalSnapshot(storage)
        try require(before.count == 3)
        let malformed = try resource("HistoryRejected", "zip")
        var rejected = false
        do {
            _ = try await client.importDeepSeekHistory(from: malformed)
        } catch {
            rejected = String(describing: error).lowercased().contains("cycle")
        }
        try require(rejected && (try journalSnapshot(storage)) == before)
        outcomes["rejectedArchiveLeftIdenticalJournals"] = .bool(true)
        outcomes["sessionID"] = .string(row.sessionID)
        return row.sessionID
    }

    private static func replay(
        _ session: String, client: DSHClient, step: inout String, outcomes: inout [String: DSHValue]
    ) async throws {
        step = "reopen-and-replay"
        try await client.resume(sessionID: session)
        let params = ["sessionId": DSHValue.string(session)]
        _ = try await client.prompt(DeviceRuntimeSmokeModel.Turn.historyResumed.prompt, sessionID: session)
        _ = try await client.call("session/wait", params: params)
        try require(try await history(client, session).contains(DeviceRuntimeSmokeModel.Turn.historyResumed.reply))
        outcomes["sessionID"] = .string(session)
        outcomes["continuedWithImportedContext"] = .bool(true)
    }

    private static func history(_ client: DSHClient, _ session: String) async throws -> String {
        let result = try await client.call("session/history", params: ["sessionId": .string(session)])
        return String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
    }

    private static func journalSnapshot(_ storage: URL) throws -> [String: Data] {
        let files = FileManager.default.enumerator(at: storage, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.lastPathComponent.hasSuffix(".session.json") } ?? []
        return try Dictionary(uniqueKeysWithValues: files.map { ($0.path, try Data(contentsOf: $0)) })
    }

    private static func resource(_ name: String, _ fileExtension: String) throws -> Data {
        guard let location = Bundle.main.url(forResource: name, withExtension: fileExtension) else { throw Failure() }
        return try Data(contentsOf: location)
    }

    private static func require(_ condition: Bool) throws {
        guard condition else { throw Failure() }
    }
}
#endif
