import DSHRuntime
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct VerificationPythonPackagesSection: View {
    let packages: DSHOfflinePythonPackages
    let workspace: DSHWorkspace
    @State private var catalog: DSHOfflinePythonPackages.Catalog?
    @State private var selection: DSHOfflinePythonPackages.Package?
    @State private var importedWheel: DSHOfflinePythonPackages.SelectedWheel?
    @State private var selectingFile = false
    @State private var running = false
    @State private var error: String?

    var body: some View {
        Section("Python 包") {
            ForEach(catalog?.entries ?? []) { package in
                HStack {
                    VStack(alignment: .leading) {
                        Label(package.version.isEmpty ? package.name : "\(package.name) \(package.version)",
                              systemImage: "shippingbox")
                        Text(packageStatus(package))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        selection = package
                    } label: {
                        Label(package.installed ? "移除 \(package.name)" : "安装 \(package.name)",
                              systemImage: package.installed ? "trash" : "arrow.down.circle")
                            .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .disabled(running)
                }
            }
            Button { selectingFile = true } label: {
                Label("从文件安装 Python 包", systemImage: "tray.and.arrow.down")
                    .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
            }
            .disabled(running || catalog?.available != true)
            if running { ProgressView() }
            if let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
        }
        .task {
            running = true
            defer { running = false }
            do { catalog = try await packages.catalog() }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .confirmationDialog(selection?.installed == true ? "移除 Python 包？" : "安装 Python 包？",
                            isPresented: Binding(get: { selection != nil }, set: { if !$0 { selection = nil } }),
                            titleVisibility: .visible, presenting: selection) { package in
            if package.installed {
                Button("移除", role: .destructive) { update(package) }
            } else {
                Button("安装") { update(package) }
            }
        } message: { package in
            Text(package.verified ? "\(package.name) \(package.version) · \(package.license)" : package.name)
            if !package.installed { Text("安装后，当前工作区的 Python 脚本可导入 \(package.name)。") }
        }
        .fileImporter(isPresented: $selectingFile, allowedContentTypes: [UTType(filenameExtension: "whl") ?? .data],
                      onCompletion: reviewFile)
        .alert("安装本地 Python 包？",
               isPresented: Binding(get: { importedWheel != nil }, set: { if !$0 { importedWheel = nil } }),
               presenting: importedWheel) { wheel in
            Button("安装") { performUpdate { try await packages.install(wheel) } }
            Button("取消", role: .cancel) {}
        } message: { wheel in
            Text("\(wheel.name) \(wheel.version) · \(wheel.license)\n\nSHA-256 \(wheel.sha256)")
        }
    }

    private func packageStatus(_ package: DSHOfflinePythonPackages.Package) -> String {
        if !package.verified { return "校验失败" }
        if package.imported { return "已从文件安装" }
        return package.installed ? "已安装" : "可离线安装"
    }

    private func reviewFile(_ result: Result<URL, Error>) {
        guard !running else { return }
        running = true
        error = nil
        Task {
            defer { running = false }
            do { importedWheel = try await packages.reviewWheel(from: result.get(), in: workspace) }
            catch { self.error = error.localizedDescription }
        }
    }

    private func update(_ package: DSHOfflinePythonPackages.Package) {
        performUpdate { try await (package.installed ? packages.remove(package.id) : packages.install(package.id)) }
    }

    private func performUpdate(_ operation: @escaping @MainActor () async throws -> DSHOfflinePythonPackages.Catalog) {
        guard !running else { return }
        running = true
        error = nil
        Task {
            defer { running = false }
            do {
                catalog = try await operation()
            } catch { self.error = error.localizedDescription }
        }
    }
}
