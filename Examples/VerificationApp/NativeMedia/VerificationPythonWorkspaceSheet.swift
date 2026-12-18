import DSHRuntime
import SwiftUI

@MainActor
struct VerificationPythonWorkspaceSheet: View {
    let workspace: DSHWorkspace
    let tools: VerificationNativeMediaTools
    let onSelected: (String) -> Void
    @State private var initial: DSHWorkspacePython?
    @State private var ready = false

    var body: some View {
        Group {
            if ready {
                DSHWorkspacePythonSheet(workspace: workspace, selection: initial, installedWheels: { [tools, workspace] in
                    try await tools.workspacePythonWheels(workspace: workspace)
                }) { script in
                    Task {
                        await tools.approveScript(script, workspace: workspace)
                        onSelected(script.path)
                    }
                }
            } else { ProgressView() }
        }
        .task {
            initial = await tools.script(workspace: workspace)
            ready = true
        }
    }
}
