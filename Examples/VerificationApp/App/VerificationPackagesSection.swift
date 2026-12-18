import DSHRuntime
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct VerificationPackagesSection: View {
    let client: DSHClient
    @Environment(\.dismiss) private var dismiss
    @AppStorage("dsh.skillPackages.endpoint") private var endpoint = ""
    @AppStorage("dsh.skillPackages.publisherKey") private var publisherKey = ""
    @State private var source: DSHSkillCatalogSource?
    @State private var settings = false
    @State private var endpointDraft = ""
    @State private var keyDraft = ""
    @State private var error: String?

    var body: some View {
        Group {
            if let source {
                PackageManagerView(source: source, client: client, configure: configure, close: { dismiss() })
                    .id(endpoint + publisherKey)
            } else {
                NavigationStack {
                    ContentUnavailableView {
                        Label("Skill packages", systemImage: "shippingbox")
                    } description: {
                        Text(error ?? "Configure a trusted publisher to review catalog releases and signed package files.")
                    } actions: {
                        Button("Publisher settings", action: configure)
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button { dismiss() } label: { Image(systemName: "xmark") }
                                .accessibilityLabel("Close skill packages")
                        }
                    }
                }
            }
        }
        .task {
            guard !endpoint.isEmpty else { return }
            do { source = try makeSource(url: endpoint, key: publisherKey) }
            catch { self.error = error.localizedDescription }
        }
        .sheet(isPresented: $settings) {
            NavigationStack {
                Form {
                    TextField("Catalog URL", text: $endpointDraft)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Ed25519 public key (Base64)", text: $keyDraft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                }
                .navigationTitle("Trusted publisher")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { settings = false } }
                    ToolbarItem(placement: .confirmationAction) { Button("Trust publisher", action: save) }
                }
            }
        }
    }

    private func configure() {
        endpointDraft = endpoint
        keyDraft = publisherKey
        error = nil
        settings = true
    }

    private func save() {
        let url = endpointDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            source = try makeSource(url: url, key: key)
            endpoint = url
            publisherKey = key
            settings = false
        } catch { self.error = error.localizedDescription }
    }

    private func makeSource(url: String, key: String) throws -> DSHSkillCatalogSource {
        guard let endpoint = URL(string: url) else { throw DSHSkillCatalogError.invalidSource }
        guard let bytes = Data(base64Encoded: key) else { throw DSHSkillCatalogError.invalidSigningKey }
        return try DSHSkillCatalogSource(endpoint: endpoint, signingKey: bytes,
                                         cacheDirectory: URL.applicationSupportDirectory.appendingPathComponent("SkillCatalog"))
    }
}

@MainActor
struct PackageManagerView: View {
    let source: DSHSkillCatalogSource
    let client: DSHClient
    var configure: (() -> Void)? = nil
    var close: (() -> Void)? = nil
    @State private var available = [DSHSkillCatalog.Entry]()
    @State private var installed = [DSHInstalledSkillPackage]()
    @State private var selected = Set<String>()
    @State private var review: Review?
    @State private var removedID: String?
    @State private var importing = false
    @State private var exporting = false
    @State private var exportDocument: TransferDocument?
    @State private var working = false
    @State private var message: String?

    private struct Review: Identifiable {
        let id = UUID()
        let plan: DSHSkillInstallPlan
        let transfer: DSHSkillPackageTransfer?
    }

