#if DSH_MINI_APP_REACT
import DSHRuntime
import SwiftUI

@MainActor
struct VerificationMiniAppCatalogView: View {
    let accountScope: String

    @Environment(\.dismiss) private var dismiss
    @AppStorage("dshMiniAppCatalogEndpoint") private var endpoint = ""
    @AppStorage("dshMiniAppCatalogKey") private var signingKey = ""
    @AppStorage("dshMiniAppCatalogLinkOrigin") private var linkOrigin = ""
    @State private var declaredAge = 0
    @State private var editingSource = false
    @State private var source: DSHMiniAppCatalogSource?
    @State private var entries: [DSHMiniAppCatalog.Entry] = []
    @State private var installed: [DSHMiniAppManifest] = []
    @State private var work: Task<Void, Never>?
    @State private var pending: Approval?
    @State private var presentation: VerificationIntentRouter.MiniAppPresentation?
    @State private var error: String?

    private enum Approval {
        case install(DSHMiniAppInstallReview)
        case remove(DSHMiniAppManifest)

        var title: String {
            switch self {
            case .install(let review):
                return review.installedVersion == nil ? "安装 \(review.entry.manifest.name)？" : "更新 \(review.entry.manifest.name)？"
            case .remove(let manifest):
                return "移除 \(manifest.name)？"
            }
        }
    }

    private var viewerAge: Int? { declaredAge == 0 ? nil : declaredAge }

