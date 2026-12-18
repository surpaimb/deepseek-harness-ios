#if canImport(DSHSwiftTermTerminal)
import DSHRuntime
import DSHSwiftTermTerminal
import SwiftUI

@MainActor
struct VerificationTerminalView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller: DSHWorkspaceTerminalController
    @State private var files: Set<String> = []
    @State private var showsFiles = false
    let workspace: DSHWorkspace

    init(client: DSHClient, workspace: DSHWorkspace) {
        self.workspace = workspace
        _controller = StateObject(wrappedValue: DSHWorkspaceTerminalController(client: client))
    }

    var body: some View {
        NavigationStack {
            DSHWorkspaceTerminalView(controller: controller, workspaceFiles: files.sorted())
                .navigationTitle("工作区终端")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { dismiss() } label: {
                            Label("关闭终端", systemImage: "xmark").labelStyle(.iconOnly)
                        }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button { showsFiles = true } label: {
                            Label(files.isEmpty ? "选取文件" : "已选 \(files.count) 个文件",
                                  systemImage: files.isEmpty ? "folder" : "folder.fill")
                                .labelStyle(.iconOnly)
                        }
                        .disabled(controller.isRunning)
                    }
                }
                .sheet(isPresented: $showsFiles) {
                    NavigationStack {
                        WorkspaceFileChoice(workspace: workspace, path: "", selection: $files)
                    }
                }
        }
    }
}

@MainActor
private struct WorkspaceFileChoice: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: DSHWorkspace
    let path: String
    @Binding var selection: Set<String>
    @State private var entries: [DSHWorkspaceEntry] = []
    @State private var error: String?

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            ForEach(entries, id: \.name) { entry in
                let relative = path.isEmpty ? entry.name : "\(path)/\(entry.name)"
                if entry.kind == .directory {
                    NavigationLink {
                        WorkspaceFileChoice(workspace: workspace, path: relative, selection: $selection)
                    } label: {
                        Label(entry.name, systemImage: "folder")
                    }
                } else {
                    Button {
                        if !selection.insert(relative).inserted { selection.remove(relative) }
                    } label: {
                        Label(entry.name, systemImage: selection.contains(relative) ? "checkmark.circle.fill" : "doc")
                    }
                    .accessibilityAddTraits(selection.contains(relative) ? .isSelected : [])
                    .disabled(selection.count >= 16 && !selection.contains(relative))
                }
            }
        }
        .navigationTitle(path.split(separator: "/").last.map(String.init) ?? "工作区文件")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if path.isEmpty {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成", systemImage: "checkmark") { dismiss() }.labelStyle(.iconOnly)
                }
            }
        }
        .task {
            do { entries = try await workspace.list(path).filter { $0.kind == .directory || $0.kind == .file } }
            catch { self.error = error.localizedDescription }
        }
    }
}
#endif
