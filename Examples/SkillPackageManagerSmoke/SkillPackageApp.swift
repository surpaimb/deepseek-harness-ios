import DSHRuntime
import SwiftUI

@main
@MainActor
struct SkillPackageApp: App {
    @State private var started = false
    @State private var runtime: DSHEmbeddedRuntime?
    @State private var source: DSHSkillCatalogSource?
    @State private var client: DSHClient?
    @State private var error: String?

    var body: some Scene {
        WindowGroup {
            Group {
                if let source, let client { PackageManagerView(source: source, client: client) }
                else if let error { Text(error) }
                else { ProgressView("Starting DSH") }
            }
            .task { await start() }
        }
    }

    private struct Report: Encodable {
        let passed: Bool
        let checks: [String: Bool]
        var error: String? = nil
    }

    private static let workflow = "report-workflow"
    private static let schema = "report-schema"

    private func start() async {
        guard !started else { return }
        started = true
        let env = ProcessInfo.processInfo.environment
        guard let id = env["DSH_SKILL_MANAGER_RUN"].flatMap(UUID.init(uuidString:)),
              let key = env["DSH_SKILL_MANAGER_KEY"].flatMap({ Data(base64Encoded: $0) }),
              let port = env["DSH_SKILL_MANAGER_PORT"].flatMap(Int.init), (1...65_535).contains(port),
              let endpoint = URL(string: "http://127.0.0.1:\(port)/catalog.json") else {
            error = "Start a signed publisher fixture to use this sample."
            return
        }
        let report: Report
        do {
            let suffix = id.uuidString.lowercased()
            let workspace = try DSHWorkspace(id: "skill-packs-\(suffix)")
            let directory = URL.applicationSupportDirectory.appendingPathComponent("SkillPackFixture-\(suffix)")
            let runtime = DSHEmbeddedRuntime(
                engineScript: Bundle.main.bundleURL.appendingPathComponent("Engine/main.mjs"),
                dataDirectory: directory.appendingPathComponent("Runtime"),
                nodeEntry: { argc, argv in node_start(argc, argv) }
            )
            self.runtime = runtime
            let client = try await runtime.activateScope(.init(
                id: "skill-packs-\(suffix)", workspace: workspace.rootURL,
                model: .init(provider: "openai-compatible", model: "skill-package-fixture",
                             baseURL: URL(string: "http://127.0.0.1:9/v1"), apiKey: "local-skill-package-fixture")
            ))
            let online = try DSHSkillCatalogSource(endpoint: endpoint, signingKey: key,
                                                   cacheDirectory: directory.appendingPathComponent("Online"))
            let offline = try DSHSkillCatalogSource(endpoint: endpoint, signingKey: key,
                                                    cacheDirectory: directory.appendingPathComponent("Offline"))
            let trial = try DSHSkillCatalogSource(endpoint: endpoint, signingKey: key,
                                                  cacheDirectory: directory.appendingPathComponent("Trial"))
            let checks = try await verify(online: online, offline: offline, trial: trial, client: client, endpoint: endpoint)
            self.source = offline
            self.client = client
            report = Report(passed: checks.values.allSatisfy { $0 }, checks: checks)
        } catch {
            self.error = error.localizedDescription
            report = Report(passed: false, checks: [:], error: error.localizedDescription)
        }
        try? JSONEncoder().encode(report).write(to: URL.documentsDirectory.appendingPathComponent("skill-manager-\(id).json"),
                                                options: .atomic)
    }