    var body: some View {
        NavigationStack {
            Form {
                sourceSettings
                if !entries.isEmpty { availableReleases }
                if !installed.isEmpty { library }
                if let error { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary) }
            }
            .navigationTitle("Mini App 目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
                ToolbarItem(placement: .primaryAction) {
                    if work != nil { ProgressView().accessibilityLabel("处理中") }
                    else {
                        Button("刷新目录", systemImage: "arrow.clockwise") { load(online: true) }
                            .labelStyle(.iconOnly)
                            .disabled(endpoint.isEmpty || signingKey.isEmpty || linkOrigin.isEmpty)
                    }
                }
            }
            .task {
                if !endpoint.isEmpty && !signingKey.isEmpty && !linkOrigin.isEmpty { load(online: false) }
                else { editingSource = true }
            }
            .onDisappear { work?.cancel() }
            .confirmationDialog(pending?.title ?? "", isPresented: Binding(
                get: { pending != nil }, set: { if !$0 { pending = nil } }
            ), titleVisibility: .visible, presenting: pending) { approval in
                switch approval {
                case .install(let review):
                    Button(review.installedVersion == nil ? "安装" : "更新") { install(review) }
                case .remove(let manifest):
                    Button("移除", role: .destructive) { remove(manifest) }
                }
            } message: { approval in
                if case .install(let review) = approval {
                    Text("v\(review.entry.manifest.version) · \(ageLabel(review.entry))")
                }
            }
            .sheet(item: $presentation) { VerificationMiniAppSheet(presentation: $0) }
        }
    }

    private var sourceSettings: some View {
        Section {
            DisclosureGroup("发布来源", isExpanded: $editingSource) {
                TextField("目录 HTTPS 地址", text: $endpoint)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .onChange(of: endpoint) { _, _ in resetSource() }
                TextField("通用链接域", text: $linkOrigin)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .onChange(of: linkOrigin) { _, _ in resetSource() }
                TextField("发布者公钥（Base64）", text: $signingKey)
                    .onChange(of: signingKey) { _, _ in resetSource() }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            Picker("年龄", selection: $declaredAge) {
                Text("未填写").tag(0)
                ForEach(1...18, id: \.self) { age in Text(age == 18 ? "18 岁及以上" : "\(age) 岁").tag(age) }
            }
        }
        .disabled(work != nil)
    }

    private var availableReleases: some View {
        Section("目录") {
            ForEach(entries) { entry in
                let installedVersion = installed.first { $0.id == entry.id }?.version
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.manifest.name)
                        Text(entry.summary).font(.subheadline)
                        Text("v\(entry.manifest.version) · \(ageLabel(entry))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if installedVersion.map({ $0 < entry.manifest.version }) ?? true {
                        Button {
                            review(entry)
                        } label: {
                            Image(systemName: installedVersion == nil ? "arrow.down.circle" : "arrow.triangle.circlepath")
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel(installedVersion == nil ? "安装 \(entry.manifest.name)" : "更新 \(entry.manifest.name)")
                        .disabled(!entry.isAvailable(viewerAge: viewerAge))
                    }
                }
                .buttonStyle(.borderless)
            }
        }
        .disabled(work != nil)
    }

    private var library: some View {
        Section("已安装") {
            ForEach(installed, id: \.id) { manifest in
                let listing = entries.first { $0.id == manifest.id }
                HStack {
                    Text(manifest.name)
                    Spacer()
                    Button { if let listing { open(listing) } } label: {
                        Image(systemName: "play.circle").frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("打开 \(manifest.name)")
                    .disabled(listing?.isAvailable(viewerAge: viewerAge) != true)
                    Button(role: .destructive) { pending = .remove(manifest) } label: {
                        Image(systemName: "trash").frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("移除 \(manifest.name)")
                }
                .buttonStyle(.borderless)
            }
        }
        .disabled(work != nil)
    }

    private func ageLabel(_ entry: DSHMiniAppCatalog.Entry) -> String {
        entry.minimumAge == 0 ? "全年龄" : "\(entry.minimumAge)+"
    }

    private func resetSource() {
        source = nil
        entries = []
        installed = []
        pending = nil
        error = nil
    }

    private func load(online: Bool) {
        run {
            guard let catalogURL = URL(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let origin = URL(string: linkOrigin.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let key = Data(base64Encoded: signingKey.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw DSHMiniAppCatalogError.invalidSource
            }
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            let client = try DSHMiniAppCatalogSource(endpoint: catalogURL, signingKey: key, universalLinkOrigin: origin,
                                                     cacheDirectory: support.appendingPathComponent("VerificationMiniAppCatalogs"))
            source = client
            try await reloadInstalled(using: client)
            do { entries = online ? try await client.refresh().entries : try await client.cached().entries }
            catch DSHMiniAppCatalogError.catalogUnavailable where !online { entries = [] }
        }
    }

    private func review(_ entry: DSHMiniAppCatalog.Entry) {
        guard let source else { return }
        run { pending = .install(try await source.preview(id: entry.id, accountID: accountScope, viewerAge: viewerAge)) }
    }

    private func install(_ review: DSHMiniAppInstallReview) {
        guard let source else { return }
        run {
            try await source.install(review, accountID: accountScope, viewerAge: viewerAge)
            try await reloadInstalled(using: source)
        }
    }

    private func open(_ entry: DSHMiniAppCatalog.Entry) {
        guard let source else { return }
        run {
            guard let route = try await source.route(for: entry.universalLink, viewerAge: viewerAge) else {
                throw DSHMiniAppCatalogError.entryUnavailable
            }
            let store = try await source.installationStore(for: accountScope)
            let name = try await store.open(route).manifest.name
            let viewer = try await DSHMiniAppViewer.open(route, store: store)
            try Task.checkCancellation()
            presentation = .init(route: route, name: name, viewer: viewer)
        }
    }

    private func remove(_ manifest: DSHMiniAppManifest) {
        guard let source else { return }
        run {
            let store = try await source.installationStore(for: accountScope)
            try await store.remove(DSHMiniAppRoute(id: manifest.id))
            try await reloadInstalled(using: source)
        }
    }

    private func reloadInstalled(using source: DSHMiniAppCatalogSource) async throws {
        installed = try await source.installationStore(for: accountScope).list()
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        error = nil
        work = Task {
            defer { work = nil }
            do { try await action() }
            catch is CancellationError {}
            catch { self.error = error.localizedDescription }
        }
    }
}
#endif
