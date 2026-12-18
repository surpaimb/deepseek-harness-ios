#if canImport(DSHSwiftTermTerminal)
import DSHRuntime
import SwiftUI

@MainActor
struct VerificationOfflinePackagesView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var catalog: DSHOfflinePackageCatalog?
    @State private var pending: DSHOfflinePackageCatalog.Package?
    @State private var busy = false
    @State private var error: String?
    let client: DSHClient

    var body: some View {
        NavigationStack {
            List {
                if let catalog, catalog.available {
                    if let version = catalog.managerVersion { LabeledContent("pnpm", value: version) }
                    ForEach(catalog.packages) { package in
                        section(package)
                    }
                } else if catalog != nil {
                    ContentUnavailableView("离线包未随 App 提供", systemImage: "shippingbox")
                } else if busy {
                    ProgressView()
                }
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            }
            .navigationTitle("离线依赖包")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
            }
            .task { await perform { try await client.offlinePackages() } }
            .confirmationDialog(pending?.installed == true ? "移除离线依赖？" : "安装离线依赖？",
                                isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                                titleVisibility: .visible, presenting: pending) { package in
                Button(package.installed ? "移除" : "安装", role: package.installed ? .destructive : nil) {
                    Task {
                        await perform {
                            if package.installed { try await client.removeOfflinePackage(package.id) }
                            else { try await client.installOfflinePackage(package.id) }
                        }
                    }
                }
            } message: { package in
                Text("\(package.name) \(package.version)")
            }
        }
    }

    private func section(_ package: DSHOfflinePackageCatalog.Package) -> some View {
        Section(package.name) {
            LabeledContent("版本", value: package.version)
            LabeledContent("许可证", value: package.license)
            if package.installed {
                ForEach(package.assets, id: \.self) { asset in
                    NavigationLink(asset) { OfflineAssetView(client: client, package: package, asset: asset) }
                }
            }
            Button(package.installed ? "移除" : "安装",
                   systemImage: package.installed ? "trash" : "square.and.arrow.down") { pending = package }
                .disabled(busy)
        }
    }

    private func perform(_ operation: () async throws -> DSHOfflinePackageCatalog) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do { catalog = try await operation() }
        catch { self.error = error.localizedDescription }
    }
}

@MainActor
private struct OfflineAssetView: View {
    @State private var items: [String] = []
    @State private var error: String?
    let client: DSHClient
    let package: DSHOfflinePackageCatalog.Package
    let asset: String

    var body: some View {
        List {
            ForEach(items.indices, id: \.self) { index in
                Text(items[index]).textSelection(.enabled)
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .navigationTitle(asset)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            do { items = try await client.readOfflinePackageAsset(asset, packageID: package.id) }
            catch { self.error = error.localizedDescription }
        }
    }
}
#endif
