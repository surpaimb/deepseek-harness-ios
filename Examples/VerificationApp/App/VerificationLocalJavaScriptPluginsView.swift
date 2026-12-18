#if DSH_LOCAL_JS_PLUGINS
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct VerificationLocalJavaScriptPluginsView: View {
    let store: DSHQuickJSPluginStore
    let onChanged: @MainActor () async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage("dshQuickJSPluginViewerAge") private var age = 0
    @State private var pages: [Page] = []
    @State private var entries: [DSHQuickJSPluginStore.Entry] = []
    @State private var draft = Draft()
    @State private var confirmation: Confirmation?
    @State private var importing = false
    @State private var working = false
    @State private var loaded = false
    @State private var notice: String?
    @State private var failure: String?
    @State private var applyFailure: String?

    private enum Page: Hashable { case onlineCatalog, editor, review(ReviewPage), installed(String) }

    private struct ReviewPage: Hashable {
        let id = UUID()
        let value: DSHQuickJSPluginStore.Review

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    private var viewerAge: Int? { age == 0 ? nil : age }

    private struct Draft {
        var id = ""
        var version = "1.0.0"
        var description = ""
        var source = "print(input.trim());"

        init() {}

        init(_ package: DSHQuickJSPluginPackage) {
            id = package.id
            version = package.version
            description = package.description
            source = package.source
        }

        func package() throws -> DSHQuickJSPluginPackage {
            try DSHQuickJSPluginPackage(id: id, version: version, description: description, source: source)
        }
    }

    private enum Confirmation: Identifiable {
        case install(DSHQuickJSPluginStore.Review)
        case enable(DSHQuickJSPluginStore.Entry)
        case remove(DSHQuickJSPluginStore.Entry)

        var id: String {
            switch self {
            case .install: "local-js-plugin-install-confirm"
            case .enable(let entry): "local-js-plugin-enable-\(entry.id)-confirm"
            case .remove(let entry): "local-js-plugin-remove-\(entry.id)-confirm"
            }
        }

        var title: String {
            switch self {
            case .install(let review): review.installed == nil ? "安装插件" : "升级插件"
            case .enable: "启用插件"
            case .remove: "移除插件"
            }
        }

        var subject: String {
            switch self {
            case .install(let review): "\(review.package.id) · \(review.package.version)"
            case .enable(let entry), .remove(let entry): "\(entry.id) · \(entry.version)"
            }
        }

        var message: String {
            switch self {
            case .install(let review): review.installed == nil ? "保存已预览的源码，安装后默认停用。" : "替换为已预览的源码，新版本默认停用。"
            case .enable: "允许 DSH 申请调用此版本。每次运行仍需工具审批。"
            case .remove: "删除已安装的源码和设置，并撤销工具使用权限。"
            }
        }

        var destructive: Bool {
            if case .remove = self { return true }
            return false
        }
    }

    var body: some View {
        NavigationStack(path: $pages) {
            catalog
                .navigationTitle("本机 JavaScript 插件")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { catalogToolbar }
                .navigationDestination(for: Page.self, destination: destination)
        }
        .disabled(working)
        .interactiveDismissDisabled(working)
        .sheet(item: $confirmation) { action in
            confirmationSheet(action)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json], onCompletion: importPackage)
        .task { await reload() }
    }

    private var catalog: some View {
        List {
            feedback
            retryApply
            NavigationLink(value: Page.onlineCatalog) {
                Label("在线目录", systemImage: "square.grid.2x2")
            }
            .accessibilityIdentifier("local-js-plugins-online-catalog")
            if !loaded && failure == nil {
                ProgressView("正在读取插件")
            } else if loaded && entries.isEmpty {
                ContentUnavailableView("暂无本机插件", systemImage: "puzzlepiece.extension",
                                       description: Text("新建脚本或从文件导入插件包。"))
            } else {
                ForEach(entries, content: installedRow)
            }
        }
        .refreshable { await refresh() }
    }

    private func installedRow(_ entry: DSHQuickJSPluginStore.Entry) -> some View {
        let restricted = !entry.isAvailable(viewerAge: viewerAge)
        let status = restricted ? "年龄限制" : (entry.enabled ? "已启用" : "已停用")
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Button {
                    clearFeedback()
                    pages.append(.installed(entry.id))
                } label: {
                    Text(entry.id)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityHint("查看版本和源码")
                .accessibilityIdentifier("local-js-plugin-detail-\(entry.id)")
                Text("\(entry.version) · \(status)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("local-js-plugin-installed-\(entry.id)")
            }

            Button {
                if entry.enabled { disable(entry) }
                else { confirmation = .enable(entry) }
            } label: {
                Image(systemName: entry.enabled ? "pause.circle" : "play.circle")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(entry.enabled ? "停用 \(entry.id)" : "启用 \(entry.id)")
            .accessibilityHint(entry.enabled ? "撤销此版本的工具权限" : "确认后允许 DSH 申请调用")
            .accessibilityIdentifier(entry.enabled ? "local-js-plugin-disable-\(entry.id)" : "local-js-plugin-enable-\(entry.id)")
            .disabled(restricted && !entry.enabled)
        }
        .buttonStyle(.borderless)
    }

    @ToolbarContentBuilder
    private var catalogToolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            iconButton("关闭", icon: "xmark", id: "local-js-plugins-close") { dismiss() }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            iconButton("导入插件", icon: "square.and.arrow.down", id: "local-js-plugins-import") { importing = true }
            iconButton("新建插件", icon: "plus", id: "local-js-plugins-new") { openEditor(Draft()) }
        }
    }

    @ViewBuilder
    private func destination(_ page: Page) -> some View {
        switch page {
        case .onlineCatalog:
            VerificationQuickJSPluginCatalogView(store: store, age: $age, onAgeChanged: onChanged, onReview: openReview)
        case .editor:
            editor
        case .review(let page):
            preview(page.value)
        case .installed(let id):
            if let entry = entries.first(where: { $0.id == id }) { detail(entry) }
        }
    }

    private var editor: some View {
        Form {
            feedback
            Section {
                TextField("插件 ID", text: $draft.id)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("local-js-plugin-id")
                TextField("版本", text: $draft.version)
                    .keyboardType(.numbersAndPunctuation)
                    .accessibilityIdentifier("local-js-plugin-version")
                TextField("用途", text: $draft.description, axis: .vertical)
                    .lineLimit(1...3)
                    .accessibilityIdentifier("local-js-plugin-description")
            } footer: {
                Text("ID 使用小写字母、数字和下划线。版本使用三段数字。")
            }
            Section("源码") {
                TextEditor(text: $draft.source)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .frame(minHeight: 170)
                    .accessibilityLabel("JavaScript 源码")
                    .accessibilityIdentifier("local-js-plugin-source")
            }
        }
        .navigationTitle("编辑插件")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("预览", systemImage: "eye", action: previewDraft)
                    .accessibilityIdentifier("local-js-plugin-preview")
                    .disabled(draft.id.isEmpty || draft.version.isEmpty || draft.description.isEmpty || draft.source.isEmpty)
            }
        }
    }

    private func preview(_ review: DSHQuickJSPluginStore.Review) -> some View {
        List {
            feedback
            Section {
                LabeledContent("插件 ID", value: review.package.id)
                if let previous = review.installed {
                    LabeledContent("版本", value: "\(previous.version) → \(review.package.version)")
                } else {
                    LabeledContent("版本", value: review.package.version)
                }
                Text(verbatim: review.package.description)
                if let entry = review.catalogEntry, let publisher = review.publisherFingerprint {
                    Label("已验证发布者", systemImage: "checkmark.seal")
                        .accessibilityIdentifier("quickjs-catalog-verified-publisher")
                    Text(verbatim: publisher).font(.footnote.monospaced()).textSelection(.enabled)
                    Link("插件详情", destination: entry.universalLink)
                }
            }
            fingerprint(review.sha256)
            source(review.package.source)
        }
        .navigationTitle("预览插件")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(review.installed == nil ? "安装" : "升级", systemImage: "square.and.arrow.down") {
                    confirmation = .install(review)
                }
                .accessibilityIdentifier("local-js-plugin-install")
            }
        }
    }

    private func detail(_ entry: DSHQuickJSPluginStore.Entry) -> some View {
        VerificationLocalJavaScriptPluginDetail(entry: entry, store: store, viewerAge: viewerAge, failure: failure,
                                                edit: { openEditor(Draft($0)) }, remove: { confirmation = .remove(entry) })
    }

    @ViewBuilder
    private var feedback: some View {
        if let failure {
            Label(failure, systemImage: "exclamationmark.circle")
                .font(.footnote)
                .foregroundStyle(.red)
                .accessibilityIdentifier("local-js-plugin-feedback")
        } else if let notice {
            Label(notice, systemImage: "checkmark.circle")
                .font(.footnote)
                .accessibilityIdentifier("local-js-plugin-feedback")
        }
    }

    @ViewBuilder
    private var retryApply: some View {
        if let applyFailure {
            VStack(alignment: .leading, spacing: 6) {
                Label(applyFailure, systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("重试更新 DSH", systemImage: "arrow.clockwise") { perform { await applyToDSH() } }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("local-js-plugin-retry-apply")
            }
        }
    }

    private func confirmationSheet(_ action: Confirmation) -> some View {
        NavigationStack {
            Form {
                Section {
                    Text(verbatim: action.subject).font(.headline)
                    Text(action.message).foregroundStyle(.secondary)
                }
                Button(action.title, role: action.destructive ? .destructive : nil) {
                    confirmation = nil
                    apply(action)
                }
                .frame(minHeight: 44)
                .accessibilityIdentifier(action.id)
            }
            .navigationTitle(action.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    iconButton("取消", icon: "xmark", id: "local-js-plugin-cancel-confirmation") { confirmation = nil }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func iconButton(_ title: String, icon: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityIdentifier(id)
    }

    private func openEditor(_ value: Draft) {
        clearFeedback()
        draft = value
        pages.append(.editor)
    }

    private func openReview(_ value: DSHQuickJSPluginStore.Review) {
        pages.append(.review(ReviewPage(value: value)))
    }

    private func previewDraft() {
        perform {
            let package = try draft.package()
            let reviewed = try await store.preview(package)
            openReview(reviewed)
        }
    }

    private func importPackage(_ result: Result<URL, Error>) {
        perform {
            let url = try result.get()
            let package = try await Task.detached(priority: .userInitiated) { try Self.readPackage(url) }.value
            let reviewed = try await store.preview(package)
            openReview(reviewed)
        }
    }

    private func apply(_ action: Confirmation) {
        perform {
            switch action {
            case .install(let reviewed):
                try await store.install(reviewed, viewerAge: viewerAge)
                pages.removeAll()
                notice = reviewed.installed == nil ? "已安装，当前停用" : "已升级，当前停用"
            case .enable(let entry):
                try await store.setEnabled(true, for: entry, viewerAge: viewerAge)
                notice = "已启用"
            case .remove(let entry):
                try await store.remove(entry)
                pages.removeAll()
                notice = "已移除"
            }
            await catalogChanged()
        }
    }

    private func disable(_ entry: DSHQuickJSPluginStore.Entry) {
        perform {
            try await store.setEnabled(false, for: entry)
            notice = "已停用"
            await catalogChanged()
        }
    }

    private func catalogChanged() async {
        await reload()
        await applyToDSH()
    }

    private func applyToDSH() async {
        do {
            try await onChanged()
            applyFailure = nil
        } catch { applyFailure = "更改已保存。DSH 工具更新失败：\(error.localizedDescription)" }
    }

    private func refresh() async {
        guard !working else { return }
        working = true
        defer { working = false }
        failure = nil
        await reload()
        await applyToDSH()
    }

    private func reload() async {
        do {
            entries = try await store.entries()
            loaded = true
        } catch { failure = pluginErrorText(error) }
    }

    private func clearFeedback() {
        failure = nil
        notice = nil
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        clearFeedback()
        working = true
        Task {
            defer { working = false }
            do { try await action() }
            catch { failure = pluginErrorText(error) }
        }
    }

    nonisolated private static func readPackage(_ url: URL) throws -> DSHQuickJSPluginPackage {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<DSHQuickJSPluginPackage, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { file in
            result = Result { try decodePackage(file) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw DSHQuickJSPluginError.invalidPackage }
        return try result.get()
    }

    nonisolated private static func decodePackage(_ url: URL) throws -> DSHQuickJSPluginPackage {
        let limit = 400 * 1024
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink == false,
              let size = attributes.fileSize, (1...limit).contains(size) else { throw DSHQuickJSPluginError.invalidPackage }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var bytes = Data()
        while let chunk = try file.read(upToCount: min(64 * 1024, limit + 1 - bytes.count)), !chunk.isEmpty {
            bytes.append(chunk)
            guard bytes.count <= limit else { throw DSHQuickJSPluginError.invalidPackage }
        }
        return try DSHQuickJSPluginPackage(archive: bytes)
    }
}

@MainActor
private struct VerificationLocalJavaScriptPluginDetail: View {
    let entry: DSHQuickJSPluginStore.Entry
    let store: DSHQuickJSPluginStore
    let viewerAge: Int?
    let failure: String?
    let edit: (DSHQuickJSPluginPackage) -> Void
    let remove: () -> Void

    @State private var package: DSHQuickJSPluginPackage?
    @State private var loadError: String?

    var body: some View {
        List {
            if let error = failure ?? loadError {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red)
            }
            Section {
                LabeledContent("版本", value: entry.version)
                LabeledContent("状态", value: entry.enabled ? "已启用" : "已停用")
                if let publisher = entry.publisherFingerprint {
                    Label("签名目录", systemImage: "checkmark.seal")
                    Text(verbatim: publisher).font(.footnote.monospaced()).textSelection(.enabled)
                }
                Text(verbatim: entry.description)
            }
            fingerprint(entry.sha256)
            if !entry.isAvailable(viewerAge: viewerAge) {
                Label("年龄限制", systemImage: "lock")
            } else if let package { source(package.source) }
            else if loadError == nil { ProgressView("正在读取源码") }
            Button("移除插件", systemImage: "trash", role: .destructive, action: remove)
                .frame(minHeight: 44)
                .accessibilityIdentifier("local-js-plugin-remove-\(entry.id)")
        }
        .navigationTitle(entry.id)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if entry.publisherFingerprint == nil {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        if let package { edit(package) }
                    } label: {
                        Label("编辑新版本", systemImage: "pencil")
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityIdentifier("local-js-plugin-edit-\(entry.id)")
                    .disabled(package == nil)
                }
            }
        }
        .task(id: entry.sha256) {
            package = nil
            loadError = nil
            guard entry.isAvailable(viewerAge: viewerAge) else { return }
            do { package = try await store.package(for: entry, viewerAge: viewerAge) }
            catch { loadError = pluginErrorText(error) }
        }
    }
}

private func fingerprint(_ digest: String) -> some View {
    Section("SHA-256") {
        Text(verbatim: digest)
            .font(.system(.footnote, design: .monospaced))
            .textSelection(.enabled)
            .accessibilityIdentifier("local-js-plugin-review-digest")
    }
}

private func source(_ code: String) -> some View {
    Section("源码") {
        Text(verbatim: code)
            .font(.system(.footnote, design: .monospaced))
            .textSelection(.enabled)
            .accessibilityIdentifier("local-js-plugin-review-source")
    }
}

private func pluginErrorText(_ error: Error) -> String {
    switch error as? DSHQuickJSPluginError {
    case .invalidPackage: "插件无效。请检查 ID、版本、用途和源码。"
    case .invalidStorage, .invalidState: "无法读取本机插件目录。"
    case .staleReview: "插件已变化，请刷新后重新确认。"
    case .versionConflict: "请输入高于已安装版本的版本号。"
    case .catalogFull: "已达到本机插件数量上限。"
    default: error.localizedDescription
    }
}
#endif
