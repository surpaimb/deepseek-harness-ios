#if DSH_MINI_APP_REACT
import DSHRuntime
import SwiftUI
import UniformTypeIdentifiers
#if DSH_MINI_APP_WIDGET
import WidgetKit
#endif

@MainActor
struct VerificationMiniAppStudio: View {
    nonisolated static let defaultAccountScope = "verification-local-mini-app-studio"
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: VerificationMiniAppStudioModel
    @State private var importing = false
    @State private var showingCatalog = false
    private let accountScope: String

    init(accountScope: String = VerificationMiniAppStudio.defaultAccountScope) {
        self.accountScope = accountScope
        _model = StateObject(wrappedValue: VerificationMiniAppStudioModel(accountScope: accountScope))
    }

    var body: some View {
        NavigationStack {
            Form {
                editor
                if let review = model.review { installSection(review) }
                if !model.installed.isEmpty { library }
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                }
            }
            .navigationTitle("Mini App 工作室")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { controls }
            .task { await model.loadLibrary() }
            .onDisappear { model.cancel() }
            .fileImporter(isPresented: $importing, allowedContentTypes: Self.sourceTypes) { result in
                switch result {
                case .success(let url): model.importSource(url)
                case .failure(let error): model.error = error.localizedDescription
                }
            }
            .sheet(item: $model.preview) { VerificationMiniAppSheet(presentation: $0) }
            .sheet(isPresented: $showingCatalog) { VerificationMiniAppCatalogView(accountScope: accountScope) }
        }
    }

    private static let sourceTypes: [UTType] = [.json, .javaScript, .plainText] +
        ["jsx", "tsx", "ts"].compactMap { UTType(filenameExtension: $0) }

    private var editor: some View {
        Section {
            TextField("名称", text: $model.draft.name)
                .accessibilityIdentifier("mini-app-studio-name")
            TextEditor(text: $model.draft.code)
                .font(.system(.body, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .frame(minHeight: 220)
                .accessibilityLabel("入口源码")
                .accessibilityIdentifier("mini-app-studio-source")
        } header: {
            Text(model.draft.entry)
        }
        .disabled(model.busy)
    }

    private func installSection(_ review: VerificationMiniAppStudioModel.Review) -> some View {
        Section("待安装") {
            LabeledContent(review.package.manifest.name, value: "v\(review.package.manifest.version)")
            Button(review.isUpdate ? "更新并预览" : "安装并预览", systemImage: "play.rectangle") {
                model.install(review)
            }
            .disabled(model.busy)
            .accessibilityIdentifier("mini-app-studio-install")
        }
    }

    private var library: some View {
        Section("已安装") {
            ForEach(model.installed, id: \.id) { manifest in
                HStack {
                    Button {
                        model.open(manifest)
                    } label: {
                        LabeledContent {
                            Image(systemName: "play.rectangle").accessibilityHidden(true)
                        } label: {
                            Text(manifest.name)
                        }
                    }
                    .accessibilityHint("打开离线预览")
                    #if DSH_MINI_APP_WIDGET
                    if model.canPin {
                        let pinned = model.pinnedIDs.contains(manifest.id)
                        Button {
                            model.setPinned(!pinned, manifest: manifest)
                        } label: {
                            Image(systemName: pinned ? "pin.fill" : "pin")
                                .foregroundStyle(pinned ? Color.accentColor : Color.secondary)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(pinned ? "从主屏幕小组件取消固定" : "固定到主屏幕小组件")
                        .accessibilityValue(Text(manifest.name))
                        .accessibilityIdentifier("mini-app-widget-pin-\(manifest.id)")
                    }
                    #endif
                }
                .disabled(model.busy)
            }
        }
    }

    @ToolbarContentBuilder
    private var controls: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("关闭", systemImage: "xmark") { dismiss() }
                .labelStyle(.iconOnly)
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if model.busy { ProgressView().accessibilityLabel("处理中") }
            Button("在线目录", systemImage: "square.grid.2x2") { showingCatalog = true }
                .labelStyle(.iconOnly)
                .disabled(model.busy)
                .accessibilityIdentifier("mini-app-catalog-open")
            Button("导入源码", systemImage: "folder") { importing = true }
                .labelStyle(.iconOnly)
                .disabled(model.busy)
            Button("编译", systemImage: "hammer") { model.compile() }
                .labelStyle(.iconOnly)
                .disabled(model.busy || model.draft.code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityHint("在本机编译当前源码")
                .accessibilityIdentifier("mini-app-studio-compile")
        }
    }
}

@MainActor
final class VerificationMiniAppStudioModel: ObservableObject {
    struct Draft: Sendable {
        var name: String
        var code: String
        let id: String
        let version: Int
        let entry: String
        let html: String
        let modules: [String: String]
        let assets: [String: Data]
        let stylesheet: String?

        init(source: DSHMiniAppSourcePackage) throws {
            guard source.formatVersion == 1, let code = source.modules[source.entryModule] else {
                throw DSHMiniAppCompilationError.invalidSourcePackage
            }
            name = source.manifest.name
            self.code = code
            id = source.manifest.id
            version = source.manifest.version
            entry = source.entryModule
            html = source.manifest.entryPoint
            modules = source.modules
            assets = source.assets
            stylesheet = source.stylesheet
        }

        init(id: String, name: String, entry: String, code: String) {
            self.id = id
            self.name = name
            self.entry = entry
            self.code = code
            version = 1
            html = "index.html"
            modules = [:]
            assets = [:]
            stylesheet = nil
        }

        func source(version: Int) -> DSHMiniAppSourcePackage {
            var sourceModules = modules
            sourceModules[entry] = code
            return .init(manifest: .init(id: id, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                         version: version, entryPoint: html),
                         entryModule: entry, modules: sourceModules, assets: assets, stylesheet: stylesheet)
        }

        static let sample = Draft(id: "verification-react-sample", name: "计数器", entry: "src/main.jsx", code: """
        import React, { useState } from 'react';
        import { createRoot } from 'react-dom/client';
        import { unstable_NormalPriority, unstable_scheduleCallback } from 'scheduler';

        function Counter() {
          const [count, setCount] = useState(0);
          return <button id="counter" onClick={() => setCount(count + 1)}>点击次数：{count}</button>;
        }

        const element = document.getElementById('root');
        element.dataset.reactVersion = React.version;
        createRoot(element).render(<Counter />);
        unstable_scheduleCallback(unstable_NormalPriority, () => element.dataset.scheduler = 'ready');
        """)
    }

    struct Review {
        let package: DSHMiniAppPackage
        let isUpdate: Bool
    }

    @Published var draft: Draft = .sample {
        didSet { review = nil }
    }
    @Published private(set) var review: Review?
    @Published private(set) var busy = false
    @Published private(set) var installed: [DSHMiniAppManifest] = []
    #if DSH_MINI_APP_WIDGET
    @Published private(set) var pinnedIDs: Set<String> = []
    var canPin: Bool { accountScope == VerificationMiniAppStudio.defaultAccountScope }
    #endif
    @Published var preview: VerificationIntentRouter.MiniAppPresentation?
    @Published var error: String?

    private let accountScope: String
    private var task: Task<Void, Never>?

    init(accountScope: String) {
        self.accountScope = accountScope
    }

    func loadLibrary() async {
        do { try await reloadLibrary(from: DSHMiniAppStore.scoped(to: accountScope)) }
        catch is CancellationError {}
        catch { self.error = error.localizedDescription }
    }

    func compile() {
        let current = draft
        review = nil
        start { model in
            let store = try DSHMiniAppStore.scoped(to: model.accountScope)
            model.review = try await Self.prepare(current, store: store)
        }
    }

    func install(_ review: Review) {
        start { model in
            let store = try DSHMiniAppStore.scoped(to: model.accountScope)
            let route = try await Self.publish(review, store: store)
            if model.accountScope == VerificationMiniAppStudio.defaultAccountScope {
                VerificationShortcuts.refreshInstalledMiniApps()
            }
            model.review = nil
            try await model.reloadLibrary(from: store)
            try await model.show(route, store: store)
        }
    }

    func open(_ manifest: DSHMiniAppManifest) {
        start { model in
            let store = try DSHMiniAppStore.scoped(to: model.accountScope)
            try await model.show(DSHMiniAppRoute(id: manifest.id), store: store)
        }
    }

    func importSource(_ url: URL) {
        start { model in
            let loaded = try await Task.detached(priority: .userInitiated) { try Self.readSource(url) }.value
            try Task.checkCancellation()
            model.draft = loaded
        }
    }

    func cancel() { task?.cancel() }

    private func reloadLibrary(from store: DSHMiniAppStore) async throws {
        installed = try await store.list()
        #if DSH_MINI_APP_WIDGET
        guard canPin, let pins = try? VerificationMiniAppPins() else { return }
        do {
            let manifests = Dictionary(uniqueKeysWithValues: installed.map { ($0.id, $0.name) })
            let previous = try pins.read()
            let current = try pins.synchronize(installed: manifests)
            pinnedIDs = Set(current.map(\.routeID))
            if previous != current { WidgetCenter.shared.reloadTimelines(ofKind: VerificationMiniAppPins.widgetKind) }
        } catch {
            self.error = error.localizedDescription
        }
        #endif
    }

    #if DSH_MINI_APP_WIDGET
    func setPinned(_ pinned: Bool, manifest: DSHMiniAppManifest) {
        guard canPin, installed.contains(manifest), !busy else { return }
        do {
            let entries = try VerificationMiniAppPins().setPinned(pinned, routeID: manifest.id, name: manifest.name)
            pinnedIDs = Set(entries.map(\.routeID))
            WidgetCenter.shared.reloadTimelines(ofKind: VerificationMiniAppPins.widgetKind)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
    #endif

    private func start(_ operation: @escaping @MainActor (VerificationMiniAppStudioModel) async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        task = Task { [weak self] in
            guard let self else { return }
            defer { self.busy = false; self.task = nil }
            do { try await operation(self) }
            catch is CancellationError {}
            catch { self.error = error.localizedDescription }
        }
    }

    private func show(_ route: DSHMiniAppRoute, store: DSHMiniAppStore) async throws {
        let package = try await store.open(route)
        let viewer = try await DSHMiniAppViewer.open(route, store: store)
        try Task.checkCancellation()
        preview = .init(route: route, name: package.manifest.name, viewer: viewer)
    }

    static func prepare(_ draft: Draft, store: DSHMiniAppStore) async throws -> Review {
        guard draft.version > 0 else { throw DSHMiniAppError.invalidManifest }
        let previous = try await store.list().first { $0.id == draft.id }
        let version: Int
        if let previous {
            let (incremented, overflow) = previous.version.addingReportingOverflow(1)
            guard !overflow else { throw DSHMiniAppError.versionMustIncrease }
            version = incremented
        } else {
            version = draft.version
        }
        let assets = Bundle.main.bundleURL.appendingPathComponent("ReactMiniAppAssets", isDirectory: true)
        let package = try await DSHMiniAppCompiler(assetsDirectory: assets).compile(draft.source(version: version))
        try Task.checkCancellation()
        return Review(package: package, isUpdate: previous != nil)
    }

    static func publish(_ review: Review, store: DSHMiniAppStore) async throws -> DSHMiniAppRoute {
        try Task.checkCancellation()
        if review.isUpdate { return try await store.update(review.package) }
        return try await store.install(review.package)
    }

    nonisolated static func readSource(_ url: URL) throws -> Draft {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<Draft, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { file in
            result = Result { try decodeSource(file) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw DSHMiniAppCompilationError.invalidSourcePackage }
        return try result.get()
    }

    nonisolated private static func decodeSource(_ url: URL) throws -> Draft {
        let extensionName = url.pathExtension.lowercased()
        let archive = extensionName == "json"
        guard archive || ["js", "jsx", "ts", "tsx"].contains(extensionName) else {
            throw DSHMiniAppCompilationError.invalidSourcePackage
        }
        let limit = archive ? DSHMiniAppPackage.maximumArchiveBytes : 128 * 1024
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size > 0 else { throw DSHMiniAppCompilationError.invalidSourcePackage }
        guard size <= limit else { throw DSHMiniAppError.packageTooLarge }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var bytes = Data()
        while let chunk = try file.read(upToCount: min(64 * 1024, limit + 1 - bytes.count)), !chunk.isEmpty {
            bytes.append(chunk)
            guard bytes.count <= limit else { throw DSHMiniAppError.packageTooLarge }
        }
        if archive { return try Draft(source: DSHMiniAppSourcePackage(archive: bytes)) }
        guard let code = String(data: bytes, encoding: .utf8) else { throw DSHMiniAppCompilationError.invalidSourcePackage }
        let visibleName = url.deletingPathExtension().lastPathComponent.unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
        let name = String(String.UnicodeScalarView(visibleName).prefix(36)).trimmingCharacters(in: .whitespacesAndNewlines)
        return Draft(id: "studio-" + UUID().uuidString.lowercased(), name: name.isEmpty ? "Mini App" : name,
                     entry: "src/main." + extensionName, code: code)
    }
}
#if DEBUG && targetEnvironment(simulator)
import WebKit

@MainActor
enum VerificationMiniAppStudioSmoke {
    static func run() async throws -> [String: Bool] {
        let run = UUID().uuidString.lowercased()
        let store = try DSHMiniAppStore.scoped(to: "verification-react-smoke-" + run)
        let importURL = FileManager.default.temporaryDirectory.appendingPathComponent(run).appendingPathExtension("json")
        defer { try? FileManager.default.removeItem(at: importURL) }

        var edited = VerificationMiniAppStudioModel.Draft.sample
        edited.code = edited.code.replacingOccurrences(of: "useState(0)", with: "useState(4)")
        try JSONEncoder().encode(edited.source(version: 1)).write(to: importURL, options: .atomic)
        let imported = try VerificationMiniAppStudioModel.readSource(importURL)
        let route = try DSHMiniAppRoute(id: imported.id)
        do {
            let review = try await VerificationMiniAppStudioModel.prepare(imported, store: store)
            let before = try await store.list()
            let installed = try await VerificationMiniAppStudioModel.publish(review, store: store)
            let viewer = try await DSHMiniAppViewer.open(installed, store: store)
            let rendered = try await wait("""
            document.getElementById('counter')?.textContent === '点击次数：4' &&
            document.getElementById('root')?.dataset.reactVersion === '18.3.1' &&
            document.getElementById('root')?.dataset.scheduler === 'ready' &&
            typeof Worker === 'undefined'
            """, in: viewer.webView)
            _ = try await viewer.webView.evaluateJavaScript("document.getElementById('counter')?.click(); true")
            let interactive = try await wait(
                "document.getElementById('counter')?.textContent === '点击次数：5'", in: viewer.webView
            )

            var update = imported
            update.code = update.code.replacingOccurrences(of: "useState(4)", with: "useState(7)")
            let updateReview = try await VerificationMiniAppStudioModel.prepare(update, store: store)
            let versionBeforeUpdate = try await store.open(route).manifest.version
            let updatedRoute = try await VerificationMiniAppStudioModel.publish(updateReview, store: store)
            let versionAfterUpdate = try await store.open(updatedRoute).manifest.version
            let nextViewer = try await DSHMiniAppViewer.open(updatedRoute, store: store)
            let updated = try await wait(
                "document.getElementById('counter')?.textContent === '点击次数：7'", in: nextViewer.webView
            )
            try await store.remove(route)
            return [
                "studioSourceArchiveImported": imported.code == edited.code,
                "studioCompileIsSeparateFromInstall": before.isEmpty && !review.isUpdate && route == installed,
                "studioBundledReactAndScheduler": rendered,
                "studioReactHandlesClick": interactive,
                "studioUpdateRespectsVersion": updateReview.isUpdate && versionBeforeUpdate == 1 &&
                    versionAfterUpdate == 2 && updatedRoute == route && updated,
            ]
        } catch {
            try? await store.remove(route)
            throw error
        }
    }

    private static func wait(_ expression: String, in view: WKWebView) async throws -> Bool {
        for _ in 0..<40 {
            if (try? await view.evaluateJavaScript(expression) as? Bool) == true { return true }
            try await Task.sleep(for: .milliseconds(200))
        }
        return false
    }
}
#endif
#endif
