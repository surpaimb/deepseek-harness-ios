import DSHRuntime
import SwiftUI

@MainActor
struct VerificationBundledPluginsView: View {
    let client: DSHClient
    @Environment(\.dismiss) private var dismiss
    @State private var plugins: [DSHBundledPlugin] = []
    @State private var working = false
    @State private var error: String?
    @State private var imageCapabilities: DSHReviewedImageCapabilities?
    @State private var showingImageCapabilities = false

    var body: some View {
        NavigationStack {
            List {
                if let error { Text(error).foregroundStyle(.secondary).font(.footnote) }
                if plugins.isEmpty && !working && error == nil {
                    ContentUnavailableView("暂无随包插件", systemImage: "puzzlepiece.extension")
                }
                ForEach(plugins, content: pluginRow)
            }
            .overlay { if working && plugins.isEmpty { ProgressView() } }
            .navigationTitle("随包插件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("关闭随包插件")
                }
            }
            .task { await refresh() }
            .refreshable { await refresh() }
        }
        .sheet(isPresented: $showingImageCapabilities, onDismiss: { imageCapabilities = nil }) {
            if let imageCapabilities { VerificationImageCapabilitiesView(capabilities: imageCapabilities) }
        }
    }

    private func pluginRow(_ plugin: DSHBundledPlugin) -> some View {
        HStack {
            Image(systemName: plugin.enabled ? "checkmark.circle.fill" : "puzzlepiece.extension")
                .foregroundStyle(plugin.enabled ? Color.accentColor : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(plugin.id)
                Text("\(plugin.installedVersion ?? plugin.version) · \(status(for: plugin))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if plugin.enabled && plugin.inspection == "image-studio-capabilities" {
                Button { Task { await inspectImageCapabilities() } } label: {
                    Image(systemName: "magnifyingglass").frame(minWidth: 44, minHeight: 44)
                }
                .disabled(working)
                .accessibilityLabel("查看图片模型能力")
            }
            Menu {
                if plugin.installedVersion == nil {
                    Button("安装", systemImage: "square.and.arrow.down") { change(plugin, .install) }
                } else {
                    if plugin.upgradeAvailable {
                        Button("升级", systemImage: "arrow.up.circle") { change(plugin, .upgrade) }
                    }
                    if plugin.enabled {
                        Button("停用", systemImage: "pause.circle") { change(plugin, .disable) }
                    } else {
                        Button("启用", systemImage: "checkmark.circle") { change(plugin, .enable) }
                    }
                    Button("卸载", systemImage: "trash", role: .destructive) { change(plugin, .uninstall) }
                }
            } label: {
                Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44)
            }
            .disabled(working)
            .accessibilityLabel("管理 \(plugin.id)")
        }
        .buttonStyle(.borderless)
    }

    private func status(for plugin: DSHBundledPlugin) -> String {
        if plugin.enabled { return "已启用" }
        return plugin.installedVersion == nil ? "可安装" : "已停用"
    }

    private func refresh() async {
        await load { try await client.bundledPlugins() }
    }

    private func inspectImageCapabilities() async {
        guard !working else { return }
        working = true
        defer { working = false }
        do {
            imageCapabilities = try await client.inspectBundledImageCapabilities()
            error = nil
            showingImageCapabilities = true
        } catch { self.error = error.localizedDescription }
    }

    private func change(_ plugin: DSHBundledPlugin, _ action: DSHBundledPluginAction) {
        Task { await load { try await client.changeBundledPlugin(plugin.id, action: action) } }
    }

    private func load(_ operation: () async throws -> DSHBundledPluginCatalog) async {
        guard !working else { return }
        working = true
        defer { working = false }
        do {
            let catalog = try await operation()
            plugins = catalog.plugins
            error = catalog.error
        } catch { self.error = error.localizedDescription }
    }
}

@MainActor
private struct VerificationImageCapabilitiesView: View {
    let capabilities: DSHReviewedImageCapabilities
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(capabilities.providers) { provider in
                        DisclosureGroup {
                            if let model = provider.model { LabeledContent("默认模型", value: model) }
                            optionRow("比例", provider.ratioOptions)
                            optionRow("质量", provider.qualityOptions)
                            optionRow("默认比例分辨率", provider.resolutionOptions[provider.defaultRatio] ?? [])
                        } label: {
                            Label(provider.label, systemImage: provider.supportsEditing ? "photo.badge.checkmark" : "photo")
                                .accessibilityHint(provider.supportsEditing ? "声明支持编辑" : "声明支持生成")
                        }
                    }
                } footer: {
                    Text("插件 \(capabilities.version) 的离线能力表。可用模型以当前服务为准。")
                }
            }
            .navigationTitle("图片模型能力")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("关闭图片模型能力")
                }
            }
        }
    }

    @ViewBuilder
    private func optionRow(_ title: String, _ options: [DSHReviewedImageCapabilities.Option]) -> some View {
        if !options.isEmpty {
            LabeledContent(title, value: options.map(\.label).joined(separator: "、"))
        }
    }
}
