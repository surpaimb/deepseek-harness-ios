import DSHRuntime
import SwiftUI

@main
@MainActor
struct OfflinePnpmApp: App {
    @State private var runtime: DSHEmbeddedRuntime?
    @State private var client: DSHClient?
    @State private var catalog: DSHOfflinePackageCatalog?
    @State private var ids = [String]()
    @State private var status: String?
    @State private var busy = false
    @State private var reviewingInstall = false
    @State private var reviewingRemoval = false

    private let packageID = "spdx-licenses"

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                List {
                    if let status { Text(status).font(.footnote) }
                    if let pkg = catalog?.packages.first {
                        Section("Offline data") {
                            LabeledContent(pkg.name, value: pkg.version)
                            LabeledContent("License", value: pkg.license)
                            if pkg.installed && !ids.isEmpty {
                                LabeledContent("Identifiers", value: String(ids.count))
                            }
                        }
                        if pkg.installed {
                            Section("License identifiers") {
                                ForEach(ids, id: \.self) { Text($0) }
                            }
                        }
                    }
                }
                .navigationTitle("Offline packages")
                .toolbar {
                    if catalog?.packages.first?.installed == true {
                        Button { reviewingRemoval = true } label: { Image(systemName: "trash") }
                            .accessibilityLabel("Remove SPDX data")
                            .disabled(busy)
                    } else {
                        Button { reviewingInstall = true } label: { Image(systemName: "square.and.arrow.down") }
                            .accessibilityLabel("Install SPDX data")
                            .disabled(catalog?.available != true || busy)
                    }
                }
                .confirmationDialog("Install SPDX data?", isPresented: $reviewingInstall) {
                    Button("Install") { update(install: true) }
                }
                .confirmationDialog("Remove SPDX data?", isPresented: $reviewingRemoval) {
                    Button("Remove", role: .destructive) { update(install: false) }
                }
            }
            .task { await start() }
        }
    }

    private struct Report: Encodable {
        let passed: Bool
        let checks: [String: Bool]
        var error: String? = nil
    }

    private func start() async {
        guard runtime == nil else { return }
        let run = ProcessInfo.processInfo.environment["DSH_OFFLINE_PNPM_RUN"].flatMap(UUID.init(uuidString:))
        let id = "pnpm-\(run?.uuidString.lowercased() ?? "example")"
        let report: Report
        do {
            let workspace = try DSHWorkspace(id: id)
            let directory = URL.applicationSupportDirectory.appendingPathComponent(id)
            let runtime = DSHEmbeddedRuntime(
                engineScript: Bundle.main.bundleURL.appendingPathComponent("Engine/main.mjs"),
                dataDirectory: directory,
                nodeEntry: { argc, argv in node_start(argc, argv) }
            )
            self.runtime = runtime
            let model = DSHModelConfiguration(provider: "openai-compatible", model: "offline-package-example",
                                              baseURL: URL(string: "http://127.0.0.1:9/v1"), apiKey: "local-package-example")
            let scope = DSHRuntimeScope(id: id, workspace: workspace.rootURL, model: model)
            let first = try await runtime.activateScope(scope)
            if run == nil {
                client = first
                catalog = try await first.offlinePackages()
                try await readParameters()
                return
            }
            let before = try await first.offlinePackages()
            let denied = await rejects {
                try await first.call("offline-packages/install", params: [
                    "id": .string(packageID), "args": .array([.string("--no-offline")]),
                ])
            }
            let installed = try await first.installOfflinePackage(packageID)
            let identifiers = try await first.readOfflinePackageAsset("index.json", packageID: packageID)
            let deprecated = try await first.readOfflinePackageAsset("deprecated.json", packageID: packageID)
            let pathDenied = await rejects {
                try await first.readOfflinePackageAsset("../package.json", packageID: packageID)
            }
            let shell = try await first.executionCapabilities()
            let untouched = try await workspace.list().isEmpty
            try await runtime.closeScope()

            let other = try await runtime.activateScope(.init(id: id + "-second", workspace: workspace.rootURL, model: model))
            let otherState = try await other.offlinePackages()
            try await runtime.closeScope()
            let reopened = try await runtime.activateScope(scope)
            let persisted = try await reopened.offlinePackages()
            let removed = try await reopened.removeOfflinePackage(packageID)
            let removedRead = await rejects { try await reopened.readOfflinePackageAsset("index.json", packageID: packageID) }
            catalog = try await reopened.installOfflinePackage(packageID)
            client = reopened
            try await readParameters()
            var checks = [
                "packagedPnpmVersion": before.available && before.managerVersion == "11.28.5" && before.packages.first?.installed == false,
                "realOfflineInstall": installed.packages.first?.installed == true &&
                    identifiers.count > 500 && identifiers.contains("MIT") && identifiers.contains("Apache-2.0"),
                "secondDataAsset": !deprecated.isEmpty,
                "hostArgumentsAndPathsRestricted": denied && pathDenied,
                "workspaceAndShellUnaffected": untouched && !shell.shellCommands.contains("pnpm") && !shell.terminalCommands.contains("pnpm"),
                "isolatedAccountsAndPersistedInstall": otherState.packages.first?.installed == false &&
                    persisted.packages.first?.installed == true,
                "removeAndReinstall": removed.packages.first?.installed == false && removedRead && ids == identifiers,
            ]
            if ProcessInfo.processInfo.environment["DSH_COMPATIBILITY_SMOKE"] == "1" {
                let additional = try await compatibility(client: reopened, directory: directory, scopeID: id)
                checks.merge(additional) { _, new in new }
            }
            report = Report(passed: checks.values.allSatisfy { $0 }, checks: checks)
        } catch {
            status = error.localizedDescription
            report = Report(passed: false, checks: [:], error: error.localizedDescription)
        }
        if let run {
            try? JSONEncoder().encode(report).write(to: URL.documentsDirectory.appendingPathComponent("pnpm-\(run).json"),
                                                    options: .atomic)
        }
    }

    private func compatibility(client: DSHClient, directory: URL, scopeID: String) async throws -> [String: Bool] {
        let hasCLI = try await client.officialCLIDiagnosticsAvailable()
        let version = try await client.readOfficialCLIDiagnostic(.version)
        let help = try await client.readOfficialCLIDiagnostic(.help)
        let yaml = try await client.readOfficialCLIDiagnostic(.headlessDefaults)
        let rawCLIDenied = await rejects {
            try await client.call("official-cli/run", params: ["mode": .string("version"), "args": .array([.string("plugin")])])
        }
        let bots = try DSHBots(client: client, privateDirectory: directory, accountID: scopeID, workspaceID: scopeID)
        let hasBots = try await bots.dsBotInvitePreviewAvailable()
        let planner = try await bots.createBot(name: "Planner")
        let reviewer = try await bots.createBot(name: "Reviewer")
        let group = try await bots.createGroup(name: "Offline team", members: [planner.id, reviewer.id])
        let admin = try await bots.planGroupInvite(group: group.id, mode: .admin, admin: reviewer.id)
        let ordered = try await bots.planGroupInvite(group: group.id, mode: .everyone, admin: reviewer.id)
        let selected = try await bots.planGroupInvite(group: group.id, mode: .admin, admin: reviewer.id, audience: .selected([planner.id]))
        let everyone = try await bots.planGroupInvite(group: group.id, mode: .admin, admin: reviewer.id, audience: .everyone)
        let foreign = await rejects {
            try await bots.planGroupInvite(group: group.id, mode: .admin, audience: .selected([UUID()]))
        }
        let sessions = try await client.call("session/list")["sessions"]?.array
        return [
            "officialDshCliVersionAndHelp": hasCLI && version.trimmingCharacters(in: .whitespacesAndNewlines) == "0.2.2-rc.5" && help.contains("Usage: dsh"),
            "officialDshHeadlessDefaultYaml": yaml.contains("@deepseek-ai/dsh-base") && yaml.contains("@deepseek-ai/dsh-headless"),
            "officialDshCliFixedModes": rawCLIDenied,
            "dsBotAdminAndOrderedRouting": hasBots && admin.members == [reviewer.id] && admin.reason == .admin &&
                ordered.members == [reviewer.id, planner.id] && ordered.ordered && ordered.reason == .defaultMembers,
            "dsBotSelectedAndAllRouting": selected.members == [planner.id] && selected.reason == .selectedMembers &&
                everyone.members == [reviewer.id, planner.id] && !everyone.ordered && everyone.reason == .everyone,
            "dsBotPreviewHasNoSendsOrForeignMembers": sessions?.isEmpty == true && foreign,
        ]
    }

    private func update(install: Bool) {
        guard !busy, let client else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                status = nil
                if install { catalog = try await client.installOfflinePackage(packageID) }
                else { catalog = try await client.removeOfflinePackage(packageID) }
                try await readParameters()
            } catch { status = error.localizedDescription }
        }
    }

    private func readParameters() async throws {
        guard let client, catalog?.packages.first?.installed == true else { ids = []; return }
        ids = try await client.readOfflinePackageAsset("index.json", packageID: packageID)
    }

    private func rejects<T>(_ call: () async throws -> T) async -> Bool {
        do { _ = try await call(); return false }
        catch { return true }
    }
}