    private func verify(online: DSHSkillCatalogSource, offline: DSHSkillCatalogSource, trial: DSHSkillCatalogSource,
                        client: DSHClient, endpoint: URL) async throws -> [String: Bool] {
        _ = try await online.refresh()
        let firstPlan = try await online.preview(packageIDs: [Self.workflow], using: client)
        let first = try await online.stage(firstPlan)
        let archive = try first.archive()
        let damaged = try damage(archive)
        let tampered = await rejects(.digestMismatch) { try await offline.preview(transfer: damaged, using: client) }
        let fresh = try await offline.preview(transfer: DSHSkillPackageTransfer(archive: archive), using: client)
        let installed = try await offline.apply(fresh, using: client, transfer: first)
        let disabledByDefault = installed.packages.count == 2 && installed.packages.allSatisfy { !$0.enabled }
        _ = try await client.changeSkillPackage(Self.workflow, action: .enable)
        _ = try await client.changeSkillPackage(Self.schema, action: .enable)
        let registered = try await client.listSkills().map(\.name)
        let removeProtected: Bool
        do {
            _ = try await client.changeSkillPackage(Self.schema, action: .remove)
            removeProtected = false
        } catch let error as DSHRPCError {
            removeProtected = error.message.contains("requires report-schema")
        }

        try await advance("v2", endpoint: endpoint)
        _ = try await online.refresh()
        let stalePlan = await rejects(.stalePlan) { try await online.apply(firstPlan, using: client) }
        let update = try await online.preview(packageIDs: [Self.workflow], using: client)
        let second = try await online.stage(update)
        let reviewed = try await offline.preview(transfer: second, using: client)
        let upgraded = try await offline.apply(reviewed, using: client, transfer: second)
        let rollback = await rejects(.catalogRollback) { try await offline.preview(transfer: first, using: client) }
        let reference = try await client.exportSkillPackage(Self.schema)
        let correctAssets = reference.skills.flatMap(\.resources).contains {
            $0.path == "schemas/report.json" && $0.text.contains("\"revision\":2")
        } && reference.skills.flatMap(\.resources).contains { $0.path == "references/fields.csv" }

        try await advance("malformed", endpoint: endpoint)
        _ = try await trial.refresh()
        let bad = try await trial.preview(packageIDs: [Self.workflow], using: client)
        let scriptsBlocked = await rejects(.packageMismatch) { try await trial.stage(bad) }
        let unchanged = try await client.installedSkillPackages().packages.allSatisfy { $0.version == 2 }

        _ = try await client.changeSkillPackage(Self.workflow, action: .remove)
        let removed = try await client.changeSkillPackage(Self.schema, action: .remove)
        let restored = try await offline.preview(transfer: second, using: client)
        let reinstalled = try await offline.apply(restored, using: client, transfer: second)
        return [
            "dependencyBeforeRoot": firstPlan.releases.map(\.id) == [Self.schema, Self.workflow],
            "offlineArchiveInstalled": disabledByDefault && installed.packages.allSatisfy { $0.catalogDigest != nil },
            "officialDSHSkillRegistration": registered.contains(Self.workflow) && registered.contains(Self.schema),
            "dependencyRemovalProtected": removeProtected,
            "pinAndEnableStateSurviveUpgrade": upgraded.packages.count == 2 &&
                upgraded.packages.allSatisfy { $0.version == 2 && $0.enabled && $0.catalogSource != nil },
            "schemaAndDataAssets": correctAssets,
            "stalePlanAndCatalogRollbackRejected": stalePlan && rollback,
            "archiveTamperRejected": tampered,
            "signedLifecycleScriptsRejected": scriptsBlocked && unchanged,
            "removedAndReinstalledOffline": removed.packages.isEmpty && reinstalled.packages.count == 2,
        ]
    }

    private func advance(_ stage: String, endpoint: URL) async throws {
        let url = endpoint.deletingLastPathComponent().appendingPathComponent("fixture").appendingPathComponent(stage)
        let (_, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw DSHSkillCatalogError.invalidResponse }
    }

    private func damage(_ archive: Data) throws -> DSHSkillPackageTransfer {
        guard var document = try JSONSerialization.jsonObject(with: archive) as? [String: Any],
              var archives = document["archives"] as? [String: String] else { throw DSHSkillCatalogError.packageMismatch }
        archives[Self.schema] = Data("changed".utf8).base64EncodedString()
        document["archives"] = archives
        return try DSHSkillPackageTransfer(archive: JSONSerialization.data(withJSONObject: document))
    }

    private func rejects<T>(_ expected: DSHSkillCatalogError, operation: () async throws -> T) async -> Bool {
        do { _ = try await operation(); return false }
        catch { return error as? DSHSkillCatalogError == expected }
    }
}
