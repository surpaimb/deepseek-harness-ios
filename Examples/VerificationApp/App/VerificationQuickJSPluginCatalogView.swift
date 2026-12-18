#if DSH_LOCAL_JS_PLUGINS
import SwiftUI

@MainActor
struct VerificationQuickJSPluginCatalogView: View {
    let store: DSHQuickJSPluginStore
    @Binding var age: Int
    let onAgeChanged: @MainActor () async throws -> Void
    let onReview: (DSHQuickJSPluginStore.Review) -> Void

    @AppStorage("dshQuickJSPluginCatalogEndpoint") private var endpoint = ""
    @AppStorage("dshQuickJSPluginCatalogKey") private var signingKey = ""
    @AppStorage("dshQuickJSPluginCatalogLinkOrigin") private var linkOrigin = ""
    @State private var editingSource = false
    @State private var catalog: DSHQuickJSPluginCatalog?
    @State private var source: DSHQuickJSPluginCatalogSource?
    @State private var work: Task<Void, Never>?
    @State private var failure: String?

    private var viewerAge: Int? { age == 0 ? nil : age }
    private var configured: Bool { !endpoint.isEmpty && !signingKey.isEmpty && !linkOrigin.isEmpty }

    var body: some View {
        Form {
            sourceSettings
            if let failure {
                Label(failure, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("quickjs-catalog-error")
            }
            if let catalog {
                Section {
                    ForEach(catalog.entries, content: releaseRow)
                } header: {
                    Text("已验证目录 · \(catalog.revision)").accessibilityIdentifier("quickjs-catalog-revision")
                }
            }
        }
        .navigationTitle("JavaScript 目录")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if work != nil { ProgressView().accessibilityLabel("处理中") }
                else {
                    Button { load(online: true) } label: {
                        Label("刷新目录", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .disabled(!configured)
                    .accessibilityIdentifier("quickjs-catalog-refresh")
                }
            }
        }
        .task {
            if configured { load(online: false) }
            else { editingSource = true }
        }
        .onDisappear { work?.cancel() }
    }

    private var sourceSettings: some View {
        Section {
            DisclosureGroup("发布来源", isExpanded: $editingSource) {
                TextField("目录 HTTPS 地址", text: $endpoint).keyboardType(.URL)
                    .onChange(of: endpoint) { _, _ in resetSource() }
                TextField("通用链接域", text: $linkOrigin).keyboardType(.URL)
                    .onChange(of: linkOrigin) { _, _ in resetSource() }
                TextField("发布者公钥（Base64）", text: $signingKey)
                    .onChange(of: signingKey) { _, _ in resetSource() }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            Picker("年龄", selection: $age) {
                Text("未填写").tag(0)
                ForEach(1...18, id: \.self) { age in Text(age == 18 ? "18 岁及以上" : "\(age) 岁").tag(age) }
            }
            .accessibilityIdentifier("quickjs-catalog-age")
            .onChange(of: age) { _, _ in applyAge() }
        }
        .disabled(work != nil)
    }

    private func releaseRow(_ entry: DSHQuickJSPluginCatalog.Entry) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: entry.id).font(.headline)
                Text(verbatim: entry.description).font(.subheadline)
                Text("\(entry.version) · \(entry.minimumAge == 0 ? "全年龄" : "\(entry.minimumAge)+")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { review(entry) } label: {
                Label("审阅 \(entry.id)", systemImage: "arrow.down.doc").labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityIdentifier("quickjs-catalog-review-\(entry.id)")
            .disabled(work != nil || !entry.isAvailable(viewerAge: viewerAge))
        }
        .buttonStyle(.borderless)
    }

    private func resetSource() {
        source = nil
        catalog = nil
        failure = nil
    }

    private func load(online: Bool) {
        guard work == nil, configured else { return }
        failure = nil
        work = Task {
            defer { work = nil }
            do {
                let source = try catalogSource()
                let result: DSHQuickJSPluginCatalog
                if online { result = try await source.refresh() }
                else { result = try await source.cached() }
                try Task.checkCancellation()
                catalog = result
            } catch DSHQuickJSPluginCatalogError.catalogUnavailable where !online {
                catalog = nil
            } catch is CancellationError {
                return
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func review(_ entry: DSHQuickJSPluginCatalog.Entry) {
        guard work == nil, let source else { return }
        failure = nil
        let declaredAge = viewerAge
        work = Task {
            defer { work = nil }
            do {
                let review = try await source.preview(entry, viewerAge: declaredAge, using: store)
                try Task.checkCancellation()
                onReview(review)
            } catch is CancellationError {
                return
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func applyAge() {
        guard work == nil else { return }
        failure = nil
        work = Task {
            defer { work = nil }
            do { try await onAgeChanged() }
            catch { failure = error.localizedDescription }
        }
    }

    private func catalogSource() throws -> DSHQuickJSPluginCatalogSource {
        if let source { return source }
        guard let address = URL(string: endpoint), let links = URL(string: linkOrigin),
              let key = Data(base64Encoded: signingKey) else { throw DSHQuickJSPluginCatalogError.invalidSource }
        let cache = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true)
            .appending(path: "DSH/LocalJavaScript/Catalogs", directoryHint: .isDirectory)
        #if DEBUG && targetEnvironment(simulator)
        let allowLoopbackHTTP = true
        #else
        let allowLoopbackHTTP = false
        #endif
        let created = try DSHQuickJSPluginCatalogSource(endpoint: address, signingKey: key,
            universalLinkOrigin: links, cacheDirectory: cache, allowLoopbackHTTP: allowLoopbackHTTP)
        source = created
        return created
    }
}
#endif
