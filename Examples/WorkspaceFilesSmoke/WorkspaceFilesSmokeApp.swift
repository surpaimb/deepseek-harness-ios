import SwiftUI

@main
struct WorkspaceFilesSmokeApp: App {
    @State private var workspace: DSHWorkspace?
    @State private var result: String?

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                if let workspace {
                    DSHWorkspaceFilesView(workspace: workspace) { event in
                        Task { await report(event, in: workspace) }
                    }
                    .safeAreaInset(edge: .bottom) {
                        if let result { Text(result).accessibilityIdentifier("fixture-event") }
                    }
                } else if let result {
                    Text(result).accessibilityIdentifier("fixture-event")
                } else {
                    ProgressView().task { await seed() }
                }
            }
        }
    }

    private func seed() async {
        do {
            let current = try DSHWorkspace(id: UUID().uuidString)
            try await current.write(Data("synthetic outgoing payload".utf8), to: "outgoing-dsh.txt")
            workspace = current
        } catch {
            result = "Fixture failure: \(error.localizedDescription)"
        }
    }

    private func report(_ event: DSHWorkspaceFilesView.Event, in workspace: DSHWorkspace) async {
        switch event {
        case .imported(let paths, let failed):
            var received: [String] = []
            for path in paths.sorted() {
                guard let data = try? await workspace.read(path), let value = String(data: data, encoding: .utf8) else {
                    result = "Read failed"
                    return
                }
                received.append(value)
            }
            result = "Imported \(received.joined(separator: ",")); errors \(failed)"
        case .exported(let path):
            result = "Exported \(path)"
        case .exportFailed(let path):
            result = "Export failed \(path)"
        case .cancelled:
            let files = try? await workspace.list().map(\.name)
            result = "Cancelled: \(files?.joined(separator: ",") ?? "unavailable")"
        }
    }
}