    var body: some View {
        NavigationStack {
            packageList
                .navigationTitle("Skill packages")
                .toolbar { controls }
                .disabled(working)
        }
        .confirmationDialog("Remove package?", isPresented: confirmingRemoval, presenting: removedID) { id in
            Button("Remove", role: .destructive) { perform { try await change(id, .remove) } }
        } message: { id in Text(id) }
        .sheet(item: $review, content: reviewSheet)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json], onCompletion: importTransfer)
        .fileExporter(isPresented: $exporting, document: exportDocument, contentType: .json,
                      defaultFilename: "dsh-skill-packages") { result in
            if case .failure(let error) = result { message = error.localizedDescription }
        }
        .task { await load() }
    }

    private var packageList: some View {
        List {
            if let message { Text(message).font(.footnote) }
            Section("Catalog") {
                ForEach(available, content: catalogRow)
            }
            Section("Installed") {
                ForEach(installed, id: \.id, content: installedRow)
            }
        }
    }

    private func catalogRow(_ entry: DSHSkillCatalog.Entry) -> some View {
        let checked = selected.contains(entry.id)
        return Button {
            if !selected.insert(entry.id).inserted { selected.remove(entry.id) }
        } label: {
            HStack {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading) {
                    Text(entry.title)
                    Text(entry.summary).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Text("v\(entry.version)").font(.footnote)
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }

    private func installedRow(_ item: DSHInstalledSkillPackage) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(item.id)
                Text("v\(item.version)").font(.footnote)
            }
            Spacer()
            Button {
                perform { try await change(item.id, item.enabled ? .disable : .enable) }
            } label: {
                Image(systemName: item.enabled ? "checkmark.circle.fill" : "checkmark.circle")
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel(item.enabled ? "Disable \(item.id)" : "Enable \(item.id)")
            Button(role: .destructive) { removedID = item.id } label: {
                Image(systemName: "trash").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Remove \(item.id)")
        }
        .buttonStyle(.borderless)
    }

    @ToolbarContentBuilder
    private var controls: some ToolbarContent {
        if let close {
            ToolbarItem(placement: .cancellationAction) {
                Button(action: close) { Image(systemName: "xmark") }
                    .accessibilityLabel("Close skill packages")
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if let configure {
                Button(action: configure) { Image(systemName: "gearshape") }
                    .accessibilityLabel("Publisher settings")
            }
            Button { perform { try await refresh() } } label: { Image(systemName: "arrow.clockwise") }
                .accessibilityLabel("Refresh catalog")
            Button { importing = true } label: { Image(systemName: "square.and.arrow.down") }
                .accessibilityLabel("Import signed package set")
            Button(action: reviewSelection) { Image(systemName: "checklist") }
                .accessibilityLabel("Review selected packages")
                .disabled(selected.isEmpty)
        }
    }

    private var confirmingRemoval: Binding<Bool> {
        Binding(get: { removedID != nil }, set: { if !$0 { removedID = nil } })
    }

    private func reviewSelection() {
        perform {
            let plan = try await source.preview(packageIDs: selected.sorted(), using: client)
            review = .init(plan: plan, transfer: nil)
        }
    }

    private func reviewSheet(_ pending: Review) -> some View {
        NavigationStack {
            List(pending.plan.releases) { release in
                HStack {
                    Text(release.entry.title)
                    Spacer()
                    versionText(release).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Review packages")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { review = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") { applyReview(pending) }
                        .disabled(!pending.plan.releases.contains(where: \.changesVersion))
                }
                if pending.transfer == nil {
                    ToolbarItem(placement: .bottomBar) {
                        Button { exportReview(pending) } label: {
                            Label("Export package set", systemImage: "square.and.arrow.up")
                        }
                    }
                }
            }
        }
    }

    private func applyReview(_ pending: Review) {
        review = nil
        perform {
            installed = try await source.apply(pending.plan, using: client, transfer: pending.transfer).packages
            selected.removeAll()
        }
    }

    private func exportReview(_ pending: Review) {
        review = nil
        perform {
            let transfer = try await source.stage(pending.plan)
            exportDocument = TransferDocument(data: try transfer.archive())
            exporting = true
        }
    }

    private func importTransfer(_ result: Result<URL, Error>) {
        perform {
            let url = try result.get()
            let granted = url.startAccessingSecurityScopedResource()
            defer { if granted { url.stopAccessingSecurityScopedResource() } }
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            let limit = 6 * 1024 * 1024
            guard info.isRegularFile == true, let size = info.fileSize, size <= limit else {
                throw DSHSkillCatalogError.tooLarge
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let transfer = try DSHSkillPackageTransfer(archive: file.read(upToCount: limit + 1) ?? Data())
            review = .init(plan: try await source.preview(transfer: transfer, using: client), transfer: transfer)
        }
    }

    private func load() async {
        do {
            installed = try await client.installedSkillPackages().packages
            available = try await source.cached().entries
        } catch DSHSkillCatalogError.catalogUnavailable {
        } catch { message = error.localizedDescription }
    }

    private func refresh() async throws {
        available = try await source.refresh().entries
        installed = try await client.installedSkillPackages().packages
        selected.removeAll()
    }

    private func versionText(_ release: DSHSkillInstallPlan.Release) -> Text {
        if !release.changesVersion { return Text("Installed") }
        if let previous = release.installedVersion {
            return Text("v\(previous) → v\(release.entry.version)")
        }
        return Text("Install v\(release.entry.version)")
    }

    private func change(_ id: String, _ action: DSHSkillPackageAction) async throws {
        installed = try await client.changeSkillPackage(id, action: action).packages
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        working = true
        message = nil
        Task {
            defer { working = false }
            do { try await operation() }
            catch { message = error.localizedDescription }
        }
    }

    private struct TransferDocument: FileDocument {
        static let readableContentTypes: [UTType] = [.json]
        let data: Data
        init(data: Data) { self.data = data }
        init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
        func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
    }
}
